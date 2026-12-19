# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../lib/zero_x_da/trading_lab/lead_watcher"
require_relative "../lib/zero_x_da/trading_lab/http_app"

# The score needs no database. The watcher that keeps the quotes and the scorecard it reads run
# against a real PostgreSQL named by TRADING_LAB_TEST_DATABASE_URL (it drops and rebuilds the
# trading_lab schema, so point it only at a disposable database).
class LeadTraderScoreTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Score = Lab::LeadTraderScore
  CODE = "CEB867A1A00B6682"
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  T0 = Time.utc(2026, 11, 30, 12, 0, 0)

  def quote(bid, ask, status: "fresh")
    { "status" => status, "bid" => bid, "ask" => ask, "last" => bid }
  end

  def trade(side: "long", open: "100", close: "110", entry: quote("100", "100"), exit: quote("110", "110"))
    { "side" => side, "open_price" => open, "close_price" => close, "entry_quote" => entry, "exit_quote" => exit }
  end

  def test_subscription_replay_preserves_cash_and_clock_at_both_ends
    row = timed(entry_seen: T0 + 60, closed: T0 + 120, exit_seen: T0 + 120).merge("sub_position_id" => "123", "instrument" => "BTC-USDT-SWAP",
                      "entry_observed_at" => (T0 + 60).iso8601, "exit_observed_at" => (T0 + 120).iso8601)
    frames = Lab::SubscriptionReplay.frames([row], "100", T0, T0 + 14 * 86400)
    assert_equal ["100.0", "90.0", "100.99"], frames.first(3).map { |frame| frame.fetch("cash") }
    assert_equal({ "BTC-USDT-SWAP" => "10.0" }, frames[1]["allocated"])
    assert_equal [1, 0, {}], frames.last.values_at("closed", "skipped", "allocated")
    steps = frames.map { |frame| Time.iso8601(frame.fetch("at")) }.each_cons(2).map { |a, b| b - a }
    assert_equal [60, 60], steps.first(2)
    assert_equal steps, steps.reverse
    assert_equal steps.first(steps.size / 2).sort, steps.first(steps.size / 2)
    assert_equal 14 * 86400, steps.sum
  end

  def test_comparison_keeps_independent_balances_and_never_invents_a_follower_fill
    measured = timed(entry_seen: T0 + 60, closed: T0 + 120, exit_seen: T0 + 120,
                     entry: quote("101", "102"), exit: quote("110", "111"))
    missing = timed(entry_seen: T0 + 180, closed: T0 + 240, exit_seen: T0 + 240, entry: nil)
    rows = [measured, missing].each_with_index.map do |row, i|
      row.merge("sub_position_id" => i.to_s, "instrument" => "BTC-USDT-SWAP")
    end
    from = T0
    to = T0 + 86400
    frames = Lab::SubscriptionReplay.frames(rows, "100", from, to)
    last = frames.last
    assert_equal ["101.98", 2, 0], last.values_at("leader_balance", "leader_closed", "leader_skipped")
    assert_equal ["100.77431", 1, 1], last.values_at("cash", "closed", "skipped")
    assert_equal({ "no_entry_quote" => 1 }, last["skipped_reasons"])
    uniform = Lab::SubscriptionReplay.frames(rows, "100", from, to, uniform: true)
    assert_equal frames.last, uniform.last
    assert_equal 25, uniform.size
    assert_equal (0..24).map { |i| (T0 + i * 3600).iso8601 }, uniform.map { |frame| frame["at"] }
  end

  # --- the score ------------------------------------------------------------------------------

  def test_a_follower_enters_at_the_quote_he_could_have_had_crosses_the_spread_and_pays_fees
    long = Score.score([trade(entry: quote("101", "102"), exit: quote("110", "111"))], min_trades: 1)["recent_trades"].first
    # Buys at the ask 102, sells at the bid 110: 110/102 - 1 = 0.078431, minus 2 x 5 bps.
    assert_equal ["0.1", "0.077431"], long.values_at("leader_return", "follower_return")
    short = Score.score([trade(side: "short", open: "100", close: "90", entry: quote("98", "99"), exit: quote("91", "92"))], min_trades: 1)["recent_trades"].first
    # Sells at the bid 98, buys back at the ask 92: -(92/98 - 1) = 0.061224, minus fees.
    assert_equal ["0.1", "0.060224"], short.values_at("leader_return", "follower_return")
  end

  def test_an_empty_side_of_the_book_falls_back_to_the_last_trade
    result = Score.score([trade(entry: { "status" => "fresh", "bid" => nil, "ask" => nil, "last" => "100" })], min_trades: 1)
    assert_equal "0.099", result["recent_trades"].first["follower_return"]
  end

  def test_a_trade_without_a_fresh_quote_or_a_side_is_unmeasured_never_filled_in
    trades = [trade(entry: nil), trade(entry: quote("100", "100", status: "stale")), trade(exit: { "status" => "unavailable", "bid" => nil, "ask" => nil, "last" => nil }),
              trade(side: nil), trade]
    result = Score.score(trades, min_trades: 1)
    assert_equal [5, 1], result.values_at("trades_closed", "trades_measured")
    assert_equal({ "no_entry_quote" => 2, "no_exit_quote" => 1, "unknown_side" => 1 }, result["unmeasured"])
  end

  def timed(opened: T0, entry_seen: T0 + 330, closed: T0 + 3600, exit_seen: T0 + 3660, **rest)
    trade(**rest).merge("exchange_opened_at" => opened.iso8601, "entry_observed_at" => entry_seen.iso8601,
                        "exchange_closed_at" => closed.iso8601, "exit_observed_at" => exit_seen.iso8601)
  end

  def test_a_trade_the_lab_saw_too_late_to_act_on_is_unmeasured_not_scored_on_the_drift_between_reads
    trades = [timed, timed(entry_seen: T0 + 86_400), timed(exit_seen: T0 + 3600 + 86_400),
              timed(entry_seen: T0 + 600), timed(exit_seen: T0 + 3600 + 601),
              timed.merge("exchange_opened_at" => nil), timed.merge("exchange_closed_at" => nil)]
    result = Score.score(trades, min_trades: 1)
    assert_equal [7, 2], result.values_at("trades_closed", "trades_measured")
    assert_equal({ "late_entry" => 2, "late_exit" => 3 }, result["unmeasured"], "a missing OKX time cannot show the lab was timely")
  end

  def test_few_trades_are_insufficient_data_however_good
    result = Score.score(Array.new(19) { trade })
    assert_equal ["insufficient_data", 19, "1.0"], [result["verdict"], result["follower"]["wins"], result["follower"]["hit_rate"]]
    assert_equal "rarely_misses", Score.score(Array.new(20) { trade })["verdict"]
  end

  def test_a_trader_who_wins_often_but_loses_the_follower_money_is_not_copyable
    # 18 small wins and two big losses: the leader looks reliable, the follower ends down.
    trades = Array.new(18) { trade(exit: quote("101", "101")) } + Array.new(2) { trade(exit: quote("80", "80")) }
    result = Score.score(trades)
    assert_equal "not_copyable", result["verdict"]
    assert_equal "0.9", result["follower"]["hit_rate"]
    assert BigDecimal(result["follower"]["average_return"]).negative?
  end

  def test_rarely_misses_needs_the_lower_bound_of_the_hit_rate_not_the_hit_rate
    # 14 of 20 is a 70% hit rate, but its 95% lower bound is about 48%: mixed, not "rarely misses".
    trades = Array.new(14) { trade } + Array.new(6) { trade(exit: quote("99", "99")) }
    result = Score.score(trades)
    assert_equal ["mixed", "0.7", "0.481"], [result["verdict"], result["follower"]["hit_rate"], result["follower"]["hit_rate_lower_bound"]]
    many = Array.new(70) { trade } + Array.new(30) { trade(exit: quote("99", "99")) }
    assert_equal "rarely_misses", Score.score(many)["verdict"], "the same 70% over 100 trades clears the bar"
  end

  def test_streak_drawdown_and_capture_describe_the_follower
    trades = [trade, trade(exit: quote("95", "95")), trade(exit: quote("95", "95")), trade(exit: quote("95", "95")), trade]
    result = Score.score(trades, min_trades: 1)
    assert_equal 3, result["follower"]["worst_losing_streak"]
    assert_equal "0.153", result["follower"]["max_drawdown"]
    assert_equal "0.1", result["leader"]["average_return"]
    assert_equal ["0.009", "0.09"], [result["follower"]["average_return"], result["capture"]], "the follower keeps 9% of the leader's average"
    assert_nil Score.score([trade(close: "90", exit: quote("90", "90"))], min_trades: 1)["capture"], "no capture of a leader who loses"
  end

  def test_nothing_measured_is_reported_as_such
    result = Score.score([])
    assert_equal ["insufficient_data", 0, nil, nil, 0], [result["verdict"], result["trades_measured"], result["follower"]["hit_rate"],
                                                         result["follower"]["average_return"], result["follower"]["worst_losing_streak"]]
  end

  # --- the watcher keeps quotes, the store scores (real database) -----------------------------

  class ScriptedOkx
    def initialize(positions, history)
      @positions = positions
      @history = history
    end

    def current_positions(code)
      @positions.fetch(code).shift
    end

    def position_history(code, max_pages:)
      step = @history.fetch(code).shift || []
      { "positions" => [], "closes" => step, "coverage" => { "pagination" => "exhausted" } }
    end
  end

  # Quotes from a script: each call answers with the next price for every instrument asked.
  class ScriptedQuotes
    attr_reader :asked

    def initialize(prices)
      @prices = prices
      @asked = []
    end

    def quotes(instruments, refresh: false)
      @asked << instruments
      price = @prices.shift
      instruments.uniq.to_h do |name|
        quote = if price
                  { "status" => "fresh", "reason" => nil, "last" => price, "bid" => price, "ask" => (BigDecimal(price) + 1).to_s("F"),
                    "exchange_updated_at" => T0.iso8601(3), "fetched_at" => T0.iso8601(3) }
                else
                  { "status" => "unavailable", "reason" => "upstream_unavailable", "last" => nil, "bid" => nil, "ask" => nil,
                    "exchange_updated_at" => nil, "fetched_at" => nil }
                end
        [name, quote]
      end
    end
  end

  def open_position(id, **overrides)
    { "sub_position_id" => id.to_s, "hidden" => false, "instrument" => "BTC-USDT-SWAP", "side" => "long", "leverage" => "10", "open_price" => "100",
      "size" => "2", "margin" => "20", "mark_price" => "100", "unrealized_pnl" => "0", "opened_at" => (T0 + id).iso8601(3), "opened_at_ms" => (T0.to_i + id) * 1000 }
      .merge(overrides.transform_keys(&:to_s))
  end

  def reading(*positions)
    { "positions" => positions, "complete" => true }
  end

  def closed(id, price)
    { "sub_position_id" => id.to_s, "closed_at_ms" => (T0.to_i + 600) * 1000, "closed_at" => (T0 + 600).iso8601(3), "close_price" => price }
  end

  def with_database
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
    @store.migrate!
    @watch = Lab::LeadWatchStore.new(@store)
    yield
  end

  def watcher(okx, quotes, log = [])
    clock = (0..200).map { |step| T0 + step * 60 }
    Lab::LeadWatcher.new(leaders: [CODE], store: @watch, okx: okx, quotes: quotes, interval_seconds: 15,
                         clock: -> { clock.shift }, sleeper: ->(_) {}, log: ->(line) { log << line })
  end

  def test_the_scorecard_scores_what_a_follower_could_have_had_and_shows_the_open_stakes
    with_database do
      # Baseline 9 (never scored: its entry was not seen live). Then 1 opens, and 2 opens hidden.
      okx = ScriptedOkx.new({ CODE => [reading(open_position(9)), reading(open_position(9), open_position(1)),
                                       reading(open_position(9), open_position(1, hidden: true, instrument: nil, open_price: nil, size: nil), open_position(2, hidden: true, instrument: nil)),
                                       reading(open_position(9), open_position(2, hidden: true, instrument: nil)), reading(open_position(9), open_position(2, hidden: true, instrument: nil)),
                                       reading(open_position(9)), reading(open_position(9)), reading(open_position(9))] },
                            { CODE => [[closed(1, "112")], [], [closed(2, "50")]] })
      quotes = ScriptedQuotes.new(%w[101 120])
      lab = watcher(okx, quotes)
      8.times { lab.cycle }

      assert_equal Array.new(3) { ["BTC-USDT-SWAP"] }, quotes.asked
      card = @watch.scorecard(CODE)
      assert_equal [2, 1, { "no_entry_quote" => 1 }, "insufficient_data"], card.values_at("trades_closed", "trades_measured", "unmeasured", "verdict")
      measured = card["recent_trades"].find { |item| item["sub_position_id"] == "1" }
      # Entry at the ask 102, exit at the bid 120: 120/102 - 1 = 0.176471, minus 10 bps.
      assert_equal ["0.12", "0.175471", "10", "20", "2", "112"], measured.values_at("leader_return", "follower_return", "leverage", "margin", "size", "close_price")
        .map { |value| value&.sub(/\.0+\z/, "") }
      assert_equal %w[fresh 101 102], measured["entry_quote"].values_at("status", "bid", "ask").map { |value| value.sub(/\.0+\z/, "") }
      assert_equal %w[9], card["open_positions"].map { |item| item["sub_position_id"] }
    end
  end

  def test_a_quote_okx_cannot_give_is_kept_as_unavailable_and_the_trade_is_unmeasured
    with_database do
      okx = ScriptedOkx.new({ CODE => [reading, reading(open_position(1)), reading, reading] }, { CODE => [[closed(1, "110")]] })
      lab = watcher(okx, ScriptedQuotes.new([nil, "110"]))
      4.times { lab.cycle }
      rows = @store.with { |db| db.exec("SELECT status, reason, fetched_at FROM trading_lab.lead_event_quotes ORDER BY event_id").to_a }
      assert_equal [%w[unavailable upstream_unavailable], ["fresh", nil], %w[unavailable upstream_unavailable]], rows.map { |row| row.values_at("status", "reason") }
      refute_nil rows.first["fetched_at"], "the lab's clock stands for a fetch time OKX never gave"
      assert_equal({ "no_entry_quote" => 1 }, @watch.scorecard(CODE)["unmeasured"])
    end
  end

  def test_the_scorecard_route_is_private_and_validated
    with_database do
      app = Lab::HTTPApp.new(token: "test-secret", store: @store, market_quotes: ScriptedQuotes.new([]))
      request = lambda do |path, query = "", token = "test-secret"|
        status, _, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => query,
                                   "HTTP_AUTHORIZATION" => "Bearer #{token}", "rack.input" => StringIO.new(""))
        [status, JSON.parse(body.join)]
      end
      status, body = request.call("/v1/watch/traders/#{CODE}/scorecard")
      assert_equal [200, "insufficient_data", CODE], [status, body.dig("data", "verdict"), body.dig("data", "unique_code")]
      assert_equal 422, request.call("/v1/watch/traders/#{CODE}/scorecard", "x=1").first
      assert_equal 401, request.call("/v1/watch/traders/#{CODE}/scorecard", "", "wrong").first
      assert_equal 404, request.call("/v1/watch/traders/../scorecard").first
    end
  end

  def closed_at(id, price, at)
    { "sub_position_id" => id.to_s, "closed_at_ms" => at.to_i * 1000, "closed_at" => at.iso8601(3), "close_price" => price }
  end

  # Three trades: 1 BTC long closed first, 2 ETH short, 3 BTC short closed last.
  def three_trades
    okx = ScriptedOkx.new({ CODE => [reading, reading(open_position(1), open_position(2, instrument: "ETH-USDT-SWAP", side: "short"), open_position(3, side: "short")),
                                     reading, reading] },
                          { CODE => [[closed_at(1, "110", T0 + 200), closed_at(2, "90", T0 + 600), closed_at(3, "95", T0 + 900)]] })
    lab = watcher(okx, ScriptedQuotes.new(%w[100 100 100 100]))
    4.times { lab.cycle }
  end

  def test_a_traders_trades_come_newest_first_with_results_and_the_summary_of_what_the_filter_admits
    with_database do
      three_trades
      page = @watch.trades_page(CODE, now: T0 + 3600)
      assert_equal "trading-lab.trader-trades.v1", page["schema_version"]
      assert_equal %w[3 2 1], page["trades"].map { |trade| trade["sub_position_id"] }
      newest = page["trades"].first
      assert_equal ["BTC-USDT-SWAP", "short", "0.05", "0.5", "10"], newest.values_at("instrument", "side", "trader_return", "trader_return_levered").push(newest.dig("stake", "leverage"))
        .map { |value| value&.sub(/\.0+\z/, "") }
      assert_equal 3, page.dig("summary", "trades_closed")
      assert_nil page["next_before"]

      btc = @watch.trades_page(CODE, now: T0 + 3600, instrument: "BTC")
      assert_equal [%w[3 1], 2], [btc["trades"].map { |trade| trade["sub_position_id"] }, btc.dig("summary", "trades_closed")]
      assert_equal %w[2], @watch.trades_page(CODE, now: T0 + 3600, instrument: "ETH-USDT-SWAP")["trades"].map { |trade| trade["sub_position_id"] }
      assert_equal %w[3 2], @watch.trades_page(CODE, now: T0 + 3600, side: "short")["trades"].map { |trade| trade["sub_position_id"] }
      recent = @watch.trades_page(CODE, now: T0 + (7 * 86_400) + 300, since: "7d")
      assert_equal [%w[3 2], { "instrument" => nil, "side" => nil, "since" => "7d" }], [recent["trades"].map { |trade| trade["sub_position_id"] }, recent["filter"]]
    end
  end

  def test_a_trade_okx_never_named_is_left_off_the_page_and_its_summary
    with_database do
      okx = ScriptedOkx.new({ CODE => [reading, reading(open_position(1), open_position(2, hidden: true, instrument: nil, side: nil)), reading, reading] },
                            { CODE => [[closed_at(1, "110", T0 + 200), closed_at(2, "90", T0 + 600)]] })
      lab = watcher(okx, ScriptedQuotes.new(%w[100 100 100 100]))
      4.times { lab.cycle }
      assert_equal 2, @watch.scorecard(CODE)["trades_closed"]
      page = @watch.trades_page(CODE, now: T0 + 3600)
      assert_equal [%w[1], 1], [page["trades"].map { |trade| trade["sub_position_id"] }, page.dig("summary", "trades_closed")]
    end
  end

  def test_pages_continue_with_strictly_older_closes
    with_database do
      three_trades
      first = @watch.trades_page(CODE, now: T0 + 3600, limit: 2)
      assert_equal %w[3 2], first["trades"].map { |trade| trade["sub_position_id"] }
      refute_nil first["next_before"]
      rest = @watch.trades_page(CODE, now: T0 + 3600, limit: 2, before: Lab::LeadWatchStore.parse_trade_cursor(first["next_before"]))
      assert_equal [%w[1], nil], [rest["trades"].map { |trade| trade["sub_position_id"] }, rest["next_before"]]
      assert_equal 3, rest.dig("summary", "trades_closed"), "the summary covers the filter, not the page"
    end
  end

  def test_the_trades_route_is_private_and_validated
    with_database do
      three_trades
      app = Lab::HTTPApp.new(token: "test-secret", store: @store, market_quotes: ScriptedQuotes.new([]), clock: -> { T0 + 3600 })
      request = lambda do |query = "", token = "test-secret"|
        status, _, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/v1/watch/traders/#{CODE}/trades", "QUERY_STRING" => query,
                                   "HTTP_AUTHORIZATION" => "Bearer #{token}", "rack.input" => StringIO.new(""))
        [status, JSON.parse(body.join)]
      end
      status, body = request.call("instrument=BTC&side=short&since=30d")
      assert_equal [200, %w[3], (T0 + 3600).utc.iso8601(6)], [status, body.dig("data", "trades").map { |trade| trade["sub_position_id"] }, body.dig("data", "observed_at")]
      %w[x=1 side=up since=1y instrument=btc before=abc side=long&side=short].each do |query|
        assert_equal 422, request.call(query).first, query
      end
      assert_equal 401, request.call("", "wrong").first
    end
  end
end

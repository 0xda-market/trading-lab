# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../lib/zero_x_da/trading_lab/lead_screener"
require_relative "../lib/zero_x_da/trading_lab/lead_screen_store"
require_relative "../lib/zero_x_da/trading_lab/lead_watcher"
require_relative "../lib/zero_x_da/trading_lab/http_app"

# The rule needs no database; recording, the watcher's use of a screening and the HTTP view run
# against a real PostgreSQL named by TRADING_LAB_TEST_DATABASE_URL (it drops and rebuilds the
# trading_lab schema, so point it only at a disposable database).
class LeadScreenerTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Screener = Lab::LeadScreener
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  T0 = Time.utc(2026, 11, 1)

  def result(copied: 30, rejected: 3, ret: "0.05", drawdown: "0.04", days: 20)
    { "copied" => copied, "rejected" => rejected, "return" => ret, "max_drawdown" => drawdown, "win_rate" => "0.6",
      "baseline_pnl" => "60", "delay_drag" => "2", "cost_drag" => "10",
      "period" => { "from" => T0.iso8601(3), "to" => (T0 + days * 86_400).iso8601(3) } }
  end

  # --- the rule -------------------------------------------------------------------------------

  def test_a_trader_passes_only_when_his_follower_earned_on_enough_spread_out_copyable_trades
    passed, reason, score, metrics = Screener.assess(result)
    assert_equal [true, nil, "1.25"], [passed, reason, score], "score is return over drawdown: 0.05 / 0.04"
    assert_equal ["0.05", "0.04", 30, 3, "0.0909", "20.0"], metrics.values_at("follower_return", "max_drawdown", "copied", "rejected", "rejected_share", "period_days")
  end

  def test_each_way_to_fail_has_its_reason
    {
      result(copied: 19) => "too_few_trades",
      result(copied: 20, rejected: 9) => "not_replicable",
      result(days: 6) => "too_short",
      result(ret: "0") => "follower_loses",
      result(ret: "-0.01") => "follower_loses",
      result(drawdown: "0.21") => "drawdown_too_deep"
    }.each do |replayed, reason|
      passed, got, = Screener.assess(replayed)
      assert_equal [false, reason], [passed, got], replayed.inspect
    end
  end

  def test_a_tiny_drawdown_does_not_make_the_score_infinite
    assert_equal "2.5", Screener.assess(result(ret: "0.05", drawdown: "0"))[2]
  end

  # --- the held-out later part ------------------------------------------------------------------

  def test_the_window_is_divided_in_time_and_a_copy_still_held_at_the_cut_is_in_neither_part
    positions = history(10, move: 1, days: 10)
    cut = positions[7]["opened_at_ms"]
    positions[3]["closed_at_ms"] = cut - 76_000    # the follower's exit is filled exactly at the cut
    positions[5]["closed_at_ms"] = cut + 3_600_000 # the leader still holds it at the cut
    positions[6]["closed_at_ms"] = cut - 30_000    # the leader is out, the follower not yet
    quotes = FakeQuotes.new.call(positions, 75_000)
    quotes["quotes"].delete(4)                     # no market quote: placed by the leader's close plus the delay
    parts = Screener.split(positions, quotes, 75_000)

    assert_equal({ "cut_at" => Time.at(cut / 1000).utc.iso8601(3), "positions" => 10, "selection" => 5, "holdout" => 3, "open_at_cut" => 2 }, parts["counts"])
    earlier, earlier_quotes = parts["earlier"]
    later, later_quotes = parts["later"]
    assert_equal [%w[1 2 3 4 5], %w[8 9 10]], [earlier, later].map { |part| part.map { |row| row["sub_position_id"] } }
    assert_equal [[0, 1, 2, 3], [0, 1, 2]], [earlier_quotes, later_quotes].map { |part| part["quotes"].keys }
    assert_equal cut + 76_000, later_quotes["quotes"][0]["entry"].first, "each position keeps its own quote in its part"
    assert(earlier_quotes["quotes"].values.all? { |quote| quote["exit"].first <= cut }, "nothing the selection reads is filled after the cut")
    assert(later.all? { |row| row["opened_at_ms"] >= cut }, "nothing held out was opened before the cut")
    none = Screener.split(positions.first(3), FakeQuotes.new.call(positions.first(3), 75_000), 75_000)
    assert_equal [nil, 3, 0, 0], none["counts"].values_at("cut_at", "selection", "holdout", "open_at_cut"), "too few positions to hold any out"
  end

  # The window replayed whole and as its two parts, as a screening does it.
  def replayed(positions)
    replay = Lab::CopyReplay.new(Screener::REPLAY)
    quotes = FakeQuotes.new.call(positions, replay.delay_ms)
    parts = Screener.split(positions, quotes, replay.delay_ms)
    [replay.call(positions, quotes), replay.call(*parts["earlier"]), replay.call(*parts["later"]), parts["counts"]]
  end

  def test_the_earlier_part_selects_and_ranks_and_the_later_part_can_only_veto
    passed, reason, score, metrics = Screener.judge(*replayed(history(40, move: 2)))
    assert_equal [true, nil], [passed, reason]
    assert_equal [40, 28, 12], [metrics["copied"], metrics.dig("selection", "copied"), metrics.dig("holdout", "copied")]
    assert_equal [28, 12, 0], metrics["split"].values_at("selection", "holdout", "open_at_cut")

    passed, reason, same_score, metrics = Screener.judge(*replayed(history(40, move: 2, later: -1)))
    assert_equal [false, "holdout_loses", score], [passed, reason, same_score]
    assert_operator BigDecimal(metrics.dig("holdout", "follower_return")), :<, 0
    assert_operator BigDecimal(metrics["follower_return"]), :>, 0, "the undivided window is in plus: judged whole, this trader would have passed"

    assert_equal [true, score], Screener.judge(*replayed(history(40, move: 2, later: 9))).values_at(0, 2), "a better later part never lifts the score"
    assert_equal [false, "follower_loses"], Screener.judge(*replayed(history(40, move: -1, later: 9))).first(2), "the earlier part's reason stands"
    assert_equal [false, "holdout_too_few"], Screener.judge(*replayed(history(32, move: 2))).first(2), "9 later copies confirm nothing"
    assert_equal [false, "too_few_trades"], Screener.judge(*replayed(history(3, move: 2))).first(2)
  end

  def test_the_later_parts_measure_the_choice_the_earlier_parts_made
    a, b, c, d, e = codes(5)
    leaders = FakeLeaders.new([a, b, c, d, e].map { |code| trader(code) },
                              a => history(40, move: 2, later: 1), b => history(40, move: 3, later: -2), c => history(40, move: 1, later: 5),
                              d => history(40, move: -2, later: 3), e => history(5, move: 3))
    screening = screener(leaders).call(candidates: 5)
    by_code = screening["results"].to_h { |item| [item["unique_code"], item] }

    # c did better later, but the rank is the earlier part's; b earned only where he was chosen.
    assert_equal [[a, 1], [c, 2]], screening["results"].select { |item| item["passed"] }.sort_by { |item| item["rank"] }.map { |item| [item["unique_code"], item["rank"]] }
    assert_equal [false, "holdout_loses", nil], by_code[b].values_at("passed", "reason", "rank")
    assert_equal %w[follower_loses too_few_trades], [by_code[d]["reason"], by_code[e]["reason"]]

    later = ->(code) { BigDecimal(by_code[code].dig("metrics", "holdout", "follower_return")) }
    held = Screener.holdout(screening["results"])
    assert_equal ["0.3", 10, 2], held.values_at("share", "min_copied", "confirmed")
    assert_equal({ "traders" => 3, "measured" => 3, "follower_earned" => 2, "average_return" => ((later[a] + later[b] + later[c]) / 3).round(6).to_s("F") }, held["selected"])
    assert_equal({ "traders" => 2, "measured" => 1, "follower_earned" => 1, "average_return" => later[d].round(6).to_s("F") }, held["not_selected"],
                 "a trader with too few later copies is counted, not averaged")
    assert_nil Screener.holdout([{ "passed" => true, "reason" => nil, "metrics" => { "follower_return" => "0.1" } }]), "a screening kept before parts were"
    assert_nil Screener.holdout([{ "passed" => false, "reason" => "unavailable", "metrics" => {} }])
  end

  # --- the run, with OKX scripted -----------------------------------------------------------------

  class FakeLeaders
    attr_reader :pages

    def initialize(traders, histories)
      @traders = traders
      @histories = histories
      @pages = []
    end

    def ranks(options)
      @pages << options
      page = options.fetch("page")
      { "traders" => @traders.each_slice(Screener::LEADER_PAGE).to_a.fetch(page - 1, []) }
    end

    def position_history(code)
      step = @histories.fetch(code)
      raise step if step.is_a?(Exception)
      { "positions" => step }
    end
  end

  # Fills every position at its leader's own prices, a second after the follower's delay, unless told to refuse.
  class FakeQuotes
    attr_reader :sizes

    def initialize(over_budget: [])
      @over_budget = over_budget
      @sizes = []
    end

    def call(positions, delay_ms)
      @sizes << positions.size
      raise ArgumentError, "too many positions to quote in one replay; lower max_positions" if @over_budget.include?(positions.size)
      quotes = positions.each_with_index.to_h do |position, index|
        [index, { "instrument" => position["instrument"], "entry" => [position["opened_at_ms"] + delay_ms + 1000, position["open_price"]],
                  "exit" => [position["closed_at_ms"] + delay_ms + 1000, position["close_price"]], "path" => [] }]
      end
      { "mark_bar" => nil, "requests" => 1, "quotes" => quotes }
    end
  end

  def trader(code, nickname = "Lead #{code[-2, 2]}")
    { "unique_code" => code, "nickname" => nickname, "pnl_ratio_90d" => "1.5", "win_ratio" => "0.6", "aum" => "1000", "lead_days" => 90 }
  end

  # `count` sequential positions over `days`, each closing `move` away from its open price; the
  # latest three tenths of them, the part a screening holds out, close `later` away instead.
  def history(count, move:, days: 20, later: move)
    step = days * 86_400_000 / count
    (0...count).map do |index|
      opened = T0.to_i * 1000 + index * step
      closed = opened + (step / 2)
      change = index < count - count * 3 / 10 ? move : later
      { "sub_position_id" => (index + 1).to_s, "instrument" => "BTC-USDT-SWAP", "side" => "long", "leverage" => "10",
        "open_price" => "100", "close_price" => (100 + change).to_s, "opened_at_ms" => opened, "closed_at_ms" => closed,
        "opened_at" => Time.at(Rational(opened, 1000)).utc.iso8601(3), "closed_at" => Time.at(Rational(closed, 1000)).utc.iso8601(3),
        "leader_pnl_ratio" => (change / 10.0).to_s }
    end
  end

  def codes(count) = (1..count).map { |index| format("%016X", index) }

  def screener(leaders, quotes = FakeQuotes.new, log = [])
    clock = [T0 + 100 * 86_400, T0 + 100 * 86_400 + 600]
    Screener.new(leaders: leaders, quotes: quotes, clock: -> { clock.shift || T0 }, log: ->(line) { log << line })
  end

  def test_a_screening_ranks_the_traders_whose_follower_earned_and_says_why_the_others_did_not
    a, b, c, d = codes(4)
    leaders = FakeLeaders.new([trader(a), trader(b), trader(c), trader(d)],
                              a => history(40, move: 2), b => history(40, move: 4), c => history(40, move: -2), d => history(5, move: 3))
    screening = screener(leaders).call(candidates: 4)

    by_code = screening["results"].to_h { |item| [item["unique_code"], item] }
    assert_equal [[b, 1], [a, 2]], screening["results"].select { |item| item["passed"] }.sort_by { |item| item["rank"] }.map { |item| [item["unique_code"], item["rank"]] }
    assert_equal ["follower_loses", "too_few_trades"], [by_code[c]["reason"], by_code[d]["reason"]]
    assert_equal "1.5", by_code[a].dig("metrics", "leaderboard", "pnl_ratio_90d")
    assert_equal({ "follower_delay_seconds" => 75, "max_positions" => 100 }, screening.dig("options", "replay"))
    assert_equal({ "share" => "0.3", "min_copied" => 10 }, screening.dig("options", "holdout"), "a kept screening says by which rule it chose")
  end

  def test_the_pool_follows_the_leaderboard_across_pages_and_stops_at_the_number_asked
    traders = codes(45).map { |code| trader(code) }
    leaders = FakeLeaders.new(traders, traders.to_h { |item| [item["unique_code"], history(40, move: 1)] })
    screening = screener(leaders).call(candidates: 25, ranking: { "sort" => "pnl_ratio" })

    assert_equal 25, screening["results"].size
    assert_equal [1, 2], leaders.pages.map { |options| options["page"] }
    assert_equal %w[pnl_ratio pnl_ratio], leaders.pages.map { |options| options["sort"] }
    assert_raises(ArgumentError) { screener(leaders).call(candidates: 0) }
    assert_raises(ArgumentError) { screener(leaders).call(candidates: 101) }
  end

  def test_a_trader_too_active_to_quote_is_replayed_on_fewer_positions_and_one_failure_never_stops_the_others
    a, b, c = codes(3)
    leaders = FakeLeaders.new([trader(a), trader(b), trader(c)],
                              a => history(100, move: 2, days: 40), b => Lab::OkxLeadTraders::Error.new("OKX responded with HTTP 502"), c => history(40, move: 1))
    quotes = FakeQuotes.new(over_budget: [100])
    log = []
    screening = screener(leaders, quotes, log).call(candidates: 3)

    by_code = screening["results"].to_h { |item| [item["unique_code"], item] }
    assert_equal [true, 50], [by_code[a]["passed"], by_code[a].dig("metrics", "copied")]
    assert_equal [100, 50, 40], quotes.sizes, "each window is quoted once, however many parts it is replayed in"
    assert_equal [false, "unavailable"], by_code[b].values_at("passed", "reason")
    assert by_code[c]["passed"]
    assert(log.any? { |line| line.include?(b) && line.include?("unavailable") })
    never = screener(FakeLeaders.new([trader(a)], a => history(100, move: 2)), FakeQuotes.new(over_budget: [100, 50])).call(candidates: 1)
    assert_equal "too_active_to_quote", never["results"].first["reason"]
  end

  def test_a_stop_ends_the_screening_between_traders
    traders = codes(3).map { |code| trader(code) }
    leaders = FakeLeaders.new(traders, traders.to_h { |item| [item["unique_code"], history(40, move: 1)] })
    calls = 0
    screening = screener(leaders).call(candidates: 3, stop: -> { (calls += 1) > 2 })
    assert_equal 2, screening["results"].size
  end

  # --- recording, the watcher and the HTTP view (real database) ------------------------------------

  def with_database
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
    @store.migrate!
    @screens = Lab::LeadScreenStore.new(@store)
    yield
  end

  def run_screening(moves)
    leaders = FakeLeaders.new(moves.keys.map { |code| trader(code) }, moves.transform_values { |move| history(40, move: move) })
    screener(leaders).call(candidates: moves.size)
  end

  def test_the_latest_screening_is_kept_and_its_best_traders_are_chosen
    with_database do
      a, b, c = codes(3)
      assert_nil @screens.latest
      assert_empty @screens.chosen(limit: 10)
      @screens.record(run_screening(a => 2, b => -1))
      id = @screens.record(run_screening(a => 1, b => 3, c => -2))
      latest = @screens.latest
      assert_equal [id, 3, 2], latest.values_at("id", "candidates", "passed")
      assert_equal [[b, true, 1], [a, true, 2], [c, false, nil]], latest["results"].map { |item| item.values_at("unique_code", "passed", "rank") }
      assert_equal "follower_loses", latest["results"].last["reason"]
      assert_equal [b, a], @screens.chosen(limit: 10)
      assert_equal [b], @screens.chosen(limit: 1)
      assert_equal [2, 2, 1], [latest.dig("holdout", "selected", "traders"), latest.dig("holdout", "confirmed"), latest.dig("holdout", "not_selected", "traders")]
      assert_equal [latest["holdout"], 1], @screens.latest(limit: 1).then { |one| [one["holdout"], one["results"].size] }, "the summary covers every trader, whatever the limit"
      assert_equal %w[holdout selection split], (latest["results"].first["metrics"].keys & %w[selection holdout split]).sort, "both parts are kept with the result"
      assert_raises(Lab::ResearchStore::Unavailable, "screenings are append-only") { @store.with { |db| db.exec("DELETE FROM trading_lab.lead_screening_results") } }
    end
  end

  class ScriptedOkx
    attr_reader :calls

    def initialize = @calls = []

    def current_positions(code)
      @calls << code
      { "positions" => [], "complete" => true }
    end
  end

  def test_the_watcher_follows_the_best_of_the_latest_screening_after_its_own_lists
    with_database do
      configured = format("%016X", 900)
      chosen = codes(12)
      @screens.record(run_screening(chosen.to_h { |code| [code, 1] }))
      okx = ScriptedOkx.new
      watcher = Lab::LeadWatcher.new(leaders: [configured], store: Lab::LeadWatchStore.new(@store), okx: okx, interval_seconds: 15,
                                     screened: -> { @screens.chosen(limit: Lab::LeadWatcher::MAX_SCREENED) }, clock: -> { T0 }, log: ->(_) {})
      watcher.cycle
      assert_equal [configured] + @screens.chosen(limit: 10), okx.calls
      failing = Lab::LeadWatcher.new(leaders: [configured], store: Lab::LeadWatchStore.new(@store), okx: okx, interval_seconds: 15,
                                     screened: -> { raise Lab::ResearchStore::Unavailable, "down" }, clock: -> { T0 }, log: ->(_) {})
      assert_equal [configured], failing.targets, "a screening that cannot be read leaves the configured list"
    end
  end

  def test_the_http_view_is_private_and_validated
    with_database do
      app = Lab::HTTPApp.new(token: "test-secret", store: @store)
      call = lambda do |query = "", token = "test-secret"|
        status, _, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/v1/screen/leaders", "QUERY_STRING" => query,
                                   "HTTP_AUTHORIZATION" => "Bearer #{token}", "rack.input" => StringIO.new(""))
        [status, JSON.parse(body.join)]
      end
      assert_equal [200, nil], call.call.then { |status, body| [status, body.dig("data", "screening")] }
      a, b = codes(2)
      @screens.record(run_screening(a => 1, b => -1))
      status, body = call.call("limit=1")
      assert_equal [200, [a]], [status, body.dig("data", "screening", "results").map { |item| item["unique_code"] }]
      assert_equal [1, 1, 1], body.dig("data", "screening", "holdout").then { |held| [held.dig("selected", "traders"), held["confirmed"], held.dig("not_selected", "traders")] }
      assert_equal 401, call.call("", "wrong").first
      assert_equal 422, call.call("limit=0").first
      assert_equal 422, call.call("x=1").first
    end
  end
end

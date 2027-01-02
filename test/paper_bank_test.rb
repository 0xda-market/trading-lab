# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../lib/zero_x_da/trading_lab/paper_bank"
require_relative "../lib/zero_x_da/trading_lab/lead_screener"
require_relative "../lib/zero_x_da/trading_lab/lead_screen_store"
require_relative "../lib/zero_x_da/trading_lab/lead_watcher"
require_relative "../lib/zero_x_da/trading_lab/http_app"

# The bank's rules need no database. Which trades it follows (the screening of the moment, the
# bank's start) runs against a real PostgreSQL named by TRADING_LAB_TEST_DATABASE_URL (it drops and
# rebuilds the trading_lab schema, so point it only at a disposable database).
class PaperBankTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Bank = Lab::PaperBank
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  T0 = Time.utc(2026, 11, 30, 12)
  RULES = { "name" => "test", "started_at" => T0.iso8601, "starting_cash" => "1000", "stake_share" => "0.1", "max_trader_share" => "0.3",
            "fee_bps" => 0, "chosen" => 10 }.freeze

  def quote(bid, ask = bid, status: "fresh")
    { "status" => status, "bid" => bid, "ask" => ask, "last" => bid }
  end

  def trade(id, code: "A", side: "long", entry: quote("100"), exit: quote("110"), at: 60, held: 600, status: "closed", mark: nil, close: nil)
    { "unique_code" => code, "sub_position_id" => id.to_s, "instrument" => "BTC-USDT-SWAP", "side" => side, "status" => status,
      "entry_at" => (T0 + at).iso8601, "exit_at" => held && (T0 + at + held).iso8601, "entry_quote" => entry, "exit_quote" => exit,
      "mark_price" => mark, "close_price" => close }
  end

  def bank(trades, **rules) = Bank.call(RULES.merge(rules.transform_keys(&:to_s)), trades)

  # --- the rules --------------------------------------------------------------------------------

  def test_filter_uses_executable_side_and_counts_missing_leader_prices_separately
    trades = [
      trade(1, entry: quote("100", "100.26")),
      trade(2, side: "short", entry: quote("99.74", "100")),
      trade(3, entry: quote("100.25")),
      trade(4, side: "short", entry: quote("99.75")),
      trade(5, side: "short", entry: quote("110")),
      trade(6, entry: quote("90"))
    ].map { |item| item.merge("open_price" => "100", "unique_code" => item["sub_position_id"]) }
    result = bank(trades + [trade(7), trade(8, entry: nil)])
    assert_equal 7, result["trades_closed"]
    filter = result.fetch("entry_filter")
    assert_equal 4, filter["trades_closed"]
    assert_equal({ "adverse_entry" => 2, "no_leader_entry" => 1, "no_entry_quote" => 1 }, filter["skipped"])
    assert_equal 25, filter["max_adverse_bps"]
  end

  def test_filter_can_miss_profit_or_avoid_losses_and_reuses_freed_capacity
    late = trade(1, exit: quote("110")).merge("open_price" => "99")
    timely = trade(2, at: 61, exit: quote("95")).merge("open_price" => "100")
    result = bank([late, timely], max_trader_share: "0.1")
    assert_equal "1010.0", result["equity"]
    assert_equal "995.0", result.dig("entry_filter", "equity")
    assert_equal "-15.0", result.dig("entry_filter", "equity_delta")
    assert_equal "10.0", bank([late.merge("exit_quote" => quote("90"))]).dig("entry_filter", "equity_delta")
    assert_equal "0.0", bank([timely], fee_bps: 5).dig("entry_filter", "equity_delta")
  end

  def test_a_copy_takes_a_tenth_of_the_bank_and_returns_what_the_market_gave
    result = bank([trade(1)])
    assert_equal ["1010.0", "0.01", "10.0", 1, 1], result.values_at("equity", "return", "realized_pnl", "trades_closed", "wins")
    assert_equal ["100.0", "100.0", "110.0", "10.0"], result["recent_closes"].first.values_at("stake", "entry_price", "exit_price", "pnl")
  end

  def test_a_follower_pays_the_spread_and_the_fee_on_both_sides
    # Buys at the ask 101, sells at the bid 109, 5 bps each way on a 100 USDT stake.
    pnl = BigDecimal(bank([trade(1, entry: quote("100", "101"), exit: quote("109", "110"))], fee_bps: 5)["realized_pnl"])
    units = BigDecimal("99.95") / 101
    expected = (BigDecimal("99.95") + units * 8) - (units * 109 * BigDecimal("0.0005")) - 100
    assert_in_delta expected.to_f, pnl.to_f, 1e-6
    assert_operator pnl, :<, BigDecimal("100") * 8 / 101
  end

  def test_a_short_earns_when_the_price_falls_and_a_copy_never_loses_more_than_its_stake
    assert_equal "10.0", bank([trade(1, side: "short", exit: quote("90"))])["realized_pnl"]
    assert_equal "-100.0", bank([trade(1, side: "short", exit: quote("250"))])["realized_pnl"], "unlevered: the stake is the most it can lose"
  end

  def test_stakes_follow_the_bank_cash_runs_out_and_one_trader_is_capped
    many = (1..12).map { |id| trade(id, code: "T#{id % 4}", at: id, held: nil, status: "open") }
    result = bank(many)
    # 10% of 1000 each at cost: ten copies use the cash; each of 4 traders holds at most 300.
    assert_equal 10, result["open_positions"].size
    assert_equal({ "no_cash" => 2 }, result["skipped"])
    capped = bank((1..4).map { |id| trade(id, at: id, held: nil, status: "open") })
    assert_equal [3, { "trader_cap" => 1 }], [capped["open_positions"].size, capped["skipped"]]
  end

  def test_an_opening_without_a_fresh_quote_or_a_side_is_not_copied
    result = bank([trade(1, entry: quote("100", status: "stale")), trade(2, entry: nil), trade(3, side: nil)])
    assert_equal [0, { "no_entry_quote" => 2, "unknown_side" => 1 }, "1000.0"], result.values_at("trades_closed", "skipped", "equity")
  end

  def test_an_open_copy_is_valued_at_the_traders_mark_and_a_close_without_a_quote_uses_okx_price
    open = bank([trade(1, held: nil, status: "open", mark: "105")])
    assert_equal ["1005.0", "5.0", "0.0", "900.0"], open.values_at("equity", "unrealized_pnl", "realized_pnl", "cash")
    fallback = bank([trade(1, exit: nil, close: "104")])
    assert_equal ["900.0", "0.0", 0], fallback.values_at("cash", "realized_pnl", "trades_closed")
    assert_equal "no_exit_quote", fallback["open_positions"].first["exit_status"]
    pending = bank([trade(1, exit: nil, status: "close_pending", mark: "103")])
    assert_equal [1, "3.0"], [pending["open_positions"].size, pending["unrealized_pnl"]], "no exit price yet: still open at the mark"
    reopened = bank([trade(1, status: "open", mark: "107")])
    assert_equal [0, 1], [reopened["trades_closed"], reopened["open_positions"].size], "a disappearance undone is not an exit"
  end

  def test_the_drawdown_and_the_per_trader_ledger
    trades = [trade(1, code: "A", exit: quote("120"), at: 1, held: 10), trade(2, code: "B", exit: quote("50"), at: 20, held: 10),
              trade(3, code: "A", exit: quote("90"), at: 40, held: 10)]
    result = bank(trades)
    assert_equal [3, 1, 2], result.values_at("trades_closed", "wins", "losses")
    assert_equal %w[A B], result["by_trader"].map { |item| item["unique_code"] }
    assert_operator BigDecimal(result["max_drawdown_realized"]), :>, 0
    # A: +20 on 100, then -10% on 96.9 (a tenth of the 969 the bank held by then).
    assert_equal ["10.31", "-51.0"], result["by_trader"].map { |item| item["pnl"] }.then { |list| [list.first, list.last] }
  end

  # --- which trades a bank follows (real database) -----------------------------------------------

  def with_database
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
    @store.migrate!
    @watch = Lab::LeadWatchStore.new(@store)
    yield
  end

  CHOSEN = "89CB0185A6F9BB72"
  OTHER = "CEB867A1A00B6682"

  def position(id, at)
    { "sub_position_id" => id.to_s, "hidden" => false, "instrument" => "BTC-USDT-SWAP", "side" => "long", "leverage" => "10", "open_price" => "100",
      "size" => "1", "margin" => "10", "mark_price" => "100", "unrealized_pnl" => "0", "opened_at" => (at - 5).iso8601(3), "opened_at_ms" => ((at - 5).to_f * 1000).to_i }
  end

  def screen(code, finished_at)
    result = { "unique_code" => code, "nickname" => "x", "passed" => true, "rank" => 1, "reason" => nil, "score" => "1", "metrics" => {} }
    Lab::LeadScreenStore.new(@store).record("started_at" => finished_at - 60, "finished_at" => finished_at, "options" => {}, "results" => [result])
  end

  def quote_events(events, price)
    quotes = events.to_h { |event| [event.fetch("id"), ["BTC-USDT-SWAP", { "status" => "fresh", "last" => price, "bid" => price, "ask" => price, "fetched_at" => nil }]] }
    @watch.record_quotes(quotes, fallback_at: T0)
  end

  def test_the_bank_follows_only_openings_of_traders_chosen_when_they_happened_after_its_start
    with_database do
      @store.with { |db| db.exec_params("INSERT INTO trading_lab.paper_banks (name, started_at, starting_cash, stake_share, max_trader_share, fee_bps, chosen) VALUES ('test', $1, 1000, 0.1, 0.3, 0, 10)", [(T0 + 100).iso8601]) }
      [CHOSEN, OTHER].each { |code| @watch.observe(code, [], T0, complete: true, misses: {}) }
      # Before the bank starts: not followed.
      quote_events(@watch.observe(CHOSEN, [position(1, T0 + 50)], T0 + 50, complete: true, misses: {}), "100")
      # After the start but before any screening chose the trader: not followed.
      quote_events(@watch.observe(CHOSEN, [position(1, T0 + 50), position(2, T0 + 150)], T0 + 150, complete: true, misses: {}), "100")
      screen(CHOSEN, T0 + 200)
      # Chosen now: followed. The other trader never was.
      quote_events(@watch.observe(CHOSEN, [position(1, T0 + 50), position(2, T0 + 150), position(3, T0 + 250)], T0 + 250, complete: true, misses: {}), "100")
      quote_events(@watch.observe(OTHER, [position(9, T0 + 260)], T0 + 260, complete: true, misses: {}), "100")
      misses = {}
      2.times { |index| quote_events(@watch.observe(CHOSEN, [position(1, T0 + 50), position(2, T0 + 150)], T0 + 300 + index, complete: true, misses: misses), "110") }

      assert_equal 0, Lab::PaperBankStore.new(@store).bank("test")["trades_closed"]
      confirmed = @watch.confirm_close(CHOSEN, { "sub_position_id" => "3", "closed_at" => (T0 + 300).iso8601, "close_price" => "140" }, T0 + 320)
      quote_events([confirmed], "110")
      result = Lab::PaperBankStore.new(@store).bank("test")
      assert_equal [1, "10.0", "1010.0"], result.values_at("trades_closed", "realized_pnl", "equity")
      assert_equal "1010.0", result.dig("entry_filter", "equity")
      assert_equal %w[3], result["recent_closes"].map { |item| item["sub_position_id"] }
      # The screening that chose the trader also stored the name OKX showed for him.
      assert_equal [CHOSEN, "x"], result["by_trader"].first.values_at("unique_code", "nickname")
      @store.with { |db| db.exec("UPDATE trading_lab.trader_facts SET name = 'Decisive-MFI-Herb'") }
      ledger = Lab::PaperBankStore.new(@store).bank("test")["by_trader"].first
      assert_equal ["Decisive-MFI-Herb", "Decisive-MFI-Herb"], [ledger["nickname"], ledger.dig("trader", "name")]
      @store.with { |db| db.exec("DELETE FROM trading_lab.trader_facts") }
      ledger = Lab::PaperBankStore.new(@store).bank("test")["by_trader"].first
      refute ledger.key?("nickname")
      assert_equal [nil, [{ "venue" => "okx", "code" => CHOSEN }]], ledger["trader"].values_at("name", "identities")
      assert_nil Lab::PaperBankStore.new(@store).bank("nope")
      assert_equal [[CHOSEN, "3"]], Lab::PaperBankStore.new(@store).openings("test").last.to_a
      levered, = Lab::PaperBankStore.new(@store).openings("screened-3x")
      assert_equal %w[1000 0.02 3 20 5 10], levered.values_at("starting_cash", "stake_share", "leverage", "max_trader_leverage", "fee_bps", "chosen")
      assert_nil Lab::PaperBankStore.new(@store).bank("screened-3x"), "it cannot be replayed without OKX's history"
      screened = Lab::PaperBankStore.new(@store).bank
      assert_equal ["screened", "1000.0", 10], [screened["name"], screened.dig("rules", "starting_cash"), screened.dig("rules", "chosen")]
    end
  end

  def test_rotation_keeps_an_eligible_trader_until_confirmation
    with_database do
      now = Time.now.utc + 10
      screens = Lab::LeadScreenStore.new(@store)
      @watch.observe(CHOSEN, [], now, complete: true, misses: {})
      screen(CHOSEN, now)
      @watch.observe(CHOSEN, [position(3, now + 1)], now + 1, complete: true, misses: {})
      screen(OTHER, now + 2)
      assert_equal [CHOSEN], screens.outstanding_traders
      misses = {}
      2.times { |i| @watch.observe(CHOSEN, [], now + 3 + i, complete: true, misses: misses) }
      assert_equal [CHOSEN], screens.outstanding_traders
      @watch.confirm_close(CHOSEN, { "sub_position_id" => "3", "closed_at" => (now + 4).iso8601, "close_price" => "110" }, now + 5)
      assert_empty screens.outstanding_traders
    end
  end

  def test_the_http_view_is_private_and_read_only
    with_database do
      app = Lab::HTTPApp.new(token: "test-secret", store: @store)
      call = lambda do |query = "", token = "test-secret"|
        status, _, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/v1/paper/bank", "QUERY_STRING" => query,
                                   "HTTP_AUTHORIZATION" => "Bearer #{token}", "rack.input" => StringIO.new(""))
        [status, JSON.parse(body.join)]
      end
      status, body = call.call
      assert_equal [200, "screened", "1000.0"], [status, body.dig("data", "name"), body.dig("data", "equity")]
      assert_equal 401, call.call("", "wrong").first
      assert_equal 422, call.call("name=x").first
      assert_equal 503, Lab::HTTPApp.new(token: "test-secret", store: nil).call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/v1/paper/bank", "QUERY_STRING" => "",
                                                                             "HTTP_AUTHORIZATION" => "Bearer test-secret", "rack.input" => StringIO.new("")).first
      assert_raises(Lab::ResearchStore::Unavailable, "the rules are immutable") { @store.with { |db| db.exec("UPDATE trading_lab.paper_banks SET starting_cash = 2000") } }
    end
  end
end

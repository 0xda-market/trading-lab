# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../lib/zero_x_da/trading_lab/http_app"

# The arithmetic and the client need no database. The runner uses a real PostgreSQL named by
# TRADING_LAB_TEST_DATABASE_URL. It drops and rebuilds the trading_lab schema, so point it
# only at a disposable database.
class QuantHintsTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Hint = Lab::QuantHint
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  T0 = Time.utc(2026, 12, 29, 17, 20).to_i
  NAME = "BTC-UPDOWN-5MIN-261230-0120-0125"

  def d(text) = BigDecimal(text)
  def closes(step = "10") = Array.new(61) { |i| d("48000") + (i.odd? ? d(step) : 0) }
  def book(up:, down:) = { "up" => up.map { |pair| pair.map { |v| d(v) } }, "down" => down.map { |pair| pair.map { |v| d(v) } } }

  # --- arithmetic -------------------------------------------------------------------------------

  def test_the_chance_follows_the_distance_to_the_opening_price
    assert_in_delta 0.5, Hint.chance(d("48000"), d("48000"), closes), 1e-9
    up = Hint.chance(d("48020"), d("48000"), closes)
    assert_in_delta 1, up + Hint.chance(d("48000"), d("48020"), closes), 1e-9
    # 20 dollars against one-minute moves of 10: the average is 100.5 seconds of variance away.
    assert_in_delta 0.5 * Math.erfc(-Math.log(48_020 / 48_000.0) / Math.sqrt(2) / (Math.log(48_010 / 48_000.0) * Math.sqrt(100.506 / 60))), up, 1e-4
    assert_operator Hint.chance(d("48020"), d("48000"), closes("40")), :<, up
    assert_raises(ArgumentError) { Hint.chance(d("48000"), d("48000"), closes("0")) }
    assert_raises(ArgumentError) { Hint.chance(d("48000"), d("48000"), closes.drop(1)) }
  end

  def test_the_limit_is_the_highest_price_that_leaves_the_edge_after_the_fee
    limit = Hint.limit(d("0.67"))
    assert_equal d("0.6"), limit
    assert_operator d("0.67") - limit - Hint.fee(limit), :>=, Hint::EDGE
    assert_operator d("0.67") - d("0.61") - Hint.fee(d("0.61")), :<, Hint::EDGE
    assert_nil Hint.limit(d("0.05"))
  end

  def test_a_hint_never_costs_more_than_the_stake_and_buys_through_the_book
    choice = Hint.choose(0.67, book(up: [%w[0.52 1], %w[0.5 1], %w[0.7 90]], down: [%w[0.5 100]]))
    assert_equal ["up", "0.6", "1.6"], choice.values_at("side", "limit", "contracts")
    # One at 0.50 and 0.6 at 0.52.
    assert_equal "0.5075", choice["price"]
    contracts, limit = choice.values_at("contracts", "limit").map { |v| d(v) }
    assert_operator contracts * (limit + Hint.fee(limit)), :<=, Hint::STAKE

    assert_nil Hint.choose(0.67, book(up: [%w[0.5 1.5], %w[0.61 90]], down: [%w[0.5 100]])), "not enough within the limit"
    assert_nil Hint.choose(0.5, book(up: [%w[0.51 100]], down: [%w[0.51 100]]))
    assert_equal "down", Hint.choose(0.2, book(up: [%w[0.3 100]], down: [%w[0.6 100]]))["side"]
  end

  def test_the_paper_purchase_uses_the_later_price_and_never_exceeds_the_limit
    hint = { "side" => "up", "limit" => "0.6", "contracts" => "1.6" }
    fill = Hint.fill(hint, book(up: [%w[0.58 5]], down: []))
    assert_equal ["0.58", "0.928"], fill.values_at("price", "cost")
    assert_nil Hint.fill(hint, book(up: [%w[0.61 5]], down: []))
    assert_equal d("1.6") - d("0.928") - d(fill["fee"]), Hint.pnl(hint, fill, "up")
    assert_equal(-d("0.928") - d(fill["fee"]), Hint.pnl(hint, fill, "down"))
  end

  def test_the_forecast_is_compared_with_the_market_and_judged_on_whole_weeks
    # The model says 0.8 and the market 0.7 while Up comes 8 times in 10.
    week = Array.new(Hint::WEEK) { |i| [0.8, 0.7, i % 10 < 8 ? 1 : 0] }
    early = Hint.forecast(week.drop(1))
    assert_nil early["better"], "no verdict before a week is complete"
    assert_equal [2015, 0.16, 0.17], [early["windows"], early["model"].round(3), early["market"].round(3)]
    assert_in_delta(-0.01, early["difference"], 0.001)
    assert_equal "model", Hint.forecast(week)["better"]
    assert_equal "market", Hint.forecast(week.map { |model, market, up| [market, model, up] })["better"]
    assert_equal "no difference", Hint.forecast(week.map { |model, _, up| [model, model, up] })["better"]
    # The unfinished second week changes the scores but not the verdict.
    assert_equal "model", Hint.forecast(week + Array.new(2000) { [0.0, 1.0, 1] })["better"]
    assert_equal({ "windows" => 0, "judged_every" => 2016, "better" => nil }, Hint.forecast([]))
  end

  # --- the public client ------------------------------------------------------------------------

  def client(answers)
    @asked = []
    transport = lambda do |uri|
      @asked << "#{uri.path}?#{uri.query}"
      [200, JSON.generate("code" => "0", "data" => answers.fetch(uri.path))]
    end
    Lab::OkxEventMarket.new(okx: Lab::OkxPublic.new(throttle: { lock: Mutex.new, last_request_at: nil }, min_interval: 0, transport: transport))
  end

  def test_the_client_reads_the_contract_the_book_and_the_result
    market = { "instId" => NAME, "expTime" => ((T0 + 300) * 1000).to_s, "floorStrike" => "48305.4", "outcome" => "2", "settleValue" => "48304.047", "disputed" => false }
    now = Time.at(T0 + 181)
    book = { "ts" => (now.to_i * 1000).to_s, "asks" => [%w[0.41 1 0 1]], "bids" => [%w[0.25 2 0 1]] }
    okx = client(Lab::OkxEventMarket::MARKETS => [market], Lab::OkxEventMarket::BOOKS => [book])
    assert_equal [NAME, d("48305.4")], okx.open(T0 + 300)
    assert_equal({ "up" => [[d("0.41"), d("1")]], "down" => [[d("0.75"), d("2")]] }, okx.asks(NAME, now))
    assert_equal({ "outcome" => "down", "settle" => "48304.047", "strike" => "48305.4" }, okx.result(T0 + 300))
    assert_includes @asked.last, "after=#{(T0 + 300) * 1000 + 1}&limit=1"

    assert_nil okx.result(T0 + 600), "another contract's result is not taken"
    assert_raises(Lab::OkxEventMarket::Invalid) { okx.open(T0 + 600) }
    assert_raises(Lab::OkxEventMarket::Invalid) { okx.asks(NAME, now + 11) }
    [{ "floorStrike" => "0" }, { "floorStrike" => "" }, { "instId" => "BTC-USDT" }].each do |change|
      assert_raises(Lab::OkxEventMarket::Invalid) { client(Lab::OkxEventMarket::MARKETS => [market.merge(change)]).open(T0 + 300) }
    end
    [{ "outcome" => "0" }, { "disputed" => true }].each { |change| assert_nil client(Lab::OkxEventMarket::MARKETS => [market.merge(change)]).result(T0 + 300) }
  end

  def test_the_index_needs_consecutive_finished_minutes
    rows = Array.new(5) { |i| [((T0 + 180 - i * 60) * 1000).to_s, "1", "1", "1", (48_000 + i).to_s, i.zero? ? "0" : "1"] }
    now = Time.at(T0 + 181)
    price, closes = client(Lab::OkxEventMarket::CANDLES => rows).index(3, now)
    assert_equal [d("48000"), [48_003, 48_002, 48_001]], [price, closes.map(&:to_i)]
    [rows.values_at(0, 1, 3, 4), rows.first(3)].each do |broken|
      assert_raises(Lab::OkxEventMarket::Invalid) { client(Lab::OkxEventMarket::CANDLES => broken).index(3, now) }
    end
    assert_raises(Lab::OkxEventMarket::Invalid) { client(Lab::OkxEventMarket::CANDLES => rows).index(3, now + 300) }
  end

  # --- the runner and the route -----------------------------------------------------------------

  class Market
    attr_accessor :up, :outcome, :failure
    attr_reader :calls

    def initialize
      @up, @outcome, @calls = "0.5", "up", []
    end

    def open(finish)
      raise @failure if @failure
      @calls << [:open, finish]
      ["BTC-UPDOWN-5MIN-X", BigDecimal("48000")]
    end

    def index(count, _now) = [BigDecimal("48010"), Array.new(count) { |i| BigDecimal(i.odd? ? "48010" : "48000") }]
    def asks(_instrument, _now) = { "up" => [[BigDecimal("0.95"), BigDecimal("9")], [BigDecimal(@up), BigDecimal("50")]], "down" => [[BigDecimal("0.96"), BigDecimal("9")]] }

    def result(finish)
      @calls << [:result, finish]
      @outcome && { "outcome" => @outcome, "settle" => "48001.0", "strike" => "48000.0" }
    end
  end

  def setup_runner
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
    @store.migrate!
    @market, @errors = Market.new, StringIO.new
    @hints = runner
  end

  def runner = Lab::QuantHints.new(@store, market: @market, now: -> { @time }, logger: @errors)

  def at(seconds)
    @time = Time.at(T0 + seconds)
    @hints.tick
  end

  def data(start, kind) = @store.with { |db| JSON.parse(db.exec_params("SELECT data FROM trading_lab.quant_hints WHERE start = $1 AND kind = $2", [T0 + start, kind]).getvalue(0, 0)) }
  def kinds = @store.with { |db| db.exec("SELECT start - #{T0} AS at, kind FROM trading_lab.quant_hints ORDER BY created_at").map { |r| [r["at"].to_i, r["kind"]] } }

  def test_a_window_is_hinted_filled_and_settled_once_and_in_order
    setup_runner
    at(179)
    assert_empty kinds
    3.times { |i| at(181 + i) }
    hint = @hints.current(@time)
    assert_equal ["bet", "up", "2026-12-29T17:25:00Z"], hint.values_at("status", "side", "ends_at")
    assert_equal ["0.5", "48010.0"], hint.values_at("price", "index"), "the price is the contract's, the index is BTC's"
    refute hint.key?("closes") || hint.key?("asks"), "the evidence stays in the store"
    at(200)
    assert_equal [[0, "hint"]], kinds
    @market.up = "0.55"
    at(202)
    at(299)
    assert_equal 0, @hints.summary(@time).dig("account", "bets")
    assert_nil @hints.current(Time.at(T0 + 300))
    @market.outcome = nil
    at(306)
    assert_equal [[0, "hint"], [0, "later"]], kinds
    @market.outcome = "up"
    at(312)
    at(320)
    assert_equal [[0, "hint"], [0, "later"], [0, "result"]], kinds
    evidence = data(0, "hint")
    assert_equal [61, [%w[0.5 50.0], %w[0.95 9.0]]], [evidence["closes"].size, evidence.dig("asks", "up")]
    assert_equal "0.55", data(0, "later").dig("asks", "up", 0, 0)

    summary = @hints.summary(@time)
    assert_equal [1, 1, 0], summary["account"].values_at("bets", "wins", "unfilled")
    contracts = BigDecimal(hint["contracts"])
    assert_equal contracts - contracts * d("0.55") - (contracts * Hint.fee(d("0.55"))).round(5), d(summary.dig("account", "net_pnl"))
    assert_equal ["0.55", "up"], summary["recent"].first.values_at("paid", "outcome")
    # The middle of 0.50 and 1 - 0.96 against an outcome of 1.
    assert_equal [1, (0.73**2).round(4)], summary["forecast"].values_at("windows", "market")
    assert_equal({ "first" => "2026-12-29T17:20:00Z", "hinted" => 1, "due" => 1 }, summary["windows"])
    assert_raises(Lab::ResearchStore::Unavailable) { @store.with { |db| db.exec("DELETE FROM trading_lab.quant_hints") } }
    assert_empty @errors.string
  end

  def test_a_price_that_ran_away_and_a_restart_are_not_bets
    setup_runner
    at(181)
    @market.up = "0.9"
    at(202)
    at(300 + 181)
    @hints = runner # restarted between the hint and the later look
    at(300 + 202)
    at(700)
    account = @hints.summary(@time)["account"]
    assert_equal [0, 1, "0.0"], account.values_at("bets", "unfilled", "net_pnl")
    @market.up = "0.5"
    at(600 + 181)
    @hints = runner
    at(1000)
    assert_equal [0, 1, 1], @hints.summary(@time)["account"].values_at("bets", "unfilled", "unobserved")
  end

  def test_a_window_without_a_bet_is_recorded_too
    setup_runner
    @market.up = "0.94"
    at(181)
    @market.up = "0.5"
    at(202)
    at(310)
    assert_equal [[0, "hint"], [0, "later"], [0, "result"]], kinds
    assert_equal ["skip", nil, nil], [@hints.current(Time.at(T0 + 182))["status"], data(0, "later")["price"], data(0, "result")["pnl"]]
    summary = @hints.summary(@time)
    assert_equal [0, 0, 1], [summary.dig("account", "bets"), summary.dig("account_without_limit", "bets"), summary.dig("forecast", "windows")]
  end

  def test_two_services_during_a_release_keep_one_hint
    setup_runner
    at(181)
    second = runner
    @market.up = "0.4"
    @time = Time.at(T0 + 182)
    second.tick
    assert_equal "0.5", data(0, "hint")["price"]
    @time = Time.at(T0 + 203)
    second.tick
    assert_equal [[0, "hint"]], kinds, "the other service's hint is not looked at"
    at(203)
    assert_equal "0.4", data(0, "later")["price"]
  end

  def test_a_late_or_failed_window_leaves_no_hint
    setup_runner
    at(186)
    assert_empty kinds
    @market.failure = Lab::OkxPublic::TransientError.new("OKX responded with HTTP 503")
    at(300 + 181)
    assert_empty kinds
    assert_includes @errors.string, "TransientError"
    @market.failure = nil
    at(300 + 183)
    assert_equal [[300, "hint"]], kinds
  end

  def test_the_daily_loss_limit_stops_bets_until_the_next_utc_day
    setup_runner
    @market.outcome = "down"
    8.times do |i|
      at(i * 300 + 181)
      at(i * 300 + 202)
      at(i * 300 + 310)
    end
    summary = @hints.summary(@time)
    assert_equal [true, 8], [summary.dig("today", "paused"), summary.dig("account", "bets")]
    assert_operator d(summary.dig("today", "net_pnl")), :<=, -Hint::DAILY_LOSS
    at(8 * 300 + 181)
    assert_equal "paused", @hints.current(@time)["status"]
    at(8 * 300 + 202)
    at(8 * 300 + 310)
    summary = @hints.summary(@time)
    assert_equal [8, 9], %w[account account_without_limit].map { |name| summary.dig(name, "bets") }
    at(86_400 + 181)
    assert_equal "bet", @hints.current(@time)["status"]
  end

  def test_the_route_needs_the_token_and_the_runner
    hints = Object.new
    def hints.current(_now) = { "status" => "skip" }
    def hints.summary(_now) = { "account" => { "bets" => 0 } }
    call = lambda do |app, token|
      status, _, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/v1/paper/quant/hint", "QUERY_STRING" => "", "HTTP_AUTHORIZATION" => "Bearer #{token}")
      [status, JSON.parse(body.join)]
    end
    app = Lab::HTTPApp.new(token: "test-secret", store: nil, hints: hints)
    status, body = call.call(app, "test-secret")
    assert_equal [200, "skip", 0, true, "1.0"], [status, body.dig("data", "hint", "status"), body.dig("data", "account", "bets"), body.dig("data", "rules", "paper"), body.dig("data", "rules", "stake")]
    assert_equal 401, call.call(app, "wrong").first
    assert_equal 503, call.call(Lab::HTTPApp.new(token: "test-secret", store: nil), "test-secret").first
  end
end

# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require_relative "../lib/zero_x_da/trading_lab/copy_replay"

class CopyReplayTest < Minitest::Test
  def position(id, side, open_price, close_price, opened, closed)
    { "sub_position_id" => id, "instrument" => "BTC-USDT-SWAP", "side" => side,
      "open_price" => open_price, "close_price" => close_price,
      "opened_at_ms" => opened, "closed_at_ms" => closed,
      "opened_at" => "t#{opened}", "closed_at" => "t#{closed}" }
  end

  def replay(positions, options = {})
    ZeroXDA::TradingLab::CopyReplay.call(positions, { "pricing" => "leader" }.merge(options))
  end

  def test_frictionless_long_and_short_match_the_leader_prices
    result = replay([position("1", "long", "100", "110", 1, 2), position("2", "short", "100", "90", 3, 4)],
                    "fee_bps" => "0", "slippage_bps" => "0")
    assert_equal %w[10.0 10.0], result["trades"].map { |trade| trade["pnl"] }
    assert_equal "1020.0", result["equity"]
    assert_equal "20.0", result["baseline_pnl"]
    assert_equal "0.0", result["cost_drag"]
    assert_equal [2, 0], [result["wins"], result["losses"]]
  end

  def test_costs_move_prices_against_the_follower_and_charge_both_sides
    result = replay([position("1", "long", "100", "110", 1, 2)], "fee_bps" => "10", "slippage_bps" => "100")
    trade = result["trades"].first
    assert_equal ["101.0", "108.9"], [trade["entry"], trade["exit"]]
    gross = BigDecimal("100") * (BigDecimal("108.9") / BigDecimal("101") - 1)
    expected = gross - BigDecimal("0.1") - (BigDecimal("100") + gross) * BigDecimal("0.001")
    assert_equal expected.round(8).to_s("F"), trade["pnl"]
    assert_operator BigDecimal(result["cost_drag"]), :>, 0
  end

  def test_rejects_copies_without_free_cash_and_releases_cash_on_close_first
    positions = [position("1", "long", "1", "1", 1, 10), position("2", "long", "1", "1", 2, 10), position("3", "long", "1", "1", 10, 20)]
    result = replay(positions, "starting_cash" => "150", "trade_notional" => "100", "fee_bps" => "0", "slippage_bps" => "0")
    assert_equal 2, result["copied"]
    assert_equal({ "insufficient_cash" => 1 }, result["rejections"])
  end

  def test_exposure_cap_and_loss_floor
    positions = [position("1", "long", "1", "1", 1, 5), position("2", "long", "1", "1", 2, 5)]
    capped = replay(positions, "starting_cash" => "1000", "trade_notional" => "100", "max_exposure" => "0.15")
    assert_equal({ "exposure_cap" => 1 }, capped["rejections"])
    wiped = replay([position("1", "short", "100", "300", 1, 2)], "fee_bps" => "0", "slippage_bps" => "0")
    assert_equal "-100.0", wiped["trades"].first["pnl"]
    assert_equal "900.0", wiped["equity"]
    assert_equal "0.1", wiped["max_drawdown"]
  end

  def test_validation
    assert_raises(ArgumentError) { replay([], "leverage" => "10") }
    assert_raises(ArgumentError) { replay([], "trade_notional" => "2000") }
    assert_raises(ArgumentError) { replay([], "max_exposure" => "2") }
    assert_raises(ArgumentError) { replay([], "fee_bps" => "-1") }
    assert_raises(ArgumentError) { replay([position("1", "flat", "1", "1", 1, 2)]) }
    assert_raises(ArgumentError) { replay([position("1", "long", "0", "1", 1, 2)]) }
    assert_raises(ArgumentError) { replay([{}] * 301) }
    assert_nil replay([])["win_rate"]
  end
  # One-minute aligned, deterministic quote fixtures. The optional experiment
  # is returned alongside the existing unlevered replay, without changing it.
  def adaptive(rows, options = {})
    positions = []
    quotes = {}
    rows.each_with_index do |(side, entry, finish, high, low, start), i|
      at = start || (i + 1) * 120_000
      prices = [entry, finish, high, low].map { |v| BigDecimal(v.to_s) }
      e, f, h, l = prices
      positions << position(i.to_s, side, e, f, at, at + 60_000)
      quotes[i] = { "entry" => [at, e], "exit" => [at + 60_000, f],
                    "path" => [[at, h, l, e]] }
    end
    settings = { "adaptive_leverage" => true, "starting_cash" => "100", "trade_notional" => "10",
                 "fee_bps" => "0", "slippage_bps" => "0", "follower_delay_seconds" => 0 }.merge(options)
    ZeroXDA::TradingLab::CopyReplay.call(positions, settings, { "mark_bar" => "1m", "quotes" => quotes })
  end

  def test_adaptive_short_payoff_and_excursions
    result = adaptive([["short", 100, 99, 100.2, 98]])
    experiment = result.fetch("adaptive_leverage")
    assert_equal 1, experiment["coverage"]["opportunities"]
    trade = experiment["banks"]["fixed_10x"]["trades"].first
    assert_equal "1.0", trade["pnl"]
    assert_equal "0.002", trade["mae"]
    assert_equal "0.02", trade["mfe"]
    assert_equal 1, experiment["banks"]["adaptive"]["trades"].first["leverage"]
    refute experiment["model"]["funding_included"]
  end

  def test_adaptive_uses_only_strictly_earlier_same_side_outcomes
    rows = Array.new(20) { ["short", 100, 99, 100.2, 98] }
    rows << ["long", 100, 101, 102, 99.8]
    rows << ["short", 100, 90, 100.2, 89]
    result = adaptive(rows)["adaptive_leverage"]["banks"]["adaptive"]["trades"]
    assert_equal 1, result[19]["leverage"]
    assert_equal 0, result[20]["decision"]["sample_size"]
    assert_equal 20, result[21]["decision"]["sample_size"]
    assert_equal 3, result[21]["leverage"]
    # Altering a current trade's future outcome cannot alter its leverage.
    rows[-1] = ["short", 100, 110, 110, 99]
    changed = adaptive(rows)["adaptive_leverage"]["banks"]["adaptive"]["trades"].last
    assert_equal result.last["decision"], changed["decision"]
    assert_equal "liquidation_proxy", adaptive([rows.last])["adaptive_leverage"]["banks"]["fixed_10x"]["trades"].first["exit_reason"]
  end

  def test_adaptive_skips_negative_expectancy_but_fixed_bank_trades
    rows = Array.new(21) { ["long", 100, 99, 100, 99] }
    banks = adaptive(rows)["adaptive_leverage"]["banks"]
    assert_equal 20, banks["adaptive"]["closed"]
    assert_equal 1, banks["adaptive"]["skipped"]["nonpositive_expectancy"]
    assert_equal 21, banks["fixed_1x"]["closed"]
  end

  def test_adaptive_rejects_missing_paths_and_uses_same_opportunities
    rows = [["short", 100, 99, 100, 99, 120_000], ["short", 100, 99, 100, 99, 120_000]]
    experiment = adaptive(rows)["adaptive_leverage"]
    assert_equal 1, experiment["coverage"]["excluded"]["overlapping_position"]
    assert experiment["banks"].values.all? { |bank| bank["closed"] == 1 }

    position = position("1", "long", "100", "101", 120_000, 180_000)
    quotes = { "mark_bar" => "1m", "quotes" => { 0 => { "entry" => [120_000, BigDecimal("100")],
                "exit" => [180_000, BigDecimal("101")], "path" => [] } } }
    result = ZeroXDA::TradingLab::CopyReplay.call([position], { "adaptive_leverage" => true, "follower_delay_seconds" => 0 }, quotes)
    assert_equal 1, result["adaptive_leverage"]["coverage"]["excluded"]["incomplete_minute_path"]
    assert_equal 1, result["copied"]
  end

  def test_adaptive_fees_on_short_exit_notional_and_stop_stress
    bank = adaptive([["short", 100, 99, 103, 98]], "fee_bps" => "10")["adaptive_leverage"]["banks"]["fixed_5x"]
    trade = bank["trades"].first
    assert_equal "stop_stress", trade["exit_reason"]
    assert_equal "0.1015", trade["fees"]
    assert_equal "-1.6015", trade["pnl"]
    assert_raises(ArgumentError) { replay([], "adaptive_leverage" => true) }
    assert_raises(ArgumentError) { replay([], "adaptive_leverage" => "true") }
  end

  def test_adaptive_raises_leverage_only_with_enough_earlier_small_excursions
    rows = Array.new(81) { ["short", 100, 99, 100.2, 98] }
    trades = adaptive(rows)["adaptive_leverage"]["banks"]["adaptive"]["trades"]
    assert_equal 39, trades[39]["decision"]["sample_size"]
    assert_equal 3, trades[39]["leverage"]
    assert_equal 5, trades[40]["leverage"]
    assert_equal 79, trades[79]["decision"]["sample_size"]
    assert_equal 5, trades[79]["leverage"]
    assert_equal 10, trades[80]["leverage"]
    assert_equal "0.002", trades[80]["decision"]["mae_p90"]
  end

  def test_adaptive_bank_models_a_liquidation_as_the_full_margin
    rows = Array.new(20) { ["short", 100, 99, 100.2, 98] }
    rows << ["short", 100, 90, 140, 89]
    bank = adaptive(rows)["adaptive_leverage"]["banks"]["adaptive"]
    trade = bank["trades"].last
    assert_equal 3, trade["leverage"]
    assert_equal "liquidation_proxy", trade["exit_reason"]
    assert_equal "-#{trade['margin']}", trade["pnl"]
    assert_equal 1, bank["liquidation_proxies"]
  end

  def test_an_early_exit_reports_excursions_only_through_the_modeled_exit
    at = 120_000
    position = position("0", "long", BigDecimal("100"), BigDecimal("100"), at, at + 180_000)
    path = [[at, BigDecimal("100.5"), BigDecimal("97"), BigDecimal("98")],
            [at + 60_000, BigDecimal("160"), BigDecimal("80"), BigDecimal("100")],
            [at + 120_000, BigDecimal("101"), BigDecimal("99"), BigDecimal("100")]]
    quotes = { "mark_bar" => "1m", "quotes" => { 0 => { "entry" => [at, BigDecimal("100")],
                                                          "exit" => [at + 180_000, BigDecimal("100")], "path" => path } } }
    settings = { "adaptive_leverage" => true, "fee_bps" => "0", "slippage_bps" => "0", "follower_delay_seconds" => 0 }
    trade = ZeroXDA::TradingLab::CopyReplay.call([position], settings, quotes)["adaptive_leverage"]["banks"]["fixed_1x"]["trades"].first
    assert_equal "stop_stress", trade["exit_reason"]
    assert_equal ["0.03", "0.005"], trade.values_at("mae", "mfe")
    assert_equal ["0.2", "0.6"], trade.values_at("signal_mae", "signal_mfe")
  end
  def funded_replay(side: "long", rate: "0.001", mark_low: "100", trade_low: "100", missing: nil)
    lab = ZeroXDA::TradingLab
    at = 1_800_000_000_000
    finish = at + 120_000
    instrument = "BTC-USDT-SWAP"
    client = Object.new
    client.define_singleton_method(:data) do |path, query, rows:, retry_transient:|
      if path == lab::OkxReplayHistory::MARK
        raise "wrong mark range" unless query["after"] == finish.to_s && query["before"] == (at - 1).to_s
        [at, at + 60_000].map do |time|
          [time.to_s, "100", "100", mark_low, "100", missing == :mark ? "0" : "1"]
        end
      else
        raise "wrong funding range" unless query["after"] == finish.to_s
        next [] if missing == :funding
        [at + 60_000, at].map do |time|
          { "instId" => instrument, "fundingTime" => time.to_s, "realizedRate" => rate, "fundingRate" => "0.9" }
        end
      end
    end
    price = BigDecimal("100")
    path = [at, at + 60_000].map { |time| [time, price, BigDecimal(trade_low), price] }
    quotes = { "mark_bar" => "1m", "quotes" => { 0 => { "entry" => [at, price], "exit" => [finish, price], "path" => path } } }
    settings = { "adaptive_leverage" => true, "mark_funding" => true, "starting_cash" => "100",
                 "trade_notional" => "10", "fee_bps" => "0", "slippage_bps" => "0", "follower_delay_seconds" => 0 }
    lab::CopyReplay.new(settings).call([position("1", side, price, price, at, finish)], quotes,
                                       lab::OkxReplayHistory.new(okx: client)).fetch("adaptive_leverage")
  end

  def test_realized_funding_direction_and_boundary
    replay = ZeroXDA::TradingLab::CopyReplay.new("adaptive_leverage" => true, "mark_funding" => true)
    assert_equal 10, replay.select((1..100).to_a).size
    long = funded_replay
    assert_equal "adaptive_leverage_v2", long.fetch("version")
    assert_equal "-0.1", long.dig("banks", "fixed_10x", "net_pnl")
    assert_equal "0.1", funded_replay(side: "short").dig("banks", "fixed_10x", "funding_pnl")
    assert_equal "0.1", funded_replay(rate: "-0.001").dig("banks", "fixed_10x", "net_pnl")
    assert_equal "0.0", funded_replay(trade_low: "97").dig("banks", "fixed_10x", "funding_pnl")
  end

  def test_mark_can_liquidate_without_trade_stop_and_missing_history_is_explicit
    result = funded_replay(mark_low: "89")
    assert_equal 1, result.dig("banks", "fixed_10x", "liquidation_proxies")
    assert_equal "0.0", result.dig("banks", "fixed_10x", "funding_pnl")
    assert_equal 0, result.dig("banks", "fixed_1x", "liquidation_proxies")
    assert_equal 1, funded_replay(missing: :mark).dig("coverage", "excluded", "invalid_mark")
    assert_equal 1, funded_replay(missing: :funding).dig("coverage", "excluded", "missing_funding")
    assert_equal 1, funded_replay(rate: "").dig("coverage", "excluded", "invalid_funding")
    assert_raises(ArgumentError) { ZeroXDA::TradingLab::CopyReplay.new("mark_funding" => true) }
    assert_raises(ArgumentError) { ZeroXDA::TradingLab::CopyReplay.new("mark_funding" => "true") }
  end

  HISTORY = ZeroXDA::TradingLab::OkxReplayHistory

  # A full history as OKX pages it, newest first; `skip` drops one minute.
  def history_client(calls, skip: nil, settlements: [])
    client = Object.new
    client.define_singleton_method(:data) do |path, query, rows:, retry_transient:|
      calls << [path, query]
      last = Integer(query["after"])
      if path == HISTORY::MARK
        first = Integer(query["before"]) + 1
        (first...last).step(60_000).reject { |at| at == skip }.reverse.map { |at| [at.to_s, "1", "1", "1", "1", "1"] }
      else
        settlements.select { |at| at < last }.sort.reverse.first(400).map do |at|
          { "instId" => query["instId"], "fundingTime" => at.to_s, "realizedRate" => "0.0001" }
        end
      end
    end
    client
  end

  def test_history_pages_and_reads_overlapping_minutes_once
    at = 1_800_000_000_000
    calls = []
    history = HISTORY.new(okx: history_client(calls, settlements: [at]))
    assert_equal 250, history.call("BTC-USDT-SWAP", at, at + 250 * 60_000).fetch(:marks).size
    assert_equal 3, calls.count { |path, _| path == HISTORY::MARK }
    history.call("BTC-USDT-SWAP", at + 60_000, at + 260 * 60_000)
    assert_equal 4, calls.count { |path, _| path == HISTORY::MARK }
    history.call("ETH-USDT-SWAP", at, at + 60_000)
    assert_equal 5, calls.count { |path, _| path == HISTORY::MARK }
  end

  def test_funding_pages_back_to_entry
    at = 1_800_000_000_000
    settlements = (0..450).map { |i| at + i * 60_000 }
    history = HISTORY.new(okx: history_client([], settlements: settlements))
    assert_equal settlements[1..449], history.call("BTC-USDT-SWAP", at, at + 450 * 60_000).fetch(:rates).keys.sort
    history = HISTORY.new(okx: history_client([], settlements: settlements.drop(1)))
    assert_equal :missing_funding, history.call("BTC-USDT-SWAP", at, at + 450 * 60_000)
  end

  def test_a_missing_minute_and_an_exceeded_budget_are_explicit
    at = 1_800_000_000_000
    history = HISTORY.new(okx: history_client([], skip: at + 150 * 60_000, settlements: [at]))
    2.times { assert_equal :missing_mark, history.call("BTC-USDT-SWAP", at, at + 250 * 60_000) }
    history = HISTORY.new(okx: history_client([], settlements: [at]), budget: 2)
    assert_raises(ZeroXDA::TradingLab::CopyQuotes::BudgetExceeded) { history.call("BTC-USDT-SWAP", at, at + 250 * 60_000) }
  end

  def test_history_retries_a_transient_failure_and_names_its_stage
    lab = ZeroXDA::TradingLab
    at = 1_800_000_000_000
    attempts = 0
    okx = lab::OkxPublic.new(throttle: { lock: Mutex.new, last_request_at: nil }, min_interval: 0, sleeper: ->(_) {},
                             transport: ->(_) { attempts += 1; [503, ""] })
    error = assert_raises(lab::OkxPublic::TransientError) { HISTORY.new(okx: okx).call("BTC-USDT-SWAP", at, at + 60_000) }
    assert_equal [2, "mark_history"], [attempts, error.diagnostic["stage"]]
  end
end

# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/zero_x_da/trading_lab/levered_paper_bank"

class LeveredPaperBankTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  T0 = Time.utc(2027, 1, 1)
  RULES = { "started_at" => T0.iso8601, "starting_cash" => "1000", "stake_share" => "0.1", "fee_bps" => "0", "leverage" => "3", "max_trader_leverage" => "20" }.freeze

  # Every contract stands at 100 but for the hours a test moves: { contract => { hour => [open, low, high] } }.
  class FakeHistory
    def initialize(moves = {}, funding: {}, missing: nil) = (@moves, @funding, @missing = moves, funding, missing)
    def load(*) = nil
    def maintenance(_name) = BigDecimal("0.005")
    def price(_name, _at) = BigDecimal("110")
    def funding(_name, _from, _to) = @funding
    def minutes(name, _hour) = hours(name)

    def hours(name)
      raise Lab::OkxMarkHistory::Missing if name == @missing
      Hash.new do |_, at|
        open, low, high = @moves.dig(name, (at - T0.to_i * 1000) / 3_600_000) || [100, 100, 100]
        { open: BigDecimal(open.to_s), low: BigDecimal((low || open).to_s), high: BigDecimal((high || open).to_s) }
      end
    end
  end

  # Opened `at` hours after the start and left `held` hours later at `exit`; nil is still open.
  def opening(coin, at, exit: nil, held: 2, leverage: "10", **changes)
    from = T0 + at * 3600
    quote = ->(price) { { "status" => "fresh", "bid" => price, "ask" => price, "last" => price } }
    { "unique_code" => "T", "instrument" => "#{coin}-USDT-SWAP", "status" => exit ? "closed" : "open", "side" => "long", "opening_leverage" => leverage,
      "open_price" => "100", "close_price" => exit, "exchange_opened_at" => from.iso8601, "entry_observed_at" => from.iso8601,
      "exit_observed_at" => exit && (from + held * 3600).iso8601, "entry_quote" => quote.("100"), "exit_quote" => exit && quote.(exit) }.merge(changes.transform_keys(&:to_s))
  end

  def bank(rows, history = FakeHistory.new, hours: 100, **rules)
    Lab::LeveredPaperBank.new(history).call(RULES.merge(rules.transform_keys(&:to_s)), rows, now: T0 + hours * 3600)
  end

  def test_a_stake_earns_three_times_the_move
    result = bank([opening("A", 1, exit: "110")])
    assert_equal [1030.0, 30.0, 1, 1, 0, 0.0], result.values_at("equity", "realized", "closed", "wins", "open", "max_drawdown")
    assert_equal 970.0, bank([opening("A", 1, exit: "110", side: "short")])["equity"]
  end

  def test_fees_are_paid_on_the_whole_position_both_ways
    # 300 in at 0.05%, 330 out at 0.05%
    assert_equal 1029.69, bank([opening("A", 1, exit: "110")], fee_bps: "5")["equity"]
    assert_equal 999.7, bank([opening("A", 1, exit: "100")], fee_bps: "5")["equity"]
  end

  def test_funding_settled_while_in_is_counted
    at = (T0.to_i + 2 * 3600) * 1000
    assert_equal 1027.0, bank([opening("A", 1, exit: "110")], FakeHistory.new(funding: { at => BigDecimal("0.01") }))["equity"]
  end

  def test_an_open_stake_is_valued_at_the_mark
    result = bank([opening("A", 1)], FakeHistory.new({ "A-USDT-SWAP" => { 10 => [110] } }), hours: 10)
    assert_equal [1030.0, 0.0, 1, 1030.0], result.values_at("equity", "realized", "open", "peak")
  end

  def test_a_liquidation_takes_the_stake_and_nothing_else_and_frees_the_coin
    history = FakeHistory.new({ "A-USDT-SWAP" => { 2 => [100, 60, 100] } })
    result = bank([opening("A", 1, exit: "130", held: 5), opening("A", 4, exit: "100")], history)
    assert_equal [900.0, 2, 1, {}], result.values_at("equity", "closed", "liquidated", "skipped")
  end

  def test_one_position_per_coin
    result = bank([opening("A", 1), opening("A", 2, unique_code: "U"), opening("B", 2)])
    assert_equal [2, { "coin_taken" => 1 }], result.values_at("open", "skipped")
  end

  def test_what_is_not_copied_is_counted
    rows = [opening("A", 1, leverage: "25"), opening("A", 1, leverage: nil), opening("A", 1, entry_quote: nil), opening("GONE", 1), opening("B", 1, instrument: "B-USD-SWAP")]
    result = bank(rows, FakeHistory.new(missing: "GONE-USDT-SWAP"))
    assert_equal({ "leverage_above_max" => 1, "leverage_unknown" => 1, "no_entry_quote" => 1, "no_history" => 1, "unsupported_contract" => 1 }, result["skipped"])
    assert_equal [5, 1000.0], result.values_at("openings", "equity")
  end

  def test_a_position_gone_without_a_quote_leaves_at_the_mark
    result = bank([opening("A", 1, exit: "50", exit_quote: nil)])
    assert_equal [1, 1030.0], result.values_at("closed", "equity")
  end

  # Each loses its whole stake, a tenth of the bank, within the hour it is opened in.
  def crash(coin, at) = opening(coin, at, exit: "60", held: 1)

  def test_stakes_shrink_as_the_bank_falls
    history = FakeHistory.new({ "A-USDT-SWAP" => { 1 => [100, 60, 100] }, "B-USDT-SWAP" => { 3 => [100, 60, 100] } })
    result = bank([crash("A", 1), crash("B", 3), opening("C", 5, exit: "110")], history)
    # 1000 - 100; -10%: half of 90; -14.5%: a quarter of 85.5, up 30%.
    assert_equal [861.41, 2, 14.5], result.values_at("equity", "cut_stakes", "max_drawdown")
    assert_equal 834.3, result["without_brakes"]["equity"]
  end

  def test_a_deep_fall_pauses_for_a_week_and_then_plays_small
    history = FakeHistory.new({ "A-USDT-SWAP" => { 1 => [100, 60, 100] } })
    rows = [crash("A", 1), opening("B", 5, exit: "110"), opening("C", 24 * 7, exit: "110"), opening("D", 24 * 7 + 3, exit: "110")]
    result = bank(rows, history, hours: 200, stake_share: "0.2")
    # Out from hour 2 to hour 170; then a quarter of 160, up 30%.
    assert_equal [{ "paused" => 2 }, 812.0, 1], result.values_at("skipped", "equity", "cut_stakes")
  end

  def test_a_quarter_lost_ends_the_bank
    history = FakeHistory.new({ "A-USDT-SWAP" => { 1 => [100, 60, 100] } })
    result = bank([crash("A", 1), opening("B", 24 * 30, exit: "110")], history, hours: 24 * 40, stake_share: "0.25")
    assert_equal [750.0, { "stopped" => 1 }, (T0 + 2 * 3600).iso8601], result.values_at("equity", "skipped", "stopped_at")
    assert_equal 2, result["without_brakes"]["closed"]
  end

  def test_open_losses_count_for_the_brakes_before_they_are_realized
    history = FakeHistory.new({ "A-USDT-SWAP" => (3..9).to_h { |hour| [hour, [75]] } })
    result = bank([opening("A", 1, exit: "100", held: 8), opening("B", 5, exit: "100"), opening("C", 20, exit: "100")], history)
    # Down 75 of 1000 on paper at hour 5, and back at the peak by hour 20.
    assert_equal [1, 7.5, 1000.0], result.values_at("cut_stakes", "max_drawdown", "equity")
  end

  def test_cash_and_coin_wait_for_quotes
    rows = [opening("A", 1, exit: "100", closing_quote_at: (T0 + 3 * 3600 + 10).iso8601),
            opening("A", 3, exit: "110"), opening("B", 5, opening_quote_at: (T0 + 5 * 3600 + 30).iso8601)]
    result = bank(rows, hours: 5)
    assert_equal [1, 0, { "coin_taken" => 1 }], result.values_at("closed", "open", "skipped")
  end

  def test_missing_exit_waits_for_the_next_minute_and_errors_are_local
    row = opening("A", 1, exit: "100", exit_quote: nil, exit_observed_at: (T0 + 7201).iso8601)
    assert_equal 1, bank([row], hours: 2.01)["open"]
    history = FakeHistory.new({ "B-USDT-SWAP" => { 1 => [100, 60, 100] } })
    def history.price(*) = raise(ZeroXDA::TradingLab::OkxPublic::Error, "offline")
    result = bank([row, opening("B", 1, exit: "100", exit_quote: nil)], history)
    assert_equal [1, { "no_history" => 1 }, 900.0], result.values_at("liquidated", "skipped", "equity")
  end

  def test_a_later_crash_cannot_delay_a_conservative_loss
    history = FakeHistory.new({ "A-USDT-SWAP" => { 1 => [100, 60, 100], 3 => [100, 60, 100] } })
    first = opening("A", 1, entry_observed_at: (T0 + 3610).iso8601)
    result = bank([first, opening("B", 2, exit: "110")], history)
    assert_equal [1, 1, 913.5], result.values_at("liquidated", "cut_stakes", "equity")
  end

  def test_simultaneous_exits_do_not_create_a_peak_or_a_pause
    rows = [opening("A", 1, exit: "130"), opening("B", 1, exit: "70"), opening("C", 3, exit: "100")]
    [rows, rows.reverse].each do |order|
      result = bank(order, stake_share: "0.25")
      assert_equal [1000.0, 0.0, 3, {}], result.values_at("peak", "max_drawdown", "closed", "skipped")
    end
  end

  def test_snapshot_hour_is_inside_the_exclusive_history_bound
    history = FakeHistory.new
    def history.load(_name, _from, to) = @loaded_until = to
    def history.loaded_until = @loaded_until
    bank([opening("A", 1)], history, hours: 10)
    assert_equal (T0.to_i + 36_000) * 1000 + 1, history.loaded_until
  end

  def test_the_answer_names_nothing_and_stays_short
    rows = (0...400).map { |index| opening("C#{index % 30}", index, exit: %w[90 104 111][index % 3], unique_code: "TRADER") }
    json = JSON.generate(bank(rows, hours: 500))
    refute_match(/TRADER|USDT/, json)
    assert_operator json.bytesize, :<, 700
  end
end

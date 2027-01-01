# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/zero_x_da/trading_lab/lead_copy_leverage"

class LeadCopyLeverageTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  HOUR = 3_600_000
  MINUTE = 60_000
  NOW = Time.utc(2027, 1, 1, 12, 0, 0)
  DAY = 86_400

  # A market that stands at 100 except where a test moves it.
  class FakeHistory
    attr_reader :loads, :minute_reads

    def initialize(hours: {}, minutes: {}, funding: {}, missing: [])
      @hours, @minutes, @funding, @missing = hours, minutes, funding, missing
      @loads, @minute_reads = [], 0
    end

    def load(*args) = @loads << args
    def hours(name) = @missing.include?(name) ? raise(Lab::OkxMarkHistory::Missing) : candles(@hours)
    def funding(_name, _from, _to) = @funding.transform_values { |rate| BigDecimal(rate) }
    def maintenance(_name) = BigDecimal("0.005")

    def minutes(_name, _hour)
      @minute_reads += 1
      candles(@minutes)
    end

    private

    def candles(moved)
      Hash.new { |_, at| { open: BigDecimal("100"), low: BigDecimal((moved.dig(at, 0) || 100).to_s), high: BigDecimal((moved.dig(at, 1) || 100).to_s) } }
    end
  end

  # Opened at 09:30, left at 11:30. In at 100, out at `exit`.
  ENTERED = Time.utc(2027, 1, 1, 9, 30, 0)

  def copy(trader, exit, leverage: "10", age: 0, **changes)
    quote = ->(price) { { "status" => "fresh", "bid" => price, "ask" => price, "last" => price } }
    at = ENTERED - age
    { "unique_code" => "T#{trader}", "instrument" => "BTC-USDT-SWAP", "status" => "closed", "side" => "long", "opening_leverage" => leverage,
      "open_price" => "100", "close_price" => exit, "exchange_opened_at" => at.iso8601, "entry_observed_at" => at.iso8601,
      "exit_observed_at" => (at + 7200).iso8601, "entry_quote" => quote.("100"), "exit_quote" => quote.(exit) }.merge(changes.transform_keys(&:to_s))
  end

  def ms(hour, minute = 0) = Time.utc(2027, 1, 1, hour, minute).to_i * 1000
  def report(rows, history = FakeHistory.new) = Lab::LeadCopyLeverage.new(history).call(rows, now: NOW)
  def copies(exit, count: 20, **options) = (0...count).map { |index| copy(index % 5, exit, **options) }

  def test_leverage_multiplies_the_move_and_the_fees
    levels = report(copies("102"))["levels"]
    # 2% less two fees of 0.05%
    assert_equal [1.9, 5.7, 19.0], levels.values.map { |level| level["after_fees"] }
    assert_equal [0, 0, 0], levels.values.map { |level| level["liquidated"] }
  end

  def test_a_dip_the_trader_sat_out_takes_the_levered_stake
    history = FakeHistory.new(hours: { ms(10) => [90, 100] })
    levels = report(copies("102"), history)["levels"]
    assert_equal [1.9, 5.7, -100.5], levels.values.map { |level| level["after_fees"] }
    assert_equal [20, 20, 19.0], levels["trader"].values_at("liquidated", "liquidated_but_ended_in_plus", "without_liquidation")
    assert_equal 0, history.minute_reads
  end

  def test_the_stake_is_the_most_a_crash_takes
    levels = report(copies("60"), FakeHistory.new(hours: { ms(10) => [60, 100] }))["levels"]
    assert_equal [-40.1, -100.15, -100.5], levels.values.map { |level| level["after_fees"] }
    assert_equal [-401.0, 0], levels["trader"].values_at("without_liquidation", "liquidated_but_ended_in_plus")
    # A gap at the exit itself cannot take more either.
    assert_equal(-100.5, report(copies("60"))["levels"]["trader"]["after_fees"])
  end

  def test_a_short_dies_of_a_rally
    levels = report(copies("98", side: "short"), FakeHistory.new(hours: { ms(10) => [90, 110] }))["levels"]
    assert_equal [0, 0, 20], levels.values.map { |level| level["liquidated"] }
    assert_equal 0, report(copies("98", side: "short"), FakeHistory.new(hours: { ms(10) => [50, 100] }))["levels"]["trader"]["liquidated"]
  end

  # 10x dies when 1 - 10 * drop is under ten times the price times 0.55%: between 9.49% and 9.51% down.
  def test_the_line_is_the_maintenance_margin_and_the_closing_fee
    at = ->(low) { report(copies("102"), FakeHistory.new(hours: { ms(10) => [low, 100] }))["levels"]["trader"]["liquidated"] }
    assert_equal [0, 20], [at.("90.51"), at.("90.49")]
  end

  def test_what_happened_before_entry_or_after_exit_does_not_count
    hours = { ms(9) => [80, 100], ms(11) => [80, 100] }
    outside = FakeHistory.new(hours: hours, minutes: { ms(9, 29) => [80, 100], ms(11, 30) => [80, 100] })
    assert_equal 0, report(copies("102"), outside)["levels"]["trader"]["liquidated"]
    [ms(9, 30), ms(11, 29)].each do |inside|
      assert_equal 20, report(copies("102"), FakeHistory.new(hours: hours, minutes: { inside => [80, 100] }))["levels"]["trader"]["liquidated"]
    end
  end

  def test_ambiguous_minutes_do_not_count_as_survival
    rows = copies("102", entry_observed_at: (ENTERED + 10).iso8601, exit_observed_at: (ENTERED + 7250).iso8601)
    [ms(9, 30), ms(11, 30)].each do |edge|
      history = FakeHistory.new(hours: { edge / HOUR * HOUR => [80, 100] }, minutes: { edge => [80, 100] })
      assert_equal 20, report(rows, history)["unknown"]["no_history"]
    end
    rows.each { |row| row["exit_observed_at"] = (ENTERED + 50).iso8601 }
    hours = { ms(9) => [80, 100] }
    assert_equal 20, report(rows, FakeHistory.new(hours: hours))["trades"]
    history = FakeHistory.new(hours: hours, minutes: { ms(9, 30) => [80, 100] })
    assert_equal 0, report(rows, history)["trades"]
    history.define_singleton_method(:minutes) { |*| {} }
    assert_equal 0, report(rows, history)["trades"]
  end

  def test_funding_is_paid_on_the_whole_position
    # 0.1% at 10:00; what settles at another time is not his.
    history = FakeHistory.new(funding: { ms(8) => "0.5", ms(10) => "0.001", ms(12) => "0.5" })
    assert_equal [1.8, 5.4, 18.0], report(copies("102"), history)["levels"].values.map { |level| level["after_fees"] }
    assert_equal 2.0, report(copies("98", side: "short"), history)["levels"]["1x"]["after_fees"]
    # Enough of it takes the margin in a market that never moves.
    assert_equal 20, report(copies("100"), FakeHistory.new(funding: { ms(10) => "0.096" }))["levels"]["trader"]["liquidated"]
  end

  def test_every_level_holds_the_same_copies_and_counts_what_is_missing
    rows = copies("102") + [copy(1, "102", leverage: "50"), copy(1, "102", leverage: nil), copy(1, "102", exit_quote: nil),
                            copy(1, "102", instrument: "GONE-USDT-SWAP"), copy(1, "102", instrument: "BTC-USD-SWAP"), copy(1, "102", entry_quote: nil)]
    result = report(rows, FakeHistory.new(missing: ["GONE-USDT-SWAP"]))
    assert_equal({ "leverage_unknown" => 1, "leverage_above_max" => 1 }, result["left_out"])
    assert_equal({ "no_end" => 1, "no_history" => 2 }, result["unknown"])
    assert_equal [20, 5], result.values_at("trades", "traders")
    assert_equal 10.0, result["trader_leverage_median"]
  end

  def test_a_contract_is_loaded_once_for_all_its_copies
    history = FakeHistory.new
    report(copies("102") + [copy(1, "102", age: DAY)], history)
    assert_equal [["BTC-USDT-SWAP", (ENTERED - DAY).to_i * 1000, (ENTERED + 7200).to_i * 1000]], history.loads
  end

  def test_a_long_record_gets_a_verdict_per_level
    rows = (0...12).flat_map { |day| copies("102", count: 5, age: day * DAY) }
    levels = report(rows)["levels"]
    assert_equal ["indicative gain"] * 3, levels.values.map { |level| level["verdict"] }
    json = JSON.generate(report(rows))
    refute_match(/"T\d|BTC/, json)
    assert_operator json.bytesize, :<, 1_100
  end

  def test_an_empty_record
    assert_equal ["too few trades"] * 3, report([])["levels"].values.map { |level| level["verdict"] }
  end
end

class OkxMarkHistoryTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  HOUR = 3_600_000
  START = Time.utc(2027, 1, 1).to_i * 1000
  NAME = "BTC-USDT-SWAP"

  # Serves hours and eight-hourly funding, newest first, the way OKX pages them.
  class FakeOkx
    attr_reader :calls
    attr_accessor :gap, :oldest, :failure

    def initialize = (@calls = 0; @oldest = START - 1000 * HOUR)

    def data(path, query, rows:, retry_transient:)
      @calls += 1
      raise Lab::OkxPublic::UnknownInstrument, "gone" if failure
      return [{ "tier" => "1", "mmr" => "0.004" }] if path.end_with?("tiers")

      before = Integer(query["after"])
      if path.include?("funding")
        times = (oldest...before).step(8 * HOUR).to_a.last(100).reverse
        return times.map { |at| { "instId" => NAME, "fundingTime" => at.to_s, "realizedRate" => "0.0001" } }
      end
      from = [Integer(query["before"]) + 1, oldest].max
      times = (((from + HOUR - 1) / HOUR * HOUR)...before).step(HOUR).to_a.last(300).reverse
      (times - [gap]).map { |at| [at.to_s, "100", "101", "99", "100", "1"] }
    end
  end

  def load(okx, hours: 700, **options)
    Lab::OkxMarkHistory.new(okx: okx, **options).tap { |history| history.load(NAME, START - hours * HOUR + 5, START) }
  end

  def test_pages_back_to_the_entry_and_no_further
    history = load(FakeOkx.new)
    assert_equal [START - 700 * HOUR, START - HOUR], history.hours(NAME).keys.minmax
    assert_equal 700, history.hours(NAME).size
    assert_equal BigDecimal("0.004"), history.maintenance(NAME)
    assert_operator history.funding(NAME, START - 700 * HOUR + 5, START).keys.min, :<=, START - 700 * HOUR + 5
  end

  def test_the_price_of_a_moment_is_its_minutes_open
    okx = Object.new
    okx.define_singleton_method(:data) { |_path, query, **| query["bar"] == "1m" ? [[START.to_s, "100", "101", "99", "100", "1"]] : [] }
    history = Lab::OkxMarkHistory.new(okx: okx)
    assert_equal BigDecimal("100"), history.price(NAME, START + 59_999)
    assert_raises(Lab::OkxMarkHistory::Missing) { history.price(NAME, START + 60_000) }
  end

  def test_what_okx_does_not_serve_is_missing
    gone = FakeOkx.new.tap { |okx| okx.failure = true }
    %i[hours maintenance].each { |part| assert_raises(Lab::OkxMarkHistory::Missing) { load(gone).public_send(part, NAME) } }
    assert_raises(Lab::OkxMarkHistory::Missing) { load(gone).funding(NAME, START - HOUR, START) }
    short = FakeOkx.new.tap { |okx| okx.oldest = START - 10 * HOUR }
    history = load(short)
    assert_raises(Lab::OkxMarkHistory::Missing) { history.funding(NAME, START - 700 * HOUR, START) }
    assert history.funding(NAME, START - 3 * HOUR, START).key?(START - 2 * HOUR)
    gap = FakeOkx.new.tap { |okx| okx.gap = START - 5 * HOUR }
    assert_nil load(gap).hours(NAME)[START - 5 * HOUR]
  end

  def test_missing_settlement_only_invalidates_affected_holdings
    okx = FakeOkx.new
    def okx.data(path, query, **options)
      rows = super
      return rows unless path.include?("funding")
      rows.reject { |row| row["fundingTime"] == (START - 16 * HOUR).to_s }
    end
    history = load(okx)
    assert_raises(Lab::OkxMarkHistory::Missing) { history.funding(NAME, START - 17 * HOUR, START) }
    assert history.funding(NAME, START - HOUR, START)
  end

  def test_the_budget_ends_in_missing_not_in_an_endless_report
    okx = FakeOkx.new
    history = load(okx, budget: 1)
    assert_raises(Lab::OkxMarkHistory::Missing) { history.hours(NAME) }
    assert_equal 1, okx.calls
  end
end

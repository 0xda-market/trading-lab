# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "minitest/autorun"
require_relative "../lib/zero_x_da/trading_lab/quant_replay"

class QuantReplayTest < Minitest::Test
  def setup
    @rows = File.readlines(File.expand_path("../examples/quant-synthetic.jsonl", __dir__)).map { |line| JSON.parse(line) }
  end

  def replay
    ZeroXDA::TradingLab::QuantReplay.call(@rows, holdout_at: 1798386300)
  end

  def test_reproducible_isolated_ledgers_and_tie
    report = replay
    assert_equal report, replay
    assert_equal 4, report["summary"]["holdout"].size
    assert_equal "up", report["windows"].first["outcome"]
    assert_equal "3.29472", report.dig("summary", "development", "raw", "net_pnl")
    assert_equal "-1.70528", report.dig("summary", "holdout", "raw", "net_pnl")
    assert_equal "1.70528", report.dig("summary", "holdout", "raw", "max_drawdown")
  end

  def test_no_future_input_to_prediction_or_limit
    before = replay["windows"].last["models"]
    @rows.last["closing_twap"] = "100005"
    @rows.last["execution"]["up"][0] = "0.34"
    after = replay["windows"].last["models"]
    before.each do |model, row|
      keys = %w[p_up side limit edge]
      assert_equal row.slice(*keys), after[model].slice(*keys)
    end
    assert_equal "unfilled", after["raw"]["status"]
  end

  def test_depth_and_missing_data
    @rows.first["execution"]["up"][1] = "4"
    @rows.last["execution"] = nil
    assert_equal %w[unfilled missing_book], replay["windows"].map { |w| w["models"]["raw"]["status"] }
  end

  def test_reject_late_ticks_stale_books_wrong_rules_and_duplicates
    original = JSON.generate(@rows)
    [->(r) { r[0]["ticks"].last[1] += 500 },
     ->(r) { r[0]["execution"]["source_ms"] -= 2_500 },
     ->(r) { r[0]["execution"]["source_ms"] += 500 },
     ->(r) { r[0]["fee_rate"] = "-1" },
     ->(r) { r[0]["rule"] = "spot" },
     ->(r) { r[1] = r[0] },
     ->(r) { r[0]["resolved_ms"] += 300_000 }].each do |change|
      @rows = JSON.parse(original)
      change.call(@rows)
      assert_raises(ArgumentError) { replay }
    end
  end

  def test_the_decision_waits_for_slow_data_but_not_past_a_second
    row = @rows.first
    last = row["ticks"].last.first * 1000
    row["ticks"].last[1] = last + 900
    row["decision_ms"] = last + 950
    row["decision"].merge!("ms" => last + 940, "source_ms" => last)
    row["execution"].merge!("ms" => last + 1_450, "source_ms" => last)
    assert_equal last + 950, replay["windows"].first["decision_ms"]
    assert_equal "paper_fill", replay["windows"].first.dig("models", "raw", "status")
    row["execution"].merge!("ms" => last + 2_450, "source_ms" => last + 1_000)
    assert_equal "paper_fill", replay["windows"].first.dig("models", "raw", "status")

    original = JSON.generate(@rows)
    { "within a second" => ->(r) { r["decision_ms"] = last + 1_001 },
      "causal interval" => ->(r) { r["ticks"].last[1] = last + 951 },
      "decision book was captured outside" => ->(r) { r["decision"]["ms"] = last + 951 },
      "execution book was captured outside" => ->(r) { r["execution"].merge!("ms" => last + 1_449, "source_ms" => last) } }.each do |reason, change|
      @rows = JSON.parse(original)
      change.call(@rows.first)
      assert_includes assert_raises(ArgumentError) { replay }.message, reason
    end
    @rows = JSON.parse(original)
    @rows.first["execution"]["ms"] = last + 2_451
    assert_includes assert_raises(ArgumentError) { replay }.message, "execution book was captured outside"
  end

  # Closed-form values, computed independently of the replay for the path below.
  PINNED = { "raw" => 0.5600357671914808, "kalman_bs" => 0.516644049547844, "kalman_twap" => 0.5146300123846093 }.freeze

  # Trending path with some reversals, so every model gives a different forecast.
  def set_trend(row)
    price = 99_950
    row["ticks"].each_with_index do |tick, i|
      price += [6, -4, 3, 1, -2][i % 5]
      tick[2] = price.to_s
    end
  end

  def test_forecast_values_on_asymmetric_path
    set_trend(@rows.first)
    p = replay["windows"].first["models"].transform_values { |row| row["p_up"] }
    PINNED.each { |model, value| assert_in_delta value, p[model], 1e-9, model }
    assert_in_delta p["kalman_twap"], p["monte_carlo"], 0.015
  end

  def test_filter_follows_last_tick_without_reversal_noise
    price = 99_990.0
    @rows.first["ticks"].each_with_index { |tick, i| tick[2] = format("%.4f", price += (i / 10).even? ? 2 : -1) }
    p = replay["windows"].first["models"]
    assert_in_delta p["raw"]["p_up"], p["kalman_bs"]["p_up"], 1e-12
  end

  def test_one_sided_quiet_and_missing_books
    @rows.first["decision"]["down"] = nil
    @rows.first["execution"].merge!("down" => nil, "source_ms" => @rows.first["decision"]["source_ms"])
    @rows.last["decision"] = nil
    report = replay
    assert_equal %w[paper_fill missing_decision], report["windows"].map { |w| w["models"]["raw"]["status"] }
    assert_equal({ "missing_decision" => 1 }, report.dig("summary", "holdout", "raw", "statuses"))
    assert_equal 1, report.dig("summary", "holdout", "raw", "forecasts")
  end

  def test_execution_side_without_asks_is_unfilled
    @rows.first["execution"]["up"] = nil
    assert_equal "unfilled", replay["windows"].first["models"]["raw"]["status"]
  end

  def test_missing_windows_are_split_at_the_cutoff
    assert_equal({ "development" => 0, "holdout" => 0 }, replay["missing_windows"])
    row = @rows.last
    row["start"] += 3_000
    row["ticks"].each { |tick| tick[0] += 3_000; tick[1] += 3_000_000 }
    %w[decision execution].each { |key| %w[ms source_ms].each { |clock| row[key][clock] += 3_000_000 } }
    row["resolved_ms"] += 3_000_000
    report = ZeroXDA::TradingLab::QuantReplay.call(@rows, holdout_at: 1798386300 + 900)
    assert_equal({ "development" => 3, "holdout" => 7 }, report["missing_windows"])
  end

  def test_errors_name_the_window_and_reason
    @rows.last["ticks"].each { |tick| tick[2] = "100000" }
    error = assert_raises(ArgumentError) { replay }
    assert_equal "window 2: price has zero variance", error.message
  end
end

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
     ->(r) { r[0]["execution"]["source_ms"] -= 500 },
     ->(r) { r[0]["fee_rate"] = "-1" },
     ->(r) { r[0]["rule"] = "spot" },
     ->(r) { r[1] = r[0] },
     ->(r) { r[0]["resolved_ms"] += 300_000 }].each do |change|
      @rows = JSON.parse(original)
      change.call(@rows)
      assert_raises(ArgumentError) { replay }
    end
  end
end

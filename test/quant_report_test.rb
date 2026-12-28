# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "minitest/autorun"
require "open3"
require "tmpdir"
require_relative "../lib/zero_x_da/trading_lab/quant_report"

class QuantReportTest < Minitest::Test
  Report = ZeroXDA::TradingLab::QuantReport
  ROWS = File.readlines(File.expand_path("../examples/quant-synthetic.jsonl", __dir__)).map { |line| JSON.parse(line) }

  def store(root, name, file, text)
    Dir.mkdir(File.join(root, name.to_s)) unless File.directory?(File.join(root, name.to_s))
    File.write(File.join(root, name.to_s, file), text)
  end

  # The same window moved later by a multiple of 300 seconds.
  def later(row, seconds)
    JSON.parse(JSON.generate(row).gsub(/\b1\d{12}\b/) { |ms| (ms.to_i + seconds * 1000).to_s }
                   .gsub(/\b1\d{9}\b/) { |s| (s.to_i + seconds).to_s })
  end

  def test_one_account_covers_every_recorded_window_and_counts_the_rest
    Dir.mktmpdir do |root|
      rows = [ROWS.first, later(ROWS.last, 900)]
      last = rows.last["start"]
      rows.each { |row| store(root, row["start"], "row.jsonl", "#{JSON.generate(row)}\n") }
      store(root, last - 300, "rejected", "collect-quant: unconfirmed settlement\n")
      store(root, last + 300, "audit.jsonl", "")
      report = Report.call(root)
      # Three windows lie between the two rows and one of them was rejected.
      assert_equal [2, 1, 1, 2], report["windows"].values_at("recorded", "rejected", "unfinished", "absent")
      assert_equal({ "unconfirmed settlement" => 1 }, report["windows"]["rejected_reasons"])
      whole = ZeroXDA::TradingLab::QuantReplay.call(rows).dig("summary", "all")
      report["models"].each do |name, model|
        assert_equal whole[name]["net_pnl"], model["net_pnl"]
        assert_equal ["too few trades", nil], model.values_at("verdict", "luck_range")
      end

      out, status = Open3.capture2(RbConfig.ruby, File.expand_path("../bin/trading-lab", __dir__), "quant-report", root)
      assert status.success?
      assert_equal report, JSON.parse(out)
    end
  end

  def test_verdict_needs_a_range_clear_of_zero
    verdict = ->(trades) { Report.result({}, trades)["verdict"] }
    assert_equal "too few trades", verdict.call([[0.5, 2.5]] * 29)
    assert_equal "above zero", verdict.call([[0.5, 2.5]] * 30)
    assert_equal "below zero", verdict.call([[0.5, -2.5]] * 30)
    assert_equal "within luck", verdict.call([[0.5, 2.5], [0.5, -2.5]] * 20)
    # 2 * 5 shares * sqrt(40 trades * 0.25)
    assert_equal [-31.62, 31.62], Report.result({}, [[0.5, 2.5], [0.5, -2.5]] * 20)["luck_range"]
  end

  # Thirty wins at 95 cents happen by luck in 21% of cases, although their results hardly differ.
  def test_a_run_of_expensive_wins_is_not_an_edge
    result = Report.result({}, [[0.95, 0.24]] * 30)
    assert_equal ["within luck", [-4.74, 19.14]], result.values_at("verdict", "luck_range")
  end

  def test_nothing_recorded_still_reports_the_reasons
    Dir.mktmpdir do |root|
      assert_equal({ "windows" => { "recorded" => 0, "rejected" => 0, "unfinished" => 0, "rejected_reasons" => {} } }, Report.call(root))
      store(root, 300, "rejected", "connection failed: Errno::ETIMEDOUT\n")
      store(root, 600, "rejected", "collect-quant: no index price for second -59\n")
      store(root, 900, "rejected", "collect-quant: no index price for second -58\n")
      store(root, 1200, "audit.jsonl", "")
      out, status = Open3.capture2(RbConfig.ruby, File.expand_path("../bin/trading-lab", __dir__), "quant-report", root)
      assert status.success?
      assert_equal({ "recorded" => 0, "rejected" => 3, "unfinished" => 1,
                     "rejected_reasons" => { "connection failed: Errno::ETIMEDOUT" => 1, "no index price for second -N" => 2 } },
                   JSON.parse(out)["windows"])
    end
  end
end

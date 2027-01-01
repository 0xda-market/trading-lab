# frozen_string_literal: true
# © 2026–2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "json"
require "minitest/autorun"
require "minitest/mock"
require_relative "../lib/zero_x_da/trading_lab/quant_report"

class QuantCheckTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Check = Lab::QuantCheck
  DAY = 86_400

  # A filled bet of five shares without a fee.
  def bet(start, price, won, side: "up", p_up: 0.6)
    other = side == "up" ? "down" : "up"
    pnl = (won ? 5 : 0) - BigDecimal(price) * 5
    { "start" => start, "outcome" => won ? side : other, "market_up" => 0.5,
      "models" => { "m" => { "status" => "paper_fill", "side" => side, "price" => price, "fee" => "0.0", "pnl" => pnl.to_s("F"), "p_up" => p_up } } }
  end

  def test_bets_compare_both_expectations_with_the_wins
    windows = [bet(300, "0.1", false, p_up: 0.2), bet(600, "0.29", true, p_up: 0.4), bet(900, "0.3", false, side: "down", p_up: 0.5),
               bet(1200, "0.7", true, side: "down", p_up: 0.1)]
    skipped = { "start" => 1500, "outcome" => "up", "market_up" => nil, "models" => { "m" => { "status" => "skip", "p_up" => 0.9 } } }
    assert_equal({ "cheap" => [2, 1, 0.6, 1.0], "middle" => [1, 0, 0.5, 0.5], "dear" => [1, 1, 0.9, 0.5] },
                 Check.call(windows + [skipped], "m")["bets"])
  end

  def forecast(chance, market, outcomes)
    windows = outcomes.map { |outcome| { "outcome" => outcome, "market_up" => market, "models" => { "m" => { "p_up" => chance } } } }
    Check.forecast(windows, "m")
  end

  def test_the_forecast_is_judged_against_the_market_on_the_same_windows
    mostly_up = (%w[up] * 9 + %w[down]) * 10
    assert_equal "model is better", forecast(0.9, 0.5, mostly_up)["verdict"]
    assert_equal "market is better", forecast(0.5, 0.9, mostly_up)["verdict"]
    # (0.9 * 0.01 + 0.1 * 0.81) - 0.25
    assert_in_delta(-0.16, forecast(0.9, 0.5, mostly_up)["error_gap"])
    assert_equal "no difference seen", forecast(0.6, 0.4, %w[up down] * 50)["verdict"]
    assert_equal({ "windows" => 29, "verdict" => "too few windows" }, forecast(0.9, 0.5, %w[up] * 29))
    assert_equal({ "windows" => 0, "verdict" => "too few windows" }, forecast(0.9, nil, %w[up] * 90))
  end

  def test_market_expectation_uses_decision_quotes_and_requires_both_sides
    up = bet(300, "0.45", true).merge("market_up" => 0.52)
    down = bet(600, "0.35", true, side: "down").merge("market_up" => 0.62)
    assert_equal 0.9, Check.call([up, down], "m")["bets"]["middle"].last
    down["market_up"] = nil
    assert_nil Check.call([up, down], "m")["bets"]["middle"].last
  end

  def limited(windows)
    account = Check::LimitedAccount.new
    windows.each do |window|
      trade = window.dig("models", "m")
      price = BigDecimal(trade["price"])
      intent = account.admit(window["start"], ["up", price, BigDecimal("0")], 0)
      account.record(0.6, intent, { "up" => [price, 5] }, window["outcome"], 0)
    end
    account.summary
  end

  # Keep decisions fixed while varying only later books and outcomes.
  class FixedReplay < Lab::QuantReplay
    def forecast(*)
      MODELS.to_h { |name| [name, 0.8] }
    end
  end

  def replay(prices)
    template = File.foreach(File.expand_path("../examples/quant-synthetic.jsonl", __dir__)).first
    rows = prices.map.with_index do |price, index|
      offset = index == prices.size - 1 ? DAY : index * 300
      row = JSON.parse(template.gsub(/\b1\d{12}\b/) { |ms| (ms.to_i + offset * 1000).to_s }
                               .gsub(/\b1\d{9}\b/) { |s| (s.to_i + offset).to_s })
      row["decision"]["up"] = ["0.4", "10"]
      row["execution"]["up"] = price && [price, "10"]
      row["fee_rate"] = "0"
      row["closing_twap"] = index == prices.size - 1 ? "100001" : "99999"
      row
    end
    accounts = FixedReplay::MODELS.to_h { |name| [name, Check::LimitedAccount.new] }
    result = FixedReplay.call(rows, limited: accounts)
    [result.dig("summary", "all", "raw"), accounts.fetch("raw").summary]
  end

  def test_limited_account_trades_after_baseline_bankruptcy
    base, capped = replay(["0.4"] * 51)
    assert_equal ["-100.0", 1], [base["net_pnl"], base.dig("statuses", "risk_limit")]
    assert_equal [3, "-1.0", 1], capped.values_at("fills", "net_pnl", "days_ended")
  end

  def test_later_improvement_or_missing_fill_cannot_change_admission
    ["0.18", "0.4", nil].each do |price|
      _, capped = replay(["0.4", "0.4", price, "0.4"])
      assert_equal [3, "-1.0", 1], capped.values_at("fills", "net_pnl", "days_ended")
    end
    _, capped = replay(["0.18", "0.4"])
    assert_equal "2.1", capped["net_pnl"]
  end

  def test_fee_at_limit_can_close_the_day
    account = Check::LimitedAccount.new
    intent = ["up", BigDecimal("0.5"), BigDecimal("0")]
    rate = BigDecimal("0.05")
    account.record(0.8, account.admit(300, intent, rate), { "up" => [BigDecimal("0.48"), 5] }, "down", rate)
    assert_equal "-2.4624", account.summary["net_pnl"]
    assert_nil account.admit(600, intent, rate)
    assert_equal 1, account.summary["days_ended"]
  end

  def test_a_bet_that_could_pass_the_day_limit_ends_that_utc_day_only
    # Two losses of 2 leave 1 for the day. The third bet risks 2, and the cheap one comes too late.
    windows = [bet(300, "0.4", false), bet(600, "0.4", false), bet(900, "0.4", true), bet(1200, "0.1", true), bet(DAY, "0.4", true)]
    assert_equal({ "fills" => 3, "net_pnl" => "-1.0", "max_drawdown" => "4.0", "days_ended" => 1, "stopped_at" => nil },
                 limited(windows))
  end

  def test_exactly_the_day_limit_may_be_lost
    windows = [bet(300, "0.5", false), bet(600, "0.5", false), bet(900, "0.1", true)]
    assert_equal ["-5.0", 1], limited(windows).values_at("net_pnl", "days_ended")
  end

  def test_the_game_stops_for_good_before_it_falls_past_the_peak_limit
    windows = [bet(0, "0.4", true)] + (1..4).flat_map { |day| [bet(day * DAY, "0.4", false), bet(day * DAY + 300, "0.4", false)] }
    windows << bet(9 * DAY, "0.1", true)
    # The peak is 3. Five losses of 2 reach the limit, so the sixth bet is refused and nothing follows.
    assert_equal({ "fills" => 6, "net_pnl" => "-7.0", "max_drawdown" => "10.0", "days_ended" => 0, "stopped_at" => "1970-01-04T00:05:00Z" },
                 limited(windows))
  end

  def test_the_replay_records_the_chance_the_market_gave
    row = JSON.parse(File.foreach(File.expand_path("../examples/quant-synthetic.jsonl", __dir__)).first)
    row["decision"].merge!("up" => ["0.53", "100"], "down" => ["0.49", "100"])
    assert_in_delta 0.52, Lab::QuantReplay.call([row])["windows"].first["market_up"]
    row["decision"]["down"] = nil
    assert_nil Lab::QuantReplay.call([row])["windows"].first["market_up"]
    row["decision"] = nil
    assert_nil Lab::QuantReplay.call([row])["windows"].first["market_up"]
  end

  # infra's job answer keeps the first 4 KiB. Twelve weeks of busy windows must still fit.
  def test_the_report_of_a_long_capture_fits_the_public_answer
    random = Random.new(1)
    trade = lambda do |index|
      price = (random.rand(1..98) / 100.0).to_s
      bet(index * 300, price, random.rand < price.to_f, p_up: random.rand)["models"]["m"].merge("fee" => "0.08739", "pnl" => "-2.68739")
    end
    windows = (1..24_000).map do |index|
      { "start" => index * 300, "outcome" => %w[up down][index % 2], "market_up" => random.rand, "models" => Lab::QuantReplay::MODELS.to_h { |name| [name, trade.call(index)] } }
    end
    statuses = %w[missing_book missing_decision paper_fill risk_limit skip unfilled].to_h { |status| [status, 24_000] }
    summary = { "fills" => 24_000, "wins" => 12_000, "net_pnl" => "-1234.56789", "fees" => "1234.56789", "max_drawdown" => "1234.56789", "statuses" => statuses }
    replay = { "source" => "okx-proxy", "proxy_mismatches" => 2_000, "missing_windows" => { "all" => 500 },
               "summary" => { "all" => Lab::QuantReplay::MODELS.to_h { |name| [name, summary] } }, "windows" => windows }
    reasons = (1..12).to_h { |number| ["connection lost: Errno::ECONNRESET #{number}", 100] }
    report = Lab::QuantReplay.stub(:call, replay) { Lab::QuantReport.report([{ "start" => 300 }, { "start" => 7_200_000 }], reasons, 9, []) }
    assert_operator JSON.generate(report).bytesize, :<=, 4_096
  end
end

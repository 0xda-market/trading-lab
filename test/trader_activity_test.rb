# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/zero_x_da/trading_lab/okx_lead_traders"

class TraderActivityTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  CODE = "757CC8A7D7FAC010"
  DAY = 1_796_140_800_000
  T = 1_796_000_000_000

  def history_row(open_at, close_at, pnl, side: "long", code: CODE)
    { "uniqueCode" => code, "instId" => "BTC-USDT-SWAP", "posSide" => side, "subPos" => "1", "openTime" => open_at.to_s,
      "closeTime" => close_at.to_s, "pnl" => pnl, "pnlRatio" => "0.1", "lever" => "10", "openAvgPx" => "100", "closeAvgPx" => "101" }
  end

  def pnl_rows(final_pnl, final_ratio) = [{ "beginTs" => (DAY - 86_400_000).to_s, "pnl" => "1", "pnlRatio" => "0.01" }, { "beginTs" => DAY.to_s, "pnl" => final_pnl, "pnlRatio" => final_ratio }]

  # `answers` maps a path (and, for pnl, the lastDays code) to rows or an HTTP status.
  def client(answers = {}, requests: [])
    defaults = { "pnl1" => pnl_rows("-5", "-0.02"), "pnl2" => pnl_rows("50", "0.3"), "pnl3" => pnl_rows("90", "0.5"),
                 "history" => [history_row(T + 1_000, T + 2_000, "3"), history_row(T + 5_000, T + 9_000, "-4.5"), history_row(T + 3_000, "", "40")] }
    transport = lambda do |uri|
      query = URI.decode_www_form(uri.query).to_h
      requests << [uri.path, query]
      key = uri.path.end_with?("public-pnl") ? "pnl#{query.fetch('lastDays')}" : "history"
      answer = defaults.merge(answers).fetch(key)
      next [answer, ""] if answer.is_a?(Integer)
      [200, JSON.generate("code" => "0", "msg" => "", "data" => answer)]
    end
    Lab::OkxLeadTraders.new(transport: transport, clock: -> { 0.0 }, sleeper: ->(_) {}, throttle: { lock: Mutex.new, last_request_at: nil })
  end

  def test_the_latest_position_is_the_one_opened_last_with_its_result_in_usdt
    result = client.trader_activity(CODE)
    last = result["last_position"]
    assert_equal ["closed", "-4.5"], [last["status"], last["pnl_usdt"]]
    assert_equal "2026-11-30T00:53:25.000Z", last["opened_at"]
    assert_equal "2026-11-30T00:53:29.000Z", last["closed_at"]
    assert_equal %w[BTC-USDT-SWAP long], last.values_at("instrument", "side")
  end

  def test_a_position_without_a_close_time_is_open_and_has_no_closing_time
    last = client({ "history" => [history_row(T + 9_000, "", "12.5"), history_row(T + 1_000, T + 2_000, "3")] }).trader_activity(CODE)["last_position"]
    assert_equal ["open", nil, "12.5"], last.values_at("status", "closed_at", "pnl_usdt")
  end

  def test_a_net_position_takes_its_side_from_the_sign_of_its_size
    row = history_row(T + 9_000, T + 9_500, "1", side: "net").merge("subPos" => "-2")
    assert_equal "short", client({ "history" => [row] }).trader_activity(CODE)["last_position"]["side"]
  end

  def test_seven_thirty_and_ninety_days_come_from_their_own_okx_windows
    requests = []
    result = client({}, requests: requests).trader_activity(CODE)
    assert_equal({ "7d" => ["-5.0", "-0.02"], "30d" => ["50.0", "0.3"], "90d" => ["90.0", "0.5"] },
                 result["windows"].transform_values { |window| window.values_at("pnl", "pnl_ratio") })
    assert_equal %w[1 2 3], requests.filter_map { |path, query| query["lastDays"] if path.end_with?("public-pnl") }
    assert_equal({}, result["unavailable"])
  end

  def test_without_windows_only_the_latest_position_is_read
    requests = []
    result = client({}, requests: requests).trader_activity(CODE, windows: false)
    assert_nil result["windows"]
    assert_equal 1, requests.size
  end

  def test_a_part_okx_cannot_give_is_nil_and_named_while_the_rest_answers
    result = client({ "pnl2" => 503, "history" => [] }).trader_activity(CODE)
    assert_nil result["windows"]["30d"]
    assert_nil result["last_position"]
    assert_equal ["window_30d"], result["unavailable"].keys
    assert_equal "upstream_unavailable", result["unavailable"]["window_30d"]
    assert_equal "-5.0", result["windows"]["7d"]["pnl"]
  end

  def test_the_share_of_newest_closed_positions_that_ended_in_profit_counts_closed_ones_only
    rows = [history_row(T + 1_000, T + 2_000, "3"), history_row(T + 3_000, T + 4_000, "-1"), history_row(T + 5_000, T + 6_000, "0.5"),
            history_row(T + 7_000, T + 8_000, "0"), history_row(T + 9_000, "", "99")]
    results = client({ "history" => rows }).trader_activity(CODE, windows: false)["recent_results"]
    assert_equal({ "closed" => 4, "wins" => 2, "win_rate" => "0.5" }, results)
  end

  def test_without_any_closed_position_there_is_no_win_rate
    results = client({ "history" => [history_row(T + 9_000, "", "99")] }).trader_activity(CODE, windows: false)["recent_results"]
    assert_equal({ "closed" => 0, "wins" => 0, "win_rate" => nil }, results)
  end

  def test_a_history_okx_cannot_give_leaves_both_the_latest_bet_and_the_share_unavailable
    result = client({ "history" => 503 }).trader_activity(CODE)
    assert_nil result["last_position"]
    assert_nil result["recent_results"]
    assert_equal ["history"], result["unavailable"].keys
    refute_nil result["windows"]["7d"]
  end

  def test_a_position_of_another_trader_is_not_taken_for_this_ones
    result = client({ "history" => [history_row(T + 9_000, T + 9_500, "1", code: "AAAAAAAAAAAAAAAA")] }).trader_activity(CODE)
    assert_nil result["last_position"]
  end

  def test_a_bad_code_is_refused_before_any_request
    requests = []
    assert_raises(ArgumentError) { client({}, requests: requests).trader_activity("../x") }
    assert_empty requests
  end
end

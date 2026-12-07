# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/zero_x_da/trading_lab/weekly_digest"

class WeeklyDigestTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  UNTIL = Time.utc(2026, 12, 14)
  CODES = Array.new(5) { |i| (i + 1).to_s * 16 }.freeze

  class Leaders
    attr_reader :calls

    def initialize(returns:, histories:, boards: {})
      @returns = returns
      @histories = histories
      @boards = boards
      @calls = []
    end

    def ranks(options)
      @calls << [:ranks, options]
      { "traders" => @boards.fetch(options.fetch("sort"), []).map { |code| { "unique_code" => code } } }
    end

    def seven_day_return(code)
      answer(@returns.fetch(code, nil))
    end

    def position_history(code, max_pages:)
      raise "unexpected page limit" unless max_pages == Lab::OkxLeadTraders::MAX_POSITION_PAGES

      answer(@histories.fetch(code))
    end

    private

    def answer(value)
      raise value if value.is_a?(Exception)

      value
    end
  end

  def test_ranks_the_best_by_return_and_the_most_active_by_closes
    returns = { CODES[0] => ret("0.10"), CODES[1] => ret("0.35"), CODES[2] => ret("-0.2"), CODES[3] => ret("0.2"),
                CODES[4] => ret("0.5", as_of: UNTIL + 3600) }
    histories = { CODES[0] => history([-1, -2, 0, -7 * 86_400]), CODES[1] => history([-1], pagination: "page_limit_reached"),
                  CODES[2] => history([-1, -2, -3]), CODES[3] => history([]), CODES[4] => history([-7 * 86_400 - 1]) }
    data = digest(returns, histories).call(codes: CODES, ends_at: UNTIL)

    assert_equal "prism.trading-weekly-digest.v2", data["schema_version"]
    assert_equal %w[2026-12-07T00:00:00.000Z 2026-12-14T00:00:00.000Z], data["window"].values
    assert_equal [CODES[1], CODES[3], CODES[0]], data["best"].map { |row| row["unique_code"] }, "a later as_of and a loss are left out"
    assert_equal [[CODES[0], 3, true], [CODES[2], 3, true], [CODES[1], 1, false]],
                 data["active"].map { |row| row.values_at("unique_code", "closed_count", "complete") }
    assert_equal [5, 0], data.values_at("cohort", "unavailable")
  end

  def test_a_hidden_history_still_shows_the_return_and_only_a_trader_without_both_is_unavailable
    hidden = Lab::OkxLeadTraders::Error.new("OKX error 59269")
    returns = { CODES[0] => ret("0.3"), CODES[1] => hidden }
    histories = { CODES[0] => hidden, CODES[1] => hidden }
    data = digest(returns, histories).call(codes: CODES.take(2), ends_at: UNTIL)
    assert_equal [CODES[0]], data["best"].map { |row| row["unique_code"] }
    assert_empty data["active"]
    assert_equal 1, data["unavailable"]
  end

  def test_without_codes_the_cohort_comes_from_the_leaderboards
    boards = { "pnl_ratio" => [CODES[0], CODES[1]], "pnl" => [CODES[1], CODES[2]], "overview" => [CODES[0]] }
    leaders = Leaders.new(returns: {}, histories: CODES.to_h { |code| [code, history([])] }, boards: boards)
    data = Lab::WeeklyDigest.new(leaders: leaders).call(ends_at: UNTIL)
    assert_equal 3, data["cohort"]
    assert_equal %w[pnl_ratio pnl overview], leaders.calls.map { |call| call[1]["sort"] }
  end

  def test_rate_limit_is_not_an_empty_success
    limited = Lab::OkxLeadTraders::RateLimited.new("limited")
    lab = digest({ CODES[0] => limited }, { CODES[0] => history([]) })
    assert_raises(Lab::OkxLeadTraders::RateLimited) { lab.call(codes: CODES.take(1), ends_at: UNTIL) }
  end

  def test_reviewed_item_requires_a_fresh_absolute_https_source
    lab = digest({}, { CODES[0] => history([]) })
    item = { "title" => "Market update", "url" => "https://example.org/update", "published_at" => "2026-12-13T10:00:00Z" }
    result = lab.call(codes: CODES.take(1), ends_at: UNTIL, news: [item])
    assert_equal item["url"], result["news"].first["url"]
    assert_raises(ArgumentError) { lab.call(codes: CODES.take(1), ends_at: UNTIL, news: [item, item]) }
    %w[http://example.org/update /update].each do |url|
      assert_raises(ArgumentError) { lab.call(codes: CODES.take(1), ends_at: UNTIL, news: [item.merge("url" => url)]) }
    end
    assert_raises(ArgumentError) do
      lab.call(codes: CODES.take(1), ends_at: UNTIL, news: [item.merge("published_at" => "2026-12-14T00:00:00Z")])
    end
  end

  private

  def ret(ratio, as_of: UNTIL - 8 * 3600)
    { "pnl" => "12.5", "pnl_ratio" => ratio, "as_of" => as_of.utc.iso8601(3) }
  end

  def history(offsets, pagination: "exhausted")
    { "coverage" => { "pagination" => pagination },
      "closes" => offsets.map { |seconds| { "closed_at_ms" => (UNTIL.to_i + seconds) * 1000 } } }
  end

  def digest(returns, histories)
    Lab::WeeklyDigest.new(leaders: Leaders.new(returns: returns, histories: histories))
  end
end

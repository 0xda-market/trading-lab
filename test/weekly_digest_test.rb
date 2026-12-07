# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/zero_x_da/trading_lab/weekly_digest"

class WeeklyDigestTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  UNTIL = Time.utc(2026, 12, 14)
  CODES = Array.new(5) { |i| (i + 1).to_s * 16 }.freeze

  def test_uses_half_open_week_and_sums_only_closed_results
    histories = {
      CODES[0] => history([[-7 * 86_400, "2.55"], [-1, "-0.55"], [0, "99"], [-7 * 86_400 - 1, "99"]]),
      CODES[1] => history([[-1, "2.1"]]),
      CODES[2] => history([[-1, "-2"]]),
      CODES[3] => history([[-1, "0"]]),
      CODES[4] => history([])
    }
    data = digest(histories).call(codes: CODES, ends_at: UNTIL)
    assert_equal "prism.trading-weekly-digest.v1", data["schema_version"]
    assert_equal %w[2026-12-07T00:00:00.000Z 2026-12-14T00:00:00.000Z], data["window"].values
    assert_equal [[CODES[1], "2.1", 1], [CODES[0], "2.0", 2]],
                 data["traders"].map { |row| row.values_at("unique_code", "pnl_usdt", "closed_count") }
  end

  def test_omits_missing_or_partial_evidence
    histories = { CODES[0] => history([[-1, nil]]),
                  CODES[1] => history([[-1, "99"]], pagination: "page_limit_reached"),
                  CODES[2] => Lab::OkxLeadTraders::Error.new("unavailable") }
    data = digest(histories).call(codes: CODES.take(3), ends_at: UNTIL)
    assert_empty data["traders"]
    assert_equal %w[missing_pnl partial_history upstream_unavailable], data["omitted_traders"].map { |row| row["reason"] }
  end

  def test_rate_limit_is_not_an_empty_success
    lab = digest(CODES[0] => Lab::OkxLeadTraders::RateLimited.new("limited"))
    assert_raises(Lab::OkxLeadTraders::RateLimited) { lab.call(codes: CODES.take(1), ends_at: UNTIL) }
  end

  def test_reviewed_item_requires_a_fresh_absolute_https_source
    lab = digest(CODES[0] => history([]))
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

  def history(rows, pagination: "exhausted")
    { "coverage" => { "pagination" => pagination },
      "closes" => rows.map { |seconds, pnl| { "closed_at_ms" => (UNTIL.to_i + seconds) * 1000, "pnl_usdt" => pnl } } }
  end

  def digest(histories)
    leaders = Object.new
    leaders.define_singleton_method(:position_history) do |code, max_pages:, include_realized:|
      raise "unsafe fetch" unless max_pages == 1 && include_realized
      result = histories.fetch(code)
      raise result if result.is_a?(StandardError)
      result
    end
    Lab::WeeklyDigest.new(leaders: leaders)
  end
end

# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "minitest/autorun"
require_relative "../lib/zero_x_da/trading_lab/lead_copy_result"

class LeadCopyResultTest < Minitest::Test
  Result = ZeroXDA::TradingLab::LeadCopyResult
  NOW = Time.utc(2027, 1, 2, 12)

  DAY = 86_400

  # The leader enters at 100. The copy enters at the lab's ask 100.5 and leaves at the lab's bid after `held`.
  def position(trader, bid, status: "closed", age: 7200, held: 3600, **changes)
    opened = NOW - age
    { "unique_code" => "T#{trader}", "status" => status, "side" => "long", "open_price" => "100", "close_price" => bid,
      "mark_price" => bid, "last_seen_at" => (NOW - 30).iso8601, "exchange_opened_at" => (opened - 300).iso8601, "entry_observed_at" => opened.iso8601,
      "exchange_closed_at" => (opened + held - 300).iso8601, "exit_observed_at" => (opened + held).iso8601,
      "entry_quote" => { "status" => "fresh", "bid" => "100.4", "ask" => "100.5", "last" => "100.5" },
      "exit_quote" => { "status" => "fresh", "bid" => bid, "ask" => bid, "last" => bid } }.merge(changes.transform_keys(&:to_s))
  end

  # `per_day` openings by five traders on each of `days` days; the block gives the exit price.
  def record(days: 12, per_day: 5, **changes)
    (0...days).flat_map { |day| (0...per_day).map { |index| position(index % 5, yield(day, index), age: 7200 + day * DAY, **changes) } }
  end

  def call(rows, since: NOW - 10_000)
    Result.call(rows, now: NOW, since: since)
  end

  def together(rows) = call(rows)["all"]["together"]

  def test_the_result_shows_what_delay_and_fees_take_from_the_leader
    # The leader made 0.5%, the copy bought and sold at the same price and paid two fees of 0.05%.
    assert_equal({ "trades" => 60, "traders" => 5, "effective_traders" => 5.0, "period_days" => 1, "periods" => 12, "wins" => 0, "leader" => 0.5, "before_fees" => 0.0,
                   "after_fees" => -0.1, "reach" => 0.0, "median" => -0.1, "worst" => -0.1, "verdict" => "indicative loss" }, together(record { "100.5" }))
  end

  def test_losers_kept_open_count_at_a_fresh_mark
    all = call(record { "103" } + (0...20).map { |index| position(index % 5, "90", status: "open") })["all"]
    assert_equal [2.388, nil], all["quoted"].values_at("after_fees", "verdict")
    # 90 / 100.5 - 1, less 0.1%
    assert_equal [-10.548, 0, nil], all["marked"].values_at("after_fees", "wins", "verdict")
    assert_equal(-0.846, all["together"]["after_fees"])
  end

  def test_an_opening_nobody_could_copy_is_left_out_and_never_blocks
    refused = [position(1, "90", entry_quote: nil), position(1, "90", side: nil, entry_quote: nil),
               position(1, "90", exchange_opened_at: (NOW - 90_000).iso8601, status: "open"),
               position(1, "90", entry_quote: { "status" => "fresh", "bid" => "100", "ask" => nil, "last" => "100" })]
    all = call(record { "103" } + refused * 30)["all"]
    assert_equal({ "late_entry" => 30, "no_entry_quote" => 60, "unknown_side" => 30 }, all["not_copyable"])
    assert_equal [60, 2.388, "indicative gain"], all["together"].values_at("trades", "after_fees", "verdict")
  end

  # A stale, future or missing mark is no end, whatever it says. Neither is a mark when the position is gone.
  def test_an_old_mark_is_never_an_end
    unseen = [(NOW - 601).iso8601, (NOW + 1).iso8601, nil].map { |at| position(1, "150", status: "open", last_seen_at: at) }
    unseen << position(1, nil, status: "open")
    gone = %w[closed close_pending close_unconfirmed].map { |status| position(1, "150", status: status, exit_quote: nil) }
    gone << position(1, "150", exit_quote: { "status" => "stale", "bid" => "150", "last" => "150" })
    gone << position(1, "150", exit_quote: { "status" => "fresh", "bid" => nil, "ask" => "150", "last" => "150" })
    all = call(unseen + gone)["all"]
    assert_equal({ "open_out_of_sight" => 4, "gone_without_quote" => 5 }, all["unknown"])
    assert_equal 0, all["together"]["trades"]
  end

  def test_a_follower_leaves_at_the_quote_of_the_news_however_late_or_unconfirmed
    rows = [position(1, "101", status: "close_unconfirmed", close_price: nil), position(1, "101", exchange_closed_at: (NOW - 7100).iso8601, held: 7000)]
    assert_equal [2, 0], [call(rows)["all"]["quoted"]["trades"], call(rows)["all"]["unknown"].values.sum]
  end

  def test_a_wide_book_is_paid_for
    wide = { "status" => "fresh", "bid" => "99.9", "ask" => "102", "last" => "101" }
    assert_equal(-0.697, call(record(exit_quote: wide) { "101" })["all"]["quoted"]["after_fees"])
    # Sold at the bid 100.4, bought back at the ask 102.
    assert_equal(-1.694, call(record(side: "short", exit_quote: wide) { "101" })["all"]["quoted"]["after_fees"])
  end

  def test_unknown_copies_make_the_sign_conditional_on_their_own_average
    lost = ->(count) { (0...count).map { |index| position(index % 5, "90", exit_quote: nil) } }
    # 60 copies made 2.388% each. Three that lost 47.752% each would bring the average of all to zero.
    result = together(record { "103" } + lost.(3))
    assert_equal ["conditional gain", -47.752], result.values_at("verdict", "undone_if_unknown_average")
    assert_equal ["conditional gain", -1.433], together(record { "103" } + lost.(100)).values_at("verdict", "undone_if_unknown_average")
    assert_equal ["conditional loss", 11.95], together(record { "100" } + lost.(3)).values_at("verdict", "undone_if_unknown_average")
  end

  def test_one_rally_is_one_observation_however_many_traders_joined
    rally = (0...200).map { |index| position(index % 20, "110") }
    assert_equal [20, 1, nil, "too few periods"], together(rally).values_at("traders", "periods", "reach", "verdict")
    # Eleven quiet days beside it do not make twelve equal observations.
    quiet = (1..11).map { |day| position(day % 5, "110", age: 7200 + day * DAY) }
    assert_equal [12, "too few periods"], together(rally + quiet).values_at("periods", "verdict")
  end

  # Openings on twelve days that all leave in one shock share it.
  def test_long_overlapping_holdings_make_long_periods
    shared = record { "110" }.map { |row| row.merge("exit_observed_at" => (NOW - 60).iso8601) }
    assert_operator together(shared)["period_days"], :>=, 10
    assert_equal "too few periods", together(shared)["verdict"]
    assert_equal [3, "too few periods"], together(record(days: 24, held: 60 * 3600) { "110" }.drop(15)).values_at("period_days", "verdict")
    assert_equal [3, "indicative gain"], together(record(days: 40, held: 60 * 3600) { "110" }.drop(15)).values_at("period_days", "verdict")
  end

  def test_days_that_disagree_leave_the_result_within_luck
    # Every trader loses on the same days, so the traders alone would show no spread at all.
    assert_equal "within luck", together(record { |day, _| day.even? ? "110" : "93" })["verdict"]
  end

  def test_one_trader_cannot_prove_the_rest
    many = record(per_day: 9) { "110" }.each_with_index { |row, index| row["unique_code"] = index % 9 < 5 ? "T0" : "T#{index % 9}" }
    assert_equal "too few traders", together(many)["verdict"]
    assert_equal "too few trades", together((0...100).map { |index| position(index % 4, "110") })["verdict"]
    assert_equal({ "insufficient_data" => 4, "rarely_misses" => 1 }, call(many)["all"]["trader_verdicts"])
  end

  # The pace of the real record: 40 openings a day, a third of them hidden, some never seen to end.
  def test_a_record_like_the_real_one_reaches_a_verdict
    rows = (0...14).flat_map do |day|
      (0...40).map do |index|
        position(index % 14, (101 + (index + day) % 5).to_s, age: 7200 + day * DAY,
                 entry_quote: (index % 3).zero? ? nil : { "status" => "fresh", "bid" => "100.4", "ask" => "100.5", "last" => "100.5" },
                 exit_quote: index == 1 ? nil : { "status" => "fresh", "bid" => (101 + (index + day) % 5).to_s, "last" => "101" })
      end
    end
    all = call(rows)["all"]
    assert_equal [560, 350, 14, 14, "conditional gain"], [all["openings"], all["together"]["trades"], all["unknown"].values.sum, *all["together"].values_at("periods", "verdict")]
  end

  def test_the_window_holds_the_positions_opened_in_it
    result = call([position(1, "101"), position(2, "101", age: 90_000)])
    assert_equal [1, 2], [result["window"]["openings"], result["all"]["openings"]]
    assert_equal (NOW - 90_000).iso8601, result["all"]["first_opening"]
  end

  def test_an_empty_history_has_no_result
    assert_equal [0, nil, {}], call([])["all"].values_at("openings", "first_opening", "trader_verdicts")
  end

  def test_the_answer_names_no_trader_and_stays_short
    rows = (0...6000).map { |index| position(index % 40, (90 + index % 21).to_s, status: index.odd? ? "open" : "closed", age: 7200 + (index % 90) * DAY) }
    json = JSON.generate(call(rows, since: NOW - 90 * DAY))
    refute_match(/"T\d|100\.5/, json)
    assert_operator json.bytesize, :<, 2_600
  end
end

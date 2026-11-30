# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/zero_x_da/trading_lab/lead_watcher"

# The streak rule needs no database. The watcher that applies it, and what it queues, run against
# a real PostgreSQL named by TRADING_LAB_TEST_DATABASE_URL (it drops and rebuilds the trading_lab
# schema, so point it only at a disposable database).
class LeadLossStreakTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Streak = Lab::LeadLossStreak
  CODE = "CEB867A1A00B6682"
  OTHER = "89CB0185A6F9BB72"
  ALICE = "a" * 64
  BOB = "b" * 64
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  T0 = Time.utc(2026, 11, 28, 12, 0, 0)

  # A closed position as the client returns it; `ratio` is the position's return.
  def close(id, ratio, at: T0 + id * 60)
    { "sub_position_id" => id.to_s, "closed_at_ms" => (at.to_f * 1000).to_i, "closed_at" => at.iso8601(3), "leader_pnl_ratio" => ratio }
  end

  # --- the rule ---------------------------------------------------------------------------

  def test_two_losses_in_a_row_are_a_streak_and_say_what_ended_the_previous_one
    streak = Streak.assess([close(1, "0.4"), close(2, "-0.1"), close(3, "-0.2")], exhausted: false)

    assert_equal 2, streak["losses"]
    assert_equal "1", streak["after"]
    assert_equal %w[-0.2 -0.1], streak["pnl_ratios"]
    assert_equal close(3, "x")["closed_at"], streak["last_closed_at"]
  end

  def test_a_single_loss_or_a_loss_followed_by_a_win_is_no_streak
    assert_nil Streak.assess([close(1, "0.4"), close(2, "-0.1")], exhausted: true)
    assert_nil Streak.assess([close(1, "-0.1"), close(2, "-0.2"), close(3, "0.3")], exhausted: true)
    assert_nil Streak.assess([], exhausted: true)
  end

  def test_a_close_at_exactly_zero_is_not_a_loss_and_ends_the_streak
    assert_nil Streak.assess([close(1, "-0.1"), close(2, "0"), close(3, "-0.2")], exhausted: true)
    assert_nil Streak.assess([close(1, "-0.1"), close(2, "0.0000"), close(3, "-0.2")], exhausted: true)
    assert_equal 2, Streak.assess([close(1, "0"), close(2, "-0.1"), close(3, "-0.2")], exhausted: true)["losses"]
  end

  def test_a_longer_streak_keeps_the_same_identity_and_a_win_starts_a_new_one
    two = Streak.assess([close(1, "0.4"), close(2, "-0.1"), close(3, "-0.2")], exhausted: false)
    three = Streak.assess([close(1, "0.4"), close(2, "-0.1"), close(3, "-0.2"), close(4, "-0.3")], exhausted: false)
    later = Streak.assess([close(1, "0.4"), close(2, "-0.1"), close(3, "-0.2"), close(4, "0.1"), close(5, "-0.1"), close(6, "-0.1")], exhausted: false)

    assert_equal 3, three["losses"]
    assert_equal two["after"], three["after"], "growing from two to three losses is still one streak"
    assert_equal "4", later["after"]
  end

  def test_closes_are_ordered_by_close_time_not_by_the_order_given
    shuffled = [close(3, "-0.2"), close(1, "0.4"), close(2, "-0.1")]

    assert_equal 2, Streak.assess(shuffled, exhausted: false)["losses"]
    # By id the order would be loss, win, loss (no streak); by close time it is win, loss, loss.
    reopened = [close(1, "-0.5", at: T0 + 600), close(2, "0.5", at: T0 + 300), close(3, "-0.1", at: T0 + 900)]
    streak = Streak.assess(reopened, exhausted: true)
    assert_equal 2, streak["losses"]
    assert_equal "2", streak["after"]
  end

  def test_a_streak_whose_start_is_beyond_the_rows_read_is_not_claimed
    losses = (1..4).map { |id| close(id, "-0.1") }

    assert_nil Streak.assess(losses, exhausted: false), "the loss that began it may be older than what was read"
    assert_equal 4, Streak.assess(losses, exhausted: true)["losses"]
    assert_nil Streak.assess(losses, exhausted: true)["after"]
  end

  def test_the_threshold_is_an_integer_of_at_least_one
    assert_equal 1, Streak.assess([close(1, "-0.1")], exhausted: true, threshold: 1)["losses"]
    assert_raises(ArgumentError) { Streak.assess([], exhausted: true, threshold: 0) }
    assert_raises(ArgumentError) { Streak.assess([], exhausted: true, threshold: 1.5) }
  end

  # --- the watcher and the outbox (real database) -------------------------------------------

  class ScriptedOkx
    attr_reader :calls, :history_calls

    def initialize(positions, history)
      @positions = positions
      @history = history
      @calls = []
      @history_calls = []
    end

    def current_positions(code)
      @calls << code
      step = @positions.fetch(code).shift
      raise step if step.is_a?(Exception)
      step
    end

    def position_history(code, max_pages:)
      raise ArgumentError, "one page is enough" unless max_pages == 1
      @history_calls << code
      step = @history.fetch(code).shift
      raise step if step.is_a?(Exception)
      closes = step.map { |row| row.slice("sub_position_id", "closed_at_ms", "closed_at").merge("close_price" => row.fetch("close_price", "101.5")) }
      { "positions" => step, "closes" => closes, "coverage" => { "pagination" => "exhausted" } }
    end
  end

  def open_position(id)
    { "sub_position_id" => id.to_s, "hidden" => false, "instrument" => "BTC-USDT-SWAP", "side" => "long", "leverage" => "20.0",
      "open_price" => "100.0", "size" => "1.0", "margin" => "5.0", "mark_price" => "101.0", "unrealized_pnl" => "1.0",
      "opened_at_ms" => (T0.to_i * 1000) + id, "opened_at" => (T0 + (id / 1000.0)).iso8601(3) }
  end

  def reading(*ids)
    { "positions" => ids.map { |id| open_position(id) }, "complete" => true }
  end

  def with_database
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
    @store.migrate!
    @watch = Lab::LeadWatchStore.new(@store)
    yield
  end

  def follow(owner, code = CODE)
    @store.with do |db|
      db.exec_params("INSERT INTO trading_lab.lead_watch_subscriptions (owner_ref, unique_code, label, created_at) VALUES ($1, $2, 'Trader', $3)",
                     [owner, code, T0.iso8601(6)])
    end
  end

  def notes
    Lab::LeadWatchNotifications.new(@store, clock: -> { T0 + 600 })
  end

  def streaks(owner = nil)
    @store.with do |db|
      db.exec("SELECT owner_ref, unique_code, dedupe_key, payload FROM trading_lab.lead_watch_notifications WHERE kind = 'loss_streak' ORDER BY id")
        .select { |row| owner.nil? || row["owner_ref"] == owner }
    end
  end

  # The trader holds position 1, then 1 is gone for two complete reads (a confirmed disappearance).
  def watcher(okx, log, followed: [CODE])
    clock = (0..200).map { |step| T0 + step * 60 }
    Lab::LeadWatcher.new(leaders: [CODE], store: @watch, okx: okx, interval_seconds: 15, subscribed: -> { followed },
                         clock: -> { clock.shift }, sleeper: ->(_) {}, log: ->(line) { log << line })
  end

  def test_two_losing_closes_are_queued_once_for_every_follower_and_not_again_as_the_streak_grows
    with_database do
      follow(ALICE)
      follow(BOB)
      history = [close(1, "0.4"), close(2, "-0.1"), close(3, "-0.2")]
      okx = ScriptedOkx.new({ CODE => [reading(1), reading(1), reading, reading, reading(4), reading(4), reading, reading] },
                            { CODE => [history, history + [close(4, "-0.3")]] })
      log = []
      lab = watcher(okx, log)
      4.times { lab.cycle }

      assert_equal [ALICE, BOB], streaks.map { |row| row["owner_ref"] }.sort
      row = streaks(ALICE).first
      assert_equal "loss_streak:#{CODE}:1", row["dedupe_key"]
      assert_equal 2, JSON.parse(row["payload"])["losses"]
      assert(log.any? { |line| line.include?("LOSING STREAK 2") })

      4.times { lab.cycle }
      assert_equal 2, streaks.size, "a streak that grows from two losses to three is not announced again"
    end
  end

  def test_a_win_ends_the_streak_and_the_next_two_losses_are_announced_again
    with_database do
      follow(ALICE)
      first = [close(1, "0.4"), close(2, "-0.1"), close(3, "-0.2")]
      second = first + [close(4, "0.2"), close(5, "-0.1"), close(6, "-0.1")]
      okx = ScriptedOkx.new({ CODE => [reading(1), reading, reading, reading(2), reading, reading] }, { CODE => [first, second] })
      lab = watcher(okx, [])
      6.times { lab.cycle }

      assert_equal %W[loss_streak:#{CODE}:1 loss_streak:#{CODE}:4], streaks(ALICE).map { |row| row["dedupe_key"] }
    end
  end

  def test_one_loss_or_a_loss_after_a_win_queues_nothing
    with_database do
      follow(ALICE)
      okx = ScriptedOkx.new({ CODE => [reading(1), reading, reading] }, { CODE => [[close(1, "0.4"), close(2, "-0.1")]] })
      lab = watcher(okx, [])
      3.times { lab.cycle }

      assert_equal 1, okx.history_calls.size
      assert_empty streaks
    end
  end

  def test_a_close_that_is_not_in_the_history_yet_is_awaited_and_then_weighed
    with_database do
      follow(ALICE)
      lagging = [close(1, "0.4"), close(2, "-0.1")]
      published = [close(1, "0.4"), close(2, "-0.1"), close(3, "-0.2")]
      okx = ScriptedOkx.new({ CODE => [reading(3), reading, reading, reading, reading] }, { CODE => [lagging, published] })
      lab = watcher(okx, [])
      3.times { lab.cycle }
      assert_empty streaks, "the close of position 3 is not published yet"
      assert_equal 1, okx.history_calls.size

      lab.cycle
      assert_equal 1, streaks(ALICE).size, "the next read finds it and weighs the streak"
      assert_equal 2, okx.history_calls.size
      lab.cycle
      assert_equal 2, okx.history_calls.size, "once confirmed nothing is awaited"
    end
  end

  def test_a_position_that_never_reaches_the_history_stops_being_awaited
    with_database do
      follow(ALICE)
      history = [close(1, "0.4"), close(2, "-0.1")]
      okx = ScriptedOkx.new({ CODE => [reading(9)] + Array.new(40) { reading } }, { CODE => Array.new(40) { history } })
      log = []
      lab = watcher(okx, log)
      40.times { lab.cycle }

      assert(log.any? { |line| line.include?("position 9 is still not in the public closed history") })
      assert_equal "close_unconfirmed", @watch.positions(unique_code: CODE).first["status"]
      assert_empty @watch.events(kind: "closed"), "nothing about the close is claimed"
      reads = okx.history_calls.size
      lab.cycle
      assert_equal reads, okx.history_calls.size, "nothing is awaited any more, so no further reads"
      assert_empty streaks
    end
  end

  def test_a_failing_history_read_keeps_waiting_and_does_not_mark_the_trader_as_failing
    with_database do
      follow(ALICE)
      history = [close(1, "0.4"), close(2, "-0.1"), close(3, "-0.2")]
      outage = Lab::OkxLeadTraders::Error.new("OKX responded with HTTP 502")
      okx = ScriptedOkx.new({ CODE => [reading(3), reading, reading, reading] }, { CODE => [outage, history] })
      log = []
      lab = watcher(okx, log)
      4.times { lab.cycle }

      assert(log.any? { |line| line.include?("closed history unavailable, will retry") })
      assert_equal "ok", @watch.status(now: T0 + 3600).find { |item| item["unique_code"] == CODE }["last_outcome"]
      assert_equal 1, streaks(ALICE).size, "the close was weighed once the history came back"
    end
  end

  def test_a_trader_nobody_follows_has_its_close_confirmed_but_weighs_no_streak
    with_database do
      history = [close(1, "-0.4"), close(2, "-0.1")]
      okx = ScriptedOkx.new({ CODE => [reading(1), reading, reading, reading] }, { CODE => [history] })
      lab = watcher(okx, [], followed: [])
      4.times { lab.cycle }

      assert_equal 1, okx.history_calls.size, "one read confirms the close, and nothing is awaited after it"
      assert_equal 1, @watch.events(unique_code: CODE, kind: "closed").size
      assert_empty streaks
    end
  end

  def test_a_confirmed_close_keeps_okx_close_time_and_price_and_the_state_says_closed
    with_database do
      priced = close(1, "0.4", at: T0 + 30)
      unpriced = close(2, "0.1", at: T0 + 45).merge("close_price" => nil)
      okx = ScriptedOkx.new({ CODE => [reading(1, 2), reading, reading] }, { CODE => [[priced, unpriced]] })
      log = []
      lab = watcher(okx, log, followed: [])
      3.times { lab.cycle }

      closed = @watch.events(unique_code: CODE, kind: "closed")
      assert_equal %w[1 2], closed.map { |item| item["sub_position_id"] }
      assert_equal ["101.5", nil], closed.map { |item| item["close_price"] }
      assert_equal [(T0 + 30), (T0 + 45)].map { |time| time.strftime("%Y-%m-%d %H:%M:%S") }, closed.map { |item| item["exchange_closed_at"][0, 19] }
      assert_equal ["BTC-USDT-SWAP", "1.0"], closed.first.values_at("instrument", "size"), "a close repeats the last confirmed state"
      refute_equal closed.first["observed_at"][0, 19], closed.first["exchange_closed_at"][0, 19], "the lab's clock is never the close time"
      states = @watch.positions(unique_code: CODE).to_h { |item| [item["sub_position_id"], item] }
      assert_equal [%w[closed 101.5], ["closed", nil]], states.values_at("1", "2").map { |item| item.values_at("status", "close_price") }
      refute_nil states["1"]["close_confirmed_at"]
      assert(log.any? { |line| line.include?("CLOSED #{CODE} BTC-USDT-SWAP 1") && line.include?("exit=101.5") })
      assert(log.any? { |line| line.include?("CLOSED #{CODE} BTC-USDT-SWAP 2") && line.include?("exit=-") })
    end
  end

  def test_a_closed_position_listed_again_is_seen_and_open_without_its_close
    with_database do
      okx = ScriptedOkx.new({ CODE => [reading(1), reading, reading, reading(1)] }, { CODE => [[close(1, "0.1")]] })
      watcher(okx, [], followed: []).tap { |lab| 4.times { lab.cycle } }
      assert_equal %w[baseline disappeared closed seen], @watch.events(unique_code: CODE).map { |item| item["kind"] }
      state = @watch.positions(unique_code: CODE).first
      assert_equal ["open", nil, nil, nil], state.values_at("status", "exchange_closed_at", "close_price", "close_confirmed_at")
    end
  end

  def test_a_pending_close_survives_a_restart_of_the_watcher
    with_database do
      okx = ScriptedOkx.new({ CODE => [reading(1), reading, reading, reading] }, { CODE => [[], [close(1, "0.1")]] })
      watcher(okx, [], followed: []).tap { |lab| 3.times { lab.cycle } }
      assert_equal %w[1], @watch.pending_closes(CODE).keys, "the first history read did not list it yet"
      watcher(okx, [], followed: []).cycle
      assert_empty @watch.pending_closes(CODE)
      assert_equal "closed", @watch.positions(unique_code: CODE).first["status"]
    end
  end

  def test_a_follower_who_unsubscribes_is_no_longer_handed_the_warning
    with_database do
      follow(ALICE)
      follow(BOB)
      history = [close(1, "0.4"), close(2, "-0.1"), close(3, "-0.2")]
      okx = ScriptedOkx.new({ CODE => [reading(1), reading, reading] }, { CODE => [history] })
      lab = watcher(okx, [])
      3.times { lab.cycle }
      notes.unsubscribe(BOB, CODE)

      handed = notes.pending(limit: 100, opening: false)
      assert_equal [ALICE], handed.map { |item| item["owner_ref"] }
      assert_equal "loss_streak", handed.first["kind"]
      assert_equal 2, handed.first["payload"]["losses"]
      assert_equal true, handed.first["subscribed"]
    end
  end
end

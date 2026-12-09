# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../lib/zero_x_da/trading_lab/lead_watcher"
require_relative "../lib/zero_x_da/trading_lab/http_app"

# The Prism feed, schema 2: an opening with its stake and the quote at the moment of the signal,
# a confirmed close with the trader's and the follower's result, and a losing streak, each with the
# trader's record. The eligibility rule needs no database; the rest runs against a real PostgreSQL
# named by TRADING_LAB_TEST_DATABASE_URL (it drops and rebuilds the trading_lab schema).
class PrismFeedV2Test < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Notes = Lab::LeadWatchNotifications
  CODE = "CEB867A1A00B6682"
  ALICE = "a" * 64
  BOB = "b" * 64
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s

  def closed_event(**overrides)
    { "kind" => "closed", "hidden" => false, "side" => "long", "instrument" => "BTC-USDT-SWAP", "exchange_closed_at" => "2026-11-30T12:00:00Z" }.merge(overrides.transform_keys(&:to_s))
  end

  def test_a_close_is_announced_only_while_recent_and_readable
    at = Time.utc(2026, 11, 30, 12, 0, 30)
    assert_equal [true, "fresh"], Notes.closing_eligible(closed_event, observed_at: at)
    assert_equal [true, "fresh"], Notes.closing_eligible(closed_event, observed_at: at - 70), "a close a few seconds ahead of the lab's clock is still fine"
    assert_equal [false, "hidden"], Notes.closing_eligible(closed_event(hidden: "t"), observed_at: at)
    assert_equal [false, "no_side"], Notes.closing_eligible(closed_event(side: nil), observed_at: at)
    assert_equal [false, "no_instrument"], Notes.closing_eligible(closed_event(instrument: nil), observed_at: at)
    assert_equal [false, "no_close_time"], Notes.closing_eligible(closed_event(exchange_closed_at: nil), observed_at: at)
    assert_equal [false, "late"], Notes.closing_eligible(closed_event, observed_at: at + 1800)
    assert_equal [false, "clock_anomaly"], Notes.closing_eligible(closed_event, observed_at: at - 100)
    assert_equal [false, "not_a_close"], Notes.closing_eligible(closed_event(kind: "opened"), observed_at: at)
  end

  # --- the feed (real database) -----------------------------------------------------------------

  class ScriptedOkx
    def initialize(positions, history)
      @positions = positions
      @history = history
    end

    def current_positions(code)
      @positions.fetch(code).shift
    end

    def position_history(code, max_pages:)
      { "positions" => [], "closes" => @history.fetch(code).shift || [], "coverage" => { "pagination" => "exhausted" } }
    end
  end

  class ScriptedQuotes
    def initialize(prices)
      @prices = prices
    end

    def quotes(instruments, refresh: false)
      price = @prices.shift
      instruments.uniq.to_h do |name|
        [name, { "status" => "fresh", "reason" => nil, "last" => price, "bid" => price, "ask" => (BigDecimal(price) + 1).to_s("F"),
                 "exchange_updated_at" => Time.now.utc.iso8601(3), "fetched_at" => Time.now.utc.iso8601(3) }]
      end
    end
  end

  def with_database
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
    @store.migrate!
    @watch = Lab::LeadWatchStore.new(@store)
    @store.with do |db|
      [ALICE, BOB].each do |owner|
        db.exec_params("INSERT INTO trading_lab.lead_watch_subscriptions (owner_ref, unique_code, label, created_at) VALUES ($1, $2, 'Trader', now() - interval '1 hour')", [owner, CODE])
      end
    end
    yield
  end

  def open_position(id, **overrides)
    { "sub_position_id" => id.to_s, "hidden" => false, "instrument" => "BTC-USDT-SWAP", "side" => "long", "leverage" => "10", "open_price" => "100",
      "size" => "2", "margin" => "20", "mark_price" => "100", "unrealized_pnl" => "0", "opened_at" => (@base + 20).iso8601(3), "opened_at_ms" => ((@base + 20).to_f * 1000).to_i }
      .merge(overrides.transform_keys(&:to_s))
  end

  def reading(*positions)
    { "positions" => positions, "complete" => true }
  end

  # One position opens at base + 20 s (seen at base + 30), is gone at base + 90 and its close
  # (OKX time base + 85) is confirmed in the same cycle. Times are near now: the feed has a window.
  # `opened` runs once the position has been listed twice and is still open, as a consumer that
  # delivered the opening would.
  def run_trade(base:, quotes: ScriptedQuotes.new(%w[101 120 121]), history: [{ "sub_position_id" => "1", "closed_at_ms" => 0, "closed_at" => nil, "close_price" => "112" }],
                mark: "100", opened: nil)
    @base = base
    okx = ScriptedOkx.new({ CODE => [reading, reading(open_position(1)), reading(open_position(1, mark_price: mark)), reading, reading] },
                          { CODE => [history.map { |row| row.merge("closed_at_ms" => ((base + 85).to_f * 1000).to_i, "closed_at" => (base + 85).iso8601(3)) }] })
    @now = base
    lab = Lab::LeadWatcher.new(leaders: [CODE], store: @watch, okx: okx, quotes: quotes, interval_seconds: 15, subscribed: -> { [CODE] },
                               clock: -> { @now }, sleeper: ->(_) {}, log: ->(_) {})
    [0, 30, 60, 75, 90].each do |offset|
      @now = base + offset
      lab.cycle
      opened&.call if offset == 60
    end
  end

  def app
    Lab::HTTPApp.new(token: "test-secret", store: @store, market_quotes: ScriptedQuotes.new([]))
  end

  def call(method, path, query: "", body: nil, close_version: nil)
    status, _, output = app.call("REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => query, "HTTP_AUTHORIZATION" => "Bearer test-secret",
                                 "HTTP_X_TRADING_WATCH_CLOSE_VERSION" => close_version, "CONTENT_TYPE" => "application/json", "rack.input" => StringIO.new(body.to_s))
    [status, JSON.parse(output.join)]
  end

  def feed(schema: 2, close_version: "2")
    status, body = call("GET", "/v1/watch/prism-notifications", query: schema ? "schema=#{schema}" : "", close_version: close_version)
    assert_equal 200, status
    body.dig("data", "notifications")
  end

  AVATAR = "https://static.okx.com/cdn/okex/users/headimages/20261205/a7c73d48".freeze

  def kept_profile(nickname: "OKX Nick", avatar: AVATAR)
    @store.with do |db|
      Lab::Traders.remember(db, venue: "okx", code: CODE, source: "okx", name: nickname, avatar: avatar, seen_at: Time.now.utc)
    end
  end

  def named(kind)
    feed.select { |item| item.dig("artifact", "artifact_kind") == kind && item["owner_ref"] == ALICE }.map { |item| item.dig("artifact", "payload") }
  end

  def test_every_card_names_the_trader_by_the_owners_label_and_carries_the_okx_picture
    with_database do
      kept_profile
      run_trade(base: Time.now.utc - 100)
      payloads = named("trading.lead-opening") + named("trading.lead-close")
      refute_empty payloads
      payloads.each do |payload|
        assert_equal "Trader", payload["owner_label"]
        trader = payload.fetch("trader")
        assert_equal ["OKX Nick", AVATAR, [{ "venue" => "okx", "code" => CODE }]], trader.values_at("name", "avatar", "identities")
        assert_match(/\A[1-9]\d*\z/, trader["id"])
      end
      assert_equal 1, payloads.map { |payload| payload.dig("trader", "id") }.uniq.size, "one trader, one entity"
    end
  end

  def test_a_label_that_is_only_the_code_gives_way_to_the_okx_nickname
    with_database do
      kept_profile
      @store.with { |db| db.exec_params("UPDATE trading_lab.lead_watch_subscriptions SET label = $1", [CODE]) }
      run_trade(base: Time.now.utc - 100)
      payloads = named("trading.lead-opening") + named("trading.lead-close")
      assert_equal [[nil, "OKX Nick"]], payloads.map { |payload| [payload["owner_label"], payload.dig("trader", "name")] }.uniq
    end
  end

  def test_a_trader_nobody_has_named_is_still_one_entity_without_a_name
    with_database do
      @store.with { |db| db.exec_params("UPDATE trading_lab.lead_watch_subscriptions SET label = $1", [CODE]) }
      run_trade(base: Time.now.utc - 100)
      (named("trading.lead-opening") + named("trading.lead-close")).each do |payload|
        assert_nil payload["owner_label"]
        assert_equal [nil, nil, [{ "venue" => "okx", "code" => CODE }]], payload["trader"].values_at("name", "avatar", "identities")
        refute payload.key?("trader_name")
      end
    end
  end

  def test_the_opening_carries_the_stake_the_quote_at_the_signal_and_the_slippage_against_the_traders_entry
    with_database do
      run_trade(base: Time.now.utc - 100)
      opening = feed.find { |item| item.dig("artifact", "artifact_kind") == "trading.lead-opening" && item["owner_ref"] == ALICE }
      payload = opening.dig("artifact", "payload")
      assert_equal "trading-lab-lead-opening-#{opening['notification_id']}", opening.dig("artifact", "artifact_id")
      assert_equal ["trading-lab.lead-opening.v2", "OKX", CODE, "BTC-USDT-SWAP", "long"], payload.values_at("schema_version", "venue", "trader_code", "instrument", "side")
      assert_equal({ "leverage" => "10.0", "margin" => "20.0", "size" => "2.0", "open_price" => "100.0" }, payload["stake"])
      quote = payload["quote"]
      assert_equal ["fresh", "101.0", "102.0", "102.0", "200.0"], quote.values_at("status", "bid", "ask", "entry_price", "entry_slippage_bps")
      # The record is read when the opening is handed out, so here it already counts the closed trade.
      assert_equal ["insufficient_data", 1], payload["trader_record"].values_at("verdict", "trades_measured")
      refute_includes JSON.generate(opening["artifact"]), ALICE
    end
  end

  def test_the_close_carries_the_price_at_which_the_opening_reached_that_owner
    with_database do
      deliver = lambda do
        openings = feed.select { |item| item.dig("artifact", "artifact_kind") == "trading.lead-opening" }
        acks = openings.map { |item| { "id" => item.fetch("notification_id"), "outcome" => item["owner_ref"] == ALICE ? "sent" : "undeliverable" } }
        assert_equal 200, call("POST", "/v1/watch/prism-notifications/acks", body: { acks: acks }.to_json).first
      end
      run_trade(base: Time.now.utc - 100, mark: "104", opened: deliver)
      closes = feed.select { |item| item.dig("artifact", "artifact_kind") == "trading.lead-close" }
      # Bob's opening never reached him, so only Alice is told of the close; she heard of it at 104.
      assert_equal [ALICE], closes.map { |item| item["owner_ref"] }
      delivery = closes.first.dig("artifact", "payload", "at_delivery")
      assert_equal "104.0", delivery.fetch("mark_price")
      assert_in_delta @base + 60, Time.parse(delivery.fetch("observed_at")), 1
    end
  end

  def test_the_close_carries_both_results_and_the_traders_record_including_it
    with_database do
      run_trade(base: Time.now.utc - 100)
      closes = feed.select { |item| item.dig("artifact", "artifact_kind") == "trading.lead-close" }
      assert_equal [ALICE, BOB], closes.map { |item| item["owner_ref"] }.sort
      payload = closes.first.dig("artifact", "payload")
      assert_equal "trading-lab-lead-close-#{closes.first['notification_id']}", closes.first.dig("artifact", "artifact_id")
      assert_equal ["trading-lab.lead-close.v2", "BTC-USDT-SWAP", "long", "112.0", "65"], payload.values_at("schema_version", "instrument", "side", "close_price", "held_seconds")
      assert_equal({ "leverage" => "10.0", "margin" => "20.0", "size" => "2.0", "open_price" => "100.0" }, payload["stake"])
      # Leader: 112/100 - 1; follower: in at the ask 102, out at the bid 120, minus 10 bps in fees.
      assert_equal ["0.12", "1.2", "0.175471", nil], payload.values_at("trader_return", "trader_return_levered", "follower_return", "follower_unmeasured_reason")
      assert_equal ["insufficient_data", 1], payload["trader_record"].values_at("verdict", "trades_measured")
      assert_equal Time.parse(closes.first["expires_at"]), Time.parse(payload["observed_at"]) + 900
      assert payload.key?("at_delivery")
      assert_nil payload["at_delivery"], "an opening not yet acknowledged as sent tells no price at delivery"
      legacy = feed(close_version: nil).find { |item| item.dig("artifact", "artifact_kind") == "trading.lead-close" }.dig("artifact", "payload")
      assert_equal "trading-lab.lead-close.v1", legacy["schema_version"]
      refute legacy.key?("at_delivery")
    end
  end

  def test_a_close_of_a_position_the_lab_never_saw_open_is_not_announced
    with_database do
      @base = Time.now.utc - 100
      okx = ScriptedOkx.new({ CODE => [reading(open_position(1)), reading(open_position(1)), reading, reading] },
                            { CODE => [[{ "sub_position_id" => "1", "closed_at_ms" => ((@base + 80).to_f * 1000).to_i, "closed_at" => (@base + 80).iso8601(3), "close_price" => "90" }]] })
      lab = Lab::LeadWatcher.new(leaders: [CODE], store: @watch, okx: okx, quotes: ScriptedQuotes.new(%w[95 96]), interval_seconds: 15, subscribed: -> { [CODE] },
                                 clock: -> { @now }, sleeper: ->(_) {}, log: ->(_) {})
      [0, 30, 60, 90].each { |offset| @now = @base + offset; lab.cycle }
      # Nobody was told of its opening, so its close would come out of nowhere.
      assert_empty feed.select { |item| item.dig("artifact", "artifact_kind") == "trading.lead-close" }
    end
  end

  def test_a_close_time_before_the_open_time_leaves_the_holding_time_unknown
    with_database do
      base = Time.now.utc - 100
      early = [{ "sub_position_id" => "1", "closed_at_ms" => 0, "closed_at" => nil, "close_price" => "112" }]
      @base = base
      okx = ScriptedOkx.new({ CODE => [reading, reading(open_position(1)), reading, reading] },
                            { CODE => [early.map { |row| row.merge("closed_at_ms" => ((base + 10).to_f * 1000).to_i, "closed_at" => (base + 10).iso8601(3)) }] })
      lab = Lab::LeadWatcher.new(leaders: [CODE], store: @watch, okx: okx, quotes: ScriptedQuotes.new(%w[101 120 121]), interval_seconds: 15,
                                 subscribed: -> { [CODE] }, clock: -> { @now }, sleeper: ->(_) {}, log: ->(_) {})
      [0, 30, 75, 90].each { |offset| @now = base + offset; lab.cycle }
      payload = feed.find { |item| item.dig("artifact", "artifact_kind") == "trading.lead-close" }.dig("artifact", "payload")
      assert_equal [nil, true], [payload["held_seconds"], !payload["exchange_opened_at"].nil?]
    end
  end

  def test_a_losing_streak_is_carried_with_the_traders_record
    with_database do
      @store.with do |db|
        Notes.queue(db, kind: "loss_streak", unique_code: CODE, dedupe_key: "loss_streak:#{CODE}:7", at: Time.now.utc, to: [ALICE],
                        payload: { "losses" => 3, "after" => "7", "last_closed_at" => "2026-11-30T12:00:00.000Z", "pnl_ratios" => %w[-0.2 -0.1 -0.3] })
      end
      item = feed.first
      assert_equal ["trading.lead-loss-streak", "trading-lab-lead-loss-streak-#{item['notification_id']}"], item["artifact"].values_at("artifact_kind", "artifact_id")
      payload = item.dig("artifact", "payload")
      assert_equal ["trading-lab.lead-loss-streak.v1", 3, %w[-0.2 -0.1 -0.3]], payload.values_at("schema_version", "losses", "pnl_ratios")
      assert_equal "insufficient_data", payload.dig("trader_record", "verdict")
      refute payload.key?("after"), "the streak's internal identity stays inside the lab"
    end
  end

  def test_an_opening_waits_briefly_for_its_quote_then_goes_without_one
    with_database do
      # Seen five seconds ago by a watcher that keeps no quotes: held back in the new feed, shown in the old one.
      @base = Time.now.utc - 35
      okx = ScriptedOkx.new({ CODE => [reading, reading(open_position(1))] }, { CODE => [] })
      lab = Lab::LeadWatcher.new(leaders: [CODE], store: @watch, okx: okx, interval_seconds: 15, subscribed: -> { [CODE] },
                                 clock: -> { @now }, sleeper: ->(_) {}, log: ->(_) {})
      [0, 30].each { |offset| @now = @base + offset; lab.cycle }
      assert_empty feed
      assert_equal 2, feed(schema: nil).size
      # Once the grace has passed it is handed out with the quote marked missing.
      @store.with { |db| db.exec("ALTER TABLE trading_lab.lead_watch_notifications DISABLE TRIGGER lead_watch_notifications_append_only") }
      @store.with { |db| db.exec("UPDATE trading_lab.lead_watch_notifications SET created_at = created_at - interval '30 seconds'") }
      payload = feed.first.dig("artifact", "payload")
      assert_equal ["missing", nil, nil], payload["quote"].values_at("status", "entry_price", "entry_slippage_bps")
    end
  end

  def test_the_original_feed_is_unchanged_and_the_new_kinds_stay_out_of_it
    with_database do
      run_trade(base: Time.now.utc - 100)
      old = feed(schema: nil)
      assert_equal %w[trading.lead-opening] * 2, old.map { |item| item.dig("artifact", "artifact_kind") }
      assert_equal %w[detection_lag_seconds exchange_opened_at instrument observed_at schema_version side trader_code venue],
                   old.first.dig("artifact", "payload").keys.sort
      assert_equal "trading-lab.lead-opening.v1", old.first.dig("artifact", "payload", "schema_version")
      assert_equal 422, call("GET", "/v1/watch/prism-notifications", query: "schema=3").first
      assert_equal 422, call("GET", "/v1/watch/prism-notifications", query: "schema=2&schema=2").first
      plain = call("GET", "/v1/watch/notifications").last.dig("data", "notifications")
      assert_empty plain, "closes and openings are Prism news; the plain feed holds suggestions and streaks"
    end
  end

  def test_the_prism_acknowledgement_covers_every_kind_it_carries_and_the_plain_one_only_its_own
    with_database do
      run_trade(base: Time.now.utc - 100)
      @store.with do |db|
        Notes.queue(db, kind: "loss_streak", unique_code: CODE, dedupe_key: "loss_streak:#{CODE}:7", at: Time.now.utc, to: [ALICE],
                        payload: { "losses" => 2, "after" => "7", "last_closed_at" => "2026-11-30T12:00:00.000Z", "pnl_ratios" => %w[-0.2 -0.1] })
      end
      items = feed
      alice = items.select { |item| item["owner_ref"] == ALICE }
      assert_equal %w[trading.lead-close trading.lead-loss-streak trading.lead-opening], alice.map { |item| item.dig("artifact", "artifact_kind") }.sort
      # A consumer acknowledges with the ids exactly as the feed served them.
      ids = alice.map { |item| item["notification_id"] }
      assert(ids.all?(Integer), "the feed serves ids as integers, the type an acknowledgement needs")
      ack = ->(rows) { JSON.generate(acks: rows.map { |id| { id: id, outcome: "sent" } }) }
      streak_id = alice.find { |item| item.dig("artifact", "artifact_kind") == "trading.lead-loss-streak" }["notification_id"]
      close_id = alice.find { |item| item.dig("artifact", "artifact_kind") == "trading.lead-close" }["notification_id"]
      assert_equal 422, call("POST", "/v1/watch/notifications/acks", body: ack.call([close_id])).first, "a close is not part of the plain feed"
      assert_equal [200, 3], call("POST", "/v1/watch/prism-notifications/acks", body: ack.call(ids)).then { |status, body| [status, body.dig("data", "recorded")] }
      assert_empty feed.select { |item| item["owner_ref"] == ALICE }
      assert_equal [200, 0], call("POST", "/v1/watch/notifications/acks", body: ack.call([streak_id])).then { |status, body| [status, body.dig("data", "recorded")] }
    end
  end
end

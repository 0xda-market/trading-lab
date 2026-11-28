# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "time"
require_relative "research_store"
require_relative "okx_lead_traders"

module ZeroXDA
  module TradingLab
    # Subscriptions to lead traders and the outbox of openings their subscribers should hear
    # about. The lab decides *whether* an opening is worth telling (the freshness policy below)
    # and keeps what was told; a consumer such as the Telegram bot decides *how* and to whom,
    # and never learns more than an opaque owner reference.
    #
    # Only a fresh, readable opening is ever queued: it must name its instrument and side, carry
    # OKX's open time, have been seen soon after that time and soon after the trader's previous
    # complete read. A position discovered after an outage or long after it opened is recorded
    # as an event but never announced as new.
    class LeadWatchNotifications
      S = ResearchStore::SCHEMA
      OWNER = /\A[0-9a-f]{64}\z/
      # How late (seconds) the lab may see an opening after OKX's open time and still announce it.
      MAX_LAG_SECONDS = 600
      # How long the trader may have gone unread before the read that found the opening.
      MAX_GAP_SECONDS = 600
      # A queued notification older than this is no longer handed out: telling someone about an
      # opening a quarter of an hour late would be the stale alert the policy exists to prevent.
      DELIVERY_WINDOW_SECONDS = 900
      MAX_SUBSCRIPTIONS_PER_OWNER = 20
      MAX_SUBSCRIBED_TRADERS = 50
      MAX_BATCH = 100
      LABEL = /\A[[:print:]]{1,64}\z/
      OUTCOMES = %w[sent undeliverable].freeze

      # Whether an `opened` event may be announced. Pure, so the policy is tested on its own.
      # Returns [eligible, reason].
      def self.eligible(event, observed_at:, previous_read_at:)
        return [false, "not_an_opening"] unless event["kind"] == "opened"
        return [false, "hidden"] if event["hidden"] == true || event["hidden"] == "t"
        return [false, "no_side"] if event["side"].nil?
        return [false, "no_instrument"] if event["instrument"].nil?
        opened = event["exchange_opened_at"]
        return [false, "no_open_time"] if opened.nil?
        lag = observed_at - Time.parse(opened.to_s)
        return [false, "clock_anomaly"] if lag.negative?
        return [false, "late"] if lag > MAX_LAG_SECONDS
        return [false, "first_read"] if previous_read_at.nil?
        return [false, "blind_gap"] if observed_at - Time.parse(previous_read_at.to_s) > MAX_GAP_SECONDS
        [true, "fresh"]
      end

      # Queues `event` (just inserted with `event_id`) for every current subscriber of its
      # trader, inside the caller's transaction. Returns the number of notifications queued.
      def self.enqueue(db, event, event_id:, observed_at:, previous_read_at:)
        eligible, = eligible(event, observed_at: observed_at, previous_read_at: previous_read_at)
        return 0 unless eligible
        db.exec_params(
          "INSERT INTO #{S}.lead_watch_notifications (event_id, owner_ref, created_at) " \
          "SELECT $1, owner_ref, $2 FROM #{S}.lead_watch_subscriptions WHERE unique_code = $3 ON CONFLICT DO NOTHING",
          [event_id, observed_at.utc.iso8601(6), event.fetch("unique_code")]
        ).cmd_tuples
      end

      def initialize(store, okx: OkxLeadTraders.new, clock: -> { Time.now.utc })
        @store = store
        @okx = okx
        @clock = clock
      end

      # The owner's subscriptions with what the watcher currently knows about each trader.
      def subscriptions(owner)
        owner = owner!(owner)
        @store.with do |db|
          db.exec_params(
            "SELECT s.unique_code, s.label, s.created_at, w.last_outcome, w.last_complete_read_at, w.open_positions, " \
            "round(EXTRACT(EPOCH FROM $2::timestamptz - w.last_complete_read_at)::numeric, 3) AS complete_read_age_seconds " \
            "FROM #{S}.lead_watch_subscriptions s LEFT JOIN #{S}.lead_watch_status w ON w.unique_code = s.unique_code " \
            "WHERE s.owner_ref = $1 ORDER BY s.created_at, s.unique_code", [owner, @clock.call.iso8601(6)]
          ).to_a
        end
      end

      # Subscribes `owner` to `unique_code`. The trader is read once from OKX first, so a trader
      # whose positions OKX does not serve is refused instead of being watched in vain. Returns
      # the subscription and how many of the trader's open positions OKX hides.
      def subscribe(owner, unique_code, label)
        owner = owner!(owner)
        raise ArgumentError, "unique_code is invalid" unless OkxLeadTraders::UNIQUE_CODE.match?(unique_code.to_s)
        label = label.to_s.strip
        raise ArgumentError, "label must be 1 to 64 printable characters" unless LABEL.match?(label)
        read = begin
          @okx.current_positions(unique_code)
        rescue OkxLeadTraders::Error => error
          # OKX answers 59269 for a trader whose positions it does not serve: watching would be in vain.
          raise Unobservable, error.message if error.message.include?("59269")
          raise
        end
        hidden = read.fetch("positions").count { |position| position["hidden"] }
        at = @clock.call.iso8601(6)
        @store.with do |db|
          db.transaction do
            db.exec_params("SELECT pg_advisory_xact_lock(hashtext('lead_watch:subscriptions'))", [])
            existing = db.exec_params("SELECT 1 FROM #{S}.lead_watch_subscriptions WHERE owner_ref = $1 AND unique_code = $2", [owner, unique_code]).ntuples.positive?
            unless existing
              mine = Integer(db.exec_params("SELECT count(*) FROM #{S}.lead_watch_subscriptions WHERE owner_ref = $1", [owner]).first["count"], 10)
              raise Limit, "subscription_limit" if mine >= MAX_SUBSCRIPTIONS_PER_OWNER
              known = db.exec_params("SELECT 1 FROM #{S}.lead_watch_subscriptions WHERE unique_code = $1 LIMIT 1", [unique_code]).ntuples.positive?
              traders = Integer(db.exec_params("SELECT count(DISTINCT unique_code) FROM #{S}.lead_watch_subscriptions", []).first["count"], 10)
              raise Limit, "watch_capacity" if !known && traders >= MAX_SUBSCRIBED_TRADERS
            end
            db.exec_params(
              "INSERT INTO #{S}.lead_watch_subscriptions (owner_ref, unique_code, label, created_at) VALUES ($1, $2, $3, $4) " \
              "ON CONFLICT (owner_ref, unique_code) DO UPDATE SET label = EXCLUDED.label", [owner, unique_code, label, at]
            )
          end
        end
        { "unique_code" => unique_code, "label" => label, "open_positions" => read.fetch("positions").size,
          "hidden_positions" => hidden, "complete" => read.fetch("complete") }
      end

      # Removes the subscription; its undelivered notifications are no longer handed out.
      def unsubscribe(owner, unique_code)
        owner = owner!(owner)
        raise ArgumentError, "unique_code is invalid" unless OkxLeadTraders::UNIQUE_CODE.match?(unique_code.to_s)
        @store.with do |db|
          db.exec_params("DELETE FROM #{S}.lead_watch_subscriptions WHERE owner_ref = $1 AND unique_code = $2", [owner, unique_code]).cmd_tuples.positive?
        end
      end

      # Every trader someone subscribed to, oldest subscription first: the watcher adds these
      # to its configured list, so the earliest wishes win when capacity runs out.
      def subscribed_traders
        @store.with do |db|
          db.exec_params("SELECT unique_code FROM #{S}.lead_watch_subscriptions GROUP BY unique_code ORDER BY min(created_at), unique_code", [])
            .map { |row| row["unique_code"] }
        end
      end

      # Undelivered notifications still inside the delivery window, oldest first, for every owner
      # whose subscription still exists. A consumer acknowledges each one it handled.
      def pending(limit: MAX_BATCH)
        raise ArgumentError, "limit must be 1..#{MAX_BATCH}" unless limit.is_a?(Integer) && (1..MAX_BATCH).cover?(limit)
        now = @clock.call
        @store.with do |db|
          db.exec_params(
            "SELECT n.id, n.owner_ref, s.label, e.unique_code, e.sub_position_id, e.instrument, e.side, e.leverage, e.open_price, e.size, " \
            "e.exchange_opened_at, e.observed_at, round(EXTRACT(EPOCH FROM e.observed_at - e.exchange_opened_at)::numeric, 3) AS detection_lag_seconds " \
            "FROM #{S}.lead_watch_notifications n JOIN #{S}.lead_position_events e ON e.id = n.event_id " \
            "JOIN #{S}.lead_watch_subscriptions s ON s.owner_ref = n.owner_ref AND s.unique_code = e.unique_code " \
            "LEFT JOIN #{S}.lead_watch_deliveries d ON d.notification_id = n.id " \
            "WHERE d.notification_id IS NULL AND n.created_at > $1 ORDER BY n.id LIMIT $2",
            [(now - DELIVERY_WINDOW_SECONDS).iso8601(6), limit]
          ).to_a
        end
      end

      # Records what the consumer did with each notification. Unknown ids are refused; an id
      # already acknowledged keeps its first outcome. Returns how many were newly recorded.
      def acknowledge(acks)
        raise ArgumentError, "acks must be a list of 1..#{MAX_BATCH}" unless acks.is_a?(Array) && (1..MAX_BATCH).cover?(acks.size)
        rows = acks.map do |ack|
          raise ArgumentError, "each ack needs id and outcome" unless ack.is_a?(Hash) && (ack.keys - %w[id outcome]).empty?
          id = ack["id"]
          raise ArgumentError, "ack id must be a positive integer" unless id.is_a?(Integer) && id.positive?
          raise ArgumentError, "outcome must be one of #{OUTCOMES.join(', ')}" unless OUTCOMES.include?(ack["outcome"])
          [id, ack["outcome"]]
        end
        at = @clock.call.iso8601(6)
        @store.with do |db|
          db.transaction do
            known = db.exec_params("SELECT id FROM #{S}.lead_watch_notifications WHERE id = ANY($1::bigint[])", ["{#{rows.map(&:first).join(',')}}"])
                      .map { |row| Integer(row["id"], 10) }
            missing = rows.map(&:first) - known
            raise ArgumentError, "unknown notification #{missing.first}" unless missing.empty?
            rows.sum do |id, outcome|
              db.exec_params("INSERT INTO #{S}.lead_watch_deliveries (notification_id, outcome, acknowledged_at) VALUES ($1, $2, $3) " \
                             "ON CONFLICT (notification_id) DO NOTHING", [id, outcome, at]).cmd_tuples
            end
          end
        end
      end

      class Limit < StandardError; end
      class Unobservable < StandardError; end

      private

      def owner!(owner)
        raise ArgumentError, "owner reference is invalid" unless OWNER.match?(owner.to_s)
        owner.to_s
      end
    end
  end
end

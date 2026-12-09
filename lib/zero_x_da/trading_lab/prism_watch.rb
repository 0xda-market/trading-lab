# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "time"
require "bigdecimal"
require_relative "lead_watch_notifications"
require_relative "lead_watch_store"
require_relative "traders"

module ZeroXDA
  module TradingLab
    # Trading Lab owns the facts and a recipient's paper research decision. The
    # trusted Market consumer resolves the recipient before handing the artifact to Prism.
    class PrismWatch
      S = ResearchStore::SCHEMA
      KIND = "trading.lead-opening"
      CLOSE_KIND = "trading.lead-close"
      STREAK_KIND = "trading.lead-loss-streak"
      DECISIONS = %w[observe skip paper_review].freeze

      class Conflict < StandardError; end

      def initialize(store)
        @store = store
      end

      # schema 1 is the original feed: openings only, with the fields the first Hub contract knows.
      # schema 2 adds the trader's stake and the quote at the moment of the signal to openings, and
      # carries confirmed closes and losing streaks; every payload names the trader's record.
      def pending(limit:, schema: 1, close_version: 1)
        raise ArgumentError, "schema must be 1 or 2" unless [1, 2].include?(schema)
        return pending_v1(limit) if schema == 1

        notifications = LeadWatchNotifications.new(@store).pending(limit: limit, kinds: LeadWatchNotifications::PRISM_KINDS, wait_for_quote: true)
        records = {}
        marks = close_version == 2 ? delivery_marks(notifications.filter_map { |notification| notification["opening_id"] }) : nil
        traders = @store.with { |db| Traders.dto(db, venue: "okx", codes: notifications.map { |notification| notification.fetch("unique_code") }) }
        notifications.map do |notification|
          code = notification.fetch("unique_code")
          record = (records[code] ||= LeadWatchStore.new(@store).record_summary(code))
          envelope(notification, artifact_v2(notification.merge("trader" => traders[code]), record, marks))
        end
      end

      def record(owner:, id:, decision:, reason:)
        validate_owner!(owner)
        raise ArgumentError, "unknown research decision" unless DECISIONS.include?(decision)
        raise ArgumentError, "reason must be 1 to 400 printable characters" unless reason.is_a?(String) && /\A[[:print:]]{1,400}\z/.match?(reason) && !reason.strip.empty?

        @store.with do |db|
          inserted = db.exec_params(<<~SQL, [id, owner, decision, reason]).first
            INSERT INTO #{S}.lead_watch_decisions (notification_id, decision, reason)
            SELECT id, $3, $4 FROM #{S}.lead_watch_notifications
            WHERE id = $1 AND owner_ref = $2 AND kind = 'opened'
            ON CONFLICT (notification_id) DO NOTHING
            RETURNING notification_id, decision, reason, recorded_at
          SQL
          next inserted if inserted

          existing = db.exec_params(<<~SQL, [id, owner]).first
            SELECT d.notification_id, d.decision, d.reason, d.recorded_at
            FROM #{S}.lead_watch_decisions d
            JOIN #{S}.lead_watch_notifications n ON n.id = d.notification_id
            WHERE n.id = $1 AND n.owner_ref = $2
          SQL
          raise Conflict if existing && existing.values_at("decision", "reason") != [decision, reason]
          existing
        end
      end

      def journal(owner:, limit:)
        validate_owner!(owner)
        raise ArgumentError, "limit must be 1..100" unless (1..100).cover?(limit)

        @store.with do |db|
          db.exec_params(<<~SQL, [owner, limit]).to_a
            SELECT d.notification_id, d.decision, d.reason, d.recorded_at, e.instrument, e.side,
                   e.exchange_opened_at, e.observed_at, n.unique_code
            FROM #{S}.lead_watch_notifications n
            JOIN #{S}.lead_watch_decisions d ON d.notification_id = n.id
            JOIN #{S}.lead_position_events e ON e.id = n.event_id
            WHERE n.owner_ref = $1
            ORDER BY d.recorded_at DESC, d.notification_id DESC LIMIT $2
          SQL
        end
      end

      private

      def pending_v1(limit)
        LeadWatchNotifications.new(@store).pending(limit: limit, opening: true).map do |notification|
          id = notification_id(notification.fetch("id"))
          {
            "notification_id" => id,
            "owner_ref" => notification.fetch("owner_ref"),
            "expires_at" => expiry(notification),
            "artifact" => {
              "artifact_id" => "trading-lab-lead-opening-#{id}",
              "artifact_kind" => KIND,
              "payload" => {
                "schema_version" => "trading-lab.lead-opening.v1",
                "venue" => "OKX",
                "trader_code" => notification.fetch("unique_code"),
                "instrument" => notification.fetch("instrument"),
                "side" => notification.fetch("side"),
                "exchange_opened_at" => timestamp(Time.parse(notification.fetch("exchange_opened_at"))),
                "observed_at" => timestamp(Time.parse(notification.fetch("observed_at"))),
                "detection_lag_seconds" => notification.fetch("detection_lag_seconds")
              }
            }
          }
        end
      end

      # A close names the opening the same owner was told about, so the card about that position can be
      # changed instead of a new one sent. It stays beside the artifact: the artifact's contract is Prism's.
      def envelope(notification, artifact)
        envelope = { "notification_id" => notification_id(notification.fetch("id")), "owner_ref" => notification.fetch("owner_ref"),
                     "expires_at" => expiry(notification), "artifact" => artifact }
        opening = notification["opening_id"]
        opening ? envelope.merge("opening_notification_id" => notification_id(opening)) : envelope
      end

      # PostgreSQL hands ids over as text, but an acknowledgement must name the id as the integer it
      # is: the feed serves it that way, so a consumer can send back exactly what it was given.
      def notification_id(value)
        Integer(value.to_s, 10)
      end

      def expiry(notification)
        timestamp(Time.parse(notification.fetch("created_at")) + LeadWatchNotifications::DELIVERY_WINDOW_SECONDS)
      end

      def artifact_v2(notification, record, marks)
        id = notification.fetch("id")
        case notification.fetch("kind")
        when "opened"
          { "artifact_id" => "trading-lab-lead-opening-#{id}", "artifact_kind" => KIND, "payload" => opening_v2(notification, record).merge(profile(notification)) }
        when "closed"
          { "artifact_id" => "trading-lab-lead-close-#{id}", "artifact_kind" => CLOSE_KIND, "payload" => (marks ? close_v2(notification, marks) : notification.fetch("payload")).merge(profile(notification)) }
        else
          { "artifact_id" => "trading-lab-lead-loss-streak-#{id}", "artifact_kind" => STREAK_KIND, "payload" => streak_v2(notification, record).merge(profile(notification)) }
        end
      end

      # Who the card is about: the lab's trader entity, and the name this owner gave the trader. A
      # subscription label that is only the code says nothing, so it is not passed on.
      def profile(notification)
        label = notification["label"].to_s.strip
        label = nil if label.empty? || label == notification.fetch("unique_code")
        { "trader" => notification["trader"], "owner_label" => label && label[0, 64] }
      end

      # The stake as OKX shows it, and the price a person acting on the news could have had: the
      # contract's quote right after the lab saw the opening, crossed on the side a taker pays.
      def opening_v2(notification, record)
        side = notification.fetch("side")
        { "schema_version" => "trading-lab.lead-opening.v2", "venue" => "OKX", "trader_code" => notification.fetch("unique_code"),
          "instrument" => notification.fetch("instrument"), "side" => side,
          "exchange_opened_at" => timestamp(Time.parse(notification.fetch("exchange_opened_at"))),
          "observed_at" => timestamp(Time.parse(notification.fetch("observed_at"))),
          "detection_lag_seconds" => notification.fetch("detection_lag_seconds"),
          "stake" => { "leverage" => text(notification["leverage"]), "margin" => text(notification["margin"]), "size" => text(notification["size"]),
                       "open_price" => text(notification["open_price"]) },
          "quote" => quote_v2(notification, side), "trader_record" => record }
      end

      def quote_v2(notification, side)
        status = notification["quote_status"] || "missing"
        quote = { "status" => status, "last" => nil, "bid" => nil, "ask" => nil, "entry_price" => nil, "entry_slippage_bps" => nil,
                  "exchange_updated_at" => nil, "fetched_at" => nil }
        return quote if status == "missing"

        quote.merge!("last" => text(notification["quote_last"]), "bid" => text(notification["quote_bid"]), "ask" => text(notification["quote_ask"]),
                     "exchange_updated_at" => notification["quote_exchange_updated_at"] && timestamp(Time.parse(notification["quote_exchange_updated_at"])),
                     "fetched_at" => notification["quote_fetched_at"] && timestamp(Time.parse(notification["quote_fetched_at"])))
        return quote unless status == "fresh" && quote["last"]

        entry = BigDecimal((side == "long" ? quote["ask"] : quote["bid"]) || quote["last"])
        traders = notification["open_price"] && BigDecimal(notification["open_price"].to_s)
        quote["entry_price"] = entry.to_s("F")
        quote["entry_slippage_bps"] = ((side == "long" ? entry / traders - 1 : 1 - entry / traders) * 10_000).round(1).to_s("F") if traders&.positive?
        quote
      end

      # v2 adds the price at the moment the opening reached this owner, so the card can show how the
      # price went: the trader's entry, the price when the owner heard of it, the trader's exit. It is
      # null when the owner was never told of the opening or the mark was hidden then.
      def close_v2(notification, marks)
        mark = marks[notification["opening_id"]&.to_s]
        notification.fetch("payload").merge("schema_version" => "trading-lab.lead-close.v2",
                                            "at_delivery" => mark && { "mark_price" => text(mark.fetch("mark_price")),
                                                                       "observed_at" => timestamp(Time.parse(mark.fetch("mark_seen_at"))) })
      end

      def delivery_marks(opening_ids)
        return {} if opening_ids.empty?

        @store.with do |db|
          db.exec_params("SELECT notification_id, mark_price, mark_seen_at FROM #{S}.lead_watch_deliveries " \
                         "WHERE notification_id = ANY($1::bigint[]) AND mark_price IS NOT NULL", ["{#{opening_ids.join(',')}}"])
            .to_h { |row| [row.fetch("notification_id"), row] }
        end
      end

      def streak_v2(notification, record)
        facts = notification.fetch("payload")
        { "schema_version" => "trading-lab.lead-loss-streak.v1", "venue" => "OKX", "trader_code" => notification.fetch("unique_code"),
          "losses" => facts.fetch("losses"), "last_closed_at" => facts.fetch("last_closed_at"), "pnl_ratios" => facts.fetch("pnl_ratios"),
          "observed_at" => timestamp(Time.parse(notification.fetch("created_at"))), "trader_record" => record }
      end

      def text(value)
        value.nil? ? nil : BigDecimal(value.to_s).to_s("F")
      end

      def validate_owner!(owner)
        raise ArgumentError, "owner reference is invalid" unless LeadWatchNotifications::OWNER.match?(owner.to_s)
      end

      def timestamp(time)
        time.utc.iso8601(6)
      end
    end
  end
end

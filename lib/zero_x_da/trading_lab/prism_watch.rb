# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "time"
require_relative "lead_watch_notifications"

module ZeroXDA
  module TradingLab
    # Trading Lab owns the facts and a recipient's paper research decision. The
    # trusted Market consumer resolves the recipient before handing the artifact to Prism.
    class PrismWatch
      S = ResearchStore::SCHEMA
      KIND = "trading.lead-opening"
      DECISIONS = %w[observe skip paper_review].freeze

      class Conflict < StandardError; end

      def initialize(store)
        @store = store
      end

      def pending(limit:)
        LeadWatchNotifications.new(@store).pending(limit: limit, kind: "opened").map do |notification|
          id = notification.fetch("id")
          {
            "notification_id" => id,
            "owner_ref" => notification.fetch("owner_ref"),
            "expires_at" => timestamp(Time.parse(notification.fetch("created_at")) + LeadWatchNotifications::DELIVERY_WINDOW_SECONDS),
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

      def validate_owner!(owner)
        raise ArgumentError, "owner reference is invalid" unless LeadWatchNotifications::OWNER.match?(owner.to_s)
      end

      def timestamp(time)
        time.utc.iso8601(6)
      end
    end
  end
end

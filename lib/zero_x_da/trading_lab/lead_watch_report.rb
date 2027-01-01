# © 2026–2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "time"
require_relative "research_store"
require_relative "lead_watch_notifications"
require_relative "lead_watch_store"
require_relative "lead_copy_result"
require_relative "lead_copy_leverage"
require_relative "lead_copy_late_ends"
require_relative "levered_paper_bank"

module ZeroXDA
  module TradingLab
    # Read-only counts that explain what the lead watcher did over a window: how many openings it
    # saw, which of them the freshness policy let through and why the rest were held back, how many
    # notifications were queued and delivered, and how closes relate to announced openings. `copies`
    # adds what copying those openings would have returned on average, and `leverage` the same with the
    # stake levered. Given OKX clients (`history`, and `leaders` for ends the watcher missed) it reads OKX. Counts and averages only: no
    # trader code, owner reference, instrument or price ever appears, because the answer may be published.
    class LeadWatchReport
      S = ResearchStore::SCHEMA
      MIN_HOURS = 1
      MAX_HOURS = 168
      MAX_OPENINGS = 20_000
      LEVERED_BANK = "screened-3x"

      def initialize(store, history: nil, leaders: nil, clock: -> { Time.now.utc })
        @store = store
        @history = history
        @leaders = leaders
        @clock = clock
      end

      def call(hours: 24)
        raise ArgumentError, "hours must be #{MIN_HOURS}-#{MAX_HOURS}" unless hours.is_a?(Integer) && hours.between?(MIN_HOURS, MAX_HOURS)
        now = @clock.call.utc
        since = (now - (hours * 3600)).iso8601(6)
        report = @store.with do |db|
          {
            "window_hours" => hours,
            "at" => now.iso8601,
            "events" => counts(db, "SELECT kind AS k, count(*) AS n FROM #{S}.lead_position_events WHERE observed_at > $1 GROUP BY kind", since),
            "openings" => openings(db, since, now),
            "notifications" => notifications(db, since),
            "closes" => closes(db, since),
            "positions" => counts(db, "SELECT status AS k, count(*) AS n FROM #{S}.lead_position_states GROUP BY status"),
            "traders" => traders(db, now),
            "subscriptions" => subscriptions(db)
          }
        end
        rows = LeadWatchStore.new(@store).copies
        rows, report["late_ends"] = LeadCopyLateEnds.new(okx: @leaders, history: @history).call(rows, now: now) if @leaders && @history
        report["copies"] = LeadCopyResult.call(rows, now: now, since: now - (hours * 3600))
        return report unless @history

        report["leverage"] = LeadCopyLeverage.new(@history).call(rows, now: now)
        bank, openings = PaperBankStore.new(@store).openings(LEVERED_BANK)
        report["paper_bank_3x"] = LeveredPaperBank.new(@history).call(bank, rows.select { |row| openings.include?(row.values_at("unique_code", "sub_position_id")) }, now: now)
        report
      end

      private

      def counts(db, sql, *params)
        db.exec_params(sql, params).to_h { |row| [row.fetch("k").to_s, Integer(row.fetch("n"), 10)] }
      end

      # Every `opened` event run through the same policy that decides whether it is announced, so the
      # reasons are the real ones. Lag is how late the lab saw the opening after OKX's open time, gap
      # how long the trader had gone unread before the read that found it.
      def openings(db, since, now)
        rows = db.exec_params(
          "SELECT observed_at, previous_read_at, exchange_opened_at, hidden, side, instrument FROM #{S}.lead_position_events " \
          "WHERE kind = 'opened' AND observed_at > $1 ORDER BY id DESC LIMIT #{MAX_OPENINGS}", [since]
        ).to_a
        reasons = Hash.new(0)
        lags = []
        gaps = []
        rows.each do |row|
          observed = Time.parse(row.fetch("observed_at")).utc
          event = row.merge("kind" => "opened")
          _, reason = LeadWatchNotifications.eligible(event, observed_at: observed, previous_read_at: row["previous_read_at"])
          reasons[reason] += 1
          lags << (observed - Time.parse(row["exchange_opened_at"])).round if row["exchange_opened_at"]
          gaps << (observed - Time.parse(row["previous_read_at"])).round if row["previous_read_at"]
        end
        { "recorded" => rows.size, "by_policy" => reasons.sort.to_h, "lag_seconds" => spread(lags), "gap_seconds" => spread(gaps),
          "limits" => { "max_lag" => LeadWatchNotifications::MAX_LAG_SECONDS, "max_gap" => LeadWatchNotifications::MAX_GAP_SECONDS } }
      end

      # Nearest-rank percentiles, so the figures are real observations.
      def spread(values)
        return nil if values.empty?
        sorted = values.sort
        rank = ->(share) { sorted.fetch([(share * sorted.size).ceil - 1, 0].max) }
        { "n" => sorted.size, "min" => sorted.first, "p50" => rank.call(0.5), "p90" => rank.call(0.9), "max" => sorted.last }
      end

      # Queued per kind, split by what the consumer did with each.
      def notifications(db, since)
        rows = db.exec_params(
          "SELECT n.kind, COALESCE(d.outcome, 'undelivered') AS outcome, count(*) AS n FROM #{S}.lead_watch_notifications n " \
          "LEFT JOIN #{S}.lead_watch_deliveries d ON d.notification_id = n.id WHERE n.created_at > $1 GROUP BY 1, 2", [since]
        )
        rows.each_with_object({}) do |row, result|
          (result[row.fetch("kind")] ||= {})[row.fetch("outcome")] = Integer(row.fetch("n"), 10)
        end
      end

      # Confirmed closes by how the position first came to the lab, and the closes that were queued by
      # whether the same owner was told of the opening and whether they follow the trader or only that
      # one position.
      def closes(db, since)
        first = db.exec_params(
          "SELECT f.kind AS k, count(*) AS n FROM #{S}.lead_position_events c " \
          "JOIN LATERAL (SELECT kind FROM #{S}.lead_position_events f WHERE f.unique_code = c.unique_code AND f.sub_position_id = c.sub_position_id " \
          "ORDER BY f.id LIMIT 1) f ON true WHERE c.kind = 'closed' AND c.observed_at > $1 GROUP BY f.kind", [since]
        ).to_h { |row| [row.fetch("k"), Integer(row.fetch("n"), 10)] }
        queued = db.exec_params(
          "SELECT EXISTS (SELECT 1 FROM #{S}.lead_watch_notifications o JOIN #{S}.lead_position_events oe ON oe.id = o.event_id " \
          "WHERE o.owner_ref = n.owner_ref AND o.kind = 'opened' AND oe.unique_code = e.unique_code AND oe.sub_position_id = e.sub_position_id) AS told, " \
          "(s.owner_ref IS NOT NULL) AS follows, count(*) AS n FROM #{S}.lead_watch_notifications n " \
          "JOIN #{S}.lead_position_events e ON e.id = n.event_id " \
          "LEFT JOIN #{S}.lead_watch_subscriptions s ON s.owner_ref = n.owner_ref AND s.unique_code = n.unique_code " \
          "WHERE n.kind = 'closed' AND n.created_at > $1 GROUP BY 1, 2", [since]
        ).to_a
        label = ->(row) { "#{row.fetch('told') == 't' ? 'opening_announced' : 'opening_not_announced'}/#{row.fetch('follows') == 't' ? 'follows_trader' : 'watches_position_only'}" }
        { "confirmed_by_first_sight" => first, "queued" => queued.to_h { |row| [label.call(row), Integer(row.fetch("n"), 10)] }.sort.to_h }
      end

      # How current each watched trader's complete read is, against the gap the policy tolerates.
      def traders(db, now)
        rows = db.exec_params("SELECT last_outcome, last_complete_read_at FROM #{S}.lead_watch_status").to_a
        limit = LeadWatchNotifications::MAX_GAP_SECONDS
        ages = rows.map { |row| row["last_complete_read_at"] && (now - Time.parse(row["last_complete_read_at"])).round }
        { "watched" => rows.size,
          "last_outcome" => rows.map { |row| row.fetch("last_outcome") }.tally.sort.to_h,
          "never_read_completely" => ages.count(&:nil?),
          "read_older_than_gap" => ages.compact.count { |age| age > limit },
          "read_age_seconds" => spread(ages.compact) }
      end

      def subscriptions(db)
        row = db.exec_params("SELECT count(*) AS n, count(DISTINCT unique_code) AS traders FROM #{S}.lead_watch_subscriptions").first
        { "total" => Integer(row.fetch("n"), 10), "traders" => Integer(row.fetch("traders"), 10) }
      end
    end
  end
end

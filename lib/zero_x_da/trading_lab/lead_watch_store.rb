# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "time"
require_relative "research_store"
require_relative "lead_watch_notifications"

module ZeroXDA
  module TradingLab
    # What the watcher saw change in lead traders' open positions, how late it saw it and how
    # healthy each observation is. The events are append-only: an alert and its timing stay evidence.
    #
    # Single writer. Rows are numbered by a sequence, which is not commit order: with several
    # producers a consumer reading `id > after` could step past a row that has not committed
    # yet. Run one watcher until publication is serialized or an outbox with an
    # acknowledged cursor replaces this one.
    class LeadWatchStore
      S = ResearchStore::SCHEMA
      KINDS = %w[baseline opened seen disappeared].freeze
      # A position must be missing from this many consecutive complete reads before it counts
      # as disappeared, so one odd response cannot invent a disappearance and a later "opening".
      CONFIRM_MISSES = 2
      MAX_LIMIT = 200
      MAX_ERROR_CHARACTERS = 200
      COLUMNS = %w[unique_code sub_position_id kind observed_at previous_read_at exchange_opened_at hidden instrument side leverage
                   open_price size margin mark_price unrealized_pnl].freeze
      DETAILS = %w[hidden instrument side leverage open_price size margin exchange_opened_at].freeze

      # Which events one read of a trader's open positions produces. Pure: `open_ids` are the
      # ids currently believed open, `ever_ids` every id ever recorded for the trader and
      # `misses` the caller's count of consecutive complete reads without an id.
      # Returns [[kind, position_or_id_hash], ...] and the new miss counts.
      def self.plan(positions:, open_ids:, ever_ids:, first_sight:, complete:, misses:, confirm: CONFIRM_MISSES)
        counts = misses.dup
        events = []
        observed = positions.map { |position| position.fetch("sub_position_id") }
        positions.each do |position|
          id = position.fetch("sub_position_id")
          counts.delete(id)
          next if open_ids.include?(id)
          kind = if ever_ids.include?(id) then "seen"
                 elsif first_sight then "baseline"
                 else "opened"
                 end
          events << [kind, position]
        end
        if complete
          (open_ids - observed).each do |id|
            counts[id] = counts.fetch(id, 0) + 1
            next if counts[id] < confirm
            counts.delete(id)
            events << ["disappeared", { "sub_position_id" => id }]
          end
        end
        [events, counts]
      end

      def initialize(store)
        @store = store
      end

      # Applies one read of `unique_code`'s open positions at `observed_at` and returns the
      # events it recorded. `misses` is updated only once the rows are committed. A complete
      # read refreshes the trader's status; every event carries the trader's previous complete
      # read, so a discovery made after a blind period can be told from a fresh one.
      def observe(unique_code, positions, observed_at, complete:, misses:)
        at = observed_at.utc.iso8601(6)
        recorded = nil
        counts = nil
        @store.with do |db|
          db.transaction do
            db.exec_params("SELECT pg_advisory_xact_lock(hashtext($1))", ["lead_watch:#{unique_code}"])
            first_sight = !db.exec_params(
              "INSERT INTO #{S}.lead_watch_targets (unique_code, baselined_at) VALUES ($1, $2) ON CONFLICT DO NOTHING RETURNING unique_code",
              [unique_code, at]
            ).ntuples.zero?
            previous = db.exec_params("SELECT last_complete_read_at FROM #{S}.lead_watch_status WHERE unique_code = $1", [unique_code]).first&.fetch("last_complete_read_at")
            latest = db.exec_params(
              "SELECT DISTINCT ON (sub_position_id) sub_position_id, kind, hidden, instrument, side, leverage, open_price, size, margin, " \
              "exchange_opened_at FROM #{S}.lead_position_events WHERE unique_code = $1 ORDER BY sub_position_id, id DESC", [unique_code]
            ).to_h { |row| [row["sub_position_id"], row] }
            open_ids = latest.reject { |_, row| row["kind"] == "disappeared" }.keys
            events, counts = self.class.plan(positions: positions, open_ids: open_ids, ever_ids: latest.keys, first_sight: first_sight,
                                             complete: complete, misses: misses)
            recorded = events.map do |kind, subject|
              row = kind == "disappeared" ? gone_row(latest.fetch(subject["sub_position_id"])) : position_row(subject)
              row.merge("unique_code" => unique_code, "kind" => kind, "observed_at" => at, "previous_read_at" => previous).tap do |values|
                # An opening and its notifications commit together, or neither does.
                LeadWatchNotifications.enqueue(db, values, event_id: insert(db, values), observed_at: observed_at.utc, previous_read_at: previous)
              end
            end
            if complete
              touch(db, unique_code, at, "ok", complete_read_at: at, open_positions: positions.size)
            else
              touch(db, unique_code, at, "full_page")
            end
          end
        end
        misses.replace(counts)
        recorded
      end

      # Tells every current subscriber of `unique_code` that the trader is on a losing streak. A
      # streak is queued once per owner however long it grows: it is identified by the close that
      # ended the streak before it. Returns how many notifications were queued.
      def queue_loss_streak(unique_code, streak, at)
        @store.with do |db|
          db.transaction do
            LeadWatchNotifications.queue(
              db, kind: "loss_streak", unique_code: unique_code, at: at.utc, to: :subscribers,
                  dedupe_key: "loss_streak:#{unique_code}:#{streak.fetch('after') || 'start'}", payload: streak
            )
          end
        end
      end

      # A read that failed records no event, only that the attempt happened and why it failed.
      def record_failure(unique_code, attempted_at, message)
        @store.with { |db| touch(db, unique_code, attempted_at.utc.iso8601(6), "error", error: message.to_s[0, MAX_ERROR_CHARACTERS]) }
      end

      # A trader whose page was full: read, but not completely, so not counted as an observation.
      def record_full_page(unique_code, attempted_at)
        @store.with { |db| touch(db, unique_code, attempted_at.utc.iso8601(6), "full_page") }
      end

      # Events with id greater than `after`, oldest first: a consumer keeps the last id it handled.
      # `detection_lag_seconds` is how late an opening was seen (can be negative if the exchange's
      # time is ahead of the lab's clock); `discovery_gap_seconds` is how long the trader had gone
      # unread before this event.
      def events(after: 0, limit: 100, unique_code: nil, kind: nil)
        raise ArgumentError, "limit must be 1..#{MAX_LIMIT}" unless limit.is_a?(Integer) && (1..MAX_LIMIT).cover?(limit)
        raise ArgumentError, "kind must be one of #{KINDS.join(', ')}" unless kind.nil? || KINDS.include?(kind)
        filters = ["id > $1"]
        values = [after]
        { "unique_code" => unique_code, "kind" => kind }.each do |column, value|
          next if value.nil?
          values << value
          filters << "#{column} = $#{values.size}"
        end
        values << limit
        @store.with do |db|
          db.exec_params(
            "SELECT id, unique_code, sub_position_id, kind, observed_at, previous_read_at, exchange_opened_at, hidden, instrument, side, " \
            "leverage, open_price, size, margin, mark_price, unrealized_pnl, " \
            "CASE WHEN kind = 'opened' AND exchange_opened_at IS NOT NULL THEN round(EXTRACT(EPOCH FROM observed_at - exchange_opened_at)::numeric, 3) END AS detection_lag_seconds, " \
            "CASE WHEN previous_read_at IS NOT NULL THEN round(EXTRACT(EPOCH FROM observed_at - previous_read_at)::numeric, 3) END AS discovery_gap_seconds " \
            "FROM #{S}.lead_position_events WHERE #{filters.join(' AND ')} ORDER BY id LIMIT $#{values.size}", values
          ).to_a
        end
      end

      # How late the lab learned of openings, overall (unique_code nil) and per trader. Only
      # openings with OKX's open time can be measured (`unmeasured` lack it). An open time in the
      # future of the lab's clock is a clock anomaly: counted apart and kept out of the statistics.
      def lag
        @store.with do |db|
          db.exec_params(
            "SELECT unique_code, count(*) FILTER (WHERE l >= 0) AS measured, count(*) FILTER (WHERE l IS NULL) AS unmeasured, " \
            "count(*) FILTER (WHERE l < 0) AS clock_anomalies, " \
            "round((min(l) FILTER (WHERE l >= 0))::numeric, 3) AS min_seconds, " \
            "round((percentile_cont(0.5) WITHIN GROUP (ORDER BY l) FILTER (WHERE l >= 0))::numeric, 3) AS median_seconds, " \
            "round((percentile_cont(0.9) WITHIN GROUP (ORDER BY l) FILTER (WHERE l >= 0))::numeric, 3) AS p90_seconds, " \
            "round((max(l) FILTER (WHERE l >= 0))::numeric, 3) AS max_seconds " \
            "FROM (SELECT unique_code, EXTRACT(EPOCH FROM observed_at - exchange_opened_at) AS l " \
            "FROM #{S}.lead_position_events WHERE kind = 'opened') o GROUP BY ROLLUP (unique_code) ORDER BY unique_code NULLS FIRST", []
          ).to_a
        end
      end

      # Per trader: the latest attempt and its outcome, the last complete read and how old it is
      # at `now`, so a stale or failing trader is told from a quiet one.
      def status(now: Time.now.utc)
        @store.with do |db|
          db.exec_params(
            "SELECT unique_code, last_attempt_at, last_outcome, last_complete_read_at, open_positions, last_error, " \
            "round(EXTRACT(EPOCH FROM $1::timestamptz - last_complete_read_at)::numeric, 3) AS complete_read_age_seconds " \
            "FROM #{S}.lead_watch_status ORDER BY unique_code", [now.utc.iso8601(6)]
          ).to_a
        end
      end

      private

      def position_row(position)
        {
          "sub_position_id" => position.fetch("sub_position_id"), "hidden" => position.fetch("hidden"),
          "exchange_opened_at" => position["opened_at"], "instrument" => position["instrument"], "side" => position["side"],
          "leverage" => position["leverage"], "open_price" => position["open_price"], "size" => position["size"],
          "margin" => position["margin"], "mark_price" => position["mark_price"], "unrealized_pnl" => position["unrealized_pnl"]
        }
      end

      # A disappearance repeats what the position looked like when it was last known open.
      def gone_row(last)
        row = { "sub_position_id" => last.fetch("sub_position_id"), "mark_price" => nil, "unrealized_pnl" => nil }
        DETAILS.each { |name| row[name] = last[name] }
        row["hidden"] = last.fetch("hidden") == "t"
        row
      end

      def insert(db, values)
        Integer(db.exec_params(
          "INSERT INTO #{S}.lead_position_events (#{COLUMNS.join(', ')}) VALUES (#{COLUMNS.each_index.map { |index| "$#{index + 1}" }.join(', ')}) RETURNING id",
          COLUMNS.map { |column| column == "hidden" ? (values.fetch(column) ? "t" : "f") : values[column] }
        ).first.fetch("id"), 10)
      end

      def touch(db, unique_code, at, outcome, complete_read_at: nil, open_positions: nil, error: nil)
        db.exec_params(
          "INSERT INTO #{S}.lead_watch_status (unique_code, last_attempt_at, last_outcome, last_complete_read_at, open_positions, last_error) " \
          "VALUES ($1, $2, $3, $4, $5, $6) ON CONFLICT (unique_code) DO UPDATE SET last_attempt_at = EXCLUDED.last_attempt_at, " \
          "last_outcome = EXCLUDED.last_outcome, last_error = EXCLUDED.last_error, " \
          "last_complete_read_at = COALESCE(EXCLUDED.last_complete_read_at, #{S}.lead_watch_status.last_complete_read_at), " \
          "open_positions = COALESCE(EXCLUDED.open_positions, #{S}.lead_watch_status.open_positions)",
          [unique_code, at, outcome, complete_read_at, open_positions, error]
        )
      end
    end
  end
end

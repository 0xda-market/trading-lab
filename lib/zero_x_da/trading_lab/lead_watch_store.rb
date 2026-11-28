# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "time"
require_relative "research_store"

module ZeroXDA
  module TradingLab
    # What the watcher saw change in lead traders' open positions, and how late it saw it.
    # Append-only: a row is never updated, so an alert and its timing stay evidence.
    class LeadWatchStore
      S = ResearchStore::SCHEMA
      KINDS = %w[baseline opened seen closed].freeze
      # A position must be missing from this many consecutive complete reads before it counts
      # as closed, so one odd response cannot invent a close and a later "opening".
      CONFIRM_MISSES = 2
      MAX_LIMIT = 200
      COLUMNS = %w[unique_code sub_position_id kind observed_at exchange_opened_at hidden instrument side leverage open_price
                   size margin mark_price unrealized_pnl].freeze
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
            events << ["closed", { "sub_position_id" => id }]
          end
        end
        [events, counts]
      end

      def initialize(store)
        @store = store
      end

      # Applies one read of `unique_code`'s open positions at `observed_at` and returns the
      # events it recorded. `misses` is updated only once the rows are committed.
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
            latest = db.exec_params(
              "SELECT DISTINCT ON (sub_position_id) sub_position_id, kind, hidden, instrument, side, leverage, open_price, size, margin, " \
              "exchange_opened_at FROM #{S}.lead_position_events WHERE unique_code = $1 ORDER BY sub_position_id, id DESC", [unique_code]
            ).to_h { |row| [row["sub_position_id"], row] }
            open_ids = latest.reject { |_, row| row["kind"] == "closed" }.keys
            events, counts = self.class.plan(positions: positions, open_ids: open_ids, ever_ids: latest.keys, first_sight: first_sight,
                                             complete: complete, misses: misses)
            recorded = events.map do |kind, subject|
              row = kind == "closed" ? closed_row(latest.fetch(subject["sub_position_id"])) : position_row(subject)
              row.merge("unique_code" => unique_code, "kind" => kind, "observed_at" => at)
                 .tap { |values| insert(db, values) }
            end
          end
        end
        misses.replace(counts)
        recorded
      end

      # Events with id greater than `after`, oldest first: a consumer keeps the last id it handled.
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
            "SELECT id, unique_code, sub_position_id, kind, observed_at, exchange_opened_at, hidden, instrument, side, leverage, " \
            "open_price, size, margin, mark_price, unrealized_pnl, " \
            "CASE WHEN kind = 'opened' AND exchange_opened_at IS NOT NULL THEN round(EXTRACT(EPOCH FROM observed_at - exchange_opened_at)::numeric, 3) END AS detection_lag_seconds " \
            "FROM #{S}.lead_position_events WHERE #{filters.join(' AND ')} ORDER BY id LIMIT $#{values.size}", values
          ).to_a
        end
      end

      # How late the lab learned of openings, overall (unique_code nil) and per trader. Only
      # openings that carry OKX's open time can be measured; hidden ones are counted apart.
      def lag
        @store.with do |db|
          db.exec_params(
            "SELECT unique_code, count(*) FILTER (WHERE exchange_opened_at IS NOT NULL) AS measured, " \
            "count(*) FILTER (WHERE exchange_opened_at IS NULL) AS unmeasured, " \
            "round(min(l)::numeric, 3) AS min_seconds, round((percentile_cont(0.5) WITHIN GROUP (ORDER BY l))::numeric, 3) AS median_seconds, " \
            "round((percentile_cont(0.9) WITHIN GROUP (ORDER BY l))::numeric, 3) AS p90_seconds, round(max(l)::numeric, 3) AS max_seconds " \
            "FROM (SELECT unique_code, exchange_opened_at, EXTRACT(EPOCH FROM observed_at - exchange_opened_at) AS l " \
            "FROM #{S}.lead_position_events WHERE kind = 'opened') o GROUP BY ROLLUP (unique_code) ORDER BY unique_code NULLS FIRST", []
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

      # A close repeats what the position looked like when it was last known open.
      def closed_row(last)
        row = { "sub_position_id" => last.fetch("sub_position_id"), "mark_price" => nil, "unrealized_pnl" => nil }
        DETAILS.each { |name| row[name] = last[name] }
        row["hidden"] = last.fetch("hidden") == "t"
        row
      end

      def insert(db, values)
        db.exec_params(
          "INSERT INTO #{S}.lead_position_events (#{COLUMNS.join(', ')}) VALUES (#{COLUMNS.each_index.map { |index| "$#{index + 1}" }.join(', ')})",
          COLUMNS.map { |column| column == "hidden" ? (values.fetch(column) ? "t" : "f") : values[column] }
        )
      end
    end
  end
end

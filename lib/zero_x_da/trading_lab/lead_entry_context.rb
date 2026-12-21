# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "time"
require_relative "research_store"
require_relative "okx_quotes"
require_relative "okx_market_context"

module ZeroXDA
  module TradingLab
    # Samples public market evidence for newly observed openings, from either
    # the direct watcher or the Prism projector. Runs outside the delivery loop.
    # A snapshot is available only after collection, never at the original signal.
    class LeadEntryContext
      S = ResearchStore::SCHEMA
      WINDOW_SECONDS = 120
      MAX_EVENTS = 20
      MAX_INSTRUMENTS = 4

      def initialize(store, market: OkxMarketContext.new, quotes: OkxQuotes.new, clock: -> { Time.now.utc })
        @store, @market, @quotes, @clock = store, market, quotes, clock
      end

      # Bounded work per pass; missing or expired observations are left missing.
      # Repeated polls/processes cannot replace a snapshot already stored.
      def collect
        now = @clock.call
        events = candidates(now)
        groups = events.group_by { |event| event.fetch("instrument") }.first(MAX_INSTRUMENTS)
        return 0 if groups.empty?

        quotes = @quotes.quotes(groups.map(&:first), refresh: true)
        groups.sum do |instrument, rows|
          next 0 unless rows.any? { |event| in_window?(event, @clock.call) }

          context = @market.context(instrument)
          collected_at = @clock.call
          rows.sum do |event|
            next 0 unless in_window?(event, collected_at)
            record(event, quotes.fetch(instrument), context, collected_at)
          end
        end
      end

      private

      def candidates(now)
        @store.with do |db|
          db.exec_params(<<~SQL, [(now - WINDOW_SECONDS).utc.iso8601(6), now.utc.iso8601(6), MAX_EVENTS]).to_a
            SELECT e.id, e.instrument, e.observed_at
            FROM #{S}.lead_position_events e
            LEFT JOIN #{S}.lead_entry_contexts c ON c.event_id = e.id
            WHERE e.kind = 'opened' AND e.instrument LIKE '%-USDT-SWAP'
              AND e.observed_at >= $1 AND e.observed_at <= $2 AND c.event_id IS NULL
            ORDER BY e.observed_at, e.id LIMIT $3
          SQL
        end
      end

      def in_window?(event, at)
        observed = Time.parse(event.fetch("observed_at"))
        at >= observed && at - observed <= WINDOW_SECONDS
      end

      def record(event, quote, context, at)
        # The SQL checks the event and deadline again, including when a second
        # collector races the first. No update, no historical backfill.
        @store.with do |db|
          db.exec_params(<<~SQL, [event.fetch("id"), event.fetch("instrument"), at.utc.iso8601(6), JSON.generate(quote), JSON.generate(context)]).cmd_tuples
            INSERT INTO #{S}.lead_entry_contexts (event_id, instrument, collected_at, quote, market_context)
            SELECT id, instrument, $3::timestamptz, $4::jsonb, $5::jsonb
            FROM #{S}.lead_position_events
            WHERE id = $1 AND instrument = $2 AND kind = 'opened'
              AND observed_at <= $3::timestamptz
              AND observed_at >= $3::timestamptz - interval '120 seconds'
            ON CONFLICT (event_id) DO NOTHING
          SQL
        end
      end
    end
  end
end

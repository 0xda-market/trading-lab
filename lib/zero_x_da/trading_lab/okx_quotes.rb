# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"
require_relative "okx_public"
require_relative "leaderboard_cache"

module ZeroXDA
  module TradingLab
    # The current quote of a known OKX contract, from the same exchange the positions come from:
    # the public REST `market/tickers` endpoint (last trade, best bid and ask, OKX's update time).
    # No key, no signature, market data only.
    #
    # One request serves every instrument of a type, so a view of many positions costs one call
    # per instrument type, cached for a few seconds. Freshness is judged when the quote is served,
    # from OKX's own update time against the lab's clock, so a cached quote can turn stale. A quote
    # that cannot be had is returned as `unavailable` with its reason, never as a guessed price.
    class OkxQuotes
      PATH = "/api/v5/market/tickers"
      SOURCE = "okx.market.tickers"
      INSTRUMENT = /\A[A-Z0-9]{1,20}-[A-Z0-9]{2,10}(?:-SWAP)?\z/
      DECIMAL = /\A\d+(?:\.\d+)?(?:[eE][-+]?\d{1,3})?\z/
      # Documented limit: 20 requests per 2 seconds per IP.
      MIN_INTERVAL_SECONDS = 0.1
      CACHE_SECONDS = 5
      # A quote OKX last updated longer ago than this is served as `stale`.
      STALE_AFTER_SECONDS = 60
      SHARED_THROTTLE = { lock: Mutex.new, last_request_at: nil }

      def initialize(transport: OkxPublic.default_transport, clock: -> { Time.now.utc }, cache: LeaderboardCache.new(ttl_seconds: CACHE_SECONDS, max_entries: 4),
                     monotonic: OkxPublic.monotonic, sleeper: ->(seconds) { sleep(seconds) }, throttle: SHARED_THROTTLE,
                     stale_after_seconds: STALE_AFTER_SECONDS, origin: OkxPublic::ORIGIN)
        @okx = OkxPublic.new(transport: transport, clock: monotonic, sleeper: sleeper, throttle: throttle, origin: origin,
                             min_interval: MIN_INTERVAL_SECONDS)
        @clock = clock
        @cache = cache
        @stale_after = stale_after_seconds
      end

      def self.instrument(name)
        raise ArgumentError, "instrument must look like BTC-USDT or BTC-USDT-SWAP" unless name.is_a?(String) && INSTRUMENT.match?(name)
        name
      end

      # Quotes for `instruments`, keyed by instrument. Every instrument gets an answer.
      def quotes(instruments, refresh: false)
        names = instruments.map { |name| self.class.instrument(name) }.uniq
        tables = names.map { |name| type(name) }.uniq.to_h do |kind|
          [kind, refresh ? table(kind) : @cache.fetch(kind) { table(kind) }]
        rescue OkxPublic::RateLimited
          [kind, :upstream_rate_limited]
        rescue OkxPublic::TransientError
          [kind, :upstream_unavailable]
        rescue OkxPublic::Error
          [kind, :upstream_data_error]
        end
        now = @clock.call
        names.to_h { |name| [name, serve(name, tables.fetch(type(name)), now)] }
      end

      def quote(instrument)
        quotes([instrument]).fetch(instrument)
      end

      private

      def type(name)
        name.end_with?("-SWAP") ? "SWAP" : "SPOT"
      end

      # Every ticker of one instrument type, validated row by row: a malformed row makes only that
      # instrument unavailable, never another one's price.
      def table(kind)
        rows = @okx.data(PATH, { "instType" => kind }, retry_transient: true)
        { fetched_at: @clock.call, rows: rows.each_with_object({}) { |row, table| table[row["instId"]] = row if row["instId"].is_a?(String) } }
      end

      def serve(name, table, now)
        return unavailable(name, table.to_s) if table.is_a?(Symbol)
        row = table[:rows][name]
        return unavailable(name, "not_listed", table[:fetched_at]) unless row
        values = ticker(row)
        return unavailable(name, "invalid_ticker", table[:fetched_at]) unless values
        age = (now - values.fetch(:updated_at)).round(3)
        {
          "instrument" => name, "source" => SOURCE, "status" => age > @stale_after ? "stale" : "fresh", "reason" => age > @stale_after ? "not_updated" : nil,
          "last" => values.fetch(:last), "bid" => values.fetch(:bid), "ask" => values.fetch(:ask),
          "exchange_updated_at" => values.fetch(:updated_at).iso8601(3), "fetched_at" => table[:fetched_at].utc.iso8601(3),
          "age_seconds" => format("%.3f", age), "stale_after_seconds" => @stale_after
        }
      end

      def unavailable(name, reason, fetched_at = nil)
        { "instrument" => name, "source" => SOURCE, "status" => "unavailable", "reason" => reason, "last" => nil, "bid" => nil, "ask" => nil,
          "exchange_updated_at" => nil, "fetched_at" => fetched_at&.utc&.iso8601(3), "age_seconds" => nil, "stale_after_seconds" => @stale_after }
      end

      def ticker(row)
        last = decimal(row["last"])
        stamp = row["ts"]
        return nil unless last && stamp.is_a?(String) && /\A\d{13}\z/.match?(stamp)
        bid = row["bidPx"] == "" ? nil : decimal(row["bidPx"])
        ask = row["askPx"] == "" ? nil : decimal(row["askPx"])
        return nil if (row["bidPx"] != "" && bid.nil?) || (row["askPx"] != "" && ask.nil?)
        return nil if bid && ask && BigDecimal(bid) > BigDecimal(ask)
        { last: last, bid: bid, ask: ask, updated_at: Time.at(Rational(Integer(stamp, 10), 1000)).utc }
      end

      def decimal(value)
        return nil unless value.is_a?(String) && DECIMAL.match?(value) && BigDecimal(value).positive?
        BigDecimal(value).to_s("F")
      end
    end
  end
end

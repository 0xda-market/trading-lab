# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require_relative "okx_public"
require_relative "okx_replay_history"

module ZeroXDA
  module TradingLab
    # What decides whether a leveraged position survives: OKX's mark price by hour and, where an hour
    # is not enough, by minute; the funding settled; and the contract's maintenance margin for a small
    # position. Public endpoints only. Each piece is read once. Anything OKX does not serve in full
    # raises Missing, so a gap is never taken for a calm market or for zero funding.
    class OkxMarkHistory
      class Missing < StandardError; end

      MARK = OkxReplayHistory::MARK
      FUNDING = OkxReplayHistory::FUNDING
      TIERS = "/api/v5/public/position-tiers"
      HOUR = 3_600_000
      MINUTE = 60_000
      PAGE = 300

      # `budget` bounds the whole report: at the shared spacing, about ten minutes of requests.
      def initialize(okx: OkxPublic.new(throttle: OkxReplayHistory::THROTTLE, min_interval: 0.22), budget: 2_500)
        @okx, @remaining = okx, budget
        @loaded, @hours, @funding, @maintenance, @minutes = {}, {}, {}, {}, {}
      end

      # Reads the hours and funding of a contract once for all the copies between these times.
      def load(instrument, from, to)
        known = @loaded[instrument]
        return if known && known.first <= from && known.last >= to
        @loaded[instrument] = [from, to]
        @hours[instrument] = attempt { candles(instrument, "1H", HOUR, from / HOUR * HOUR, to) }
        @funding[instrument] = attempt { settlements(instrument, from, to) }
        @maintenance[instrument] = attempt { tier(instrument) }
      end

      # Each is a hash of start time in ms to { open:, low:, high: }.
      def hours(instrument) = value(@hours, instrument)

      def minutes(instrument, hour)
        key = [instrument, hour]
        @minutes[key] = attempt { candles(instrument, "1m", MINUTE, hour, hour + HOUR) } unless @minutes.key?(key)
        value(@minutes, key)
      end

      # Settlement time in ms to the rate a long paid.
      def funding(instrument, from, to)
        rates = value(@funding, instrument)
        previous = rates.keys.select { |at| at <= from }.max
        raise Missing unless previous

        # Shorter schedules vary by contract. Eight hours is the longest regular interval.
        rates.each_key do |at|
          next if at <= from
          break if at >= to
          raise Missing if at - previous > 8 * HOUR
          previous = at
        end
        raise Missing if to - previous > 8 * HOUR

        rates
      end
      def maintenance(instrument) = value(@maintenance, instrument)

      # The mark price at the start of the minute that holds this time.
      def price(instrument, at)
        minute = at / MINUTE * MINUTE
        found = candles(instrument, "1m", MINUTE, minute, minute + MINUTE)
        (found[minute] || raise(Missing))[:open]
      end

      private

      def value(known, key)
        known[key] || raise(Missing)
      end

      def attempt
        yield
      rescue Missing, OkxPublic::Error
        nil
      end

      def candles(instrument, bar, width, from, to)
        found = {}
        cursor = to
        loop do
          rows = read(MARK, { "instId" => instrument, "bar" => bar, "after" => cursor.to_s, "before" => (from - 1).to_s, "limit" => PAGE.to_s }, Array)
          break if rows.empty?
          rows.each do |time, open, high, low, close|
            at = stamp(time)
            prices = [open, high, low, close].map { |text| number(text) }
            raise Missing unless at && at >= from && at < cursor && (at % width).zero? && prices.all? { |price| price&.positive? }
            o, h, l, c = prices
            raise Missing unless o.between?(l, h) && c.between?(l, h)
            found[at] = { open: o, low: l, high: h }
          end
          cursor = found.keys.min
          break if cursor <= from
        end
        found
      end

      # Keep recent pages even when the oldest holding predates retained settlements.
      def settlements(instrument, from, to)
        rates = {}
        cursor = to + 1
        while cursor > from
          rows = read(FUNDING, { "instId" => instrument, "after" => cursor.to_s, "limit" => "400" }, Hash)
          break if rows.empty?
          rows.each do |row|
            at, rate = stamp(row["fundingTime"]), number(row["realizedRate"])
            raise Missing unless row["instId"] == instrument && at && at < cursor && rate
            rates[at] = rate
          end
          cursor = rates.keys.min
        end
        rates.sort.to_h
      end

      def tier(instrument)
        rows = read(TIERS, { "instType" => "SWAP", "tdMode" => "isolated", "instFamily" => instrument.delete_suffix("-SWAP"), "tier" => "1" }, Hash)
        rate = number(rows.find { |row| row["tier"] == "1" }&.fetch("mmr", nil))
        raise Missing unless rate&.positive?
        rate
      end

      def read(path, query, type)
        raise Missing if @remaining <= 0
        @remaining -= 1
        @okx.data(path, query, rows: type, retry_transient: true)
      end

      def stamp(value)
        Integer(value, 10) if value.is_a?(String) && /\A\d{13}\z/.match?(value)
      end

      def number(value)
        BigDecimal(value) if value.is_a?(String) && /\A-?\d+(?:\.\d+)?(?:[eE][-+]?\d{1,3})?\z/.match?(value)
      end
    end
  end
end

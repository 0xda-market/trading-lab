# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require_relative "okx_public"

module ZeroXDA
  module TradingLab
    # One bounded reader per replay. The shared throttle also covers concurrent
    # jobs. An incomplete response must never silently become zero funding.
    class OkxReplayHistory
      MARK = "/api/v5/market/history-mark-price-candles"
      FUNDING = "/api/v5/public/funding-rate-history"
      THROTTLE = { lock: Mutex.new, last_request_at: nil }
      MINUTE = 60_000

      def initialize(okx: OkxPublic.new(throttle: THROTTLE, min_interval: 0.22), budget: 120)
        @okx, @remaining = okx, budget
      end

      def call(instrument, from, to)
        marks = {}
        (from...to).step(100 * MINUTE) do |start|
          finish = [start + 100 * MINUTE, to].min
          rows = read(MARK, { "instId" => instrument, "bar" => "1m", "after" => finish.to_s,
                              "before" => (start - 1).to_s, "limit" => "100" }, Array)
          rows.each do |row|
            time, open, high, low, close, confirmed = row
            at = stamp(time)
            prices = [open, high, low, close].map { |v| number(v) }
            return :invalid_mark unless at && at >= start && at < finish && (at % MINUTE).zero? &&
              !marks.key?(at) && confirmed == "1" && prices.all? { |v| v&.positive? }
            o, h, l, c = prices
            return :invalid_mark unless o.between?(l, h) && c.between?(l, h)
            marks[at] = { open: o, low: l, high: h }
          end
          return :missing_mark unless marks.size == (finish - from) / MINUTE
        end
        rates = settlements(instrument, from, to)
        return rates if rates.is_a?(Symbol)
        { marks: marks, rates: rates }
      rescue OkxPublic::UnknownInstrument
        :unknown_instrument
      end

      private

      # Walk backwards past entry so that an empty/truncated series cannot
      # qualify as a position with no payments. Exact fill boundaries excluded.
      def settlements(instrument, from, cursor)
        rates = {}
        loop do
          rows = read(FUNDING, { "instId" => instrument, "after" => cursor.to_s, "limit" => "400" }, Hash)
          return :missing_funding if rows.empty?
          times = rows.map do |row|
            at = stamp(row["fundingTime"])
            return :invalid_funding unless row["instId"] == instrument && at && at < cursor
            if at > from
              rate = number(row["realizedRate"])
              return :invalid_funding unless (at % MINUTE).zero? && rate && !rates.key?(at)
              rates[at] = rate
            end
            at
          end
          cursor = times.min
          return rates if cursor <= from
          return :missing_funding if rows.size < 400
        end
      end

      def read(path, query, type)
        raise ArgumentError, "history budget exceeded, lower max_positions" if @remaining <= 0
        @remaining -= 1
        @okx.data(path, query, rows: type)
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

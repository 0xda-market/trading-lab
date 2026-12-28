# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "bigdecimal"
require "json"

module ZeroXDA
  module TradingLab
    # Feeds one collect-quant window from the public OKX BTC-USD index. No login or key.
    # The index stands in for the Chainlink feed that settles the market, so every record
    # names OKX as provider and the collector marks the row `okx-proxy`.
    #
    # The price of a second is the last index update stamped at or before it. It is written
    # once a newer update proves nothing earlier is missing, or after GRACE_MS.
    class OkxIndexRelay
      URL = "wss://ws.okx.com/ws/v5/public"
      INDEX = "BTC-USD"
      WINDOW = 60
      # Observed delivery lag is 90-190 ms. The collector waits one second for the last price.
      GRACE_MS = 200
      # The index is pushed on change. An older price may be a stalled feed.
      STALE_MS = 5_000
      CHANNEL = { "channel" => "index-tickers", "instId" => INDEX }.freeze

      class Gap < StandardError; end

      # Epoch second of the first sample: the opening average covers start - 59 to start.
      def self.first_second(start)
        start - WINDOW + 1
      end

      def initialize(start, socket:, output:, now: -> { (Time.now.to_r * 1000).floor })
        @start, @socket, @output, @now = start, socket, output, now
        @second = self.class.first_second(start)
        @updates = []
        @samples = []
      end

      # Returns once the closing average has been written.
      def run
        @socket.send_text(JSON.generate("op" => "subscribe", "args" => [CHANNEL]))
        while @second <= @start + 300
          current = @now.call
          if due?(current)
            write_second
          else
            wait = [@second * 1000 + (newer? ? 0 : GRACE_MS) - current, 1].max
            message = @socket.read(wait / 1000.0)
            receive(message) if message
          end
        end
      end

      private

      def newer?
        @updates.any? && @updates.last.first > @second * 1000
      end

      def due?(current)
        current >= @second * 1000 + (newer? ? 0 : GRACE_MS)
      end

      def receive(message)
        frame = JSON.parse(message)
        raise Gap, unexpected(message) unless frame.is_a?(Hash)
        raise Gap, "OKX rejected the subscription: #{frame['code']}" if frame["event"] == "error"
        # Acknowledgements and service notices carry no price. A gap in prices fails on its own.
        return if frame.key?("event")
        data = frame["data"]
        raise Gap, unexpected(message) unless frame["arg"].is_a?(Hash) && frame["arg"].slice("channel", "instId") == CHANNEL &&
          data.is_a?(Array) && data.all? { |row| row.is_a?(Hash) && row["instId"] == INDEX }
        data.each { |row| add(row["ts"], row["idxPx"]) }
      rescue JSON::ParserError
        raise Gap, "frame is not JSON"
      end

      # The rejection keeps the frame's beginning: nothing else records it.
      def unexpected(message)
        "unexpected frame #{message[0, 200].inspect}"
      end

      def add(stamp, price)
        raise Gap, "invalid index update" unless stamp.is_a?(String) && stamp.match?(/\A\d{13}\z/) &&
          price.is_a?(String) && price.match?(/\A\d{1,12}(?:\.\d{1,12})?\z/) && BigDecimal(price).positive?
        ms = Integer(stamp, 10)
        raise Gap, "index updates out of order" if @updates.any? && ms < @updates.last.first
        @updates << [ms, BigDecimal(price)]
      end

      def write_second
        boundary = @second * 1000
        @updates.shift while @updates.size > 1 && @updates[1].first <= boundary
        ms, price = @updates.first
        raise Gap, "no index price for second #{@second - @start}" unless ms && ms <= boundary && boundary - ms <= STALE_MS
        @samples = (@samples << price).last(WINDOW)
        emit("price.crypto", price)
        if [@start, @start + 300].include?(@second)
          average = (@samples.sum / WINDOW).round(12, BigDecimal::ROUND_HALF_UP)
          emit("price.crypto.twap", average, "window_seconds" => WINDOW)
        end
        @second += 1
      end

      def emit(channel, value, extra = {})
        record = { "provider" => "okx", "symbol" => "btcusd", "channel" => channel,
                   "timestamp" => @second * 1000, "value" => value.to_s("F") }
        @output.write("#{JSON.generate(record.merge(extra))}\n")
        @output.flush
      end
    end
  end
end

# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "bigdecimal"
require_relative "okx_public"

module ZeroXDA
  module TradingLab
    # Public data of OKX's "BTC Up or Down 5min" event contracts: opening price, book, result and
    # the index that settles them. GET only, without credentials.
    class OkxEventMarket
      SERIES = "BTC-UPDOWN-5MIN"
      INDEX = "BTC-USDT"
      MARKETS = "/api/v5/public/event-contract/markets"
      BOOKS = "/api/v5/market/books"
      CANDLES = "/api/v5/market/index-candles"
      THROTTLE = { lock: Mutex.new, last_request_at: nil }
      DECIMAL = /\A\d{1,12}(?:\.\d{1,12})?\z/
      INSTRUMENT = /\A#{SERIES}-\d{6}-\d{4}-\d{4}\z/
      OUTCOMES = { "1" => "up", "2" => "down" }.freeze
      BOOK_AGE = 10

      class Invalid < StandardError; end

      def initialize(okx: OkxPublic.new(throttle: THROTTLE, min_interval: 0.12))
        @okx = okx
      end

      # The open contract that ends at `finish`: [instrument, opening price].
      def open(finish)
        row = markets("live", {}).find { |market| market["expTime"] == (finish * 1000).to_s }
        raise Invalid, "no open contract" unless row && INSTRUMENT.match?(row["instId"].to_s)
        strike = decimal(row["floorStrike"])
        raise Invalid, "opening price is not known" unless strike.positive?
        [row["instId"], strike]
      end

      # The latest index price and the last `count` completed one-minute closes, oldest first.
      def index(count, now)
        rows = @okx.data(CANDLES, { instId: INDEX, bar: "1m", limit: count + 2 }, rows: Array)
        done = rows.select { |row| row[5] == "1" }.first(count)
        times = done.map { |row| Integer(row[0], 10) }
        raise Invalid, "index minutes are incomplete" unless done.size == count && times.each_cons(2).all? { |a, b| a - b == 60_000 }
        raise Invalid, "index is stale" unless now.to_f - times.first / 1000.0 < 190
        [decimal(rows.first[4]), done.reverse.map { |row| decimal(row[4]) }]
      end

      # What can be bought: { "up" => [[price, size], ...], "down" => ... }. Yes and No share one
      # book: a bid for Up at 30 cents is an offer of Down at 70.
      def asks(instrument, now)
        book = @okx.data(BOOKS, { instId: instrument, sz: 20 }).first
        raise Invalid, "no book" unless book && book["asks"].is_a?(Array) && book["bids"].is_a?(Array)
        raise Invalid, "book is stale" unless (now.to_f - Integer(book["ts"].to_s, 10) / 1000.0).abs <= BOOK_AGE
        { "up" => levels(book["asks"]), "down" => levels(book["bids"]).map { |price, size| [1 - price, size] } }
      end

      # { "outcome", "settle", "strike" } of the contract that ended at `finish`, nil until OKX settles it.
      def result(finish)
        row = markets("expired", { after: finish * 1000 + 1, limit: 1 }).first
        return unless row && row["expTime"] == (finish * 1000).to_s && row["disputed"] != true
        outcome = OUTCOMES[row["outcome"]]
        outcome && { "outcome" => outcome, "settle" => decimal(row["settleValue"]).to_s("F"), "strike" => decimal(row["floorStrike"]).to_s("F") }
      end

      private

      def markets(state, query)
        @okx.data(MARKETS, { seriesId: SERIES, state: state }.merge(query))
      end

      def levels(rows)
        rows.map do |price, size|
          price = decimal(price)
          raise Invalid, "contract price is out of range" unless price.positive? && price < 1
          [price, decimal(size)]
        end
      end

      def decimal(value)
        raise Invalid, "expected a decimal string" unless value.is_a?(String) && DECIMAL.match?(value)
        BigDecimal(value)
      end
    end
  end
end

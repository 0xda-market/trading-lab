# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"
require_relative "okx_public"
require_relative "okx_quotes"
require_relative "leaderboard_cache"

module ZeroXDA
  module TradingLab
    # What the OKX market looks like around one contract, from OKX's public endpoints only: the move
    # over 24 hours, the funding rate, the open interest and who is long or short. No key, no
    # signature, market data only, and facts only: nothing here is a signal, a rating or a forecast,
    # and nothing in the screener or the paper bank reads it.
    #
    # Each section stands alone. One that OKX cannot give is `null` and named in `unavailable` with
    # its reason, never filled in from another source. Funding, open interest and the account ratio
    # exist only for perpetual swaps; a spot pair gets the 24 hour move and says so for the rest.
    # Account ratio and market-wide open interest are OKX's per-coin series (every contract of the
    # coin), hourly, so the 24 hour comparison is made against the hour 24 hours before the latest.
    class OkxMarketContext
      SOURCE = "okx.public"
      TICKER_PATH = "/api/v5/market/ticker"
      FUNDING_PATH = "/api/v5/public/funding-rate"
      OPEN_INTEREST_PATH = "/api/v5/public/open-interest"
      RATIO_PATH = "/api/v5/rubik/stat/contracts/long-short-account-ratio"
      COIN_OI_PATH = "/api/v5/rubik/stat/contracts/open-interest-volume"
      DECIMAL = /\A-?\d+(?:\.\d+)?(?:[eE][-+]?\d{1,3})?\z/
      STAMP = /\A\d{13}\z/
      DAY_MS = 86_400_000
      # Documented limits: 20 per 2 s for market and public data, 5 per 2 s for the rubik statistics.
      PUBLIC_INTERVAL_SECONDS = 0.1
      STATISTICS_INTERVAL_SECONDS = 0.4
      CACHE_SECONDS = 60
      STATISTICS_CACHE_SECONDS = 300

      def initialize(transport: OkxPublic.default_transport, clock: -> { Time.now.utc }, monotonic: OkxPublic.monotonic,
                     sleeper: ->(seconds) { sleep(seconds) }, origin: OkxPublic::ORIGIN,
                     cache: LeaderboardCache.new(ttl_seconds: CACHE_SECONDS, max_entries: 32),
                     statistics_cache: LeaderboardCache.new(ttl_seconds: STATISTICS_CACHE_SECONDS, max_entries: 32))
        @public = OkxPublic.new(transport: transport, clock: monotonic, sleeper: sleeper, origin: origin,
                                throttle: { lock: Mutex.new, last_request_at: nil }, min_interval: PUBLIC_INTERVAL_SECONDS)
        @statistics = OkxPublic.new(transport: transport, clock: monotonic, sleeper: sleeper, origin: origin,
                                    throttle: { lock: Mutex.new, last_request_at: nil }, min_interval: STATISTICS_INTERVAL_SECONDS)
        @clock = clock
        @cache = cache
        @statistics_cache = statistics_cache
      end

      def context(instrument)
        name = OkxQuotes.instrument(instrument)
        @cache.fetch(name) { build(name) }
      end

      private

      def build(name)
        swap = name.end_with?("-SWAP")
        coin = name.split("-").first
        sections = {}
        unavailable = {}
        gather = lambda do |key, applicable, &read|
          unless applicable
            sections[key] = nil
            unavailable[key] = "not_applicable"
            return
          end
          sections[key] = read.call
        rescue OkxPublic::UnknownInstrument
          sections[key] = nil
          unavailable[key] = "not_listed"
        rescue OkxPublic::RateLimited
          sections[key] = nil
          unavailable[key] = "upstream_rate_limited"
        rescue OkxPublic::TransientError
          sections[key] = nil
          unavailable[key] = "upstream_unavailable"
        rescue OkxPublic::Error
          sections[key] = nil
          unavailable[key] = "upstream_data_error"
        end
        gather.call("change_24h", true) { change(name) }
        gather.call("funding", swap) { funding(name) }
        gather.call("open_interest", swap) { open_interest(name, coin) }
        gather.call("account_ratio", swap) { account_ratio(coin) }
        { "instrument" => name, "source" => SOURCE, "fetched_at" => @clock.call.utc.iso8601(3),
          "status" => unavailable.reject { |_, reason| reason == "not_applicable" }.empty? ? "ok" : "partial" }
          .merge(sections).merge("unavailable" => unavailable)
      end

      def change(name)
        row = single(@public.data(TICKER_PATH, { "instId" => name }, retry_transient: true))
        last = positive(row["last"])
        open = positive(row["open24h"])
        stamp = time(row["ts"])
        raise OkxPublic::Error, "OKX ticker is invalid" unless last && open && stamp
        { "last" => text(last), "open_24h" => text(open), "high_24h" => text(positive(row["high24h"])), "low_24h" => text(positive(row["low24h"])),
          "change" => text(last / open - 1, 6), "exchange_updated_at" => stamp.iso8601(3) }
      end

      def funding(name)
        row = single(@public.data(FUNDING_PATH, { "instId" => name }, retry_transient: true))
        rate = decimal(row["fundingRate"])
        stamp = time(row["ts"])
        next_time = time(row["nextFundingTime"])
        raise OkxPublic::Error, "OKX funding is invalid" unless rate && stamp && next_time
        { "rate" => text(rate, 8), "next_funding_at" => next_time.iso8601, "exchange_updated_at" => stamp.iso8601(3),
          "interval_hours" => interval_hours(row) }
      end

      # The hours between two fundings, from OKX's own current and next funding times.
      def interval_hours(row)
        current = row["fundingTime"]
        following = row["nextFundingTime"]
        return nil unless [current, following].all? { |value| value.is_a?(String) && STAMP.match?(value) }
        span = Integer(following, 10) - Integer(current, 10)
        span.positive? ? text(BigDecimal(span.to_s) / 3_600_000, 2) : nil
      end

      def open_interest(name, coin)
        row = single(@public.data(OPEN_INTEREST_PATH, { "instType" => "SWAP", "instId" => name }, retry_transient: true))
        usd = positive(row["oiUsd"])
        stamp = time(row["ts"])
        raise OkxPublic::Error, "OKX open interest is invalid" unless usd && stamp
        series = hourly(COIN_OI_PATH, coin, 1)
        { "contract_usd" => text(usd, 2), "exchange_updated_at" => stamp.iso8601(3),
          "coin_total_usd_change_24h" => coin_change(series) }
      end

      # Change of the coin's total open interest between the hour a day before the latest and the latest.
      def coin_change(series)
        latest, before = latest_and_day_before(series)
        before && text(latest / before - 1, 6)
      end

      def account_ratio(coin)
        series = hourly(RATIO_PATH, coin, 1)
        latest, before = latest_and_day_before(series)
        { "long_short_ratio" => text(latest, 4), "long_short_ratio_24h_before" => before && text(before, 4),
          "as_of" => Time.at(series.first.first / 1000).utc.iso8601, "scope" => "all_swap_contracts_of_the_coin_by_accounts" }
      end

      # [milliseconds, value] rows of one coin, newest first, the value at `index` made a number. One
      # request serves every instrument of the coin, so it is cached longer than the contract data.
      def hourly(path, coin, index)
        rows = @statistics_cache.fetch([path, coin, index]) do
          rows = begin
            @statistics.data(path, { "ccy" => coin, "period" => "1H" }, rows: Array, retry_transient: true)
          rescue OkxPublic::Error => error
            # 51012: OKX keeps no statistics for this coin.
            raise OkxPublic::UnknownInstrument, "OKX keeps no statistics for this coin" if error.message.start_with?("OKX error 51012:")

            raise
          end
          rows.filter_map do |row|
            value = positive(row[index])
            [Integer(row[0], 10), value] if row[0].is_a?(String) && STAMP.match?(row[0]) && value
          end.sort_by { |row| -row.first }
        end
        raise OkxPublic::Error, "OKX series is empty" if rows.empty?
        rows
      end

      def latest_and_day_before(series)
        latest = series.first
        target = latest.first - DAY_MS
        before = series.find { |row| row.first == target }
        [latest.last, before&.last]
      end

      def single(rows)
        raise OkxPublic::Error, "OKX response has no data" unless rows.size == 1
        rows.first
      end

      def time(value)
        return nil unless value.is_a?(String) && STAMP.match?(value)
        Time.at(Rational(Integer(value, 10), 1000)).utc
      end

      def decimal(value)
        value.is_a?(String) && DECIMAL.match?(value) ? BigDecimal(value) : nil
      end

      def positive(value)
        number = value.is_a?(BigDecimal) ? value : decimal(value)
        number&.positive? ? number : nil
      end

      def text(value, digits = nil)
        return nil if value.nil?
        (digits ? value.round(digits) : value).to_s("F")
      end
    end
  end
end

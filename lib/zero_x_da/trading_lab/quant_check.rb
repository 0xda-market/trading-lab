# frozen_string_literal: true
# © 2026–2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "bigdecimal"
require "time"
require_relative "quant_replay"

module ZeroXDA
  module TradingLab
    # Whether a model knows more than the market, and what loss limits would have changed.
    # Pure: it reads the windows of one QuantReplay, oldest first.
    module QuantCheck
      # Share prices that separate the cheap, middle and dear bets.
      BANDS = { "cheap" => 0.0...0.3, "middle" => 0.3...0.7, "dear" => 0.7..1.0 }.freeze
      # Columns of a row in `bets`. Both expectations are sums of chances, so they compare with `wins`.
      BETS = %w[bets wins model_expected market_expected].freeze
      # The most one UTC day may lose, and the most the balance may fall below its best.
      DAY_LOSS = BigDecimal("5")
      PEAK_LOSS = BigDecimal("10")
      # Fewer windows than this are not enough for a normal approximation.
      MIN_WINDOWS = 30

      module_function

      def call(windows, name)
        filled = windows.filter_map do |window|
          trade = window.dig("models", name)
          trade.merge(window.slice("market_up", "outcome")) if trade["status"] == "paper_fill"
        end
        { "forecast" => forecast(windows, name), "bets" => bets(filled) }
      end

      # Squared error of the model's chance less that of the market's chance, over the same
      # windows, bets or not. Below zero the model is closer to what happened.
      def forecast(windows, name)
        gaps = windows.filter_map do |window|
          next unless (market = window["market_up"])
          up = window["outcome"] == "up" ? 1 : 0
          (window.dig("models", name, "p_up") - up)**2 - (market - up)**2
        end
        return { "windows" => gaps.size, "verdict" => "too few windows" } if gaps.size < MIN_WINDOWS
        mean = gaps.sum / gaps.size
        reach = 2 * Math.sqrt(gaps.sum { |gap| (gap - mean)**2 } / (gaps.size - 1) / gaps.size)
        verdict = if mean + reach < 0 then "model is better"
                  elsif mean - reach > 0 then "market is better"
                  else "no difference seen"
                  end
        { "windows" => gaps.size, "error_gap" => mean.round(4), "reach" => reach.round(4), "verdict" => verdict }
      end

      def bets(filled)
        BANDS.transform_values do |band|
          inside = filled.select { |trade| band.cover?(trade["price"].to_f) }
          # A partial sum would compare different samples with the same win count.
          market = if inside.all? { |trade| trade["market_up"] }
                     inside.sum(0.0) { |trade| trade["side"] == "up" ? trade["market_up"] : 1 - trade["market_up"] }.round(1)
                   end
          [inside.size, inside.count { |trade| trade["side"] == trade["outcome"] },
           inside.sum(0.0) { |trade| trade["side"] == "up" ? trade["p_up"] : 1 - trade["p_up"] }.round(1),
           market]
        end
      end

      # Reuse the baseline fill rules, with separate cash, high water mark and daily budget.
      class LimitedAccount < QuantReplay::Account
        def initialize
          super
          @days_ended = 0
        end

        def admit(start, intent, rate)
          return if @stopped_at || !intent
          day = start / 86_400
          if day != @day
            @day = day
            @opening = @cash
            @closed = false
          end
          return if @closed

          limit = intent.fetch(1)
          cost = limit * QuantReplay::SIZE + self.class.fee(limit, rate)
          if @peak - @cash + cost > PEAK_LOSS
            @stopped_at = Time.at(start).utc.iso8601
          elsif @opening - @cash + cost > DAY_LOSS
            @closed = true
            @days_ended += 1
          else
            return intent
          end
          nil
        end

        def summary
          super.slice("fills", "net_pnl", "max_drawdown").merge("days_ended" => @days_ended, "stopped_at" => @stopped_at)
        end
      end
    end
  end
end

# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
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
          trade.merge(window.slice("start", "outcome")) if trade["status"] == "paper_fill"
        end
        { "forecast" => forecast(windows, name), "bets" => bets(filled), "limited" => limited(filled) }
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
          [inside.size, inside.count { |trade| trade["side"] == trade["outcome"] },
           inside.sum(0.0) { |trade| trade["side"] == "up" ? trade["p_up"] : 1 - trade["p_up"] }.round(1),
           inside.sum(0.0) { |trade| trade["price"].to_f }.round(1)]
        end
      end

      # The same bets under the limits. A bet that could break a limit by losing is not made: it
      # ends the day, or the whole game. So no loss ever goes past a limit.
      def limited(filled)
        net = peak = fall = BigDecimal("0")
        days = Hash.new(BigDecimal("0"))
        closed = {}
        made = 0
        stopped = nil
        filled.each do |trade|
          day = trade["start"] / 86_400
          next if closed[day]
          price, fee, pnl = trade.values_at("price", "fee", "pnl").map { |value| BigDecimal(value) }
          cost = price * QuantReplay::SIZE + fee
          if peak - net + cost > PEAK_LOSS
            stopped = Time.at(trade["start"]).utc.iso8601
            break
          elsif cost - days[day] > DAY_LOSS
            closed[day] = true
            next
          end
          made += 1
          net += pnl
          days[day] += pnl
          peak = [peak, net].max
          fall = [fall, peak - net].max
        end
        { "fills" => made, "net_pnl" => net.to_s("F"), "max_drawdown" => fall.to_s("F"), "days_ended" => closed.size, "stopped_at" => stopped }
      end
    end
  end
end

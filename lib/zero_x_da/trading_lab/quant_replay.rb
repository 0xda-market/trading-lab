# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "bigdecimal"
require "json"

module ZeroXDA
  module TradingLab
    # One forecast per non-overlapping five-minute BTC window. No network or orders.
    class QuantReplay
      MODELS = %w[raw kalman_bs kalman_twap monte_carlo].freeze
      HORIZON = 53
      PATHS = 1024
      SIZE = 5
      INITIAL = BigDecimal("100")
      LIMIT = BigDecimal("5")
      EDGE = BigDecimal("0.02")
      ZERO = BigDecimal("0")

      def self.call(rows, holdout_at:)
        new.run(rows, holdout_at)
      end

      def run(rows, cutoff)
        check(cutoff.is_a?(Integer) && cutoff.positive?)
        previous = settled = 0
        results = []
        groups = {}
        rows.each_with_index do |row, index|
          check(row.is_a?(Hash) && row["rule"] == "btc-usd-chainlink-60s-up-gte")
          start = timestamp(row.fetch("start"))
          check(start >= previous && (start % 300).zero?)
          previous = start + 300
          check(previous <= cutoff || start >= cutoff)
          phase = start >= cutoff ? "holdout" : "development"
          accounts = groups[phase] ||= MODELS.to_h { |name| [name, Account.new] }
          time = previous - HORIZON
          strike = decimal(row.fetch("opening_twap"))
          prices = row.fetch("ticks")
          check(prices.is_a?(Array) && prices.size == 61)
          values = prices.map.with_index do |tick, i|
            check(tick.is_a?(Array) && tick.size == 3 && tick[0] == time - 60 + i)
            check(timestamp(tick[1]).between?(tick[0] * 1000, time * 1000 + 250))
            decimal(tick[2]).to_f
          end
          check(prices.each_cons(2).all? { |a, b| a[1] <= b[1] })
          probs = forecast(values, strike.to_f, start)
          fee = decimal(row.fetch("fee_rate"), zero: true)
          check(fee < 1 && decimal(row.fetch("min_shares")) <= SIZE)
          decision = time * 1000 + 250
          check(settled <= decision)
          asks = book(row.fetch("decision"), decision - 250, decision)
          intents = probs.transform_values { |p| choose(p, asks, fee) }
          # A later snapshot may reject a limit order. It cannot change its side or limit.
          later = row.fetch("execution")
          fills = later.nil? ? nil : book(later, decision + 500, decision + 750)
          final = decimal(row.fetch("closing_twap"))
          outcome = final >= strike ? "up" : "down"
          settled = timestamp(row.fetch("resolved_ms"))
          check(settled >= previous * 1000)
          details = probs.to_h do |name, p|
            trade = accounts.fetch(name).record(p, intents[name], fills, outcome, fee)
            [name, trade.merge("p_up" => p)]
          end
          results << { "start" => start, "phase" => phase, "outcome" => outcome,
                       "decision_ms" => decision, "execution_ms" => later&.fetch("ms"),
                       "resolved_ms" => row["resolved_ms"], "models" => details }
        rescue KeyError, ArgumentError, TypeError, NoMethodError => e
          raise ArgumentError, "window #{index + 1}: #{e.message}"
        end
        check(groups.size == 2)
        { "schema" => "btc-quant-paper-v1", "holdout_at" => cutoff,
          "summary" => groups.transform_values { |group| group.transform_values(&:summary) },
          "windows" => results }
      end

      private

      def check(valid)
        raise ArgumentError, "invalid or noncausal input" unless valid
      end

      def timestamp(value)
        check(value.is_a?(Integer) && value.positive?)
        value
      end

      def decimal(s, zero: false)
        check(s.is_a?(String) && /\A\d{1,12}(?:\.\d{1,12})?\z/.match?(s))
        number = BigDecimal(s)
        check(zero || number.positive?)
        number
      end

      def book(snapshot, earliest, latest)
        check(timestamp(snapshot.fetch("ms")).between?(earliest, latest))
        check(timestamp(snapshot.fetch("source_ms")).between?(earliest, snapshot["ms"]))
        %w[up down].to_h do |side|
          price, depth = snapshot.fetch(side)
          ask = decimal(price)
          check(ask < 1)
          [side, [ask, decimal(depth, zero: true)]]
        end
      end

      def cdf(z)
        0.5 * Math.erfc(-z / Math.sqrt(2))
      end

      def forecast(values, strike, seed)
        logs = values.map { |v| Math.log(v / strike) * 10_000 }
        variance = logs.each_cons(2).sum { |a, b| (b - a)**2 } / (logs.size - 1)
        check(variance.positive?)
        mean = logs.first
        uncertainty = 2.0
        logs.drop(1).each do |z|
          prior = uncertainty + variance
          gain = prior / (prior + 6.0)
          mean += gain * (z - mean)
          uncertainty = prior * (1 - gain)
        end
        sigma = Math.sqrt(variance) / 10_000
        vol = sigma * Math.sqrt(HORIZON)
        spot = Math.exp(mean / 10_000)
        known = values.last(60 - HORIZON).sum / strike
        # Arithmetic Brownian approximation for the sum of future prices.
        scale = spot * sigma * Math.sqrt((1..HORIZON).sum { |i| i * i })
        { "raw" => cdf((logs.last / 10_000 - vol**2 / 2) / vol),
          "kalman_bs" => cdf((mean / 10_000 - vol**2 / 2) / vol),
          "kalman_twap" => cdf((known + HORIZON * spot - 60) / scale),
          "monte_carlo" => simulate(known, spot, sigma, seed) }
      end

      def simulate(known, spot, sigma, seed)
        rng = Random.new(seed)
        wins = 0
        (PATHS / 2).times do
          a = b = spot
          left = right = known
          HORIZON.times do
            z = Math.sqrt(-2 * Math.log(1 - rng.rand)) * Math.cos(2 * Math::PI * rng.rand)
            a *= Math.exp(sigma * z - sigma**2 / 2)
            b *= Math.exp(-sigma * z - sigma**2 / 2)
            left += a
            right += b
          end
          wins += 1 if left >= 60
          wins += 1 if right >= 60
        end
        wins.fdiv(PATHS)
      end

      def choose(p, asks, rate)
        candidates = asks.filter_map do |side, (ask, depth)|
          next if depth < SIZE
          chance = BigDecimal((side == "up" ? p : 1 - p).to_s)
          edge = chance - ask - Account.fee(ask, rate) / SIZE
          [side, ask, edge] if edge >= EDGE
        end
        candidates.max_by(&:last)
      end

      class Account
        def initialize
          @cash = @peak = INITIAL
          @fees = @drawdown = ZERO
          @count = @trades = @wins = 0
          @brier = 0.0
        end

        def self.fee(price, rate)
          (SIZE * rate * price * (1 - price)).round(5, BigDecimal::ROUND_HALF_UP)
        end

        def record(p, intent, fills, outcome, rate)
          @count += 1
          @brier += (p - (outcome == "up" ? 1 : 0))**2
          return { "status" => "skip" } unless intent
          side, limit, edge = intent
          result = { "side" => side, "limit" => limit.to_s("F"), "edge" => edge.to_s("F") }
          return result.merge("status" => "missing_book") unless fills
          price, depth = fills.fetch(side)
          return result.merge("status" => "unfilled") if depth < SIZE || price > limit
          fee = self.class.fee(price, rate)
          cost = price * SIZE + fee
          return result.merge("status" => "risk_limit") if cost > [LIMIT, @cash].min
          won = side == outcome
          pnl = (won ? SIZE : 0) - cost
          @trades += 1
          @wins += 1 if won
          @fees += fee
          @cash += pnl
          @peak = [@peak, @cash].max
          @drawdown = [@drawdown, @peak - @cash].max
          result.merge("status" => "paper_fill", "price" => price.to_s("F"),
                       "fee" => fee.to_s("F"), "pnl" => pnl.to_s("F"))
        end

        def summary
          { "forecasts" => @count, "fills" => @trades, "wins" => @wins,
            "brier" => @brier / @count, "fees" => @fees.to_s("F"),
            "net_pnl" => (@cash - INITIAL).to_s("F"), "max_drawdown" => @drawdown.to_s("F"),
            "mean_pnl" => @trades.positive? ? ((@cash - INITIAL) / @trades).round(8).to_s("F") : nil }
        end
      end
    end
  end
end

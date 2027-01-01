# frozen_string_literal: true
# © 2026–2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "bigdecimal"
require "json"

module ZeroXDA
  module TradingLab
    # One forecast per non-overlapping five-minute BTC window. No network or orders.
    class QuantReplay
      MODELS = %w[raw kalman_bs kalman_twap monte_carlo].freeze
      HORIZON = 53
      PATHS = 16_384
      # Largest share of observed variance attributed to noise; keeps volatility positive.
      MAX_NOISE_SHARE = 0.45
      # A quiet book is still valid; an older one may be a stalled feed.
      BOOK_AGE_MS = 2_000
      SIZE = 5
      INITIAL = BigDecimal("100")
      LIMIT = BigDecimal("5")
      EDGE = BigDecimal("0.02")
      ZERO = BigDecimal("0")

      # Without a cutoff every window belongs to one phase, `all`, with one account per model.
      def self.call(rows, holdout_at: nil, limited: nil)
        new.run(rows, holdout_at, limited)
      end

      def run(rows, cutoff, limited = nil)
        check(!limited || cutoff.nil?, "limited accounts require a single phase")
        check(cutoff.nil? || (cutoff.is_a?(Integer) && cutoff.positive? && (cutoff % 300).zero?), "cutoff must be a positive multiple of 300")
        previous = settled = 0
        source = nil
        mismatches = 0
        results = []
        groups = {}
        missing = (cutoff ? %w[development holdout] : %w[all]).to_h { |name| [name, 0] }
        rows.each_with_index do |row, index|
          check(row.is_a?(Hash) && row["rule"] == "btc-usd-chainlink-60s-up-gte", "unsupported rule")
          origin = row.fetch("source", "chainlink")
          check(%w[chainlink okx-proxy].include?(origin), "unsupported source")
          check((source ||= origin) == origin, "sources must not be mixed")
          start = timestamp(row.fetch("start"))
          check((start % 300).zero?, "start is not aligned to 300 seconds")
          check(start >= previous, "duplicate or out-of-order window")
          if previous.positive? && cutoff.nil?
            missing["all"] += (start - previous) / 300
          elsif previous.positive?
            missing["development"] += [([start, cutoff].min - previous) / 300, 0].max
            missing["holdout"] += [(start - [previous, cutoff].max) / 300, 0].max
          end
          previous = start + 300
          phase = if cutoff.nil? then "all"
                  elsif start >= cutoff then "holdout"
                  else "development"
                  end
          accounts = groups[phase] ||= MODELS.to_h { |name| [name, Account.new] }
          time = previous - HORIZON
          strike = decimal(row.fetch("opening_twap"))
          # Rows without the moment of the decision were decided 250 ms after the last tick.
          decision = timestamp(row.fetch("decision_ms", time * 1000 + 250))
          check(decision.between?(time * 1000, time * 1000 + 1_000), "decision was not made within a second of the last tick")
          prices = row.fetch("ticks")
          check(prices.is_a?(Array) && prices.size == 61, "expected 61 ticks")
          values = prices.map.with_index do |tick, i|
            check(tick.is_a?(Array) && tick.size == 3 && tick[0] == time - 60 + i, "tick #{i + 1} is malformed or not consecutive")
            check(timestamp(tick[1]).between?(tick[0] * 1000, decision), "tick #{i + 1} was received outside its causal interval")
            decimal(tick[2]).to_f
          end
          check(prices.each_cons(2).all? { |a, b| a[1] <= b[1] }, "ticks are not in receipt order")
          probs = forecast(values, strike.to_f, start)
          fee = decimal(row.fetch("fee_rate"), zero: true)
          check(fee < 1, "fee_rate must be below 1")
          check(decimal(row.fetch("min_shares")) <= SIZE, "min_shares exceeds the order size")
          check(settled <= decision, "previous settlement was not known at the decision")
          early = row.fetch("decision")
          asks = early.nil? ? nil : book(early, time * 1000, decision, "decision")
          intents = asks ? probs.transform_values { |p| choose(p, asks, fee) } : {}
          # Admit each independent account before reading the execution book or outcome.
          admitted = limited&.to_h do |name, account|
            [name, account.admit(start, intents[name], fee)]
          end
          # A later snapshot may reject a limit order. It cannot change its side or limit.
          later = row.fetch("execution")
          fills = later.nil? ? nil : book(later, decision + 500, decision + 1_500, "execution")
          final = decimal(row.fetch("closing_twap"))
          outcome = observed = final >= strike ? "up" : "down"
          if source != "chainlink"
            # Proxy averages only approximate the oracle. The published result decides.
            outcome = row.fetch("outcome")
            check(%w[up down].include?(outcome), "outcome must be up or down")
            mismatches += 1 if outcome != observed
          end
          settled = timestamp(row.fetch("resolved_ms"))
          check(settled >= previous * 1000, "resolved before the window closed")
          details = probs.to_h do |name, p|
            limited.fetch(name).record(p, admitted[name], fills, outcome, fee) if limited
            trade = accounts.fetch(name).record(p, intents[name], fills, outcome, fee)
            trade = trade.merge("status" => "missing_decision") unless asks
            accounts.fetch(name).tally(trade["status"])
            [name, trade.merge("p_up" => p)]
          end
          results << { "start" => start, "phase" => phase, "outcome" => outcome, "market_up" => asks && market(asks),
                       "decision_ms" => decision, "execution_ms" => later&.fetch("ms"),
                       "resolved_ms" => row["resolved_ms"], "models" => details }
        rescue KeyError, ArgumentError, TypeError, NoMethodError => e
          raise ArgumentError, "window #{index + 1}: #{e.message}"
        end
        check(groups.size == (cutoff ? 2 : 1), cutoff ? "both phases need at least one window" : "no windows")
        { "schema" => "btc-quant-paper-v1", "source" => source, "proxy_mismatches" => mismatches, "holdout_at" => cutoff, "missing_windows" => missing,
          "summary" => groups.transform_values { |group| group.transform_values(&:summary) },
          "windows" => results }
      end

      private

      def check(valid, reason)
        raise ArgumentError, reason unless valid
      end

      def timestamp(value)
        check(value.is_a?(Integer) && value.positive?, "timestamp must be a positive integer")
        value
      end

      def decimal(s, zero: false)
        check(s.is_a?(String) && /\A\d{1,12}(?:\.\d{1,12})?\z/.match?(s), "expected an unsigned decimal string")
        number = BigDecimal(s)
        check(zero || number.positive?, "decimal must be positive")
        number
      end

      def book(snapshot, earliest, latest, label)
        captured = timestamp(snapshot.fetch("ms"))
        check(captured.between?(earliest, latest), "#{label} book was captured outside its interval")
        source = timestamp(snapshot.fetch("source_ms"))
        check(source <= captured, "#{label} book source is later than its capture")
        check(captured - source <= BOOK_AGE_MS, "#{label} book is stale")
        # A null side has no asks and cannot be bought.
        %w[up down].filter_map do |side|
          quote = snapshot.fetch(side)
          next if quote.nil?
          price, depth = quote
          ask = decimal(price)
          check(ask < 1, "#{label} ask must be below 1")
          [side, [ask, decimal(depth, zero: true)]]
        end.to_h
      end

      def cdf(z)
        0.5 * Math.erfc(-z / Math.sqrt(2))
      end

      def forecast(values, strike, seed)
        logs = values.map { |v| Math.log(v / strike) * 10_000 }
        moves = logs.each_cons(2).map { |a, b| b - a }
        observed = moves.sum { |move| move**2 } / moves.size
        check(observed.positive?, "price has zero variance")
        # Noise R on a random walk with step variance Q gives moves of variance
        # Q + 2R and lag-one autocovariance -R.
        lagged = moves.each_cons(2).sum { |a, b| a * b } / (moves.size - 1)
        noise = (-lagged).clamp(0.0, MAX_NOISE_SHARE * observed)
        variance = observed - 2 * noise
        mean = logs.first
        uncertainty = noise
        logs.drop(1).each do |z|
          prior = uncertainty + variance
          gain = prior / (prior + noise)
          mean += gain * (z - mean)
          uncertainty = prior * (1 - gain)
        end
        raw_vol = Math.sqrt(observed * HORIZON) / 10_000
        sigma = Math.sqrt(variance) / 10_000
        vol = sigma * Math.sqrt(HORIZON)
        spot = Math.exp(mean / 10_000)
        known = values.last(60 - HORIZON).sum / strike
        # Arithmetic Brownian approximation for the sum of future prices.
        scale = spot * sigma * Math.sqrt((1..HORIZON).sum { |i| i * i })
        { "raw" => cdf((logs.last / 10_000 - raw_vol**2 / 2) / raw_vol),
          "kalman_bs" => cdf((mean / 10_000 - vol**2 / 2) / vol),
          "kalman_twap" => cdf((known + HORIZON * spot - 60) / scale),
          "monte_carlo" => simulate(known, spot, sigma, seed) }
      end

      def simulate(known, spot, sigma, seed)
        rng = Random.new(seed)
        drift = Math.exp(-sigma**2 / 2)
        wins = 0
        (PATHS / 2).times do
          a = b = spot
          left = right = known
          HORIZON.times do
            z = Math.sqrt(-2 * Math.log(1 - rng.rand)) * Math.cos(2 * Math::PI * rng.rand)
            step = Math.exp(sigma * z)
            a *= step * drift
            b *= drift / step
            left += a
            right += b
          end
          wins += 1 if left >= 60
          wins += 1 if right >= 60
        end
        wins.fdiv(PATHS)
      end

      # The market's own chance of "up": halfway between buying up and the price that buying down implies.
      def market(asks)
        return unless asks.size == 2
        ((asks["up"].first + 1 - asks["down"].first) / 2).to_f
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
          @statuses = Hash.new(0)
        end

        def tally(status)
          @statuses[status] += 1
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
          price, depth = fills[side]
          return result.merge("status" => "unfilled") if price.nil? || depth < SIZE || price > limit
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
            "statuses" => @statuses.sort.to_h,
            "brier" => @brier / @count, "fees" => @fees.to_s("F"),
            "net_pnl" => (@cash - INITIAL).to_s("F"), "max_drawdown" => @drawdown.to_s("F"),
            "mean_pnl" => @trades.positive? ? ((@cash - INITIAL) / @trades).round(8).to_s("F") : nil }
        end
      end
    end
  end
end

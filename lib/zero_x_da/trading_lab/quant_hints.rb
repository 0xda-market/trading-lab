# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "json"
require "time"
require_relative "okx_event_market"
require_relative "quant_hint"
require_relative "research_store"

module ZeroXDA
  module TradingLab
    # Makes one paper hint per five-minute window in the background, looks at the price again after
    # a person's reaction time, and settles the hint with OKX's own result. It never orders anything.
    class QuantHints
      TABLE = "#{ResearchStore::SCHEMA}.quant_hints"
      # A hint or a price that is this late is not used: it would describe another moment.
      LATE = 5
      SETTLE_EVERY = 5
      SETTLE_BATCH = 5
      RECENT = 20

      def initialize(store, market: OkxEventMarket.new, now: -> { Time.now }, wait: ->(s) { sleep(s) }, logger: $stderr)
        @store, @market, @now, @wait, @logger = store, market, now, wait, logger
        @settled_at = 0
      end

      def start
        Thread.new do
          loop do
            tick
            @wait.call(1)
          end
        end
        self
      end

      def tick
        time = @now.call.to_f
        start = time.to_i / QuantHint::WINDOW * QuantHint::WINDOW
        due = start + QuantHint::WINDOW - QuantHint::LEAD
        if time.between?(due, due + LATE)
          hint(start, due) unless @hinted == start
        elsif @bet && time >= @bet[:due]
          look(@bet)
        elsif (time < due - 10 || time > due + QuantHint::REACTION + LATE) && time - @settled_at >= SETTLE_EVERY
          @settled_at = time
          settle(time)
        end
      rescue StandardError => error
        log(error)
      end

      # The hint of the window that is still open, for a reader at `now`.
      def current(now)
        start = now.to_i / QuantHint::WINDOW * QuantHint::WINDOW
        row = query("SELECT data FROM #{TABLE} WHERE start = $1 AND kind = 'hint'", [start]).first
        row && JSON.parse(row["data"]).merge("start" => iso(start), "ends_at" => iso(start + QuantHint::WINDOW))
      end

      def summary(now)
        bets = bets(0)
        today = bets.select { |bet| bet["start"] >= midnight(now) }
        seen = query("SELECT count(*) AS count, min(start) AS first FROM #{TABLE} WHERE kind = 'hint'").first
        first = seen["first"]&.to_i
        # Windows whose moment for a hint has passed.
        due = first && (now.to_i - QuantHint::WINDOW + QuantHint::LEAD - LATE - first) / QuantHint::WINDOW + 1
        { "windows" => { "first" => first && iso(first), "hinted" => seen["count"].to_i, "due" => [due || 0, seen["count"].to_i].max },
          "today" => { "net_pnl" => QuantHint.text(QuantHint.net(today)), "paused" => QuantHint.net(today) <= -QuantHint::DAILY_LOSS },
          "account" => QuantHint.account(bets),
          "recent" => bets.last(RECENT).reverse.map { |bet| recent(bet) } }
      end

      private

      def hint(start, due)
        finish = start + QuantHint::WINDOW
        instrument, strike = @market.open(finish)
        price, closes = @market.index(QuantHint::MOVES + 1, @now.call)
        asks = @market.asks(instrument, @now.call)
        p_up = QuantHint.chance(price, strike, closes)
        choice = QuantHint.choose(p_up, asks)
        status = if choice.nil? then "skip"
                 elsif QuantHint.net(bets(midnight(@now.call))) <= -QuantHint::DAILY_LOSS then "paused"
                 else "bet"
                 end
        decided = @now.call
        raise OkxEventMarket::Invalid, "late hint" if decided.to_f > due + LATE
        data = { "status" => status, "instrument" => instrument, "decided_at" => decided.utc.iso8601(3), "p_up" => p_up.round(4),
                 "price" => QuantHint.text(price), "strike" => QuantHint.text(strike),
                 "asks" => asks.transform_values { |levels| levels.min_by(&:first)&.map { |value| QuantHint.text(value) } } }
        save(start, "hint", data.merge(choice || {}))
        @hinted = start
        @bet = { start: start, instrument: instrument, hint: choice, due: decided.to_f + QuantHint::REACTION } if status == "bet"
      end

      # A bet without a fill row was not looked at in time and is never counted as a bet.
      def look(bet)
        return @bet = nil if @now.call.to_f > bet[:due] + LATE
        asks = @market.asks(bet[:instrument], @now.call)
        seen = @now.call
        @bet = nil
        return if seen.to_f > bet[:due] + LATE
        save(bet[:start], "fill", { "seen_at" => seen.utc.iso8601(3) }.merge(QuantHint.fill(bet[:hint], asks) || {}))
      end

      def settle(time)
        # The latest first: one result that never comes must not hold up the others.
        rows = query(<<~SQL, [time.to_i - QuantHint::WINDOW, SETTLE_BATCH])
          SELECT h.start, h.data AS hint, f.data AS fill FROM #{TABLE} h
          LEFT JOIN #{TABLE} f ON f.start = h.start AND f.kind = 'fill'
          WHERE h.kind = 'hint' AND h.start < $1 AND NOT EXISTS (SELECT 1 FROM #{TABLE} r WHERE r.start = h.start AND r.kind = 'result')
          ORDER BY h.start DESC LIMIT $2
        SQL
        rows.each do |row|
          start = row["start"].to_i
          result = @market.result(start + QuantHint::WINDOW)
          next unless result
          fill = row["fill"] && JSON.parse(row["fill"])
          pnl = fill&.key?("price") ? QuantHint.text(QuantHint.pnl(JSON.parse(row["hint"]), fill, result["outcome"])) : nil
          save(start, "result", result.merge("pnl" => pnl))
        end
      end

      # Settled hints that asked to buy, oldest first.
      def bets(since)
        query(<<~SQL, [since]).map { |row| { "start" => row["start"].to_i }.merge(%w[hint fill result].to_h { |key| [key, row[key] && JSON.parse(row[key])] }) }
          SELECT h.start, h.data AS hint, f.data AS fill, r.data AS result FROM #{TABLE} h
          JOIN #{TABLE} r ON r.start = h.start AND r.kind = 'result'
          LEFT JOIN #{TABLE} f ON f.start = h.start AND f.kind = 'fill'
          WHERE h.kind = 'hint' AND h.data->>'status' = 'bet' AND h.start >= $1 ORDER BY h.start
        SQL
      end

      def recent(bet)
        bet["hint"].slice("side", "limit", "contracts", "p_up").merge(
          "start" => iso(bet["start"]), "paid" => bet.dig("fill", "price"), "outcome" => bet["result"]["outcome"], "pnl" => bet["result"]["pnl"]
        )
      end

      def save(start, kind, data)
        query("INSERT INTO #{TABLE} (start, kind, data) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING", [start, kind, JSON.generate(data)])
      end

      def query(sql, params = [])
        @store.with { |db| db.exec_params(sql, params).to_a }
      end

      def midnight(time)
        time.to_i / 86_400 * 86_400
      end

      def iso(seconds)
        Time.at(seconds).utc.iso8601
      end

      def log(error)
        kind = error.is_a?(OkxEventMarket::Invalid) || error.is_a?(ArgumentError) ? error.message[0, 100] : error.class.name
        @logger&.puts(JSON.generate(error_id: "market.trading.quant_hints.failed", failure_kind: kind))
      end
    end
  end
end

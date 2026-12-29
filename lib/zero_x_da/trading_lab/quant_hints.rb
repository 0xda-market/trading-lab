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
    # Makes one paper hint per five-minute window in the background, looks at the book again after
    # a person's reaction time, and settles the window with OKX's own result. It never orders anything.
    # Windows without a bet are recorded the same way: they show whether the model or the market knows more.
    class QuantHints
      TABLE = "#{ResearchStore::SCHEMA}.quant_hints"
      # A hint or a price that is this late is not used: it would describe another moment.
      LATE = 5
      SETTLE_EVERY = 5
      SETTLE_BATCH = 5
      # A result that has not come by then is given up.
      SETTLE_WITHIN = 7 * 86_400
      RECENT = 20
      SHOWN = %w[status side limit contracts price edge p_up index strike decided_at instrument].freeze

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
        elsif @open && time >= @open[:due]
          look(@open)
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
        row && JSON.parse(row["data"]).slice(*SHOWN).merge("start" => iso(start), "ends_at" => iso(start + QuantHint::WINDOW))
      end

      def summary(now)
        all = purchases(0)
        bets = sent(all)
        today = bets.select { |bet| bet["start"] >= midnight(now) }
        seen = query("SELECT count(*) AS count, min(start) AS first FROM #{TABLE} WHERE kind = 'hint'").first
        first = seen["first"]&.to_i
        # Windows whose moment for a hint has passed.
        due = first && (now.to_i - QuantHint::WINDOW + QuantHint::LEAD - LATE - first) / QuantHint::WINDOW + 1
        { "windows" => { "first" => first && iso(first), "hinted" => seen["count"].to_i, "due" => [due || 0, seen["count"].to_i].max },
          "today" => { "net_pnl" => QuantHint.text(QuantHint.net(today)), "paused" => QuantHint.net(today) <= -QuantHint::DAILY_LOSS },
          "account" => QuantHint.account(bets),
          # The daily loss limit protects a person, but it also hides most of the evidence.
          "account_without_limit" => QuantHint.account(all),
          "forecast" => QuantHint.forecast(forecasts),
          "recent" => bets.last(RECENT).reverse.map { |bet| recent(bet) } }
      end

      private

      def hint(start, due)
        finish = start + QuantHint::WINDOW
        instrument, strike = @market.open(finish)
        index, closes = @market.index(QuantHint::MOVES + 1, @now.call)
        asks = @market.asks(instrument, @now.call)
        p_up = QuantHint.chance(index, strike, closes)
        choice = QuantHint.choose(p_up, asks)
        status = if choice.nil? then "skip"
                 elsif QuantHint.net(sent(purchases(midnight(@now.call)))) <= -QuantHint::DAILY_LOSS then "paused"
                 else "bet"
                 end
        decided = @now.call
        raise OkxEventMarket::Invalid, "late hint" if decided.to_f > due + LATE
        data = { "status" => status, "instrument" => instrument, "decided_at" => decided.utc.iso8601(3), "p_up" => p_up.round(4),
                 "index" => QuantHint.text(index), "strike" => QuantHint.text(strike),
                 "closes" => closes.map { |close| QuantHint.text(close) }, "asks" => written(asks) }
        mine = save(start, "hint", data.merge(choice || {}))
        @hinted = start
        # During a release two services overlap. The later look belongs to the one whose hint was kept.
        @open = { start: start, instrument: instrument, choice: choice, due: decided.to_f + QuantHint::REACTION } if mine
      end

      # A hint without a later row was not looked at in time and is never counted as a bet.
      def look(window)
        return @open = nil if @now.call.to_f > window[:due] + LATE
        asks = @market.asks(window[:instrument], @now.call)
        seen = @now.call
        @open = nil
        return if seen.to_f > window[:due] + LATE
        fill = window[:choice] && QuantHint.fill(window[:choice], asks)
        save(window[:start], "later", { "seen_at" => seen.utc.iso8601(3), "asks" => written(asks) }.merge(fill || {}))
      end

      def settle(time)
        # The latest first: one result that never comes must not hold up the others.
        rows = query(<<~SQL, [time.to_i - QuantHint::WINDOW, SETTLE_BATCH, time.to_i - SETTLE_WITHIN])
          SELECT h.start, h.data - 'closes' - 'asks' AS hint, l.data - 'asks' AS later FROM #{TABLE} h
          LEFT JOIN #{TABLE} l ON l.start = h.start AND l.kind = 'later'
          WHERE h.kind = 'hint' AND h.start < $1 AND h.start > $3 AND NOT EXISTS (SELECT 1 FROM #{TABLE} r WHERE r.start = h.start AND r.kind = 'result')
          ORDER BY h.start DESC LIMIT $2
        SQL
        rows.each do |row|
          start = row["start"].to_i
          result = @market.result(start + QuantHint::WINDOW)
          next unless result
          later = row["later"] && JSON.parse(row["later"])
          pnl = later&.key?("price") ? QuantHint.text(QuantHint.pnl(JSON.parse(row["hint"]), later, result["outcome"])) : nil
          save(start, "result", result.merge("pnl" => pnl))
        end
      end

      # Settled hints with something to buy, sent or paused, oldest first.
      def purchases(since)
        query(<<~SQL, [since]).map { |row| { "start" => row["start"].to_i }.merge(%w[hint later result].to_h { |key| [key, row[key] && JSON.parse(row[key])] }) }
          SELECT h.start, h.data - 'closes' - 'asks' AS hint, l.data - 'asks' AS later, r.data AS result FROM #{TABLE} h
          JOIN #{TABLE} r ON r.start = h.start AND r.kind = 'result'
          LEFT JOIN #{TABLE} l ON l.start = h.start AND l.kind = 'later'
          WHERE h.kind = 'hint' AND h.data->>'side' IS NOT NULL AND h.start >= $1 ORDER BY h.start
        SQL
      end

      def sent(purchases)
        purchases.select { |bet| bet["hint"]["status"] == "bet" }
      end

      # The model's chance of Up, the middle of the market's best prices for it, and what happened.
      def forecasts
        query(<<~SQL).map { |row| [row["model"].to_f, (row["up"].to_f + 1 - row["down"].to_f) / 2, row["outcome"] == "up" ? 1 : 0] }
          SELECT h.data->>'p_up' AS model, h.data#>>'{asks,up,0,0}' AS up, h.data#>>'{asks,down,0,0}' AS down, r.data->>'outcome' AS outcome
          FROM #{TABLE} h JOIN #{TABLE} r ON r.start = h.start AND r.kind = 'result'
          WHERE h.kind = 'hint' AND h.data#>>'{asks,up,0,0}' IS NOT NULL AND h.data#>>'{asks,down,0,0}' IS NOT NULL ORDER BY h.start
        SQL
      end

      # The book as it was, best prices first.
      def written(asks)
        asks.transform_values { |levels| levels.sort_by(&:first).map { |level| level.map { |value| QuantHint.text(value) } } }
      end

      def recent(bet)
        bet["hint"].slice("side", "limit", "contracts", "p_up").merge(
          "start" => iso(bet["start"]), "paid" => bet.dig("later", "price"), "outcome" => bet["result"]["outcome"], "pnl" => bet["result"]["pnl"]
        )
      end

      # False when the row was already there.
      def save(start, kind, data)
        query("INSERT INTO #{TABLE} (start, kind, data) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING RETURNING start", [start, kind, JSON.generate(data)]).any?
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

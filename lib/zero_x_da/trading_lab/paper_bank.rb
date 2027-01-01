# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"
require_relative "research_store"
require_relative "traders"

module ZeroXDA
  module TradingLab
    # Virtual money that follows the screener's choice live: what "the lab takes 1000 USDT and puts it
    # to work" would have done, on paper, from the bank's start. Pure: it reads the trades the watcher
    # saw and the quotes it kept, and never places an order.
    #
    # An opening is copied when its trader was in the first `chosen` of the latest screening finished
    # before the lab saw it. The stake is `stake_share` of the bank's equity at cost, capped so one trader
    # holds at most `max_trader_share` and by the free cash; it enters at the opening's quote (the ask for
    # a long, the bid for a short) and pays the taker fee. It leaves at the quote kept when the lab
    # confirmed the close and pays the fee again. Unlevered:
    # a copy can lose at most its stake. A position still open is valued at the trader's latest mark.
    module PaperBank
      MIN_STAKE = BigDecimal("1")

      MAX_ADVERSE_BPS = 25

      module_function

      # `bank` holds the rules (starting_cash, stake_share, max_trader_share, fee_bps); `trades` are the
      # openings of chosen traders, oldest first. Returns the bank's state.
      def call(bank, trades)
        ordered = events(trades)
        baseline = replay(bank, ordered)
        filtered = replay(bank, ordered, max_adverse_bps: MAX_ADVERSE_BPS)
        comparison = filtered.slice("equity", "return", "realized_pnl", "unrealized_pnl", "trades_closed",
                                    "wins", "losses", "max_drawdown_realized", "skipped")
        comparison["max_adverse_bps"] = MAX_ADVERSE_BPS
        comparison["open_count"] = filtered.fetch("open_positions").size
        comparison["equity_delta"] = decimal(BigDecimal(filtered.fetch("equity")) - BigDecimal(baseline.fetch("equity")))
        baseline.merge("entry_filter" => comparison)
      end

      # Same chronological evidence, independent cash, fees and exposure limits.
      def replay(bank, ordered, max_adverse_bps: nil)
        state = { cash: BigDecimal(bank.fetch("starting_cash").to_s), open: {}, closed: [], skipped: Hash.new(0), peak: nil, drawdown: BigDecimal("0") }
        rules = rules(bank)
        state[:peak] = state[:cash]
        rules[:max_adverse_bps] = max_adverse_bps
        ordered.each do |at, kind, trade|
          kind == :open ? open(state, rules, trade) : close(state, rules, trade, at)
        end
        summary(bank, rules, state)
      end

      def rules(bank)
        { stake_share: BigDecimal(bank.fetch("stake_share").to_s), max_trader_share: BigDecimal(bank.fetch("max_trader_share").to_s),
          fee: BigDecimal(bank.fetch("fee_bps").to_s) / 10_000 }
      end

      # Openings and exits in the order the lab saw them; an exit only for a position that left the list.
      def events(trades)
        list = trades.flat_map do |trade|
          opening = [[time(trade.fetch("entry_at")), 0, :open, trade]]
          exit_at = trade["exit_at"] && trade["status"] == "closed" ? time(trade["exit_at"]) : nil
          exit_at ? opening + [[exit_at, 1, :close, trade]] : opening
        end
        list.sort_by { |at, order, _, trade| [at, order, trade.fetch("sub_position_id").to_i] }.map { |at, _, kind, trade| [at, kind, trade] }
      end

      def open(state, rules, trade)
        direction = { "long" => 1, "short" => -1 }[trade["side"]]
        entry = direction && fresh_price(trade["entry_quote"], direction.positive? ? "ask" : "bid")
        return state[:skipped][direction ? "no_entry_quote" : "unknown_side"] += 1 unless entry

        if rules[:max_adverse_bps]
          # Only the opening event is causal. Never backfill from the final position state.
          leader = BigDecimal(trade["open_price"].to_s, exception: false)
          unless leader&.finite? && leader.positive?
            return state[:skipped]["no_leader_entry"] += 1
          end
          if direction * (entry - leader) * 10_000 > leader * rules[:max_adverse_bps]
            return state[:skipped]["adverse_entry"] += 1
          end
        end

        equity = at_cost(state)
        held = state[:open].values.select { |item| item[:trader] == trade.fetch("unique_code") }.sum { |item| item[:stake] }
        room = equity * rules[:max_trader_share] - held
        return state[:skipped]["no_cash"] += 1 if state[:cash] < MIN_STAKE
        return state[:skipped]["trader_cap"] += 1 if room < MIN_STAKE

        stake = [equity * rules[:stake_share], room, state[:cash]].min.round(8)

        basis = stake - stake * rules[:fee]
        state[:cash] -= stake
        state[:open][key(trade)] = { trader: trade.fetch("unique_code"), trade: trade, direction: direction, entry: entry, stake: stake,
                                     basis: basis, units: basis / entry }
      end

      def close(state, rules, trade, at)
        position = state[:open][key(trade)]
        return unless position

        price = fresh_price(trade["exit_quote"], position[:direction].positive? ? "bid" : "ask")
        return unless price # no exit price yet: the copy stays open at the trader's mark

        value = value(position, price)
        fee = position[:units] * price * rules[:fee]
        proceeds = [value - fee, BigDecimal("0")].max
        state[:cash] += proceeds
        state[:open].delete(key(trade))
        state[:closed] << { "unique_code" => position[:trader], "sub_position_id" => trade.fetch("sub_position_id"), "instrument" => trade["instrument"],
                            "side" => trade["side"], "stake" => decimal(position[:stake]), "entry_price" => decimal(position[:entry]),
                            "exit_source" => "okx_confirmed_close_quote", "exit_price" => decimal(price), "pnl" => decimal(proceeds - position[:stake]), "closed_at" => at.utc.iso8601(3) }
        equity = at_cost(state)
        state[:peak] = [state[:peak], equity].max
        state[:drawdown] = [state[:drawdown], (state[:peak] - equity) / state[:peak]].max
      end

      def summary(bank, rules, state)
        open = state[:open].values.map do |position|
          mark = positive(position[:trade]["mark_price"]) || position[:entry]
          value = value(position, mark)
          { "unique_code" => position[:trader], "sub_position_id" => position[:trade].fetch("sub_position_id"),
            "instrument" => position[:trade]["instrument"], "side" => position[:trade]["side"], "stake" => decimal(position[:stake]),
            "exit_status" => position[:trade]["status"] == "closed" ? "no_exit_quote" : position[:trade]["status"],
            "entry_price" => decimal(position[:entry]), "mark_price" => decimal(mark), "unrealized_pnl" => decimal(value - position[:stake]) }
        end
        starting = BigDecimal(bank.fetch("starting_cash").to_s)
        equity = state[:cash] + open.sum { |item| BigDecimal(item["stake"]) + BigDecimal(item["unrealized_pnl"]) }
        realized = state[:closed].sum { |item| BigDecimal(item["pnl"]) }
        wins = state[:closed].count { |item| BigDecimal(item["pnl"]).positive? }
        {
          "name" => bank.fetch("name"), "started_at" => time(bank.fetch("started_at")).iso8601(3),
          "rules" => { "starting_cash" => decimal(starting), "stake_share" => decimal(rules[:stake_share]),
                       "max_trader_share" => decimal(rules[:max_trader_share]), "fee_bps" => Integer(bank.fetch("fee_bps").to_s, 10),
                       "chosen" => Integer(bank.fetch("chosen").to_s, 10) },
          "equity" => decimal(equity), "cash" => decimal(state[:cash]), "return" => decimal((equity - starting) / starting),
          "realized_pnl" => decimal(realized), "unrealized_pnl" => decimal(equity - state[:cash] - open.sum { |item| BigDecimal(item["stake"]) }),
          "trades_closed" => state[:closed].size, "wins" => wins, "losses" => state[:closed].size - wins,
          "max_drawdown_realized" => decimal(state[:drawdown]), "skipped" => state[:skipped].dup,
          "open_positions" => open, "recent_closes" => state[:closed].last(20).reverse,
          "by_trader" => by_trader(state[:closed])
        }
      end

      def by_trader(closed)
        closed.group_by { |item| item["unique_code"] }.map do |code, items|
          { "unique_code" => code, "trades" => items.size, "pnl" => decimal(items.sum { |item| BigDecimal(item["pnl"]) }),
            "wins" => items.count { |item| BigDecimal(item["pnl"]).positive? } }
        end.sort_by { |item| -BigDecimal(item["pnl"]) }
      end

      def value(position, price)
        [position[:basis] + position[:direction] * position[:units] * (price - position[:entry]), BigDecimal("0")].max
      end

      # The bank's equity with open copies at what they cost: marks between events are not known.
      def at_cost(state)
        state[:cash] + state[:open].values.sum { |item| item[:stake] }
      end

      def fresh_price(quote, side)
        return nil unless quote.is_a?(Hash) && quote["status"] == "fresh"
        positive(quote[side])
      end

      def positive(value)
        return nil if value.nil?
        number = BigDecimal(value.to_s)
        number.positive? ? number : nil
      end

      def key(trade)
        [trade.fetch("unique_code"), trade.fetch("sub_position_id")]
      end

      def time(value)
        value.is_a?(Time) ? value.utc : Time.parse(value.to_s).utc
      end

      def decimal(value)
        BigDecimal(value.to_s).round(8).to_s("F")
      end
    end

    # Reads a paper bank's rules and the trades it follows.
    class PaperBankStore
      S = ResearchStore::SCHEMA
      TRADES_SQL = <<~SQL
        SELECT o.unique_code, o.sub_position_id, GREATEST(o.observed_at, eq.fetched_at) AS entry_at, o.side, o.open_price, o.instrument, st.status, st.mark_price, st.close_price,
               eq.status AS entry_status, eq.bid AS entry_bid, eq.ask AS entry_ask, eq.last AS entry_last,
               GREATEST(d.observed_at, xq.fetched_at) AS exit_at, xq.status AS exit_status, xq.bid AS exit_bid, xq.ask AS exit_ask, xq.last AS exit_last
        FROM #{S}.lead_position_events o
        JOIN #{S}.lead_position_states st ON st.unique_code = o.unique_code AND st.sub_position_id = o.sub_position_id
        JOIN LATERAL (SELECT id FROM #{S}.lead_screenings WHERE finished_at <= o.observed_at ORDER BY id DESC LIMIT 1) sc ON true
        JOIN #{S}.lead_screening_results r ON r.screening_id = sc.id AND r.unique_code = o.unique_code AND r.passed AND r.rank <= $2
        LEFT JOIN #{S}.lead_event_quotes eq ON eq.event_id = o.id
        LEFT JOIN LATERAL (SELECT id, observed_at FROM #{S}.lead_position_events g WHERE g.unique_code = o.unique_code
                           AND g.sub_position_id = o.sub_position_id AND g.kind = 'closed' AND g.id > o.id ORDER BY g.id DESC LIMIT 1) d ON true
        LEFT JOIN #{S}.lead_event_quotes xq ON xq.event_id = d.id
        WHERE o.kind = 'opened' AND o.observed_at >= $1
        ORDER BY o.observed_at, o.id
      SQL

      def initialize(store)
        @store = store
      end

      # The bank named `name` computed now, or nil when there is no such bank.
      def bank(name = "screened")
        @store.with do |db|
          # A levered bank needs OKX's history; see LeveredPaperBank.
          bank = db.exec_params("SELECT * FROM #{S}.paper_banks WHERE name = $1 AND leverage = 1", [name]).first
          next nil unless bank
          trades = db.exec_params(TRADES_SQL, [bank.fetch("started_at"), bank.fetch("chosen")]).map { |row| trade(row) }
          named(db, PaperBank.call(bank, trades))
        end
      end

      # The rules of a bank and the [trader, position] of every opening it may copy, or nil without it.
      def openings(name)
        @store.with do |db|
          bank = db.exec_params("SELECT * FROM #{S}.paper_banks WHERE name = $1", [name]).first
          bank && [bank, db.exec_params(TRADES_SQL, [bank.fetch("started_at"), bank.fetch("chosen")]).map { |row| row.values_at("unique_code", "sub_position_id") }.to_set]
        end
      end

      private

      # Each trader in the result as the lab's trader entity; `nickname` repeats its name for consumers
      # that read the older field.
      def named(db, result)
        codes = result.fetch("by_trader").map { |item| item.fetch("unique_code") }.uniq
        return result if codes.empty?
        traders = Traders.dto(db, venue: "okx", codes: codes)
        result.merge("by_trader" => result.fetch("by_trader").map do |item|
          trader = traders.fetch(item["unique_code"])
          item.merge("trader" => trader).merge(trader["name"] ? { "nickname" => trader["name"] } : {})
        end)
      end

      def trade(row)
        quote = lambda do |prefix|
          next nil unless row["#{prefix}_status"]
          { "status" => row["#{prefix}_status"], "bid" => row["#{prefix}_bid"], "ask" => row["#{prefix}_ask"], "last" => row["#{prefix}_last"] }
        end
        row.slice("unique_code", "sub_position_id", "entry_at", "side", "open_price", "instrument", "status", "mark_price", "close_price", "exit_at")
           .merge("entry_quote" => quote.call("entry"), "exit_quote" => quote.call("exit"))
      end
    end
  end
end

# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"
require_relative "isolated_margin"
require_relative "paper_bank"

module ZeroXDA
  module TradingLab
    # A paper bank that puts each stake up as isolated margin, one position per coin, and brakes by
    # itself as it falls from its peak. Like PaperBank it stores nothing but its rules and places no
    # order: it is replayed from the openings LeadCopyResult reads and OKX's mark prices, hour by hour,
    # and every decision uses only what was known by then. Counts and money of the bank only, no trader
    # or contract, because the answer may be published.
    class LeveredPaperBank
      HOUR = IsolatedMargin::HOUR
      # From this fall below the peak a stake is this share of a full one.
      CUTS = { BigDecimal("0.12") => BigDecimal("0.25"), BigDecimal("0.07") => BigDecimal("0.5") }.freeze
      # From here nothing is opened for a week, once per fall; then at the smallest stake.
      PAUSE = BigDecimal("0.18")
      PAUSE_MS = 7 * 24 * HOUR
      # From here nothing is opened any more: this bank is over, and its rules with it.
      STOP = BigDecimal("0.25")
      MIN_STAKE = PaperBank::MIN_STAKE

      def initialize(history)
        @history = history
        @margin = IsolatedMargin.new(history)
      end

      def call(bank, rows, now:)
        @leverage, @share, @fee = BigDecimal(bank.fetch("leverage")), BigDecimal(bank.fetch("stake_share")), BigDecimal(bank.fetch("fee_bps").to_s) / 10_000
        @start, @now = ms(Time.parse(bank.fetch("started_at").to_s)), ms(now)
        skipped = Hash.new(0)
        items = rows.filter_map do |row|
          item = LeadCopyResult.copy(fill_times(row), now)
          next if item["entered"] > now
          reason = refusal(item, BigDecimal(bank.fetch("max_trader_leverage")))
          reason ? (skipped[reason] += 1; nil) : item.merge(ending(item, now))
        end
        @margin.load(items, snapshot: @now)
        copies = items.filter_map { |item| fate(item) || (skipped["no_history"] += 1; nil) }
        braked = run(bank, copies, brakes: true)
        braked["skipped"] = skipped.merge(braked["skipped"]).sort.to_h
        { "started_at" => Time.parse(bank.fetch("started_at").to_s).utc.iso8601, "days" => ((@now - @start) / (24.0 * HOUR)).round(1),
          "openings" => rows.size, **braked, "without_brakes" => run(bank, copies, brakes: false).slice("equity", "max_drawdown", "closed", "liquidated") }
      end

      private

      def ms(time) = (time.to_r * 1000).to_i

      # A follower can act only once both the event and its execution price are available.
      def fill_times(row)
        timed = row.dup
        { "entry_observed_at" => "opening_quote_at", "exit_observed_at" => "closing_quote_at" }.each do |event, quote|
          observed = LeadTraderScore.parse_time(row[event])
          fetched = LeadTraderScore.parse_time(row[quote])
          timed[event] = row[quote] if observed && fetched && fetched > observed
        end
        timed
      end

      def refusal(item, most)
        return item["refused"] if item["refused"]
        return "leverage_unknown" unless LeadTraderScore.positive?(item["opening_leverage"])
        return "leverage_above_max" if BigDecimal(item["opening_leverage"].to_s) > most
        "unsupported_contract" unless IsolatedMargin.supported?(item)
      end

      # A position that is gone is left at the quote or estimate of its end; gone without either, at the
      # mark price of that moment. Any other is still held now.
      def ending(item, now)
        if %w[quoted estimated].include?(item["end"])
          return { exit: BigDecimal(item["exit_quote"].fetch(LeadCopyResult.side(item, "exit")).to_s), gone: true, **IsolatedMargin.path(item, item["held"]) }
        end
        left = item["status"] != "open" && LeadTraderScore.parse_time(item["exit_observed_at"])
        left = Time.at((left.to_r / 60).ceil * 60).utc if left
        gone = left ? left.between?(item["entered"], now) : false
        { gone: gone, **IsolatedMargin.path(item, (gone ? left : now) - item["entered"]) }
      end

      # Its funding, and when and how the copy leaves. In doubt a stake is gone.
      def fate(item)
        payments = @margin.funding(item)
        at, = @margin.liquidated_at(item, @leverage, payments, conservative: true)
        price = item[:exit]
        price ||= @history.price(item["instrument"], item[:to]) if item[:gone] && !at
        item.merge(payments: payments, exit: price, leaves: at || (item[:gone] ? item[:to] : nil), liquidated: !at.nil?)
      rescue OkxMarkHistory::Missing, OkxPublic::Error
        nil
      end

      def run(bank, copies, brakes:)
        @cash = @peak = BigDecimal(bank.fetch("starting_cash"))
        @open, @closed, @skipped = {}, [], Hash.new(0)
        @drawdown, @deepest, @paused_until, @resting, @over = BigDecimal("0"), BigDecimal("0"), 0, false, nil
        @cut = 0
        events = copies.flat_map { |item| [[item[:from], 1, item], *(item[:leaves] && item[:leaves] > item[:from] ? [[item[:leaves], 0, item]] : [])] }
        hours = ((@start / HOUR + 1) * HOUR..@now).step(HOUR).map { |at| [at, 3, nil] }
        ordered = (events + hours).sort_by.with_index { |(at, order, _), index| [at, order, index] }
        ordered.chunk { |at, _, _| at }.each do |at, batch|
          batch.each { |_, order, item| leave(item) if order.zero? }
          measure(at)
          batch.each do |_, order, item|
            next unless order == 1
            enter(item, at, brakes)
            leave(item) if item[:leaves] == at
            measure(at)
          end
        end
        measure(@now)
        summary(brakes)
      end

      def enter(item, at, brakes)
        coin = item["instrument"].split("-").first
        reason = if @open.key?(coin) then "coin_taken"
                 elsif brakes && @over then "stopped"
                 elsif brakes && at < @paused_until then "paused"
                 end
        return @skipped[reason] += 1 if reason

        factor = brakes ? CUTS.find { |from, _| @drawdown >= from }&.last : nil
        stake = equity(at) * @share * (factor || 1)
        fee = stake * @leverage * @fee
        return @skipped["no_cash"] += 1 if stake < MIN_STAKE || stake + fee > @cash

        @cut += 1 if factor
        @cash -= stake + fee
        @open[coin] = { item: item, stake: stake, fee: fee }
      end

      def leave(item)
        coin, held = @open.find { |_, position| position[:item].equal?(item) }
        return unless coin

        @open.delete(coin)
        back = item[:liquidated] ? BigDecimal("0") : value(held, item[:exit], item[:leaves])
        back = [back - held[:stake] * @leverage * @fee * item[:exit] / item[:entry], BigDecimal("0")].max unless item[:liquidated]
        @cash += back
        @closed << { pnl: back - held[:stake] - held[:fee], liquidated: item[:liquidated] }
      end

      # What is left of a stake at this price, with the funding settled by then.
      def value(held, price, at)
        item = held[:item]
        received = item[:payments].sum { |time, share| time <= at ? share : 0 }
        [held[:stake] * (1 + @leverage * (item[:sign] * (price / item[:entry] - 1) + received)), BigDecimal("0")].max
      end

      # The mark price an hour opened at is the latest one known for certain at any moment in it.
      def equity(at)
        @cash + @open.values.sum do |held|
          hour = at / HOUR * HOUR
          candle = hour >= held[:item][:from] ? @history.hours(held[:item]["instrument"])[hour] : nil
          value(held, candle ? candle[:open] : held[:item][:entry], at)
        end
      end

      def measure(at)
        total = equity(at)
        @peak = [@peak, total].max
        @drawdown = (@peak - total) / @peak
        @deepest = [@deepest, @drawdown].max
        @over ||= at if @drawdown >= STOP
        if @drawdown < PAUSE
          @resting = false
        elsif !@resting
          @resting = true
          @paused_until = at + PAUSE_MS
        end
      end

      def summary(brakes)
        total = equity(@now)
        { "equity" => total.round(2).to_f, "peak" => @peak.round(2).to_f, "drawdown" => LeadCopyResult.percent(@drawdown.to_f), "max_drawdown" => LeadCopyResult.percent(@deepest.to_f),
          "closed" => @closed.size, "wins" => @closed.count { |item| item[:pnl].positive? }, "liquidated" => @closed.count { |item| item[:liquidated] },
          "realized" => @closed.sum(BigDecimal("0")) { |item| item[:pnl] }.round(2).to_f, "open" => @open.size, "skipped" => @skipped,
          "cut_stakes" => @cut, "stopped_at" => brakes && @over ? Time.at(@over / 1000).utc.iso8601 : nil }.compact
      end
    end
  end
end

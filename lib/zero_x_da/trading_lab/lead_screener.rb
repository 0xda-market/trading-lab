# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"
require_relative "okx_lead_traders"
require_relative "copy_replay"
require_relative "copy_quotes"

module ZeroXDA
  module TradingLab
    # Picks the lead traders worth following. A leaderboard rank says how a trader did for himself;
    # the screener asks what a follower would have got: it replays each candidate's recent closed
    # positions with CopyReplay at OKX's own quotes, the watcher's delay, fees and slippage, and keeps
    # the traders whose follower would have earned with a bounded drawdown on enough trades.
    #
    # A screening chooses on history; whether the choice holds is for the forward scorecard to say
    # (LeadTraderScore), on the trades the watcher sees live after it. Paper only: nothing is ordered.
    class LeadScreener
      # Close to what a follower of the watcher really gets: one cycle and the pause after it.
      REPLAY = { "follower_delay_seconds" => 75, "max_positions" => 100 }.freeze
      # A trader too active to quote 100 positions within the candle budget is replayed on fewer.
      FALLBACK_POSITIONS = 50
      MIN_COPIED = 20
      # A trader whose positions the fixed stake cannot follow (too many at once) is not screened as
      # copyable even if the few copies that fit did well.
      MAX_REJECTED_SHARE = BigDecimal("0.3")
      MAX_DRAWDOWN = BigDecimal("0.2")
      # The replayed trades must span at least this long, so a burst of trades in one afternoon
      # cannot pass for a record.
      MIN_PERIOD_DAYS = 7
      # Drawdown below this does not make a score infinite.
      DRAWDOWN_FLOOR = BigDecimal("0.02")
      LEADER_PAGE = 20
      MAX_CANDIDATES = 100
      REASONS = %w[too_few_trades not_replicable too_short follower_loses drawdown_too_deep too_active_to_quote unavailable].freeze

      # Whether a replay passes, and its score. Pure. Returns [passed, reason, score, metrics].
      def self.assess(result)
        copied = result.fetch("copied")
        rejected = result.fetch("rejected")
        net = BigDecimal(result.fetch("return"))
        drawdown = BigDecimal(result.fetch("max_drawdown"))
        days = period_days(result.fetch("period"))
        considered = copied + rejected
        share = considered.zero? ? BigDecimal("0") : BigDecimal(rejected) / considered
        metrics = {
          "follower_return" => net.to_s("F"), "max_drawdown" => drawdown.to_s("F"), "copied" => copied, "rejected" => rejected,
          "rejected_share" => share.round(4).to_s("F"), "win_rate" => result["win_rate"], "period_days" => days&.round(2)&.to_s("F"),
          "baseline_pnl" => result["baseline_pnl"], "delay_drag" => result["delay_drag"], "cost_drag" => result["cost_drag"],
          "period" => result.fetch("period")
        }
        reason = if copied < MIN_COPIED then "too_few_trades"
                 elsif share > MAX_REJECTED_SHARE then "not_replicable"
                 elsif days.nil? || days < MIN_PERIOD_DAYS then "too_short"
                 elsif !net.positive? then "follower_loses"
                 elsif drawdown > MAX_DRAWDOWN then "drawdown_too_deep"
                 end
        score = (net / [drawdown, DRAWDOWN_FLOOR].max).round(4)
        [reason.nil?, reason, score.to_s("F"), metrics]
      end

      def self.period_days(period)
        from = period["from"]
        to = period["to"]
        return nil if from.to_s.empty? || to.to_s.empty?
        BigDecimal((Time.parse(to) - Time.parse(from)).to_s) / 86_400
      end

      def initialize(leaders: OkxLeadTraders.new, quotes: CopyQuotes.new, clock: -> { Time.now.utc }, log: ->(line) { warn(line) })
        @leaders = leaders
        @quotes = quotes
        @clock = clock
        @log = log
      end

      # Screens up to `candidates` traders from the leaderboard (`ranking` are its options) and returns
      # the screening: when, with what, and one result per trader, passed ones ranked by score.
      def call(candidates: 50, ranking: { "sort" => "pnl_ratio", "min_lead_days" => 30 }, stop: -> { false })
        raise ArgumentError, "candidates must be 1..#{MAX_CANDIDATES}" unless candidates.is_a?(Integer) && (1..MAX_CANDIDATES).cover?(candidates)
        started = @clock.call
        results = []
        pool(candidates, ranking).each do |trader|
          break if stop.call
          results << screen(trader)
        end
        ranked = results.select { |item| item["passed"] }.sort_by { |item| [-BigDecimal(item["score"]), item["unique_code"]] }
        ranked.each_with_index { |item, index| item["rank"] = index + 1 }
        { "started_at" => started, "finished_at" => @clock.call, "options" => { "replay" => REPLAY, "ranking" => ranking, "candidates" => candidates },
          "results" => results }
      end

      private

      # The leaderboard's own order, as many pages as it takes; a trader twice is taken once.
      def pool(candidates, ranking)
        traders = []
        (1..(candidates.to_f / LEADER_PAGE).ceil).each do |page|
          rows = @leaders.ranks(ranking.merge("limit" => LEADER_PAGE, "page" => page)).fetch("traders")
          traders.concat(rows)
          break if rows.size < LEADER_PAGE
        end
        traders.uniq { |trader| trader.fetch("unique_code") }.first(candidates)
      end

      def screen(trader)
        code = trader.fetch("unique_code")
        base = { "unique_code" => code, "nickname" => trader["nickname"].to_s[0, 64], "rank" => nil }
        leaderboard = trader.slice("pnl_ratio_90d", "win_ratio", "aum", "lead_days")
        result = replay(code)
        passed, reason, score, metrics = self.class.assess(result)
        @log.call("lead screener: #{code} #{passed ? 'PASSED' : reason} return=#{metrics['follower_return']} dd=#{metrics['max_drawdown']}")
        base.merge("passed" => passed, "reason" => reason, "score" => score, "metrics" => metrics.merge("leaderboard" => leaderboard))
      rescue OkxPublic::Error => error
        @log.call("lead screener: #{code} unavailable: #{error.diagnostic['reason']}")
        base.merge("passed" => false, "reason" => "unavailable", "score" => nil, "metrics" => { "leaderboard" => leaderboard })
      rescue ArgumentError => error
        # One trader whose data the replay cannot use never stops the screening of the others.
        reason = error.message.include?("too many positions to quote") ? "too_active_to_quote" : "unavailable"
        @log.call("lead screener: #{code} #{reason}")
        base.merge("passed" => false, "reason" => reason, "score" => nil, "metrics" => { "leaderboard" => leaderboard })
      end

      def replay(code)
        history = @leaders.position_history(code).fetch("positions")
        [REPLAY, REPLAY.merge("max_positions" => FALLBACK_POSITIONS)].each_with_index do |options, attempt|
          replay = CopyReplay.new(options)
          positions = replay.select(history)
          return replay.call(positions, @quotes.call(positions, replay.delay_ms))
        rescue ArgumentError => error
          raise unless error.message.include?("too many positions to quote") && attempt.zero?
        end
      end
    end
  end
end

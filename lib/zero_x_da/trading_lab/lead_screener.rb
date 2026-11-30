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
    # A choice judged on the trades that made it proves nothing, so the latest part of every replayed
    # window is held out. The earlier part alone decides whether a trader is selected and how he ranks;
    # the later part, which that decision never saw, can only veto him: his follower must have earned
    # there too. What the later parts returned to the followers of the selected traders is the
    # screening's own measure of how well its choice carries forward (LeadScreener.holdout).
    #
    # A screening still chooses on history, and its candidates come from a leaderboard that lists
    # traders whose last months went well. Whether the choice holds is for the forward scorecard to
    # say (LeadTraderScore), on the trades the watcher sees live after it. Paper only: nothing is ordered.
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
      # The latest tenths of the replayed positions, by count, that the selection never sees.
      HOLDOUT_TENTHS = 3
      # Fewer copies than this in the later part confirm nothing, so the trader is not passed.
      HOLDOUT_MIN_COPIED = 10
      HOLDOUT = { "share" => "0.#{HOLDOUT_TENTHS}", "min_copied" => HOLDOUT_MIN_COPIED }.freeze
      LEADER_PAGE = 20
      MAX_CANDIDATES = 100
      REASONS = %w[too_few_trades not_replicable too_short follower_loses drawdown_too_deep holdout_too_few holdout_loses
                   too_active_to_quote unavailable].freeze
      HOLDOUT_REASONS = %w[holdout_too_few holdout_loses].freeze

      # Divides replayed positions in time. The cut is the open time of the first of the latest
      # HOLDOUT_TENTHS of them. The later part is every position opened at or after the cut. The
      # earlier part is every position the follower was already out of at the cut: his exit fill, or
      # the leader's close plus the delay when the market gave no quote. A position he would still
      # hold at the cut belongs to neither, as the watcher never copies what was open before it
      # began to look. Pure. Returns each part as [positions, quotes] and the counts.
      def self.split(positions, quotes, delay_ms)
        fills = quotes.fetch("quotes")
        order = positions.each_index.sort_by { |index| [positions[index].fetch("opened_at_ms"), index] }
        held_out = positions.size * HOLDOUT_TENTHS / 10
        cut = held_out.zero? ? nil : positions[order[-held_out]].fetch("opened_at_ms")
        later, before = order.partition { |index| cut && positions[index].fetch("opened_at_ms") >= cut }
        earlier, open = before.partition do |index|
          cut.nil? || (fills[index] ? fills[index].fetch("exit").first : positions[index].fetch("closed_at_ms") + delay_ms) <= cut
        end
        part = lambda do |indexes|
          [indexes.map { |index| positions[index] },
           quotes.merge("quotes" => indexes.each_with_index.filter_map { |index, place| fills[index] && [place, fills[index]] }.to_h)]
        end
        { "earlier" => part.call(earlier), "later" => part.call(later),
          "counts" => { "cut_at" => cut && Time.at(Rational(cut, 1000)).utc.iso8601(3), "positions" => positions.size,
                        "selection" => earlier.size, "holdout" => later.size, "open_at_cut" => open.size } }
      end

      # Whether a trader passes: the earlier part by the rule of `assess`, and then the later part,
      # which may only veto. The score is the earlier part's, so the later part never lifts a rank.
      # `whole` is the replay of the undivided window and keeps the figures a screening always had.
      # Pure. Returns [passed, reason, score, metrics].
      def self.judge(whole, earlier, later, counts)
        _, reason, score, selection = assess(earlier)
        holdout = assess(later).last
        reason ||= if holdout.fetch("copied") < HOLDOUT_MIN_COPIED then "holdout_too_few"
                   elsif !BigDecimal(holdout.fetch("follower_return")).positive? then "holdout_loses"
                   end
        [reason.nil?, reason, score, assess(whole).last.merge("selection" => selection, "holdout" => holdout, "split" => counts)]
      end

      # What the later parts say about the choice the earlier parts made, over one screening's
      # results: of the traders the earlier part selected and of those it turned down, how many had
      # enough later copies to measure, on how many of them the follower earned there, and the
      # average of his later returns. Pure; nil for a screening made before parts were kept.
      def self.holdout(results)
        judged = results.select { |item| item.dig("metrics", "holdout") }
        return nil if judged.empty?
        selected, turned_down = judged.partition { |item| item["passed"] || HOLDOUT_REASONS.include?(item["reason"]) }
        side = lambda do |items|
          returns = items.filter_map do |item|
            later = item.dig("metrics", "holdout")
            BigDecimal(later.fetch("follower_return")) if later.fetch("copied") >= HOLDOUT_MIN_COPIED
          end
          { "traders" => items.size, "measured" => returns.size, "follower_earned" => returns.count(&:positive?),
            "average_return" => returns.empty? ? nil : (returns.sum / returns.size).round(6).to_s("F") }
        end
        HOLDOUT.merge("selected" => side.call(selected), "confirmed" => judged.count { |item| item["passed"] }, "not_selected" => side.call(turned_down))
      end

      # Whether one replay passes, and its score. Pure. Returns [passed, reason, score, metrics].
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
        { "started_at" => started, "finished_at" => @clock.call,
          "options" => { "replay" => REPLAY, "ranking" => ranking, "candidates" => candidates, "holdout" => HOLDOUT }, "results" => results }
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
        passed, reason, score, metrics = self.class.judge(*replay(code))
        @log.call("lead screener: #{code} #{passed ? 'PASSED' : reason} earlier=#{metrics.dig('selection', 'follower_return')} " \
                  "dd=#{metrics.dig('selection', 'max_drawdown')} later=#{metrics.dig('holdout', 'follower_return')}")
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

      # The window quoted once, then replayed whole and as its two parts, each from the same starting
      # cash and at the same quotes. Returns what `judge` takes.
      def replay(code)
        history = @leaders.position_history(code).fetch("positions")
        [REPLAY, REPLAY.merge("max_positions" => FALLBACK_POSITIONS)].each_with_index do |options, attempt|
          replay = CopyReplay.new(options)
          positions = replay.select(history)
          quotes = @quotes.call(positions, replay.delay_ms)
          parts = self.class.split(positions, quotes, replay.delay_ms)
          return [replay.call(positions, quotes), replay.call(*parts.fetch("earlier")), replay.call(*parts.fetch("later")), parts.fetch("counts")]
        rescue ArgumentError => error
          raise unless error.message.include?("too many positions to quote") && attempt.zero?
        end
      end
    end
  end
end

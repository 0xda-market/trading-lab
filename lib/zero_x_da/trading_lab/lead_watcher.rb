# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "okx_lead_traders"
require_relative "lead_watch_notifications"
require_relative "lead_watch_store"
require_relative "lead_loss_streak"
require_relative "okx_quotes"
require_relative "lead_screen_store"

module ZeroXDA
  module TradingLab
    # Long-running, read-only watcher of lead traders' open positions on OKX. Every cycle it
    # reads each watched trader's open positions through the public endpoint and records what
    # changed: a new position, a closed one. It reads nothing private, copies nothing and
    # places no order; whoever acts on a recorded opening does so by their own choice.
    #
    # The lab learns of an opening only at its next poll and only once OKX publishes it, so a
    # recorded opening is late by at least the poll interval. The lag is stored with every
    # event (exchange open time against the lab's observation time) and is never hidden.
    class LeadWatcher
      MIN_INTERVAL_SECONDS = 15
      MAX_LEADERS = 50
      RETRYABLE = [OkxPublic::Error, ResearchStore::Unavailable].freeze
      # How long a position that left the open list may stay absent from the public closed
      # history before the lab stops waiting for it (OKX may lag, or never publish the close).
      CLOSE_CONFIRMATION_SECONDS = 1800

      # `subscribed` returns the traders people subscribed to; they are watched after the
      # configured `leaders`, with the configured and subscribed sets bounded independently.
      # How many of the latest screening's best traders are watched, so their forward record builds up.
      MAX_SCREENED = 10

      def initialize(leaders:, store:, pinned: nil, okx: OkxLeadTraders.new, interval_seconds: 60, subscribed: -> { [] }, quotes: nil, screened: -> { [] }, outstanding: -> { [] }, focused: -> { [] },
                     monotonic: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                     clock: -> { Time.now.utc }, sleeper: ->(seconds) { sleep(seconds) }, stop: -> { false }, log: ->(line) { warn(line) })
        @focused = focused
        @monotonic = monotonic
        @leaders = leaders.map(&:to_s)
        # `pinned` returns the traders registered in the database; with it, no configured leader is needed.
        @pinned = pinned
        unless ((@pinned ? 0 : 1)..MAX_LEADERS).cover?(@leaders.size) && @leaders.uniq.size == @leaders.size && @leaders.all? { |code| OkxLeadTraders::UNIQUE_CODE.match?(code) }
          raise ArgumentError, "specify between 1 and #{MAX_LEADERS} distinct lead trader codes"
        end
        raise ArgumentError, "interval_seconds must be at least #{MIN_INTERVAL_SECONDS}" unless interval_seconds.is_a?(Integer) && interval_seconds >= MIN_INTERVAL_SECONDS
        @store = store
        @subscribed = subscribed
        @screened = screened
        @outstanding = outstanding
        @okx = okx
        @quotes = quotes
        @interval = interval_seconds
        @clock = clock
        @sleeper = sleeper
        @stop = stop
        @log = log
        @misses = Hash.new { |hash, code| hash[code] = {} }
      end

      # Polls until stopped; `once` ends after the first cycle.
      def run(once: false)
        next_full = @monotonic.call
        until @stop.call
          if @monotonic.call >= next_full
            cycle
            next_full = @monotonic.call + @interval
          elsif next_full - @monotonic.call >= MIN_INTERVAL_SECONDS
            codes = focused_codes
            poll(codes, followed_codes) unless codes.empty?
          end
          break if once || @stop.call
          delay = [MIN_INTERVAL_SECONDS, next_full - @monotonic.call].min
          @sleeper.call(delay) if delay.positive?
        end
      end

      def focused_codes
        @focused.call
      rescue *RETRYABLE => error
        @log.call("lead watcher: position subscriptions unavailable: #{error.message}")
        []
      end

      def cycle
        followed = followed_codes
        poll(targets(followed), followed)
      end

      def poll(codes, followed)
        codes.each do |code|
          break if @stop.call
          guarded(code) do
            read = @okx.current_positions(code)
            observed_at = @clock.call
            # A full page hides the rows beyond it and the page may reorder between reads, so
            # its ids could pass for new positions. Such a trader is skipped, loudly.
            unless read.fetch("complete")
              @log.call("lead watcher: #{code}: OKX returned a full page (#{OkxLeadTraders::CURRENT_POSITIONS_LIMIT} rows); skipped, the rest cannot be read")
              @store.record_full_page(code, observed_at)
              next
            end
            events = @store.observe(code, read.fetch("positions"), observed_at, complete: read.fetch("complete"), misses: @misses[code])
            report(code, events)
            quote(code, events)
          end
          check_closes(code, followed: followed.include?(code))
        end
      end

      # Keep independent sources available when any one source fails.
      def targets(followed = followed_codes)
        wished = followed.select { |code| OkxLeadTraders::UNIQUE_CODE.match?(code) }
        (@leaders + pinned_codes + wished.uniq.first(LeadWatchNotifications::MAX_SUBSCRIBED_TRADERS) + screened + outstanding).uniq
      end

      # The traders Market registered, read each cycle so that a change needs no restart. A store that cannot
      # be read leaves the configured leaders as they are.
      def pinned_codes
        return [] unless @pinned
        @pinned.call.map(&:to_s).select { |code| OkxLeadTraders::UNIQUE_CODE.match?(code) }
      rescue *RETRYABLE => error
        @log.call("lead watcher: pinned traders unavailable: #{error.message}")
        []
      end

      # The best traders of the latest screening, after the configured and subscribed ones. A screening
      # that cannot be read leaves the rest of the list as it is.
      def screened
        @screened.call.map(&:to_s).select { |code| OkxLeadTraders::UNIQUE_CODE.match?(code) }.first(MAX_SCREENED)
      rescue *RETRYABLE => error
        @log.call("lead watcher: screening unavailable: #{error.message}")
        []
      end

      private

      def outstanding
        @outstanding.call
      rescue *RETRYABLE => error
        @log.call("lead watcher: outstanding paper positions unavailable: #{error.message}")
        []
      end

      # Only traders somebody follows are checked for a losing streak: it costs a request.
      def followed_codes
        @subscribed.call.map(&:to_s)
      rescue *RETRYABLE => error
        @log.call("lead watcher: subscriptions unavailable: #{error.message}")
        []
      end

      # A position that left the open list (close_pending in the store, so a restart keeps waiting) has
      # closed once OKX's public closed history lists its sub-position id with a close time; the close
      # time and, when OKX gives it, the average close price are recorded. Only then, and only for a
      # followed trader, the latest closes are weighed and a streak of losses is queued. A read that
      # fails keeps the positions waiting and never touches the trader's observation status.
      def check_closes(code, followed:)
        waiting = @store.pending_closes(code)
        return if waiting.empty?
        now = @clock.call
        history = @okx.position_history(code, max_pages: 1)
        closes = history.fetch("closes").to_h { |row| [row.fetch("sub_position_id"), row] }
        confirmed = waiting.keys.select { |id| closes.key?(id) }
        confirmed_events = confirmed.filter_map do |id|
          event = @store.confirm_close(code, closes.fetch(id), now)
          @log.call("lead watcher: CLOSED #{code} #{event['instrument'] || 'hidden'} #{id} at=#{event['exchange_closed_at']} exit=#{event['close_price'] || '-'}") if event
          event
        end
        quote(code, confirmed_events, refresh: true)
        (waiting.keys - confirmed).each do |id|
          next unless now - waiting.fetch(id) > CLOSE_CONFIRMATION_SECONDS
          @store.give_up_close(code, id, now)
          @log.call("lead watcher: #{code}: position #{id} is still not in the public closed history; no longer waiting")
        end
        return if confirmed.empty? || !followed
        rows = history.fetch("positions")
        streak = LeadLossStreak.assess(rows, exhausted: history.dig("coverage", "pagination") == "exhausted")
        return unless streak
        queued = @store.queue_loss_streak(code, streak, now)
        @log.call("lead watcher: #{code} LOSING STREAK #{streak.fetch('losses')} queued=#{queued}")
      rescue *RETRYABLE => error
        @log.call("lead watcher: #{code}: closed history unavailable, will retry: #{error.message}")
      end

      # The price a follower acting on an opening or a disappearance could have had: the contract's
      # OKX quote right after the event. A quote that fails is kept as unavailable; failing to keep it
      # at all is logged and never counts as a failed read of the trader.
      QUOTED = %w[opened disappeared closed].freeze

      def quote(code, events, refresh: false)
        return unless @quotes
        wanted = events.select { |event| QUOTED.include?(event.fetch("kind")) && event["instrument"] }
        return if wanted.empty?
        instruments = wanted.map { |event| event.fetch("instrument") }
        quotes = refresh ? @quotes.quotes(instruments, refresh: true) : @quotes.quotes(instruments)
        @store.record_quotes(wanted.to_h { |event| [event.fetch("id"), [event.fetch("instrument"), quotes.fetch(event.fetch("instrument"))]] },
                             fallback_at: @clock.call)
      rescue *RETRYABLE => error
        @log.call("lead watcher: #{code}: quotes not kept: #{error.message}")
      end

      def report(code, events)
        return if events.empty?
        counts = events.group_by { |event| event.fetch("kind") }.transform_values(&:size)
        @log.call("lead watcher: #{code} #{counts.map { |kind, count| "#{kind}=#{count}" }.join(' ')}")
        events.each do |event|
          case event.fetch("kind")
          when "opened"
            @log.call("lead watcher: OPENED #{code} #{event['instrument'] || 'hidden'} #{event['side']} " \
                      "lever=#{event['leverage'] || '-'} entry=#{event['open_price'] || '-'}")
          when "updated"
            @log.call("lead watcher: UPDATED #{code} #{event['instrument'] || 'hidden'} #{event.fetch('sub_position_id')} " \
                      "size=#{event['previous_size']}->#{event['size']}")
          when "revealed"
            @log.call("lead watcher: REVEALED #{code} #{event['instrument']} #{event.fetch('sub_position_id')}")
          end
        end
      end

      def guarded(subject)
        yield
      rescue *RETRYABLE => error
        @log.call("lead watcher: #{subject}: #{error.message}")
        remember_failure(subject, error)
      end

      # The failed attempt is kept as status so a stale trader shows up in the freshness view; if
      # the store itself is down there is nowhere to keep it and the log line has to do.
      def remember_failure(code, error)
        @store.record_failure(code, @clock.call, error.message)
      rescue *RETRYABLE
        nil
      end
    end
  end
end

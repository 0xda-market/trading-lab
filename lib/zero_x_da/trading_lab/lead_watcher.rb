# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "okx_lead_traders"
require_relative "lead_watch_store"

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

      # `subscribed` returns the traders people subscribed to; they are watched after the
      # configured `leaders`, up to MAX_LEADERS in all, earliest subscriptions first.
      def initialize(leaders:, store:, okx: OkxLeadTraders.new, interval_seconds: 60, subscribed: -> { [] },
                     clock: -> { Time.now.utc }, sleeper: ->(seconds) { sleep(seconds) }, stop: -> { false }, log: ->(line) { warn(line) })
        @leaders = leaders.map(&:to_s)
        unless (1..MAX_LEADERS).cover?(@leaders.size) && @leaders.uniq.size == @leaders.size && @leaders.all? { |code| OkxLeadTraders::UNIQUE_CODE.match?(code) }
          raise ArgumentError, "specify between 1 and #{MAX_LEADERS} distinct lead trader codes"
        end
        raise ArgumentError, "interval_seconds must be at least #{MIN_INTERVAL_SECONDS}" unless interval_seconds.is_a?(Integer) && interval_seconds >= MIN_INTERVAL_SECONDS
        @store = store
        @subscribed = subscribed
        @okx = okx
        @interval = interval_seconds
        @clock = clock
        @sleeper = sleeper
        @stop = stop
        @log = log
        @misses = Hash.new { |hash, code| hash[code] = {} }
      end

      # Polls until stopped; `once` ends after the first cycle.
      def run(once: false)
        until @stop.call
          cycle
          break if once || @stop.call
          @sleeper.call(@interval)
        end
      end

      # One pass over every watched trader. A trader that fails does not stop the others, and
      # a failed read records nothing, so an outage is never taken for a close.
      def cycle
        targets.each do |code|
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
          end
        end
      end

      # The configured traders, then subscribed ones, within capacity. If subscriptions cannot
      # be read the configured list still runs.
      def targets
        wished = @subscribed.call.map(&:to_s).select { |code| OkxLeadTraders::UNIQUE_CODE.match?(code) }
        all = (@leaders + wished).uniq
        if all.size > MAX_LEADERS
          @log.call("lead watcher: #{all.size - MAX_LEADERS} subscribed traders over capacity (#{MAX_LEADERS}) are not watched")
        end
        all.first(MAX_LEADERS)
      rescue *RETRYABLE => error
        @log.call("lead watcher: subscriptions unavailable, watching the configured list only: #{error.message}")
        @leaders
      end

      private

      def report(code, events)
        return if events.empty?
        counts = events.group_by { |event| event.fetch("kind") }.transform_values(&:size)
        @log.call("lead watcher: #{code} #{counts.map { |kind, count| "#{kind}=#{count}" }.join(' ')}")
        events.each do |event|
          next unless %w[opened closed].include?(event.fetch("kind"))
          @log.call("lead watcher: #{event.fetch('kind').upcase} #{code} #{event['instrument'] || 'hidden'} #{event['side']} " \
                    "lever=#{event['leverage'] || '-'} entry=#{event['open_price'] || '-'}")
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

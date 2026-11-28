# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "securerandom"
require "timeout"

module ZeroXDA
  module TradingLab
    # Single-process bounded research jobs. Completed results expire; a process restart
    # explicitly loses outstanding job IDs, never fabricates a completed replay.
    class CopyReplayJobs
      class Busy < StandardError; end
      class Deadline < StandardError; end
      OWNER = /\A[0-9a-f]{64}\z/
      ID = /\A[0-9a-f]{32}\z/

      def initialize(workers: 2, pending: 2, retained: 32, ttl_seconds: 900, deadline_seconds: 180,
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, logger: $stderr)
        @workers, @pending, @retained, @ttl, @deadline = workers, pending, retained, ttl_seconds, deadline_seconds
        @clock, @logger = clock, logger
        @lock = Mutex.new
        @jobs = {}
        @queue = []
        @running = 0
      end

      def submit(owner, key, &work)
        raise ArgumentError, "invalid replay owner" unless OWNER.match?(owner.to_s)
        @lock.synchronize do
          prune
          existing = @jobs.values.find { |job| job[:owner] == owner && job[:key] == key && %w[queued running].include?(job[:state]) }
          return snapshot(existing) if existing
          active = @jobs.values.count { |job| %w[queued running].include?(job[:state]) }
          raise Busy if active >= @workers + @pending
          while @jobs.size >= @retained
            oldest = @jobs.find { |_, job| job[:finished_at] }
            raise Busy unless oldest
            @jobs.delete(oldest.first)
          end
          id = SecureRandom.hex(16)
          job = { id: id, owner: owner, key: key, state: "queued", work: work }
          @jobs[id] = job
          @queue << job
          if @running < @workers
            @running += 1
            Thread.new { run }
          end
          snapshot(job)
        end
      end

      def get(owner, id)
        return nil unless OWNER.match?(owner.to_s) && ID.match?(id.to_s)
        @lock.synchronize do
          prune
          job = @jobs[id]
          snapshot(job) if job && job[:owner] == owner
        end
      end

      private

      def prune
        now = @clock.call
        @jobs.delete_if { |_, job| job[:finished_at] && now - job[:finished_at] >= @ttl }
      end

      def snapshot(job)
        { "job_id" => job[:id], "state" => job[:state] }.merge(job.fetch(:result, {}))
      end

      def run
        loop do
          job = @lock.synchronize do
            next_job = @queue.shift
            if next_job
              next_job[:state] = "running"
            else
              @running -= 1
            end
            next_job
          end
          return unless job
          begin
            result = Timeout.timeout(@deadline, Deadline) { job[:work].call }
            state = result.key?("error") ? "failed" : "succeeded"
            diagnostic = result.delete("diagnostic")
            log(job[:id], result["error"], diagnostic) if state == "failed"
          rescue Deadline
            result = { "error" => "replay_deadline_exceeded" }
            state = "failed"
            log(job[:id], result["error"])
          rescue StandardError => error
            result = { "error" => "replay_internal_error" }
            state = "failed"
            log(job[:id], error.class.name)
          ensure
            @lock.synchronize do
              job[:state] = state
              job[:result] = result
              job[:finished_at] = @clock.call
              job.delete(:work)
            end
          end
        end
      end

      def log(id, kind, diagnostic = nil)
        event = { error_id: "market.trading.copy_job.failed", correlation_id: id, failure_kind: kind }
        event[:diagnostic] = diagnostic if diagnostic
        @logger&.puts(JSON.generate(event))
      rescue StandardError
        nil
      end
    end
  end
end

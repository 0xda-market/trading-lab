# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "net/http"
require "securerandom"
require "json"
require "time"

module ZeroXDA
  module TradingLab
    # Only sanitized events enter the queue. No network work on request/job threads.
    class ReplayErrors
      UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

      def self.from_env(env = ENV)
        token = env["TRADING_LAB_ERRORS_TOKEN"].to_s
        return unless token.match?(/\A[A-Za-z0-9_=-]{43,256}\z/)

        uri = URI(env["TRADING_LAB_ERRORS_URL"].to_s)
        return unless uri.is_a?(URI::HTTPS) && uri.host && uri.path == "/v1/events"
        return if uri.userinfo || uri.query || uri.fragment

        new do |event|
          Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 1, read_timeout: 1, write_timeout: 1) do |http|
            http.post(uri.path, JSON.generate(event), "Authorization" => "Bearer #{token}", "Content-Type" => "application/json")
          end
        end
      rescue StandardError
        nil
      end

      def initialize(capacity: 64, &deliver)
        @queue = SizedQueue.new(capacity)
        @worker = Thread.new do
          while (event = @queue.pop)
            begin
              deliver.call(event)
            rescue StandardError
              # Drop failed deliveries without retaining or logging the request.
              next
            end
          end
        end
      end

      def close
        @queue.close
        @worker.join
      end

      def report(operation, correlation, started, error)
        kind, status = case error
                       when CopyQuotes::BudgetExceeded then ["budget", 422]
                       when OkxPublic::RateLimited then ["ratelimit", 503]
                       when OkxPublic::TransientError then [error.cause.is_a?(Timeout::Error) ? "timeout" : "transport", 502]
                       else ["upstream", 502]
                       end
        stage = if kind == "budget"
                  "quotes"
                elsif operation == "leaderboard"
                  "leaderboard"
                else
                  error.diagnostic.fetch("stage")
                end
        context = { operation: operation, stage: stage, error_class: kind, status: status,
                    elapsed_ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round }
        if error.is_a?(OkxPublic::Error) && error.http_status.is_a?(Integer) && (400..599).cover?(error.http_status)
          context[:upstream_status] = error.http_status
        end
        event = { protocol_version: "errors.v1", event_id: SecureRandom.uuid, project: "0xda-market/trading-lab",
                  source: "trading-lab", error_id: "market.trading.okx.#{kind}", severity: status == 422 ? "warning" : "error",
                  observed_at: Time.now.utc.iso8601(3), message: "OKX research request failed", full_text: "",
                  tags: [], context: context }
        event[:correlation_id] = correlation if UUID.match?(correlation.to_s)
        @queue.push(event, true)
      rescue StandardError
        nil
      end
    end
  end
end

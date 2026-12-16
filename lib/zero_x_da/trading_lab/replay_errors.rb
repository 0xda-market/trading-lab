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
      # A collector answer other than 2xx; only its status code is ever logged.
      class Refused < StandardError; end

      UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i
      TOKEN = /\A[A-Za-z0-9_=-]{43,256}\z/

      # Without either variable the sender is off and says nothing. A configuration that is
      # present but rejected is announced once, naming the variables and never their values,
      # so a typo cannot look like "no OKX failures".
      def self.from_env(env = ENV, log: ->(line) { warn(line) })
        url = env["TRADING_LAB_ERRORS_URL"].to_s
        token = env["TRADING_LAB_ERRORS_TOKEN"].to_s
        return if url.empty? && token.empty?

        uri = endpoint(url)
        unless uri && token.match?(TOKEN)
          log.call("trading-lab errors reporting disabled: TRADING_LAB_ERRORS_URL must be an HTTPS /v1/events URL " \
                   "and TRADING_LAB_ERRORS_TOKEN a 43-256 character token")
          return
        end

        new(log: log) do |event|
          response = connection(uri).start do |http|
            http.post(uri.path, JSON.generate(event), "Authorization" => "Bearer #{token}", "Content-Type" => "application/json")
          end
          raise Refused, "HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
        end
      end

      def self.endpoint(url)
        uri = URI(url)
        return unless uri.is_a?(URI::HTTPS) && uri.host && uri.path == "/v1/events"
        return if uri.userinfo || uri.query || uri.fragment

        uri
      rescue URI::InvalidURIError
        nil
      end

      # Same proxy lookup as OkxPublic.default_transport: Net::HTTP's own :ENV lookup reads
      # only http_proxy, and uri.find_proxy honours https_proxy/no_proxy for an HTTPS URI.
      def self.connection(uri)
        proxy = uri.find_proxy
        http = Net::HTTP.new(uri.host, uri.port, proxy&.host, proxy&.port, proxy&.user, proxy&.password)
        http.use_ssl = true
        http.open_timeout = 1
        http.read_timeout = 1
        http.write_timeout = 1
        http
      end

      def initialize(capacity: 64, log: ->(line) { warn(line) }, &deliver)
        @log = log
        @failures = 0
        @dropped = 0
        @dropped_lock = Mutex.new
        @queue = SizedQueue.new(capacity)
        @worker = Thread.new do
          while (event = @queue.pop)
            begin
              deliver.call(event)
            rescue StandardError => error
              # Drop failed deliveries without retaining or logging the request.
              @failures += 1
              reason = error.is_a?(Refused) ? error.message : error.class.name
              note("trading-lab errors delivery failed: #{reason} (#{@failures} failed so far)", @failures)
            end
          end
        end
      end

      def close
        @queue.close
        @worker.join
      end

      # context.status is the HTTP status a synchronous request answers with. A queued copy job
      # reports the same value, although its caller got 202 and reads the failure from the job.
      def report(operation, correlation, started, error)
        kind, status = case error
                       when CopyQuotes::BudgetExceeded then ["budget", 422]
                       when OkxPublic::RateLimited then ["ratelimit", 503]
                       when OkxPublic::TransientError then [timeout?(error) ? "timeout" : "transport", 502]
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
        enqueue(event)
      rescue StandardError
        nil
      end

      private

      def enqueue(event)
        @queue.push(event, true)
      rescue ThreadError
        dropped = @dropped_lock.synchronize { @dropped += 1 }
        note("trading-lab errors queue full: #{dropped} events dropped so far", dropped)
      end

      # OKX's own 408/504 arrive as TransientError without a network cause.
      def timeout?(error)
        error.cause.is_a?(Timeout::Error) || [408, 504].include?(error.http_status)
      end

      # Bounded logging: the 1st, 10th, 100th... occurrence, so an outage cannot flood the log.
      def note(line, count)
        @log.call(line) if count.to_s.match?(/\A10*\z/)
      rescue StandardError
        nil
      end
    end
  end
end

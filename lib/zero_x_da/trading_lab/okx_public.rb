# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "uri"

module ZeroXDA
  module TradingLab
    # Shared transport for public, unauthenticated OKX REST endpoints. It only issues GET
    # requests, sends no credentials and signs nothing, so it cannot place or cancel orders.
    class OkxPublic
      class Error < StandardError
        attr_accessor :stage, :http_status

        # Never log OKX's arbitrary message or payload; only bounded, allowlisted diagnostics.
        def diagnostic
          reason = case message
                   when /\AOKX ([A-Za-z][A-Za-z0-9]{0,30}) is invalid\z/
                     field = Regexp.last_match(1)
                     %w[subPos posSide openTime closeTime openAvgPx closeAvgPx subPosId instId lever pnlRatio candle].include?(field) ? "invalid_#{field}" : "invalid_field"
                   when /\AOKX error (\d{1,8}):/ then "okx_code_#{Regexp.last_match(1)}"
                   when /\AOKX responded with HTTP (\d{3})\z/ then "http_#{Regexp.last_match(1)}"
                   when "OKX returned duplicate positions" then "duplicate_positions"
                   when "OKX position belongs to another trader" then "wrong_trader"
                   when "OKX position closes before it opens" then "invalid_position_times"
                   when "OKX position price is not positive" then "invalid_position_price"
                   when "OKX candle is outside the requested range" then "candle_outside_range"
                   when "OKX candle prices are inconsistent" then "candle_price_inconsistent"
                   when "OKX response is not JSON" then "invalid_json"
                   when "OKX response is not an object" then "invalid_envelope"
                   when "OKX response has no data" then "invalid_data"
                   when "OKX response is too large" then "response_too_large"
                   when "OKX rate limit reached" then "rate_limited"
                   else "unclassified"
                   end
          { "stage" => %w[position_history fill_quotes mark_quotes mark_history funding_history].include?(stage) ? stage : "unknown", "reason" => reason }
        end
      end
      class RateLimited < Error; end
      class TransientError < Error; end
      class UnknownInstrument < Error; end

      ORIGIN = "https://www.okx.com"
      MAX_BODY_BYTES = 1_048_576
      NETWORK_ERRORS = [SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, Net::HTTPBadResponse, EOFError].freeze

      # Honors https_proxy/no_proxy (Net::HTTP's own :ENV lookup reads only http_proxy).
      def self.default_transport
        lambda do |uri|
          proxy = uri.find_proxy
          http = Net::HTTP.new(uri.host, uri.port, proxy&.host, proxy&.port, proxy&.user, proxy&.password)
          http.use_ssl = uri.scheme == "https"
          http.open_timeout = 5
          http.read_timeout = 10
          http.start do
            request = Net::HTTP::Get.new(uri)
            request["accept"] = "application/json"
            request["user-agent"] = "0xda-trading-lab"
            http.request(request) do |response|
              body = +""
              response.read_body do |chunk|
                body << chunk
                raise Error, "OKX response is too large" if body.bytesize > MAX_BODY_BYTES
              end
              return [response.code.to_i, body]
            end
          end
        rescue *NETWORK_ERRORS => error
          raise TransientError, "OKX request failed: #{error.class}"
        end
      end

      def self.monotonic
        -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      end

      # OKX limits are per IP and per endpoint, so every endpoint family passes the throttle
      # its instances share and the minimum spacing its documented limit allows.
      def initialize(throttle:, min_interval:, transport: self.class.default_transport, clock: self.class.monotonic,
                     sleeper: ->(seconds) { sleep(seconds) }, origin: ORIGIN, log: ->(line) { warn(line) })
        @log = log
        @origin = origin
        @transport = transport
        @clock = clock
        @sleeper = sleeper
        @throttle = throttle
        @min_interval = min_interval
      end

      def get(path, query)
        uri = URI("#{@origin}#{path}?#{URI.encode_www_form(query)}")
        throttle
        status, body = @transport.call(uri)
        rate_limited(path, "http_429") if status == 429
        raise TransientError, "OKX responded with HTTP #{status}" if [408, 500, 502, 503, 504].include?(status)
        raise Error, "OKX responded with HTTP #{status}" unless status == 200
        raise Error, "OKX response is too large" if body.bytesize > MAX_BODY_BYTES # injected transports
        JSON.parse(body)
      rescue Error => error
        error.http_status = status
        raise
      rescue JSON::ParserError
        raise Error, "OKX response is not JSON"
      end

      # The `data` array of a successful envelope; `rows` is the class every element must have.
      def data(path, query, rows: Hash, retry_transient: false)
        attempts = (attempts || 0) + 1
        document = get(path, query)
        raise Error, "OKX response is not an object" unless document.is_a?(Hash)
        code = document["code"].to_s
        rate_limited(path, "okx_code_50011") if code == "50011"
        raise UnknownInstrument, "OKX does not list this instrument" if code == "51001"
        raise Error, "OKX error #{code}: #{document['msg']}" unless code == "0"
        data = document["data"]
        raise Error, "OKX response has no data" unless data.is_a?(Array) && data.all?(rows)
        data
      rescue RateLimited, TransientError => error
        raise unless retry_transient && attempts < 2
        @sleeper.call(error.is_a?(RateLimited) ? 2.0 : 0.5)
        retry
      end

      private

      # Every refusal is logged once, with the endpoint and why, so an operator can tell which family of
      # requests hits OKX's per-IP limit. Only the constant path is written, never the query (it names
      # traders) or anything OKX answered.
      def rate_limited(path, via)
        @log.call("okx rate_limited path=#{path} via=#{via}")
        raise RateLimited, "OKX rate limit reached"
      end

      def throttle
        @throttle[:lock].synchronize do
          now = @clock.call
          last = @throttle[:last_request_at]
          if last
            wait = @min_interval - (now - last)
            if wait.positive?
              @sleeper.call(wait)
              now += wait
            end
          end
          @throttle[:last_request_at] = now
        end
      end
    end
  end
end

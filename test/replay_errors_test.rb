# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/zero_x_da/trading_lab/okx_public"
require_relative "../lib/zero_x_da/trading_lab/copy_quotes"
require_relative "../lib/zero_x_da/trading_lab/replay_errors"

class ReplayErrorsTest < Minitest::Test
  Errors = ZeroXDA::TradingLab::ReplayErrors
  Public = ZeroXDA::TradingLab::OkxPublic
  URL = "https://collector.example/v1/events"
  TOKEN = "a" * 64

  def from_env(env)
    lines = []
    reporter = Errors.from_env(env, log: ->(line) { lines << line })
    reporter&.close
    [reporter, lines]
  end

  def test_unconfigured_sender_is_off_and_silent
    assert_equal [nil, []], from_env({})
  end

  def test_rejected_configuration_is_announced_without_values
    [{ "TRADING_LAB_ERRORS_URL" => URL },
     { "TRADING_LAB_ERRORS_TOKEN" => TOKEN },
     { "TRADING_LAB_ERRORS_URL" => URL, "TRADING_LAB_ERRORS_TOKEN" => "short-secret" },
     { "TRADING_LAB_ERRORS_URL" => "https://collector.example/events", "TRADING_LAB_ERRORS_TOKEN" => TOKEN },
     { "TRADING_LAB_ERRORS_URL" => "http://collector.example/v1/events", "TRADING_LAB_ERRORS_TOKEN" => TOKEN },
     { "TRADING_LAB_ERRORS_URL" => "https://collector.example/v1/events?x=1", "TRADING_LAB_ERRORS_TOKEN" => TOKEN },
     { "TRADING_LAB_ERRORS_URL" => "https://exa mple/v1/events", "TRADING_LAB_ERRORS_TOKEN" => TOKEN }].each do |env|
      reporter, lines = from_env(env)
      assert_nil reporter, env.inspect
      assert_equal 1, lines.size, env.inspect
      assert_match(/errors reporting disabled/, lines.first)
      refute_match(/short-secret|collector\.example|#{TOKEN}/, lines.first)
    end
  end

  def test_valid_configuration_starts_the_sender_quietly
    reporter, lines = from_env("TRADING_LAB_ERRORS_URL" => URL, "TRADING_LAB_ERRORS_TOKEN" => TOKEN)
    assert_instance_of Errors, reporter
    assert_empty lines
  end

  def test_connection_uses_the_https_proxy
    saved = ENV.to_h.slice("https_proxy", "HTTPS_PROXY", "no_proxy", "NO_PROXY", "http_proxy", "HTTP_PROXY")
    %w[https_proxy HTTPS_PROXY no_proxy NO_PROXY http_proxy HTTP_PROXY].each { |name| ENV.delete(name) }
    ENV["https_proxy"] = "http://proxy.internal:3128"
    http = Errors.connection(URI(URL))
    assert_equal ["proxy.internal", 3128], [http.proxy_address, http.proxy_port]
    assert http.use_ssl?
    assert_equal [1, 1, 1], [http.open_timeout, http.read_timeout, http.write_timeout]
  ensure
    %w[https_proxy HTTPS_PROXY no_proxy NO_PROXY http_proxy HTTP_PROXY].each { |name| ENV.delete(name) }
    saved&.each { |name, value| ENV[name] = value }
  end

  def test_refused_delivery_logs_only_the_status_and_is_bounded
    lines = []
    reporter = Errors.new(log: ->(line) { lines << line }) { raise Errors::Refused, "HTTP 401" }
    12.times { reporter.report("leaderboard", nil, 0.0, Public::Error.new("OKX secret payload")) }
    reporter.close
    assert_equal ["trading-lab errors delivery failed: HTTP 401 (1 failed so far)",
                  "trading-lab errors delivery failed: HTTP 401 (10 failed so far)"], lines
  end

  def test_okx_gateway_timeouts_are_classified_as_timeouts
    events = []
    reporter = Errors.new { |event| events << event }
    [408, 504, 503].each do |status|
      okx = Public.new(throttle: { lock: Mutex.new, last_request_at: nil }, min_interval: 0,
                       transport: ->(_) { [status, ""] }, sleeper: ->(_) {}, log: ->(_) {})
      okx.get("/api/v5/test", {})
    rescue Public::Error => error
      reporter.report("copy_replay", nil, 0.0, error)
    end
    reporter.close
    assert_equal [["timeout", 408], ["timeout", 504], ["transport", 503]],
                 events.map { |event| event[:context].values_at(:error_class, :upstream_status) }
  end
end

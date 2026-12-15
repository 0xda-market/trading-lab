# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../lib/zero_x_da/trading_lab/http_app"
require_relative "support/fake_candles"

class LeadersHTTPTest < Minitest::Test
  Lead = ZeroXDA::TradingLab::OkxLeadTraders
  FIXTURE = File.read(File.expand_path("fixtures/okx_public_lead_traders.json", __dir__))

  def setup
    @requests = []
    @now = 0.0
    @upstream = [200, FIXTURE]
    transport = lambda do |uri|
      @requests << uri
      @upstream.is_a?(Proc) ? @upstream.call : @upstream
    end
    leaders = Lead.new(transport: transport, clock: -> { 0.0 }, sleeper: ->(_) {}, throttle: { lock: Mutex.new, last_request_at: nil })
    cache = ZeroXDA::TradingLab::LeaderboardCache.new(ttl_seconds: 60, max_entries: 2, clock: -> { @now })
    @app = ZeroXDA::TradingLab::HTTPApp.new(token: "test-secret", leaders: leaders, leaders_cache: cache, replay_errors: @reporter = ZeroXDA::TradingLab::ReplayErrors.new { |event| (@events ||= []) << event })
  end

  def teardown
    @reporter.close
  end

  def test_reports_only_safe_leaderboard_fields
    @upstream = [503, "private payload"]
    @correlation = "0a18b69f-9bb1-42c0-a0cb-2afc12ab01be"
    assert_equal 502, get.first
    @reporter.close
    event = @events.fetch(0)
    assert_equal %i[context correlation_id error_id event_id full_text message observed_at project protocol_version severity source tags], event.keys.sort
    assert_equal ["errors.v1", "0xda-market/trading-lab", @correlation], event.values_at(:protocol_version, :project, :correlation_id)
    assert_equal ["leaderboard", 503, 502], event[:context].values_at(:operation, :upstream_status, :status)
    refute_match(/private payload|test-secret|https:/, JSON.generate(event))
  end

  def test_rate_limit_rejects_non_uuid_correlation
    @upstream = [429, ""]
    @correlation = "540D011FDACCB47A"
    assert_equal 503, get.first
    @reporter.close
    refute @events.first.key?(:correlation_id)
    assert_equal "market.trading.okx.ratelimit", @events.first[:error_id]
  end

  def test_delivery_failure_and_full_queue_do_not_block_requests
    entered = Queue.new
    release = Queue.new
    @reporter.close
    lines = Queue.new
    @reporter = ZeroXDA::TradingLab::ReplayErrors.new(capacity: 1, log: ->(line) { lines << line }) do
      entered << true
      release.pop
      raise IOError
    end
    @app.instance_variable_set(:@replay_errors, @reporter)
    @upstream = [502, ""]
    Timeout.timeout(3) do
      assert_equal 502, get.first
      entered.pop
      2.times { assert_equal 502, get.first }
    end
    release.close
    @reporter.close
    logged = Array.new(lines.size) { lines.pop }
    assert_equal ["trading-lab errors queue full: 1 events dropped so far",
                  "trading-lab errors delivery failed: IOError (1 failed so far)"], logged
  ensure
    release.close
  end

  def get(query = "", token: "test-secret", method: "GET")
    status, headers, body = @app.call("HTTP_X_CORRELATION_ID" => @correlation, "REQUEST_METHOD" => method, "PATH_INFO" => "/v1/leaders/okx", "QUERY_STRING" => query,
                                      "HTTP_AUTHORIZATION" => "Bearer #{token}", "rack.input" => StringIO.new(""))
    [status, headers, JSON.parse(body.join)]
  end

  def test_returns_normalized_leaderboard
    status, headers, body = get("sort=pnl_ratio&min_lead_days=90&limit=20")
    assert_equal 200, status
    assert_equal "no-store", headers["cache-control"]
    assert_equal "ok", body["status"]
    assert_equal "540D011FDACCB47A", body.dig("data", "traders", 0, "unique_code")
    assert_equal({ "instType" => "SWAP", "sortType" => "pnl_ratio", "minLeadDays" => "3", "limit" => "20" },
                 URI.decode_www_form(@requests.fetch(0).query).to_h)
  end

  def test_requires_service_token_before_upstream
    assert_equal 401, get(token: "wrong").first
    assert_empty @requests
  end

  def test_rejects_other_methods
    assert_equal 404, get(method: "POST").first
  end

  def test_invalid_options_are_422_without_upstream
    ["sort=luck", "limit=50", "api_key=x", "min_aum=10.5", "limit=1&limit=2"].each do |query|
      assert_equal 422, get(query).first, query
    end
    assert_empty @requests
    assert_equal 414, get("sort=#{'a' * 600}").first
  end

  def test_caches_by_normalized_query_until_ttl
    get("limit=5&sort=pnl")
    get("sort=pnl&limit=5")
    assert_equal 1, @requests.size
    get("sort=aum")
    assert_equal 2, @requests.size
    @now = 61.0
    get("sort=pnl&limit=5")
    assert_equal 3, @requests.size
  end

  def test_upstream_failures_are_not_cached
    @upstream = [429, ""]
    status, _, body = get
    assert_equal [503, "upstream_rate_limited"], [status, body["error"]]
    @upstream = [500, "oops"]
    assert_equal [502, "upstream_unavailable"], get.then { |s, _, b| [s, b["error"]] }
    @upstream = [200, FIXTURE]
    assert_equal 200, get.first
    assert_equal 3, @requests.size
  end

  def test_concurrent_misses_compute_once_and_share_failures
    cache = ZeroXDA::TradingLab::LeaderboardCache.new(clock: -> { 0.0 })
    gate = Queue.new
    calls = 0
    threads = 4.times.map { Thread.new { cache.fetch("k") { calls += 1; gate.pop; "v" } } }
    sleep 0.05 until threads.count { |thread| thread.status == "sleep" } == 4
    gate << :go
    assert_equal ["v"] * 4, threads.map(&:value)
    assert_equal 1, calls

    failing = 3.times.map { Thread.new { cache.fetch("e") { gate.pop; raise ArgumentError, "upstream" } } }
    sleep 0.05 until failing.count { |thread| thread.status == "sleep" } == 3
    gate << :go
    failing.each { |thread| assert_raises(ArgumentError) { thread.value } }
    assert_equal "again", cache.fetch("e") { "again" }, "a failure is not cached"
  end

  def test_cache_is_bounded
    cache = ZeroXDA::TradingLab::LeaderboardCache.new(max_entries: 2, clock: -> { 0.0 })
    calls = 0
    %w[a b c a].each { |key| cache.fetch(key) { calls += 1 } }
    assert_equal 4, calls
  end
end

class CopyReplayHTTPTest < Minitest::Test
  POSITION = { "ccy" => "USDT", "closeAvgPx" => "110", "closeTime" => "1697698049031", "instId" => "BTC-USDT-SWAP",
               "instType" => "SWAP", "lever" => "20", "margin" => "1", "mgnMode" => "isolated", "openAvgPx" => "100",
               "openTime" => "1697698048031", "pnl" => "1", "pnlRatio" => "0.1", "posSide" => "long", "subPos" => "3",
               "subPosId" => "635126416883355648", "uniqueCode" => "9A8534AB09862774" }.freeze

  def setup
    @requests = []
    transport = ->(uri) { @requests << uri; [200, JSON.generate("code" => "0", "msg" => "", "data" => [POSITION])] }
    leaders = ZeroXDA::TradingLab::OkxLeadTraders.new(transport: transport, clock: -> { 0.0 }, sleeper: ->(_) {}, throttle: { lock: Mutex.new, last_request_at: nil })
    # The leader opens at 100 inside minute :47; the follower's first quote is the :48 open.
    @candles = FakeCandles.new(1_697_698_020_000 => "100", 1_697_698_080_000 => "105", 1_697_698_140_000 => "110")
    @app = ZeroXDA::TradingLab::HTTPApp.new(token: "test-secret", leaders: leaders,
                                            quotes: ZeroXDA::TradingLab::CopyQuotes.new(candles: @candles))
  end

  def post(body, token: "test-secret")
    status, _, output = @app.call("REQUEST_METHOD" => "POST", "PATH_INFO" => "/v1/paper/copy-replays",
                                  "HTTP_AUTHORIZATION" => "Bearer #{token}", "rack.input" => StringIO.new(body))
    [status, JSON.parse(output.join)]
  end

  def test_quote_budget_and_timeout_are_distinct
    events = []
    reporter = ZeroXDA::TradingLab::ReplayErrors.new { |event| events << event }
    @app.instance_variable_set(:@replay_errors, reporter)
    @app.instance_variable_set(:@quotes, lambda do |*|
      raise ZeroXDA::TradingLab::CopyQuotes::BudgetExceeded, "sensitive"
    end)
    request = JSON.generate(unique_code: POSITION.fetch("uniqueCode"))
    assert_equal 422, post(request).first
    @app.instance_variable_set(:@quotes, lambda do |*|
      raise ZeroXDA::TradingLab::OkxPublic::TransientError.new("sensitive"), cause: Net::ReadTimeout.new
    end)
    assert_equal 502, post(request).first
    reporter.close
    assert_equal %w[budget timeout], events.map { |event| event[:context][:error_class] }
    assert events.all? { |event| event[:context][:operation] == "copy_replay" }
    refute_match(/sensitive|9A8534AB09862774/, JSON.generate(events))
  ensure
    reporter&.close
  end

  def test_copies_the_real_positions_of_one_lead_trader
    status, body = post(JSON.generate(unique_code: "9A8534AB09862774", options: { fee_bps: "0", slippage_bps: "0", pricing: "leader" }))
    assert_equal 200, status
    assert_equal ["9A8534AB09862774", 1, "1010.0"], body["data"].values_at("unique_code", "copied", "equity")
    assert_match %r{public-subpositions-history}, @requests.first.path
    post(JSON.generate(unique_code: "9A8534AB09862774", options: { pricing: "leader" }))
    assert_equal 1, @requests.size, "positions are cached per trader"
  end

  def test_default_pricing_fills_at_quotes_after_the_follower_delay
    body = JSON.generate(unique_code: "9A8534AB09862774", options: { fee_bps: "0", slippage_bps: "0" })
    status, reply = post(body)
    assert_equal 200, status
    data = reply["data"]
    # The leader's 1 s trade (+10 %) is over before the follower's first quote: in and out at 105.
    assert_equal ["quotes", 5, 1, 1], data.values_at("pricing", "follower_delay_seconds", "copied", "positions_available")
    coverage = data.fetch("history_coverage")
    assert_equal ["exhausted", 1, 1, 0, 1, 0, false], coverage.values_at("pagination", "retrieved", "selected", "excluded_by_selection", "copied", "missing_fill_quotes", "total_history_known")
    assert_equal data.fetch("period"), coverage.fetch("simulated_period")
    assert_equal %w[105.0 105.0 100.0 110.0], data["trades"].first.values_at("entry", "exit", "leader_entry", "leader_exit")
    assert_equal %w[1000.0 10.0 10.0], data.values_at("equity", "baseline_pnl", "delay_drag")
    calls = @candles.calls.size
    post(body)
    assert_equal calls, @candles.calls.size, "a finished copy replay is cached"
  end

  def test_async_copy_job_is_authorized_and_returns_the_same_replay
    owner = "a" * 64
    body = JSON.generate(unique_code: "9A8534AB09862774", options: { fee_bps: "0", pricing: "leader" })
    endpoint = "/v1/paper/copy-replay-jobs"
    request = lambda do |method, path, who, token|
      status, _, output = @app.call("REQUEST_METHOD" => method, "PATH_INFO" => path,
                                    "HTTP_AUTHORIZATION" => "Bearer #{token}", "HTTP_X_TRADING_REPLAY_OWNER" => who,
                                    "rack.input" => StringIO.new(body))
      [status, JSON.parse(output.join)]
    end
    assert_equal 401, request.call("POST", endpoint, owner, "bad").first
    assert_equal 422, request.call("POST", endpoint, "", "test-secret").first
    status, submitted = request.call("POST", endpoint, owner, "test-secret")
    assert_equal 202, status
    id = submitted.fetch("data").fetch("job_id")
    path = "#{endpoint}/#{id}"
    assert_equal 401, request.call("GET", path, owner, "bad").first
    assert_equal 404, request.call("GET", path, "b" * 64, "test-secret").first
    result = Timeout.timeout(2) do
      loop do
        status, payload = request.call("GET", path, owner, "test-secret")
        assert_equal 200, status
        job = payload.fetch("data")
        break job if %w[succeeded failed].include?(job.fetch("state"))
        sleep 0.005
      end
    end
    assert_equal "succeeded", result.fetch("state")
    assert_equal 1, result.dig("data", "copied")
    assert_equal 1, @requests.size
  end

  def test_failed_copy_job_logs_sanitized_diagnostic_without_exposing_it_to_clients
    logger = StringIO.new
    jobs = ZeroXDA::TradingLab::CopyReplayJobs.new(workers: 1, pending: 0, logger: logger)
    job = jobs.submit("a" * 64, "test") do
      { "error" => "upstream_data_error", "diagnostic" => { "stage" => "position_history", "reason" => "invalid_closeTime" } }
    end
    result = Timeout.timeout(2) do
      loop do
        state = jobs.get("a" * 64, job.fetch("job_id"))
        break state if state["state"] == "failed"
        sleep 0.005
      end
    end
    assert_equal "upstream_data_error", result["error"]
    refute result.key?("diagnostic")
    event = JSON.parse(logger.string)
    assert_equal job.fetch("job_id"), event["correlation_id"]
    assert_equal({ "stage" => "position_history", "reason" => "invalid_closeTime" }, event["diagnostic"])
  end

  def test_copy_job_capacity_and_deduplication
    jobs = ZeroXDA::TradingLab::CopyReplayJobs.new(workers: 1, pending: 0, logger: nil)
    gate = Queue.new
    owner = "a" * 64
    first = jobs.submit(owner, "same") { gate.pop; { "data" => { "copied" => 1 } } }
    assert_equal first["job_id"], jobs.submit(owner, "same") { flunk("duplicate") }["job_id"]
    assert_raises(ZeroXDA::TradingLab::CopyReplayJobs::Busy) { jobs.submit(owner, "other") { {} } }
    assert_nil jobs.get("b" * 64, first["job_id"])
    gate << true
    Timeout.timeout(2) do
      sleep 0.005 until jobs.get(owner, first["job_id"])["state"] == "succeeded"
    end
  end

  def test_rejects_bad_requests_before_okx
    assert_equal 401, post("{}", token: "wrong").first
    assert_equal 422, post(JSON.generate(unique_code: "../x")).first
    assert_equal 422, post(JSON.generate(unique_code: "9A8534AB09862774", options: { leverage: "50" })).first
    assert_equal 422, post(JSON.generate(code: "9A8534AB09862774")).first
    assert_equal 422, post(JSON.generate(unique_code: "9A8534AB09862774", options: { follower_delay_seconds: -1 })).first
    assert_empty @requests
  end
end

# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "minitest/autorun"
require "stringio"
require "open3"
require "tmpdir"
require_relative "../lib/zero_x_da/trading_lab/quant_replay"
require_relative "../lib/zero_x_da/trading_lab/quant_collector"

class QuantCollectorTest < Minitest::Test
  Collector = ZeroXDA::TradingLab::QuantCollector
  START = 1_798_386_000
  BASE = START * 1000

  def setup
    @now = BASE - 15_000
    @audit = StringIO.new
    @id = "0x" + "a" * 64
    @market = { "slug" => "btc-updown-5m-#{START}", "conditionId" => @id, "active" => true,
                "endDate" => Time.at(START + 300).utc.iso8601, "resolutionSource" => Collector::STREAM,
                "description" => 'This market will resolve to "Up" if the 60-second TWAP at the end is greater than or equal to the TWAP at the beginning.',
                "outcomes" => '["Down","Up"]', "outcomePrices" => '["0","1"]',
                # Resolution fields as returned by the live API. It sends no umaResolutionStatus.
                "resolutionMechanism" => "oracle", "umaResolutionStatuses" => "[]" }
    @books_delay = 0
    @stall_at = @resume_at = nil
    @drift = 0
    @bad_polls = 0
    @events = [event(0, true)] + (187..247).map { |i| event(i, false) } + [event(300, true)]
    @age = 50
    @exponent = 1
    @collector = Collector.new(START, now: -> { @now += @drift }, wait: ->(s) { @now += (s * 1000).round },
                               audit: @audit, http: method(:request), background: method(:background))
  end

  # Simulated request that completes after @books_delay on the test clock.
  def background(url, body)
    done = @now + @books_delay
    raw = request(url, body)
    -> { [raw, done] if @now >= done }
  end

  def event(second, average)
    ms = BASE + second * 1000
    [ms + 75, JSON.generate("provider" => "chainlink", "symbol" => "btcusd", "timestamp" => ms,
                            "channel" => average ? "price.crypto.twap" : "price.crypto",
                            "window_seconds" => average ? 60 : nil,
                            "value" => (100000 + second % 2).to_s) + "\n"]
  end

  def wait_readable(seconds)
    limit = @now + (seconds * 1000).round
    @now = [@now, [limit, @events.first.first].min].max
    if @stall_at && @now >= @stall_at
      @now = @resume_at
      @stall_at = nil
    end
    @now >= @events.first.first
  end

  def read_nonblock(_size, exception:)
    @events.shift.last
  end

  def request(url, body)
    JSON.generate(response(url, body))
  end

  def response(url, body)
    case url
    when %r{\A#{Regexp.escape(Collector::GAMMA)}/markets/slug/btc-updown-5m-#{START}(\?_=\d+)?\z}
      # The live CDN returns the first answer for a URL again for five minutes.
      closed = (@cached ||= {}).fetch(url) { @cached[url] = @now >= BASE + 300_000 }
      raise Collector::Unavailable, "HTTP 502" if closed && (@bad_polls -= 1) >= 0
      @market.merge("closed" => closed, "resolutionStatus" => closed ? "resolved" : "active",
                    "automaticallyResolved" => closed ? true : nil)
    when "#{Collector::CLOB}/clob-markets/#{@id}"
      { "mos" => 5, "fd" => { "r" => "0.05", "e" => @exponent },
        "t" => [{ "o" => "Down", "t" => "2" }, { "o" => "Up", "t" => "1" }] }
    when "#{Collector::CLOB}/books"
      assert_equal %w[2 1], body.map { |v| v["token_id"] }
      %w[1 2].map do |id|
        { "market" => @id, "asset_id" => id, "timestamp" => (@now - @age).to_s,
          "asks" => id == "1" ? %w[0.65 0.33].map { |p| { "price" => p, "size" => "10" } } : [] }
      end
    else
      flunk url
    end
  end

  def test_collected_json_reaches_every_model
    captured = JSON.parse(JSON.generate(@collector.capture(self)))
    holdout = JSON.parse(File.readlines(File.expand_path("../examples/quant-synthetic.jsonl", __dir__)).last)
    report = ZeroXDA::TradingLab::QuantReplay.call([captured, holdout], holdout_at: START + 300)
    window = report.fetch("windows").first
    assert_equal "up", window.fetch("outcome")
    assert_equal %w[kalman_bs kalman_twap monte_carlo raw], window.fetch("models").keys.sort
    window.fetch("models").each_value { |m| assert_includes 0.0..1.0, m.fetch("p_up") }
    assert_equal "paper_fill", window.dig("models", "raw", "status")
  end

  def test_complete_window
    row = @collector.capture(self)
    assert_equal 61, row["ticks"].size
    assert_equal [START + 247, BASE + 247_075, "100001.0"], row["ticks"].last
    assert_equal ["0.33", "10.0"], row["decision"]["up"]
    assert_nil row["decision"]["down"]
    assert_equal [BASE + 247_075, BASE + 247_575], [row["decision_ms"], row["execution"]["ms"]]
    assert_equal BASE + 300_075, row["resolved_ms"]
    assert_equal "accepted", JSON.parse(@audit.string.lines.last)["kind"]
  end

  def test_full_oracle_precision_is_audited
    @events[1][1].sub!("100001", "100001.123456789012345678")
    row = @collector.capture(self)
    assert_equal "100001.123456789012", row["ticks"].first.last
    assert_includes @audit.string, "100001.123456789012345678"
  end

  def test_stale_books
    @age = 2001
    row = @collector.capture(self)
    assert_nil row["decision"]
    assert_nil row["execution"]
  end

  def test_gap
    @events.delete_at(4)
    assert_raises(Collector::Gap) { @collector.capture(self) }
    assert_equal "rejected", JSON.parse(@audit.string.lines.last)["kind"]
  end

  def test_wrong_oracle
    @market["resolutionSource"] = "spot"
    assert_raises(Collector::Gap) { @collector.capture(self) }
  end

  def test_unsupported_fee
    @exponent = 2
    assert_raises(Collector::Gap) { @collector.capture(self) }
  end

  def test_conflicting_resolution
    @market["outcomePrices"] = '["1","0"]'
    assert_raises(Collector::Gap) { @collector.capture(self) }
  end

  def test_slow_decision_book_keeps_the_window
    [600, 1_000, 1_001, 3_000].each do |delay|
      setup
      @books_delay = delay
      row = @collector.capture(self)
      assert_equal BASE + 247_075, row["ticks"].last[1]
      delay > 1_000 ? assert_nil(row["decision"]) : assert_equal(BASE + 247_000 + delay, row["decision"]["ms"])
      # The collector looks for the answer every 10 ms.
      assert_includes 0..10, row["decision_ms"] - BASE - 247_000 - [delay, 1_000].min
      assert_equal row["decision_ms"] + 500, row["execution"]["ms"]
    end
  end

  def test_slow_last_price_keeps_the_window_for_a_second
    [247_990, 247_999, 248_000].each do |offset|
      setup
      received = BASE + offset
      @events[-2][0] = received
      row = @collector.capture(self)
      assert_equal received, row["ticks"].last[1]
      assert_equal BASE + 247_000, row["decision"]["ms"]
      assert_equal [received, received + 500], [row["decision_ms"], row["execution"]["ms"]]
      assert_equal received, replayed(row)["decision_ms"]
    end

    setup
    @events[-2][0] = BASE + 248_001
    error = assert_raises(Collector::Gap) { @collector.capture(self) }
    assert_equal "incomplete spot series", error.message
  end

  def test_scheduler_stall_cannot_backdate_decision
    @books_delay = 990
    @stall_at = BASE + 247_990
    @resume_at = BASE + 248_400
    row = @collector.capture(self)
    assert_untraded row
    assert_includes @audit.string, "late decision"
  end

  # A real clock has moved on by the time the deadline is noticed.
  def test_late_book_keeps_the_window_on_a_moving_clock
    @drift = 1
    @books_delay = 3_000
    assert_untraded @collector.capture(self)
    assert_includes @audit.string, "late book"
  end

  def assert_untraded(row)
    assert_nil row["decision"]
    assert_equal BASE + 248_000, row["decision_ms"]
    assert_equal ["missing_decision"], replayed(row)["models"].values.map { |model| model["status"] }.uniq
  end

  def replayed(row)
    ZeroXDA::TradingLab::QuantReplay.call([JSON.parse(JSON.generate(row))]).fetch("windows").first
  end

  def test_settlement_survives_failed_polls
    @bad_polls = 2
    assert_equal BASE + 320_075, @collector.capture(self)["resolved_ms"]
    assert_equal 2, @audit.string.scan("settlement_retry").size
  end

  def test_settlement_gives_up_at_the_deadline
    @bad_polls = 1_000
    error = assert_raises(Collector::Gap) { @collector.capture(self) }
    assert_equal "unconfirmed settlement", error.message
  end

  def test_unreadable_books_are_null
    original = method(:request)
    broken = ->(url, body) { url.end_with?("/books") ? "<html>" : original.call(url, body) }
    collector = Collector.new(START, now: -> { @now }, wait: ->(s) { @now += (s * 1000).round }, audit: @audit,
                                     http: broken, background: ->(url, body) { result = [broken.call(url, body), @now]; -> { result } })
    row = collector.capture(self)
    assert_nil row["decision"]
    assert_nil row["execution"]
  end

  def test_audit_keeps_the_exact_response
    raw = '{"r": 0.05, "n": 1.50}'
    assert_equal BigDecimal("0.05"), @collector.send(:parse, "url", raw)["r"]
    assert_equal raw, JSON.parse(@audit.string)["data"]
  end

  def test_malformed_http_is_unavailable
    original = Net::HTTP.method(:start)
    Net::HTTP.define_singleton_method(:start) { |*, **| raise Net::HTTPBadResponse, "wrong status line" }
    assert_raises(Collector::Unavailable) { @collector.send(:request, "https://example.invalid/", nil) }
  ensure
    Net::HTTP.define_singleton_method(:start, original)
  end

  # Real pipe, clock and thread: the tick must be stamped while the request runs.
  def test_ticks_are_read_during_a_real_background_request
    origin = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    now = -> { BASE + 246_950 + ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - origin) * 1000).floor }
    slow = ->(_url, _body) { sleep 1; "[]" }
    collector = Collector.new(START, audit: @audit, now: now, http: slow)
    collector.instance_variable_set(:@ids, { "up" => "1", "down" => "2" })
    collector.instance_variable_set(:@ticks, Array.new(60))
    reader, writer = IO.pipe
    sender = Thread.new { sleep 0.13; writer << event(247, false).last }
    collector.send(:read_feed, reader, BASE + 247_250)
    tick = collector.instance_variable_get(:@ticks).fetch(60)
    assert_operator tick[1], :<, BASE + 247_250
    assert_nil collector.instance_variable_get(:@decision)
    assert_includes @audit.string, "late book"
  ensure
    sender&.join
    [reader, writer].each { |io| io&.close }
  end

  def test_invalid_start_leaves_no_audit_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, "audit.jsonl")
      _out, error, status = Open3.capture3(RbConfig.ruby, File.expand_path("../bin/trading-lab", __dir__), "collect-quant", "7", path)
      assert_equal 2, status.exitstatus
      assert_includes error, "unaligned start"
      refute File.exist?(path)
    end
  end
end

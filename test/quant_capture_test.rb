# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "minitest/autorun"
require "stringio"
require "tmpdir"
require_relative "../lib/zero_x_da/trading_lab/quant_capture"
require_relative "../lib/zero_x_da/trading_lab/quant_collector"
require_relative "../lib/zero_x_da/trading_lab/quant_replay"

class QuantCaptureTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Relay = Lab::OkxIndexRelay
  START = 1_798_386_000

  # Delivers scripted index updates on a simulated clock, `lag` ms after their stamp.
  class Feed
    attr_accessor :now
    attr_reader :sent

    def initialize(updates, lag: 150)
      @queue = updates.map { |ms, price| [ms + lag, frame(ms, price)] }
      @now = (START - 75) * 1000
      @sent = []
    end

    def frame(ms, price)
      JSON.generate("arg" => Relay::CHANNEL, "data" => [{ "instId" => "BTC-USD", "idxPx" => price, "ts" => ms.to_s }])
    end

    def push(message)
      @queue.unshift([@now, message])
    end

    def send_text(text)
      @sent << JSON.parse(text)
    end

    def read(timeout)
      limit = @now + (timeout * 1000).ceil
      if @queue.any? && @queue.first.first <= limit
        @now = [@now, @queue.first.first].max
        return @queue.shift.last
      end
      @now = limit
      nil
    end

    def close; end
  end

  # Records when each line was written.
  class Output
    attr_reader :lines

    def initialize(feed)
      @feed = feed
      @lines = []
    end

    def write(line)
      @lines << [@feed.now, line]
    end

    def flush; end
  end

  # Two updates a second: 300 ms and 800 ms after it.
  def updates(range = -70..302)
    range.flat_map { |s| [300, 800].map { |ms| [(START + s) * 1000 + ms, (100_000 + s + ms / 1000.0).to_s] } }
  end

  def relay(feed)
    output = Output.new(feed)
    Relay.new(START, socket: feed, output: output, now: -> { feed.now }).run
    output.lines.map { |ms, line| [ms, JSON.parse(line)] }
  end

  def test_each_second_is_the_last_price_known_then
    feed = Feed.new(updates)
    lines = relay(feed)
    assert_equal [{ "op" => "subscribe", "args" => [{ "channel" => "index-tickers", "instId" => "BTC-USD" }] }], feed.sent
    spot, average = lines.map(&:last).partition { |r| r["channel"] == "price.crypto" }
    assert_equal ((START - 59)..(START + 300)).map { |s| s * 1000 }, spot.map { |r| r["timestamp"] }
    # The latest update at or before START is the one stamped 800 ms into the previous second.
    assert_equal "99999.8", spot[59]["value"]
    assert_equal [START * 1000, (START + 300) * 1000], average.map { |r| r["timestamp"] }
    assert_equal ["99970.3", "100270.3"], average.map { |r| r["value"] }
    assert(lines.all? { |ms, r| (ms - r["timestamp"]).between?(0, Relay::GRACE_MS) })
  end

  def test_an_update_after_the_second_is_never_used_for_it
    before = relay(Feed.new(updates)).map(&:last).find { |r| r["timestamp"] == START * 1000 }
    changed = updates.map { |ms, price| ms > START * 1000 ? [ms, "1.5"] : [ms, price] }
    assert_equal before, relay(Feed.new(changed)).map(&:last).find { |r| r["timestamp"] == START * 1000 }
  end

  def test_feed_problems_are_gaps
    quiet = updates.reject { |ms, _| ms.between?((START + 10) * 1000, (START + 16) * 1000) }
    error = assert_raises(Relay::Gap) { relay(Feed.new(quiet)) }
    assert_match(/no index price for second 1[45]/, error.message)
    assert_raises(Relay::Gap) { relay(Feed.new([])) }
    good = Feed.new([])
    ['{"event":"error","code":"60018"}', "not json", "[]", good.frame(START * 1000, "-1"), good.frame(START * 1000, "0"),
     good.frame(START * 1000, "1").sub("BTC-USD", "ETH-USD")].each do |message|
      feed = Feed.new(updates)
      feed.push(message)
      assert_raises(Relay::Gap, message) { relay(feed) }
    end
    assert_raises(Relay::Gap) { relay(Feed.new([[(START - 69) * 1000, "1"], [(START - 70) * 1000, "1"]])) }
  end

  def test_a_service_notice_is_not_a_gap
    feed = Feed.new(updates)
    feed.push('{"event":"notice","msg":"WebSocket port 8443 will be retired soon. Please migrate to port 443.","code":"64010","connId":"8d1f31b5"}')
    assert_equal relay(Feed.new(updates)), relay(feed)
  end

  def test_an_unexpected_frame_is_named_in_the_rejection
    feed = Feed.new(updates)
    feed.push('{"arg":{"channel":"other"}}')
    assert_includes assert_raises(Relay::Gap) { relay(feed) }.message, "other"
  end

  # The relay's own output, at the times it was written, through the collector and the replay.
  def test_relay_output_reaches_the_replay_with_the_official_outcome
    now = (START - 15) * 1000
    lines = relay(Feed.new(updates)).map { |ms, r| [ms, "#{JSON.generate(r)}\n"] }
    input = Object.new
    input.define_singleton_method(:wait_readable) do |seconds|
      now = [now, [now + (seconds * 1000).ceil, lines.first.first].min].max
      now >= lines.first.first
    end
    input.define_singleton_method(:read_nonblock) { |*, **| lines.shift.last }
    id = "0x#{'a' * 64}"
    cached = {}
    http = lambda do |url, _body|
      # The live CDN returns the first answer for a URL again for five minutes.
      closed = cached.key?(url) ? cached[url] : cached[url] = now >= (START + 300) * 1000
      JSON.generate(
        if url.include?("/slug/")
          # Prices rose, but the official result is Down.
          { "slug" => "btc-updown-5m-#{START}", "conditionId" => id, "active" => true, "closed" => closed,
            "endDate" => Time.at(START + 300).utc.iso8601, "resolutionSource" => Lab::QuantCollector::STREAM,
            "description" => 'It will resolve to "Up" if the 60-second TWAP at the end is greater than or equal to the TWAP at the beginning.',
            "resolutionStatus" => closed ? "resolved" : "active", "outcomes" => '["Up","Down"]', "outcomePrices" => '["0","1"]' }
        elsif url.end_with?("/books")
          %w[1 2].map { |t| { "market" => id, "asset_id" => t, "timestamp" => now.to_s, "asks" => [{ "price" => "0.4", "size" => "9" }] } }
        else
          { "mos" => 5, "fd" => { "r" => "0.05", "e" => 1 }, "t" => [{ "o" => "Up", "t" => "1" }, { "o" => "Down", "t" => "2" }] }
        end
      )
    end
    collector = Lab::QuantCollector.new(START, audit: StringIO.new, source: "okx-proxy", now: -> { now },
                                               wait: ->(s) { now += (s * 1000).ceil }, http: http,
                                               background: ->(url, body) { result = [http.call(url, body), now]; -> { result } })
    row = JSON.parse(JSON.generate(collector.capture(input)))
    assert_equal %w[okx-proxy down], row.values_at("source", "outcome")
    assert_equal 61, row["ticks"].size

    later = JSON.parse(File.readlines(File.expand_path("../examples/quant-synthetic.jsonl", __dir__)).last)
    report = Lab::QuantReplay.call([row, later.merge("source" => "okx-proxy", "outcome" => "down")], holdout_at: START + 300)
    assert_equal ["okx-proxy", 1], report.values_at("source", "proxy_mismatches")
    assert_equal "down", report["windows"].first["outcome"]
    mixed = assert_raises(ArgumentError) { Lab::QuantReplay.call([row, later], holdout_at: START + 300) }
    assert_equal "window 2: sources must not be mixed", mixed.message
    unknown = assert_raises(ArgumentError) { Lab::QuantReplay.call([row.merge("outcome" => nil), later], holdout_at: START + 300) }
    assert_equal "window 1: outcome must be up or down", unknown.message
  end

  # Runs one window with a stand-in collector process.
  def capture(script, feed: Feed.new(updates), before: nil)
    Dir.mktmpdir do |root|
      File.chmod(0o700, root)
      log = []
      command = [RbConfig.ruby, "--disable-gems", "-e", script]
      runner = Lab::QuantCapture.new(root, command: command, connect: -> { feed }, log: ->(line) { log << line },
                                           now: -> { feed.now / 1000.0 }, wait: ->(s) { feed.now += (s * 1000).ceil })
      feed.now = (START - 90) * 1000
      before&.call(root)
      failures = runner.run(1)
      folder = File.join(root, START.to_s)
      files = Dir.children(folder).to_h { |name| [name, File.read(File.join(folder, name))] }
      return [failures, log, files]
    end
  end

  def test_only_a_successful_matching_window_is_published
    failures, log, files = capture("STDIN.each_line {}; puts %({\"start\":\#{ARGV[0]}}); abort unless ARGV[2] == 'okx-proxy'")
    assert_equal [0, ["#{START} accepted"]], [failures, log]
    assert_equal "{\"start\":#{START}}\n", files["row.jsonl"]
    refute files.key?("rejected")

    failures, _log, files = capture("STDIN.each_line {}; puts '{\"start\":1}'")
    assert_equal 1, failures
    refute files.key?("row.jsonl")
    assert_equal "unexpected collector output\n", files["rejected"]
  end

  def test_the_collector_reason_is_kept_when_it_stops_first
    _failures, log, files = capture("warn 'collect-quant: market not active'; exit 5")
    assert_equal ["#{START} rejected: collect-quant: market not active"], log
    assert_equal "collect-quant: market not active\n", files["stderr.log"]
  end

  def test_a_lost_feed_lets_the_collector_record_its_rejection
    script = "STDIN.each_line {}; sleep 0.2; File.write(ARGV[1], 'relay disconnected'); exit 5"
    _failures, log, files = capture(script, feed: Feed.new(updates(-70..20)))
    assert_match(/rejected: no index price for second 2\d/, log.first)
    assert_equal "relay disconnected", files["audit.jsonl"]
  end

  def test_an_existing_window_is_left_alone
    failures, log, files = capture("exit 1", before: ->(root) { Dir.mkdir(File.join(root, START.to_s)) })
    assert_equal [1, ["#{START} exists"], {}], [failures, log, files]
  end

  def test_directory_must_be_private
    Dir.mktmpdir do |root|
      File.chmod(0o755, root)
      assert_raises(ArgumentError) { Lab::QuantCapture.new(root) }
    end
  end
end

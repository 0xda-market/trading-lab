# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "minitest/autorun"
require "stringio"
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
                "outcomes" => '["Down","Up"]', "outcomePrices" => '["0","1"]' }
    @events = [event(0, true)] + (187..247).map { |i| event(i, false) } + [event(300, true)]
    @age = 50
    @exponent = 1
    @collector = Collector.new(START, now: -> { @now }, wait: ->(s) { @now += (s * 1000).round },
                               audit: @audit, http: method(:request))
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
    @now = [limit, @events.first.first].min
    @now == @events.first.first
  end

  def read_nonblock(_size, exception:)
    @events.shift.last
  end

  def request(url, body)
    case url
    when "#{Collector::GAMMA}/markets/slug/btc-updown-5m-#{START}"
      @market.merge("closed" => @now >= BASE + 300_000, "umaResolutionStatus" => "resolved")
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
    assert_equal BASE + 247_750, row["execution"]["ms"]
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
end

# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/zero_x_da/trading_lab/traders"

# Runs against a real PostgreSQL named by TRADING_LAB_TEST_DATABASE_URL. It drops and rebuilds
# the trading_lab schema, so point it only at a disposable database.
class TradersTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  MIGRATIONS = Dir[File.expand_path("../db/migrate/*.sql", __dir__)].sort
  T0 = Time.utc(2026, 12, 9, 12)

  def setup
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
  end

  def dto(codes, venue: "okx")
    @store.with { |db| Lab::Traders.dto(db, venue: venue, codes: codes) }
  end

  def test_the_okx_profiles_become_traders_with_an_okx_identity_and_an_okx_fact
    @store.with do |db|
      db.exec("CREATE SCHEMA trading_lab")
      MIGRATIONS.reject { |path| File.basename(path) >= "021" }.each { |path| db.exec(File.read(path)) }
      db.exec_params("INSERT INTO trading_lab.trader_profiles (unique_code, nickname, avatar_url, seen_at) VALUES ($1, 'Sky', $2, $3)",
                     ["757CC8A7D7FAC010", "https://static.okx.com/a/b.png", T0.iso8601])
      db.exec(File.read(MIGRATIONS.find { |path| File.basename(path).start_with?("021") }))
      refute db.exec("SELECT to_regclass('trading_lab.trader_profiles') AS t").first["t"], "the OKX-only table is gone"
    end
    trader = dto(["757CC8A7D7FAC010"]).fetch("757CC8A7D7FAC010")
    assert_equal ["Sky", "https://static.okx.com/a/b.png", [{ "venue" => "okx", "code" => "757CC8A7D7FAC010" }]],
                 trader.values_at("name", "avatar", "identities")
  end

  def test_a_trader_is_one_entity_whatever_the_venue_and_the_newest_fact_names_it
    @store.migrate!
    @store.with do |db|
      id = Lab::Traders.remember(db, venue: "okx", code: "ABCDEF0123456789", source: "okx", name: "Old", avatar: nil, seen_at: T0)
      assert_equal id, Lab::Traders.identify(db, venue: "okx", code: "ABCDEF0123456789"), "named twice, created once"
      # Another venue knows the same trader: one more identity of the same entity, and its own fact.
      db.exec_params("INSERT INTO trading_lab.trader_identities (venue, external_code, trader_id) VALUES ('telegram', '@sky', $1)", [id])
      Lab::Traders.remember(db, venue: "telegram", code: "@sky", source: "telegram", name: "Sky", avatar: "https://cdn.example.org/sky.png", seen_at: T0 + 60)
      # An older fact from a source never replaces its newer one.
      Lab::Traders.remember(db, venue: "okx", code: "ABCDEF0123456789", source: "okx", name: "Older", avatar: nil, seen_at: T0 - 60)
    end
    by_okx = dto(["ABCDEF0123456789"]).fetch("ABCDEF0123456789")
    assert_equal by_okx, dto(["@sky"], venue: "telegram").fetch("@sky")
    assert_equal ["Sky", "https://cdn.example.org/sky.png"], by_okx.values_at("name", "avatar")
    assert_equal [%w[okx ABCDEF0123456789], %w[telegram @sky]], by_okx["identities"].map { |item| item.values_at("venue", "code") }
    assert_equal 1, @store.with { |db| db.exec("SELECT count(*) FROM trading_lab.traders").first["count"].to_i }
  end

  def test_a_code_nobody_has_named_still_gets_its_entity_and_bad_names_are_refused
    @store.migrate!
    trader = dto(["1234567890ABCDEF"]).fetch("1234567890ABCDEF")
    assert_equal [nil, nil], trader.values_at("name", "avatar")
    assert_equal trader["id"], dto(["1234567890ABCDEF"]).fetch("1234567890ABCDEF")["id"]
    @store.with do |db|
      assert_raises(ArgumentError) { Lab::Traders.identify(db, venue: "OKX", code: "x") }
      assert_raises(ArgumentError) { Lab::Traders.identify(db, venue: "okx", code: "") }
      assert_nil Lab::Traders.remember(db, venue: "okx", code: "x", source: "okx", name: " ", avatar: nil, seen_at: T0), "nothing said, nothing kept"
    end
  end
end

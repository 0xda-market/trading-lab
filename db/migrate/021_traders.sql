-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT
-- The lab's own trader: an entity tied to no venue. A trader is created the first time any source
-- names it; each venue that knows the trader adds an identity (the venue's own code for them), and
-- each source keeps what it last said of the trader (a name, a picture). OKX is one venue and one
-- source among any. Names and pictures change, so a source's newer fact replaces its older one;
-- they are not evidence. trader_profiles held the same facts for OKX only and moves here.
CREATE TABLE trading_lab.traders (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE trading_lab.trader_identities (
  venue text NOT NULL CHECK (venue ~ '^[a-z][a-z0-9_-]{1,31}$'),
  external_code text NOT NULL CHECK (char_length(external_code) BETWEEN 1 AND 64),
  trader_id bigint NOT NULL REFERENCES trading_lab.traders (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (venue, external_code)
);
CREATE INDEX trader_identities_by_trader ON trading_lab.trader_identities (trader_id);

CREATE TABLE trading_lab.trader_facts (
  trader_id bigint NOT NULL REFERENCES trading_lab.traders (id),
  source text NOT NULL CHECK (source ~ '^[a-z][a-z0-9_-]{1,31}$'),
  name text CHECK (name IS NULL OR char_length(name) BETWEEN 1 AND 64),
  avatar_url text CHECK (avatar_url IS NULL OR avatar_url ~ '^https://[A-Za-z0-9.-]{1,100}/[A-Za-z0-9/_.-]{1,200}$'),
  seen_at timestamptz NOT NULL,
  PRIMARY KEY (trader_id, source)
);

DO $$
DECLARE
  profile record;
  new_id bigint;
BEGIN
  FOR profile IN SELECT * FROM trading_lab.trader_profiles ORDER BY unique_code LOOP
    INSERT INTO trading_lab.traders DEFAULT VALUES RETURNING id INTO new_id;
    INSERT INTO trading_lab.trader_identities (venue, external_code, trader_id) VALUES ('okx', profile.unique_code, new_id);
    INSERT INTO trading_lab.trader_facts (trader_id, source, name, avatar_url, seen_at)
      VALUES (new_id, 'okx', profile.nickname, profile.avatar_url, profile.seen_at);
  END LOOP;
END $$;

DROP TABLE trading_lab.trader_profiles;

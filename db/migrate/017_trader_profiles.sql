-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- How OKX shows a lead trader: the nickname and the picture, as the latest leaderboard row gave them.
-- Unlike the screenings this is not evidence: a trader may rename or change the picture, so a row is
-- replaced by a newer one. A card names the trader from here; a trader never seen on a leaderboard has
-- no row and is shown by the short code, as before.
CREATE TABLE trading_lab.trader_profiles (
  unique_code text PRIMARY KEY CHECK (unique_code ~ '^([0-9A-Za-z]{16}|[0-9]{18})$'),
  nickname text CHECK (nickname IS NULL OR char_length(nickname) BETWEEN 1 AND 64),
  avatar_url text CHECK (avatar_url IS NULL OR avatar_url ~ '^https://static\.okx\.com/[A-Za-z0-9/_.-]{1,200}$'),
  seen_at timestamptz NOT NULL
);

-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT
-- The position's price at the moment its opening reached the owner: the mark the latest read of
-- the trader listed (mark_seen_at is that read), kept when the consumer acknowledges the opening as
-- sent. It lets the close show the way the price went: the trader's entry, what it was when the
-- owner heard of it, and the trader's exit. NULL for any other delivery, or when OKX hid the mark.
ALTER TABLE trading_lab.lead_watch_deliveries
  ADD COLUMN mark_price numeric CHECK (mark_price > 0),
  ADD COLUMN mark_seen_at timestamptz,
  ADD CHECK ((mark_price IS NULL) = (mark_seen_at IS NULL));

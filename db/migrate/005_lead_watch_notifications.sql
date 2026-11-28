-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- Who wants to hear about a lead trader. The owner is an opaque reference the caller derives
-- (an HMAC of its own user id); the lab never learns who it is. A subscription is a wish, not
-- evidence, so it is the one table here that is updated and deleted.
CREATE TABLE trading_lab.lead_watch_subscriptions (
  owner_ref text NOT NULL CHECK (owner_ref ~ '^[0-9a-f]{64}$'),
  unique_code text NOT NULL CHECK (unique_code ~ '^([0-9A-Za-z]{16}|[0-9]{18})$'),
  label text NOT NULL CHECK (char_length(label) BETWEEN 1 AND 64),
  created_at timestamptz NOT NULL,
  PRIMARY KEY (owner_ref, unique_code)
);

CREATE INDEX lead_watch_subscriptions_by_trader ON trading_lab.lead_watch_subscriptions (unique_code);

-- Outbox: one row per thing an owner should be told. `opened` is a fresh opening of a trader
-- the owner follows (written in the same transaction as the opening, only when it passed the
-- freshness policy); `loss_streak` and `suggestion` carry their facts in `payload`. Rows are
-- not a cursor: a consumer asks for what is undelivered, so a row that commits late is not
-- skipped. `dedupe_key` makes queueing the same thing twice for one owner a no-op.
CREATE TABLE trading_lab.lead_watch_notifications (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  kind text NOT NULL CHECK (kind IN ('opened', 'loss_streak', 'suggestion')),
  owner_ref text NOT NULL CHECK (owner_ref ~ '^[0-9a-f]{64}$'),
  unique_code text NOT NULL CHECK (unique_code ~ '^([0-9A-Za-z]{16}|[0-9]{18})$'),
  event_id bigint REFERENCES trading_lab.lead_position_events (id),
  dedupe_key text NOT NULL CHECK (char_length(dedupe_key) BETWEEN 1 AND 200),
  payload jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(payload) = 'object'),
  created_at timestamptz NOT NULL,
  UNIQUE (owner_ref, dedupe_key),
  CHECK ((kind = 'opened') = (event_id IS NOT NULL))
);

-- What the consumer did with a notification: sent it, or could not deliver it (the owner is
-- unknown to it or no longer allowed). At most one row per notification; a repeated
-- acknowledgement changes nothing.
CREATE TABLE trading_lab.lead_watch_deliveries (
  notification_id bigint PRIMARY KEY REFERENCES trading_lab.lead_watch_notifications (id),
  outcome text NOT NULL CHECK (outcome IN ('sent', 'undeliverable')),
  acknowledged_at timestamptz NOT NULL
);

CREATE TRIGGER lead_watch_notifications_append_only BEFORE UPDATE OR DELETE ON trading_lab.lead_watch_notifications
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();
CREATE TRIGGER lead_watch_deliveries_append_only BEFORE UPDATE OR DELETE ON trading_lab.lead_watch_deliveries
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();

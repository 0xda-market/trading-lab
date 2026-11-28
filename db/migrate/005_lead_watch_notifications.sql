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

-- Outbox: one row per opening an owner should be told about, written in the same transaction
-- as the opening itself and only when the opening passed the freshness policy. Rows are not a
-- cursor: a consumer asks for what is undelivered, so a row that commits late is not skipped.
CREATE TABLE trading_lab.lead_watch_notifications (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  event_id bigint NOT NULL REFERENCES trading_lab.lead_position_events (id),
  owner_ref text NOT NULL CHECK (owner_ref ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL,
  UNIQUE (event_id, owner_ref)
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

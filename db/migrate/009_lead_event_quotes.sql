-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- The OKX quote of a position's contract at the moment the lab learned of an opening or of a
-- disappearance: the price a person acting on that news could have had. It is what turns a lead
-- trader's record into a follower's record. fetched_at is the lab's clock when it read the quote,
-- right after the event was committed; exchange_updated_at is OKX's own time of the quote. A quote
-- that could not be had is kept with status 'unavailable' and no price, so a trade without a usable
-- quote is counted as unmeasured, never priced from somewhere else. Append-only evidence.
CREATE TABLE trading_lab.lead_event_quotes (
  event_id bigint PRIMARY KEY REFERENCES trading_lab.lead_position_events (id),
  instrument text NOT NULL,
  status text NOT NULL CHECK (status IN ('fresh', 'stale', 'unavailable')),
  reason text CHECK (char_length(reason) <= 40),
  last numeric CHECK (last > 0),
  bid numeric CHECK (bid > 0),
  ask numeric CHECK (ask > 0),
  exchange_updated_at timestamptz,
  fetched_at timestamptz NOT NULL,
  CHECK ((status = 'unavailable') = (last IS NULL)),
  CHECK (bid IS NULL OR ask IS NULL OR bid <= ask)
);

CREATE TRIGGER lead_event_quotes_append_only BEFORE UPDATE OR DELETE ON trading_lab.lead_event_quotes
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();

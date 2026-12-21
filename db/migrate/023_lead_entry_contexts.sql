-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- Forward-only market evidence. This does not replace the immediate event quote
-- or imply a fill at the opening. Source times stay inside each payload.
CREATE TABLE trading_lab.lead_entry_contexts (
  event_id bigint PRIMARY KEY REFERENCES trading_lab.lead_position_events (id),
  instrument text NOT NULL,
  collected_at timestamptz NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  quote jsonb NOT NULL CHECK (jsonb_typeof(quote) = 'object'),
  market_context jsonb NOT NULL CHECK (jsonb_typeof(market_context) = 'object')
);

CREATE INDEX lead_entry_context_candidates ON trading_lab.lead_position_events (observed_at, id)
  WHERE kind = 'opened' AND instrument LIKE '%-USDT-SWAP';

CREATE TRIGGER lead_entry_contexts_append_only BEFORE UPDATE OR DELETE ON trading_lab.lead_entry_contexts
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();

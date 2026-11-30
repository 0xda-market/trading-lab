-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- closed: a position that had disappeared was found, by its sub-position id, in OKX's public
-- closed history (public-subpositions-history). exchange_closed_at is OKX's close time, never the
-- lab's; close_price is OKX's average close price and NULL when OKX did not report one.
-- observed_at stays the lab's clock: when the lab confirmed the close.
ALTER TABLE trading_lab.lead_position_events DROP CONSTRAINT lead_position_events_kind_check;
ALTER TABLE trading_lab.lead_position_events ADD CONSTRAINT lead_position_events_kind_check
  CHECK (kind IN ('baseline', 'opened', 'seen', 'disappeared', 'updated', 'revealed', 'closed'));
ALTER TABLE trading_lab.lead_position_events ADD COLUMN exchange_closed_at timestamptz;
ALTER TABLE trading_lab.lead_position_events ADD COLUMN close_price numeric CHECK (close_price > 0);
ALTER TABLE trading_lab.lead_position_events ADD CONSTRAINT lead_position_events_close_only_on_closed
  CHECK ((kind = 'closed') = (exchange_closed_at IS NOT NULL) AND (close_price IS NULL OR kind = 'closed'));

-- A close_pending state ends one of two ways:
--   closed             the closed history lists it: OKX's close time and, if given, price
--   close_unconfirmed  the history did not list it within the waiting time; nothing is claimed
-- A position listed again later is open again, whatever it was.
ALTER TABLE trading_lab.lead_position_states DROP CONSTRAINT lead_position_states_status_check;
ALTER TABLE trading_lab.lead_position_states ADD CONSTRAINT lead_position_states_status_check
  CHECK (status IN ('open', 'close_pending', 'closed', 'close_unconfirmed'));
ALTER TABLE trading_lab.lead_position_states DROP CONSTRAINT lead_position_states_check;
ALTER TABLE trading_lab.lead_position_states ADD CONSTRAINT lead_position_states_disappeared_unless_open
  CHECK ((status = 'open') = (disappeared_at IS NULL));
ALTER TABLE trading_lab.lead_position_states ADD COLUMN exchange_closed_at timestamptz;
ALTER TABLE trading_lab.lead_position_states ADD COLUMN close_price numeric CHECK (close_price > 0);
ALTER TABLE trading_lab.lead_position_states ADD COLUMN close_confirmed_at timestamptz;
ALTER TABLE trading_lab.lead_position_states ADD CONSTRAINT lead_position_states_close_only_when_closed
  CHECK ((status = 'closed') = (close_confirmed_at IS NOT NULL) AND (status = 'closed') = (exchange_closed_at IS NOT NULL)
         AND (close_price IS NULL OR status = 'closed'));

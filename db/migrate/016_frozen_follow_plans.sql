-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT
-- The plan a person acted on, as it was when they said yes. Asking again shows the same plan instead of
-- one recomputed from a price that has moved since, so the card they keep pinned never changes its stop.
ALTER TABLE trading_lab.position_watches ADD COLUMN plan jsonb;

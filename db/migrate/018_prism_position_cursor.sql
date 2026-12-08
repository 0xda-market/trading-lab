-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT
CREATE TABLE trading_lab.prism_position_cursor (
  singleton boolean PRIMARY KEY CHECK (singleton),
  seq bigint NOT NULL CHECK (seq >= 0)
);
INSERT INTO trading_lab.prism_position_cursor VALUES (true, 0);

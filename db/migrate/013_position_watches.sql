-- A person's explicit consent to track one exchange position.
CREATE TABLE trading_lab.position_watches (
  owner_ref text NOT NULL CHECK (owner_ref ~ '^[0-9a-f]{64}$'),
  unique_code text NOT NULL,
  sub_position_id text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (owner_ref, unique_code, sub_position_id),
  FOREIGN KEY (unique_code, sub_position_id)
    REFERENCES trading_lab.lead_position_states (unique_code, sub_position_id)
);

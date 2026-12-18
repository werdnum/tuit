-- Per-user overrides for area defaults. When a user has no row for an area, the household
-- default in area_settings applies (false when that has no row either).
CREATE TABLE user_area_settings (
  user_id text NOT NULL,
  area text NOT NULL CHECK (area ~ '^[a-z0-9][a-z0-9_-]{0,39}$'),
  hidden_by_default boolean NOT NULL,
  updated_at timestamptz NOT NULL,
  updated_by_agent text,
  PRIMARY KEY (user_id, area)
);

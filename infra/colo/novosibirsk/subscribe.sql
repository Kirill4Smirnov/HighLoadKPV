\set ON_ERROR_STOP on
-- Run as the DR DB administrator, once, on a fresh isolated database.
-- The psql variable source_dsn is libpq conninfo with sslmode=verify-full,
-- sslrootcert and passfile paths readable by the local postgres service.
CREATE TABLE IF NOT EXISTS dr_heartbeat (
    id boolean PRIMARY KEY DEFAULT true CHECK (id),
    sent_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
-- control-db.sql inserts this bootstrap row. Leave the subscriber empty.
TRUNCATE fleet_clock;
CREATE SUBSCRIPTION cdn_from_cloud
    CONNECTION :'source_dsn'
    PUBLICATION cdn_dr WITH (copy_data = true);

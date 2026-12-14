\set ON_ERROR_STOP on
-- Run as the table owner on the cloud database after control-db.sql.
CREATE TABLE IF NOT EXISTS dr_heartbeat (
    id boolean PRIMARY KEY DEFAULT true CHECK (id),
    sent_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE PUBLICATION cdn_dr FOR TABLE
    domain_ownership, domain_configs, fleet, fleet_clock, commands, dr_heartbeat
    WITH (publish = 'insert, update, delete');
GRANT USAGE ON SCHEMA public TO cdn_replication;
GRANT SELECT ON domain_ownership, domain_configs, fleet, fleet_clock, commands, dr_heartbeat TO cdn_replication;

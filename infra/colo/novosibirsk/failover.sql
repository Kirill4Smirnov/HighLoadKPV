\set ON_ERROR_STOP on
-- Only after proving the primary service cannot write and recording the
-- subscriber lag. Run before enabling the DR control API.
ALTER SUBSCRIPTION cdn_from_cloud DISABLE;
ALTER SUBSCRIPTION cdn_from_cloud SET (slot_name = NONE);
BEGIN;
SELECT 1 FROM fleet_clock WHERE id FOR UPDATE;
UPDATE fleet_clock SET journal_id = gen_random_uuid() WHERE id;
COMMIT;

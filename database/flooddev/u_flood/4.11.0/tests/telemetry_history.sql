\set ON_ERROR_STOP on

-- Run only against an empty, disposable database as a user allowed to create roles.
BEGIN;
CREATE ROLE u_flood;
CREATE SCHEMA u_flood AUTHORIZATION u_flood;
CREATE TABLE u_flood.sls_telemetry_value_parent (
    telemetry_value_parent_id BIGINT PRIMARY KEY,
    rloi_id INTEGER NOT NULL,
    parameter TEXT NOT NULL,
    qualifier TEXT
);
CREATE TABLE u_flood.sls_telemetry_value (
    telemetry_value_parent_id BIGINT NOT NULL,
    value_timestamp TIMESTAMP WITH TIME ZONE NOT NULL,
    processed_value NUMERIC,
    error BOOLEAN NOT NULL
);
CREATE SEQUENCE u_flood.unrelated_id_seq;

\ir ../sls_telemetry_value_history.sql
\ir ../update_telemetry_history.sql

SET LOCAL enable_nestloop = off;
SET LOCAL enable_mergejoin = off;
SET LOCAL TIME ZONE 'UTC';

DO $test$
DECLARE
    cutoff TIMESTAMP WITH TIME ZONE := now() - INTERVAL '3 years';
    old_month TIMESTAMP := date_trunc('month', (cutoff AT TIME ZONE 'utc') - INTERVAL '2 months');
    boundary_month TIMESTAMP := date_trunc('month', cutoff AT TIME ZONE 'utc');
    partition_month TIMESTAMP;
    old_partition TEXT := 'sls_telemetry_value_history_' || to_char(old_month, 'YYYY_MM');
    boundary_partition TEXT := 'sls_telemetry_value_history_' || to_char(boundary_month, 'YYYY_MM');
    inserted BIGINT;
BEGIN
    FOREACH partition_month IN ARRAY ARRAY[old_month, boundary_month, boundary_month + INTERVAL '1 month'] LOOP
        EXECUTE format(
            'CREATE TABLE u_flood.%I PARTITION OF u_flood.sls_telemetry_value_history FOR VALUES FROM (%L) TO (%L)',
            'sls_telemetry_value_history_' || to_char(partition_month, 'YYYY_MM'),
            partition_month AT TIME ZONE 'utc',
            (partition_month + INTERVAL '1 month') AT TIME ZONE 'utc'
        );
    END LOOP;

    INSERT INTO u_flood.sls_telemetry_value_history
        (value_timestamp, rloi_id, processed_value, parameter, qualifier)
    VALUES (old_month AT TIME ZONE 'utc', 1, 1, 'Level', ''),
           (cutoff + INTERVAL '1 second', 2, 2, 'Level', '');

    IF boundary_month AT TIME ZONE 'utc' < cutoff THEN
        INSERT INTO u_flood.sls_telemetry_value_history
            (value_timestamp, rloi_id, processed_value, parameter, qualifier)
        VALUES (cutoff - INTERVAL '1 microsecond', 3, 3, 'Level', '');
    END IF;

    INSERT INTO u_flood.sls_telemetry_value_parent VALUES (1, 4, 'Level', NULL);
    INSERT INTO u_flood.sls_telemetry_value VALUES (1, now(), 4, false);

    SELECT u_flood.update_telemetry_history() INTO inserted;
    IF inserted <> 1 THEN
        RAISE EXCEPTION 'expected one live reading to be inserted, got %', inserted;
    END IF;
    IF to_regclass('u_flood.' || old_partition) IS NOT NULL THEN
        RAISE EXCEPTION 'expired partition was not dropped';
    END IF;
    IF to_regclass('u_flood.' || boundary_partition) IS NULL THEN
        RAISE EXCEPTION 'boundary partition was dropped';
    END IF;
    IF EXISTS (SELECT 1 FROM u_flood.sls_telemetry_value_history WHERE value_timestamp < cutoff) THEN
        RAISE EXCEPTION 'expired readings were not removed';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM u_flood.sls_telemetry_value_history WHERE rloi_id = 2)
        OR NOT EXISTS (SELECT 1 FROM u_flood.sls_telemetry_value_history WHERE rloi_id = 4) THEN
        RAISE EXCEPTION 'retained or newly inserted reading is missing';
    END IF;
    IF to_regclass('u_flood.unrelated_id_seq') IS NULL THEN
        RAISE EXCEPTION 'unrelated sequence was removed';
    END IF;

    SELECT u_flood.update_telemetry_history() INTO inserted;
    IF inserted <> 0 THEN
        RAISE EXCEPTION 'expected a repeated run to insert no readings, got %', inserted;
    END IF;
END
$test$;
ROLLBACK;

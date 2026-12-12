-- Migration 012: daily network-stats rollup
--
-- The network stats page (overview, contribution by source and by reading type,
-- storage summary, archive comparison) needs whole-history figures: devices
-- ever seen, countries and regions, readings received, how many are
-- archivable. Answering them from sensor_readings scans every row on every
-- request (about 1-2 s at 27M rows) and the cost grows every day.
--
-- stats_daily holds one row per day and (received_via, data_source,
-- reading_type, geo_country, geo_subdivision): the set of devices that
-- reported, the number of readings, how many of them are archivable, and the
-- newest timestamp. ClickHouse keeps it current on every insert into
-- sensor_readings, so the whole-history figures read a few thousand rows
-- whatever the length of history. Windowed figures (last hour, day, week)
-- already read a small slice of sensor_readings and still do.
--
-- Every write path inserts (storage broker, live transport from P2P, any
-- future archive import), so every reading reaches this table. Nothing
-- modifies sensor_readings rows in place (migration 010), so it cannot drift.
--
-- reading_count is readings received: the backfill counts stored rows once,
-- and afterwards every insert adds to it, so a re-sent duplicate counts twice.
-- The device sets are exact (uniqExact), so device counts match a full scan.
--
-- Local and derived: never archived, never replicated. Each station builds its
-- own from what it has received. It has no TTL: it is tiny (a few thousand
-- rows a day at most, not one per reading), so a station that expires old
-- readings still reports its full history.

CREATE TABLE IF NOT EXISTS wesense.stats_daily
(
    `day` Date,
    `received_via` LowCardinality(String),
    `data_source` LowCardinality(String),
    `reading_type` LowCardinality(String),
    `geo_country` LowCardinality(String),
    `geo_subdivision` LowCardinality(String),
    `devices` AggregateFunction(uniqExact, String),
    `data_source_name` AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
    `reading_count` SimpleAggregateFunction(sum, UInt64),
    `archivable_count` SimpleAggregateFunction(sum, UInt64),
    `latest_timestamp` SimpleAggregateFunction(max, DateTime64(3, 'UTC'))
)
ENGINE = AggregatingMergeTree
ORDER BY (day, received_via, data_source, reading_type, geo_country, geo_subdivision);

CREATE MATERIALIZED VIEW IF NOT EXISTS wesense.stats_daily_mv
TO wesense.stats_daily
AS SELECT
    toDate(timestamp) AS day,
    received_via,
    data_source,
    reading_type,
    geo_country,
    geo_subdivision,
    uniqExactState(device_id) AS devices,
    argMaxState(data_source_name, timestamp) AS data_source_name,
    count() AS reading_count,
    countIf(signature != '' AND geo_country != '' AND geo_subdivision != '') AS archivable_count,
    max(timestamp) AS latest_timestamp
FROM wesense.sensor_readings
GROUP BY day, received_via, data_source, reading_type, geo_country, geo_subdivision;

-- One-off backfill from existing readings, after the view exists so no insert is
-- missed. FINAL collapses rows that sensor_readings has not merged yet
-- (re-sent duplicates), so each stored row is counted once.
INSERT INTO wesense.stats_daily
SELECT
    toDate(timestamp) AS day,
    received_via,
    data_source,
    reading_type,
    geo_country,
    geo_subdivision,
    uniqExactState(device_id) AS devices,
    argMaxState(data_source_name, timestamp) AS data_source_name,
    count() AS reading_count,
    countIf(signature != '' AND geo_country != '' AND geo_subdivision != '') AS archivable_count,
    max(timestamp) AS latest_timestamp
FROM wesense.sensor_readings FINAL
GROUP BY day, received_via, data_source, reading_type, geo_country, geo_subdivision;

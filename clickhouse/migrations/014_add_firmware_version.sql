-- Migration 014: firmware version of each sensor
--
-- The version a board last reported, kept with its latest reading so the dashboard can show it.
-- Empty for sensors that report none. It fills as readings arrive.

ALTER TABLE wesense.sensor_latest
    ADD COLUMN IF NOT EXISTS firmware_version AggregateFunction(argMax, Nullable(String), DateTime64(3, 'UTC'));

-- The same view as migration 013, carrying the firmware version.
ALTER TABLE wesense.sensor_latest_mv MODIFY QUERY
SELECT
    device_id,
    reading_type,
    max(timestamp) AS latest_timestamp,
    count() AS reading_count,
    argMaxState(value, timestamp) AS value,
    argMaxState(reading_type_name, timestamp) AS reading_type_name,
    argMaxState(unit, timestamp) AS unit,
    argMaxState(latitude, timestamp) AS latitude,
    argMaxState(longitude, timestamp) AS longitude,
    argMaxState(geo_country, timestamp) AS geo_country,
    argMaxState(geo_subdivision, timestamp) AS geo_subdivision,
    argMaxState(node_name, timestamp) AS node_name,
    argMaxState(board_model, timestamp) AS board_model,
    argMaxState(data_source, timestamp) AS data_source,
    argMaxState(data_source_name, timestamp) AS data_source_name,
    argMaxState(sensor_model, timestamp) AS sensor_model,
    argMaxState(deployment_location, timestamp) AS deployment_location,
    argMaxState(node_info, timestamp) AS node_info,
    argMaxState(node_info_url, timestamp) AS node_info_url,
    argMaxState((lora_spreading_factor, lora_rssi, lora_snr), timestamp) AS lora_radio,
    argMaxState(firmware_version, timestamp) AS firmware_version
FROM wesense.sensor_readings
GROUP BY device_id, reading_type;

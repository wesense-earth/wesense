-- Migration 013: LoRaWAN speed and signal
--
-- What The Things Network measured of an uplink: the spreading factor, and the
-- strength and signal-to-noise ratio at the gateway that heard it best. Empty
-- for every other kind of reading. Not part of the signed reading.

ALTER TABLE wesense.sensor_readings
    ADD COLUMN IF NOT EXISTS lora_spreading_factor Nullable(UInt8),
    ADD COLUMN IF NOT EXISTS lora_rssi Nullable(Int16),
    ADD COLUMN IF NOT EXISTS lora_snr Nullable(Float32);

ALTER TABLE wesense.sensor_latest
    ADD COLUMN IF NOT EXISTS lora_spreading_factor AggregateFunction(argMax, Nullable(UInt8), DateTime64(3, 'UTC')),
    ADD COLUMN IF NOT EXISTS lora_rssi AggregateFunction(argMax, Nullable(Int16), DateTime64(3, 'UTC')),
    ADD COLUMN IF NOT EXISTS lora_snr AggregateFunction(argMax, Nullable(Float32), DateTime64(3, 'UTC'));

-- The same view as migration 011, carrying the three new columns.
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
    argMaxState(lora_spreading_factor, timestamp) AS lora_spreading_factor,
    argMaxState(lora_rssi, timestamp) AS lora_rssi,
    argMaxState(lora_snr, timestamp) AS lora_snr
FROM wesense.sensor_readings
GROUP BY device_id, reading_type;

CREATE OR REPLACE VIEW VW_DEVICE_READINGS AS
SELECT
    Device_reading_id,
    installation_id,
    reading_date,
    reading_value
FROM FCT_DEVICE_READINGS

UNION ALL

SELECT
    Device_reading_id,
    installation_id,
    reading_date,
    reading_value
FROM FCT_DEVICE_READINGS_ARCHIVE;
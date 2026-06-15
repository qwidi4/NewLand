CREATE OR REPLACE FUNCTION FN_GET_MONTHLY_DEVICE_REPORT(
    p_location_id INT,
    p_report_month DATE
)
RETURNS TABLE (
    device_serial_number VARCHAR(100),
    device_type VARCHAR(100),
    start_reading NUMERIC(12,3),
    end_reading NUMERIC(12,3),
    consumption NUMERIC(12,3),
    default_value NUMERIC(12,3),
    location_address Varchar
) AS $$
DECLARE
    v_month_start DATE := date_trunc('month', p_report_month)::DATE;
    v_month_end DATE := (date_trunc('month', p_report_month) + INTERVAL '1 month' - INTERVAL '1 day')::DATE;
BEGIN
    RETURN QUERY
    WITH CTE_ACTIVE_INST AS (
        SELECT 
            di.Device_installation_id,
            d.Device_Serial_Number,
            dt.Device_Type,
            di.Initial_value,
            (l.City || ', ' || l.Street || ', ' || l.house_number || COALESCE(', ' || l.flat_number, ''))::Varchar AS full_address,
            date_trunc('month', di.Start_date)::DATE AS month_install,
            GREATEST(di.Start_date, v_month_start) - INTERVAL '1 day' AS search_start,
            LEAST(COALESCE(di.End_date, '2100-12-31'::DATE), v_month_end) AS search_end
        FROM T_DEVICE_INSTALLATION di
        JOIN T_DIM_METERING_DEVICE d ON di.Device_id = d.Device_id
        JOIN T_DIM_METERING_DEVICE_TYPE dt ON di.Device_Type_id = dt.Device_Type_id
        JOIN T_DIM_LOCATION l ON di.location_id = l.location_id
        WHERE di.location_id = p_location_id
          AND di.Start_date <= v_month_end
          AND (di.End_date IS NULL OR di.End_date >= v_month_start)
    )
    , CTE_PREDATA AS (
        SELECT 
            ai.Device_installation_id,
            CASE
                WHEN month_install = v_month_start
                    THEN Initial_value
                ELSE COALESCE(
                    (SELECT r.reading_value FROM VW_DEVICE_READINGS r
                      WHERE r.installation_id = ai.Device_installation_id
                            AND r.reading_date >= ai.search_start
                      ORDER BY r.reading_date LIMIT 1),
                    ai.Initial_value
                )
            END AS first_reading,
            COALESCE(
                (SELECT r.reading_value FROM VW_DEVICE_READINGS r 
                 WHERE r.installation_id = ai.Device_installation_id AND r.reading_date <= ai.search_end
                 ORDER BY r.reading_date DESC LIMIT 1),
                ai.Initial_value
            ) AS last_reading
        FROM CTE_ACTIVE_INST ai
    )
    SELECT 
        ai.Device_Serial_Number,
        ai.Device_Type,
        pr.first_reading AS start_reading,
        pr.last_reading AS end_reading,
        (pr.last_reading - pr.first_reading) AS consumption,
        ai.Initial_value AS default_value,
        ai.full_address
    FROM CTE_ACTIVE_INST ai
    JOIN CTE_PREDATA pr ON ai.Device_installation_id = pr.Device_installation_id;
END;
$$ LANGUAGE plpgsql;
CREATE OR REPLACE PROCEDURE SP_GENERATE_METER_READINGS(
    p_start_date DATE,
    p_days INTEGER
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_installation RECORD;
    v_current_value NUMERIC(12,3);
    v_reading_date DATE;
    v_increment NUMERIC(12,3);
BEGIN

    FOR v_installation IN
        SELECT
            Device_installation_id,
            GREATEST(Initial_value, MAX(reading_value)) AS Initial_value
        FROM T_DEVICE_INSTALLATION t
        LEFT JOIN FCT_DEVICE_READINGS f ON t.Device_installation_id = f.installation_id
        WHERE End_date IS NULL
        GROUP BY Device_installation_id
    LOOP

        v_current_value := v_installation.Initial_value;

        FOR i IN 0 .. p_days - 1
        LOOP

            v_reading_date := p_start_date + i;

            -- суточное потребление от 0.1 до 10.0
            v_increment :=
                ROUND((0.1 + random() * 9.9)::numeric, 3);

            v_current_value :=
                ROUND(v_current_value + v_increment, 3);

            INSERT INTO FCT_DEVICE_READINGS (
                installation_id,
                reading_date,
                reading_value
            )
            VALUES (
                v_installation.Device_installation_id,
                v_reading_date,
                v_current_value
            );

        END LOOP;

    END LOOP;

END;
$$;

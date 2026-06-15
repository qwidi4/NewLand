CREATE OR REPLACE PROCEDURE SP_UPDATE_DEVICE_READING_ARCHIVE(
    IN p_months_ahead integer,
    INOUT p_last_partition date DEFAULT NULL
)
LANGUAGE plpgsql
AS
$$
DECLARE
    v_last_to_date date;
    v_from_date    date;
    v_to_date      date;
    v_table_name   text;
    v_cutoff_date  date;

    r record;
BEGIN

    SELECT MAX(
             regexp_replace(
                 pg_get_expr(c.relpartbound, c.oid),
                 '^.*TO \(''([^'']+)''\).*$',
                 '\1'
             )::date
           )
    INTO v_last_to_date
    FROM pg_class c
    JOIN pg_inherits i
        ON i.inhrelid = c.oid
    JOIN pg_class p
        ON p.oid = i.inhparent
    WHERE p.relname = 'fct_device_readings';

    IF v_last_to_date IS NULL THEN
        RAISE EXCEPTION
            'Не найдены партиции таблицы FCT_DEVICE_READINGS';
    END IF;

    v_from_date := v_last_to_date;

    FOR i IN 1 .. p_months_ahead LOOP

        v_to_date := (v_from_date + interval '1 month')::date;

        v_table_name :=
            format(
                'fct_device_readings_%s',
                to_char(v_from_date, 'YYYY_MM')
            );

        EXECUTE format(
            'CREATE TABLE IF NOT EXISTS %I
             PARTITION OF FCT_DEVICE_READINGS
             FOR VALUES FROM (%L) TO (%L)',
            v_table_name,
            v_from_date,
            v_to_date
        );

        v_from_date := v_to_date;

    END LOOP;

    p_last_partition :=
        (v_from_date - interval '1 month')::date;

    v_cutoff_date :=
        date_trunc('month', current_date - interval '3 years')::date;

    FOR r IN
        SELECT
            child.relname AS partition_name,
            regexp_replace(
                pg_get_expr(child.relpartbound, child.oid),
                '^.*FROM \(''([^'']+)''\).*TO \(''([^'']+)''\).*$',
                '\1'
            )::date AS partition_start,
            regexp_replace(
                pg_get_expr(child.relpartbound, child.oid),
                '^.*FROM \(''([^'']+)''\).*TO \(''([^'']+)''\).*$',
                '\2'
            )::date AS partition_end
        FROM pg_inherits inh
        JOIN pg_class parent
             ON parent.oid = inh.inhparent
        JOIN pg_class child
             ON child.oid = inh.inhrelid
        WHERE parent.relname = 'fct_device_readings'
    LOOP

        IF r.partition_end <= v_cutoff_date THEN

            EXECUTE format(
                'ALTER TABLE FCT_DEVICE_READINGS
                 DETACH PARTITION %I',
                r.partition_name
            );

            EXECUTE format(
                'ALTER TABLE FCT_DEVICE_READINGS_ARCHIVE
                 ATTACH PARTITION %I
                 FOR VALUES FROM (%L) TO (%L)',
                r.partition_name,
                r.partition_start,
                r.partition_end
            );

        END IF;

    END LOOP;

END;
$$;
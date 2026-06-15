--
-- PostgreSQL database dump
--

\restrict 1grEfIb0Acoal6IZ4pxSg9JI17c8XYYKtU8N0o7B4AA6EatB05mrW82G9g7XkJJ

-- Dumped from database version 18.4
-- Dumped by pg_dump version 18.4

-- Started on 2026-06-15 07:50:23

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- TOC entry 7 (class 2615 OID 17793)
-- Name: archive; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA archive;


ALTER SCHEMA archive OWNER TO postgres;

--
-- TOC entry 2 (class 3079 OID 16515)
-- Name: btree_gist; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA public;


--
-- TOC entry 5362 (class 0 OID 0)
-- Dependencies: 2
-- Name: EXTENSION btree_gist; Type: COMMENT; Schema: -; Owner: 
--

COMMENT ON EXTENSION btree_gist IS 'support for indexing common datatypes in GiST';


--
-- TOC entry 417 (class 1255 OID 17384)
-- Name: fn_get_monthly_device_report(integer, date); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.fn_get_monthly_device_report(p_location_id integer, p_report_month date) RETURNS TABLE(device_serial_number character varying, device_type character varying, start_reading numeric, end_reading numeric, consumption numeric, default_value numeric, location_address character varying)
    LANGUAGE plpgsql
    AS $$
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
$$;


ALTER FUNCTION public.fn_get_monthly_device_report(p_location_id integer, p_report_month date) OWNER TO postgres;

--
-- TOC entry 391 (class 1255 OID 17433)
-- Name: sp_generate_meter_readings(date, integer); Type: PROCEDURE; Schema: public; Owner: postgres
--

CREATE PROCEDURE public.sp_generate_meter_readings(IN p_start_date date, IN p_days integer)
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
		LEFT JOIN VW_DEVICE_READINGS f ON t.Device_installation_id = f.installation_id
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


ALTER PROCEDURE public.sp_generate_meter_readings(IN p_start_date date, IN p_days integer) OWNER TO postgres;

--
-- TOC entry 347 (class 1255 OID 17346)
-- Name: sp_register_device_installation(integer, integer, integer); Type: PROCEDURE; Schema: public; Owner: postgres
--

CREATE PROCEDURE public.sp_register_device_installation(IN p_device_id integer, IN p_location_id integer, IN p_device_type_id integer)
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_current_inst RECORD;
    v_location_occupied_id INT;

    v_last_reading NUMERIC(12,3);
    v_last_reading_date DATE;

    v_calculated_initial_value NUMERIC(12,3);
    v_new_start_date DATE;
BEGIN

    -- Проверяем, не занята ли локация другим активным счетчиком того же типа
    SELECT Device_installation_id
    INTO v_location_occupied_id
    FROM T_DEVICE_INSTALLATION
    WHERE location_id = p_location_id
      AND Device_Type_id = p_device_type_id
      AND End_date IS NULL
      AND Device_id <> p_device_id;

    IF v_location_occupied_id IS NOT NULL THEN
        RAISE EXCEPTION
            'Error: This location already has an active device of the same type';
    END IF;

    -- Ищем текущую активную установку данного счетчика
    SELECT *
    INTO v_current_inst
    FROM T_DEVICE_INSTALLATION
    WHERE Device_id = p_device_id
      AND End_date IS NULL;

    -- Новый счетчик
    IF v_current_inst.Device_installation_id IS NULL THEN

        INSERT INTO T_DEVICE_INSTALLATION
        (
            Device_id,
            location_id,
            Device_Type_id,
            Initial_value,
            Start_date,
            End_date
        )
        VALUES
        (
            p_device_id,
            p_location_id,
            p_device_type_id,
            0.000,
            (SELECT COALESCE(MAX(End_date) + 1, CURRENT_DATE) 
												FROM T_DEVICE_INSTALLATION
											    WHERE location_id = p_location_id
											      AND Device_Type_id = p_device_type_id
											      AND End_date IS NOT NULL
												  ),
            NULL
        );

        RAISE NOTICE 'New device successfully installed';
        RETURN;
    END IF;

    -- Уже установлен там же и того же типа
    IF v_current_inst.location_id = p_location_id
       AND v_current_inst.Device_Type_id = p_device_type_id THEN

        RAISE NOTICE 'The device is already installed in the specified location';
        RETURN;
    END IF;

    -- Получаем последнее показание и дату последнего показания
    SELECT
        reading_value,
        reading_date
    INTO
        v_last_reading,
        v_last_reading_date
    FROM VW_DEVICE_READINGS
    WHERE installation_id = v_current_inst.Device_installation_id
    ORDER BY reading_date DESC,
             Device_reading_id DESC
    LIMIT 1;

    -- Если показаний нет
    IF v_last_reading_date IS NULL THEN

    v_calculated_initial_value :=
        v_current_inst.Initial_value;

    SELECT COALESCE(
               MAX(End_date) + 1,
               CURRENT_DATE
           )
    INTO v_new_start_date
    FROM T_DEVICE_INSTALLATION
    WHERE location_id = p_location_id
      AND Device_Type_id = p_device_type_id
      AND End_date IS NOT NULL;

	ELSE
	
	    v_calculated_initial_value :=
	        v_last_reading;
	
	    v_new_start_date :=
	        v_last_reading_date + 1;
	
	END IF;

    -- Закрываем предыдущую установку
    UPDATE T_DEVICE_INSTALLATION
    SET End_date =
        CASE
            WHEN v_last_reading_date IS NOT NULL
            THEN v_last_reading_date
            ELSE CURRENT_DATE - 1
        END
    WHERE Device_installation_id =
          v_current_inst.Device_installation_id;

    -- Создаем новую установку
    INSERT INTO T_DEVICE_INSTALLATION
    (
        Device_id,
        location_id,
        Device_Type_id,
        Initial_value,
        Start_date,
        End_date
    )
    VALUES
    (
        p_device_id,
        p_location_id,
        p_device_type_id,
        v_calculated_initial_value,
        v_new_start_date,
        NULL
    );

    RAISE NOTICE
        'Device successfully transferred. New installation starts from %',
        v_new_start_date;

END;
$$;


ALTER PROCEDURE public.sp_register_device_installation(IN p_device_id integer, IN p_location_id integer, IN p_device_type_id integer) OWNER TO postgres;

--
-- TOC entry 274 (class 1255 OID 17942)
-- Name: sp_update_device_reading_archive(integer, date); Type: PROCEDURE; Schema: public; Owner: postgres
--

CREATE PROCEDURE public.sp_update_device_reading_archive(IN p_months_ahead integer, INOUT p_last_partition date DEFAULT NULL::date)
    LANGUAGE plpgsql
    AS $_$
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
$_$;


ALTER PROCEDURE public.sp_update_device_reading_archive(IN p_months_ahead integer, INOUT p_last_partition date) OWNER TO postgres;

--
-- TOC entry 226 (class 1259 OID 17271)
-- Name: seq_device_reading_id; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.seq_device_reading_id
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.seq_device_reading_id OWNER TO postgres;

SET default_tablespace = '';

--
-- TOC entry 231 (class 1259 OID 19218)
-- Name: fct_device_readings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass),
    installation_id integer NOT NULL,
    reading_date date NOT NULL,
    reading_value numeric(12,3) NOT NULL
)
PARTITION BY RANGE (reading_date);


ALTER TABLE public.fct_device_readings OWNER TO postgres;

--
-- TOC entry 232 (class 1259 OID 19233)
-- Name: fct_device_readings_archive; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_archive (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass),
    installation_id integer CONSTRAINT fct_device_readings_installation_id_not_null NOT NULL,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
)
PARTITION BY RANGE (reading_date);


ALTER TABLE public.fct_device_readings_archive OWNER TO postgres;

SET default_table_access_method = heap;

--
-- TOC entry 233 (class 1259 OID 19243)
-- Name: fct_device_readings_2026_01; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_01 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass),
    installation_id integer CONSTRAINT fct_device_readings_installation_id_not_null NOT NULL,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_01 OWNER TO postgres;

--
-- TOC entry 236 (class 1259 OID 19322)
-- Name: fct_device_readings_2026_02; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_02 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass),
    installation_id integer CONSTRAINT fct_device_readings_installation_id_not_null NOT NULL,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_02 OWNER TO postgres;

--
-- TOC entry 237 (class 1259 OID 19335)
-- Name: fct_device_readings_2026_03; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_03 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass),
    installation_id integer CONSTRAINT fct_device_readings_installation_id_not_null NOT NULL,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_03 OWNER TO postgres;

--
-- TOC entry 234 (class 1259 OID 19296)
-- Name: fct_device_readings_2026_04; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_04 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass),
    installation_id integer CONSTRAINT fct_device_readings_installation_id_not_null NOT NULL,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_04 OWNER TO postgres;

--
-- TOC entry 235 (class 1259 OID 19309)
-- Name: fct_device_readings_2026_05; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_05 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass),
    installation_id integer CONSTRAINT fct_device_readings_installation_id_not_null NOT NULL,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_05 OWNER TO postgres;

--
-- TOC entry 238 (class 1259 OID 19348)
-- Name: fct_device_readings_2026_06; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_06 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass),
    installation_id integer CONSTRAINT fct_device_readings_installation_id_not_null NOT NULL,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_06 OWNER TO postgres;

--
-- TOC entry 239 (class 1259 OID 19365)
-- Name: fct_device_readings_2026_07; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_07 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass),
    installation_id integer CONSTRAINT fct_device_readings_installation_id_not_null NOT NULL,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_07 OWNER TO postgres;

--
-- TOC entry 228 (class 1259 OID 17461)
-- Name: t_dim_metering_device; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.t_dim_metering_device (
    device_id integer NOT NULL,
    device_serial_number character varying NOT NULL
);


ALTER TABLE public.t_dim_metering_device OWNER TO postgres;

--
-- TOC entry 227 (class 1259 OID 17460)
-- Name: seq_device_id; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.seq_device_id
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.seq_device_id OWNER TO postgres;

--
-- TOC entry 5363 (class 0 OID 0)
-- Dependencies: 227
-- Name: seq_device_id; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.seq_device_id OWNED BY public.t_dim_metering_device.device_id;


--
-- TOC entry 225 (class 1259 OID 16503)
-- Name: seq_device_installation_id; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.seq_device_installation_id
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.seq_device_installation_id OWNER TO postgres;

--
-- TOC entry 224 (class 1259 OID 16493)
-- Name: t_dim_metering_device_type; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.t_dim_metering_device_type (
    device_type_id integer NOT NULL,
    device_type character varying NOT NULL
);


ALTER TABLE public.t_dim_metering_device_type OWNER TO postgres;

--
-- TOC entry 223 (class 1259 OID 16492)
-- Name: seq_device_type_id; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.seq_device_type_id
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.seq_device_type_id OWNER TO postgres;

--
-- TOC entry 5364 (class 0 OID 0)
-- Dependencies: 223
-- Name: seq_device_type_id; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.seq_device_type_id OWNED BY public.t_dim_metering_device_type.device_type_id;


--
-- TOC entry 222 (class 1259 OID 16468)
-- Name: t_dim_location; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.t_dim_location (
    location_id integer NOT NULL,
    city character varying NOT NULL,
    street character varying NOT NULL,
    house_number character varying NOT NULL,
    flat_number integer
);


ALTER TABLE public.t_dim_location OWNER TO postgres;

--
-- TOC entry 221 (class 1259 OID 16467)
-- Name: seq_location_id; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.seq_location_id
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.seq_location_id OWNER TO postgres;

--
-- TOC entry 5365 (class 0 OID 0)
-- Dependencies: 221
-- Name: seq_location_id; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.seq_location_id OWNED BY public.t_dim_location.location_id;


--
-- TOC entry 229 (class 1259 OID 17473)
-- Name: t_device_installation; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.t_device_installation (
    device_installation_id integer DEFAULT nextval('public.seq_device_installation_id'::regclass) NOT NULL,
    device_id integer,
    location_id integer,
    device_type_id integer,
    initial_value numeric(12,3) DEFAULT 0.000 NOT NULL,
    start_date date NOT NULL,
    end_date date,
    CONSTRAINT chk_dates CHECK (((end_date IS NULL) OR (end_date >= start_date)))
);


ALTER TABLE public.t_device_installation OWNER TO postgres;

--
-- TOC entry 230 (class 1259 OID 17749)
-- Name: v_new_start_date; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.v_new_start_date (
    "coalesce" date
);


ALTER TABLE public.v_new_start_date OWNER TO postgres;

--
-- TOC entry 240 (class 1259 OID 19378)
-- Name: vw_device_readings; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.vw_device_readings AS
 SELECT fct_device_readings.device_reading_id,
    fct_device_readings.installation_id,
    fct_device_readings.reading_date,
    fct_device_readings.reading_value
   FROM public.fct_device_readings
UNION ALL
 SELECT fct_device_readings_archive.device_reading_id,
    fct_device_readings_archive.installation_id,
    fct_device_readings_archive.reading_date,
    fct_device_readings_archive.reading_value
   FROM public.fct_device_readings_archive;


ALTER VIEW public.vw_device_readings OWNER TO postgres;

--
-- TOC entry 5109 (class 0 OID 0)
-- Name: fct_device_readings_2026_01; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_archive ATTACH PARTITION public.fct_device_readings_2026_01 FOR VALUES FROM ('2026-01-01') TO ('2026-02-01');


--
-- TOC entry 5112 (class 0 OID 0)
-- Name: fct_device_readings_2026_02; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_archive ATTACH PARTITION public.fct_device_readings_2026_02 FOR VALUES FROM ('2026-02-01') TO ('2026-03-01');


--
-- TOC entry 5113 (class 0 OID 0)
-- Name: fct_device_readings_2026_03; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_03 FOR VALUES FROM ('2026-03-01') TO ('2026-04-01');


--
-- TOC entry 5110 (class 0 OID 0)
-- Name: fct_device_readings_2026_04; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_04 FOR VALUES FROM ('2026-04-01') TO ('2026-05-01');


--
-- TOC entry 5111 (class 0 OID 0)
-- Name: fct_device_readings_2026_05; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_05 FOR VALUES FROM ('2026-05-01') TO ('2026-06-01');


--
-- TOC entry 5114 (class 0 OID 0)
-- Name: fct_device_readings_2026_06; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_06 FOR VALUES FROM ('2026-06-01') TO ('2026-07-01');


--
-- TOC entry 5115 (class 0 OID 0)
-- Name: fct_device_readings_2026_07; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_07 FOR VALUES FROM ('2026-07-01') TO ('2026-08-01');


--
-- TOC entry 5116 (class 2604 OID 16471)
-- Name: t_dim_location location_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_location ALTER COLUMN location_id SET DEFAULT nextval('public.seq_location_id'::regclass);


--
-- TOC entry 5118 (class 2604 OID 17464)
-- Name: t_dim_metering_device device_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device ALTER COLUMN device_id SET DEFAULT nextval('public.seq_device_id'::regclass);


--
-- TOC entry 5117 (class 2604 OID 16496)
-- Name: t_dim_metering_device_type device_type_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device_type ALTER COLUMN device_type_id SET DEFAULT nextval('public.seq_device_type_id'::regclass);


--
-- TOC entry 5350 (class 0 OID 19243)
-- Dependencies: 233
-- Data for Name: fct_device_readings_2026_01; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_01 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
10932	175	2026-01-01	8.377
10933	175	2026-01-02	15.483
10934	175	2026-01-03	23.313
10935	175	2026-01-04	31.610
10936	175	2026-01-05	33.585
10937	175	2026-01-06	35.265
10938	175	2026-01-07	38.171
10939	175	2026-01-08	44.619
10940	175	2026-01-09	51.210
10941	175	2026-01-10	51.977
10942	175	2026-01-11	54.394
10943	175	2026-01-12	63.382
10944	175	2026-01-13	68.937
10945	175	2026-01-14	72.685
10946	175	2026-01-15	80.713
10947	175	2026-01-16	90.153
10948	175	2026-01-17	96.548
10949	175	2026-01-18	104.128
10950	175	2026-01-19	108.257
10951	175	2026-01-20	111.589
10952	175	2026-01-21	119.571
10953	175	2026-01-22	124.801
10954	175	2026-01-23	125.000
10955	175	2026-01-24	131.023
10956	175	2026-01-25	134.653
10957	175	2026-01-26	137.008
10958	175	2026-01-27	141.042
10959	175	2026-01-28	145.052
10960	175	2026-01-29	148.528
10961	175	2026-01-30	152.676
10962	175	2026-01-31	153.702
11052	179	2026-01-01	7.576
11053	179	2026-01-02	13.806
11054	179	2026-01-03	22.925
11055	179	2026-01-04	29.771
11056	179	2026-01-05	32.500
11057	179	2026-01-06	39.192
11058	179	2026-01-07	43.719
11059	179	2026-01-08	47.823
11060	179	2026-01-09	53.224
11061	179	2026-01-10	57.046
11062	179	2026-01-11	67.021
11063	179	2026-01-12	76.358
11064	179	2026-01-13	79.277
11065	179	2026-01-14	88.334
11066	179	2026-01-15	88.908
11067	179	2026-01-16	96.049
11068	179	2026-01-17	101.148
11069	179	2026-01-18	105.507
11070	179	2026-01-19	110.927
11071	179	2026-01-20	120.676
11072	179	2026-01-21	127.788
11073	179	2026-01-22	132.278
11074	179	2026-01-23	139.994
11075	179	2026-01-24	148.681
11076	179	2026-01-25	149.039
11077	179	2026-01-26	154.635
11078	179	2026-01-27	155.826
11079	179	2026-01-28	164.003
11080	179	2026-01-29	167.323
11081	179	2026-01-30	169.508
11082	179	2026-01-31	172.342
11172	172	2026-01-01	0.848
11173	172	2026-01-02	3.477
11174	172	2026-01-03	12.238
11175	172	2026-01-04	19.166
11176	172	2026-01-05	24.373
11177	172	2026-01-06	28.789
11178	172	2026-01-07	30.670
11179	172	2026-01-08	38.967
11180	172	2026-01-09	47.522
11181	172	2026-01-10	56.079
11182	172	2026-01-11	62.618
11183	172	2026-01-12	69.134
11184	172	2026-01-13	70.504
11185	172	2026-01-14	73.851
11186	172	2026-01-15	78.461
11187	172	2026-01-16	86.666
11188	172	2026-01-17	87.870
11189	172	2026-01-18	94.750
11190	172	2026-01-19	98.313
11191	172	2026-01-20	106.100
11192	172	2026-01-21	115.373
11193	172	2026-01-22	122.092
11194	172	2026-01-23	130.506
11195	172	2026-01-24	136.062
11196	172	2026-01-25	145.618
11197	172	2026-01-26	155.172
11198	172	2026-01-27	155.610
11199	172	2026-01-28	156.215
11200	172	2026-01-29	157.327
11201	172	2026-01-30	162.714
11202	172	2026-01-31	168.575
11292	167	2026-01-01	4.445
11293	167	2026-01-02	5.330
11294	167	2026-01-03	10.941
11295	167	2026-01-04	15.403
11296	167	2026-01-05	21.496
11297	167	2026-01-06	27.617
11298	167	2026-01-07	28.395
11299	167	2026-01-08	34.109
11300	167	2026-01-09	37.861
11301	167	2026-01-10	47.121
11302	167	2026-01-11	49.373
11303	167	2026-01-12	57.901
11304	167	2026-01-13	65.634
11305	167	2026-01-14	66.144
11306	167	2026-01-15	70.852
11307	167	2026-01-16	78.353
11308	167	2026-01-17	86.504
11309	167	2026-01-18	95.799
11310	167	2026-01-19	99.182
11311	167	2026-01-20	105.262
11312	167	2026-01-21	107.010
11313	167	2026-01-22	116.839
11314	167	2026-01-23	124.561
11315	167	2026-01-24	127.031
11316	167	2026-01-25	133.553
11317	167	2026-01-26	142.806
11318	167	2026-01-27	144.176
11319	167	2026-01-28	146.354
11320	167	2026-01-29	146.987
11321	167	2026-01-30	153.243
11322	167	2026-01-31	160.666
11412	177	2026-01-01	8.000
11413	177	2026-01-02	16.223
11414	177	2026-01-03	18.345
11415	177	2026-01-04	25.092
11416	177	2026-01-05	34.896
11417	177	2026-01-06	44.820
11418	177	2026-01-07	46.332
11419	177	2026-01-08	46.597
11420	177	2026-01-09	52.367
11421	177	2026-01-10	53.593
11422	177	2026-01-11	63.271
11423	177	2026-01-12	63.738
11424	177	2026-01-13	68.259
11425	177	2026-01-14	77.413
11426	177	2026-01-15	84.545
11427	177	2026-01-16	90.548
11428	177	2026-01-17	94.683
11429	177	2026-01-18	100.417
11430	177	2026-01-19	104.348
11431	177	2026-01-20	112.994
11432	177	2026-01-21	115.922
11433	177	2026-01-22	122.777
11434	177	2026-01-23	131.324
11435	177	2026-01-24	139.678
11436	177	2026-01-25	142.813
11437	177	2026-01-26	151.697
11438	177	2026-01-27	152.369
11439	177	2026-01-28	153.877
11440	177	2026-01-29	160.550
11441	177	2026-01-30	161.986
11442	177	2026-01-31	167.178
11532	174	2026-01-01	9.131
11533	174	2026-01-02	18.292
11534	174	2026-01-03	26.182
11535	174	2026-01-04	36.114
11536	174	2026-01-05	37.778
11537	174	2026-01-06	40.134
11538	174	2026-01-07	41.974
11539	174	2026-01-08	49.720
11540	174	2026-01-09	50.319
11541	174	2026-01-10	57.224
11542	174	2026-01-11	58.479
11543	174	2026-01-12	64.839
11544	174	2026-01-13	68.853
11545	174	2026-01-14	73.684
11546	174	2026-01-15	75.216
11547	174	2026-01-16	84.763
11548	174	2026-01-17	92.119
11549	174	2026-01-18	99.797
11550	174	2026-01-19	106.725
11551	174	2026-01-20	113.344
11552	174	2026-01-21	120.711
11553	174	2026-01-22	124.491
11554	174	2026-01-23	129.591
11555	174	2026-01-24	132.905
11556	174	2026-01-25	133.236
11557	174	2026-01-26	143.052
11558	174	2026-01-27	143.909
11559	174	2026-01-28	149.186
11560	174	2026-01-29	154.333
11561	174	2026-01-30	155.656
11562	174	2026-01-31	157.046
11652	171	2026-01-01	6.313
11653	171	2026-01-02	16.020
11654	171	2026-01-03	19.316
11655	171	2026-01-04	29.241
11656	171	2026-01-05	36.491
11657	171	2026-01-06	43.651
11658	171	2026-01-07	44.435
11659	171	2026-01-08	53.064
11660	171	2026-01-09	57.960
11661	171	2026-01-10	64.057
11662	171	2026-01-11	71.699
11663	171	2026-01-12	75.352
11664	171	2026-01-13	81.746
11665	171	2026-01-14	89.303
11666	171	2026-01-15	93.889
11667	171	2026-01-16	101.264
11668	171	2026-01-17	109.692
11669	171	2026-01-18	116.611
11670	171	2026-01-19	120.677
11671	171	2026-01-20	125.296
11672	171	2026-01-21	134.771
11673	171	2026-01-22	135.748
11674	171	2026-01-23	140.220
11675	171	2026-01-24	142.545
11676	171	2026-01-25	151.765
11677	171	2026-01-26	159.553
11678	171	2026-01-27	164.647
11679	171	2026-01-28	165.345
11680	171	2026-01-29	166.970
11681	171	2026-01-30	169.558
11682	171	2026-01-31	173.540
11772	178	2026-01-01	98.134
11773	178	2026-01-02	99.208
11774	178	2026-01-03	99.948
11775	178	2026-01-04	108.051
11776	178	2026-01-05	110.821
11777	178	2026-01-06	115.454
11778	178	2026-01-07	116.116
11779	178	2026-01-08	123.648
11780	178	2026-01-09	131.877
11781	178	2026-01-10	134.936
11782	178	2026-01-11	138.783
11783	178	2026-01-12	141.713
11784	178	2026-01-13	144.476
11785	178	2026-01-14	152.909
11786	178	2026-01-15	158.182
11787	178	2026-01-16	163.241
11788	178	2026-01-17	172.905
11789	178	2026-01-18	178.693
11790	178	2026-01-19	179.218
11791	178	2026-01-20	186.406
11792	178	2026-01-21	190.835
11793	178	2026-01-22	200.531
11794	178	2026-01-23	204.378
11795	178	2026-01-24	207.262
11796	178	2026-01-25	208.014
11797	178	2026-01-26	214.225
11798	178	2026-01-27	223.867
11799	178	2026-01-28	229.410
11800	178	2026-01-29	235.156
11801	178	2026-01-30	238.226
11802	178	2026-01-31	240.576
11892	164	2026-01-01	1.067
11893	164	2026-01-02	6.176
11894	164	2026-01-03	14.734
11895	164	2026-01-04	17.876
11896	164	2026-01-05	26.001
11897	164	2026-01-06	35.202
11898	164	2026-01-07	42.841
11899	164	2026-01-08	52.446
11900	164	2026-01-09	53.494
11901	164	2026-01-10	54.802
11902	164	2026-01-11	63.712
11903	164	2026-01-12	72.840
11904	164	2026-01-13	82.751
11905	164	2026-01-14	84.270
11906	164	2026-01-15	89.290
11907	164	2026-01-16	98.951
11908	164	2026-01-17	107.766
11909	164	2026-01-18	108.841
11910	164	2026-01-19	109.291
11911	164	2026-01-20	109.639
11912	164	2026-01-21	112.037
11913	164	2026-01-22	120.072
11914	164	2026-01-23	121.817
11915	164	2026-01-24	125.499
11916	164	2026-01-25	134.974
11917	164	2026-01-26	142.806
11918	164	2026-01-27	143.195
11919	164	2026-01-28	150.642
11920	164	2026-01-29	156.898
11921	164	2026-01-30	160.609
11922	164	2026-01-31	162.528
12012	170	2026-01-01	6.616
12013	170	2026-01-02	15.507
12014	170	2026-01-03	22.480
12015	170	2026-01-04	27.281
12016	170	2026-01-05	35.689
12017	170	2026-01-06	40.267
12018	170	2026-01-07	49.259
12019	170	2026-01-08	52.549
12020	170	2026-01-09	55.858
12021	170	2026-01-10	64.307
12022	170	2026-01-11	67.290
12023	170	2026-01-12	73.050
12024	170	2026-01-13	82.352
12025	170	2026-01-14	87.778
12026	170	2026-01-15	89.333
12027	170	2026-01-16	91.995
12028	170	2026-01-17	99.426
12029	170	2026-01-18	106.164
12030	170	2026-01-19	115.193
12031	170	2026-01-20	118.824
12032	170	2026-01-21	127.938
12033	170	2026-01-22	133.744
12034	170	2026-01-23	138.918
12035	170	2026-01-24	140.746
12036	170	2026-01-25	145.050
12037	170	2026-01-26	146.206
12038	170	2026-01-27	154.626
12039	170	2026-01-28	155.543
12040	170	2026-01-29	164.580
12041	170	2026-01-30	173.217
12042	170	2026-01-31	174.103
12132	165	2026-01-01	7.077
12133	165	2026-01-02	12.078
12134	165	2026-01-03	13.782
12135	165	2026-01-04	22.215
12136	165	2026-01-05	31.614
12137	165	2026-01-06	33.128
12138	165	2026-01-07	39.602
12139	165	2026-01-08	45.538
12140	165	2026-01-09	47.048
12141	165	2026-01-10	56.664
12142	165	2026-01-11	56.937
12143	165	2026-01-12	62.426
12144	165	2026-01-13	62.767
12145	165	2026-01-14	68.216
12146	165	2026-01-15	74.059
12147	165	2026-01-16	81.494
12148	165	2026-01-17	86.152
12149	165	2026-01-18	92.568
12150	165	2026-01-19	93.732
12151	165	2026-01-20	98.366
12152	165	2026-01-21	98.510
12153	165	2026-01-22	100.849
12154	165	2026-01-23	103.950
12155	165	2026-01-24	104.393
12156	165	2026-01-25	112.722
12157	165	2026-01-26	116.965
12158	165	2026-01-27	119.502
12159	165	2026-01-28	125.323
12160	165	2026-01-29	132.948
12161	165	2026-01-30	141.483
12162	165	2026-01-31	148.354
12252	173	2026-01-01	6.774
12253	173	2026-01-02	16.515
12254	173	2026-01-03	20.635
12255	173	2026-01-04	24.224
12256	173	2026-01-05	31.897
12257	173	2026-01-06	36.954
12258	173	2026-01-07	40.383
12259	173	2026-01-08	40.915
12260	173	2026-01-09	45.322
12261	173	2026-01-10	50.953
12262	173	2026-01-11	51.198
12263	173	2026-01-12	54.560
12264	173	2026-01-13	63.842
12265	173	2026-01-14	72.623
12266	173	2026-01-15	80.549
12267	173	2026-01-16	81.326
12268	173	2026-01-17	82.503
12269	173	2026-01-18	88.143
12270	173	2026-01-19	90.725
12271	173	2026-01-20	100.165
12272	173	2026-01-21	106.576
12273	173	2026-01-22	111.717
12274	173	2026-01-23	112.747
12275	173	2026-01-24	119.809
12276	173	2026-01-25	122.085
12277	173	2026-01-26	122.603
12278	173	2026-01-27	129.102
12279	173	2026-01-28	133.545
12280	173	2026-01-29	136.748
12281	173	2026-01-30	139.918
12282	173	2026-01-31	144.168
12372	169	2026-01-01	6.015
12373	169	2026-01-02	12.521
12374	169	2026-01-03	15.622
12375	169	2026-01-04	16.792
12376	169	2026-01-05	21.840
12377	169	2026-01-06	30.902
12378	169	2026-01-07	32.865
12379	169	2026-01-08	36.795
12380	169	2026-01-09	40.371
12381	169	2026-01-10	42.784
12382	169	2026-01-11	46.325
12383	169	2026-01-12	48.689
12384	169	2026-01-13	53.301
12385	169	2026-01-14	61.225
12386	169	2026-01-15	67.504
12387	169	2026-01-16	73.171
12388	169	2026-01-17	77.231
12389	169	2026-01-18	79.552
12390	169	2026-01-19	82.987
12391	169	2026-01-20	91.844
12392	169	2026-01-21	92.350
12393	169	2026-01-22	92.830
12394	169	2026-01-23	100.207
12395	169	2026-01-24	105.720
12396	169	2026-01-25	111.257
12397	169	2026-01-26	112.596
12398	169	2026-01-27	119.462
12399	169	2026-01-28	122.959
12400	169	2026-01-29	125.197
12401	169	2026-01-30	134.076
12402	169	2026-01-31	142.712
12492	176	2026-01-01	6.529
12493	176	2026-01-02	10.777
12494	176	2026-01-03	13.724
12495	176	2026-01-04	22.846
12496	176	2026-01-05	30.597
12497	176	2026-01-06	34.316
12498	176	2026-01-07	36.932
12499	176	2026-01-08	37.813
12500	176	2026-01-09	47.255
12501	176	2026-01-10	49.166
12502	176	2026-01-11	51.359
12503	176	2026-01-12	52.090
12504	176	2026-01-13	58.764
12505	176	2026-01-14	61.107
12506	176	2026-01-15	70.371
12507	176	2026-01-16	79.084
12508	176	2026-01-17	84.077
12509	176	2026-01-18	87.089
12510	176	2026-01-19	95.934
12511	176	2026-01-20	98.025
12512	176	2026-01-21	102.944
12513	176	2026-01-22	103.417
12514	176	2026-01-23	111.741
12515	176	2026-01-24	117.261
12516	176	2026-01-25	124.039
12517	176	2026-01-26	131.984
12518	176	2026-01-27	140.488
12519	176	2026-01-28	150.023
12520	176	2026-01-29	158.723
12521	176	2026-01-30	160.341
12522	176	2026-01-31	162.019
12612	166	2026-01-01	5.261
12613	166	2026-01-02	6.135
12614	166	2026-01-03	7.116
12615	166	2026-01-04	16.976
12616	166	2026-01-05	21.597
12617	166	2026-01-06	24.203
12618	166	2026-01-07	26.858
12619	166	2026-01-08	31.610
12620	166	2026-01-09	33.741
12621	166	2026-01-10	41.640
12622	166	2026-01-11	46.346
12623	166	2026-01-12	51.708
12624	166	2026-01-13	55.077
12625	166	2026-01-14	56.421
12626	166	2026-01-15	65.019
12627	166	2026-01-16	74.180
12628	166	2026-01-17	76.197
12629	166	2026-01-18	77.078
12630	166	2026-01-19	85.961
12631	166	2026-01-20	86.111
12632	166	2026-01-21	87.498
12633	166	2026-01-22	94.616
12634	166	2026-01-23	100.728
12635	166	2026-01-24	106.417
12636	166	2026-01-25	111.896
12637	166	2026-01-26	117.513
12638	166	2026-01-27	121.769
12639	166	2026-01-28	127.273
12640	166	2026-01-29	135.767
12641	166	2026-01-30	140.346
12642	166	2026-01-31	148.523
12732	163	2026-01-01	1.521
12733	163	2026-01-02	3.740
12734	163	2026-01-03	6.869
12735	163	2026-01-04	11.130
12736	163	2026-01-05	20.059
12737	163	2026-01-06	22.088
12738	163	2026-01-07	22.993
12739	163	2026-01-08	25.572
12740	163	2026-01-09	33.355
12741	163	2026-01-10	43.284
12742	163	2026-01-11	52.748
12743	163	2026-01-12	53.537
12744	163	2026-01-13	54.253
12745	163	2026-01-14	58.463
12746	163	2026-01-15	67.134
12747	163	2026-01-16	69.452
12748	163	2026-01-17	71.465
12749	163	2026-01-18	72.869
12750	163	2026-01-19	81.873
12751	163	2026-01-20	86.235
12752	163	2026-01-21	92.258
12753	163	2026-01-22	98.552
12754	163	2026-01-23	105.748
12755	163	2026-01-24	105.999
12756	163	2026-01-25	106.955
12757	163	2026-01-26	112.598
12758	163	2026-01-27	118.923
12759	163	2026-01-28	120.223
12760	163	2026-01-29	125.352
12761	163	2026-01-30	129.986
12762	163	2026-01-31	137.786
12852	168	2026-01-01	3.276
12853	168	2026-01-02	7.857
12854	168	2026-01-03	13.173
12855	168	2026-01-04	15.019
12856	168	2026-01-05	21.400
12857	168	2026-01-06	28.978
12858	168	2026-01-07	35.209
12859	168	2026-01-08	36.295
12860	168	2026-01-09	38.705
12861	168	2026-01-10	40.418
12862	168	2026-01-11	46.068
12863	168	2026-01-12	47.296
12864	168	2026-01-13	56.963
12865	168	2026-01-14	61.364
12866	168	2026-01-15	68.583
12867	168	2026-01-16	77.467
12868	168	2026-01-17	85.110
12869	168	2026-01-18	86.173
12870	168	2026-01-19	89.896
12871	168	2026-01-20	98.231
12872	168	2026-01-21	107.777
12873	168	2026-01-22	109.580
12874	168	2026-01-23	116.779
12875	168	2026-01-24	118.883
12876	168	2026-01-25	124.686
12877	168	2026-01-26	132.560
12878	168	2026-01-27	141.727
12879	168	2026-01-28	147.376
12880	168	2026-01-29	153.063
12881	168	2026-01-30	154.094
12882	168	2026-01-31	160.712
\.


--
-- TOC entry 5353 (class 0 OID 19322)
-- Dependencies: 236
-- Data for Name: fct_device_readings_2026_02; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_02 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
10963	175	2026-02-01	158.437
10964	175	2026-02-02	161.864
10965	175	2026-02-03	168.599
10966	175	2026-02-04	170.322
10967	175	2026-02-05	175.864
10968	175	2026-02-06	184.379
10969	175	2026-02-07	190.907
10970	175	2026-02-08	197.631
10971	175	2026-02-09	200.970
10972	175	2026-02-10	209.605
10973	175	2026-02-11	213.929
10974	175	2026-02-12	218.922
10975	175	2026-02-13	221.832
10976	175	2026-02-14	228.093
10977	175	2026-02-15	234.307
10978	175	2026-02-16	244.094
10979	175	2026-02-17	251.897
10980	175	2026-02-18	260.169
10981	175	2026-02-19	267.804
10982	175	2026-02-20	273.137
10983	175	2026-02-21	274.488
10984	175	2026-02-22	281.812
10985	175	2026-02-23	282.824
10986	175	2026-02-24	291.553
10987	175	2026-02-25	293.126
10988	175	2026-02-26	302.795
10989	175	2026-02-27	307.379
10990	175	2026-02-28	308.826
11083	179	2026-02-01	172.866
11084	179	2026-02-02	174.868
11085	179	2026-02-03	179.574
11086	179	2026-02-04	181.212
11087	179	2026-02-05	184.758
11088	179	2026-02-06	190.533
11089	179	2026-02-07	195.966
11090	179	2026-02-08	201.107
11091	179	2026-02-09	207.117
11092	179	2026-02-10	213.304
11093	179	2026-02-11	222.824
11094	179	2026-02-12	227.749
11095	179	2026-02-13	234.110
11096	179	2026-02-14	237.706
11097	179	2026-02-15	238.868
11098	179	2026-02-16	241.494
11099	179	2026-02-17	245.637
11100	179	2026-02-18	248.281
11101	179	2026-02-19	256.308
11102	179	2026-02-20	263.991
11103	179	2026-02-21	273.923
11104	179	2026-02-22	276.176
11105	179	2026-02-23	285.686
11106	179	2026-02-24	288.222
11107	179	2026-02-25	295.276
11108	179	2026-02-26	299.664
11109	179	2026-02-27	307.066
11110	179	2026-02-28	315.711
11203	172	2026-02-01	172.171
11204	172	2026-02-02	179.103
11205	172	2026-02-03	182.481
11206	172	2026-02-04	188.046
11207	172	2026-02-05	197.953
11208	172	2026-02-06	206.087
11209	172	2026-02-07	212.433
11210	172	2026-02-08	214.236
11211	172	2026-02-09	219.611
11212	172	2026-02-10	225.657
11213	172	2026-02-11	227.845
11214	172	2026-02-12	237.242
11215	172	2026-02-13	239.426
11216	172	2026-02-14	242.751
11217	172	2026-02-15	251.566
11218	172	2026-02-16	257.705
11219	172	2026-02-17	258.815
11220	172	2026-02-18	263.011
11221	172	2026-02-19	264.570
11222	172	2026-02-20	271.638
11223	172	2026-02-21	279.202
11224	172	2026-02-22	282.485
11225	172	2026-02-23	291.765
11226	172	2026-02-24	300.271
11227	172	2026-02-25	305.341
11228	172	2026-02-26	310.522
11229	172	2026-02-27	317.032
11230	172	2026-02-28	319.043
11323	167	2026-02-01	161.963
11324	167	2026-02-02	162.361
11325	167	2026-02-03	163.037
11326	167	2026-02-04	165.591
11327	167	2026-02-05	165.731
11328	167	2026-02-06	175.545
11329	167	2026-02-07	176.209
11330	167	2026-02-08	186.007
11331	167	2026-02-09	195.629
11332	167	2026-02-10	204.168
11333	167	2026-02-11	208.966
11334	167	2026-02-12	214.027
11335	167	2026-02-13	217.991
11336	167	2026-02-14	224.726
11337	167	2026-02-15	231.547
11338	167	2026-02-16	238.397
11339	167	2026-02-17	239.078
11340	167	2026-02-18	245.888
11341	167	2026-02-19	252.437
11342	167	2026-02-20	259.118
11343	167	2026-02-21	260.539
11344	167	2026-02-22	266.670
11345	167	2026-02-23	272.906
11346	167	2026-02-24	276.461
11347	167	2026-02-25	286.196
11348	167	2026-02-26	293.298
11349	167	2026-02-27	294.215
11350	167	2026-02-28	297.068
11443	177	2026-02-01	168.534
11444	177	2026-02-02	171.343
11445	177	2026-02-03	171.446
11446	177	2026-02-04	172.002
11447	177	2026-02-05	172.109
11448	177	2026-02-06	176.769
11449	177	2026-02-07	177.615
11450	177	2026-02-08	183.485
11451	177	2026-02-09	188.623
11452	177	2026-02-10	195.827
11453	177	2026-02-11	200.780
11454	177	2026-02-12	204.870
11455	177	2026-02-13	208.959
11456	177	2026-02-14	218.600
11457	177	2026-02-15	220.358
11458	177	2026-02-16	221.470
11459	177	2026-02-17	222.163
11460	177	2026-02-18	226.046
11461	177	2026-02-19	230.542
11462	177	2026-02-20	236.415
11463	177	2026-02-21	236.621
11464	177	2026-02-22	243.688
11465	177	2026-02-23	246.032
11466	177	2026-02-24	250.870
11467	177	2026-02-25	260.813
11468	177	2026-02-26	267.654
11469	177	2026-02-27	270.102
11470	177	2026-02-28	272.105
11563	174	2026-02-01	165.368
11564	174	2026-02-02	174.733
11565	174	2026-02-03	175.765
11566	174	2026-02-04	183.936
11567	174	2026-02-05	189.542
11568	174	2026-02-06	197.462
11569	174	2026-02-07	198.311
11570	174	2026-02-08	199.079
11571	174	2026-02-09	206.904
11572	174	2026-02-10	208.222
11573	174	2026-02-11	209.616
11574	174	2026-02-12	217.625
11575	174	2026-02-13	223.327
11576	174	2026-02-14	231.333
11577	174	2026-02-15	237.592
11578	174	2026-02-16	247.351
11579	174	2026-02-17	254.979
11580	174	2026-02-18	255.214
11581	174	2026-02-19	261.609
11582	174	2026-02-20	263.824
11583	174	2026-02-21	265.877
11584	174	2026-02-22	267.794
11585	174	2026-02-23	277.523
11586	174	2026-02-24	282.677
11587	174	2026-02-25	283.135
11588	174	2026-02-26	289.868
11589	174	2026-02-27	298.924
11590	174	2026-02-28	305.006
11683	171	2026-02-01	179.692
11684	171	2026-02-02	183.257
11685	171	2026-02-03	190.175
11686	171	2026-02-04	195.881
11687	171	2026-02-05	196.340
11688	171	2026-02-06	196.961
11689	171	2026-02-07	201.786
11690	171	2026-02-08	205.180
11691	171	2026-02-09	211.600
11692	171	2026-02-10	215.569
11693	171	2026-02-11	223.865
11694	171	2026-02-12	228.929
11695	171	2026-02-13	230.580
11696	171	2026-02-14	239.730
11697	171	2026-02-15	246.926
11698	171	2026-02-16	247.218
11699	171	2026-02-17	254.138
11700	171	2026-02-18	263.693
11701	171	2026-02-19	263.950
11702	171	2026-02-20	273.636
11703	171	2026-02-21	273.852
11704	171	2026-02-22	282.608
11705	171	2026-02-23	287.408
11706	171	2026-02-24	290.589
11707	171	2026-02-25	296.177
11708	171	2026-02-26	305.517
11709	171	2026-02-27	306.928
11710	171	2026-02-28	312.526
11803	178	2026-02-01	244.474
11804	178	2026-02-02	248.852
11805	178	2026-02-03	256.656
11806	178	2026-02-04	261.285
11807	178	2026-02-05	269.136
11808	178	2026-02-06	273.227
11809	178	2026-02-07	276.420
11810	178	2026-02-08	277.741
11811	178	2026-02-09	284.230
11812	178	2026-02-10	291.629
11813	178	2026-02-11	294.750
11814	178	2026-02-12	295.705
11815	178	2026-02-13	301.323
11816	178	2026-02-14	304.819
11817	178	2026-02-15	311.761
11818	178	2026-02-16	312.503
11819	178	2026-02-17	314.170
11820	178	2026-02-18	320.621
11821	178	2026-02-19	330.127
11822	178	2026-02-20	332.680
11823	178	2026-02-21	336.698
11824	178	2026-02-22	338.567
11825	178	2026-02-23	348.066
11826	178	2026-02-24	354.047
11827	178	2026-02-25	362.203
11828	178	2026-02-26	368.141
11829	178	2026-02-27	368.412
11830	178	2026-02-28	371.488
11923	164	2026-02-01	169.495
11924	164	2026-02-02	169.914
11925	164	2026-02-03	175.570
11926	164	2026-02-04	176.478
11927	164	2026-02-05	184.408
11928	164	2026-02-06	193.639
11929	164	2026-02-07	198.242
11930	164	2026-02-08	208.059
11931	164	2026-02-09	213.397
11932	164	2026-02-10	218.218
11933	164	2026-02-11	220.380
11934	164	2026-02-12	227.394
11935	164	2026-02-13	229.912
11936	164	2026-02-14	231.737
11937	164	2026-02-15	232.461
11938	164	2026-02-16	234.650
11939	164	2026-02-17	244.124
11940	164	2026-02-18	245.987
11941	164	2026-02-19	255.446
11942	164	2026-02-20	258.126
11943	164	2026-02-21	263.921
11944	164	2026-02-22	265.641
11945	164	2026-02-23	269.087
11946	164	2026-02-24	273.264
11947	164	2026-02-25	278.806
11948	164	2026-02-26	283.203
11949	164	2026-02-27	287.284
11950	164	2026-02-28	293.566
12043	170	2026-02-01	178.309
12044	170	2026-02-02	183.600
12045	170	2026-02-03	190.671
12046	170	2026-02-04	197.001
12047	170	2026-02-05	200.321
12048	170	2026-02-06	207.066
12049	170	2026-02-07	216.187
12050	170	2026-02-08	219.261
12051	170	2026-02-09	222.803
12052	170	2026-02-10	231.113
12053	170	2026-02-11	240.855
12054	170	2026-02-12	250.316
12055	170	2026-02-13	254.615
12056	170	2026-02-14	262.637
12057	170	2026-02-15	267.193
12058	170	2026-02-16	276.132
12059	170	2026-02-17	280.694
12060	170	2026-02-18	284.603
12061	170	2026-02-19	285.349
12062	170	2026-02-20	285.683
12063	170	2026-02-21	286.980
12064	170	2026-02-22	294.827
12065	170	2026-02-23	295.361
12066	170	2026-02-24	296.809
12067	170	2026-02-25	301.326
12068	170	2026-02-26	303.747
12069	170	2026-02-27	310.999
12070	170	2026-02-28	317.654
12163	165	2026-02-01	157.034
12164	165	2026-02-02	157.906
12165	165	2026-02-03	161.374
12166	165	2026-02-04	168.995
12167	165	2026-02-05	169.681
12168	165	2026-02-06	176.770
12169	165	2026-02-07	184.113
12170	165	2026-02-08	193.344
12171	165	2026-02-09	197.129
12172	165	2026-02-10	198.094
12173	165	2026-02-11	204.003
12174	165	2026-02-12	208.729
12175	165	2026-02-13	216.726
12176	165	2026-02-14	224.092
12177	165	2026-02-15	228.727
12178	165	2026-02-16	235.139
12179	165	2026-02-17	239.333
12180	165	2026-02-18	239.633
12181	165	2026-02-19	244.706
12182	165	2026-02-20	252.113
12183	165	2026-02-21	261.392
12184	165	2026-02-22	263.130
12185	165	2026-02-23	270.553
12186	165	2026-02-24	279.169
12187	165	2026-02-25	279.864
12188	165	2026-02-26	289.658
12189	165	2026-02-27	296.462
12190	165	2026-02-28	303.426
12283	173	2026-02-01	145.714
12284	173	2026-02-02	148.254
12285	173	2026-02-03	156.598
12286	173	2026-02-04	162.476
12287	173	2026-02-05	166.833
12288	173	2026-02-06	167.731
12289	173	2026-02-07	176.937
12290	173	2026-02-08	182.598
12291	173	2026-02-09	192.236
12292	173	2026-02-10	196.571
12293	173	2026-02-11	201.376
12294	173	2026-02-12	201.882
12295	173	2026-02-13	203.653
12296	173	2026-02-14	211.587
12297	173	2026-02-15	217.024
12298	173	2026-02-16	225.811
12299	173	2026-02-17	233.543
12300	173	2026-02-18	235.450
12301	173	2026-02-19	241.725
12302	173	2026-02-20	250.124
12303	173	2026-02-21	254.485
12304	173	2026-02-22	258.794
12305	173	2026-02-23	264.231
12306	173	2026-02-24	266.925
12307	173	2026-02-25	268.167
12308	173	2026-02-26	276.221
12309	173	2026-02-27	281.458
12310	173	2026-02-28	286.155
12403	169	2026-02-01	143.653
12404	169	2026-02-02	150.451
12405	169	2026-02-03	154.079
12406	169	2026-02-04	163.073
12407	169	2026-02-05	170.739
12408	169	2026-02-06	174.753
12409	169	2026-02-07	182.282
12410	169	2026-02-08	191.297
12411	169	2026-02-09	196.827
12412	169	2026-02-10	205.056
12413	169	2026-02-11	212.383
12414	169	2026-02-12	216.672
12415	169	2026-02-13	224.381
12416	169	2026-02-14	225.610
12417	169	2026-02-15	227.177
12418	169	2026-02-16	232.823
12419	169	2026-02-17	236.880
12420	169	2026-02-18	243.825
12421	169	2026-02-19	244.961
12422	169	2026-02-20	247.106
12423	169	2026-02-21	254.412
12424	169	2026-02-22	263.007
12425	169	2026-02-23	266.791
12426	169	2026-02-24	271.541
12427	169	2026-02-25	272.396
12428	169	2026-02-26	273.909
12429	169	2026-02-27	278.838
12430	169	2026-02-28	283.574
12523	176	2026-02-01	167.614
12524	176	2026-02-02	174.567
12525	176	2026-02-03	179.842
12526	176	2026-02-04	182.268
12527	176	2026-02-05	188.977
12528	176	2026-02-06	191.225
12529	176	2026-02-07	193.484
12530	176	2026-02-08	201.201
12531	176	2026-02-09	202.430
12532	176	2026-02-10	208.602
12533	176	2026-02-11	216.970
12534	176	2026-02-12	225.876
12535	176	2026-02-13	230.156
12536	176	2026-02-14	232.605
12537	176	2026-02-15	235.746
12538	176	2026-02-16	239.187
12539	176	2026-02-17	245.511
12540	176	2026-02-18	246.577
12541	176	2026-02-19	253.808
12542	176	2026-02-20	257.124
12543	176	2026-02-21	261.251
12544	176	2026-02-22	261.828
12545	176	2026-02-23	271.123
12546	176	2026-02-24	275.603
12547	176	2026-02-25	278.624
12548	176	2026-02-26	285.202
12549	176	2026-02-27	285.354
12550	176	2026-02-28	294.004
12643	166	2026-02-01	150.375
12644	166	2026-02-02	151.411
12645	166	2026-02-03	156.145
12646	166	2026-02-04	165.697
12647	166	2026-02-05	173.231
12648	166	2026-02-06	175.291
12649	166	2026-02-07	178.537
12650	166	2026-02-08	187.520
12651	166	2026-02-09	191.939
12652	166	2026-02-10	196.662
12653	166	2026-02-11	201.916
12654	166	2026-02-12	204.449
12655	166	2026-02-13	206.846
12656	166	2026-02-14	207.434
12657	166	2026-02-15	208.479
12658	166	2026-02-16	209.069
12659	166	2026-02-17	214.778
12660	166	2026-02-18	224.189
12661	166	2026-02-19	227.303
12662	166	2026-02-20	233.265
12663	166	2026-02-21	240.886
12664	166	2026-02-22	243.667
12665	166	2026-02-23	245.855
12666	166	2026-02-24	251.422
12667	166	2026-02-25	256.823
12668	166	2026-02-26	264.857
12669	166	2026-02-27	271.402
12670	166	2026-02-28	272.814
12763	163	2026-02-01	138.220
12764	163	2026-02-02	144.789
12765	163	2026-02-03	150.535
12766	163	2026-02-04	157.631
12767	163	2026-02-05	165.470
12768	163	2026-02-06	173.743
12769	163	2026-02-07	178.983
12770	163	2026-02-08	182.169
12771	163	2026-02-09	188.401
12772	163	2026-02-10	195.493
12773	163	2026-02-11	201.949
12774	163	2026-02-12	209.192
12775	163	2026-02-13	211.097
12776	163	2026-02-14	219.952
12777	163	2026-02-15	221.095
12778	163	2026-02-16	230.006
12779	163	2026-02-17	235.651
12780	163	2026-02-18	238.534
12781	163	2026-02-19	244.202
12782	163	2026-02-20	253.931
12783	163	2026-02-21	255.528
12784	163	2026-02-22	256.277
12785	163	2026-02-23	260.212
12786	163	2026-02-24	262.952
12787	163	2026-02-25	267.761
12788	163	2026-02-26	272.492
12789	163	2026-02-27	272.633
12790	163	2026-02-28	273.965
12883	168	2026-02-01	169.189
12884	168	2026-02-02	173.381
12885	168	2026-02-03	178.402
12886	168	2026-02-04	181.151
12887	168	2026-02-05	190.177
12888	168	2026-02-06	198.844
12889	168	2026-02-07	203.264
12890	168	2026-02-08	211.263
12891	168	2026-02-09	212.386
12892	168	2026-02-10	212.506
12893	168	2026-02-11	218.656
12894	168	2026-02-12	225.637
12895	168	2026-02-13	232.626
12896	168	2026-02-14	235.805
12897	168	2026-02-15	239.730
12898	168	2026-02-16	240.993
12899	168	2026-02-17	250.266
12900	168	2026-02-18	259.201
12901	168	2026-02-19	259.466
12902	168	2026-02-20	268.371
12903	168	2026-02-21	269.046
12904	168	2026-02-22	272.641
12905	168	2026-02-23	279.131
12906	168	2026-02-24	283.055
12907	168	2026-02-25	291.817
12908	168	2026-02-26	298.950
12909	168	2026-02-27	303.834
12910	168	2026-02-28	304.512
\.


--
-- TOC entry 5354 (class 0 OID 19335)
-- Dependencies: 237
-- Data for Name: fct_device_readings_2026_03; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_03 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
10991	175	2026-03-01	317.482
10992	175	2026-03-02	320.538
10993	175	2026-03-03	323.279
10994	175	2026-03-04	329.262
10995	175	2026-03-05	338.689
10996	175	2026-03-06	345.992
10997	175	2026-03-07	351.556
10998	175	2026-03-08	356.604
10999	175	2026-03-09	357.440
11000	175	2026-03-10	366.018
11001	175	2026-03-11	366.955
11002	175	2026-03-12	369.023
11003	175	2026-03-13	373.120
11004	175	2026-03-14	377.982
11005	175	2026-03-15	378.513
11006	175	2026-03-16	385.333
11007	175	2026-03-17	394.810
11008	175	2026-03-18	395.726
11009	175	2026-03-19	398.764
11010	175	2026-03-20	407.337
11011	175	2026-03-21	408.614
11012	175	2026-03-22	414.199
11013	175	2026-03-23	423.512
11014	175	2026-03-24	428.269
11015	175	2026-03-25	434.463
11016	175	2026-03-26	437.248
11017	175	2026-03-27	445.450
11018	175	2026-03-28	454.197
11019	175	2026-03-29	463.669
11020	175	2026-03-30	467.856
11021	175	2026-03-31	473.360
11111	179	2026-03-01	317.678
11112	179	2026-03-02	321.285
11113	179	2026-03-03	325.067
11114	179	2026-03-04	325.457
11115	179	2026-03-05	329.863
11116	179	2026-03-06	332.902
11117	179	2026-03-07	338.207
11118	179	2026-03-08	346.136
11119	179	2026-03-09	351.374
11120	179	2026-03-10	360.922
11121	179	2026-03-11	362.659
11122	179	2026-03-12	364.669
11123	179	2026-03-13	364.925
11124	179	2026-03-14	369.991
11125	179	2026-03-15	378.015
11126	179	2026-03-16	383.241
11127	179	2026-03-17	387.508
11128	179	2026-03-18	396.202
11129	179	2026-03-19	405.216
11130	179	2026-03-20	406.885
11131	179	2026-03-21	411.568
11132	179	2026-03-22	413.463
11133	179	2026-03-23	416.736
11134	179	2026-03-24	418.686
11135	179	2026-03-25	423.848
11136	179	2026-03-26	425.174
11137	179	2026-03-27	432.706
11138	179	2026-03-28	440.904
11139	179	2026-03-29	442.672
11140	179	2026-03-30	446.257
11141	179	2026-03-31	448.011
11231	172	2026-03-01	327.721
11232	172	2026-03-02	333.748
11233	172	2026-03-03	334.070
11234	172	2026-03-04	340.505
11235	172	2026-03-05	343.388
11236	172	2026-03-06	350.412
11237	172	2026-03-07	353.122
11238	172	2026-03-08	353.626
11239	172	2026-03-09	355.342
11240	172	2026-03-10	361.761
11241	172	2026-03-11	371.577
11242	172	2026-03-12	372.592
11243	172	2026-03-13	378.662
11244	172	2026-03-14	385.934
11245	172	2026-03-15	388.432
11246	172	2026-03-16	392.795
11247	172	2026-03-17	401.224
11248	172	2026-03-18	411.199
11249	172	2026-03-19	414.968
11250	172	2026-03-20	418.019
11251	172	2026-03-21	419.988
11252	172	2026-03-22	423.483
11253	172	2026-03-23	429.688
11254	172	2026-03-24	438.360
11255	172	2026-03-25	447.936
11256	172	2026-03-26	454.779
11257	172	2026-03-27	464.647
11258	172	2026-03-28	473.291
11259	172	2026-03-29	474.935
11260	172	2026-03-30	480.646
11261	172	2026-03-31	483.913
11351	167	2026-03-01	299.344
11352	167	2026-03-02	304.411
11353	167	2026-03-03	311.293
11354	167	2026-03-04	315.686
11355	167	2026-03-05	325.604
11356	167	2026-03-06	330.405
11357	167	2026-03-07	335.623
11358	167	2026-03-08	344.138
11359	167	2026-03-09	349.336
11360	167	2026-03-10	350.852
11361	167	2026-03-11	351.062
11362	167	2026-03-12	359.853
11363	167	2026-03-13	366.725
11364	167	2026-03-14	374.670
11365	167	2026-03-15	376.901
11366	167	2026-03-16	386.070
11367	167	2026-03-17	390.829
11368	167	2026-03-18	393.130
11369	167	2026-03-19	399.168
11370	167	2026-03-20	405.431
11371	167	2026-03-21	409.331
11372	167	2026-03-22	412.638
11373	167	2026-03-23	422.593
11374	167	2026-03-24	423.709
11375	167	2026-03-25	424.522
11376	167	2026-03-26	427.388
11377	167	2026-03-27	430.181
11378	167	2026-03-28	437.719
11379	167	2026-03-29	442.858
11380	167	2026-03-30	445.614
11381	167	2026-03-31	447.948
11471	177	2026-03-01	281.839
11472	177	2026-03-02	283.749
11473	177	2026-03-03	293.000
11474	177	2026-03-04	296.452
11475	177	2026-03-05	302.879
11476	177	2026-03-06	308.568
11477	177	2026-03-07	310.474
11478	177	2026-03-08	318.595
11479	177	2026-03-09	322.589
11480	177	2026-03-10	330.494
11481	177	2026-03-11	334.692
11482	177	2026-03-12	335.396
11483	177	2026-03-13	335.680
11484	177	2026-03-14	342.809
11485	177	2026-03-15	351.956
11486	177	2026-03-16	352.100
11487	177	2026-03-17	354.717
11488	177	2026-03-18	359.330
11489	177	2026-03-19	363.247
11490	177	2026-03-20	368.019
11491	177	2026-03-21	376.514
11492	177	2026-03-22	378.354
11493	177	2026-03-23	383.885
11494	177	2026-03-24	391.309
11495	177	2026-03-25	400.523
11496	177	2026-03-26	408.020
11497	177	2026-03-27	413.915
11498	177	2026-03-28	422.323
11499	177	2026-03-29	422.958
11500	177	2026-03-30	425.076
11501	177	2026-03-31	427.735
11591	174	2026-03-01	314.809
11592	174	2026-03-02	322.253
11593	174	2026-03-03	326.131
11594	174	2026-03-04	330.117
11595	174	2026-03-05	337.637
11596	174	2026-03-06	338.304
11597	174	2026-03-07	342.672
11598	174	2026-03-08	345.012
11599	174	2026-03-09	346.855
11600	174	2026-03-10	351.162
11601	174	2026-03-11	360.118
11602	174	2026-03-12	363.181
11603	174	2026-03-13	368.893
11604	174	2026-03-14	378.688
11605	174	2026-03-15	385.440
11606	174	2026-03-16	393.386
11607	174	2026-03-17	400.103
11608	174	2026-03-18	403.828
11609	174	2026-03-19	405.375
11610	174	2026-03-20	407.476
11611	174	2026-03-21	413.657
11612	174	2026-03-22	416.175
11613	174	2026-03-23	416.641
11614	174	2026-03-24	420.666
11615	174	2026-03-25	429.645
11616	174	2026-03-26	429.871
11617	174	2026-03-27	430.959
11618	174	2026-03-28	437.553
11619	174	2026-03-29	440.922
11620	174	2026-03-30	450.139
11621	174	2026-03-31	457.678
11711	171	2026-03-01	316.301
11712	171	2026-03-02	323.992
11713	171	2026-03-03	330.295
11714	171	2026-03-04	331.836
11715	171	2026-03-05	337.888
11716	171	2026-03-06	338.753
11717	171	2026-03-07	343.922
11718	171	2026-03-08	352.285
11719	171	2026-03-09	355.284
11720	171	2026-03-10	358.589
11721	171	2026-03-11	366.075
11722	171	2026-03-12	370.748
11723	171	2026-03-13	378.567
11724	171	2026-03-14	386.652
11725	171	2026-03-15	387.437
11726	171	2026-03-16	388.612
11727	171	2026-03-17	397.929
11728	171	2026-03-18	407.848
11729	171	2026-03-19	417.048
11730	171	2026-03-20	426.734
11731	171	2026-03-21	429.335
11732	171	2026-03-22	439.111
11733	171	2026-03-23	443.358
11734	171	2026-03-24	450.493
11735	171	2026-03-25	452.269
11736	171	2026-03-26	459.615
11737	171	2026-03-27	467.160
11738	171	2026-03-28	471.884
11739	171	2026-03-29	475.036
11740	171	2026-03-30	484.839
11741	171	2026-03-31	486.326
11831	178	2026-03-01	375.968
11832	178	2026-03-02	380.349
11833	178	2026-03-03	381.722
11834	178	2026-03-04	386.272
11835	178	2026-03-05	394.829
11836	178	2026-03-06	402.307
11837	178	2026-03-07	405.943
11838	178	2026-03-08	408.218
11839	178	2026-03-09	410.527
11840	178	2026-03-10	416.254
11841	178	2026-03-11	422.211
11842	178	2026-03-12	424.788
11843	178	2026-03-13	434.023
11844	178	2026-03-14	438.579
11845	178	2026-03-15	448.356
11846	178	2026-03-16	457.741
11847	178	2026-03-17	459.858
11848	178	2026-03-18	465.179
11849	178	2026-03-19	474.101
11850	178	2026-03-20	482.503
11851	178	2026-03-21	490.219
11852	178	2026-03-22	496.884
11853	178	2026-03-23	499.210
11854	178	2026-03-24	500.509
11855	178	2026-03-25	508.224
11856	178	2026-03-26	510.239
11857	178	2026-03-27	516.938
11858	178	2026-03-28	519.475
11859	178	2026-03-29	526.953
11860	178	2026-03-30	528.173
11861	178	2026-03-31	530.230
11951	164	2026-03-01	298.141
11952	164	2026-03-02	307.851
11953	164	2026-03-03	309.584
11954	164	2026-03-04	313.282
11955	164	2026-03-05	319.328
11956	164	2026-03-06	325.791
11957	164	2026-03-07	334.448
11958	164	2026-03-08	337.011
11959	164	2026-03-09	340.073
11960	164	2026-03-10	341.468
11961	164	2026-03-11	349.621
11962	164	2026-03-12	355.122
11963	164	2026-03-13	364.096
11964	164	2026-03-14	369.930
11965	164	2026-03-15	377.704
11966	164	2026-03-16	384.135
11967	164	2026-03-17	385.977
11968	164	2026-03-18	392.743
11969	164	2026-03-19	395.451
11970	164	2026-03-20	403.435
11971	164	2026-03-21	406.421
11972	164	2026-03-22	413.760
11973	164	2026-03-23	422.474
11974	164	2026-03-24	431.384
11975	164	2026-03-25	433.815
11976	164	2026-03-26	438.408
11977	164	2026-03-27	448.291
11978	164	2026-03-28	450.306
11979	164	2026-03-29	454.390
11980	164	2026-03-30	461.279
11981	164	2026-03-31	465.773
12071	170	2026-03-01	327.395
12072	170	2026-03-02	333.505
12073	170	2026-03-03	343.330
12074	170	2026-03-04	351.522
12075	170	2026-03-05	356.093
12076	170	2026-03-06	359.220
12077	170	2026-03-07	359.467
12078	170	2026-03-08	366.795
12079	170	2026-03-09	375.747
12080	170	2026-03-10	382.969
12081	170	2026-03-11	385.931
12082	170	2026-03-12	393.071
12083	170	2026-03-13	394.048
12084	170	2026-03-14	399.491
12085	170	2026-03-15	409.314
12086	170	2026-03-16	411.043
12087	170	2026-03-17	419.098
12088	170	2026-03-18	420.880
12089	170	2026-03-19	426.366
12090	170	2026-03-20	428.710
12091	170	2026-03-21	436.251
12092	170	2026-03-22	444.021
12093	170	2026-03-23	452.810
12094	170	2026-03-24	462.797
12095	170	2026-03-25	463.315
12096	170	2026-03-26	469.750
12097	170	2026-03-27	475.377
12098	170	2026-03-28	483.773
12099	170	2026-03-29	485.288
12100	170	2026-03-30	491.744
12101	170	2026-03-31	496.220
12191	165	2026-03-01	303.886
12192	165	2026-03-02	312.961
12193	165	2026-03-03	319.982
12194	165	2026-03-04	322.996
12195	165	2026-03-05	326.734
12196	165	2026-03-06	329.254
12197	165	2026-03-07	331.735
12198	165	2026-03-08	334.174
12199	165	2026-03-09	343.471
12200	165	2026-03-10	349.203
12201	165	2026-03-11	350.648
12202	165	2026-03-12	355.031
12203	165	2026-03-13	360.730
12204	165	2026-03-14	367.203
12205	165	2026-03-15	371.359
12206	165	2026-03-16	371.923
12207	165	2026-03-17	378.646
12208	165	2026-03-18	379.825
12209	165	2026-03-19	382.993
12210	165	2026-03-20	386.773
12211	165	2026-03-21	391.405
12212	165	2026-03-22	396.806
12213	165	2026-03-23	406.064
12214	165	2026-03-24	411.462
12215	165	2026-03-25	417.980
12216	165	2026-03-26	420.641
12217	165	2026-03-27	429.319
12218	165	2026-03-28	436.974
12219	165	2026-03-29	445.102
12220	165	2026-03-30	454.088
12221	165	2026-03-31	461.128
12311	173	2026-03-01	288.448
12312	173	2026-03-02	297.736
12313	173	2026-03-03	301.232
12314	173	2026-03-04	308.940
12315	173	2026-03-05	310.819
12316	173	2026-03-06	316.515
12317	173	2026-03-07	326.470
12318	173	2026-03-08	334.123
12319	173	2026-03-09	334.244
12320	173	2026-03-10	339.453
12321	173	2026-03-11	345.014
12322	173	2026-03-12	354.086
12323	173	2026-03-13	355.918
12324	173	2026-03-14	360.068
12325	173	2026-03-15	362.237
12326	173	2026-03-16	371.965
12327	173	2026-03-17	379.286
12328	173	2026-03-18	388.561
12329	173	2026-03-19	397.682
12330	173	2026-03-20	405.220
12331	173	2026-03-21	407.887
12332	173	2026-03-22	415.150
12333	173	2026-03-23	416.901
12334	173	2026-03-24	422.975
12335	173	2026-03-25	430.440
12336	173	2026-03-26	437.389
12337	173	2026-03-27	445.581
12338	173	2026-03-28	447.054
12339	173	2026-03-29	454.650
12340	173	2026-03-30	457.864
12341	173	2026-03-31	467.758
12431	169	2026-03-01	285.392
12432	169	2026-03-02	291.597
12433	169	2026-03-03	295.478
12434	169	2026-03-04	297.154
12435	169	2026-03-05	306.898
12436	169	2026-03-06	315.420
12437	169	2026-03-07	321.000
12438	169	2026-03-08	325.271
12439	169	2026-03-09	327.179
12440	169	2026-03-10	336.587
12441	169	2026-03-11	339.919
12442	169	2026-03-12	341.014
12443	169	2026-03-13	346.594
12444	169	2026-03-14	346.955
12445	169	2026-03-15	355.962
12446	169	2026-03-16	359.261
12447	169	2026-03-17	366.392
12448	169	2026-03-18	370.239
12449	169	2026-03-19	375.942
12450	169	2026-03-20	385.815
12451	169	2026-03-21	390.600
12452	169	2026-03-22	393.120
12453	169	2026-03-23	398.663
12454	169	2026-03-24	404.075
12455	169	2026-03-25	409.163
12456	169	2026-03-26	416.744
12457	169	2026-03-27	422.144
12458	169	2026-03-28	423.690
12459	169	2026-03-29	430.876
12460	169	2026-03-30	431.846
12461	169	2026-03-31	441.490
12551	176	2026-03-01	302.940
12552	176	2026-03-02	311.742
12553	176	2026-03-03	317.318
12554	176	2026-03-04	318.943
12555	176	2026-03-05	319.275
12556	176	2026-03-06	327.646
12557	176	2026-03-07	329.340
12558	176	2026-03-08	336.797
12559	176	2026-03-09	342.680
12560	176	2026-03-10	351.944
12561	176	2026-03-11	353.962
12562	176	2026-03-12	356.896
12563	176	2026-03-13	360.490
12564	176	2026-03-14	362.508
12565	176	2026-03-15	371.580
12566	176	2026-03-16	381.485
12567	176	2026-03-17	382.128
12568	176	2026-03-18	383.601
12569	176	2026-03-19	387.652
12570	176	2026-03-20	391.777
12571	176	2026-03-21	401.426
12572	176	2026-03-22	405.955
12573	176	2026-03-23	408.424
12574	176	2026-03-24	409.188
12575	176	2026-03-25	418.074
12576	176	2026-03-26	425.775
12577	176	2026-03-27	428.350
12578	176	2026-03-28	437.886
12579	176	2026-03-29	443.164
12580	176	2026-03-30	452.658
12581	176	2026-03-31	455.190
12671	166	2026-03-01	281.521
12672	166	2026-03-02	289.371
12673	166	2026-03-03	298.916
12674	166	2026-03-04	302.651
12675	166	2026-03-05	307.072
12676	166	2026-03-06	310.644
12677	166	2026-03-07	313.435
12678	166	2026-03-08	319.146
12679	166	2026-03-09	326.635
12680	166	2026-03-10	331.253
12681	166	2026-03-11	336.831
12682	166	2026-03-12	337.467
12683	166	2026-03-13	342.085
12684	166	2026-03-14	345.050
12685	166	2026-03-15	348.133
12686	166	2026-03-16	355.578
12687	166	2026-03-17	363.511
12688	166	2026-03-18	366.148
12689	166	2026-03-19	367.292
12690	166	2026-03-20	371.276
12691	166	2026-03-21	375.342
12692	166	2026-03-22	384.780
12693	166	2026-03-23	386.403
12694	166	2026-03-24	390.939
12695	166	2026-03-25	391.399
12696	166	2026-03-26	397.770
12697	166	2026-03-27	400.508
12698	166	2026-03-28	410.311
12699	166	2026-03-29	419.628
12700	166	2026-03-30	428.124
12701	166	2026-03-31	437.354
12791	163	2026-03-01	275.307
12792	163	2026-03-02	283.446
12793	163	2026-03-03	284.106
12794	163	2026-03-04	290.471
12795	163	2026-03-05	297.177
12796	163	2026-03-06	297.606
12797	163	2026-03-07	301.135
12798	163	2026-03-08	309.220
12799	163	2026-03-09	315.275
12800	163	2026-03-10	325.262
12801	163	2026-03-11	334.357
12802	163	2026-03-12	336.689
12803	163	2026-03-13	342.543
12804	163	2026-03-14	349.015
12805	163	2026-03-15	349.768
12806	163	2026-03-16	358.212
12807	163	2026-03-17	364.922
12808	163	2026-03-18	367.551
12809	163	2026-03-19	370.637
12810	163	2026-03-20	376.676
12811	163	2026-03-21	377.884
12812	163	2026-03-22	380.686
12813	163	2026-03-23	387.448
12814	163	2026-03-24	390.098
12815	163	2026-03-25	393.579
12816	163	2026-03-26	394.980
12817	163	2026-03-27	399.118
12818	163	2026-03-28	401.870
12819	163	2026-03-29	409.266
12820	163	2026-03-30	416.275
12821	163	2026-03-31	425.157
12911	168	2026-03-01	307.465
12912	168	2026-03-02	316.549
12913	168	2026-03-03	321.670
12914	168	2026-03-04	325.275
12915	168	2026-03-05	327.789
12916	168	2026-03-06	330.588
12917	168	2026-03-07	333.667
12918	168	2026-03-08	340.258
12919	168	2026-03-09	345.602
12920	168	2026-03-10	352.053
12921	168	2026-03-11	353.857
12922	168	2026-03-12	359.080
12923	168	2026-03-13	366.441
12924	168	2026-03-14	376.220
12925	168	2026-03-15	381.340
12926	168	2026-03-16	387.249
12927	168	2026-03-17	387.756
12928	168	2026-03-18	388.717
12929	168	2026-03-19	390.357
12930	168	2026-03-20	392.487
12931	168	2026-03-21	395.235
12932	168	2026-03-22	396.389
12933	168	2026-03-23	402.325
12934	168	2026-03-24	402.776
12935	168	2026-03-25	408.303
12936	168	2026-03-26	414.837
12937	168	2026-03-27	421.291
12938	168	2026-03-28	429.776
12939	168	2026-03-29	433.786
12940	168	2026-03-30	443.126
12941	168	2026-03-31	447.371
\.


--
-- TOC entry 5351 (class 0 OID 19296)
-- Dependencies: 234
-- Data for Name: fct_device_readings_2026_04; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_04 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
11022	175	2026-04-01	475.739
11023	175	2026-04-02	484.670
11024	175	2026-04-03	491.069
11025	175	2026-04-04	500.893
11026	175	2026-04-05	507.991
11027	175	2026-04-06	510.935
11028	175	2026-04-07	516.099
11029	175	2026-04-08	521.718
11030	175	2026-04-09	525.465
11031	175	2026-04-10	535.308
11032	175	2026-04-11	542.295
11033	175	2026-04-12	550.637
11034	175	2026-04-13	559.259
11035	175	2026-04-14	559.539
11036	175	2026-04-15	561.583
11037	175	2026-04-16	570.205
11038	175	2026-04-17	577.079
11039	175	2026-04-18	582.875
11040	175	2026-04-19	592.337
11041	175	2026-04-20	601.107
11042	175	2026-04-21	610.118
11043	175	2026-04-22	610.854
11044	175	2026-04-23	611.766
11045	175	2026-04-24	617.582
11046	175	2026-04-25	619.111
11047	175	2026-04-26	619.973
11048	175	2026-04-27	622.667
11049	175	2026-04-28	625.452
11050	175	2026-04-29	626.523
11051	175	2026-04-30	629.622
11142	179	2026-04-01	453.510
11143	179	2026-04-02	461.844
11144	179	2026-04-03	468.180
11145	179	2026-04-04	476.582
11146	179	2026-04-05	481.571
11147	179	2026-04-06	488.003
11148	179	2026-04-07	493.987
11149	179	2026-04-08	500.300
11150	179	2026-04-09	500.448
11151	179	2026-04-10	501.026
11152	179	2026-04-11	503.254
11153	179	2026-04-12	511.124
11154	179	2026-04-13	514.719
11155	179	2026-04-14	516.251
11156	179	2026-04-15	521.037
11157	179	2026-04-16	528.604
11158	179	2026-04-17	535.168
11159	179	2026-04-18	535.352
11160	179	2026-04-19	535.644
11161	179	2026-04-20	542.051
11162	179	2026-04-21	547.708
11163	179	2026-04-22	554.028
11164	179	2026-04-23	561.689
11165	179	2026-04-24	562.695
11166	179	2026-04-25	570.658
11167	179	2026-04-26	573.514
11168	179	2026-04-27	582.057
11169	179	2026-04-28	589.881
11170	179	2026-04-29	592.631
11171	179	2026-04-30	596.777
11262	172	2026-04-01	490.792
11263	172	2026-04-02	492.406
11264	172	2026-04-03	496.262
11265	172	2026-04-04	501.028
11266	172	2026-04-05	506.935
11267	172	2026-04-06	512.246
11268	172	2026-04-07	513.889
11269	172	2026-04-08	523.056
11270	172	2026-04-09	532.871
11271	172	2026-04-10	537.787
11272	172	2026-04-11	546.464
11273	172	2026-04-12	554.210
11274	172	2026-04-13	560.932
11275	172	2026-04-14	561.525
11276	172	2026-04-15	564.705
11277	172	2026-04-16	567.848
11278	172	2026-04-17	576.605
11279	172	2026-04-18	585.723
11280	172	2026-04-19	588.467
11281	172	2026-04-20	589.204
11282	172	2026-04-21	598.279
11283	172	2026-04-22	603.979
11284	172	2026-04-23	609.692
11285	172	2026-04-24	610.527
11286	172	2026-04-25	620.307
11287	172	2026-04-26	626.523
11288	172	2026-04-27	629.759
11289	172	2026-04-28	635.604
11290	172	2026-04-29	643.797
11291	172	2026-04-30	647.623
11382	167	2026-04-01	456.417
11383	167	2026-04-02	464.267
11384	167	2026-04-03	471.564
11385	167	2026-04-04	480.636
11386	167	2026-04-05	486.582
11387	167	2026-04-06	489.610
11388	167	2026-04-07	497.659
11389	167	2026-04-08	504.202
11390	167	2026-04-09	510.018
11391	167	2026-04-10	514.874
11392	167	2026-04-11	520.956
11393	167	2026-04-12	529.600
11394	167	2026-04-13	539.548
11395	167	2026-04-14	543.074
11396	167	2026-04-15	547.252
11397	167	2026-04-16	547.461
11398	167	2026-04-17	555.652
11399	167	2026-04-18	563.474
11400	167	2026-04-19	564.706
11401	167	2026-04-20	569.614
11402	167	2026-04-21	574.109
11403	167	2026-04-22	578.605
11404	167	2026-04-23	580.793
11405	167	2026-04-24	584.665
11406	167	2026-04-25	589.246
11407	167	2026-04-26	590.718
11408	167	2026-04-27	591.745
11409	167	2026-04-28	591.886
11410	167	2026-04-29	592.060
11411	167	2026-04-30	601.331
11502	177	2026-04-01	430.690
11503	177	2026-04-02	438.714
11504	177	2026-04-03	439.289
11505	177	2026-04-04	447.631
11506	177	2026-04-05	452.630
11507	177	2026-04-06	458.219
11508	177	2026-04-07	467.223
11509	177	2026-04-08	472.241
11510	177	2026-04-09	481.318
11511	177	2026-04-10	486.699
11512	177	2026-04-11	495.546
11513	177	2026-04-12	498.412
11514	177	2026-04-13	500.678
11515	177	2026-04-14	510.277
11516	177	2026-04-15	513.003
11517	177	2026-04-16	519.414
11518	177	2026-04-17	528.186
11519	177	2026-04-18	530.449
11520	177	2026-04-19	538.018
11521	177	2026-04-20	545.642
11522	177	2026-04-21	551.705
11523	177	2026-04-22	561.062
11524	177	2026-04-23	570.556
11525	177	2026-04-24	572.436
11526	177	2026-04-25	575.062
11527	177	2026-04-26	577.974
11528	177	2026-04-27	582.740
11529	177	2026-04-28	587.478
11530	177	2026-04-29	590.367
11531	177	2026-04-30	596.061
11622	174	2026-04-01	460.086
11623	174	2026-04-02	460.279
11624	174	2026-04-03	466.642
11625	174	2026-04-04	471.459
11626	174	2026-04-05	475.550
11627	174	2026-04-06	484.601
11628	174	2026-04-07	494.041
11629	174	2026-04-08	499.833
11630	174	2026-04-09	502.238
11631	174	2026-04-10	506.333
11632	174	2026-04-11	516.150
11633	174	2026-04-12	517.758
11634	174	2026-04-13	525.434
11635	174	2026-04-14	527.201
11636	174	2026-04-15	534.938
11637	174	2026-04-16	535.863
11638	174	2026-04-17	543.804
11639	174	2026-04-18	549.222
11640	174	2026-04-19	554.610
11641	174	2026-04-20	555.841
11642	174	2026-04-21	558.274
11643	174	2026-04-22	566.261
11644	174	2026-04-23	575.240
11645	174	2026-04-24	580.373
11646	174	2026-04-25	584.307
11647	174	2026-04-26	590.885
11648	174	2026-04-27	592.873
11649	174	2026-04-28	601.605
11650	174	2026-04-29	605.289
11651	174	2026-04-30	613.827
11742	171	2026-04-01	491.017
11743	171	2026-04-02	495.860
11744	171	2026-04-03	504.019
11745	171	2026-04-04	510.857
11746	171	2026-04-05	515.388
11747	171	2026-04-06	519.414
11748	171	2026-04-07	522.837
11749	171	2026-04-08	527.522
11750	171	2026-04-09	536.851
11751	171	2026-04-10	542.332
11752	171	2026-04-11	551.197
11753	171	2026-04-12	557.390
11754	171	2026-04-13	564.541
11755	171	2026-04-14	566.474
11756	171	2026-04-15	568.172
11757	171	2026-04-16	574.821
11758	171	2026-04-17	580.069
11759	171	2026-04-18	580.427
11760	171	2026-04-19	589.296
11761	171	2026-04-20	596.098
11762	171	2026-04-21	598.306
11763	171	2026-04-22	601.993
11764	171	2026-04-23	603.130
11765	171	2026-04-24	604.314
11766	171	2026-04-25	607.255
11767	171	2026-04-26	611.225
11768	171	2026-04-27	611.418
11769	171	2026-04-28	611.593
11770	171	2026-04-29	621.202
11771	171	2026-04-30	622.297
11862	178	2026-04-01	535.167
11863	178	2026-04-02	536.674
11864	178	2026-04-03	545.029
11865	178	2026-04-04	550.361
11866	178	2026-04-05	557.725
11867	178	2026-04-06	559.865
11868	178	2026-04-07	563.794
11869	178	2026-04-08	569.478
11870	178	2026-04-09	573.831
11871	178	2026-04-10	582.678
11872	178	2026-04-11	590.106
11873	178	2026-04-12	591.262
11874	178	2026-04-13	597.759
11875	178	2026-04-14	604.658
11876	178	2026-04-15	609.465
11877	178	2026-04-16	619.355
11878	178	2026-04-17	626.292
11879	178	2026-04-18	631.526
11880	178	2026-04-19	635.210
11881	178	2026-04-20	639.908
11882	178	2026-04-21	641.448
11883	178	2026-04-22	650.822
11884	178	2026-04-23	651.453
11885	178	2026-04-24	659.189
11886	178	2026-04-25	665.635
11887	178	2026-04-26	668.815
11888	178	2026-04-27	669.008
11889	178	2026-04-28	672.473
11890	178	2026-04-29	674.079
11891	178	2026-04-30	679.616
11982	164	2026-04-01	468.622
11983	164	2026-04-02	470.964
11984	164	2026-04-03	479.416
11985	164	2026-04-04	486.395
11986	164	2026-04-05	490.193
11987	164	2026-04-06	497.552
11988	164	2026-04-07	506.585
11989	164	2026-04-08	510.181
11990	164	2026-04-09	514.967
11991	164	2026-04-10	522.042
11992	164	2026-04-11	530.774
11993	164	2026-04-12	539.842
11994	164	2026-04-13	545.304
11995	164	2026-04-14	551.631
11996	164	2026-04-15	556.758
11997	164	2026-04-16	566.178
11998	164	2026-04-17	569.904
11999	164	2026-04-18	574.512
12000	164	2026-04-19	575.754
12001	164	2026-04-20	581.115
12002	164	2026-04-21	585.015
12003	164	2026-04-22	588.928
12004	164	2026-04-23	595.891
12005	164	2026-04-24	601.170
12006	164	2026-04-25	604.112
12007	164	2026-04-26	607.360
12008	164	2026-04-27	612.879
12009	164	2026-04-28	617.165
12010	164	2026-04-29	621.732
12011	164	2026-04-30	631.447
12102	170	2026-04-01	499.361
12103	170	2026-04-02	508.719
12104	170	2026-04-03	512.548
12105	170	2026-04-04	518.598
12106	170	2026-04-05	518.776
12107	170	2026-04-06	522.635
12108	170	2026-04-07	529.771
12109	170	2026-04-08	534.107
12110	170	2026-04-09	537.177
12111	170	2026-04-10	543.512
12112	170	2026-04-11	544.269
12113	170	2026-04-12	549.446
12114	170	2026-04-13	554.027
12115	170	2026-04-14	555.808
12116	170	2026-04-15	565.161
12117	170	2026-04-16	573.605
12118	170	2026-04-17	583.192
12119	170	2026-04-18	588.669
12120	170	2026-04-19	593.272
12121	170	2026-04-20	595.230
12122	170	2026-04-21	595.463
12123	170	2026-04-22	604.992
12124	170	2026-04-23	608.052
12125	170	2026-04-24	613.375
12126	170	2026-04-25	614.553
12127	170	2026-04-26	616.706
12128	170	2026-04-27	619.432
12129	170	2026-04-28	623.549
12130	170	2026-04-29	631.394
12131	170	2026-04-30	639.307
12222	165	2026-04-01	462.931
12223	165	2026-04-02	468.901
12224	165	2026-04-03	472.161
12225	165	2026-04-04	479.470
12226	165	2026-04-05	485.403
12227	165	2026-04-06	491.429
12228	165	2026-04-07	497.290
12229	165	2026-04-08	502.439
12230	165	2026-04-09	506.083
12231	165	2026-04-10	509.265
12232	165	2026-04-11	515.216
12233	165	2026-04-12	520.887
12234	165	2026-04-13	525.547
12235	165	2026-04-14	532.324
12236	165	2026-04-15	540.728
12237	165	2026-04-16	548.301
12238	165	2026-04-17	555.922
12239	165	2026-04-18	557.020
12240	165	2026-04-19	566.825
12241	165	2026-04-20	575.049
12242	165	2026-04-21	584.910
12243	165	2026-04-22	591.275
12244	165	2026-04-23	596.011
12245	165	2026-04-24	603.137
12246	165	2026-04-25	603.568
12247	165	2026-04-26	610.103
12248	165	2026-04-27	610.806
12249	165	2026-04-28	612.275
12250	165	2026-04-29	618.521
12251	165	2026-04-30	620.227
12342	173	2026-04-01	469.421
12343	173	2026-04-02	473.218
12344	173	2026-04-03	480.352
12345	173	2026-04-04	485.049
12346	173	2026-04-05	489.569
12347	173	2026-04-06	494.548
12348	173	2026-04-07	494.985
12349	173	2026-04-08	502.448
12350	173	2026-04-09	508.294
12351	173	2026-04-10	509.786
12352	173	2026-04-11	510.275
12353	173	2026-04-12	516.542
12354	173	2026-04-13	521.866
12355	173	2026-04-14	530.912
12356	173	2026-04-15	533.396
12357	173	2026-04-16	534.551
12358	173	2026-04-17	535.114
12359	173	2026-04-18	538.283
12360	173	2026-04-19	545.653
12361	173	2026-04-20	554.625
12362	173	2026-04-21	562.882
12363	173	2026-04-22	572.328
12364	173	2026-04-23	578.828
12365	173	2026-04-24	580.590
12366	173	2026-04-25	583.775
12367	173	2026-04-26	590.688
12368	173	2026-04-27	598.891
12369	173	2026-04-28	604.574
12370	173	2026-04-29	611.528
12371	173	2026-04-30	620.854
12462	169	2026-04-01	448.976
12463	169	2026-04-02	454.752
12464	169	2026-04-03	462.027
12465	169	2026-04-04	463.783
12466	169	2026-04-05	472.539
12467	169	2026-04-06	474.636
12468	169	2026-04-07	482.196
12469	169	2026-04-08	485.578
12470	169	2026-04-09	488.279
12471	169	2026-04-10	490.091
12472	169	2026-04-11	494.108
12473	169	2026-04-12	496.070
12474	169	2026-04-13	502.713
12475	169	2026-04-14	508.484
12476	169	2026-04-15	510.625
12477	169	2026-04-16	517.687
12478	169	2026-04-17	519.410
12479	169	2026-04-18	523.976
12480	169	2026-04-19	525.100
12481	169	2026-04-20	534.467
12482	169	2026-04-21	542.320
12483	169	2026-04-22	543.830
12484	169	2026-04-23	552.581
12485	169	2026-04-24	554.058
12486	169	2026-04-25	561.846
12487	169	2026-04-26	569.274
12488	169	2026-04-27	569.802
12489	169	2026-04-28	573.075
12490	169	2026-04-29	573.968
12491	169	2026-04-30	574.810
12582	176	2026-04-01	462.903
12583	176	2026-04-02	469.527
12584	176	2026-04-03	479.293
12585	176	2026-04-04	484.771
12586	176	2026-04-05	494.053
12587	176	2026-04-06	503.760
12588	176	2026-04-07	509.961
12589	176	2026-04-08	515.651
12590	176	2026-04-09	524.830
12591	176	2026-04-10	527.590
12592	176	2026-04-11	528.308
12593	176	2026-04-12	528.447
12594	176	2026-04-13	533.377
12595	176	2026-04-14	543.021
12596	176	2026-04-15	548.172
12597	176	2026-04-16	551.859
12598	176	2026-04-17	559.294
12599	176	2026-04-18	566.680
12600	176	2026-04-19	570.368
12601	176	2026-04-20	576.544
12602	176	2026-04-21	579.731
12603	176	2026-04-22	588.653
12604	176	2026-04-23	595.558
12605	176	2026-04-24	597.327
12606	176	2026-04-25	601.233
12607	176	2026-04-26	609.268
12608	176	2026-04-27	612.702
12609	176	2026-04-28	619.838
12610	176	2026-04-29	626.606
12611	176	2026-04-30	627.003
12702	166	2026-04-01	445.246
12703	166	2026-04-02	445.844
12704	166	2026-04-03	447.166
12705	166	2026-04-04	450.873
12706	166	2026-04-05	456.560
12707	166	2026-04-06	459.185
12708	166	2026-04-07	461.350
12709	166	2026-04-08	470.084
12710	166	2026-04-09	473.935
12711	166	2026-04-10	481.415
12712	166	2026-04-11	486.661
12713	166	2026-04-12	496.177
12714	166	2026-04-13	503.927
12715	166	2026-04-14	507.975
12716	166	2026-04-15	509.970
12717	166	2026-04-16	518.706
12718	166	2026-04-17	525.908
12719	166	2026-04-18	528.655
12720	166	2026-04-19	529.409
12721	166	2026-04-20	536.344
12722	166	2026-04-21	537.608
12723	166	2026-04-22	540.161
12724	166	2026-04-23	544.504
12725	166	2026-04-24	545.872
12726	166	2026-04-25	546.273
12727	166	2026-04-26	553.499
12728	166	2026-04-27	557.841
12729	166	2026-04-28	564.337
12730	166	2026-04-29	573.245
12731	166	2026-04-30	582.094
12822	163	2026-04-01	429.094
12823	163	2026-04-02	432.196
12824	163	2026-04-03	439.534
12825	163	2026-04-04	440.337
12826	163	2026-04-05	441.637
12827	163	2026-04-06	448.954
12828	163	2026-04-07	450.630
12829	163	2026-04-08	453.562
12830	163	2026-04-09	458.020
12831	163	2026-04-10	465.921
12832	163	2026-04-11	468.252
12833	163	2026-04-12	469.900
12834	163	2026-04-13	474.838
12835	163	2026-04-14	479.869
12836	163	2026-04-15	486.688
12837	163	2026-04-16	492.611
12838	163	2026-04-17	493.494
12839	163	2026-04-18	497.510
12840	163	2026-04-19	503.193
12841	163	2026-04-20	510.807
12842	163	2026-04-21	515.471
12843	163	2026-04-22	516.386
12844	163	2026-04-23	519.631
12845	163	2026-04-24	521.523
12846	163	2026-04-25	529.949
12847	163	2026-04-26	536.868
12848	163	2026-04-27	546.719
12849	163	2026-04-28	547.668
12850	163	2026-04-29	552.520
12851	163	2026-04-30	560.842
12942	168	2026-04-01	453.370
12943	168	2026-04-02	460.822
12944	168	2026-04-03	466.556
12945	168	2026-04-04	467.315
12946	168	2026-04-05	471.758
12947	168	2026-04-06	481.474
12948	168	2026-04-07	484.111
12949	168	2026-04-08	486.135
12950	168	2026-04-09	495.634
12951	168	2026-04-10	496.284
12952	168	2026-04-11	502.826
12953	168	2026-04-12	505.357
12954	168	2026-04-13	512.144
12955	168	2026-04-14	516.855
12956	168	2026-04-15	522.729
12957	168	2026-04-16	530.831
12958	168	2026-04-17	538.056
12959	168	2026-04-18	546.445
12960	168	2026-04-19	549.770
12961	168	2026-04-20	550.315
12962	168	2026-04-21	552.334
12963	168	2026-04-22	556.679
12964	168	2026-04-23	563.444
12965	168	2026-04-24	564.882
12966	168	2026-04-25	568.822
12967	168	2026-04-26	574.812
12968	168	2026-04-27	583.136
12969	168	2026-04-28	587.869
12970	168	2026-04-29	593.030
12971	168	2026-04-30	602.095
\.


--
-- TOC entry 5352 (class 0 OID 19309)
-- Dependencies: 235
-- Data for Name: fct_device_readings_2026_05; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_05 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
\.


--
-- TOC entry 5355 (class 0 OID 19348)
-- Dependencies: 238
-- Data for Name: fct_device_readings_2026_06; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_06 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
\.


--
-- TOC entry 5356 (class 0 OID 19365)
-- Dependencies: 239
-- Data for Name: fct_device_readings_2026_07; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_07 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
\.


--
-- TOC entry 5348 (class 0 OID 17473)
-- Dependencies: 229
-- Data for Name: t_device_installation; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.t_device_installation (device_installation_id, device_id, location_id, device_type_id, initial_value, start_date, end_date) FROM stdin;
163	2	1	2	0.000	2026-01-01	\N
164	3	1	3	0.000	2026-01-01	\N
165	4	1	4	0.000	2026-01-01	\N
166	5	2	1	0.000	2026-01-01	\N
167	6	2	2	0.000	2026-01-01	\N
168	7	2	3	0.000	2026-01-01	\N
169	8	2	4	0.000	2026-01-01	\N
170	9	3	1	0.000	2026-01-01	\N
171	10	3	2	0.000	2026-01-01	\N
172	11	3	3	0.000	2026-01-01	\N
173	12	3	4	0.000	2026-01-01	\N
174	13	4	1	0.000	2026-01-01	\N
175	14	4	2	0.000	2026-01-01	\N
176	15	4	3	0.000	2026-01-01	\N
177	16	4	4	0.000	2026-01-01	\N
162	1	1	1	0.000	2026-01-01	2026-01-15
178	1	5	1	88.501	2026-01-16	\N
179	17	1	1	0.000	2026-01-16	\N
\.


--
-- TOC entry 5341 (class 0 OID 16468)
-- Dependencies: 222
-- Data for Name: t_dim_location; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.t_dim_location (location_id, city, street, house_number, flat_number) FROM stdin;
1	Minsk	Nezavisimosty	177	1
2	Minsk	Nezavisimosty	34	5
3	Minsk	Lenina	21	82
4	Minsk	Nezavisimosty	177	2
5	Minsk	Nezavisimosty	177	3
6	Minsk	Nezavisimosty	177	4
7	Minsk	Lenina	21	10
8	Minsk	Lenina	21	15
9	Minsk	Pushkina	5	1
10	Minsk	Pushkina	5	2
11	Minsk	Pushkina	5	3
12	Minsk	Pobediteley	12	45
13	Grodno	Sovetskaya	8	12
\.


--
-- TOC entry 5347 (class 0 OID 17461)
-- Dependencies: 228
-- Data for Name: t_dim_metering_device; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.t_dim_metering_device (device_id, device_serial_number) FROM stdin;
1	CB-402917
2	19356240
3	08529364
4	75402357
5	12312230
6	GH-322333
7	261048523
8	CB-999999
9	CB-888888
10	EL-001234
11	EL-005678
12	GAS-777777
13	GAS-888888
14	WM-111111
15	WM-222222
16	HM-333333
17	HM-444444
18	CB-555555
19	EL-666666
\.


--
-- TOC entry 5343 (class 0 OID 16493)
-- Dependencies: 224
-- Data for Name: t_dim_metering_device_type; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.t_dim_metering_device_type (device_type_id, device_type) FROM stdin;
1	Cold Water Meter
2	Hot Water Meter
3	Electricity Meter
4	Gas Meter
\.


--
-- TOC entry 5349 (class 0 OID 17749)
-- Dependencies: 230
-- Data for Name: v_new_start_date; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.v_new_start_date ("coalesce") FROM stdin;
2026-02-15
\.


--
-- TOC entry 5366 (class 0 OID 0)
-- Dependencies: 227
-- Name: seq_device_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_id', 19, true);


--
-- TOC entry 5367 (class 0 OID 0)
-- Dependencies: 225
-- Name: seq_device_installation_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_installation_id', 179, true);


--
-- TOC entry 5368 (class 0 OID 0)
-- Dependencies: 226
-- Name: seq_device_reading_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_reading_id', 12971, true);


--
-- TOC entry 5369 (class 0 OID 0)
-- Dependencies: 223
-- Name: seq_device_type_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_type_id', 4, true);


--
-- TOC entry 5370 (class 0 OID 0)
-- Dependencies: 221
-- Name: seq_location_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_location_id', 13, true);


--
-- TOC entry 5150 (class 2606 OID 19241)
-- Name: fct_device_readings_archive fct_device_readings_archive_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_archive
    ADD CONSTRAINT fct_device_readings_archive_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5153 (class 2606 OID 19248)
-- Name: fct_device_readings_2026_01 fct_device_readings_2026_01_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_01
    ADD CONSTRAINT fct_device_readings_2026_01_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5162 (class 2606 OID 19327)
-- Name: fct_device_readings_2026_02 fct_device_readings_2026_02_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_02
    ADD CONSTRAINT fct_device_readings_2026_02_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5146 (class 2606 OID 19226)
-- Name: fct_device_readings fct_device_readings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings
    ADD CONSTRAINT fct_device_readings_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5165 (class 2606 OID 19340)
-- Name: fct_device_readings_2026_03 fct_device_readings_2026_03_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_03
    ADD CONSTRAINT fct_device_readings_2026_03_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5156 (class 2606 OID 19301)
-- Name: fct_device_readings_2026_04 fct_device_readings_2026_04_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_04
    ADD CONSTRAINT fct_device_readings_2026_04_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5159 (class 2606 OID 19314)
-- Name: fct_device_readings_2026_05 fct_device_readings_2026_05_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_05
    ADD CONSTRAINT fct_device_readings_2026_05_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5168 (class 2606 OID 19353)
-- Name: fct_device_readings_2026_06 fct_device_readings_2026_06_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_06
    ADD CONSTRAINT fct_device_readings_2026_06_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5171 (class 2606 OID 19370)
-- Name: fct_device_readings_2026_07 fct_device_readings_2026_07_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_07
    ADD CONSTRAINT fct_device_readings_2026_07_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5140 (class 2606 OID 17485)
-- Name: t_device_installation reject_device_overlap; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT reject_device_overlap EXCLUDE USING gist (device_id WITH =, daterange(start_date, COALESCE(end_date, 'infinity'::date), '[]'::text) WITH &&);


--
-- TOC entry 5142 (class 2606 OID 17487)
-- Name: t_device_installation reject_location_type_overlap; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT reject_location_type_overlap EXCLUDE USING gist (location_id WITH =, device_type_id WITH =, daterange(start_date, COALESCE(end_date, 'infinity'::date), '[]'::text) WITH &&);


--
-- TOC entry 5144 (class 2606 OID 17483)
-- Name: t_device_installation t_device_installation_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_pkey PRIMARY KEY (device_installation_id);


--
-- TOC entry 5132 (class 2606 OID 16479)
-- Name: t_dim_location t_dim_location_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_location
    ADD CONSTRAINT t_dim_location_pkey PRIMARY KEY (location_id);


--
-- TOC entry 5136 (class 2606 OID 17472)
-- Name: t_dim_metering_device t_dim_metering_device_device_serial_number_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device
    ADD CONSTRAINT t_dim_metering_device_device_serial_number_key UNIQUE (device_serial_number);


--
-- TOC entry 5138 (class 2606 OID 17470)
-- Name: t_dim_metering_device t_dim_metering_device_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device
    ADD CONSTRAINT t_dim_metering_device_pkey PRIMARY KEY (device_id);


--
-- TOC entry 5134 (class 2606 OID 16502)
-- Name: t_dim_metering_device_type t_dim_metering_device_type_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device_type
    ADD CONSTRAINT t_dim_metering_device_type_pkey PRIMARY KEY (device_type_id);


--
-- TOC entry 5148 (class 1259 OID 19242)
-- Name: fct_device_readings_archive_installation_id_reading_date_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fct_device_readings_archive_installation_id_reading_date_idx ON ONLY public.fct_device_readings_archive USING btree (installation_id, reading_date);


--
-- TOC entry 5151 (class 1259 OID 19249)
-- Name: fct_device_readings_2026_01_installation_id_reading_date_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fct_device_readings_2026_01_installation_id_reading_date_idx ON public.fct_device_readings_2026_01 USING btree (installation_id, reading_date);


--
-- TOC entry 5160 (class 1259 OID 19328)
-- Name: fct_device_readings_2026_02_installation_id_reading_date_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fct_device_readings_2026_02_installation_id_reading_date_idx ON public.fct_device_readings_2026_02 USING btree (installation_id, reading_date);


--
-- TOC entry 5147 (class 1259 OID 19232)
-- Name: ix_fct_readings_install_date; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX ix_fct_readings_install_date ON ONLY public.fct_device_readings USING btree (installation_id, reading_date);


--
-- TOC entry 5163 (class 1259 OID 19341)
-- Name: fct_device_readings_2026_03_installation_id_reading_date_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fct_device_readings_2026_03_installation_id_reading_date_idx ON public.fct_device_readings_2026_03 USING btree (installation_id, reading_date);


--
-- TOC entry 5154 (class 1259 OID 19302)
-- Name: fct_device_readings_2026_04_installation_id_reading_date_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fct_device_readings_2026_04_installation_id_reading_date_idx ON public.fct_device_readings_2026_04 USING btree (installation_id, reading_date);


--
-- TOC entry 5157 (class 1259 OID 19315)
-- Name: fct_device_readings_2026_05_installation_id_reading_date_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fct_device_readings_2026_05_installation_id_reading_date_idx ON public.fct_device_readings_2026_05 USING btree (installation_id, reading_date);


--
-- TOC entry 5166 (class 1259 OID 19354)
-- Name: fct_device_readings_2026_06_installation_id_reading_date_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fct_device_readings_2026_06_installation_id_reading_date_idx ON public.fct_device_readings_2026_06 USING btree (installation_id, reading_date);


--
-- TOC entry 5169 (class 1259 OID 19371)
-- Name: fct_device_readings_2026_07_installation_id_reading_date_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX fct_device_readings_2026_07_installation_id_reading_date_idx ON public.fct_device_readings_2026_07 USING btree (installation_id, reading_date);


--
-- TOC entry 5172 (class 0 OID 0)
-- Name: fct_device_readings_2026_01_installation_id_reading_date_idx; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_archive_installation_id_reading_date_idx ATTACH PARTITION public.fct_device_readings_2026_01_installation_id_reading_date_idx;


--
-- TOC entry 5173 (class 0 OID 0)
-- Name: fct_device_readings_2026_01_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_archive_pkey ATTACH PARTITION public.fct_device_readings_2026_01_pkey;


--
-- TOC entry 5178 (class 0 OID 0)
-- Name: fct_device_readings_2026_02_installation_id_reading_date_idx; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_archive_installation_id_reading_date_idx ATTACH PARTITION public.fct_device_readings_2026_02_installation_id_reading_date_idx;


--
-- TOC entry 5179 (class 0 OID 0)
-- Name: fct_device_readings_2026_02_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_archive_pkey ATTACH PARTITION public.fct_device_readings_2026_02_pkey;


--
-- TOC entry 5180 (class 0 OID 0)
-- Name: fct_device_readings_2026_03_installation_id_reading_date_idx; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.ix_fct_readings_install_date ATTACH PARTITION public.fct_device_readings_2026_03_installation_id_reading_date_idx;


--
-- TOC entry 5181 (class 0 OID 0)
-- Name: fct_device_readings_2026_03_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_03_pkey;


--
-- TOC entry 5174 (class 0 OID 0)
-- Name: fct_device_readings_2026_04_installation_id_reading_date_idx; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.ix_fct_readings_install_date ATTACH PARTITION public.fct_device_readings_2026_04_installation_id_reading_date_idx;


--
-- TOC entry 5175 (class 0 OID 0)
-- Name: fct_device_readings_2026_04_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_04_pkey;


--
-- TOC entry 5176 (class 0 OID 0)
-- Name: fct_device_readings_2026_05_installation_id_reading_date_idx; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.ix_fct_readings_install_date ATTACH PARTITION public.fct_device_readings_2026_05_installation_id_reading_date_idx;


--
-- TOC entry 5177 (class 0 OID 0)
-- Name: fct_device_readings_2026_05_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_05_pkey;


--
-- TOC entry 5182 (class 0 OID 0)
-- Name: fct_device_readings_2026_06_installation_id_reading_date_idx; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.ix_fct_readings_install_date ATTACH PARTITION public.fct_device_readings_2026_06_installation_id_reading_date_idx;


--
-- TOC entry 5183 (class 0 OID 0)
-- Name: fct_device_readings_2026_06_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_06_pkey;


--
-- TOC entry 5184 (class 0 OID 0)
-- Name: fct_device_readings_2026_07_installation_id_reading_date_idx; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.ix_fct_readings_install_date ATTACH PARTITION public.fct_device_readings_2026_07_installation_id_reading_date_idx;


--
-- TOC entry 5185 (class 0 OID 0)
-- Name: fct_device_readings_2026_07_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_07_pkey;


--
-- TOC entry 5189 (class 2606 OID 19227)
-- Name: fct_device_readings fct_device_readings_installation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE public.fct_device_readings
    ADD CONSTRAINT fct_device_readings_installation_id_fkey FOREIGN KEY (installation_id) REFERENCES public.t_device_installation(device_installation_id) ON DELETE CASCADE;


--
-- TOC entry 5190 (class 2606 OID 19250)
-- Name: fct_device_readings_2026_01 fct_device_readings_installation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_01
    ADD CONSTRAINT fct_device_readings_installation_id_fkey FOREIGN KEY (installation_id) REFERENCES public.t_device_installation(device_installation_id) ON DELETE CASCADE;


--
-- TOC entry 5191 (class 2606 OID 19329)
-- Name: fct_device_readings_2026_02 fct_device_readings_installation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_02
    ADD CONSTRAINT fct_device_readings_installation_id_fkey FOREIGN KEY (installation_id) REFERENCES public.t_device_installation(device_installation_id) ON DELETE CASCADE;


--
-- TOC entry 5186 (class 2606 OID 17488)
-- Name: t_device_installation t_device_installation_device_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_device_id_fkey FOREIGN KEY (device_id) REFERENCES public.t_dim_metering_device(device_id) ON DELETE CASCADE;


--
-- TOC entry 5187 (class 2606 OID 17498)
-- Name: t_device_installation t_device_installation_device_type_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_device_type_id_fkey FOREIGN KEY (device_type_id) REFERENCES public.t_dim_metering_device_type(device_type_id) ON DELETE RESTRICT;


--
-- TOC entry 5188 (class 2606 OID 17493)
-- Name: t_device_installation t_device_installation_location_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_location_id_fkey FOREIGN KEY (location_id) REFERENCES public.t_dim_location(location_id) ON DELETE CASCADE;


-- Completed on 2026-06-15 07:50:24

--
-- PostgreSQL database dump complete
--

\unrestrict 1grEfIb0Acoal6IZ4pxSg9JI17c8XYYKtU8N0o7B4AA6EatB05mrW82G9g7XkJJ


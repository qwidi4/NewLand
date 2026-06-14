--
-- PostgreSQL database dump
--

\restrict GbFQrzFWhWGcIjjXle4mOoGVngmhfjKMXLPkWE1tOx7CYZctgE2Yy6CH6P9Ocw9

-- Dumped from database version 18.4
-- Dumped by pg_dump version 18.4

-- Started on 2026-06-14 11:09:37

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
-- TOC entry 2 (class 3079 OID 16515)
-- Name: btree_gist; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA public;


--
-- TOC entry 5330 (class 0 OID 0)
-- Dependencies: 2
-- Name: EXTENSION btree_gist; Type: COMMENT; Schema: -; Owner: 
--

COMMENT ON EXTENSION btree_gist IS 'support for indexing common datatypes in GiST';


--
-- TOC entry 413 (class 1255 OID 17384)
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
                    THEN 0.000
                ELSE COALESCE(
                    (SELECT r.reading_value FROM FCT_DEVICE_READINGS r
                      WHERE r.installation_id = ai.Device_installation_id
                            AND r.reading_date >= ai.search_start
                      ORDER BY r.reading_date LIMIT 1),
                    ai.Initial_value
                )
            END AS first_reading,
            COALESCE(
                (SELECT r.reading_value FROM FCT_DEVICE_READINGS r 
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
-- TOC entry 387 (class 1255 OID 17433)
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


ALTER PROCEDURE public.sp_generate_meter_readings(IN p_start_date date, IN p_days integer) OWNER TO postgres;

--
-- TOC entry 343 (class 1255 OID 17346)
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
    FROM FCT_DEVICE_READINGS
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
-- TOC entry 225 (class 1259 OID 17271)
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
-- TOC entry 229 (class 1259 OID 17619)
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

SET default_table_access_method = heap;

--
-- TOC entry 230 (class 1259 OID 17633)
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
-- TOC entry 231 (class 1259 OID 17645)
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
-- TOC entry 232 (class 1259 OID 17657)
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
-- TOC entry 233 (class 1259 OID 17669)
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
-- TOC entry 234 (class 1259 OID 17681)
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
-- TOC entry 235 (class 1259 OID 17693)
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
-- TOC entry 236 (class 1259 OID 17705)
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
-- TOC entry 227 (class 1259 OID 17461)
-- Name: t_dim_metering_device; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.t_dim_metering_device (
    device_id integer NOT NULL,
    device_serial_number character varying NOT NULL
);


ALTER TABLE public.t_dim_metering_device OWNER TO postgres;

--
-- TOC entry 226 (class 1259 OID 17460)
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
-- TOC entry 5331 (class 0 OID 0)
-- Dependencies: 226
-- Name: seq_device_id; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.seq_device_id OWNED BY public.t_dim_metering_device.device_id;


--
-- TOC entry 224 (class 1259 OID 16503)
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
-- TOC entry 223 (class 1259 OID 16493)
-- Name: t_dim_metering_device_type; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.t_dim_metering_device_type (
    device_type_id integer NOT NULL,
    device_type character varying NOT NULL
);


ALTER TABLE public.t_dim_metering_device_type OWNER TO postgres;

--
-- TOC entry 222 (class 1259 OID 16492)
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
-- TOC entry 5332 (class 0 OID 0)
-- Dependencies: 222
-- Name: seq_device_type_id; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.seq_device_type_id OWNED BY public.t_dim_metering_device_type.device_type_id;


--
-- TOC entry 221 (class 1259 OID 16468)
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
-- TOC entry 220 (class 1259 OID 16467)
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
-- TOC entry 5333 (class 0 OID 0)
-- Dependencies: 220
-- Name: seq_location_id; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.seq_location_id OWNED BY public.t_dim_location.location_id;


--
-- TOC entry 228 (class 1259 OID 17473)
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
-- TOC entry 237 (class 1259 OID 17749)
-- Name: v_new_start_date; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.v_new_start_date (
    "coalesce" date
);


ALTER TABLE public.v_new_start_date OWNER TO postgres;

--
-- TOC entry 5099 (class 0 OID 0)
-- Name: fct_device_readings_2026_01; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_01 FOR VALUES FROM ('2026-01-01') TO ('2026-02-01');


--
-- TOC entry 5100 (class 0 OID 0)
-- Name: fct_device_readings_2026_02; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_02 FOR VALUES FROM ('2026-02-01') TO ('2026-03-01');


--
-- TOC entry 5101 (class 0 OID 0)
-- Name: fct_device_readings_2026_03; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_03 FOR VALUES FROM ('2026-03-01') TO ('2026-04-01');


--
-- TOC entry 5102 (class 0 OID 0)
-- Name: fct_device_readings_2026_04; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_04 FOR VALUES FROM ('2026-04-01') TO ('2026-05-01');


--
-- TOC entry 5103 (class 0 OID 0)
-- Name: fct_device_readings_2026_05; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_05 FOR VALUES FROM ('2026-05-01') TO ('2026-06-01');


--
-- TOC entry 5104 (class 0 OID 0)
-- Name: fct_device_readings_2026_06; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_06 FOR VALUES FROM ('2026-06-01') TO ('2026-07-01');


--
-- TOC entry 5105 (class 0 OID 0)
-- Name: fct_device_readings_2026_07; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_07 FOR VALUES FROM ('2026-07-01') TO ('2026-08-01');


--
-- TOC entry 5106 (class 2604 OID 16471)
-- Name: t_dim_location location_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_location ALTER COLUMN location_id SET DEFAULT nextval('public.seq_location_id'::regclass);


--
-- TOC entry 5108 (class 2604 OID 17464)
-- Name: t_dim_metering_device device_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device ALTER COLUMN device_id SET DEFAULT nextval('public.seq_device_id'::regclass);


--
-- TOC entry 5107 (class 2604 OID 16496)
-- Name: t_dim_metering_device_type device_type_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device_type ALTER COLUMN device_type_id SET DEFAULT nextval('public.seq_device_type_id'::regclass);


--
-- TOC entry 5317 (class 0 OID 17633)
-- Dependencies: 230
-- Data for Name: fct_device_readings_2026_01; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_01 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
8748	175	2026-01-01	2.258
8749	175	2026-01-02	4.631
8750	175	2026-01-03	10.770
8751	175	2026-01-04	15.457
8752	175	2026-01-05	22.574
8753	175	2026-01-06	25.575
8754	175	2026-01-07	32.041
8755	175	2026-01-08	36.835
8756	175	2026-01-09	45.958
8757	175	2026-01-10	52.307
8758	175	2026-01-11	54.952
8759	175	2026-01-12	58.465
8760	175	2026-01-13	63.630
8761	175	2026-01-14	68.386
8762	175	2026-01-15	71.239
8763	172	2026-01-01	9.352
8764	172	2026-01-02	18.212
8765	172	2026-01-03	23.786
8766	172	2026-01-04	28.513
8767	172	2026-01-05	32.076
8768	172	2026-01-06	37.400
8769	172	2026-01-07	43.419
8770	172	2026-01-08	49.189
8771	172	2026-01-09	49.545
8772	172	2026-01-10	50.016
8773	172	2026-01-11	56.882
8774	172	2026-01-12	59.952
8775	172	2026-01-13	63.251
8776	172	2026-01-14	67.295
8777	172	2026-01-15	68.706
8778	167	2026-01-01	4.006
8779	167	2026-01-02	4.231
8780	167	2026-01-03	9.680
8781	167	2026-01-04	12.524
8782	167	2026-01-05	21.357
8783	167	2026-01-06	22.093
8784	167	2026-01-07	27.287
8785	167	2026-01-08	32.020
8786	167	2026-01-09	36.929
8787	167	2026-01-10	38.852
8788	167	2026-01-11	47.068
8789	167	2026-01-12	52.504
8790	167	2026-01-13	58.900
8791	167	2026-01-14	65.370
8792	167	2026-01-15	71.180
8793	177	2026-01-01	8.334
8794	177	2026-01-02	8.835
8795	177	2026-01-03	14.889
8796	177	2026-01-04	20.274
8797	177	2026-01-05	27.332
8798	177	2026-01-06	31.065
8799	177	2026-01-07	31.315
8800	177	2026-01-08	40.513
8801	177	2026-01-09	44.888
8802	177	2026-01-10	53.333
8803	177	2026-01-11	60.318
8804	177	2026-01-12	64.572
8805	177	2026-01-13	66.349
8806	177	2026-01-14	69.306
8807	177	2026-01-15	72.402
8808	162	2026-01-01	2.347
8809	162	2026-01-02	10.208
8810	162	2026-01-03	10.743
8811	162	2026-01-04	20.678
8812	162	2026-01-05	21.475
8813	162	2026-01-06	28.320
8814	162	2026-01-07	34.865
8815	162	2026-01-08	44.748
8816	162	2026-01-09	47.194
8817	162	2026-01-10	56.801
8818	162	2026-01-11	59.745
8819	162	2026-01-12	63.575
8820	162	2026-01-13	72.251
8821	162	2026-01-14	81.349
8822	162	2026-01-15	88.501
8823	174	2026-01-01	5.198
8824	174	2026-01-02	13.785
8825	174	2026-01-03	20.243
8826	174	2026-01-04	28.785
8827	174	2026-01-05	38.669
8828	174	2026-01-06	47.643
8829	174	2026-01-07	53.495
8830	174	2026-01-08	54.928
8831	174	2026-01-09	61.964
8832	174	2026-01-10	67.480
8833	174	2026-01-11	70.755
8834	174	2026-01-12	74.773
8835	174	2026-01-13	80.776
8836	174	2026-01-14	89.747
8837	174	2026-01-15	96.584
8838	171	2026-01-01	5.446
8839	171	2026-01-02	10.490
8840	171	2026-01-03	14.838
8841	171	2026-01-04	24.331
8842	171	2026-01-05	27.003
8843	171	2026-01-06	32.595
8844	171	2026-01-07	37.394
8845	171	2026-01-08	44.152
8846	171	2026-01-09	51.291
8847	171	2026-01-10	54.265
8848	171	2026-01-11	64.098
8849	171	2026-01-12	69.534
8850	171	2026-01-13	75.962
8851	171	2026-01-14	76.607
8852	171	2026-01-15	76.971
8853	164	2026-01-01	9.401
8854	164	2026-01-02	18.793
8855	164	2026-01-03	23.809
8856	164	2026-01-04	31.825
8857	164	2026-01-05	38.698
8858	164	2026-01-06	43.375
8859	164	2026-01-07	52.372
8860	164	2026-01-08	58.015
8861	164	2026-01-09	63.964
8862	164	2026-01-10	69.171
8863	164	2026-01-11	75.022
8864	164	2026-01-12	75.249
8865	164	2026-01-13	82.947
8866	164	2026-01-14	85.423
8867	164	2026-01-15	93.228
8868	170	2026-01-01	7.812
8869	170	2026-01-02	13.155
8870	170	2026-01-03	17.814
8871	170	2026-01-04	20.774
8872	170	2026-01-05	23.186
8873	170	2026-01-06	32.915
8874	170	2026-01-07	38.515
8875	170	2026-01-08	41.502
8876	170	2026-01-09	44.590
8877	170	2026-01-10	45.224
8878	170	2026-01-11	48.248
8879	170	2026-01-12	56.421
8880	170	2026-01-13	62.053
8881	170	2026-01-14	70.509
8882	170	2026-01-15	78.283
8883	165	2026-01-01	2.025
8884	165	2026-01-02	7.828
8885	165	2026-01-03	17.044
8886	165	2026-01-04	17.942
8887	165	2026-01-05	24.941
8888	165	2026-01-06	29.629
8889	165	2026-01-07	35.561
8890	165	2026-01-08	40.282
8891	165	2026-01-09	49.989
8892	165	2026-01-10	50.162
8893	165	2026-01-11	59.229
8894	165	2026-01-12	65.205
8895	165	2026-01-13	67.782
8896	165	2026-01-14	68.395
8897	165	2026-01-15	68.665
8898	173	2026-01-01	6.693
8899	173	2026-01-02	12.791
8900	173	2026-01-03	13.379
8901	173	2026-01-04	16.476
8902	173	2026-01-05	20.402
8903	173	2026-01-06	23.404
8904	173	2026-01-07	29.586
8905	173	2026-01-08	37.650
8906	173	2026-01-09	40.910
8907	173	2026-01-10	41.644
8908	173	2026-01-11	47.619
8909	173	2026-01-12	51.122
8910	173	2026-01-13	52.826
8911	173	2026-01-14	55.730
8912	173	2026-01-15	65.290
8913	169	2026-01-01	8.331
8914	169	2026-01-02	14.496
8915	169	2026-01-03	17.546
8916	169	2026-01-04	21.737
8917	169	2026-01-05	22.414
8918	169	2026-01-06	23.231
8919	169	2026-01-07	24.566
8920	169	2026-01-08	24.901
8921	169	2026-01-09	31.276
8922	169	2026-01-10	34.297
8923	169	2026-01-11	35.281
8924	169	2026-01-12	36.656
8925	169	2026-01-13	42.290
8926	169	2026-01-14	49.413
8927	169	2026-01-15	51.809
8928	176	2026-01-01	1.937
8929	176	2026-01-02	9.408
8930	176	2026-01-03	16.749
8931	176	2026-01-04	18.861
8932	176	2026-01-05	22.076
8933	176	2026-01-06	22.661
8934	176	2026-01-07	27.697
8935	176	2026-01-08	28.082
8936	176	2026-01-09	28.995
8937	176	2026-01-10	32.227
8938	176	2026-01-11	33.732
8939	176	2026-01-12	43.691
8940	176	2026-01-13	50.969
8941	176	2026-01-14	55.748
8942	176	2026-01-15	63.508
8943	166	2026-01-01	1.887
8944	166	2026-01-02	10.253
8945	166	2026-01-03	12.825
8946	166	2026-01-04	16.577
8947	166	2026-01-05	23.869
8948	166	2026-01-06	27.753
8949	166	2026-01-07	37.278
8950	166	2026-01-08	46.630
8951	166	2026-01-09	55.544
8952	166	2026-01-10	62.205
8953	166	2026-01-11	69.801
8954	166	2026-01-12	74.113
8955	166	2026-01-13	77.779
8956	166	2026-01-14	84.407
8957	166	2026-01-15	91.226
8958	163	2026-01-01	5.524
8959	163	2026-01-02	15.010
8960	163	2026-01-03	24.112
8961	163	2026-01-04	33.237
8962	163	2026-01-05	37.223
8963	163	2026-01-06	42.418
8964	163	2026-01-07	45.578
8965	163	2026-01-08	55.258
8966	163	2026-01-09	60.265
8967	163	2026-01-10	61.193
8968	163	2026-01-11	65.951
8969	163	2026-01-12	66.589
8970	163	2026-01-13	70.699
8971	163	2026-01-14	75.708
8972	163	2026-01-15	77.131
8973	168	2026-01-01	3.642
8974	168	2026-01-02	6.349
8975	168	2026-01-03	14.014
8976	168	2026-01-04	21.793
8977	168	2026-01-05	28.439
8978	168	2026-01-06	34.788
8979	168	2026-01-07	41.625
8980	168	2026-01-08	45.196
8981	168	2026-01-09	50.060
8982	168	2026-01-10	51.544
8983	168	2026-01-11	57.654
8984	168	2026-01-12	65.387
8985	168	2026-01-13	74.657
8986	168	2026-01-14	81.781
8987	168	2026-01-15	84.353
8988	175	2026-01-16	76.526
8989	175	2026-01-17	83.527
8990	175	2026-01-18	87.458
8991	175	2026-01-19	97.382
8992	175	2026-01-20	100.039
8993	175	2026-01-21	102.745
8994	175	2026-01-22	104.265
8995	175	2026-01-23	113.387
8996	175	2026-01-24	113.645
8997	175	2026-01-25	117.370
8998	175	2026-01-26	127.263
8999	175	2026-01-27	135.664
9000	175	2026-01-28	142.488
9001	175	2026-01-29	146.737
9002	175	2026-01-30	149.103
9003	175	2026-01-31	157.946
9088	179	2026-01-16	6.786
9089	179	2026-01-17	9.978
9090	179	2026-01-18	19.668
9091	179	2026-01-19	28.313
9092	179	2026-01-20	37.302
9093	179	2026-01-21	43.208
9094	179	2026-01-22	46.273
9095	179	2026-01-23	53.594
9096	179	2026-01-24	61.055
9097	179	2026-01-25	62.765
9098	179	2026-01-26	70.785
9099	179	2026-01-27	71.268
9100	179	2026-01-28	76.811
9101	179	2026-01-29	79.557
9102	179	2026-01-30	81.452
9103	179	2026-01-31	87.198
9188	172	2026-01-16	73.835
9189	172	2026-01-17	75.439
9190	172	2026-01-18	76.267
9191	172	2026-01-19	76.606
9192	172	2026-01-20	83.800
9193	172	2026-01-21	90.874
9194	172	2026-01-22	91.766
9195	172	2026-01-23	94.898
9196	172	2026-01-24	97.142
9197	172	2026-01-25	104.689
9198	172	2026-01-26	113.857
9199	172	2026-01-27	122.724
9200	172	2026-01-28	129.336
9201	172	2026-01-29	129.444
9202	172	2026-01-30	132.286
9203	172	2026-01-31	136.529
9288	167	2026-01-16	79.112
9289	167	2026-01-17	87.948
9290	167	2026-01-18	88.250
9291	167	2026-01-19	94.370
9292	167	2026-01-20	96.788
9293	167	2026-01-21	97.104
9294	167	2026-01-22	100.563
9295	167	2026-01-23	101.844
9296	167	2026-01-24	109.207
9297	167	2026-01-25	118.191
9298	167	2026-01-26	123.216
9299	167	2026-01-27	130.217
9300	167	2026-01-28	135.101
9301	167	2026-01-29	135.951
9302	167	2026-01-30	139.327
9303	167	2026-01-31	142.260
9388	177	2026-01-16	74.867
9389	177	2026-01-17	75.117
9390	177	2026-01-18	80.844
9391	177	2026-01-19	83.089
9392	177	2026-01-20	85.677
9393	177	2026-01-21	95.308
9394	177	2026-01-22	102.268
9395	177	2026-01-23	110.614
9396	177	2026-01-24	110.935
9397	177	2026-01-25	116.748
9398	177	2026-01-26	123.578
9399	177	2026-01-27	130.861
9400	177	2026-01-28	140.722
9401	177	2026-01-29	142.823
9402	177	2026-01-30	144.883
9403	177	2026-01-31	149.415
9488	174	2026-01-16	101.500
9489	174	2026-01-17	107.839
9490	174	2026-01-18	110.252
9491	174	2026-01-19	115.226
9492	174	2026-01-20	119.050
9493	174	2026-01-21	120.397
9494	174	2026-01-22	122.357
9495	174	2026-01-23	127.551
9496	174	2026-01-24	132.433
9497	174	2026-01-25	137.670
9498	174	2026-01-26	142.594
9499	174	2026-01-27	145.135
9500	174	2026-01-28	149.116
9501	174	2026-01-29	150.820
9502	174	2026-01-30	152.050
9503	174	2026-01-31	157.196
9588	171	2026-01-16	79.870
9589	171	2026-01-17	86.025
9590	171	2026-01-18	95.385
9591	171	2026-01-19	98.315
9592	171	2026-01-20	102.092
9593	171	2026-01-21	108.964
9594	171	2026-01-22	118.055
9595	171	2026-01-23	124.015
9596	171	2026-01-24	126.192
9597	171	2026-01-25	129.960
9598	171	2026-01-26	135.054
9599	171	2026-01-27	144.376
9600	171	2026-01-28	153.505
9601	171	2026-01-29	158.715
9602	171	2026-01-30	161.883
9603	171	2026-01-31	165.785
9688	178	2026-01-16	94.212
9689	178	2026-01-17	99.637
9690	178	2026-01-18	104.032
9691	178	2026-01-19	113.224
9692	178	2026-01-20	115.326
9693	178	2026-01-21	123.065
9694	178	2026-01-22	127.247
9695	178	2026-01-23	129.890
9696	178	2026-01-24	134.559
9697	178	2026-01-25	143.368
9698	178	2026-01-26	152.874
9699	178	2026-01-27	156.421
9700	178	2026-01-28	165.831
9701	178	2026-01-29	174.062
9702	178	2026-01-30	174.904
9703	178	2026-01-31	184.073
9788	164	2026-01-16	98.326
9789	164	2026-01-17	101.540
9790	164	2026-01-18	108.537
9791	164	2026-01-19	112.451
9792	164	2026-01-20	116.604
9793	164	2026-01-21	117.202
9794	164	2026-01-22	117.524
9795	164	2026-01-23	118.386
9796	164	2026-01-24	126.485
9797	164	2026-01-25	129.236
9798	164	2026-01-26	130.382
9799	164	2026-01-27	140.274
9800	164	2026-01-28	149.133
9801	164	2026-01-29	150.135
9802	164	2026-01-30	150.887
9803	164	2026-01-31	156.451
9888	165	2026-01-16	75.866
9889	165	2026-01-17	77.688
9890	165	2026-01-18	83.237
9891	165	2026-01-19	90.796
9892	165	2026-01-20	93.912
9893	165	2026-01-21	100.843
9894	165	2026-01-22	110.497
9895	165	2026-01-23	115.694
9896	165	2026-01-24	118.579
9897	165	2026-01-25	122.637
9898	165	2026-01-26	128.501
9899	165	2026-01-27	130.464
9900	165	2026-01-28	133.977
9901	165	2026-01-29	140.790
9902	165	2026-01-30	141.208
9903	165	2026-01-31	149.765
9988	170	2026-01-16	84.898
9989	170	2026-01-17	91.267
9990	170	2026-01-18	98.237
9991	170	2026-01-19	99.523
9992	170	2026-01-20	102.926
9993	170	2026-01-21	105.378
9994	170	2026-01-22	115.120
9995	170	2026-01-23	122.556
9996	170	2026-01-24	128.149
9997	170	2026-01-25	132.810
9998	170	2026-01-26	137.319
9999	170	2026-01-27	137.962
10000	170	2026-01-28	140.630
10001	170	2026-01-29	141.357
10002	170	2026-01-30	142.479
10003	170	2026-01-31	143.906
10088	173	2026-01-16	66.274
10089	173	2026-01-17	74.876
10090	173	2026-01-18	78.993
10091	173	2026-01-19	88.703
10092	173	2026-01-20	98.592
10093	173	2026-01-21	105.427
10094	173	2026-01-22	112.740
10095	173	2026-01-23	119.705
10096	173	2026-01-24	120.696
10097	173	2026-01-25	121.616
10098	173	2026-01-26	129.927
10099	173	2026-01-27	131.877
10100	173	2026-01-28	136.777
10101	173	2026-01-29	146.268
10102	173	2026-01-30	147.819
10103	173	2026-01-31	148.896
10188	166	2026-01-16	97.254
10189	166	2026-01-17	104.660
10190	166	2026-01-18	108.257
10191	166	2026-01-19	109.740
10192	166	2026-01-20	110.461
10193	166	2026-01-21	111.533
10194	166	2026-01-22	112.002
10195	166	2026-01-23	121.027
10196	166	2026-01-24	124.241
10197	166	2026-01-25	131.651
10198	166	2026-01-26	140.030
10199	166	2026-01-27	149.560
10200	166	2026-01-28	153.047
10201	166	2026-01-29	154.522
10202	166	2026-01-30	163.948
10203	166	2026-01-31	172.684
10288	176	2026-01-16	65.164
10289	176	2026-01-17	72.979
10290	176	2026-01-18	77.789
10291	176	2026-01-19	81.061
10292	176	2026-01-20	85.941
10293	176	2026-01-21	89.564
10294	176	2026-01-22	97.849
10295	176	2026-01-23	99.484
10296	176	2026-01-24	105.961
10297	176	2026-01-25	108.525
10298	176	2026-01-26	109.305
10299	176	2026-01-27	117.540
10300	176	2026-01-28	120.790
10301	176	2026-01-29	128.773
10302	176	2026-01-30	129.779
10303	176	2026-01-31	133.691
10388	169	2026-01-16	53.143
10389	169	2026-01-17	53.831
10390	169	2026-01-18	59.986
10391	169	2026-01-19	63.109
10392	169	2026-01-20	65.424
10393	169	2026-01-21	67.034
10394	169	2026-01-22	73.963
10395	169	2026-01-23	80.236
10396	169	2026-01-24	89.461
10397	169	2026-01-25	95.107
10398	169	2026-01-26	101.934
10399	169	2026-01-27	106.611
10400	169	2026-01-28	114.204
10401	169	2026-01-29	123.881
10402	169	2026-01-30	130.403
10403	169	2026-01-31	139.866
10488	168	2026-01-16	93.682
10489	168	2026-01-17	103.147
10490	168	2026-01-18	112.031
10491	168	2026-01-19	115.034
10492	168	2026-01-20	116.080
10493	168	2026-01-21	119.250
10494	168	2026-01-22	125.446
10495	168	2026-01-23	133.827
10496	168	2026-01-24	141.171
10497	168	2026-01-25	141.688
10498	168	2026-01-26	146.832
10499	168	2026-01-27	155.445
10500	168	2026-01-28	161.461
10501	168	2026-01-29	165.018
10502	168	2026-01-30	174.420
10503	168	2026-01-31	180.389
10588	163	2026-01-16	77.257
10589	163	2026-01-17	80.282
10590	163	2026-01-18	89.305
10591	163	2026-01-19	93.337
10592	163	2026-01-20	94.050
10593	163	2026-01-21	94.275
10594	163	2026-01-22	102.561
10595	163	2026-01-23	112.053
10596	163	2026-01-24	115.649
10597	163	2026-01-25	121.387
10598	163	2026-01-26	128.173
10599	163	2026-01-27	133.192
10600	163	2026-01-28	136.639
10601	163	2026-01-29	137.384
10602	163	2026-01-30	144.147
10603	163	2026-01-31	153.231
\.


--
-- TOC entry 5318 (class 0 OID 17645)
-- Dependencies: 231
-- Data for Name: fct_device_readings_2026_02; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_02 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
9004	175	2026-02-01	160.535
9005	175	2026-02-02	166.583
9006	175	2026-02-03	169.179
9007	175	2026-02-04	176.738
9008	175	2026-02-05	180.356
9009	175	2026-02-06	181.067
9010	175	2026-02-07	189.711
9011	175	2026-02-08	193.490
9012	175	2026-02-09	199.676
9013	175	2026-02-10	203.326
9014	175	2026-02-11	207.480
9015	175	2026-02-12	212.728
9016	175	2026-02-13	219.133
9017	175	2026-02-14	228.211
9018	175	2026-02-15	236.123
9019	175	2026-02-16	245.596
9020	175	2026-02-17	252.494
9021	175	2026-02-18	260.262
9022	175	2026-02-19	264.614
9023	175	2026-02-20	274.155
9024	175	2026-02-21	279.241
9025	175	2026-02-22	280.055
9026	175	2026-02-23	286.073
9027	175	2026-02-24	288.499
9028	175	2026-02-25	296.511
9029	175	2026-02-26	299.747
9030	175	2026-02-27	308.808
9031	175	2026-02-28	317.749
9104	179	2026-02-01	94.136
9105	179	2026-02-02	98.616
9106	179	2026-02-03	105.641
9107	179	2026-02-04	112.384
9108	179	2026-02-05	120.366
9109	179	2026-02-06	127.578
9110	179	2026-02-07	134.782
9111	179	2026-02-08	139.542
9112	179	2026-02-09	140.764
9113	179	2026-02-10	148.467
9114	179	2026-02-11	156.432
9115	179	2026-02-12	161.070
9116	179	2026-02-13	165.409
9117	179	2026-02-14	171.198
9118	179	2026-02-15	177.624
9119	179	2026-02-16	180.790
9120	179	2026-02-17	189.291
9121	179	2026-02-18	197.140
9122	179	2026-02-19	201.476
9123	179	2026-02-20	207.096
9124	179	2026-02-21	212.559
9125	179	2026-02-22	222.309
9126	179	2026-02-23	226.309
9127	179	2026-02-24	229.440
9128	179	2026-02-25	235.034
9129	179	2026-02-26	238.163
9130	179	2026-02-27	239.823
9131	179	2026-02-28	241.621
9204	172	2026-02-01	140.451
9205	172	2026-02-02	150.371
9206	172	2026-02-03	157.895
9207	172	2026-02-04	165.955
9208	172	2026-02-05	170.553
9209	172	2026-02-06	172.202
9210	172	2026-02-07	175.213
9211	172	2026-02-08	180.257
9212	172	2026-02-09	188.162
9213	172	2026-02-10	196.238
9214	172	2026-02-11	201.955
9215	172	2026-02-12	202.895
9216	172	2026-02-13	206.509
9217	172	2026-02-14	212.100
9218	172	2026-02-15	214.361
9219	172	2026-02-16	214.739
9220	172	2026-02-17	218.324
9221	172	2026-02-18	225.624
9222	172	2026-02-19	228.657
9223	172	2026-02-20	236.148
9224	172	2026-02-21	237.987
9225	172	2026-02-22	242.639
9226	172	2026-02-23	244.889
9227	172	2026-02-24	250.229
9228	172	2026-02-25	255.052
9229	172	2026-02-26	259.649
9230	172	2026-02-27	259.966
9231	172	2026-02-28	264.131
9304	167	2026-02-01	151.816
9305	167	2026-02-02	159.150
9306	167	2026-02-03	166.727
9307	167	2026-02-04	172.153
9308	167	2026-02-05	180.559
9309	167	2026-02-06	182.161
9310	167	2026-02-07	188.531
9311	167	2026-02-08	197.683
9312	167	2026-02-09	199.403
9313	167	2026-02-10	208.649
9314	167	2026-02-11	217.360
9315	167	2026-02-12	225.739
9316	167	2026-02-13	230.519
9317	167	2026-02-14	230.992
9318	167	2026-02-15	239.127
9319	167	2026-02-16	241.455
9320	167	2026-02-17	244.995
9321	167	2026-02-18	253.466
9322	167	2026-02-19	256.753
9323	167	2026-02-20	260.292
9324	167	2026-02-21	260.666
9325	167	2026-02-22	264.355
9326	167	2026-02-23	269.414
9327	167	2026-02-24	276.803
9328	167	2026-02-25	283.069
9329	167	2026-02-26	289.550
9330	167	2026-02-27	295.890
9331	167	2026-02-28	304.001
9404	177	2026-02-01	158.234
9405	177	2026-02-02	160.348
9406	177	2026-02-03	161.207
9407	177	2026-02-04	161.656
9408	177	2026-02-05	168.380
9409	177	2026-02-06	174.983
9410	177	2026-02-07	180.969
9411	177	2026-02-08	190.545
9412	177	2026-02-09	194.245
9413	177	2026-02-10	199.165
9414	177	2026-02-11	207.000
9415	177	2026-02-12	210.612
9416	177	2026-02-13	218.420
9417	177	2026-02-14	224.510
9418	177	2026-02-15	231.330
9419	177	2026-02-16	236.806
9420	177	2026-02-17	242.352
9421	177	2026-02-18	243.120
9422	177	2026-02-19	243.727
9423	177	2026-02-20	253.575
9424	177	2026-02-21	256.130
9425	177	2026-02-22	265.049
9426	177	2026-02-23	271.838
9427	177	2026-02-24	281.571
9428	177	2026-02-25	286.100
9429	177	2026-02-26	292.966
9430	177	2026-02-27	297.690
9431	177	2026-02-28	307.629
9504	174	2026-02-01	160.444
9505	174	2026-02-02	161.414
9506	174	2026-02-03	166.958
9507	174	2026-02-04	174.948
9508	174	2026-02-05	181.731
9509	174	2026-02-06	191.226
9510	174	2026-02-07	200.635
9511	174	2026-02-08	205.243
9512	174	2026-02-09	212.944
9513	174	2026-02-10	222.765
9514	174	2026-02-11	223.753
9515	174	2026-02-12	225.388
9516	174	2026-02-13	227.414
9517	174	2026-02-14	234.048
9518	174	2026-02-15	236.425
9519	174	2026-02-16	244.471
9520	174	2026-02-17	245.470
9521	174	2026-02-18	252.854
9522	174	2026-02-19	253.301
9523	174	2026-02-20	254.205
9524	174	2026-02-21	262.133
9525	174	2026-02-22	269.373
9526	174	2026-02-23	276.193
9527	174	2026-02-24	282.522
9528	174	2026-02-25	287.336
9529	174	2026-02-26	292.960
9530	174	2026-02-27	298.205
9531	174	2026-02-28	300.546
9604	171	2026-02-01	167.239
9605	171	2026-02-02	168.928
9606	171	2026-02-03	175.880
9607	171	2026-02-04	182.407
9608	171	2026-02-05	186.467
9609	171	2026-02-06	189.848
9610	171	2026-02-07	190.704
9611	171	2026-02-08	197.676
9612	171	2026-02-09	199.502
9613	171	2026-02-10	201.026
9614	171	2026-02-11	206.349
9615	171	2026-02-12	210.898
9616	171	2026-02-13	215.648
9617	171	2026-02-14	217.643
9618	171	2026-02-15	222.105
9619	171	2026-02-16	228.904
9620	171	2026-02-17	234.186
9621	171	2026-02-18	238.412
9622	171	2026-02-19	247.270
9623	171	2026-02-20	250.427
9624	171	2026-02-21	258.724
9625	171	2026-02-22	268.288
9626	171	2026-02-23	276.704
9627	171	2026-02-24	277.988
9628	171	2026-02-25	278.746
9629	171	2026-02-26	286.892
9630	171	2026-02-27	288.688
9631	171	2026-02-28	295.738
9704	178	2026-02-01	185.789
9705	178	2026-02-02	191.712
9706	178	2026-02-03	196.921
9707	178	2026-02-04	197.764
9708	178	2026-02-05	198.485
9709	178	2026-02-06	206.618
9710	178	2026-02-07	206.844
9711	178	2026-02-08	210.794
9712	178	2026-02-09	219.154
9713	178	2026-02-10	226.817
9714	178	2026-02-11	227.480
9715	178	2026-02-12	229.463
9716	178	2026-02-13	236.611
9717	178	2026-02-14	245.490
9718	178	2026-02-15	249.883
9719	178	2026-02-16	251.366
9720	178	2026-02-17	252.937
9721	178	2026-02-18	255.170
9722	178	2026-02-19	257.421
9723	178	2026-02-20	259.676
9724	178	2026-02-21	269.586
9725	178	2026-02-22	273.262
9726	178	2026-02-23	275.357
9727	178	2026-02-24	276.007
9728	178	2026-02-25	280.272
9729	178	2026-02-26	284.112
9730	178	2026-02-27	289.478
9731	178	2026-02-28	290.349
9804	164	2026-02-01	160.597
9805	164	2026-02-02	168.591
9806	164	2026-02-03	175.415
9807	164	2026-02-04	184.448
9808	164	2026-02-05	189.099
9809	164	2026-02-06	194.289
9810	164	2026-02-07	201.869
9811	164	2026-02-08	204.208
9812	164	2026-02-09	209.826
9813	164	2026-02-10	218.309
9814	164	2026-02-11	220.540
9815	164	2026-02-12	223.301
9816	164	2026-02-13	229.846
9817	164	2026-02-14	230.357
9818	164	2026-02-15	238.542
9819	164	2026-02-16	241.883
9820	164	2026-02-17	246.873
9821	164	2026-02-18	252.652
9822	164	2026-02-19	260.749
9823	164	2026-02-20	266.719
9824	164	2026-02-21	268.925
9825	164	2026-02-22	271.005
9826	164	2026-02-23	276.160
9827	164	2026-02-24	286.054
9828	164	2026-02-25	295.264
9829	164	2026-02-26	301.518
9830	164	2026-02-27	303.714
9831	164	2026-02-28	307.006
9904	165	2026-02-01	153.132
9905	165	2026-02-02	161.340
9906	165	2026-02-03	168.619
9907	165	2026-02-04	176.483
9908	165	2026-02-05	185.685
9909	165	2026-02-06	192.363
9910	165	2026-02-07	193.377
9911	165	2026-02-08	199.436
9912	165	2026-02-09	203.349
9913	165	2026-02-10	206.211
9914	165	2026-02-11	211.845
9915	165	2026-02-12	215.695
9916	165	2026-02-13	224.804
9917	165	2026-02-14	228.475
9918	165	2026-02-15	237.874
9919	165	2026-02-16	246.799
9920	165	2026-02-17	248.187
9921	165	2026-02-18	256.248
9922	165	2026-02-19	265.399
9923	165	2026-02-20	271.649
9924	165	2026-02-21	279.239
9925	165	2026-02-22	285.960
9926	165	2026-02-23	293.933
9927	165	2026-02-24	297.591
9928	165	2026-02-25	298.017
9929	165	2026-02-26	303.696
9930	165	2026-02-27	306.466
9931	165	2026-02-28	313.535
10004	170	2026-02-01	150.285
10005	170	2026-02-02	158.123
10006	170	2026-02-03	162.223
10007	170	2026-02-04	167.038
10008	170	2026-02-05	175.002
10009	170	2026-02-06	176.468
10010	170	2026-02-07	178.844
10011	170	2026-02-08	185.099
10012	170	2026-02-09	194.008
10013	170	2026-02-10	197.683
10014	170	2026-02-11	204.884
10015	170	2026-02-12	211.543
10016	170	2026-02-13	213.025
10017	170	2026-02-14	218.729
10018	170	2026-02-15	223.255
10019	170	2026-02-16	224.947
10020	170	2026-02-17	234.253
10021	170	2026-02-18	238.832
10022	170	2026-02-19	240.665
10023	170	2026-02-20	249.420
10024	170	2026-02-21	258.296
10025	170	2026-02-22	261.018
10026	170	2026-02-23	265.821
10027	170	2026-02-24	272.915
10028	170	2026-02-25	282.679
10029	170	2026-02-26	287.975
10030	170	2026-02-27	293.644
10031	170	2026-02-28	302.434
10104	173	2026-02-01	157.296
10105	173	2026-02-02	163.678
10106	173	2026-02-03	169.318
10107	173	2026-02-04	177.961
10108	173	2026-02-05	182.528
10109	173	2026-02-06	187.917
10110	173	2026-02-07	190.308
10111	173	2026-02-08	193.556
10112	173	2026-02-09	196.979
10113	173	2026-02-10	205.638
10114	173	2026-02-11	208.696
10115	173	2026-02-12	216.788
10116	173	2026-02-13	220.515
10117	173	2026-02-14	223.007
10118	173	2026-02-15	229.191
10119	173	2026-02-16	239.014
10120	173	2026-02-17	245.951
10121	173	2026-02-18	249.407
10122	173	2026-02-19	252.403
10123	173	2026-02-20	253.123
10124	173	2026-02-21	258.480
10125	173	2026-02-22	262.043
10126	173	2026-02-23	272.031
10127	173	2026-02-24	281.584
10128	173	2026-02-25	288.556
10129	173	2026-02-26	290.316
10130	173	2026-02-27	294.759
10131	173	2026-02-28	300.748
10204	166	2026-02-01	178.853
10205	166	2026-02-02	181.728
10206	166	2026-02-03	189.703
10207	166	2026-02-04	190.807
10208	166	2026-02-05	197.155
10209	166	2026-02-06	198.741
10210	166	2026-02-07	205.559
10211	166	2026-02-08	213.056
10212	166	2026-02-09	222.978
10213	166	2026-02-10	229.409
10214	166	2026-02-11	234.157
10215	166	2026-02-12	239.162
10216	166	2026-02-13	239.834
10217	166	2026-02-14	248.696
10218	166	2026-02-15	249.844
10219	166	2026-02-16	259.143
10220	166	2026-02-17	262.580
10221	166	2026-02-18	266.915
10222	166	2026-02-19	271.216
10223	166	2026-02-20	276.100
10224	166	2026-02-21	280.592
10225	166	2026-02-22	288.058
10226	166	2026-02-23	290.672
10227	166	2026-02-24	295.802
10228	166	2026-02-25	302.407
10229	166	2026-02-26	307.849
10230	166	2026-02-27	315.875
10231	166	2026-02-28	316.699
10304	176	2026-02-01	142.275
10305	176	2026-02-02	145.169
10306	176	2026-02-03	154.599
10307	176	2026-02-04	161.916
10308	176	2026-02-05	171.524
10309	176	2026-02-06	181.424
10310	176	2026-02-07	190.651
10311	176	2026-02-08	200.303
10312	176	2026-02-09	207.590
10313	176	2026-02-10	208.434
10314	176	2026-02-11	214.814
10315	176	2026-02-12	222.289
10316	176	2026-02-13	226.365
10317	176	2026-02-14	230.438
10318	176	2026-02-15	239.101
10319	176	2026-02-16	241.886
10320	176	2026-02-17	249.758
10321	176	2026-02-18	257.773
10322	176	2026-02-19	265.660
10323	176	2026-02-20	269.498
10324	176	2026-02-21	272.004
10325	176	2026-02-22	277.080
10326	176	2026-02-23	278.828
10327	176	2026-02-24	285.032
10328	176	2026-02-25	289.132
10329	176	2026-02-26	294.046
10330	176	2026-02-27	296.240
10331	176	2026-02-28	296.621
10404	169	2026-02-01	144.363
10405	169	2026-02-02	144.729
10406	169	2026-02-03	147.799
10407	169	2026-02-04	147.912
10408	169	2026-02-05	156.722
10409	169	2026-02-06	160.298
10410	169	2026-02-07	168.391
10411	169	2026-02-08	178.125
10412	169	2026-02-09	186.958
10413	169	2026-02-10	188.255
10414	169	2026-02-11	189.972
10415	169	2026-02-12	195.024
10416	169	2026-02-13	201.350
10417	169	2026-02-14	207.034
10418	169	2026-02-15	213.151
10419	169	2026-02-16	215.239
10420	169	2026-02-17	222.942
10421	169	2026-02-18	223.540
10422	169	2026-02-19	228.188
10423	169	2026-02-20	229.629
10424	169	2026-02-21	235.691
10425	169	2026-02-22	238.746
10426	169	2026-02-23	246.830
10427	169	2026-02-24	255.957
10428	169	2026-02-25	258.655
10429	169	2026-02-26	262.939
10430	169	2026-02-27	263.842
10431	169	2026-02-28	265.597
10504	168	2026-02-01	184.369
10505	168	2026-02-02	188.241
10506	168	2026-02-03	192.914
10507	168	2026-02-04	196.308
10508	168	2026-02-05	204.607
10509	168	2026-02-06	212.801
10510	168	2026-02-07	222.778
10511	168	2026-02-08	227.378
10512	168	2026-02-09	229.498
10513	168	2026-02-10	236.604
10514	168	2026-02-11	241.986
10515	168	2026-02-12	242.693
10516	168	2026-02-13	251.057
10517	168	2026-02-14	259.036
10518	168	2026-02-15	261.088
10519	168	2026-02-16	267.663
10520	168	2026-02-17	268.058
10521	168	2026-02-18	275.600
10522	168	2026-02-19	279.616
10523	168	2026-02-20	283.953
10524	168	2026-02-21	293.556
10525	168	2026-02-22	300.477
10526	168	2026-02-23	300.806
10527	168	2026-02-24	300.927
10528	168	2026-02-25	310.136
10529	168	2026-02-26	319.217
10530	168	2026-02-27	320.329
10531	168	2026-02-28	327.213
10604	163	2026-02-01	154.033
10605	163	2026-02-02	156.457
10606	163	2026-02-03	161.464
10607	163	2026-02-04	167.309
10608	163	2026-02-05	172.348
10609	163	2026-02-06	180.387
10610	163	2026-02-07	187.622
10611	163	2026-02-08	190.264
10612	163	2026-02-09	191.880
10613	163	2026-02-10	195.449
10614	163	2026-02-11	196.950
10615	163	2026-02-12	199.226
10616	163	2026-02-13	207.806
10617	163	2026-02-14	214.661
10618	163	2026-02-15	217.913
10619	163	2026-02-16	224.019
10620	163	2026-02-17	232.350
10621	163	2026-02-18	242.087
10622	163	2026-02-19	251.787
10623	163	2026-02-20	253.130
10624	163	2026-02-21	258.544
10625	163	2026-02-22	260.130
10626	163	2026-02-23	261.487
10627	163	2026-02-24	271.458
10628	163	2026-02-25	281.386
10629	163	2026-02-26	283.303
10630	163	2026-02-27	291.720
10631	163	2026-02-28	293.819
\.


--
-- TOC entry 5319 (class 0 OID 17657)
-- Dependencies: 232
-- Data for Name: fct_device_readings_2026_03; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_03 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
9032	175	2026-03-01	323.569
9033	175	2026-03-02	330.341
9034	175	2026-03-03	339.199
9035	175	2026-03-04	341.789
9036	175	2026-03-05	350.751
9037	175	2026-03-06	353.738
9038	175	2026-03-07	358.522
9039	175	2026-03-08	365.302
9040	175	2026-03-09	370.793
9041	175	2026-03-10	374.311
9042	175	2026-03-11	380.961
9043	175	2026-03-12	381.565
9044	175	2026-03-13	384.200
9045	175	2026-03-14	392.942
9046	175	2026-03-15	401.135
9047	175	2026-03-16	404.544
9048	175	2026-03-17	405.710
9049	175	2026-03-18	409.302
9050	175	2026-03-19	415.617
9051	175	2026-03-20	423.478
9052	175	2026-03-21	429.908
9053	175	2026-03-22	436.541
9054	175	2026-03-23	443.060
9055	175	2026-03-24	445.959
9056	175	2026-03-25	451.372
9057	175	2026-03-26	452.246
9058	175	2026-03-27	457.625
9059	175	2026-03-28	458.676
9060	175	2026-03-29	464.937
9061	175	2026-03-30	474.072
9062	175	2026-03-31	475.524
9132	179	2026-03-01	242.658
9133	179	2026-03-02	251.397
9134	179	2026-03-03	260.003
9135	179	2026-03-04	265.791
9136	179	2026-03-05	269.663
9137	179	2026-03-06	275.247
9138	179	2026-03-07	281.585
9139	179	2026-03-08	286.071
9140	179	2026-03-09	292.643
9141	179	2026-03-10	293.934
9142	179	2026-03-11	301.296
9143	179	2026-03-12	308.882
9144	179	2026-03-13	312.774
9145	179	2026-03-14	318.803
9146	179	2026-03-15	319.040
9147	179	2026-03-16	320.976
9148	179	2026-03-17	326.275
9149	179	2026-03-18	326.662
9150	179	2026-03-19	334.276
9151	179	2026-03-20	334.465
9152	179	2026-03-21	342.333
9153	179	2026-03-22	348.702
9154	179	2026-03-23	348.932
9155	179	2026-03-24	352.868
9156	179	2026-03-25	354.465
9157	179	2026-03-26	359.227
9158	179	2026-03-27	367.332
9159	179	2026-03-28	377.136
9160	179	2026-03-29	382.987
9161	179	2026-03-30	390.202
9162	179	2026-03-31	397.998
9232	172	2026-03-01	272.721
9233	172	2026-03-02	279.540
9234	172	2026-03-03	285.503
9235	172	2026-03-04	285.625
9236	172	2026-03-05	288.356
9237	172	2026-03-06	289.742
9238	172	2026-03-07	291.309
9239	172	2026-03-08	293.041
9240	172	2026-03-09	295.433
9241	172	2026-03-10	296.689
9242	172	2026-03-11	299.153
9243	172	2026-03-12	304.546
9244	172	2026-03-13	314.383
9245	172	2026-03-14	320.812
9246	172	2026-03-15	324.198
9247	172	2026-03-16	330.917
9248	172	2026-03-17	332.448
9249	172	2026-03-18	341.365
9250	172	2026-03-19	349.139
9251	172	2026-03-20	351.001
9252	172	2026-03-21	360.824
9253	172	2026-03-22	368.589
9254	172	2026-03-23	372.354
9255	172	2026-03-24	378.654
9256	172	2026-03-25	383.133
9257	172	2026-03-26	391.293
9258	172	2026-03-27	397.707
9259	172	2026-03-28	400.628
9260	172	2026-03-29	408.396
9261	172	2026-03-30	414.988
9262	172	2026-03-31	416.076
9332	167	2026-03-01	307.517
9333	167	2026-03-02	311.182
9334	167	2026-03-03	313.267
9335	167	2026-03-04	320.904
9336	167	2026-03-05	322.705
9337	167	2026-03-06	327.066
9338	167	2026-03-07	336.802
9339	167	2026-03-08	345.808
9340	167	2026-03-09	353.339
9341	167	2026-03-10	354.676
9342	167	2026-03-11	363.412
9343	167	2026-03-12	371.385
9344	167	2026-03-13	376.159
9345	167	2026-03-14	380.442
9346	167	2026-03-15	380.859
9347	167	2026-03-16	388.051
9348	167	2026-03-17	394.142
9349	167	2026-03-18	402.063
9350	167	2026-03-19	411.281
9351	167	2026-03-20	413.148
9352	167	2026-03-21	420.517
9353	167	2026-03-22	426.556
9354	167	2026-03-23	427.154
9355	167	2026-03-24	428.395
9356	167	2026-03-25	433.768
9357	167	2026-03-26	436.211
9358	167	2026-03-27	438.666
9359	167	2026-03-28	442.943
9360	167	2026-03-29	447.115
9361	167	2026-03-30	454.968
9362	167	2026-03-31	459.142
9432	177	2026-03-01	313.394
9433	177	2026-03-02	317.341
9434	177	2026-03-03	326.415
9435	177	2026-03-04	332.956
9436	177	2026-03-05	333.874
9437	177	2026-03-06	338.857
9438	177	2026-03-07	342.263
9439	177	2026-03-08	351.383
9440	177	2026-03-09	358.288
9441	177	2026-03-10	360.313
9442	177	2026-03-11	362.317
9443	177	2026-03-12	363.631
9444	177	2026-03-13	365.397
9445	177	2026-03-14	369.583
9446	177	2026-03-15	373.683
9447	177	2026-03-16	381.588
9448	177	2026-03-17	386.674
9449	177	2026-03-18	390.014
9450	177	2026-03-19	399.190
9451	177	2026-03-20	406.349
9452	177	2026-03-21	415.254
9453	177	2026-03-22	415.559
9454	177	2026-03-23	424.779
9455	177	2026-03-24	433.688
9456	177	2026-03-25	435.808
9457	177	2026-03-26	441.125
9458	177	2026-03-27	442.587
9459	177	2026-03-28	449.844
9460	177	2026-03-29	450.541
9461	177	2026-03-30	458.971
9462	177	2026-03-31	462.679
9532	174	2026-03-01	310.506
9533	174	2026-03-02	318.694
9534	174	2026-03-03	326.191
9535	174	2026-03-04	329.675
9536	174	2026-03-05	339.611
9537	174	2026-03-06	348.767
9538	174	2026-03-07	358.461
9539	174	2026-03-08	362.651
9540	174	2026-03-09	371.760
9541	174	2026-03-10	380.357
9542	174	2026-03-11	386.820
9543	174	2026-03-12	396.668
9544	174	2026-03-13	405.539
9545	174	2026-03-14	412.144
9546	174	2026-03-15	421.240
9547	174	2026-03-16	428.216
9548	174	2026-03-17	436.405
9549	174	2026-03-18	440.417
9550	174	2026-03-19	444.632
9551	174	2026-03-20	447.708
9552	174	2026-03-21	452.338
9553	174	2026-03-22	460.427
9554	174	2026-03-23	468.290
9555	174	2026-03-24	472.844
9556	174	2026-03-25	473.096
9557	174	2026-03-26	481.190
9558	174	2026-03-27	485.446
9559	174	2026-03-28	491.813
9560	174	2026-03-29	496.412
9561	174	2026-03-30	503.541
9562	174	2026-03-31	505.609
9632	171	2026-03-01	299.090
9633	171	2026-03-02	300.638
9634	171	2026-03-03	308.637
9635	171	2026-03-04	316.581
9636	171	2026-03-05	321.887
9637	171	2026-03-06	323.304
9638	171	2026-03-07	324.572
9639	171	2026-03-08	331.293
9640	171	2026-03-09	340.895
9641	171	2026-03-10	348.877
9642	171	2026-03-11	351.825
9643	171	2026-03-12	358.855
9644	171	2026-03-13	368.509
9645	171	2026-03-14	369.615
9646	171	2026-03-15	371.385
9647	171	2026-03-16	377.583
9648	171	2026-03-17	382.722
9649	171	2026-03-18	386.800
9650	171	2026-03-19	393.135
9651	171	2026-03-20	398.439
9652	171	2026-03-21	407.552
9653	171	2026-03-22	411.436
9654	171	2026-03-23	412.170
9655	171	2026-03-24	418.355
9656	171	2026-03-25	422.567
9657	171	2026-03-26	428.282
9658	171	2026-03-27	435.907
9659	171	2026-03-28	441.247
9660	171	2026-03-29	450.998
9661	171	2026-03-30	455.815
9662	171	2026-03-31	464.252
9732	178	2026-03-01	295.936
9733	178	2026-03-02	296.367
9734	178	2026-03-03	298.645
9735	178	2026-03-04	301.141
9736	178	2026-03-05	310.084
9737	178	2026-03-06	311.648
9738	178	2026-03-07	313.644
9739	178	2026-03-08	317.060
9740	178	2026-03-09	320.654
9741	178	2026-03-10	325.998
9742	178	2026-03-11	329.852
9743	178	2026-03-12	332.061
9744	178	2026-03-13	334.819
9745	178	2026-03-14	335.802
9746	178	2026-03-15	343.605
9747	178	2026-03-16	345.820
9748	178	2026-03-17	347.673
9749	178	2026-03-18	350.844
9750	178	2026-03-19	359.836
9751	178	2026-03-20	365.868
9752	178	2026-03-21	370.209
9753	178	2026-03-22	370.779
9754	178	2026-03-23	378.026
9755	178	2026-03-24	379.335
9756	178	2026-03-25	385.571
9757	178	2026-03-26	389.105
9758	178	2026-03-27	390.939
9759	178	2026-03-28	400.216
9760	178	2026-03-29	409.972
9761	178	2026-03-30	414.767
9762	178	2026-03-31	418.164
9832	164	2026-03-01	311.534
9833	164	2026-03-02	319.143
9834	164	2026-03-03	328.712
9835	164	2026-03-04	335.054
9836	164	2026-03-05	340.311
9837	164	2026-03-06	343.978
9838	164	2026-03-07	352.300
9839	164	2026-03-08	356.249
9840	164	2026-03-09	361.433
9841	164	2026-03-10	367.296
9842	164	2026-03-11	369.559
9843	164	2026-03-12	377.837
9844	164	2026-03-13	384.513
9845	164	2026-03-14	386.612
9846	164	2026-03-15	390.943
9847	164	2026-03-16	392.880
9848	164	2026-03-17	402.544
9849	164	2026-03-18	411.980
9850	164	2026-03-19	421.286
9851	164	2026-03-20	426.429
9852	164	2026-03-21	435.727
9853	164	2026-03-22	439.034
9854	164	2026-03-23	440.277
9855	164	2026-03-24	443.464
9856	164	2026-03-25	450.160
9857	164	2026-03-26	455.577
9858	164	2026-03-27	461.174
9859	164	2026-03-28	466.334
9860	164	2026-03-29	472.725
9861	164	2026-03-30	481.658
9862	164	2026-03-31	486.413
9932	165	2026-03-01	322.252
9933	165	2026-03-02	331.105
9934	165	2026-03-03	338.531
9935	165	2026-03-04	340.121
9936	165	2026-03-05	348.281
9937	165	2026-03-06	357.561
9938	165	2026-03-07	359.430
9939	165	2026-03-08	361.940
9940	165	2026-03-09	367.674
9941	165	2026-03-10	371.515
9942	165	2026-03-11	374.941
9943	165	2026-03-12	384.277
9944	165	2026-03-13	387.818
9945	165	2026-03-14	394.601
9946	165	2026-03-15	396.341
9947	165	2026-03-16	397.665
9948	165	2026-03-17	398.696
9949	165	2026-03-18	403.981
9950	165	2026-03-19	405.658
9951	165	2026-03-20	409.082
9952	165	2026-03-21	418.740
9953	165	2026-03-22	424.502
9954	165	2026-03-23	425.295
9955	165	2026-03-24	430.989
9956	165	2026-03-25	440.452
9957	165	2026-03-26	444.047
9958	165	2026-03-27	446.483
9959	165	2026-03-28	452.985
9960	165	2026-03-29	459.231
9961	165	2026-03-30	465.742
9962	165	2026-03-31	475.685
10032	170	2026-03-01	306.550
10033	170	2026-03-02	311.361
10034	170	2026-03-03	313.859
10035	170	2026-03-04	317.494
10036	170	2026-03-05	320.735
10037	170	2026-03-06	328.097
10038	170	2026-03-07	333.116
10039	170	2026-03-08	338.543
10040	170	2026-03-09	346.871
10041	170	2026-03-10	350.952
10042	170	2026-03-11	357.387
10043	170	2026-03-12	358.779
10044	170	2026-03-13	367.355
10045	170	2026-03-14	368.955
10046	170	2026-03-15	378.299
10047	170	2026-03-16	388.200
10048	170	2026-03-17	392.671
10049	170	2026-03-18	396.608
10050	170	2026-03-19	397.292
10051	170	2026-03-20	401.856
10052	170	2026-03-21	403.818
10053	170	2026-03-22	405.115
10054	170	2026-03-23	410.676
10055	170	2026-03-24	412.540
10056	170	2026-03-25	419.202
10057	170	2026-03-26	419.825
10058	170	2026-03-27	428.867
10059	170	2026-03-28	430.771
10060	170	2026-03-29	435.142
10061	170	2026-03-30	440.367
10062	170	2026-03-31	441.420
10132	173	2026-03-01	306.096
10133	173	2026-03-02	309.390
10134	173	2026-03-03	319.333
10135	173	2026-03-04	322.450
10136	173	2026-03-05	323.638
10137	173	2026-03-06	328.088
10138	173	2026-03-07	333.761
10139	173	2026-03-08	335.873
10140	173	2026-03-09	344.108
10141	173	2026-03-10	346.216
10142	173	2026-03-11	348.560
10143	173	2026-03-12	357.225
10144	173	2026-03-13	361.946
10145	173	2026-03-14	367.113
10146	173	2026-03-15	374.584
10147	173	2026-03-16	377.841
10148	173	2026-03-17	378.947
10149	173	2026-03-18	385.462
10150	173	2026-03-19	389.053
10151	173	2026-03-20	389.421
10152	173	2026-03-21	397.116
10153	173	2026-03-22	400.504
10154	173	2026-03-23	402.067
10155	173	2026-03-24	406.593
10156	173	2026-03-25	409.357
10157	173	2026-03-26	415.484
10158	173	2026-03-27	419.091
10159	173	2026-03-28	420.718
10160	173	2026-03-29	428.721
10161	173	2026-03-30	437.682
10162	173	2026-03-31	447.465
10232	166	2026-03-01	325.806
10233	166	2026-03-02	331.387
10234	166	2026-03-03	338.042
10235	166	2026-03-04	341.967
10236	166	2026-03-05	346.300
10237	166	2026-03-06	353.655
10238	166	2026-03-07	362.244
10239	166	2026-03-08	367.784
10240	166	2026-03-09	369.583
10241	166	2026-03-10	369.744
10242	166	2026-03-11	379.406
10243	166	2026-03-12	383.097
10244	166	2026-03-13	385.591
10245	166	2026-03-14	392.966
10246	166	2026-03-15	398.035
10247	166	2026-03-16	405.720
10248	166	2026-03-17	415.017
10249	166	2026-03-18	423.485
10250	166	2026-03-19	426.658
10251	166	2026-03-20	428.905
10252	166	2026-03-21	437.610
10253	166	2026-03-22	446.837
10254	166	2026-03-23	456.457
10255	166	2026-03-24	457.179
10256	166	2026-03-25	458.794
10257	166	2026-03-26	465.476
10258	166	2026-03-27	472.758
10259	166	2026-03-28	474.022
10260	166	2026-03-29	483.581
10261	166	2026-03-30	492.531
10262	166	2026-03-31	497.103
10332	176	2026-03-01	304.067
10333	176	2026-03-02	310.653
10334	176	2026-03-03	314.929
10335	176	2026-03-04	316.305
10336	176	2026-03-05	321.879
10337	176	2026-03-06	322.988
10338	176	2026-03-07	331.552
10339	176	2026-03-08	338.889
10340	176	2026-03-09	343.654
10341	176	2026-03-10	344.604
10342	176	2026-03-11	348.661
10343	176	2026-03-12	350.030
10344	176	2026-03-13	359.897
10345	176	2026-03-14	367.325
10346	176	2026-03-15	375.036
10347	176	2026-03-16	384.374
10348	176	2026-03-17	389.557
10349	176	2026-03-18	389.693
10350	176	2026-03-19	390.369
10351	176	2026-03-20	394.005
10352	176	2026-03-21	396.864
10353	176	2026-03-22	405.318
10354	176	2026-03-23	406.274
10355	176	2026-03-24	416.232
10356	176	2026-03-25	422.612
10357	176	2026-03-26	432.264
10358	176	2026-03-27	438.036
10359	176	2026-03-28	444.809
10360	176	2026-03-29	452.764
10361	176	2026-03-30	459.754
10362	176	2026-03-31	460.901
10432	169	2026-03-01	267.487
10433	169	2026-03-02	274.930
10434	169	2026-03-03	281.341
10435	169	2026-03-04	282.690
10436	169	2026-03-05	289.627
10437	169	2026-03-06	292.155
10438	169	2026-03-07	301.886
10439	169	2026-03-08	309.075
10440	169	2026-03-09	318.185
10441	169	2026-03-10	328.078
10442	169	2026-03-11	330.667
10443	169	2026-03-12	332.503
10444	169	2026-03-13	333.844
10445	169	2026-03-14	343.616
10446	169	2026-03-15	346.181
10447	169	2026-03-16	351.944
10448	169	2026-03-17	352.440
10449	169	2026-03-18	353.292
10450	169	2026-03-19	358.111
10451	169	2026-03-20	365.282
10452	169	2026-03-21	373.782
10453	169	2026-03-22	383.229
10454	169	2026-03-23	385.291
10455	169	2026-03-24	388.023
10456	169	2026-03-25	388.844
10457	169	2026-03-26	390.850
10458	169	2026-03-27	392.292
10459	169	2026-03-28	396.325
10460	169	2026-03-29	400.343
10461	169	2026-03-30	409.247
10462	169	2026-03-31	414.848
10532	168	2026-03-01	331.138
10533	168	2026-03-02	337.021
10534	168	2026-03-03	337.702
10535	168	2026-03-04	345.577
10536	168	2026-03-05	352.644
10537	168	2026-03-06	354.990
10538	168	2026-03-07	361.129
10539	168	2026-03-08	364.199
10540	168	2026-03-09	366.992
10541	168	2026-03-10	373.362
10542	168	2026-03-11	379.700
10543	168	2026-03-12	387.302
10544	168	2026-03-13	392.284
10545	168	2026-03-14	398.419
10546	168	2026-03-15	406.336
10547	168	2026-03-16	415.248
10548	168	2026-03-17	423.847
10549	168	2026-03-18	426.959
10550	168	2026-03-19	428.250
10551	168	2026-03-20	436.830
10552	168	2026-03-21	445.337
10553	168	2026-03-22	455.063
10554	168	2026-03-23	457.706
10555	168	2026-03-24	459.373
10556	168	2026-03-25	465.657
10557	168	2026-03-26	475.353
10558	168	2026-03-27	479.182
10559	168	2026-03-28	479.851
10560	168	2026-03-29	487.594
10561	168	2026-03-30	489.693
10562	168	2026-03-31	499.538
10632	163	2026-03-01	303.812
10633	163	2026-03-02	307.093
10634	163	2026-03-03	313.251
10635	163	2026-03-04	315.837
10636	163	2026-03-05	317.617
10637	163	2026-03-06	324.788
10638	163	2026-03-07	331.103
10639	163	2026-03-08	336.210
10640	163	2026-03-09	341.738
10641	163	2026-03-10	344.851
10642	163	2026-03-11	345.505
10643	163	2026-03-12	349.769
10644	163	2026-03-13	352.223
10645	163	2026-03-14	355.152
10646	163	2026-03-15	361.900
10647	163	2026-03-16	371.073
10648	163	2026-03-17	371.343
10649	163	2026-03-18	380.729
10650	163	2026-03-19	384.434
10651	163	2026-03-20	389.824
10652	163	2026-03-21	392.036
10653	163	2026-03-22	400.058
10654	163	2026-03-23	407.957
10655	163	2026-03-24	416.645
10656	163	2026-03-25	422.751
10657	163	2026-03-26	432.663
10658	163	2026-03-27	438.051
10659	163	2026-03-28	442.882
10660	163	2026-03-29	447.154
10661	163	2026-03-30	449.076
10662	163	2026-03-31	456.565
\.


--
-- TOC entry 5320 (class 0 OID 17669)
-- Dependencies: 233
-- Data for Name: fct_device_readings_2026_04; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_04 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
9063	175	2026-04-01	475.895
9064	175	2026-04-02	481.424
9065	175	2026-04-03	490.443
9066	175	2026-04-04	490.612
9067	175	2026-04-05	496.491
9068	175	2026-04-06	504.427
9069	175	2026-04-07	508.463
9070	175	2026-04-08	517.842
9071	175	2026-04-09	520.668
9072	175	2026-04-10	528.739
9073	175	2026-04-11	532.120
9074	175	2026-04-12	535.381
9075	175	2026-04-13	540.890
9076	175	2026-04-14	546.357
9077	175	2026-04-15	552.825
9078	175	2026-04-16	555.550
9079	175	2026-04-17	564.509
9080	175	2026-04-18	566.415
9081	175	2026-04-19	570.171
9082	175	2026-04-20	573.295
9083	175	2026-04-21	578.409
9084	175	2026-04-22	583.409
9085	175	2026-04-23	591.734
9086	175	2026-04-24	593.330
9087	175	2026-04-25	599.087
9163	179	2026-04-01	399.404
9164	179	2026-04-02	402.722
9165	179	2026-04-03	406.344
9166	179	2026-04-04	412.362
9167	179	2026-04-05	420.951
9168	179	2026-04-06	430.678
9169	179	2026-04-07	435.740
9170	179	2026-04-08	437.266
9171	179	2026-04-09	441.103
9172	179	2026-04-10	448.874
9173	179	2026-04-11	456.047
9174	179	2026-04-12	465.337
9175	179	2026-04-13	474.365
9176	179	2026-04-14	482.219
9177	179	2026-04-15	488.573
9178	179	2026-04-16	490.375
9179	179	2026-04-17	494.547
9180	179	2026-04-18	499.939
9181	179	2026-04-19	508.711
9182	179	2026-04-20	516.884
9183	179	2026-04-21	525.133
9184	179	2026-04-22	528.902
9185	179	2026-04-23	532.950
9186	179	2026-04-24	537.402
9187	179	2026-04-25	540.667
9263	172	2026-04-01	417.993
9264	172	2026-04-02	427.409
9265	172	2026-04-03	437.251
9266	172	2026-04-04	445.678
9267	172	2026-04-05	451.457
9268	172	2026-04-06	457.864
9269	172	2026-04-07	464.730
9270	172	2026-04-08	471.985
9271	172	2026-04-09	478.498
9272	172	2026-04-10	479.954
9273	172	2026-04-11	488.444
9274	172	2026-04-12	492.807
9275	172	2026-04-13	502.335
9276	172	2026-04-14	502.912
9277	172	2026-04-15	509.088
9278	172	2026-04-16	517.975
9279	172	2026-04-17	527.965
9280	172	2026-04-18	537.858
9281	172	2026-04-19	539.795
9282	172	2026-04-20	548.134
9283	172	2026-04-21	549.094
9284	172	2026-04-22	555.587
9285	172	2026-04-23	561.644
9286	172	2026-04-24	571.567
9287	172	2026-04-25	575.636
9363	167	2026-04-01	464.209
9364	167	2026-04-02	472.589
9365	167	2026-04-03	476.618
9366	167	2026-04-04	482.437
9367	167	2026-04-05	485.584
9368	167	2026-04-06	487.922
9369	167	2026-04-07	489.921
9370	167	2026-04-08	496.726
9371	167	2026-04-09	503.271
9372	167	2026-04-10	507.054
9373	167	2026-04-11	509.520
9374	167	2026-04-12	515.191
9375	167	2026-04-13	521.251
9376	167	2026-04-14	521.657
9377	167	2026-04-15	531.148
9378	167	2026-04-16	539.795
9379	167	2026-04-17	541.874
9380	167	2026-04-18	550.168
9381	167	2026-04-19	558.941
9382	167	2026-04-20	562.743
9383	167	2026-04-21	567.462
9384	167	2026-04-22	568.925
9385	167	2026-04-23	572.927
9386	167	2026-04-24	573.174
9387	167	2026-04-25	576.684
9463	177	2026-04-01	469.334
9464	177	2026-04-02	477.132
9465	177	2026-04-03	480.937
9466	177	2026-04-04	485.639
9467	177	2026-04-05	491.582
9468	177	2026-04-06	499.074
9469	177	2026-04-07	507.361
9470	177	2026-04-08	514.473
9471	177	2026-04-09	516.898
9472	177	2026-04-10	526.512
9473	177	2026-04-11	533.759
9474	177	2026-04-12	539.709
9475	177	2026-04-13	547.096
9476	177	2026-04-14	554.187
9477	177	2026-04-15	554.937
9478	177	2026-04-16	563.971
9479	177	2026-04-17	572.560
9480	177	2026-04-18	576.028
9481	177	2026-04-19	577.658
9482	177	2026-04-20	582.178
9483	177	2026-04-21	587.237
9484	177	2026-04-22	589.818
9485	177	2026-04-23	592.745
9486	177	2026-04-24	601.018
9487	177	2026-04-25	609.649
9563	174	2026-04-01	511.294
9564	174	2026-04-02	518.543
9565	174	2026-04-03	521.249
9566	174	2026-04-04	526.767
9567	174	2026-04-05	532.820
9568	174	2026-04-06	539.209
9569	174	2026-04-07	548.212
9570	174	2026-04-08	550.379
9571	174	2026-04-09	557.257
9572	174	2026-04-10	559.574
9573	174	2026-04-11	564.427
9574	174	2026-04-12	569.944
9575	174	2026-04-13	578.571
9576	174	2026-04-14	582.443
9577	174	2026-04-15	587.451
9578	174	2026-04-16	591.408
9579	174	2026-04-17	592.914
9580	174	2026-04-18	597.089
9581	174	2026-04-19	601.955
9582	174	2026-04-20	611.014
9583	174	2026-04-21	614.820
9584	174	2026-04-22	621.507
9585	174	2026-04-23	631.286
9586	174	2026-04-24	639.416
9587	174	2026-04-25	646.503
9663	171	2026-04-01	473.558
9664	171	2026-04-02	474.180
9665	171	2026-04-03	483.307
9666	171	2026-04-04	486.862
9667	171	2026-04-05	496.860
9668	171	2026-04-06	503.151
9669	171	2026-04-07	509.203
9670	171	2026-04-08	513.876
9671	171	2026-04-09	514.059
9672	171	2026-04-10	519.814
9673	171	2026-04-11	521.570
9674	171	2026-04-12	524.807
9675	171	2026-04-13	525.239
9676	171	2026-04-14	527.403
9677	171	2026-04-15	534.796
9678	171	2026-04-16	542.494
9679	171	2026-04-17	545.225
9680	171	2026-04-18	548.690
9681	171	2026-04-19	553.104
9682	171	2026-04-20	559.716
9683	171	2026-04-21	569.492
9684	171	2026-04-22	571.832
9685	171	2026-04-23	573.685
9686	171	2026-04-24	582.942
9687	171	2026-04-25	591.070
9763	178	2026-04-01	422.764
9764	178	2026-04-02	432.196
9765	178	2026-04-03	432.839
9766	178	2026-04-04	442.108
9767	178	2026-04-05	444.935
9768	178	2026-04-06	449.760
9769	178	2026-04-07	459.414
9770	178	2026-04-08	465.175
9771	178	2026-04-09	466.631
9772	178	2026-04-10	469.028
9773	178	2026-04-11	471.069
9774	178	2026-04-12	476.283
9775	178	2026-04-13	481.175
9776	178	2026-04-14	481.871
9777	178	2026-04-15	488.691
9778	178	2026-04-16	495.188
9779	178	2026-04-17	498.398
9780	178	2026-04-18	504.514
9781	178	2026-04-19	506.388
9782	178	2026-04-20	513.966
9783	178	2026-04-21	522.327
9784	178	2026-04-22	524.513
9785	178	2026-04-23	530.279
9786	178	2026-04-24	535.815
9787	178	2026-04-25	539.623
9863	164	2026-04-01	489.837
9864	164	2026-04-02	491.705
9865	164	2026-04-03	497.542
9866	164	2026-04-04	498.775
9867	164	2026-04-05	503.369
9868	164	2026-04-06	507.229
9869	164	2026-04-07	508.620
9870	164	2026-04-08	517.871
9871	164	2026-04-09	526.084
9872	164	2026-04-10	535.409
9873	164	2026-04-11	536.073
9874	164	2026-04-12	538.057
9875	164	2026-04-13	540.589
9876	164	2026-04-14	544.707
9877	164	2026-04-15	551.974
9878	164	2026-04-16	555.550
9879	164	2026-04-17	559.577
9880	164	2026-04-18	562.802
9881	164	2026-04-19	567.575
9882	164	2026-04-20	570.694
9883	164	2026-04-21	575.655
9884	164	2026-04-22	578.348
9885	164	2026-04-23	579.445
9886	164	2026-04-24	580.109
9887	164	2026-04-25	583.746
9963	165	2026-04-01	482.612
9964	165	2026-04-02	483.983
9965	165	2026-04-03	491.234
9966	165	2026-04-04	493.155
9967	165	2026-04-05	500.491
9968	165	2026-04-06	509.650
9969	165	2026-04-07	511.299
9970	165	2026-04-08	517.532
9971	165	2026-04-09	522.937
9972	165	2026-04-10	526.757
9973	165	2026-04-11	526.976
9974	165	2026-04-12	536.718
9975	165	2026-04-13	540.675
9976	165	2026-04-14	545.800
9977	165	2026-04-15	546.044
9978	165	2026-04-16	555.019
9979	165	2026-04-17	564.202
9980	165	2026-04-18	565.900
9981	165	2026-04-19	571.165
9982	165	2026-04-20	575.190
9983	165	2026-04-21	577.432
9984	165	2026-04-22	580.643
9985	165	2026-04-23	590.212
9986	165	2026-04-24	596.985
9987	165	2026-04-25	604.838
10063	170	2026-04-01	444.479
10064	170	2026-04-02	449.296
10065	170	2026-04-03	456.230
10066	170	2026-04-04	465.282
10067	170	2026-04-05	469.718
10068	170	2026-04-06	477.019
10069	170	2026-04-07	482.259
10070	170	2026-04-08	486.699
10071	170	2026-04-09	493.005
10072	170	2026-04-10	496.006
10073	170	2026-04-11	496.851
10074	170	2026-04-12	506.419
10075	170	2026-04-13	515.476
10076	170	2026-04-14	516.108
10077	170	2026-04-15	523.108
10078	170	2026-04-16	531.067
10079	170	2026-04-17	540.762
10080	170	2026-04-18	543.711
10081	170	2026-04-19	547.839
10082	170	2026-04-20	550.319
10083	170	2026-04-21	557.584
10084	170	2026-04-22	564.417
10085	170	2026-04-23	570.541
10086	170	2026-04-24	571.261
10087	170	2026-04-25	579.328
10163	173	2026-04-01	450.263
10164	173	2026-04-02	456.154
10165	173	2026-04-03	460.815
10166	173	2026-04-04	465.667
10167	173	2026-04-05	468.901
10168	173	2026-04-06	477.352
10169	173	2026-04-07	483.381
10170	173	2026-04-08	490.781
10171	173	2026-04-09	497.744
10172	173	2026-04-10	502.384
10173	173	2026-04-11	510.295
10174	173	2026-04-12	511.960
10175	173	2026-04-13	513.258
10176	173	2026-04-14	522.838
10177	173	2026-04-15	526.738
10178	173	2026-04-16	528.915
10179	173	2026-04-17	537.815
10180	173	2026-04-18	543.311
10181	173	2026-04-19	546.518
10182	173	2026-04-20	548.184
10183	173	2026-04-21	552.284
10184	173	2026-04-22	554.524
10185	173	2026-04-23	559.664
10186	173	2026-04-24	565.159
10187	173	2026-04-25	567.868
10263	166	2026-04-01	501.469
10264	166	2026-04-02	502.616
10265	166	2026-04-03	506.888
10266	166	2026-04-04	507.365
10267	166	2026-04-05	515.679
10268	166	2026-04-06	517.776
10269	166	2026-04-07	527.127
10270	166	2026-04-08	529.950
10271	166	2026-04-09	534.461
10272	166	2026-04-10	537.647
10273	166	2026-04-11	546.558
10274	166	2026-04-12	555.652
10275	166	2026-04-13	562.005
10276	166	2026-04-14	567.067
10277	166	2026-04-15	570.987
10278	166	2026-04-16	572.154
10279	166	2026-04-17	573.723
10280	166	2026-04-18	574.560
10281	166	2026-04-19	584.045
10282	166	2026-04-20	585.398
10283	166	2026-04-21	589.093
10284	166	2026-04-22	597.857
10285	166	2026-04-23	604.518
10286	166	2026-04-24	611.619
10287	166	2026-04-25	613.585
10363	176	2026-04-01	464.015
10364	176	2026-04-02	471.171
10365	176	2026-04-03	477.749
10366	176	2026-04-04	487.723
10367	176	2026-04-05	488.196
10368	176	2026-04-06	489.533
10369	176	2026-04-07	492.440
10370	176	2026-04-08	494.999
10371	176	2026-04-09	499.564
10372	176	2026-04-10	502.350
10373	176	2026-04-11	503.698
10374	176	2026-04-12	508.070
10375	176	2026-04-13	510.688
10376	176	2026-04-14	520.384
10377	176	2026-04-15	525.680
10378	176	2026-04-16	530.507
10379	176	2026-04-17	532.273
10380	176	2026-04-18	541.524
10381	176	2026-04-19	550.655
10382	176	2026-04-20	559.775
10383	176	2026-04-21	560.630
10384	176	2026-04-22	567.836
10385	176	2026-04-23	577.535
10386	176	2026-04-24	583.730
10387	176	2026-04-25	592.237
10463	169	2026-04-01	420.447
10464	169	2026-04-02	429.581
10465	169	2026-04-03	431.275
10466	169	2026-04-04	431.448
10467	169	2026-04-05	436.607
10468	169	2026-04-06	439.972
10469	169	2026-04-07	447.071
10470	169	2026-04-08	456.953
10471	169	2026-04-09	460.561
10472	169	2026-04-10	461.829
10473	169	2026-04-11	465.217
10474	169	2026-04-12	473.120
10475	169	2026-04-13	477.037
10476	169	2026-04-14	479.092
10477	169	2026-04-15	479.798
10478	169	2026-04-16	483.358
10479	169	2026-04-17	487.990
10480	169	2026-04-18	492.089
10481	169	2026-04-19	500.949
10482	169	2026-04-20	502.320
10483	169	2026-04-21	509.468
10484	169	2026-04-22	518.970
10485	169	2026-04-23	522.582
10486	169	2026-04-24	527.198
10487	169	2026-04-25	528.677
10563	168	2026-04-01	501.288
10564	168	2026-04-02	508.808
10565	168	2026-04-03	510.396
10566	168	2026-04-04	511.418
10567	168	2026-04-05	519.158
10568	168	2026-04-06	519.607
10569	168	2026-04-07	524.640
10570	168	2026-04-08	529.091
10571	168	2026-04-09	529.629
10572	168	2026-04-10	531.170
10573	168	2026-04-11	534.417
10574	168	2026-04-12	543.861
10575	168	2026-04-13	545.355
10576	168	2026-04-14	548.639
10577	168	2026-04-15	557.808
10578	168	2026-04-16	565.751
10579	168	2026-04-17	567.632
10580	168	2026-04-18	574.092
10581	168	2026-04-19	580.193
10582	168	2026-04-20	587.937
10583	168	2026-04-21	588.099
10584	168	2026-04-22	596.998
10585	168	2026-04-23	600.560
10586	168	2026-04-24	609.818
10587	168	2026-04-25	611.758
10663	163	2026-04-01	459.740
10664	163	2026-04-02	461.325
10665	163	2026-04-03	470.578
10666	163	2026-04-04	477.522
10667	163	2026-04-05	487.094
10668	163	2026-04-06	495.337
10669	163	2026-04-07	500.624
10670	163	2026-04-08	506.100
10671	163	2026-04-09	513.131
10672	163	2026-04-10	521.890
10673	163	2026-04-11	528.995
10674	163	2026-04-12	532.870
10675	163	2026-04-13	537.525
10676	163	2026-04-14	542.247
10677	163	2026-04-15	544.789
10678	163	2026-04-16	545.633
10679	163	2026-04-17	554.592
10680	163	2026-04-18	560.808
10681	163	2026-04-19	561.956
10682	163	2026-04-20	562.546
10683	163	2026-04-21	563.654
10684	163	2026-04-22	565.333
10685	163	2026-04-23	575.166
10686	163	2026-04-24	584.106
10687	163	2026-04-25	592.177
\.


--
-- TOC entry 5321 (class 0 OID 17681)
-- Dependencies: 234
-- Data for Name: fct_device_readings_2026_05; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_05 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
\.


--
-- TOC entry 5322 (class 0 OID 17693)
-- Dependencies: 235
-- Data for Name: fct_device_readings_2026_06; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_06 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
\.


--
-- TOC entry 5323 (class 0 OID 17705)
-- Dependencies: 236
-- Data for Name: fct_device_readings_2026_07; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_07 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
\.


--
-- TOC entry 5316 (class 0 OID 17473)
-- Dependencies: 228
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
-- TOC entry 5309 (class 0 OID 16468)
-- Dependencies: 221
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
-- TOC entry 5315 (class 0 OID 17461)
-- Dependencies: 227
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
-- TOC entry 5311 (class 0 OID 16493)
-- Dependencies: 223
-- Data for Name: t_dim_metering_device_type; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.t_dim_metering_device_type (device_type_id, device_type) FROM stdin;
1	Cold Water Meter
2	Hot Water Meter
3	Electricity Meter
4	Gas Meter
\.


--
-- TOC entry 5324 (class 0 OID 17749)
-- Dependencies: 237
-- Data for Name: v_new_start_date; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.v_new_start_date ("coalesce") FROM stdin;
2026-02-15
\.


--
-- TOC entry 5334 (class 0 OID 0)
-- Dependencies: 226
-- Name: seq_device_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_id', 19, true);


--
-- TOC entry 5335 (class 0 OID 0)
-- Dependencies: 224
-- Name: seq_device_installation_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_installation_id', 179, true);


--
-- TOC entry 5336 (class 0 OID 0)
-- Dependencies: 225
-- Name: seq_device_reading_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_reading_id', 10687, true);


--
-- TOC entry 5337 (class 0 OID 0)
-- Dependencies: 222
-- Name: seq_device_type_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_type_id', 4, true);


--
-- TOC entry 5338 (class 0 OID 0)
-- Dependencies: 220
-- Name: seq_location_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_location_id', 13, true);


--
-- TOC entry 5135 (class 2606 OID 17627)
-- Name: fct_device_readings fct_device_readings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings
    ADD CONSTRAINT fct_device_readings_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5137 (class 2606 OID 17638)
-- Name: fct_device_readings_2026_01 fct_device_readings_2026_01_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_01
    ADD CONSTRAINT fct_device_readings_2026_01_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5139 (class 2606 OID 17650)
-- Name: fct_device_readings_2026_02 fct_device_readings_2026_02_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_02
    ADD CONSTRAINT fct_device_readings_2026_02_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5141 (class 2606 OID 17662)
-- Name: fct_device_readings_2026_03 fct_device_readings_2026_03_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_03
    ADD CONSTRAINT fct_device_readings_2026_03_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5143 (class 2606 OID 17674)
-- Name: fct_device_readings_2026_04 fct_device_readings_2026_04_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_04
    ADD CONSTRAINT fct_device_readings_2026_04_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5145 (class 2606 OID 17686)
-- Name: fct_device_readings_2026_05 fct_device_readings_2026_05_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_05
    ADD CONSTRAINT fct_device_readings_2026_05_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5147 (class 2606 OID 17698)
-- Name: fct_device_readings_2026_06 fct_device_readings_2026_06_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_06
    ADD CONSTRAINT fct_device_readings_2026_06_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5149 (class 2606 OID 17710)
-- Name: fct_device_readings_2026_07 fct_device_readings_2026_07_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_07
    ADD CONSTRAINT fct_device_readings_2026_07_pkey PRIMARY KEY (installation_id, reading_date);


--
-- TOC entry 5129 (class 2606 OID 17485)
-- Name: t_device_installation reject_device_overlap; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT reject_device_overlap EXCLUDE USING gist (device_id WITH =, daterange(start_date, COALESCE(end_date, 'infinity'::date), '[]'::text) WITH &&);


--
-- TOC entry 5131 (class 2606 OID 17487)
-- Name: t_device_installation reject_location_type_overlap; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT reject_location_type_overlap EXCLUDE USING gist (location_id WITH =, device_type_id WITH =, daterange(start_date, COALESCE(end_date, 'infinity'::date), '[]'::text) WITH &&);


--
-- TOC entry 5133 (class 2606 OID 17483)
-- Name: t_device_installation t_device_installation_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_pkey PRIMARY KEY (device_installation_id);


--
-- TOC entry 5121 (class 2606 OID 16479)
-- Name: t_dim_location t_dim_location_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_location
    ADD CONSTRAINT t_dim_location_pkey PRIMARY KEY (location_id);


--
-- TOC entry 5125 (class 2606 OID 17472)
-- Name: t_dim_metering_device t_dim_metering_device_device_serial_number_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device
    ADD CONSTRAINT t_dim_metering_device_device_serial_number_key UNIQUE (device_serial_number);


--
-- TOC entry 5127 (class 2606 OID 17470)
-- Name: t_dim_metering_device t_dim_metering_device_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device
    ADD CONSTRAINT t_dim_metering_device_pkey PRIMARY KEY (device_id);


--
-- TOC entry 5123 (class 2606 OID 16502)
-- Name: t_dim_metering_device_type t_dim_metering_device_type_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device_type
    ADD CONSTRAINT t_dim_metering_device_type_pkey PRIMARY KEY (device_type_id);


--
-- TOC entry 5150 (class 0 OID 0)
-- Name: fct_device_readings_2026_01_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_01_pkey;


--
-- TOC entry 5151 (class 0 OID 0)
-- Name: fct_device_readings_2026_02_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_02_pkey;


--
-- TOC entry 5152 (class 0 OID 0)
-- Name: fct_device_readings_2026_03_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_03_pkey;


--
-- TOC entry 5153 (class 0 OID 0)
-- Name: fct_device_readings_2026_04_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_04_pkey;


--
-- TOC entry 5154 (class 0 OID 0)
-- Name: fct_device_readings_2026_05_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_05_pkey;


--
-- TOC entry 5155 (class 0 OID 0)
-- Name: fct_device_readings_2026_06_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_06_pkey;


--
-- TOC entry 5156 (class 0 OID 0)
-- Name: fct_device_readings_2026_07_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_07_pkey;


--
-- TOC entry 5160 (class 2606 OID 17628)
-- Name: fct_device_readings fct_device_readings_installation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE public.fct_device_readings
    ADD CONSTRAINT fct_device_readings_installation_id_fkey FOREIGN KEY (installation_id) REFERENCES public.t_device_installation(device_installation_id) ON DELETE CASCADE;


--
-- TOC entry 5157 (class 2606 OID 17488)
-- Name: t_device_installation t_device_installation_device_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_device_id_fkey FOREIGN KEY (device_id) REFERENCES public.t_dim_metering_device(device_id) ON DELETE CASCADE;


--
-- TOC entry 5158 (class 2606 OID 17498)
-- Name: t_device_installation t_device_installation_device_type_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_device_type_id_fkey FOREIGN KEY (device_type_id) REFERENCES public.t_dim_metering_device_type(device_type_id) ON DELETE RESTRICT;


--
-- TOC entry 5159 (class 2606 OID 17493)
-- Name: t_device_installation t_device_installation_location_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_location_id_fkey FOREIGN KEY (location_id) REFERENCES public.t_dim_location(location_id) ON DELETE CASCADE;


-- Completed on 2026-06-14 11:09:37

--
-- PostgreSQL database dump complete
--

\unrestrict GbFQrzFWhWGcIjjXle4mOoGVngmhfjKMXLPkWE1tOx7CYZctgE2Yy6CH6P9Ocw9


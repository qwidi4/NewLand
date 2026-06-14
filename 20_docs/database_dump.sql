--
-- PostgreSQL database dump
--

\restrict rnTbokuAOS2AQCN0dlcfiN4sS3VPjJkBWWx1nPTa5cjRQ9RpnmFs37l5ce6xM4N

-- Dumped from database version 18.4
-- Dumped by pg_dump version 18.4

-- Started on 2026-06-14 02:23:17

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
-- TOC entry 5323 (class 0 OID 0)
-- Dependencies: 2
-- Name: EXTENSION btree_gist; Type: COMMENT; Schema: -; Owner: 
--

COMMENT ON EXTENSION btree_gist IS 'support for indexing common datatypes in GiST';


--
-- TOC entry 412 (class 1255 OID 17384)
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
            GREATEST(di.Start_date, v_month_start) AS search_start,
            LEAST(COALESCE(di.End_date, '2100-12-31'::DATE), v_month_end) AS search_end
        FROM T_DEVICE_INSTALLATION di
        JOIN T_DIM_METERING_DEVICE d ON di.Device_id = d.Device_id
        JOIN T_DIM_METERING_DEVICE_TYPE dt ON di.Device_Type_id = dt.Device_Type_id
        JOIN T_DIM_LOCATION l ON di.location_id = l.location_id
        WHERE di.location_id = p_location_id
          AND di.Start_date <= v_month_end
          AND (di.End_date IS NULL OR di.End_date >= v_month_start)
    ),
    CTE_PREDATA AS (
        SELECT 
            ai.Device_installation_id,
            COALESCE(
                (SELECT r.reading_value FROM FCT_DEVICE_READINGS r 
                 WHERE r.installation_id = ai.Device_installation_id AND r.reading_date >= ai.search_start
                 ORDER BY r.reading_date ASC LIMIT 1), 
                ai.Initial_value
            ) AS first_reading,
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
-- TOC entry 386 (class 1255 OID 17433)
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
            Initial_value
        FROM T_DEVICE_INSTALLATION
        WHERE End_date IS NULL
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
-- TOC entry 342 (class 1255 OID 17346)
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
            CURRENT_DATE,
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

        v_new_start_date :=
            CURRENT_DATE;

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
-- TOC entry 228 (class 1259 OID 17271)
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
-- TOC entry 229 (class 1259 OID 17281)
-- Name: fct_device_readings; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass) NOT NULL,
    installation_id integer,
    reading_date date NOT NULL,
    reading_value numeric(12,3) NOT NULL
)
PARTITION BY RANGE (reading_date);


ALTER TABLE public.fct_device_readings OWNER TO postgres;

SET default_table_access_method = heap;

--
-- TOC entry 230 (class 1259 OID 17309)
-- Name: fct_device_readings_2026_01; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_01 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass) CONSTRAINT fct_device_readings_device_reading_id_not_null NOT NULL,
    installation_id integer,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_01 OWNER TO postgres;

--
-- TOC entry 231 (class 1259 OID 17321)
-- Name: fct_device_readings_2026_02; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_02 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass) CONSTRAINT fct_device_readings_device_reading_id_not_null NOT NULL,
    installation_id integer,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_02 OWNER TO postgres;

--
-- TOC entry 232 (class 1259 OID 17333)
-- Name: fct_device_readings_2026_03; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_03 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass) CONSTRAINT fct_device_readings_device_reading_id_not_null NOT NULL,
    installation_id integer,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_03 OWNER TO postgres;

--
-- TOC entry 233 (class 1259 OID 17347)
-- Name: fct_device_readings_2026_04; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_04 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass) CONSTRAINT fct_device_readings_device_reading_id_not_null NOT NULL,
    installation_id integer,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_04 OWNER TO postgres;

--
-- TOC entry 234 (class 1259 OID 17359)
-- Name: fct_device_readings_2026_05; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_05 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass) CONSTRAINT fct_device_readings_device_reading_id_not_null NOT NULL,
    installation_id integer,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_05 OWNER TO postgres;

--
-- TOC entry 235 (class 1259 OID 17371)
-- Name: fct_device_readings_2026_06; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_06 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass) CONSTRAINT fct_device_readings_device_reading_id_not_null NOT NULL,
    installation_id integer,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_06 OWNER TO postgres;

--
-- TOC entry 236 (class 1259 OID 17385)
-- Name: fct_device_readings_2026_07; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.fct_device_readings_2026_07 (
    device_reading_id integer DEFAULT nextval('public.seq_device_reading_id'::regclass) CONSTRAINT fct_device_readings_device_reading_id_not_null NOT NULL,
    installation_id integer,
    reading_date date CONSTRAINT fct_device_readings_reading_date_not_null NOT NULL,
    reading_value numeric(12,3) CONSTRAINT fct_device_readings_reading_value_not_null NOT NULL
);


ALTER TABLE public.fct_device_readings_2026_07 OWNER TO postgres;

--
-- TOC entry 223 (class 1259 OID 16482)
-- Name: t_dim_metering_device; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.t_dim_metering_device (
    device_id integer NOT NULL,
    device_serial_number character varying NOT NULL
);


ALTER TABLE public.t_dim_metering_device OWNER TO postgres;

--
-- TOC entry 222 (class 1259 OID 16481)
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
-- TOC entry 5324 (class 0 OID 0)
-- Dependencies: 222
-- Name: seq_device_id; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.seq_device_id OWNED BY public.t_dim_metering_device.device_id;


--
-- TOC entry 226 (class 1259 OID 16503)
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
-- TOC entry 225 (class 1259 OID 16493)
-- Name: t_dim_metering_device_type; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.t_dim_metering_device_type (
    device_type_id integer NOT NULL,
    device_type character varying NOT NULL
);


ALTER TABLE public.t_dim_metering_device_type OWNER TO postgres;

--
-- TOC entry 224 (class 1259 OID 16492)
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
-- TOC entry 5325 (class 0 OID 0)
-- Dependencies: 224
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
-- TOC entry 5326 (class 0 OID 0)
-- Dependencies: 220
-- Name: seq_location_id; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.seq_location_id OWNED BY public.t_dim_location.location_id;


--
-- TOC entry 227 (class 1259 OID 17241)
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
-- TOC entry 5095 (class 0 OID 0)
-- Name: fct_device_readings_2026_01; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_01 FOR VALUES FROM ('2026-01-01') TO ('2026-02-01');


--
-- TOC entry 5096 (class 0 OID 0)
-- Name: fct_device_readings_2026_02; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_02 FOR VALUES FROM ('2026-02-01') TO ('2026-03-01');


--
-- TOC entry 5097 (class 0 OID 0)
-- Name: fct_device_readings_2026_03; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_03 FOR VALUES FROM ('2026-03-01') TO ('2026-04-01');


--
-- TOC entry 5098 (class 0 OID 0)
-- Name: fct_device_readings_2026_04; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_04 FOR VALUES FROM ('2026-04-01') TO ('2026-05-01');


--
-- TOC entry 5099 (class 0 OID 0)
-- Name: fct_device_readings_2026_05; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_05 FOR VALUES FROM ('2026-05-01') TO ('2026-06-01');


--
-- TOC entry 5100 (class 0 OID 0)
-- Name: fct_device_readings_2026_06; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_06 FOR VALUES FROM ('2026-06-01') TO ('2026-07-01');


--
-- TOC entry 5101 (class 0 OID 0)
-- Name: fct_device_readings_2026_07; Type: TABLE ATTACH; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings ATTACH PARTITION public.fct_device_readings_2026_07 FOR VALUES FROM ('2026-07-01') TO ('2026-08-01');


--
-- TOC entry 5102 (class 2604 OID 16471)
-- Name: t_dim_location location_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_location ALTER COLUMN location_id SET DEFAULT nextval('public.seq_location_id'::regclass);


--
-- TOC entry 5103 (class 2604 OID 16485)
-- Name: t_dim_metering_device device_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device ALTER COLUMN device_id SET DEFAULT nextval('public.seq_device_id'::regclass);


--
-- TOC entry 5104 (class 2604 OID 16496)
-- Name: t_dim_metering_device_type device_type_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device_type ALTER COLUMN device_type_id SET DEFAULT nextval('public.seq_device_type_id'::regclass);


--
-- TOC entry 5311 (class 0 OID 17309)
-- Dependencies: 230
-- Data for Name: fct_device_readings_2026_01; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_01 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
4	53	2026-01-01	6.831
5	53	2026-01-02	16.230
6	53	2026-01-03	16.379
7	53	2026-01-04	21.281
8	53	2026-01-05	26.223
9	53	2026-01-06	26.878
10	53	2026-01-07	33.283
11	53	2026-01-08	35.206
12	53	2026-01-09	36.747
13	53	2026-01-10	37.072
14	53	2026-01-11	42.347
15	53	2026-01-12	47.929
16	53	2026-01-13	55.255
17	53	2026-01-14	61.381
18	53	2026-01-15	68.895
19	53	2026-01-16	73.706
20	53	2026-01-17	79.137
21	53	2026-01-18	79.333
22	53	2026-01-19	80.056
23	53	2026-01-20	84.229
24	53	2026-01-21	93.915
25	53	2026-01-22	99.566
26	53	2026-01-23	106.563
27	53	2026-01-24	112.245
28	53	2026-01-25	119.909
29	53	2026-01-26	120.581
30	53	2026-01-27	123.837
31	53	2026-01-28	124.370
32	53	2026-01-29	132.238
33	53	2026-01-30	139.334
34	53	2026-01-31	142.882
94	54	2026-01-01	5.535
95	54	2026-01-02	11.832
96	54	2026-01-03	14.734
97	54	2026-01-04	21.264
98	54	2026-01-05	27.174
99	54	2026-01-06	33.500
100	54	2026-01-07	40.013
101	54	2026-01-08	49.693
102	54	2026-01-09	50.262
103	54	2026-01-10	55.557
104	54	2026-01-11	62.840
105	54	2026-01-12	66.908
106	54	2026-01-13	70.876
107	54	2026-01-14	77.282
108	54	2026-01-15	82.037
109	54	2026-01-16	90.653
110	54	2026-01-17	97.058
111	54	2026-01-18	100.023
112	54	2026-01-19	102.954
113	54	2026-01-20	107.261
114	54	2026-01-21	111.153
115	54	2026-01-22	113.408
116	54	2026-01-23	117.350
117	54	2026-01-24	125.720
118	54	2026-01-25	129.596
119	54	2026-01-26	132.488
120	54	2026-01-27	136.248
121	54	2026-01-28	136.532
122	54	2026-01-29	142.225
123	54	2026-01-30	146.012
124	54	2026-01-31	154.304
184	55	2026-01-01	0.463
185	55	2026-01-02	3.622
186	55	2026-01-03	4.482
187	55	2026-01-04	6.499
188	55	2026-01-05	15.486
189	55	2026-01-06	19.864
190	55	2026-01-07	21.909
191	55	2026-01-08	27.312
192	55	2026-01-09	29.161
193	55	2026-01-10	33.826
194	55	2026-01-11	41.058
195	55	2026-01-12	48.174
196	55	2026-01-13	56.304
197	55	2026-01-14	59.905
198	55	2026-01-15	68.033
199	55	2026-01-16	73.759
200	55	2026-01-17	76.724
201	55	2026-01-18	82.651
202	55	2026-01-19	91.793
203	55	2026-01-20	101.312
204	55	2026-01-21	101.539
205	55	2026-01-22	108.772
206	55	2026-01-23	117.526
207	55	2026-01-24	119.129
208	55	2026-01-25	126.658
209	55	2026-01-26	126.776
210	55	2026-01-27	129.142
211	55	2026-01-28	131.435
212	55	2026-01-29	134.464
213	55	2026-01-30	142.668
214	55	2026-01-31	143.687
274	56	2026-01-01	8.840
275	56	2026-01-02	10.002
276	56	2026-01-03	17.354
277	56	2026-01-04	22.646
278	56	2026-01-05	29.784
279	56	2026-01-06	34.343
280	56	2026-01-07	43.268
281	56	2026-01-08	52.425
282	56	2026-01-09	60.984
283	56	2026-01-10	63.962
284	56	2026-01-11	66.554
285	56	2026-01-12	69.823
286	56	2026-01-13	70.521
287	56	2026-01-14	73.722
288	56	2026-01-15	76.083
289	56	2026-01-16	82.502
290	56	2026-01-17	90.717
291	56	2026-01-18	95.392
292	56	2026-01-19	97.837
293	56	2026-01-20	98.400
294	56	2026-01-21	102.227
295	56	2026-01-22	111.769
296	56	2026-01-23	113.305
297	56	2026-01-24	116.099
298	56	2026-01-25	126.098
299	56	2026-01-26	131.111
300	56	2026-01-27	138.509
301	56	2026-01-28	145.177
302	56	2026-01-29	150.932
303	56	2026-01-30	154.173
304	56	2026-01-31	163.355
364	57	2026-01-01	9.386
365	57	2026-01-02	15.092
366	57	2026-01-03	15.687
367	57	2026-01-04	23.120
368	57	2026-01-05	29.297
369	57	2026-01-06	30.531
370	57	2026-01-07	35.775
371	57	2026-01-08	39.948
372	57	2026-01-09	49.750
373	57	2026-01-10	58.219
374	57	2026-01-11	64.878
375	57	2026-01-12	67.455
376	57	2026-01-13	72.101
377	57	2026-01-14	81.483
378	57	2026-01-15	89.920
379	57	2026-01-16	97.797
380	57	2026-01-17	105.951
381	57	2026-01-18	114.593
382	57	2026-01-19	121.249
383	57	2026-01-20	125.820
384	57	2026-01-21	132.708
385	57	2026-01-22	139.390
386	57	2026-01-23	145.116
387	57	2026-01-24	154.829
388	57	2026-01-25	155.340
389	57	2026-01-26	157.083
390	57	2026-01-27	166.156
391	57	2026-01-28	174.636
392	57	2026-01-29	183.490
393	57	2026-01-30	191.662
394	57	2026-01-31	198.633
454	58	2026-01-01	6.099
455	58	2026-01-02	15.542
456	58	2026-01-03	20.742
457	58	2026-01-04	24.913
458	58	2026-01-05	29.268
459	58	2026-01-06	34.967
460	58	2026-01-07	35.658
461	58	2026-01-08	44.587
462	58	2026-01-09	46.558
463	58	2026-01-10	52.130
464	58	2026-01-11	58.388
465	58	2026-01-12	68.136
466	58	2026-01-13	72.550
467	58	2026-01-14	75.254
468	58	2026-01-15	84.842
469	58	2026-01-16	90.497
470	58	2026-01-17	92.772
471	58	2026-01-18	102.134
472	58	2026-01-19	107.676
473	58	2026-01-20	117.144
474	58	2026-01-21	124.293
475	58	2026-01-22	127.604
476	58	2026-01-23	136.346
477	58	2026-01-24	144.361
478	58	2026-01-25	153.240
479	58	2026-01-26	161.065
480	58	2026-01-27	164.491
481	58	2026-01-28	167.143
482	58	2026-01-29	169.232
483	58	2026-01-30	174.194
484	58	2026-01-31	181.789
544	59	2026-01-01	7.225
545	59	2026-01-02	7.638
546	59	2026-01-03	17.537
547	59	2026-01-04	25.946
548	59	2026-01-05	31.191
549	59	2026-01-06	39.135
550	59	2026-01-07	44.383
551	59	2026-01-08	50.686
552	59	2026-01-09	55.013
553	59	2026-01-10	61.733
554	59	2026-01-11	64.504
555	59	2026-01-12	70.498
556	59	2026-01-13	72.327
557	59	2026-01-14	77.315
558	59	2026-01-15	83.359
559	59	2026-01-16	90.698
560	59	2026-01-17	99.906
561	59	2026-01-18	109.394
562	59	2026-01-19	110.960
563	59	2026-01-20	118.842
564	59	2026-01-21	128.497
565	59	2026-01-22	135.946
566	59	2026-01-23	140.200
567	59	2026-01-24	149.887
568	59	2026-01-25	158.688
569	59	2026-01-26	159.209
570	59	2026-01-27	165.860
571	59	2026-01-28	172.666
572	59	2026-01-29	179.836
573	59	2026-01-30	186.391
574	59	2026-01-31	193.109
634	60	2026-01-01	4.862
635	60	2026-01-02	13.625
636	60	2026-01-03	20.758
637	60	2026-01-04	24.959
638	60	2026-01-05	32.408
639	60	2026-01-06	41.093
640	60	2026-01-07	41.213
641	60	2026-01-08	43.726
642	60	2026-01-09	47.495
643	60	2026-01-10	57.112
644	60	2026-01-11	58.330
645	60	2026-01-12	59.762
646	60	2026-01-13	65.799
647	60	2026-01-14	75.395
648	60	2026-01-15	81.533
649	60	2026-01-16	85.867
650	60	2026-01-17	86.722
651	60	2026-01-18	91.434
652	60	2026-01-19	96.524
653	60	2026-01-20	100.337
654	60	2026-01-21	104.207
655	60	2026-01-22	106.076
656	60	2026-01-23	112.370
657	60	2026-01-24	117.257
658	60	2026-01-25	124.605
659	60	2026-01-26	129.650
660	60	2026-01-27	130.534
661	60	2026-01-28	138.593
662	60	2026-01-29	141.685
663	60	2026-01-30	151.295
664	60	2026-01-31	152.970
724	61	2026-01-01	8.653
725	61	2026-01-02	12.871
726	61	2026-01-03	20.903
727	61	2026-01-04	22.276
728	61	2026-01-05	30.851
729	61	2026-01-06	38.011
730	61	2026-01-07	39.382
731	61	2026-01-08	47.269
732	61	2026-01-09	53.900
733	61	2026-01-10	56.890
734	61	2026-01-11	62.873
735	61	2026-01-12	63.278
736	61	2026-01-13	63.685
737	61	2026-01-14	69.189
738	61	2026-01-15	73.462
739	61	2026-01-16	82.975
740	61	2026-01-17	91.295
741	61	2026-01-18	95.764
742	61	2026-01-19	100.320
743	61	2026-01-20	108.007
744	61	2026-01-21	111.119
745	61	2026-01-22	116.754
746	61	2026-01-23	126.103
747	61	2026-01-24	133.304
748	61	2026-01-25	135.328
749	61	2026-01-26	142.279
750	61	2026-01-27	144.831
751	61	2026-01-28	151.911
752	61	2026-01-29	157.928
753	61	2026-01-30	158.860
754	61	2026-01-31	166.428
814	62	2026-01-01	1.728
815	62	2026-01-02	6.205
816	62	2026-01-03	11.515
817	62	2026-01-04	20.522
818	62	2026-01-05	29.200
819	62	2026-01-06	35.493
820	62	2026-01-07	39.051
821	62	2026-01-08	46.222
822	62	2026-01-09	50.409
823	62	2026-01-10	51.437
824	62	2026-01-11	53.135
825	62	2026-01-12	57.432
826	62	2026-01-13	65.556
827	62	2026-01-14	66.454
828	62	2026-01-15	69.080
829	62	2026-01-16	74.702
830	62	2026-01-17	80.210
831	62	2026-01-18	86.024
832	62	2026-01-19	90.545
833	62	2026-01-20	100.465
834	62	2026-01-21	103.306
835	62	2026-01-22	111.802
836	62	2026-01-23	121.048
837	62	2026-01-24	125.383
838	62	2026-01-25	129.291
839	62	2026-01-26	139.279
840	62	2026-01-27	140.415
841	62	2026-01-28	143.642
842	62	2026-01-29	152.477
843	62	2026-01-30	158.718
844	62	2026-01-31	161.423
904	63	2026-01-01	1.827
905	63	2026-01-02	9.060
906	63	2026-01-03	17.901
907	63	2026-01-04	27.895
908	63	2026-01-05	35.167
909	63	2026-01-06	43.536
910	63	2026-01-07	53.047
911	63	2026-01-08	54.724
912	63	2026-01-09	63.775
913	63	2026-01-10	69.053
914	63	2026-01-11	76.046
915	63	2026-01-12	83.327
916	63	2026-01-13	83.558
917	63	2026-01-14	87.128
918	63	2026-01-15	91.280
919	63	2026-01-16	101.270
920	63	2026-01-17	108.881
921	63	2026-01-18	114.208
922	63	2026-01-19	114.726
923	63	2026-01-20	116.500
924	63	2026-01-21	118.498
925	63	2026-01-22	121.522
926	63	2026-01-23	129.651
927	63	2026-01-24	133.537
928	63	2026-01-25	139.519
929	63	2026-01-26	145.633
930	63	2026-01-27	153.814
931	63	2026-01-28	156.613
932	63	2026-01-29	158.552
933	63	2026-01-30	162.303
934	63	2026-01-31	164.991
994	64	2026-01-01	6.209
995	64	2026-01-02	12.500
996	64	2026-01-03	17.870
997	64	2026-01-04	18.565
998	64	2026-01-05	28.154
999	64	2026-01-06	34.108
1000	64	2026-01-07	35.480
1001	64	2026-01-08	35.869
1002	64	2026-01-09	36.588
1003	64	2026-01-10	39.796
1004	64	2026-01-11	47.061
1005	64	2026-01-12	47.837
1006	64	2026-01-13	51.924
1007	64	2026-01-14	52.419
1008	64	2026-01-15	54.996
1009	64	2026-01-16	55.736
1010	64	2026-01-17	62.823
1011	64	2026-01-18	67.265
1012	64	2026-01-19	69.923
1013	64	2026-01-20	72.529
1014	64	2026-01-21	79.750
1015	64	2026-01-22	80.101
1016	64	2026-01-23	89.572
1017	64	2026-01-24	90.120
1018	64	2026-01-25	94.970
1019	64	2026-01-26	99.862
1020	64	2026-01-27	103.510
1021	64	2026-01-28	113.166
1022	64	2026-01-29	120.551
1023	64	2026-01-30	122.575
1024	64	2026-01-31	131.160
1084	65	2026-01-01	5.678
1085	65	2026-01-02	11.877
1086	65	2026-01-03	17.351
1087	65	2026-01-04	22.789
1088	65	2026-01-05	29.281
1089	65	2026-01-06	34.671
1090	65	2026-01-07	36.433
1091	65	2026-01-08	41.442
1092	65	2026-01-09	42.263
1093	65	2026-01-10	48.653
1094	65	2026-01-11	55.303
1095	65	2026-01-12	61.126
1096	65	2026-01-13	66.931
1097	65	2026-01-14	74.694
1098	65	2026-01-15	82.330
1099	65	2026-01-16	88.562
1100	65	2026-01-17	91.777
1101	65	2026-01-18	99.705
1102	65	2026-01-19	104.982
1103	65	2026-01-20	106.034
1104	65	2026-01-21	115.744
1105	65	2026-01-22	121.549
1106	65	2026-01-23	125.965
1107	65	2026-01-24	134.847
1108	65	2026-01-25	142.460
1109	65	2026-01-26	143.523
1110	65	2026-01-27	150.983
1111	65	2026-01-28	157.612
1112	65	2026-01-29	166.561
1113	65	2026-01-30	169.322
1114	65	2026-01-31	172.730
1174	66	2026-01-01	2.087
1175	66	2026-01-02	5.376
1176	66	2026-01-03	14.599
1177	66	2026-01-04	20.353
1178	66	2026-01-05	30.293
1179	66	2026-01-06	36.237
1180	66	2026-01-07	37.194
1181	66	2026-01-08	39.561
1182	66	2026-01-09	41.974
1183	66	2026-01-10	47.281
1184	66	2026-01-11	52.565
1185	66	2026-01-12	59.547
1186	66	2026-01-13	61.195
1187	66	2026-01-14	62.730
1188	66	2026-01-15	68.171
1189	66	2026-01-16	75.829
1190	66	2026-01-17	76.094
1191	66	2026-01-18	80.520
1192	66	2026-01-19	83.491
1193	66	2026-01-20	91.216
1194	66	2026-01-21	98.648
1195	66	2026-01-22	100.633
1196	66	2026-01-23	101.270
1197	66	2026-01-24	106.945
1198	66	2026-01-25	116.006
1199	66	2026-01-26	118.374
1200	66	2026-01-27	119.154
1201	66	2026-01-28	121.061
1202	66	2026-01-29	129.596
1203	66	2026-01-30	137.029
1204	66	2026-01-31	144.956
1264	67	2026-01-01	3.125
1265	67	2026-01-02	4.287
1266	67	2026-01-03	10.617
1267	67	2026-01-04	15.039
1268	67	2026-01-05	20.603
1269	67	2026-01-06	21.875
1270	67	2026-01-07	24.254
1271	67	2026-01-08	29.356
1272	67	2026-01-09	35.730
1273	67	2026-01-10	43.574
1274	67	2026-01-11	48.738
1275	67	2026-01-12	57.237
1276	67	2026-01-13	59.119
1277	67	2026-01-14	62.213
1278	67	2026-01-15	66.222
1279	67	2026-01-16	68.641
1280	67	2026-01-17	76.174
1281	67	2026-01-18	81.277
1282	67	2026-01-19	83.312
1283	67	2026-01-20	92.003
1284	67	2026-01-21	97.319
1285	67	2026-01-22	106.234
1286	67	2026-01-23	111.940
1287	67	2026-01-24	114.657
1288	67	2026-01-25	120.454
1289	67	2026-01-26	130.106
1290	67	2026-01-27	132.831
1291	67	2026-01-28	135.899
1292	67	2026-01-29	144.883
1293	67	2026-01-30	150.690
1294	67	2026-01-31	152.933
1354	68	2026-01-01	1.026
1355	68	2026-01-02	3.818
1356	68	2026-01-03	13.198
1357	68	2026-01-04	19.217
1358	68	2026-01-05	27.878
1359	68	2026-01-06	35.386
1360	68	2026-01-07	45.015
1361	68	2026-01-08	49.819
1362	68	2026-01-09	58.768
1363	68	2026-01-10	60.825
1364	68	2026-01-11	68.759
1365	68	2026-01-12	75.858
1366	68	2026-01-13	84.393
1367	68	2026-01-14	93.557
1368	68	2026-01-15	102.880
1369	68	2026-01-16	103.971
1370	68	2026-01-17	113.639
1371	68	2026-01-18	116.530
1372	68	2026-01-19	125.817
1373	68	2026-01-20	131.671
1374	68	2026-01-21	132.561
1375	68	2026-01-22	134.075
1376	68	2026-01-23	141.571
1377	68	2026-01-24	145.383
1378	68	2026-01-25	148.337
1379	68	2026-01-26	149.100
1380	68	2026-01-27	153.047
1381	68	2026-01-28	153.566
1382	68	2026-01-29	162.758
1383	68	2026-01-30	172.046
1384	68	2026-01-31	172.385
\.


--
-- TOC entry 5312 (class 0 OID 17321)
-- Dependencies: 231
-- Data for Name: fct_device_readings_2026_02; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_02 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
35	53	2026-02-01	151.113
36	53	2026-02-02	156.386
37	53	2026-02-03	165.999
38	53	2026-02-04	173.641
39	53	2026-02-05	182.434
40	53	2026-02-06	183.262
41	53	2026-02-07	184.795
42	53	2026-02-08	192.868
43	53	2026-02-09	194.484
44	53	2026-02-10	195.486
45	53	2026-02-11	195.764
46	53	2026-02-12	204.951
47	53	2026-02-13	210.125
48	53	2026-02-14	216.789
49	53	2026-02-15	225.852
50	53	2026-02-16	229.816
51	53	2026-02-17	237.175
52	53	2026-02-18	246.904
53	53	2026-02-19	254.611
54	53	2026-02-20	255.837
55	53	2026-02-21	258.027
56	53	2026-02-22	262.756
57	53	2026-02-23	270.133
58	53	2026-02-24	274.770
59	53	2026-02-25	282.999
60	53	2026-02-26	289.234
61	53	2026-02-27	290.738
62	53	2026-02-28	293.474
125	54	2026-02-01	159.629
126	54	2026-02-02	167.116
127	54	2026-02-03	167.385
128	54	2026-02-04	169.786
129	54	2026-02-05	175.746
130	54	2026-02-06	179.313
131	54	2026-02-07	184.276
132	54	2026-02-08	192.845
133	54	2026-02-09	201.789
134	54	2026-02-10	211.438
135	54	2026-02-11	220.236
136	54	2026-02-12	224.043
137	54	2026-02-13	226.490
138	54	2026-02-14	230.192
139	54	2026-02-15	232.864
140	54	2026-02-16	240.266
141	54	2026-02-17	248.985
142	54	2026-02-18	251.651
143	54	2026-02-19	253.114
144	54	2026-02-20	258.300
145	54	2026-02-21	267.954
146	54	2026-02-22	269.817
147	54	2026-02-23	273.866
148	54	2026-02-24	282.875
149	54	2026-02-25	285.857
150	54	2026-02-26	289.831
151	54	2026-02-27	299.380
152	54	2026-02-28	305.216
215	55	2026-02-01	152.683
216	55	2026-02-02	155.710
217	55	2026-02-03	157.564
218	55	2026-02-04	160.945
219	55	2026-02-05	166.220
220	55	2026-02-06	170.603
221	55	2026-02-07	172.296
222	55	2026-02-08	181.274
223	55	2026-02-09	184.315
224	55	2026-02-10	185.154
225	55	2026-02-11	190.168
226	55	2026-02-12	194.052
227	55	2026-02-13	199.523
228	55	2026-02-14	207.773
229	55	2026-02-15	208.711
230	55	2026-02-16	213.938
231	55	2026-02-17	214.454
232	55	2026-02-18	222.864
233	55	2026-02-19	230.365
234	55	2026-02-20	233.487
235	55	2026-02-21	233.948
236	55	2026-02-22	242.021
237	55	2026-02-23	250.155
238	55	2026-02-24	258.302
239	55	2026-02-25	266.416
240	55	2026-02-26	268.296
241	55	2026-02-27	277.153
242	55	2026-02-28	285.115
305	56	2026-02-01	172.666
306	56	2026-02-02	179.014
307	56	2026-02-03	185.510
308	56	2026-02-04	191.645
309	56	2026-02-05	197.514
310	56	2026-02-06	202.089
311	56	2026-02-07	207.344
312	56	2026-02-08	217.168
313	56	2026-02-09	219.343
314	56	2026-02-10	220.613
315	56	2026-02-11	224.521
316	56	2026-02-12	226.954
317	56	2026-02-13	231.589
318	56	2026-02-14	233.263
319	56	2026-02-15	237.169
320	56	2026-02-16	246.501
321	56	2026-02-17	249.939
322	56	2026-02-18	255.661
323	56	2026-02-19	258.168
324	56	2026-02-20	262.603
325	56	2026-02-21	267.946
326	56	2026-02-22	272.082
327	56	2026-02-23	281.731
328	56	2026-02-24	287.300
329	56	2026-02-25	288.798
330	56	2026-02-26	289.078
331	56	2026-02-27	295.550
332	56	2026-02-28	298.887
395	57	2026-02-01	205.075
396	57	2026-02-02	213.742
397	57	2026-02-03	216.069
398	57	2026-02-04	221.588
399	57	2026-02-05	221.873
400	57	2026-02-06	227.620
401	57	2026-02-07	233.893
402	57	2026-02-08	234.393
403	57	2026-02-09	242.333
404	57	2026-02-10	250.344
405	57	2026-02-11	258.975
406	57	2026-02-12	263.312
407	57	2026-02-13	265.167
408	57	2026-02-14	274.349
409	57	2026-02-15	279.143
410	57	2026-02-16	289.028
411	57	2026-02-17	289.834
412	57	2026-02-18	295.900
413	57	2026-02-19	301.121
414	57	2026-02-20	310.337
415	57	2026-02-21	313.509
416	57	2026-02-22	316.794
417	57	2026-02-23	321.392
418	57	2026-02-24	326.646
419	57	2026-02-25	329.217
420	57	2026-02-26	335.074
421	57	2026-02-27	336.951
422	57	2026-02-28	345.138
485	58	2026-02-01	186.495
486	58	2026-02-02	189.134
487	58	2026-02-03	190.099
488	58	2026-02-04	198.407
489	58	2026-02-05	199.677
490	58	2026-02-06	201.159
491	58	2026-02-07	207.428
492	58	2026-02-08	212.926
493	58	2026-02-09	221.391
494	58	2026-02-10	221.682
495	58	2026-02-11	222.182
496	58	2026-02-12	224.245
497	58	2026-02-13	233.766
498	58	2026-02-14	239.409
499	58	2026-02-15	247.631
500	58	2026-02-16	250.035
501	58	2026-02-17	257.162
502	58	2026-02-18	257.537
503	58	2026-02-19	260.043
504	58	2026-02-20	267.584
505	58	2026-02-21	276.821
506	58	2026-02-22	284.608
507	58	2026-02-23	287.773
508	58	2026-02-24	290.738
509	58	2026-02-25	299.159
510	58	2026-02-26	305.690
511	58	2026-02-27	305.953
512	58	2026-02-28	309.508
575	59	2026-02-01	194.081
576	59	2026-02-02	202.176
577	59	2026-02-03	202.760
578	59	2026-02-04	209.228
579	59	2026-02-05	215.221
580	59	2026-02-06	218.245
581	59	2026-02-07	221.471
582	59	2026-02-08	221.614
583	59	2026-02-09	224.427
584	59	2026-02-10	232.136
585	59	2026-02-11	237.023
586	59	2026-02-12	237.863
587	59	2026-02-13	244.522
588	59	2026-02-14	248.146
589	59	2026-02-15	256.748
590	59	2026-02-16	264.311
591	59	2026-02-17	273.547
592	59	2026-02-18	277.042
593	59	2026-02-19	286.657
594	59	2026-02-20	292.051
595	59	2026-02-21	295.982
596	59	2026-02-22	300.196
597	59	2026-02-23	309.473
598	59	2026-02-24	316.965
599	59	2026-02-25	321.310
600	59	2026-02-26	329.505
601	59	2026-02-27	332.595
602	59	2026-02-28	336.693
665	60	2026-02-01	154.440
666	60	2026-02-02	160.389
667	60	2026-02-03	170.343
668	60	2026-02-04	176.916
669	60	2026-02-05	181.525
670	60	2026-02-06	185.335
671	60	2026-02-07	195.085
672	60	2026-02-08	204.800
673	60	2026-02-09	214.231
674	60	2026-02-10	214.907
675	60	2026-02-11	217.243
676	60	2026-02-12	219.805
677	60	2026-02-13	228.872
678	60	2026-02-14	233.680
679	60	2026-02-15	241.578
680	60	2026-02-16	249.216
681	60	2026-02-17	254.330
682	60	2026-02-18	264.200
683	60	2026-02-19	273.012
684	60	2026-02-20	275.837
685	60	2026-02-21	280.748
686	60	2026-02-22	289.241
687	60	2026-02-23	294.912
688	60	2026-02-24	297.747
689	60	2026-02-25	300.586
690	60	2026-02-26	304.282
691	60	2026-02-27	307.275
692	60	2026-02-28	307.440
755	61	2026-02-01	174.915
756	61	2026-02-02	182.911
757	61	2026-02-03	186.128
758	61	2026-02-04	187.595
759	61	2026-02-05	196.268
760	61	2026-02-06	204.135
761	61	2026-02-07	208.672
762	61	2026-02-08	211.996
763	61	2026-02-09	215.032
764	61	2026-02-10	222.893
765	61	2026-02-11	229.421
766	61	2026-02-12	233.514
767	61	2026-02-13	240.308
768	61	2026-02-14	246.223
769	61	2026-02-15	254.215
770	61	2026-02-16	264.155
771	61	2026-02-17	271.759
772	61	2026-02-18	276.194
773	61	2026-02-19	279.233
774	61	2026-02-20	282.072
775	61	2026-02-21	289.894
776	61	2026-02-22	291.639
777	61	2026-02-23	292.066
778	61	2026-02-24	299.838
779	61	2026-02-25	301.974
780	61	2026-02-26	305.316
781	61	2026-02-27	309.898
782	61	2026-02-28	313.501
845	62	2026-02-01	168.544
846	62	2026-02-02	178.235
847	62	2026-02-03	179.380
848	62	2026-02-04	181.502
849	62	2026-02-05	185.934
850	62	2026-02-06	187.732
851	62	2026-02-07	195.671
852	62	2026-02-08	203.782
853	62	2026-02-09	206.273
854	62	2026-02-10	209.097
855	62	2026-02-11	217.369
856	62	2026-02-12	223.913
857	62	2026-02-13	230.301
858	62	2026-02-14	235.162
859	62	2026-02-15	240.817
860	62	2026-02-16	248.385
861	62	2026-02-17	252.498
862	62	2026-02-18	257.198
863	62	2026-02-19	265.508
864	62	2026-02-20	267.117
865	62	2026-02-21	268.953
866	62	2026-02-22	269.272
867	62	2026-02-23	270.239
868	62	2026-02-24	273.712
869	62	2026-02-25	279.933
870	62	2026-02-26	284.789
871	62	2026-02-27	287.614
872	62	2026-02-28	294.488
935	63	2026-02-01	166.536
936	63	2026-02-02	169.654
937	63	2026-02-03	170.817
938	63	2026-02-04	180.203
939	63	2026-02-05	186.801
940	63	2026-02-06	194.387
941	63	2026-02-07	194.557
942	63	2026-02-08	201.518
943	63	2026-02-09	211.093
944	63	2026-02-10	219.319
945	63	2026-02-11	224.207
946	63	2026-02-12	230.064
947	63	2026-02-13	238.515
948	63	2026-02-14	244.634
949	63	2026-02-15	247.803
950	63	2026-02-16	251.023
951	63	2026-02-17	255.567
952	63	2026-02-18	256.411
953	63	2026-02-19	262.758
954	63	2026-02-20	269.694
955	63	2026-02-21	279.571
956	63	2026-02-22	284.123
957	63	2026-02-23	286.475
958	63	2026-02-24	291.936
959	63	2026-02-25	297.685
960	63	2026-02-26	302.670
961	63	2026-02-27	308.575
962	63	2026-02-28	315.434
1025	64	2026-02-01	132.854
1026	64	2026-02-02	140.386
1027	64	2026-02-03	143.283
1028	64	2026-02-04	150.904
1029	64	2026-02-05	153.320
1030	64	2026-02-06	157.574
1031	64	2026-02-07	162.579
1032	64	2026-02-08	165.207
1033	64	2026-02-09	170.511
1034	64	2026-02-10	175.121
1035	64	2026-02-11	178.543
1036	64	2026-02-12	181.668
1037	64	2026-02-13	190.203
1038	64	2026-02-14	199.509
1039	64	2026-02-15	200.849
1040	64	2026-02-16	204.670
1041	64	2026-02-17	208.232
1042	64	2026-02-18	208.835
1043	64	2026-02-19	216.727
1044	64	2026-02-20	223.054
1045	64	2026-02-21	231.157
1046	64	2026-02-22	231.400
1047	64	2026-02-23	234.888
1048	64	2026-02-24	238.565
1049	64	2026-02-25	248.194
1050	64	2026-02-26	253.850
1051	64	2026-02-27	260.613
1052	64	2026-02-28	270.064
1115	65	2026-02-01	181.384
1116	65	2026-02-02	186.350
1117	65	2026-02-03	192.520
1118	65	2026-02-04	196.411
1119	65	2026-02-05	198.826
1120	65	2026-02-06	201.039
1121	65	2026-02-07	209.967
1122	65	2026-02-08	216.570
1123	65	2026-02-09	216.700
1124	65	2026-02-10	226.318
1125	65	2026-02-11	232.679
1126	65	2026-02-12	240.210
1127	65	2026-02-13	243.217
1128	65	2026-02-14	246.940
1129	65	2026-02-15	256.427
1130	65	2026-02-16	256.905
1131	65	2026-02-17	265.668
1132	65	2026-02-18	269.174
1133	65	2026-02-19	269.931
1134	65	2026-02-20	278.981
1135	65	2026-02-21	283.020
1136	65	2026-02-22	285.757
1137	65	2026-02-23	287.762
1138	65	2026-02-24	294.586
1139	65	2026-02-25	301.600
1140	65	2026-02-26	309.328
1141	65	2026-02-27	319.093
1142	65	2026-02-28	319.847
1205	66	2026-02-01	147.410
1206	66	2026-02-02	149.849
1207	66	2026-02-03	159.536
1208	66	2026-02-04	167.117
1209	66	2026-02-05	172.298
1210	66	2026-02-06	176.046
1211	66	2026-02-07	184.596
1212	66	2026-02-08	192.232
1213	66	2026-02-09	192.625
1214	66	2026-02-10	202.001
1215	66	2026-02-11	203.052
1216	66	2026-02-12	208.390
1217	66	2026-02-13	209.505
1218	66	2026-02-14	213.967
1219	66	2026-02-15	221.036
1220	66	2026-02-16	226.425
1221	66	2026-02-17	230.673
1222	66	2026-02-18	237.970
1223	66	2026-02-19	244.997
1224	66	2026-02-20	250.932
1225	66	2026-02-21	256.400
1226	66	2026-02-22	260.390
1227	66	2026-02-23	260.513
1228	66	2026-02-24	266.606
1229	66	2026-02-25	275.057
1230	66	2026-02-26	284.054
1231	66	2026-02-27	288.621
1232	66	2026-02-28	296.193
1295	67	2026-02-01	156.405
1296	67	2026-02-02	159.951
1297	67	2026-02-03	163.568
1298	67	2026-02-04	168.910
1299	67	2026-02-05	172.104
1300	67	2026-02-06	174.912
1301	67	2026-02-07	182.868
1302	67	2026-02-08	191.601
1303	67	2026-02-09	196.286
1304	67	2026-02-10	205.759
1305	67	2026-02-11	211.000
1306	67	2026-02-12	220.464
1307	67	2026-02-13	221.119
1308	67	2026-02-14	226.022
1309	67	2026-02-15	226.449
1310	67	2026-02-16	226.564
1311	67	2026-02-17	229.383
1312	67	2026-02-18	237.960
1313	67	2026-02-19	247.418
1314	67	2026-02-20	255.975
1315	67	2026-02-21	261.609
1316	67	2026-02-22	271.162
1317	67	2026-02-23	279.237
1318	67	2026-02-24	283.695
1319	67	2026-02-25	283.951
1320	67	2026-02-26	289.191
1321	67	2026-02-27	290.409
1322	67	2026-02-28	297.259
1385	68	2026-02-01	177.033
1386	68	2026-02-02	185.304
1387	68	2026-02-03	187.746
1388	68	2026-02-04	190.109
1389	68	2026-02-05	195.553
1390	68	2026-02-06	200.431
1391	68	2026-02-07	207.607
1392	68	2026-02-08	214.208
1393	68	2026-02-09	222.066
1394	68	2026-02-10	225.428
1395	68	2026-02-11	226.975
1396	68	2026-02-12	231.152
1397	68	2026-02-13	234.224
1398	68	2026-02-14	239.237
1399	68	2026-02-15	244.988
1400	68	2026-02-16	248.199
1401	68	2026-02-17	253.871
1402	68	2026-02-18	263.424
1403	68	2026-02-19	263.743
1404	68	2026-02-20	266.330
1405	68	2026-02-21	269.855
1406	68	2026-02-22	274.595
1407	68	2026-02-23	279.918
1408	68	2026-02-24	284.977
1409	68	2026-02-25	293.682
1410	68	2026-02-26	296.751
1411	68	2026-02-27	301.145
1412	68	2026-02-28	309.175
\.


--
-- TOC entry 5313 (class 0 OID 17333)
-- Dependencies: 232
-- Data for Name: fct_device_readings_2026_03; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_03 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
63	53	2026-03-01	302.313
64	53	2026-03-02	309.598
65	53	2026-03-03	315.241
66	53	2026-03-04	324.147
67	53	2026-03-05	326.605
68	53	2026-03-06	331.705
69	53	2026-03-07	336.392
70	53	2026-03-08	343.214
71	53	2026-03-09	352.452
72	53	2026-03-10	359.267
73	53	2026-03-11	365.043
74	53	2026-03-12	367.878
75	53	2026-03-13	370.327
76	53	2026-03-14	378.059
77	53	2026-03-15	379.856
78	53	2026-03-16	386.520
79	53	2026-03-17	396.398
80	53	2026-03-18	402.050
81	53	2026-03-19	409.230
82	53	2026-03-20	412.607
83	53	2026-03-21	413.773
84	53	2026-03-22	421.101
85	53	2026-03-23	421.559
86	53	2026-03-24	423.975
87	53	2026-03-25	429.037
88	53	2026-03-26	429.690
89	53	2026-03-27	437.618
90	53	2026-03-28	446.409
91	53	2026-03-29	452.680
92	53	2026-03-30	453.474
93	53	2026-03-31	455.483
153	54	2026-03-01	305.929
154	54	2026-03-02	312.244
155	54	2026-03-03	318.113
156	54	2026-03-04	327.018
157	54	2026-03-05	336.893
158	54	2026-03-06	342.766
159	54	2026-03-07	346.513
160	54	2026-03-08	349.006
161	54	2026-03-09	358.004
162	54	2026-03-10	365.139
163	54	2026-03-11	367.036
164	54	2026-03-12	370.794
165	54	2026-03-13	374.164
166	54	2026-03-14	382.915
167	54	2026-03-15	388.394
168	54	2026-03-16	394.414
169	54	2026-03-17	403.285
170	54	2026-03-18	404.060
171	54	2026-03-19	410.493
172	54	2026-03-20	420.006
173	54	2026-03-21	425.706
174	54	2026-03-22	427.443
175	54	2026-03-23	434.175
176	54	2026-03-24	435.219
177	54	2026-03-25	436.296
178	54	2026-03-26	437.622
179	54	2026-03-27	440.293
180	54	2026-03-28	444.807
181	54	2026-03-29	452.206
182	54	2026-03-30	457.865
183	54	2026-03-31	466.266
243	55	2026-03-01	287.241
244	55	2026-03-02	291.298
245	55	2026-03-03	297.703
246	55	2026-03-04	298.520
247	55	2026-03-05	302.748
248	55	2026-03-06	303.878
249	55	2026-03-07	308.244
250	55	2026-03-08	309.745
251	55	2026-03-09	317.789
252	55	2026-03-10	326.552
253	55	2026-03-11	329.715
254	55	2026-03-12	338.812
255	55	2026-03-13	346.082
256	55	2026-03-14	353.729
257	55	2026-03-15	358.280
258	55	2026-03-16	366.530
259	55	2026-03-17	367.358
260	55	2026-03-18	373.637
261	55	2026-03-19	383.562
262	55	2026-03-20	385.662
263	55	2026-03-21	393.305
264	55	2026-03-22	401.195
265	55	2026-03-23	407.412
266	55	2026-03-24	411.153
267	55	2026-03-25	413.128
268	55	2026-03-26	418.394
269	55	2026-03-27	419.109
270	55	2026-03-28	423.853
271	55	2026-03-29	428.022
272	55	2026-03-30	437.646
273	55	2026-03-31	439.912
333	56	2026-03-01	306.678
334	56	2026-03-02	309.743
335	56	2026-03-03	310.663
336	56	2026-03-04	317.673
337	56	2026-03-05	318.090
338	56	2026-03-06	323.592
339	56	2026-03-07	332.156
340	56	2026-03-08	335.819
341	56	2026-03-09	341.925
342	56	2026-03-10	342.670
343	56	2026-03-11	346.368
344	56	2026-03-12	352.411
345	56	2026-03-13	359.335
346	56	2026-03-14	369.313
347	56	2026-03-15	373.088
348	56	2026-03-16	377.218
349	56	2026-03-17	378.112
350	56	2026-03-18	385.994
351	56	2026-03-19	391.957
352	56	2026-03-20	399.704
353	56	2026-03-21	407.020
354	56	2026-03-22	411.311
355	56	2026-03-23	418.011
356	56	2026-03-24	422.174
357	56	2026-03-25	425.895
358	56	2026-03-26	431.777
359	56	2026-03-27	436.606
360	56	2026-03-28	441.704
361	56	2026-03-29	443.708
362	56	2026-03-30	445.957
363	56	2026-03-31	450.736
423	57	2026-03-01	352.346
424	57	2026-03-02	356.691
425	57	2026-03-03	358.795
426	57	2026-03-04	360.672
427	57	2026-03-05	360.883
428	57	2026-03-06	366.506
429	57	2026-03-07	373.088
430	57	2026-03-08	376.175
431	57	2026-03-09	377.770
432	57	2026-03-10	386.037
433	57	2026-03-11	386.910
434	57	2026-03-12	394.566
435	57	2026-03-13	396.181
436	57	2026-03-14	399.182
437	57	2026-03-15	402.732
438	57	2026-03-16	410.097
439	57	2026-03-17	418.181
440	57	2026-03-18	419.500
441	57	2026-03-19	424.459
442	57	2026-03-20	425.161
443	57	2026-03-21	432.305
444	57	2026-03-22	438.329
445	57	2026-03-23	440.333
446	57	2026-03-24	449.288
447	57	2026-03-25	458.758
448	57	2026-03-26	461.997
449	57	2026-03-27	470.878
450	57	2026-03-28	474.907
451	57	2026-03-29	481.407
452	57	2026-03-30	484.549
453	57	2026-03-31	490.677
513	58	2026-03-01	313.850
514	58	2026-03-02	322.512
515	58	2026-03-03	330.991
516	58	2026-03-04	339.900
517	58	2026-03-05	343.502
518	58	2026-03-06	350.175
519	58	2026-03-07	353.250
520	58	2026-03-08	353.938
521	58	2026-03-09	356.307
522	58	2026-03-10	358.124
523	58	2026-03-11	359.598
524	58	2026-03-12	363.614
525	58	2026-03-13	373.010
526	58	2026-03-14	374.399
527	58	2026-03-15	380.634
528	58	2026-03-16	384.958
529	58	2026-03-17	387.382
530	58	2026-03-18	394.689
531	58	2026-03-19	403.452
532	58	2026-03-20	408.312
533	58	2026-03-21	417.652
534	58	2026-03-22	425.247
535	58	2026-03-23	427.967
536	58	2026-03-24	428.132
537	58	2026-03-25	428.986
538	58	2026-03-26	435.812
539	58	2026-03-27	442.520
540	58	2026-03-28	450.056
541	58	2026-03-29	459.608
542	58	2026-03-30	462.765
543	58	2026-03-31	470.156
603	59	2026-03-01	341.198
604	59	2026-03-02	348.898
605	59	2026-03-03	357.921
606	59	2026-03-04	367.588
607	59	2026-03-05	371.127
608	59	2026-03-06	380.158
609	59	2026-03-07	386.335
610	59	2026-03-08	392.176
611	59	2026-03-09	397.264
612	59	2026-03-10	398.151
613	59	2026-03-11	400.454
614	59	2026-03-12	408.586
615	59	2026-03-13	417.765
616	59	2026-03-14	420.690
617	59	2026-03-15	428.152
618	59	2026-03-16	429.833
619	59	2026-03-17	439.504
620	59	2026-03-18	440.068
621	59	2026-03-19	441.855
622	59	2026-03-20	444.354
623	59	2026-03-21	453.559
624	59	2026-03-22	454.702
625	59	2026-03-23	455.619
626	59	2026-03-24	463.772
627	59	2026-03-25	470.210
628	59	2026-03-26	475.943
629	59	2026-03-27	482.874
630	59	2026-03-28	488.520
631	59	2026-03-29	489.684
632	59	2026-03-30	492.991
633	59	2026-03-31	501.527
693	60	2026-03-01	310.628
694	60	2026-03-02	312.371
695	60	2026-03-03	314.014
696	60	2026-03-04	318.725
697	60	2026-03-05	324.654
698	60	2026-03-06	333.423
699	60	2026-03-07	336.080
700	60	2026-03-08	344.651
701	60	2026-03-09	353.819
702	60	2026-03-10	361.204
703	60	2026-03-11	363.763
704	60	2026-03-12	369.239
705	60	2026-03-13	377.761
706	60	2026-03-14	381.281
707	60	2026-03-15	384.606
708	60	2026-03-16	390.746
709	60	2026-03-17	393.491
710	60	2026-03-18	400.585
711	60	2026-03-19	406.732
712	60	2026-03-20	412.970
713	60	2026-03-21	419.985
714	60	2026-03-22	429.003
715	60	2026-03-23	438.947
716	60	2026-03-24	440.071
717	60	2026-03-25	443.363
718	60	2026-03-26	445.769
719	60	2026-03-27	447.254
720	60	2026-03-28	448.692
721	60	2026-03-29	452.672
722	60	2026-03-30	453.027
723	60	2026-03-31	458.769
783	61	2026-03-01	314.022
784	61	2026-03-02	314.252
785	61	2026-03-03	320.642
786	61	2026-03-04	329.571
787	61	2026-03-05	338.249
788	61	2026-03-06	339.004
789	61	2026-03-07	346.769
790	61	2026-03-08	356.002
791	61	2026-03-09	356.660
792	61	2026-03-10	366.402
793	61	2026-03-11	369.173
794	61	2026-03-12	374.766
795	61	2026-03-13	383.881
796	61	2026-03-14	388.147
797	61	2026-03-15	388.728
798	61	2026-03-16	395.309
799	61	2026-03-17	400.503
800	61	2026-03-18	404.898
801	61	2026-03-19	412.617
802	61	2026-03-20	418.826
803	61	2026-03-21	420.372
804	61	2026-03-22	426.934
805	61	2026-03-23	428.752
806	61	2026-03-24	433.101
807	61	2026-03-25	437.914
808	61	2026-03-26	440.109
809	61	2026-03-27	442.268
810	61	2026-03-28	451.390
811	61	2026-03-29	452.089
812	61	2026-03-30	453.724
813	61	2026-03-31	462.592
873	62	2026-03-01	297.219
874	62	2026-03-02	297.347
875	62	2026-03-03	301.195
876	62	2026-03-04	310.592
877	62	2026-03-05	319.501
878	62	2026-03-06	327.147
879	62	2026-03-07	327.737
880	62	2026-03-08	333.943
881	62	2026-03-09	341.469
882	62	2026-03-10	347.946
883	62	2026-03-11	350.487
884	62	2026-03-12	358.067
885	62	2026-03-13	364.871
886	62	2026-03-14	365.186
887	62	2026-03-15	370.974
888	62	2026-03-16	376.144
889	62	2026-03-17	377.859
890	62	2026-03-18	379.314
891	62	2026-03-19	387.208
892	62	2026-03-20	388.477
893	62	2026-03-21	391.560
894	62	2026-03-22	400.701
895	62	2026-03-23	402.440
896	62	2026-03-24	410.024
897	62	2026-03-25	419.586
898	62	2026-03-26	424.119
899	62	2026-03-27	426.133
900	62	2026-03-28	429.489
901	62	2026-03-29	437.887
902	62	2026-03-30	445.976
903	62	2026-03-31	451.068
963	63	2026-03-01	318.663
964	63	2026-03-02	323.540
965	63	2026-03-03	330.913
966	63	2026-03-04	333.009
967	63	2026-03-05	338.740
968	63	2026-03-06	343.351
969	63	2026-03-07	350.830
970	63	2026-03-08	356.450
971	63	2026-03-09	357.238
972	63	2026-03-10	366.235
973	63	2026-03-11	371.903
974	63	2026-03-12	377.032
975	63	2026-03-13	383.034
976	63	2026-03-14	392.834
977	63	2026-03-15	398.518
978	63	2026-03-16	404.834
979	63	2026-03-17	414.829
980	63	2026-03-18	421.724
981	63	2026-03-19	427.285
982	63	2026-03-20	434.331
983	63	2026-03-21	434.763
984	63	2026-03-22	437.218
985	63	2026-03-23	442.677
986	63	2026-03-24	443.393
987	63	2026-03-25	443.517
988	63	2026-03-26	453.035
989	63	2026-03-27	461.970
990	63	2026-03-28	468.314
991	63	2026-03-29	473.082
992	63	2026-03-30	480.906
993	63	2026-03-31	483.774
1053	64	2026-03-01	279.989
1054	64	2026-03-02	284.669
1055	64	2026-03-03	288.012
1056	64	2026-03-04	289.380
1057	64	2026-03-05	298.000
1058	64	2026-03-06	298.356
1059	64	2026-03-07	299.869
1060	64	2026-03-08	304.119
1061	64	2026-03-09	312.906
1062	64	2026-03-10	319.506
1063	64	2026-03-11	320.619
1064	64	2026-03-12	330.003
1065	64	2026-03-13	339.525
1066	64	2026-03-14	345.455
1067	64	2026-03-15	352.680
1068	64	2026-03-16	352.795
1069	64	2026-03-17	353.040
1070	64	2026-03-18	361.206
1071	64	2026-03-19	363.455
1072	64	2026-03-20	372.124
1073	64	2026-03-21	380.224
1074	64	2026-03-22	386.910
1075	64	2026-03-23	392.405
1076	64	2026-03-24	396.956
1077	64	2026-03-25	397.304
1078	64	2026-03-26	403.197
1079	64	2026-03-27	407.922
1080	64	2026-03-28	409.279
1081	64	2026-03-29	410.233
1082	64	2026-03-30	413.710
1083	64	2026-03-31	416.662
1143	65	2026-03-01	322.194
1144	65	2026-03-02	325.970
1145	65	2026-03-03	334.514
1146	65	2026-03-04	337.547
1147	65	2026-03-05	347.048
1148	65	2026-03-06	350.155
1149	65	2026-03-07	350.375
1150	65	2026-03-08	355.045
1151	65	2026-03-09	359.640
1152	65	2026-03-10	359.889
1153	65	2026-03-11	360.312
1154	65	2026-03-12	367.380
1155	65	2026-03-13	368.341
1156	65	2026-03-14	368.862
1157	65	2026-03-15	377.289
1158	65	2026-03-16	380.202
1159	65	2026-03-17	389.662
1160	65	2026-03-18	390.678
1161	65	2026-03-19	395.002
1162	65	2026-03-20	398.790
1163	65	2026-03-21	407.971
1164	65	2026-03-22	417.783
1165	65	2026-03-23	420.482
1166	65	2026-03-24	429.501
1167	65	2026-03-25	432.887
1168	65	2026-03-26	441.948
1169	65	2026-03-27	451.468
1170	65	2026-03-28	454.303
1171	65	2026-03-29	455.519
1172	65	2026-03-30	460.679
1173	65	2026-03-31	467.243
1233	66	2026-03-01	296.327
1234	66	2026-03-02	296.889
1235	66	2026-03-03	301.581
1236	66	2026-03-04	306.290
1237	66	2026-03-05	313.667
1238	66	2026-03-06	314.444
1239	66	2026-03-07	319.775
1240	66	2026-03-08	324.310
1241	66	2026-03-09	333.024
1242	66	2026-03-10	339.906
1243	66	2026-03-11	340.551
1244	66	2026-03-12	341.495
1245	66	2026-03-13	342.385
1246	66	2026-03-14	345.484
1247	66	2026-03-15	349.628
1248	66	2026-03-16	352.279
1249	66	2026-03-17	361.626
1250	66	2026-03-18	367.587
1251	66	2026-03-19	375.875
1252	66	2026-03-20	376.002
1253	66	2026-03-21	382.872
1254	66	2026-03-22	389.337
1255	66	2026-03-23	390.168
1256	66	2026-03-24	398.074
1257	66	2026-03-25	402.492
1258	66	2026-03-26	405.808
1259	66	2026-03-27	414.934
1260	66	2026-03-28	421.317
1261	66	2026-03-29	425.049
1262	66	2026-03-30	430.937
1263	66	2026-03-31	439.851
1323	67	2026-03-01	300.162
1324	67	2026-03-02	302.199
1325	67	2026-03-03	309.189
1326	67	2026-03-04	312.268
1327	67	2026-03-05	319.705
1328	67	2026-03-06	322.853
1329	67	2026-03-07	330.482
1330	67	2026-03-08	330.841
1331	67	2026-03-09	339.843
1332	67	2026-03-10	345.745
1333	67	2026-03-11	351.294
1334	67	2026-03-12	360.524
1335	67	2026-03-13	362.722
1336	67	2026-03-14	365.418
1337	67	2026-03-15	369.998
1338	67	2026-03-16	371.584
1339	67	2026-03-17	377.522
1340	67	2026-03-18	386.202
1341	67	2026-03-19	389.703
1342	67	2026-03-20	399.180
1343	67	2026-03-21	404.991
1344	67	2026-03-22	412.019
1345	67	2026-03-23	418.252
1346	67	2026-03-24	425.436
1347	67	2026-03-25	429.477
1348	67	2026-03-26	433.481
1349	67	2026-03-27	440.558
1350	67	2026-03-28	448.288
1351	67	2026-03-29	454.052
1352	67	2026-03-30	463.913
1353	67	2026-03-31	467.432
1413	68	2026-03-01	316.329
1414	68	2026-03-02	324.185
1415	68	2026-03-03	326.733
1416	68	2026-03-04	326.968
1417	68	2026-03-05	335.138
1418	68	2026-03-06	336.188
1419	68	2026-03-07	343.748
1420	68	2026-03-08	347.816
1421	68	2026-03-09	354.242
1422	68	2026-03-10	357.481
1423	68	2026-03-11	363.304
1424	68	2026-03-12	365.716
1425	68	2026-03-13	366.977
1426	68	2026-03-14	373.820
1427	68	2026-03-15	382.846
1428	68	2026-03-16	389.816
1429	68	2026-03-17	392.561
1430	68	2026-03-18	395.524
1431	68	2026-03-19	402.265
1432	68	2026-03-20	409.185
1433	68	2026-03-21	417.179
1434	68	2026-03-22	417.940
1435	68	2026-03-23	425.965
1436	68	2026-03-24	431.260
1437	68	2026-03-25	440.030
1438	68	2026-03-26	444.983
1439	68	2026-03-27	452.932
1440	68	2026-03-28	456.737
1441	68	2026-03-29	457.905
1442	68	2026-03-30	462.591
1443	68	2026-03-31	464.452
2971	55	2026-03-31	6.388
2976	56	2026-03-31	0.530
2981	57	2026-03-31	8.172
2986	58	2026-03-31	8.018
2991	59	2026-03-31	0.771
2996	60	2026-03-31	7.464
3001	61	2026-03-31	8.715
3006	62	2026-03-31	5.454
3011	63	2026-03-31	3.645
3016	64	2026-03-31	1.500
3021	65	2026-03-31	5.158
3026	66	2026-03-31	0.873
3031	67	2026-03-31	8.322
3036	68	2026-03-31	6.930
3041	69	2026-03-31	464.441
3046	70	2026-03-31	469.909
3051	71	2026-03-31	9.408
\.


--
-- TOC entry 5314 (class 0 OID 17347)
-- Dependencies: 233
-- Data for Name: fct_device_readings_2026_04; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_04 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
1446	55	2026-04-01	5.995
1447	55	2026-04-02	7.738
1448	55	2026-04-03	17.268
1449	55	2026-04-04	24.515
1450	55	2026-04-05	30.619
1451	55	2026-04-06	35.291
1452	55	2026-04-07	35.433
1453	55	2026-04-08	44.795
1454	55	2026-04-09	52.358
1455	55	2026-04-10	53.352
1456	55	2026-04-11	62.813
1457	55	2026-04-12	72.791
1458	55	2026-04-13	73.610
1459	55	2026-04-14	78.519
1460	55	2026-04-15	84.677
1461	55	2026-04-16	86.454
1462	55	2026-04-17	92.165
1463	55	2026-04-18	99.296
1464	55	2026-04-19	101.669
1465	55	2026-04-20	105.805
1466	55	2026-04-21	110.019
1467	55	2026-04-22	110.566
1468	55	2026-04-23	111.537
1469	55	2026-04-24	111.904
1470	55	2026-04-25	118.829
1471	55	2026-04-26	122.557
1472	55	2026-04-27	130.341
1473	55	2026-04-28	137.867
1474	55	2026-04-29	142.376
1475	55	2026-04-30	145.838
1536	56	2026-04-01	1.495
1537	56	2026-04-02	4.751
1538	56	2026-04-03	5.187
1539	56	2026-04-04	12.552
1540	56	2026-04-05	16.885
1541	56	2026-04-06	17.579
1542	56	2026-04-07	21.159
1543	56	2026-04-08	22.365
1544	56	2026-04-09	30.009
1545	56	2026-04-10	31.979
1546	56	2026-04-11	37.582
1547	56	2026-04-12	47.473
1548	56	2026-04-13	53.838
1549	56	2026-04-14	60.883
1550	56	2026-04-15	66.996
1551	56	2026-04-16	71.279
1552	56	2026-04-17	76.459
1553	56	2026-04-18	85.728
1554	56	2026-04-19	95.232
1555	56	2026-04-20	101.727
1556	56	2026-04-21	102.523
1557	56	2026-04-22	105.432
1558	56	2026-04-23	106.045
1559	56	2026-04-24	106.331
1560	56	2026-04-25	106.927
1561	56	2026-04-26	110.081
1562	56	2026-04-27	111.886
1563	56	2026-04-28	121.257
1564	56	2026-04-29	128.491
1565	56	2026-04-30	134.862
1626	57	2026-04-01	0.507
1627	57	2026-04-02	2.114
1628	57	2026-04-03	9.863
1629	57	2026-04-04	15.364
1630	57	2026-04-05	24.484
1631	57	2026-04-06	30.541
1632	57	2026-04-07	31.494
1633	57	2026-04-08	33.059
1634	57	2026-04-09	35.540
1635	57	2026-04-10	40.433
1636	57	2026-04-11	48.640
1637	57	2026-04-12	49.419
1638	57	2026-04-13	54.482
1639	57	2026-04-14	58.856
1640	57	2026-04-15	60.053
1641	57	2026-04-16	63.870
1642	57	2026-04-17	66.380
1643	57	2026-04-18	70.957
1644	57	2026-04-19	80.872
1645	57	2026-04-20	83.915
1646	57	2026-04-21	86.752
1647	57	2026-04-22	90.477
1648	57	2026-04-23	93.027
1649	57	2026-04-24	96.152
1650	57	2026-04-25	104.184
1651	57	2026-04-26	108.945
1652	57	2026-04-27	116.472
1653	57	2026-04-28	124.151
1654	57	2026-04-29	131.501
1655	57	2026-04-30	140.750
1716	58	2026-04-01	6.498
1717	58	2026-04-02	15.548
1718	58	2026-04-03	20.531
1719	58	2026-04-04	29.504
1720	58	2026-04-05	31.305
1721	58	2026-04-06	32.847
1722	58	2026-04-07	33.929
1723	58	2026-04-08	34.704
1724	58	2026-04-09	40.236
1725	58	2026-04-10	44.490
1726	58	2026-04-11	48.902
1727	58	2026-04-12	54.809
1728	58	2026-04-13	56.957
1729	58	2026-04-14	62.035
1730	58	2026-04-15	69.464
1731	58	2026-04-16	74.726
1732	58	2026-04-17	77.185
1733	58	2026-04-18	85.114
1734	58	2026-04-19	88.175
1735	58	2026-04-20	93.830
1736	58	2026-04-21	98.695
1737	58	2026-04-22	105.524
1738	58	2026-04-23	110.107
1739	58	2026-04-24	115.226
1740	58	2026-04-25	122.438
1741	58	2026-04-26	130.174
1742	58	2026-04-27	136.895
1743	58	2026-04-28	144.128
1744	58	2026-04-29	151.350
1745	58	2026-04-30	157.920
1806	59	2026-04-01	1.779
1807	59	2026-04-02	5.079
1808	59	2026-04-03	8.248
1809	59	2026-04-04	12.508
1810	59	2026-04-05	12.884
1811	59	2026-04-06	19.967
1812	59	2026-04-07	29.344
1813	59	2026-04-08	29.488
1814	59	2026-04-09	38.338
1815	59	2026-04-10	42.496
1816	59	2026-04-11	51.963
1817	59	2026-04-12	57.894
1818	59	2026-04-13	67.274
1819	59	2026-04-14	73.203
1820	59	2026-04-15	82.385
1821	59	2026-04-16	88.792
1822	59	2026-04-17	96.601
1823	59	2026-04-18	99.238
1824	59	2026-04-19	102.102
1825	59	2026-04-20	105.088
1826	59	2026-04-21	107.422
1827	59	2026-04-22	110.759
1828	59	2026-04-23	120.605
1829	59	2026-04-24	122.887
1830	59	2026-04-25	125.052
1831	59	2026-04-26	134.373
1832	59	2026-04-27	141.778
1833	59	2026-04-28	146.784
1834	59	2026-04-29	148.001
1835	59	2026-04-30	154.389
1896	60	2026-04-01	6.507
1897	60	2026-04-02	11.038
1898	60	2026-04-03	16.766
1899	60	2026-04-04	26.152
1900	60	2026-04-05	33.545
1901	60	2026-04-06	41.707
1902	60	2026-04-07	47.422
1903	60	2026-04-08	54.541
1904	60	2026-04-09	59.541
1905	60	2026-04-10	66.239
1906	60	2026-04-11	68.639
1907	60	2026-04-12	75.287
1908	60	2026-04-13	76.402
1909	60	2026-04-14	81.812
1910	60	2026-04-15	87.584
1911	60	2026-04-16	94.936
1912	60	2026-04-17	97.520
1913	60	2026-04-18	100.143
1914	60	2026-04-19	101.698
1915	60	2026-04-20	108.247
1916	60	2026-04-21	110.029
1917	60	2026-04-22	117.424
1918	60	2026-04-23	125.556
1919	60	2026-04-24	134.397
1920	60	2026-04-25	136.522
1921	60	2026-04-26	139.955
1922	60	2026-04-27	146.412
1923	60	2026-04-28	156.135
1924	60	2026-04-29	164.270
1925	60	2026-04-30	166.372
1986	61	2026-04-01	0.668
1987	61	2026-04-02	5.570
1988	61	2026-04-03	9.971
1989	61	2026-04-04	19.861
1990	61	2026-04-05	20.701
1991	61	2026-04-06	30.420
1992	61	2026-04-07	34.388
1993	61	2026-04-08	43.313
1994	61	2026-04-09	49.673
1995	61	2026-04-10	50.030
1996	61	2026-04-11	56.102
1997	61	2026-04-12	64.201
1998	61	2026-04-13	66.913
1999	61	2026-04-14	73.900
2000	61	2026-04-15	77.446
2001	61	2026-04-16	79.104
2002	61	2026-04-17	79.619
2003	61	2026-04-18	88.814
2004	61	2026-04-19	89.662
2005	61	2026-04-20	96.756
2006	61	2026-04-21	102.829
2007	61	2026-04-22	107.826
2008	61	2026-04-23	117.365
2009	61	2026-04-24	117.979
2010	61	2026-04-25	127.475
2011	61	2026-04-26	135.214
2012	61	2026-04-27	138.752
2013	61	2026-04-28	144.825
2014	61	2026-04-29	145.111
2015	61	2026-04-30	154.287
2076	62	2026-04-01	1.383
2077	62	2026-04-02	2.483
2078	62	2026-04-03	7.723
2079	62	2026-04-04	8.220
2080	62	2026-04-05	9.510
2081	62	2026-04-06	13.833
2082	62	2026-04-07	22.725
2083	62	2026-04-08	32.593
2084	62	2026-04-09	36.956
2085	62	2026-04-10	43.483
2086	62	2026-04-11	48.446
2087	62	2026-04-12	57.094
2088	62	2026-04-13	65.749
2089	62	2026-04-14	74.235
2090	62	2026-04-15	83.597
2091	62	2026-04-16	88.926
2092	62	2026-04-17	91.173
2093	62	2026-04-18	95.560
2094	62	2026-04-19	100.580
2095	62	2026-04-20	103.538
2096	62	2026-04-21	112.656
2097	62	2026-04-22	118.048
2098	62	2026-04-23	124.604
2099	62	2026-04-24	127.808
2100	62	2026-04-25	133.758
2101	62	2026-04-26	138.872
2102	62	2026-04-27	145.612
2103	62	2026-04-28	150.651
2104	62	2026-04-29	160.471
2105	62	2026-04-30	161.914
2166	63	2026-04-01	8.268
2167	63	2026-04-02	15.567
2168	63	2026-04-03	24.906
2169	63	2026-04-04	34.668
2170	63	2026-04-05	35.754
2171	63	2026-04-06	37.487
2172	63	2026-04-07	42.285
2173	63	2026-04-08	44.852
2174	63	2026-04-09	52.595
2175	63	2026-04-10	62.232
2176	63	2026-04-11	63.074
2177	63	2026-04-12	70.053
2178	63	2026-04-13	77.611
2179	63	2026-04-14	85.246
2180	63	2026-04-15	90.706
2181	63	2026-04-16	99.290
2182	63	2026-04-17	106.677
2183	63	2026-04-18	109.120
2184	63	2026-04-19	118.153
2185	63	2026-04-20	127.296
2186	63	2026-04-21	136.472
2187	63	2026-04-22	136.724
2188	63	2026-04-23	140.802
2189	63	2026-04-24	143.455
2190	63	2026-04-25	144.796
2191	63	2026-04-26	149.968
2192	63	2026-04-27	151.196
2193	63	2026-04-28	157.271
2194	63	2026-04-29	166.998
2195	63	2026-04-30	167.700
2256	64	2026-04-01	1.332
2257	64	2026-04-02	4.165
2258	64	2026-04-03	11.689
2259	64	2026-04-04	18.252
2260	64	2026-04-05	27.507
2261	64	2026-04-06	31.274
2262	64	2026-04-07	38.808
2263	64	2026-04-08	48.218
2264	64	2026-04-09	51.671
2265	64	2026-04-10	61.655
2266	64	2026-04-11	70.475
2267	64	2026-04-12	72.395
2268	64	2026-04-13	81.816
2269	64	2026-04-14	84.509
2270	64	2026-04-15	90.620
2271	64	2026-04-16	91.571
2272	64	2026-04-17	95.470
2273	64	2026-04-18	101.852
2274	64	2026-04-19	106.855
2275	64	2026-04-20	111.987
2276	64	2026-04-21	115.812
2277	64	2026-04-22	120.226
2278	64	2026-04-23	130.058
2279	64	2026-04-24	133.430
2280	64	2026-04-25	134.146
2281	64	2026-04-26	139.358
2282	64	2026-04-27	143.572
2283	64	2026-04-28	151.350
2284	64	2026-04-29	151.538
2285	64	2026-04-30	153.593
2346	65	2026-04-01	8.197
2347	65	2026-04-02	13.681
2348	65	2026-04-03	22.543
2349	65	2026-04-04	26.298
2350	65	2026-04-05	33.776
2351	65	2026-04-06	35.663
2352	65	2026-04-07	42.296
2353	65	2026-04-08	51.779
2354	65	2026-04-09	54.237
2355	65	2026-04-10	63.855
2356	65	2026-04-11	69.648
2357	65	2026-04-12	69.758
2358	65	2026-04-13	78.273
2359	65	2026-04-14	80.356
2360	65	2026-04-15	83.817
2361	65	2026-04-16	91.247
2362	65	2026-04-17	95.466
2363	65	2026-04-18	100.101
2364	65	2026-04-19	104.044
2365	65	2026-04-20	107.842
2366	65	2026-04-21	110.956
2367	65	2026-04-22	114.011
2368	65	2026-04-23	117.048
2369	65	2026-04-24	117.185
2370	65	2026-04-25	123.236
2371	65	2026-04-26	123.606
2372	65	2026-04-27	130.169
2373	65	2026-04-28	137.483
2374	65	2026-04-29	146.761
2375	65	2026-04-30	152.502
2436	66	2026-04-01	8.213
2437	66	2026-04-02	16.883
2438	66	2026-04-03	20.031
2439	66	2026-04-04	27.200
2440	66	2026-04-05	27.632
2441	66	2026-04-06	32.434
2442	66	2026-04-07	35.530
2443	66	2026-04-08	41.857
2444	66	2026-04-09	44.207
2445	66	2026-04-10	44.739
2446	66	2026-04-11	54.571
2447	66	2026-04-12	61.752
2448	66	2026-04-13	70.149
2449	66	2026-04-14	74.314
2450	66	2026-04-15	76.240
2451	66	2026-04-16	76.384
2452	66	2026-04-17	80.055
2453	66	2026-04-18	89.208
2454	66	2026-04-19	96.356
2455	66	2026-04-20	97.634
2456	66	2026-04-21	100.465
2457	66	2026-04-22	101.848
2458	66	2026-04-23	102.265
2459	66	2026-04-24	104.328
2460	66	2026-04-25	111.250
2461	66	2026-04-26	119.963
2462	66	2026-04-27	126.624
2463	66	2026-04-28	127.501
2464	66	2026-04-29	131.081
2465	66	2026-04-30	137.550
2526	67	2026-04-01	0.151
2527	67	2026-04-02	0.439
2528	67	2026-04-03	9.656
2529	67	2026-04-04	17.016
2530	67	2026-04-05	24.473
2531	67	2026-04-06	24.839
2532	67	2026-04-07	34.136
2533	67	2026-04-08	39.942
2534	67	2026-04-09	40.152
2535	67	2026-04-10	46.609
2536	67	2026-04-11	47.489
2537	67	2026-04-12	56.028
2538	67	2026-04-13	63.637
2539	67	2026-04-14	65.652
2540	67	2026-04-15	70.406
2541	67	2026-04-16	71.295
2542	67	2026-04-17	77.392
2543	67	2026-04-18	81.647
2544	67	2026-04-19	90.169
2545	67	2026-04-20	96.448
2546	67	2026-04-21	97.651
2547	67	2026-04-22	102.752
2548	67	2026-04-23	104.960
2549	67	2026-04-24	114.294
2550	67	2026-04-25	119.996
2551	67	2026-04-26	120.508
2552	67	2026-04-27	124.974
2553	67	2026-04-28	125.684
2554	67	2026-04-29	130.679
2555	67	2026-04-30	137.599
2616	68	2026-04-01	5.143
2617	68	2026-04-02	8.994
2618	68	2026-04-03	17.247
2619	68	2026-04-04	20.714
2620	68	2026-04-05	26.526
2621	68	2026-04-06	27.283
2622	68	2026-04-07	33.038
2623	68	2026-04-08	39.092
2624	68	2026-04-09	42.520
2625	68	2026-04-10	49.859
2626	68	2026-04-11	53.845
2627	68	2026-04-12	61.485
2628	68	2026-04-13	64.144
2629	68	2026-04-14	72.750
2630	68	2026-04-15	79.746
2631	68	2026-04-16	83.963
2632	68	2026-04-17	84.676
2633	68	2026-04-18	93.237
2634	68	2026-04-19	96.141
2635	68	2026-04-20	104.368
2636	68	2026-04-21	109.085
2637	68	2026-04-22	118.786
2638	68	2026-04-23	124.948
2639	68	2026-04-24	132.135
2640	68	2026-04-25	136.490
2641	68	2026-04-26	140.428
2642	68	2026-04-27	140.856
2643	68	2026-04-28	141.722
2644	68	2026-04-29	144.004
2645	68	2026-04-30	152.025
2706	69	2026-04-01	457.330
2707	69	2026-04-02	457.858
2708	69	2026-04-03	462.707
2709	69	2026-04-04	468.498
2710	69	2026-04-05	468.985
2711	69	2026-04-06	471.035
2712	69	2026-04-07	474.133
2713	69	2026-04-08	481.034
2714	69	2026-04-09	482.717
2715	69	2026-04-10	489.583
2716	69	2026-04-11	492.658
2717	69	2026-04-12	493.093
2718	69	2026-04-13	495.415
2719	69	2026-04-14	501.409
2720	69	2026-04-15	502.670
2721	69	2026-04-16	508.635
2722	69	2026-04-17	516.758
2723	69	2026-04-18	520.720
2724	69	2026-04-19	522.389
2725	69	2026-04-20	524.117
2726	69	2026-04-21	525.918
2727	69	2026-04-22	527.527
2728	69	2026-04-23	534.933
2729	69	2026-04-24	544.473
2730	69	2026-04-25	547.385
2731	69	2026-04-26	557.135
2732	69	2026-04-27	564.432
2733	69	2026-04-28	569.884
2734	69	2026-04-29	575.878
2735	69	2026-04-30	582.257
2796	70	2026-04-01	474.447
2797	70	2026-04-02	482.723
2798	70	2026-04-03	489.359
2799	70	2026-04-04	494.004
2800	70	2026-04-05	503.358
2801	70	2026-04-06	504.241
2802	70	2026-04-07	506.352
2803	70	2026-04-08	507.110
2804	70	2026-04-09	511.221
2805	70	2026-04-10	520.388
2806	70	2026-04-11	527.741
2807	70	2026-04-12	529.329
2808	70	2026-04-13	532.243
2809	70	2026-04-14	539.352
2810	70	2026-04-15	541.199
2811	70	2026-04-16	549.399
2812	70	2026-04-17	553.361
2813	70	2026-04-18	554.757
2814	70	2026-04-19	562.573
2815	70	2026-04-20	572.304
2816	70	2026-04-21	579.395
2817	70	2026-04-22	580.172
2818	70	2026-04-23	584.146
2819	70	2026-04-24	592.975
2820	70	2026-04-25	595.179
2821	70	2026-04-26	600.566
2822	70	2026-04-27	604.570
2823	70	2026-04-28	612.299
2824	70	2026-04-29	617.589
2825	70	2026-04-30	624.802
2972	55	2026-04-01	11.324
2973	55	2026-04-02	20.079
2974	55	2026-04-03	29.030
2975	55	2026-04-04	35.997
2977	56	2026-04-01	5.010
2978	56	2026-04-02	9.946
2979	56	2026-04-03	13.556
2980	56	2026-04-04	23.041
2982	57	2026-04-01	12.942
2983	57	2026-04-02	19.146
2984	57	2026-04-03	20.877
2985	57	2026-04-04	23.079
2987	58	2026-04-01	10.475
2988	58	2026-04-02	13.036
2989	58	2026-04-03	18.164
2990	58	2026-04-04	22.545
2992	59	2026-04-01	7.042
2993	59	2026-04-02	12.502
2994	59	2026-04-03	14.846
2995	59	2026-04-04	23.120
2997	60	2026-04-01	11.888
2998	60	2026-04-02	18.435
2999	60	2026-04-03	20.966
3000	60	2026-04-04	29.656
3002	61	2026-04-01	12.553
3003	61	2026-04-02	21.123
3004	61	2026-04-03	30.586
3005	61	2026-04-04	39.323
3007	62	2026-04-01	15.104
3008	62	2026-04-02	16.228
3009	62	2026-04-03	24.643
3010	62	2026-04-04	26.733
3012	63	2026-04-01	7.271
3013	63	2026-04-02	14.767
3014	63	2026-04-03	24.751
3015	63	2026-04-04	32.823
3017	64	2026-04-01	10.007
3018	64	2026-04-02	11.625
3019	64	2026-04-03	21.468
3020	64	2026-04-04	29.097
3022	65	2026-04-01	5.511
3023	65	2026-04-02	7.803
3024	65	2026-04-03	13.546
3025	65	2026-04-04	14.199
3027	66	2026-04-01	3.911
3028	66	2026-04-02	8.258
3029	66	2026-04-03	10.576
3030	66	2026-04-04	11.449
3032	67	2026-04-01	9.281
3033	67	2026-04-02	16.001
3034	67	2026-04-03	25.414
3035	67	2026-04-04	31.681
3037	68	2026-04-01	15.924
3038	68	2026-04-02	25.623
3039	68	2026-04-03	31.688
3040	68	2026-04-04	33.479
3042	69	2026-04-01	470.364
3043	69	2026-04-02	475.010
3044	69	2026-04-03	478.589
3045	69	2026-04-04	488.165
3047	70	2026-04-01	470.290
3048	70	2026-04-02	478.443
3049	70	2026-04-03	479.036
3050	70	2026-04-04	479.474
3052	71	2026-04-01	14.498
3053	71	2026-04-02	22.093
3054	71	2026-04-03	31.244
3055	71	2026-04-04	36.238
3056	55	2026-04-01	4.009
3057	55	2026-04-02	6.579
3058	55	2026-04-03	11.706
3059	55	2026-04-04	19.219
3060	55	2026-04-05	20.987
3061	56	2026-04-01	1.148
3062	56	2026-04-02	4.876
3063	56	2026-04-03	10.490
3064	56	2026-04-04	13.910
3065	56	2026-04-05	19.286
3066	57	2026-04-01	4.124
3067	57	2026-04-02	10.852
3068	57	2026-04-03	18.291
3069	57	2026-04-04	20.626
3070	57	2026-04-05	24.683
3071	58	2026-04-01	2.955
3072	58	2026-04-02	3.393
3073	58	2026-04-03	4.666
3074	58	2026-04-04	7.230
3075	58	2026-04-05	14.593
3076	59	2026-04-01	8.921
3077	59	2026-04-02	14.475
3078	59	2026-04-03	20.636
3079	59	2026-04-04	23.910
3080	59	2026-04-05	27.495
3081	60	2026-04-01	4.337
3082	60	2026-04-02	6.169
3083	60	2026-04-03	11.838
3084	60	2026-04-04	13.561
3085	60	2026-04-05	20.779
3086	61	2026-04-01	5.655
3087	61	2026-04-02	9.621
3088	61	2026-04-03	13.170
3089	61	2026-04-04	13.416
3090	61	2026-04-05	19.474
3091	62	2026-04-01	6.704
3092	62	2026-04-02	12.383
3093	62	2026-04-03	21.928
3094	62	2026-04-04	25.404
3095	62	2026-04-05	32.240
3096	63	2026-04-01	8.910
3097	63	2026-04-02	11.852
3098	63	2026-04-03	18.054
3099	63	2026-04-04	27.380
3100	63	2026-04-05	35.872
3101	64	2026-04-01	9.658
3102	64	2026-04-02	19.043
3103	64	2026-04-03	27.093
3104	64	2026-04-04	34.625
3105	64	2026-04-05	42.512
3106	65	2026-04-01	3.051
3107	65	2026-04-02	4.507
3108	65	2026-04-03	11.191
3109	65	2026-04-04	14.499
3110	65	2026-04-05	19.763
3111	66	2026-04-01	8.685
3112	66	2026-04-02	16.403
3113	66	2026-04-03	17.008
3114	66	2026-04-04	22.956
3115	66	2026-04-05	25.930
3116	67	2026-04-01	2.445
3117	67	2026-04-02	3.026
3118	67	2026-04-03	8.087
3119	67	2026-04-04	15.019
3120	67	2026-04-05	24.852
3121	68	2026-04-01	7.272
3122	68	2026-04-02	8.599
3123	68	2026-04-03	16.916
3124	68	2026-04-04	25.261
3125	68	2026-04-05	32.747
3126	69	2026-04-01	460.008
3127	69	2026-04-02	462.241
3128	69	2026-04-03	469.155
3129	69	2026-04-04	470.942
3130	69	2026-04-05	478.743
3131	70	2026-04-01	472.911
3132	70	2026-04-02	473.187
3133	70	2026-04-03	474.362
3134	70	2026-04-04	479.111
3135	70	2026-04-05	480.456
3136	71	2026-04-01	2.858
3137	71	2026-04-02	8.531
3138	71	2026-04-03	11.341
3139	71	2026-04-04	11.826
3140	71	2026-04-05	16.278
3141	55	2026-04-06	9.202
3142	55	2026-04-07	12.719
3143	55	2026-04-08	14.760
3144	55	2026-04-09	19.817
3145	55	2026-04-10	23.068
3146	55	2026-04-11	30.754
3147	55	2026-04-12	38.814
3148	55	2026-04-13	42.821
3149	55	2026-04-14	50.555
3150	55	2026-04-15	59.918
3151	55	2026-04-16	67.910
3152	55	2026-04-17	71.322
3153	55	2026-04-18	77.132
3154	55	2026-04-19	79.818
3155	55	2026-04-20	89.448
3156	55	2026-04-21	93.237
3157	55	2026-04-22	98.384
3158	55	2026-04-23	102.539
3159	55	2026-04-24	106.002
3160	55	2026-04-25	110.588
3161	55	2026-04-26	115.959
3162	55	2026-04-27	123.528
3163	55	2026-04-28	128.735
3164	55	2026-04-29	136.849
3165	55	2026-04-30	145.761
3166	56	2026-04-06	3.285
3167	56	2026-04-07	12.450
3168	56	2026-04-08	14.979
3169	56	2026-04-09	21.619
3170	56	2026-04-10	31.341
3171	56	2026-04-11	35.061
3172	56	2026-04-12	37.381
3173	56	2026-04-13	41.465
3174	56	2026-04-14	43.725
3175	56	2026-04-15	51.345
3176	56	2026-04-16	59.633
3177	56	2026-04-17	64.930
3178	56	2026-04-18	65.565
3179	56	2026-04-19	70.938
3180	56	2026-04-20	72.071
3181	56	2026-04-21	74.414
3182	56	2026-04-22	75.911
3183	56	2026-04-23	78.424
3184	56	2026-04-24	85.179
3185	56	2026-04-25	90.588
3186	56	2026-04-26	97.315
3187	56	2026-04-27	99.122
3188	56	2026-04-28	104.897
3189	56	2026-04-29	109.990
3190	56	2026-04-30	118.264
3191	58	2026-04-06	0.436
3192	58	2026-04-07	1.941
3193	58	2026-04-08	11.052
3194	58	2026-04-09	19.906
3195	58	2026-04-10	22.616
3196	58	2026-04-11	24.009
3197	58	2026-04-12	28.653
3198	58	2026-04-13	37.566
3199	58	2026-04-14	43.327
3200	58	2026-04-15	48.207
3201	58	2026-04-16	57.366
3202	58	2026-04-17	58.012
3203	58	2026-04-18	62.847
3204	58	2026-04-19	65.048
3205	58	2026-04-20	70.063
3206	58	2026-04-21	74.862
3207	58	2026-04-22	78.058
3208	58	2026-04-23	78.826
3209	58	2026-04-24	85.015
3210	58	2026-04-25	93.754
3211	58	2026-04-26	95.905
3212	58	2026-04-27	101.191
3213	58	2026-04-28	102.007
3214	58	2026-04-29	105.160
3215	58	2026-04-30	112.659
3216	59	2026-04-06	4.082
3217	59	2026-04-07	4.785
3218	59	2026-04-08	12.559
3219	59	2026-04-09	20.544
3220	59	2026-04-10	26.021
3221	59	2026-04-11	28.142
3222	59	2026-04-12	36.809
3223	59	2026-04-13	44.554
3224	59	2026-04-14	47.560
3225	59	2026-04-15	47.703
3226	59	2026-04-16	50.255
3227	59	2026-04-17	52.629
3228	59	2026-04-18	61.689
3229	59	2026-04-19	65.203
3230	59	2026-04-20	67.926
3231	59	2026-04-21	74.991
3232	59	2026-04-22	80.558
3233	59	2026-04-23	89.076
3234	59	2026-04-24	94.672
3235	59	2026-04-25	99.876
3236	59	2026-04-26	107.475
3237	59	2026-04-27	108.597
3238	59	2026-04-28	113.397
3239	59	2026-04-29	120.355
3240	59	2026-04-30	126.456
3241	60	2026-04-06	8.908
3242	60	2026-04-07	16.430
3243	60	2026-04-08	20.298
3244	60	2026-04-09	23.399
3245	60	2026-04-10	26.118
3246	60	2026-04-11	30.631
3247	60	2026-04-12	32.991
3248	60	2026-04-13	40.623
3249	60	2026-04-14	45.334
3250	60	2026-04-15	50.422
3251	60	2026-04-16	59.611
3252	60	2026-04-17	68.754
3253	60	2026-04-18	71.159
3254	60	2026-04-19	79.823
3255	60	2026-04-20	84.118
3256	60	2026-04-21	85.425
3257	60	2026-04-22	93.127
3258	60	2026-04-23	94.911
3259	60	2026-04-24	102.391
3260	60	2026-04-25	111.004
3261	60	2026-04-26	118.984
3262	60	2026-04-27	126.064
3263	60	2026-04-28	135.787
3264	60	2026-04-29	142.433
3265	60	2026-04-30	149.240
3266	61	2026-04-06	9.221
3267	61	2026-04-07	14.845
3268	61	2026-04-08	21.465
3269	61	2026-04-09	30.825
3270	61	2026-04-10	39.865
3271	61	2026-04-11	43.644
3272	61	2026-04-12	46.461
3273	61	2026-04-13	48.061
3274	61	2026-04-14	52.253
3275	61	2026-04-15	59.322
3276	61	2026-04-16	65.942
3277	61	2026-04-17	71.778
3278	61	2026-04-18	72.923
3279	61	2026-04-19	80.399
3280	61	2026-04-20	84.577
3281	61	2026-04-21	86.484
3282	61	2026-04-22	87.182
3283	61	2026-04-23	88.087
3284	61	2026-04-24	94.750
3285	61	2026-04-25	103.055
3286	61	2026-04-26	109.650
3287	61	2026-04-27	110.717
3288	61	2026-04-28	117.799
3289	61	2026-04-29	123.674
3290	61	2026-04-30	130.665
3291	62	2026-04-06	2.894
3292	62	2026-04-07	5.860
3293	62	2026-04-08	8.140
3294	62	2026-04-09	14.744
3295	62	2026-04-10	23.593
3296	62	2026-04-11	31.070
3297	62	2026-04-12	39.636
3298	62	2026-04-13	48.048
3299	62	2026-04-14	51.038
3300	62	2026-04-15	59.293
3301	62	2026-04-16	61.140
3302	62	2026-04-17	63.356
3303	62	2026-04-18	63.783
3304	62	2026-04-19	71.524
3305	62	2026-04-20	77.445
3306	62	2026-04-21	84.965
3307	62	2026-04-22	93.127
3308	62	2026-04-23	96.255
3309	62	2026-04-24	98.011
3310	62	2026-04-25	104.630
3311	62	2026-04-26	110.441
3312	62	2026-04-27	113.328
3313	62	2026-04-28	116.781
3314	62	2026-04-29	126.149
3315	62	2026-04-30	135.636
3316	63	2026-04-06	0.623
3317	63	2026-04-07	5.786
3318	63	2026-04-08	6.050
3319	63	2026-04-09	15.269
3320	63	2026-04-10	22.482
3321	63	2026-04-11	22.947
3322	63	2026-04-12	27.052
3323	63	2026-04-13	30.728
3324	63	2026-04-14	40.376
3325	63	2026-04-15	48.962
3326	63	2026-04-16	50.718
3327	63	2026-04-17	59.918
3328	63	2026-04-18	66.582
3329	63	2026-04-19	72.744
3330	63	2026-04-20	74.620
3331	63	2026-04-21	84.176
3332	63	2026-04-22	91.737
3333	63	2026-04-23	96.285
3334	63	2026-04-24	99.608
3335	63	2026-04-25	100.354
3336	63	2026-04-26	107.131
3337	63	2026-04-27	108.820
3338	63	2026-04-28	115.480
3339	63	2026-04-29	122.710
3340	63	2026-04-30	128.860
3341	64	2026-04-06	5.677
3342	64	2026-04-07	6.434
3343	64	2026-04-08	15.977
3344	64	2026-04-09	22.242
3345	64	2026-04-10	25.832
3346	64	2026-04-11	26.076
3347	64	2026-04-12	30.929
3348	64	2026-04-13	35.851
3349	64	2026-04-14	45.502
3350	64	2026-04-15	54.584
3351	64	2026-04-16	57.400
3352	64	2026-04-17	62.432
3353	64	2026-04-18	67.089
3354	64	2026-04-19	72.216
3355	64	2026-04-20	81.177
3356	64	2026-04-21	84.771
3357	64	2026-04-22	85.308
3358	64	2026-04-23	90.244
3359	64	2026-04-24	99.559
3360	64	2026-04-25	105.763
3361	64	2026-04-26	109.756
3362	64	2026-04-27	112.635
3363	64	2026-04-28	113.687
3364	64	2026-04-29	117.887
3365	64	2026-04-30	125.773
3366	65	2026-04-06	2.339
3367	65	2026-04-07	3.269
3368	65	2026-04-08	7.188
3369	65	2026-04-09	11.453
3370	65	2026-04-10	18.803
3371	65	2026-04-11	20.191
3372	65	2026-04-12	29.450
3373	65	2026-04-13	38.854
3374	65	2026-04-14	45.097
3375	65	2026-04-15	54.440
3376	65	2026-04-16	56.045
3377	65	2026-04-17	60.164
3378	65	2026-04-18	62.307
3379	65	2026-04-19	63.496
3380	65	2026-04-20	69.282
3381	65	2026-04-21	70.980
3382	65	2026-04-22	75.726
3383	65	2026-04-23	76.422
3384	65	2026-04-24	83.226
3385	65	2026-04-25	92.438
3386	65	2026-04-26	100.465
3387	65	2026-04-27	109.326
3388	65	2026-04-28	112.569
3389	65	2026-04-29	113.091
3390	65	2026-04-30	115.240
3391	66	2026-04-06	4.470
3392	66	2026-04-07	11.019
3393	66	2026-04-08	11.230
3394	66	2026-04-09	11.577
3395	66	2026-04-10	14.008
3396	66	2026-04-11	14.170
3397	66	2026-04-12	17.647
3398	66	2026-04-13	25.380
3399	66	2026-04-14	34.598
3400	66	2026-04-15	38.603
3401	66	2026-04-16	46.460
3402	66	2026-04-17	55.322
3403	66	2026-04-18	60.840
3404	66	2026-04-19	60.966
3405	66	2026-04-20	68.558
3406	66	2026-04-21	68.788
3407	66	2026-04-22	77.674
3408	66	2026-04-23	79.189
3409	66	2026-04-24	85.203
3410	66	2026-04-25	86.794
3411	66	2026-04-26	86.947
3412	66	2026-04-27	93.914
3413	66	2026-04-28	94.043
3414	66	2026-04-29	99.720
3415	66	2026-04-30	106.239
3416	67	2026-04-06	8.735
3417	67	2026-04-07	17.773
3418	67	2026-04-08	20.782
3419	67	2026-04-09	23.910
3420	67	2026-04-10	25.705
3421	67	2026-04-11	34.844
3422	67	2026-04-12	43.981
3423	67	2026-04-13	51.441
3424	67	2026-04-14	53.506
3425	67	2026-04-15	58.593
3426	67	2026-04-16	65.527
3427	67	2026-04-17	69.368
3428	67	2026-04-18	75.102
3429	67	2026-04-19	81.594
3430	67	2026-04-20	88.787
3431	67	2026-04-21	93.796
3432	67	2026-04-22	102.997
3433	67	2026-04-23	112.557
3434	67	2026-04-24	117.987
3435	67	2026-04-25	119.294
3436	67	2026-04-26	123.405
3437	67	2026-04-27	127.737
3438	67	2026-04-28	131.932
3439	67	2026-04-29	137.900
3440	67	2026-04-30	141.940
3441	68	2026-04-06	9.593
3442	68	2026-04-07	15.528
3443	68	2026-04-08	19.550
3444	68	2026-04-09	25.924
3445	68	2026-04-10	32.197
3446	68	2026-04-11	40.684
3447	68	2026-04-12	45.069
3448	68	2026-04-13	53.460
3449	68	2026-04-14	62.987
3450	68	2026-04-15	63.473
3451	68	2026-04-16	65.133
3452	68	2026-04-17	73.872
3453	68	2026-04-18	83.412
3454	68	2026-04-19	91.240
3455	68	2026-04-20	95.082
3456	68	2026-04-21	100.971
3457	68	2026-04-22	106.496
3458	68	2026-04-23	108.375
3459	68	2026-04-24	112.112
3460	68	2026-04-25	120.332
3461	68	2026-04-26	125.052
3462	68	2026-04-27	129.127
3463	68	2026-04-28	134.128
3464	68	2026-04-29	142.124
3465	68	2026-04-30	148.835
3466	69	2026-04-06	463.593
3467	69	2026-04-07	470.263
3468	69	2026-04-08	471.179
3469	69	2026-04-09	472.494
3470	69	2026-04-10	480.368
3471	69	2026-04-11	488.208
3472	69	2026-04-12	493.257
3473	69	2026-04-13	494.337
3474	69	2026-04-14	494.793
3475	69	2026-04-15	498.221
3476	69	2026-04-16	505.004
3477	69	2026-04-17	509.451
3478	69	2026-04-18	518.359
3479	69	2026-04-19	525.867
3480	69	2026-04-20	528.687
3481	69	2026-04-21	533.745
3482	69	2026-04-22	542.994
3483	69	2026-04-23	543.667
3484	69	2026-04-24	546.414
3485	69	2026-04-25	549.765
3486	69	2026-04-26	558.489
3487	69	2026-04-27	564.493
3488	69	2026-04-28	572.018
3489	69	2026-04-29	578.861
3490	69	2026-04-30	587.700
3491	70	2026-04-06	466.978
3492	70	2026-04-07	474.524
3493	70	2026-04-08	476.139
3494	70	2026-04-09	485.127
3495	70	2026-04-10	490.931
3496	70	2026-04-11	495.362
3497	70	2026-04-12	504.590
3498	70	2026-04-13	512.735
3499	70	2026-04-14	521.599
3500	70	2026-04-15	531.016
3501	70	2026-04-16	535.332
3502	70	2026-04-17	538.595
3503	70	2026-04-18	540.978
3504	70	2026-04-19	548.478
3505	70	2026-04-20	548.865
3506	70	2026-04-21	549.860
3507	70	2026-04-22	550.051
3508	70	2026-04-23	557.224
3509	70	2026-04-24	564.084
3510	70	2026-04-25	573.248
3511	70	2026-04-26	581.409
3512	70	2026-04-27	584.742
3513	70	2026-04-28	592.537
3514	70	2026-04-29	600.202
3515	70	2026-04-30	607.794
3516	88	2026-04-06	30.451
3517	88	2026-04-07	31.643
3518	88	2026-04-08	38.313
3519	88	2026-04-09	46.445
3520	88	2026-04-10	52.136
3521	88	2026-04-11	59.595
3522	88	2026-04-12	68.208
3523	88	2026-04-13	77.527
3524	88	2026-04-14	87.369
3525	88	2026-04-15	91.618
3526	88	2026-04-16	98.973
3527	88	2026-04-17	106.386
3528	88	2026-04-18	108.875
3529	88	2026-04-19	112.560
3530	88	2026-04-20	115.420
3531	88	2026-04-21	122.089
3532	88	2026-04-22	130.147
3533	88	2026-04-23	139.524
3534	88	2026-04-24	141.487
3535	88	2026-04-25	149.912
3536	88	2026-04-26	152.219
3537	88	2026-04-27	160.392
3538	88	2026-04-28	167.043
3539	88	2026-04-29	176.196
3540	88	2026-04-30	182.780
3541	89	2026-04-06	20.237
3542	89	2026-04-07	25.564
3543	89	2026-04-08	31.197
3544	89	2026-04-09	36.274
3545	89	2026-04-10	45.297
3546	89	2026-04-11	49.326
3547	89	2026-04-12	53.425
3548	89	2026-04-13	56.003
3549	89	2026-04-14	64.699
3550	89	2026-04-15	67.337
3551	89	2026-04-16	74.651
3552	89	2026-04-17	76.217
3553	89	2026-04-18	81.993
3554	89	2026-04-19	89.607
3555	89	2026-04-20	91.086
3556	89	2026-04-21	94.656
3557	89	2026-04-22	103.155
3558	89	2026-04-23	107.645
3559	89	2026-04-24	113.265
3560	89	2026-04-25	121.581
3561	89	2026-04-26	123.874
3562	89	2026-04-27	124.376
3563	89	2026-04-28	124.570
3564	89	2026-04-29	130.697
3565	89	2026-04-30	137.004
\.


--
-- TOC entry 5315 (class 0 OID 17359)
-- Dependencies: 234
-- Data for Name: fct_device_readings_2026_05; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_05 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
1476	55	2026-05-01	151.178
1477	55	2026-05-02	161.098
1478	55	2026-05-03	164.221
1479	55	2026-05-04	164.563
1480	55	2026-05-05	170.364
1481	55	2026-05-06	172.252
1482	55	2026-05-07	175.465
1483	55	2026-05-08	185.309
1484	55	2026-05-09	191.855
1485	55	2026-05-10	195.777
1486	55	2026-05-11	201.098
1487	55	2026-05-12	202.516
1488	55	2026-05-13	209.046
1489	55	2026-05-14	218.730
1490	55	2026-05-15	219.843
1491	55	2026-05-16	226.609
1492	55	2026-05-17	230.319
1493	55	2026-05-18	238.433
1494	55	2026-05-19	244.086
1495	55	2026-05-20	248.226
1496	55	2026-05-21	252.211
1497	55	2026-05-22	257.268
1498	55	2026-05-23	263.023
1499	55	2026-05-24	271.607
1500	55	2026-05-25	276.823
1501	55	2026-05-26	279.513
1502	55	2026-05-27	283.617
1503	55	2026-05-28	291.956
1504	55	2026-05-29	298.175
1505	55	2026-05-30	303.776
1506	55	2026-05-31	309.236
1566	56	2026-05-01	141.882
1567	56	2026-05-02	148.465
1568	56	2026-05-03	158.115
1569	56	2026-05-04	159.233
1570	56	2026-05-05	165.139
1571	56	2026-05-06	174.755
1572	56	2026-05-07	175.921
1573	56	2026-05-08	178.519
1574	56	2026-05-09	183.716
1575	56	2026-05-10	186.655
1576	56	2026-05-11	194.826
1577	56	2026-05-12	203.381
1578	56	2026-05-13	210.900
1579	56	2026-05-14	219.382
1580	56	2026-05-15	226.737
1581	56	2026-05-16	228.725
1582	56	2026-05-17	238.546
1583	56	2026-05-18	243.563
1584	56	2026-05-19	248.959
1585	56	2026-05-20	250.281
1586	56	2026-05-21	258.593
1587	56	2026-05-22	265.113
1588	56	2026-05-23	266.890
1589	56	2026-05-24	268.467
1590	56	2026-05-25	276.906
1591	56	2026-05-26	279.371
1592	56	2026-05-27	285.762
1593	56	2026-05-28	290.238
1594	56	2026-05-29	298.341
1595	56	2026-05-30	301.579
1596	56	2026-05-31	306.321
1656	57	2026-05-01	144.126
1657	57	2026-05-02	152.287
1658	57	2026-05-03	153.839
1659	57	2026-05-04	161.439
1660	57	2026-05-05	166.004
1661	57	2026-05-06	166.190
1662	57	2026-05-07	175.477
1663	57	2026-05-08	181.120
1664	57	2026-05-09	189.542
1665	57	2026-05-10	195.124
1666	57	2026-05-11	202.256
1667	57	2026-05-12	209.282
1668	57	2026-05-13	209.889
1669	57	2026-05-14	214.898
1670	57	2026-05-15	222.547
1671	57	2026-05-16	223.683
1672	57	2026-05-17	229.477
1673	57	2026-05-18	238.963
1674	57	2026-05-19	240.804
1675	57	2026-05-20	241.143
1676	57	2026-05-21	244.527
1677	57	2026-05-22	250.818
1678	57	2026-05-23	256.300
1679	57	2026-05-24	258.688
1680	57	2026-05-25	263.606
1681	57	2026-05-26	270.886
1682	57	2026-05-27	277.123
1683	57	2026-05-28	279.854
1684	57	2026-05-29	281.618
1685	57	2026-05-30	282.355
1686	57	2026-05-31	291.629
1746	58	2026-05-01	161.437
1747	58	2026-05-02	162.407
1748	58	2026-05-03	167.770
1749	58	2026-05-04	171.509
1750	58	2026-05-05	175.681
1751	58	2026-05-06	183.842
1752	58	2026-05-07	187.874
1753	58	2026-05-08	193.221
1754	58	2026-05-09	199.848
1755	58	2026-05-10	202.423
1756	58	2026-05-11	209.923
1757	58	2026-05-12	212.345
1758	58	2026-05-13	216.948
1759	58	2026-05-14	218.118
1760	58	2026-05-15	218.414
1761	58	2026-05-16	225.643
1762	58	2026-05-17	232.507
1763	58	2026-05-18	237.705
1764	58	2026-05-19	241.004
1765	58	2026-05-20	244.326
1766	58	2026-05-21	253.907
1767	58	2026-05-22	261.628
1768	58	2026-05-23	264.419
1769	58	2026-05-24	264.889
1770	58	2026-05-25	269.697
1771	58	2026-05-26	270.409
1772	58	2026-05-27	273.775
1773	58	2026-05-28	274.880
1774	58	2026-05-29	280.719
1775	58	2026-05-30	282.013
1776	58	2026-05-31	284.044
1836	59	2026-05-01	154.627
1837	59	2026-05-02	156.434
1838	59	2026-05-03	163.842
1839	59	2026-05-04	167.016
1840	59	2026-05-05	175.174
1841	59	2026-05-06	177.432
1842	59	2026-05-07	182.340
1843	59	2026-05-08	187.877
1844	59	2026-05-09	188.766
1845	59	2026-05-10	197.270
1846	59	2026-05-11	202.716
1847	59	2026-05-12	206.319
1848	59	2026-05-13	209.476
1849	59	2026-05-14	217.030
1850	59	2026-05-15	221.655
1851	59	2026-05-16	224.848
1852	59	2026-05-17	231.367
1853	59	2026-05-18	235.188
1854	59	2026-05-19	238.580
1855	59	2026-05-20	247.624
1856	59	2026-05-21	248.221
1857	59	2026-05-22	251.552
1858	59	2026-05-23	254.957
1859	59	2026-05-24	262.195
1860	59	2026-05-25	268.078
1861	59	2026-05-26	269.012
1862	59	2026-05-27	276.195
1863	59	2026-05-28	276.902
1864	59	2026-05-29	279.866
1865	59	2026-05-30	285.456
1866	59	2026-05-31	295.210
1926	60	2026-05-01	170.109
1927	60	2026-05-02	174.695
1928	60	2026-05-03	179.732
1929	60	2026-05-04	185.754
1930	60	2026-05-05	190.023
1931	60	2026-05-06	199.555
1932	60	2026-05-07	208.173
1933	60	2026-05-08	214.999
1934	60	2026-05-09	218.842
1935	60	2026-05-10	227.557
1936	60	2026-05-11	236.105
1937	60	2026-05-12	238.732
1938	60	2026-05-13	242.591
1939	60	2026-05-14	249.564
1940	60	2026-05-15	256.771
1941	60	2026-05-16	266.345
1942	60	2026-05-17	269.275
1943	60	2026-05-18	272.865
1944	60	2026-05-19	275.630
1945	60	2026-05-20	282.213
1946	60	2026-05-21	283.469
1947	60	2026-05-22	288.403
1948	60	2026-05-23	295.021
1949	60	2026-05-24	299.133
1950	60	2026-05-25	302.798
1951	60	2026-05-26	311.158
1952	60	2026-05-27	318.117
1953	60	2026-05-28	319.175
1954	60	2026-05-29	320.404
1955	60	2026-05-30	324.517
1956	60	2026-05-31	332.962
2016	61	2026-05-01	158.725
2017	61	2026-05-02	161.767
2018	61	2026-05-03	168.255
2019	61	2026-05-04	176.362
2020	61	2026-05-05	178.098
2021	61	2026-05-06	184.736
2022	61	2026-05-07	185.118
2023	61	2026-05-08	193.757
2024	61	2026-05-09	199.603
2025	61	2026-05-10	205.003
2026	61	2026-05-11	205.466
2027	61	2026-05-12	206.126
2028	61	2026-05-13	207.812
2029	61	2026-05-14	216.125
2030	61	2026-05-15	222.996
2031	61	2026-05-16	230.602
2032	61	2026-05-17	238.299
2033	61	2026-05-18	242.590
2034	61	2026-05-19	249.203
2035	61	2026-05-20	256.783
2036	61	2026-05-21	261.353
2037	61	2026-05-22	270.908
2038	61	2026-05-23	274.299
2039	61	2026-05-24	281.843
2040	61	2026-05-25	289.687
2041	61	2026-05-26	290.889
2042	61	2026-05-27	299.519
2043	61	2026-05-28	303.385
2044	61	2026-05-29	312.061
2045	61	2026-05-30	313.544
2046	61	2026-05-31	314.547
2106	62	2026-05-01	170.582
2107	62	2026-05-02	177.381
2108	62	2026-05-03	178.786
2109	62	2026-05-04	180.517
2110	62	2026-05-05	190.211
2111	62	2026-05-06	193.158
2112	62	2026-05-07	196.740
2113	62	2026-05-08	206.099
2114	62	2026-05-09	210.388
2115	62	2026-05-10	216.240
2116	62	2026-05-11	220.744
2117	62	2026-05-12	221.954
2118	62	2026-05-13	224.179
2119	62	2026-05-14	224.615
2120	62	2026-05-15	229.386
2121	62	2026-05-16	233.027
2122	62	2026-05-17	241.591
2123	62	2026-05-18	251.050
2124	62	2026-05-19	254.356
2125	62	2026-05-20	264.303
2126	62	2026-05-21	273.421
2127	62	2026-05-22	275.707
2128	62	2026-05-23	277.395
2129	62	2026-05-24	277.933
2130	62	2026-05-25	284.532
2131	62	2026-05-26	287.790
2132	62	2026-05-27	288.741
2133	62	2026-05-28	289.876
2134	62	2026-05-29	293.631
2135	62	2026-05-30	296.100
2136	62	2026-05-31	297.433
2196	63	2026-05-01	173.058
2197	63	2026-05-02	181.349
2198	63	2026-05-03	186.600
2199	63	2026-05-04	194.860
2200	63	2026-05-05	198.603
2201	63	2026-05-06	205.097
2202	63	2026-05-07	214.442
2203	63	2026-05-08	216.864
2204	63	2026-05-09	223.057
2205	63	2026-05-10	226.220
2206	63	2026-05-11	231.814
2207	63	2026-05-12	234.231
2208	63	2026-05-13	234.742
2209	63	2026-05-14	241.912
2210	63	2026-05-15	250.804
2211	63	2026-05-16	253.337
2212	63	2026-05-17	258.562
2213	63	2026-05-18	266.768
2214	63	2026-05-19	270.752
2215	63	2026-05-20	280.570
2216	63	2026-05-21	287.298
2217	63	2026-05-22	295.633
2218	63	2026-05-23	304.046
2219	63	2026-05-24	308.765
2220	63	2026-05-25	316.407
2221	63	2026-05-26	319.714
2222	63	2026-05-27	321.468
2223	63	2026-05-28	323.764
2224	63	2026-05-29	328.066
2225	63	2026-05-30	331.225
2226	63	2026-05-31	336.137
2286	64	2026-05-01	158.661
2287	64	2026-05-02	160.758
2288	64	2026-05-03	161.176
2289	64	2026-05-04	168.991
2290	64	2026-05-05	172.868
2291	64	2026-05-06	176.413
2292	64	2026-05-07	179.557
2293	64	2026-05-08	185.410
2294	64	2026-05-09	191.926
2295	64	2026-05-10	197.888
2296	64	2026-05-11	198.344
2297	64	2026-05-12	199.505
2298	64	2026-05-13	203.997
2299	64	2026-05-14	205.148
2300	64	2026-05-15	211.391
2301	64	2026-05-16	215.611
2302	64	2026-05-17	218.784
2303	64	2026-05-18	226.292
2304	64	2026-05-19	227.639
2305	64	2026-05-20	227.850
2306	64	2026-05-21	229.187
2307	64	2026-05-22	238.106
2308	64	2026-05-23	242.646
2309	64	2026-05-24	246.526
2310	64	2026-05-25	248.493
2311	64	2026-05-26	248.808
2312	64	2026-05-27	251.938
2313	64	2026-05-28	254.760
2314	64	2026-05-29	256.159
2315	64	2026-05-30	262.546
2316	64	2026-05-31	271.720
2376	65	2026-05-01	160.949
2377	65	2026-05-02	166.568
2378	65	2026-05-03	171.285
2379	65	2026-05-04	178.750
2380	65	2026-05-05	183.690
2381	65	2026-05-06	185.708
2382	65	2026-05-07	193.408
2383	65	2026-05-08	197.305
2384	65	2026-05-09	199.890
2385	65	2026-05-10	208.409
2386	65	2026-05-11	218.065
2387	65	2026-05-12	220.227
2388	65	2026-05-13	224.683
2389	65	2026-05-14	233.374
2390	65	2026-05-15	239.888
2391	65	2026-05-16	247.719
2392	65	2026-05-17	255.071
2393	65	2026-05-18	260.680
2394	65	2026-05-19	264.443
2395	65	2026-05-20	267.838
2396	65	2026-05-21	268.475
2397	65	2026-05-22	277.810
2398	65	2026-05-23	281.472
2399	65	2026-05-24	289.423
2400	65	2026-05-25	298.438
2401	65	2026-05-26	299.975
2402	65	2026-05-27	306.865
2403	65	2026-05-28	316.437
2404	65	2026-05-29	324.318
2405	65	2026-05-30	326.291
2406	65	2026-05-31	333.236
2466	66	2026-05-01	141.883
2467	66	2026-05-02	144.262
2468	66	2026-05-03	154.030
2469	66	2026-05-04	159.744
2470	66	2026-05-05	165.479
2471	66	2026-05-06	173.345
2472	66	2026-05-07	177.578
2473	66	2026-05-08	180.429
2474	66	2026-05-09	187.727
2475	66	2026-05-10	192.838
2476	66	2026-05-11	199.695
2477	66	2026-05-12	208.943
2478	66	2026-05-13	211.890
2479	66	2026-05-14	214.623
2480	66	2026-05-15	222.243
2481	66	2026-05-16	223.417
2482	66	2026-05-17	227.452
2483	66	2026-05-18	231.247
2484	66	2026-05-19	234.166
2485	66	2026-05-20	243.026
2486	66	2026-05-21	249.404
2487	66	2026-05-22	250.770
2488	66	2026-05-23	254.880
2489	66	2026-05-24	257.975
2490	66	2026-05-25	266.557
2491	66	2026-05-26	275.641
2492	66	2026-05-27	282.934
2493	66	2026-05-28	283.491
2494	66	2026-05-29	284.273
2495	66	2026-05-30	290.649
2496	66	2026-05-31	293.359
2556	67	2026-05-01	147.107
2557	67	2026-05-02	150.361
2558	67	2026-05-03	160.101
2559	67	2026-05-04	160.436
2560	67	2026-05-05	164.184
2561	67	2026-05-06	170.742
2562	67	2026-05-07	174.514
2563	67	2026-05-08	182.663
2564	67	2026-05-09	187.774
2565	67	2026-05-10	190.613
2566	67	2026-05-11	199.046
2567	67	2026-05-12	201.231
2568	67	2026-05-13	206.963
2569	67	2026-05-14	212.559
2570	67	2026-05-15	220.948
2571	67	2026-05-16	230.305
2572	67	2026-05-17	239.674
2573	67	2026-05-18	240.134
2574	67	2026-05-19	248.297
2575	67	2026-05-20	254.686
2576	67	2026-05-21	254.886
2577	67	2026-05-22	257.971
2578	67	2026-05-23	259.488
2579	67	2026-05-24	267.474
2580	67	2026-05-25	272.199
2581	67	2026-05-26	279.648
2582	67	2026-05-27	284.448
2583	67	2026-05-28	285.063
2584	67	2026-05-29	288.464
2585	67	2026-05-30	292.555
2586	67	2026-05-31	294.151
2646	68	2026-05-01	161.251
2647	68	2026-05-02	170.352
2648	68	2026-05-03	174.376
2649	68	2026-05-04	179.838
2650	68	2026-05-05	182.714
2651	68	2026-05-06	188.884
2652	68	2026-05-07	190.181
2653	68	2026-05-08	191.628
2654	68	2026-05-09	197.429
2655	68	2026-05-10	207.006
2656	68	2026-05-11	213.637
2657	68	2026-05-12	219.031
2658	68	2026-05-13	223.089
2659	68	2026-05-14	225.807
2660	68	2026-05-15	230.606
2661	68	2026-05-16	239.442
2662	68	2026-05-17	247.862
2663	68	2026-05-18	252.633
2664	68	2026-05-19	262.476
2665	68	2026-05-20	268.805
2666	68	2026-05-21	273.428
2667	68	2026-05-22	281.767
2668	68	2026-05-23	288.712
2669	68	2026-05-24	289.946
2670	68	2026-05-25	297.274
2671	68	2026-05-26	299.742
2672	68	2026-05-27	301.109
2673	68	2026-05-28	308.153
2674	68	2026-05-29	309.977
2675	68	2026-05-30	312.134
2676	68	2026-05-31	317.640
2736	69	2026-05-01	591.924
2737	69	2026-05-02	599.572
2738	69	2026-05-03	601.819
2739	69	2026-05-04	604.674
2740	69	2026-05-05	612.225
2741	69	2026-05-06	617.547
2742	69	2026-05-07	623.158
2743	69	2026-05-08	625.098
2744	69	2026-05-09	630.574
2745	69	2026-05-10	639.907
2746	69	2026-05-11	644.952
2747	69	2026-05-12	647.111
2748	69	2026-05-13	652.485
2749	69	2026-05-14	653.108
2750	69	2026-05-15	660.389
2751	69	2026-05-16	667.750
2752	69	2026-05-17	669.593
2753	69	2026-05-18	679.107
2754	69	2026-05-19	684.220
2755	69	2026-05-20	689.475
2756	69	2026-05-21	694.813
2757	69	2026-05-22	702.565
2758	69	2026-05-23	707.151
2759	69	2026-05-24	713.334
2760	69	2026-05-25	715.818
2761	69	2026-05-26	716.060
2762	69	2026-05-27	723.411
2763	69	2026-05-28	725.785
2764	69	2026-05-29	732.163
2765	69	2026-05-30	736.279
2766	69	2026-05-31	744.414
2826	70	2026-05-01	630.717
2827	70	2026-05-02	632.638
2828	70	2026-05-03	635.961
2829	70	2026-05-04	638.775
2830	70	2026-05-05	641.290
2831	70	2026-05-06	651.187
2832	70	2026-05-07	657.376
2833	70	2026-05-08	663.291
2834	70	2026-05-09	665.386
2835	70	2026-05-10	672.284
2836	70	2026-05-11	682.104
2837	70	2026-05-12	682.349
2838	70	2026-05-13	686.314
2839	70	2026-05-14	689.545
2840	70	2026-05-15	696.438
2841	70	2026-05-16	702.209
2842	70	2026-05-17	709.440
2843	70	2026-05-18	719.439
2844	70	2026-05-19	724.864
2845	70	2026-05-20	729.404
2846	70	2026-05-21	736.468
2847	70	2026-05-22	741.120
2848	70	2026-05-23	748.040
2849	70	2026-05-24	757.710
2850	70	2026-05-25	765.299
2851	70	2026-05-26	772.112
2852	70	2026-05-27	778.028
2853	70	2026-05-28	783.846
2854	70	2026-05-29	784.041
2855	70	2026-05-30	793.239
2856	70	2026-05-31	794.573
\.


--
-- TOC entry 5316 (class 0 OID 17371)
-- Dependencies: 235
-- Data for Name: fct_device_readings_2026_06; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_06 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
1507	55	2026-06-01	310.231
1508	55	2026-06-02	313.047
1509	55	2026-06-03	320.227
1510	55	2026-06-04	325.527
1511	55	2026-06-05	331.856
1512	55	2026-06-06	338.371
1513	55	2026-06-07	345.311
1514	55	2026-06-08	348.353
1515	55	2026-06-09	354.873
1516	55	2026-06-10	356.623
1517	55	2026-06-11	363.477
1518	55	2026-06-12	371.781
1519	55	2026-06-13	374.326
1520	55	2026-06-14	382.336
1521	55	2026-06-15	382.899
1522	55	2026-06-16	390.159
1523	55	2026-06-17	398.463
1524	55	2026-06-18	402.868
1525	55	2026-06-19	403.648
1526	55	2026-06-20	407.442
1527	55	2026-06-21	411.763
1528	55	2026-06-22	414.434
1529	55	2026-06-23	419.736
1530	55	2026-06-24	424.580
1531	55	2026-06-25	431.550
1532	55	2026-06-26	435.733
1533	55	2026-06-27	436.479
1534	55	2026-06-28	437.346
1535	55	2026-06-29	444.912
1597	56	2026-06-01	311.207
1598	56	2026-06-02	313.384
1599	56	2026-06-03	319.611
1600	56	2026-06-04	328.458
1601	56	2026-06-05	330.061
1602	56	2026-06-06	338.644
1603	56	2026-06-07	346.855
1604	56	2026-06-08	350.437
1605	56	2026-06-09	359.624
1606	56	2026-06-10	363.471
1607	56	2026-06-11	368.050
1608	56	2026-06-12	374.256
1609	56	2026-06-13	384.079
1610	56	2026-06-14	387.930
1611	56	2026-06-15	391.564
1612	56	2026-06-16	396.730
1613	56	2026-06-17	399.910
1614	56	2026-06-18	400.708
1615	56	2026-06-19	407.009
1616	56	2026-06-20	408.894
1617	56	2026-06-21	416.030
1618	56	2026-06-22	424.170
1619	56	2026-06-23	431.128
1620	56	2026-06-24	437.961
1621	56	2026-06-25	438.173
1622	56	2026-06-26	447.282
1623	56	2026-06-27	455.021
1624	56	2026-06-28	456.270
1625	56	2026-06-29	462.088
1687	57	2026-06-01	296.731
1688	57	2026-06-02	299.873
1689	57	2026-06-03	300.895
1690	57	2026-06-04	308.452
1691	57	2026-06-05	312.121
1692	57	2026-06-06	319.388
1693	57	2026-06-07	327.755
1694	57	2026-06-08	332.147
1695	57	2026-06-09	339.201
1696	57	2026-06-10	344.664
1697	57	2026-06-11	351.016
1698	57	2026-06-12	354.196
1699	57	2026-06-13	359.375
1700	57	2026-06-14	368.809
1701	57	2026-06-15	374.579
1702	57	2026-06-16	375.748
1703	57	2026-06-17	383.225
1704	57	2026-06-18	384.444
1705	57	2026-06-19	385.356
1706	57	2026-06-20	388.008
1707	57	2026-06-21	397.704
1708	57	2026-06-22	398.059
1709	57	2026-06-23	407.804
1710	57	2026-06-24	409.735
1711	57	2026-06-25	416.863
1712	57	2026-06-26	426.689
1713	57	2026-06-27	431.805
1714	57	2026-06-28	441.642
1715	57	2026-06-29	443.410
1777	58	2026-06-01	289.711
1778	58	2026-06-02	294.165
1779	58	2026-06-03	295.673
1780	58	2026-06-04	301.407
1781	58	2026-06-05	307.861
1782	58	2026-06-06	317.506
1783	58	2026-06-07	327.080
1784	58	2026-06-08	330.997
1785	58	2026-06-09	338.791
1786	58	2026-06-10	343.251
1787	58	2026-06-11	345.502
1788	58	2026-06-12	354.461
1789	58	2026-06-13	359.905
1790	58	2026-06-14	365.990
1791	58	2026-06-15	375.391
1792	58	2026-06-16	378.514
1793	58	2026-06-17	380.966
1794	58	2026-06-18	383.543
1795	58	2026-06-19	388.102
1796	58	2026-06-20	392.914
1797	58	2026-06-21	398.475
1798	58	2026-06-22	404.275
1799	58	2026-06-23	409.924
1800	58	2026-06-24	414.348
1801	58	2026-06-25	422.780
1802	58	2026-06-26	432.780
1803	58	2026-06-27	439.667
1804	58	2026-06-28	448.246
1805	58	2026-06-29	457.609
1867	59	2026-06-01	296.441
1868	59	2026-06-02	301.723
1869	59	2026-06-03	306.950
1870	59	2026-06-04	316.855
1871	59	2026-06-05	321.796
1872	59	2026-06-06	323.509
1873	59	2026-06-07	331.931
1874	59	2026-06-08	335.878
1875	59	2026-06-09	340.968
1876	59	2026-06-10	349.079
1877	59	2026-06-11	354.035
1878	59	2026-06-12	362.339
1879	59	2026-06-13	369.432
1880	59	2026-06-14	376.483
1881	59	2026-06-15	384.067
1882	59	2026-06-16	390.461
1883	59	2026-06-17	400.201
1884	59	2026-06-18	409.647
1885	59	2026-06-19	415.159
1886	59	2026-06-20	417.210
1887	59	2026-06-21	419.768
1888	59	2026-06-22	429.001
1889	59	2026-06-23	433.989
1890	59	2026-06-24	438.780
1891	59	2026-06-25	447.815
1892	59	2026-06-26	450.062
1893	59	2026-06-27	458.882
1894	59	2026-06-28	459.277
1895	59	2026-06-29	463.767
1957	60	2026-06-01	333.143
1958	60	2026-06-02	338.641
1959	60	2026-06-03	348.031
1960	60	2026-06-04	352.208
1961	60	2026-06-05	361.869
1962	60	2026-06-06	364.255
1963	60	2026-06-07	373.992
1964	60	2026-06-08	379.730
1965	60	2026-06-09	382.321
1966	60	2026-06-10	390.691
1967	60	2026-06-11	396.783
1968	60	2026-06-12	404.829
1969	60	2026-06-13	406.863
1970	60	2026-06-14	411.630
1971	60	2026-06-15	414.839
1972	60	2026-06-16	421.031
1973	60	2026-06-17	426.220
1974	60	2026-06-18	429.236
1975	60	2026-06-19	429.949
1976	60	2026-06-20	431.310
1977	60	2026-06-21	431.486
1978	60	2026-06-22	432.944
1979	60	2026-06-23	437.732
1980	60	2026-06-24	442.200
1981	60	2026-06-25	451.698
1982	60	2026-06-26	459.743
1983	60	2026-06-27	464.831
1984	60	2026-06-28	467.135
1985	60	2026-06-29	469.432
2047	61	2026-06-01	320.048
2048	61	2026-06-02	322.043
2049	61	2026-06-03	328.611
2050	61	2026-06-04	330.223
2051	61	2026-06-05	334.607
2052	61	2026-06-06	339.806
2053	61	2026-06-07	342.032
2054	61	2026-06-08	349.578
2055	61	2026-06-09	354.547
2056	61	2026-06-10	359.331
2057	61	2026-06-11	367.138
2058	61	2026-06-12	374.983
2059	61	2026-06-13	380.880
2060	61	2026-06-14	386.841
2061	61	2026-06-15	388.237
2062	61	2026-06-16	396.386
2063	61	2026-06-17	403.737
2064	61	2026-06-18	404.093
2065	61	2026-06-19	408.758
2066	61	2026-06-20	410.815
2067	61	2026-06-21	413.831
2068	61	2026-06-22	421.231
2069	61	2026-06-23	430.454
2070	61	2026-06-24	431.135
2071	61	2026-06-25	437.444
2072	61	2026-06-26	442.515
2073	61	2026-06-27	442.912
2074	61	2026-06-28	443.103
2075	61	2026-06-29	449.364
2137	62	2026-06-01	297.663
2138	62	2026-06-02	302.490
2139	62	2026-06-03	310.703
2140	62	2026-06-04	312.022
2141	62	2026-06-05	318.401
2142	62	2026-06-06	321.202
2143	62	2026-06-07	322.985
2144	62	2026-06-08	326.318
2145	62	2026-06-09	332.979
2146	62	2026-06-10	335.505
2147	62	2026-06-11	341.606
2148	62	2026-06-12	344.111
2149	62	2026-06-13	348.622
2150	62	2026-06-14	353.325
2151	62	2026-06-15	353.499
2152	62	2026-06-16	358.591
2153	62	2026-06-17	364.833
2154	62	2026-06-18	366.782
2155	62	2026-06-19	373.427
2156	62	2026-06-20	381.606
2157	62	2026-06-21	389.255
2158	62	2026-06-22	393.596
2159	62	2026-06-23	394.134
2160	62	2026-06-24	398.887
2161	62	2026-06-25	404.213
2162	62	2026-06-26	408.431
2163	62	2026-06-27	411.039
2164	62	2026-06-28	416.893
2165	62	2026-06-29	418.452
2227	63	2026-06-01	340.800
2228	63	2026-06-02	346.173
2229	63	2026-06-03	348.407
2230	63	2026-06-04	348.935
2231	63	2026-06-05	357.186
2232	63	2026-06-06	362.467
2233	63	2026-06-07	362.629
2234	63	2026-06-08	370.346
2235	63	2026-06-09	379.755
2236	63	2026-06-10	385.585
2237	63	2026-06-11	393.454
2238	63	2026-06-12	393.804
2239	63	2026-06-13	399.513
2240	63	2026-06-14	401.741
2241	63	2026-06-15	404.058
2242	63	2026-06-16	408.379
2243	63	2026-06-17	409.749
2244	63	2026-06-18	417.966
2245	63	2026-06-19	419.289
2246	63	2026-06-20	421.395
2247	63	2026-06-21	427.327
2248	63	2026-06-22	431.571
2249	63	2026-06-23	436.513
2250	63	2026-06-24	439.473
2251	63	2026-06-25	447.901
2252	63	2026-06-26	457.017
2253	63	2026-06-27	465.701
2254	63	2026-06-28	469.114
2255	63	2026-06-29	471.502
2317	64	2026-06-01	280.800
2318	64	2026-06-02	285.203
2319	64	2026-06-03	294.169
2320	64	2026-06-04	303.650
2321	64	2026-06-05	310.781
2322	64	2026-06-06	313.332
2323	64	2026-06-07	316.507
2324	64	2026-06-08	319.563
2325	64	2026-06-09	325.914
2326	64	2026-06-10	326.620
2327	64	2026-06-11	328.255
2328	64	2026-06-12	331.277
2329	64	2026-06-13	333.487
2330	64	2026-06-14	338.511
2331	64	2026-06-15	345.679
2332	64	2026-06-16	348.192
2333	64	2026-06-17	350.493
2334	64	2026-06-18	357.338
2335	64	2026-06-19	363.019
2336	64	2026-06-20	372.410
2337	64	2026-06-21	381.424
2338	64	2026-06-22	386.664
2339	64	2026-06-23	389.653
2340	64	2026-06-24	392.845
2341	64	2026-06-25	394.587
2342	64	2026-06-26	396.801
2343	64	2026-06-27	398.228
2344	64	2026-06-28	401.745
2345	64	2026-06-29	409.785
2407	65	2026-06-01	340.986
2408	65	2026-06-02	343.568
2409	65	2026-06-03	347.867
2410	65	2026-06-04	357.046
2411	65	2026-06-05	367.026
2412	65	2026-06-06	370.321
2413	65	2026-06-07	374.817
2414	65	2026-06-08	378.510
2415	65	2026-06-09	386.502
2416	65	2026-06-10	391.390
2417	65	2026-06-11	399.301
2418	65	2026-06-12	400.802
2419	65	2026-06-13	410.049
2420	65	2026-06-14	412.553
2421	65	2026-06-15	421.891
2422	65	2026-06-16	427.607
2423	65	2026-06-17	433.743
2424	65	2026-06-18	441.301
2425	65	2026-06-19	450.228
2426	65	2026-06-20	457.718
2427	65	2026-06-21	464.778
2428	65	2026-06-22	469.457
2429	65	2026-06-23	469.830
2430	65	2026-06-24	473.570
2431	65	2026-06-25	478.881
2432	65	2026-06-26	481.132
2433	65	2026-06-27	490.439
2434	65	2026-06-28	496.174
2435	65	2026-06-29	499.920
2497	66	2026-06-01	300.274
2498	66	2026-06-02	307.739
2499	66	2026-06-03	316.692
2500	66	2026-06-04	324.131
2501	66	2026-06-05	328.856
2502	66	2026-06-06	330.559
2503	66	2026-06-07	334.382
2504	66	2026-06-08	342.485
2505	66	2026-06-09	347.102
2506	66	2026-06-10	353.269
2507	66	2026-06-11	361.967
2508	66	2026-06-12	366.586
2509	66	2026-06-13	371.185
2510	66	2026-06-14	371.837
2511	66	2026-06-15	379.399
2512	66	2026-06-16	380.809
2513	66	2026-06-17	385.291
2514	66	2026-06-18	386.079
2515	66	2026-06-19	391.668
2516	66	2026-06-20	401.418
2517	66	2026-06-21	401.881
2518	66	2026-06-22	403.899
2519	66	2026-06-23	406.574
2520	66	2026-06-24	407.987
2521	66	2026-06-25	414.217
2522	66	2026-06-26	417.542
2523	66	2026-06-27	424.778
2524	66	2026-06-28	425.432
2525	66	2026-06-29	432.712
2587	67	2026-06-01	296.634
2588	67	2026-06-02	302.535
2589	67	2026-06-03	309.195
2590	67	2026-06-04	317.029
2591	67	2026-06-05	322.953
2592	67	2026-06-06	332.732
2593	67	2026-06-07	338.540
2594	67	2026-06-08	343.778
2595	67	2026-06-09	350.125
2596	67	2026-06-10	352.857
2597	67	2026-06-11	362.025
2598	67	2026-06-12	363.761
2599	67	2026-06-13	365.526
2600	67	2026-06-14	374.826
2601	67	2026-06-15	377.909
2602	67	2026-06-16	385.776
2603	67	2026-06-17	393.112
2604	67	2026-06-18	395.283
2605	67	2026-06-19	401.627
2606	67	2026-06-20	405.834
2607	67	2026-06-21	415.205
2608	67	2026-06-22	425.106
2609	67	2026-06-23	428.129
2610	67	2026-06-24	435.248
2611	67	2026-06-25	435.953
2612	67	2026-06-26	440.744
2613	67	2026-06-27	442.986
2614	67	2026-06-28	444.315
2615	67	2026-06-29	451.124
2677	68	2026-06-01	323.662
2678	68	2026-06-02	325.780
2679	68	2026-06-03	332.095
2680	68	2026-06-04	338.441
2681	68	2026-06-05	341.177
2682	68	2026-06-06	349.616
2683	68	2026-06-07	350.104
2684	68	2026-06-08	354.018
2685	68	2026-06-09	358.018
2686	68	2026-06-10	361.901
2687	68	2026-06-11	362.078
2688	68	2026-06-12	368.460
2689	68	2026-06-13	369.935
2690	68	2026-06-14	373.881
2691	68	2026-06-15	381.587
2692	68	2026-06-16	382.624
2693	68	2026-06-17	385.689
2694	68	2026-06-18	388.817
2695	68	2026-06-19	394.232
2696	68	2026-06-20	397.147
2697	68	2026-06-21	405.503
2698	68	2026-06-22	406.842
2699	68	2026-06-23	408.010
2700	68	2026-06-24	412.333
2701	68	2026-06-25	420.198
2702	68	2026-06-26	428.124
2703	68	2026-06-27	436.381
2704	68	2026-06-28	437.191
2705	68	2026-06-29	437.425
2767	69	2026-06-01	749.844
2768	69	2026-06-02	752.741
2769	69	2026-06-03	759.538
2770	69	2026-06-04	763.707
2771	69	2026-06-05	768.695
2772	69	2026-06-06	777.685
2773	69	2026-06-07	779.089
2774	69	2026-06-08	787.662
2775	69	2026-06-09	794.823
2776	69	2026-06-10	802.239
2777	69	2026-06-11	802.494
2778	69	2026-06-12	810.429
2779	69	2026-06-13	811.318
2780	69	2026-06-14	817.367
2781	69	2026-06-15	823.332
2782	69	2026-06-16	832.450
2783	69	2026-06-17	839.812
2784	69	2026-06-18	844.697
2785	69	2026-06-19	848.479
2786	69	2026-06-20	855.723
2787	69	2026-06-21	859.208
2788	69	2026-06-22	866.392
2789	69	2026-06-23	875.982
2790	69	2026-06-24	883.260
2791	69	2026-06-25	890.998
2792	69	2026-06-26	892.627
2793	69	2026-06-27	895.289
2794	69	2026-06-28	904.327
2795	69	2026-06-29	912.126
2857	70	2026-06-01	795.950
2858	70	2026-06-02	796.308
2859	70	2026-06-03	803.567
2860	70	2026-06-04	813.114
2861	70	2026-06-05	813.364
2862	70	2026-06-06	821.971
2863	70	2026-06-07	829.502
2864	70	2026-06-08	837.985
2865	70	2026-06-09	838.700
2866	70	2026-06-10	840.961
2867	70	2026-06-11	848.110
2868	70	2026-06-12	848.642
2869	70	2026-06-13	851.414
2870	70	2026-06-14	851.871
2871	70	2026-06-15	859.896
2872	70	2026-06-16	860.409
2873	70	2026-06-17	864.403
2874	70	2026-06-18	866.935
2875	70	2026-06-19	876.785
2876	70	2026-06-20	878.850
2877	70	2026-06-21	886.059
2878	70	2026-06-22	888.880
2879	70	2026-06-23	895.691
2880	70	2026-06-24	900.107
2881	70	2026-06-25	904.122
2882	70	2026-06-26	905.349
2883	70	2026-06-27	910.968
2884	70	2026-06-28	919.478
2885	70	2026-06-29	928.730
\.


--
-- TOC entry 5317 (class 0 OID 17385)
-- Dependencies: 236
-- Data for Name: fct_device_readings_2026_07; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.fct_device_readings_2026_07 (device_reading_id, installation_id, reading_date, reading_value) FROM stdin;
2886	55	2026-07-01	0.956
2887	55	2026-07-02	9.968
2888	55	2026-07-03	12.536
2889	55	2026-07-04	19.408
2890	55	2026-07-05	23.676
2891	56	2026-07-01	7.333
2892	56	2026-07-02	14.696
2893	56	2026-07-03	15.925
2894	56	2026-07-04	22.875
2895	56	2026-07-05	29.286
2896	57	2026-07-01	8.817
2897	57	2026-07-02	10.915
2898	57	2026-07-03	14.443
2899	57	2026-07-04	21.262
2900	57	2026-07-05	30.087
2901	58	2026-07-01	8.275
2902	58	2026-07-02	11.104
2903	58	2026-07-03	17.934
2904	58	2026-07-04	23.423
2905	58	2026-07-05	25.969
2906	59	2026-07-01	8.321
2907	59	2026-07-02	10.587
2908	59	2026-07-03	17.074
2909	59	2026-07-04	19.364
2910	59	2026-07-05	21.592
2911	60	2026-07-01	6.002
2912	60	2026-07-02	15.293
2913	60	2026-07-03	21.420
2914	60	2026-07-04	23.937
2915	60	2026-07-05	27.718
2916	61	2026-07-01	4.694
2917	61	2026-07-02	5.534
2918	61	2026-07-03	13.979
2919	61	2026-07-04	15.673
2920	61	2026-07-05	19.458
2921	62	2026-07-01	0.154
2922	62	2026-07-02	9.319
2923	62	2026-07-03	17.161
2924	62	2026-07-04	19.613
2925	62	2026-07-05	24.481
2926	63	2026-07-01	9.409
2927	63	2026-07-02	13.526
2928	63	2026-07-03	16.160
2929	63	2026-07-04	17.440
2930	63	2026-07-05	18.271
2931	64	2026-07-01	3.855
2932	64	2026-07-02	11.637
2933	64	2026-07-03	16.342
2934	64	2026-07-04	23.128
2935	64	2026-07-05	26.616
2936	65	2026-07-01	5.283
2937	65	2026-07-02	8.920
2938	65	2026-07-03	14.435
2939	65	2026-07-04	16.238
2940	65	2026-07-05	19.008
2941	66	2026-07-01	0.450
2942	66	2026-07-02	8.212
2943	66	2026-07-03	15.685
2944	66	2026-07-04	19.645
2945	66	2026-07-05	28.866
2946	67	2026-07-01	3.937
2947	67	2026-07-02	9.336
2948	67	2026-07-03	16.294
2949	67	2026-07-04	21.537
2950	67	2026-07-05	21.749
2951	68	2026-07-01	1.504
2952	68	2026-07-02	2.310
2953	68	2026-07-03	2.802
2954	68	2026-07-04	9.876
2955	68	2026-07-05	12.501
2956	69	2026-07-01	462.147
2957	69	2026-07-02	464.819
2958	69	2026-07-03	473.617
2959	69	2026-07-04	478.626
2960	69	2026-07-05	483.450
2961	70	2026-07-01	467.208
2962	70	2026-07-02	474.988
2963	70	2026-07-03	481.831
2964	70	2026-07-04	488.778
2965	70	2026-07-05	491.835
2966	71	2026-07-01	6.922
2967	71	2026-07-02	10.388
2968	71	2026-07-03	12.622
2969	71	2026-07-04	16.765
2970	71	2026-07-05	18.071
3566	55	2026-07-06	8.205
3567	55	2026-07-07	14.878
3568	55	2026-07-08	22.049
3569	55	2026-07-09	28.412
3570	55	2026-07-10	32.791
3571	55	2026-07-11	35.520
3572	55	2026-07-12	39.999
3573	55	2026-07-13	42.169
3574	55	2026-07-14	44.789
3575	55	2026-07-15	54.020
3576	55	2026-07-16	59.281
3577	55	2026-07-17	62.172
3578	55	2026-07-18	70.707
3579	55	2026-07-19	76.604
3580	55	2026-07-20	81.993
3581	55	2026-07-21	89.048
3582	55	2026-07-22	92.210
3583	55	2026-07-23	93.339
3584	55	2026-07-24	95.243
3585	55	2026-07-25	96.208
3586	55	2026-07-26	102.359
3587	55	2026-07-27	110.062
3588	55	2026-07-28	115.159
3589	55	2026-07-29	115.354
3590	55	2026-07-30	122.768
3591	56	2026-07-06	2.299
3592	56	2026-07-07	3.972
3593	56	2026-07-08	6.122
3594	56	2026-07-09	8.268
3595	56	2026-07-10	12.263
3596	56	2026-07-11	20.650
3597	56	2026-07-12	24.396
3598	56	2026-07-13	30.926
3599	56	2026-07-14	38.193
3600	56	2026-07-15	41.263
3601	56	2026-07-16	49.503
3602	56	2026-07-17	52.831
3603	56	2026-07-18	55.916
3604	56	2026-07-19	62.774
3605	56	2026-07-20	68.624
3606	56	2026-07-21	76.878
3607	56	2026-07-22	83.248
3608	56	2026-07-23	88.056
3609	56	2026-07-24	96.005
3610	56	2026-07-25	101.505
3611	56	2026-07-26	104.400
3612	56	2026-07-27	110.037
3613	56	2026-07-28	118.421
3614	56	2026-07-29	127.046
3615	56	2026-07-30	127.996
3616	58	2026-07-06	9.686
3617	58	2026-07-07	10.891
3618	58	2026-07-08	20.799
3619	58	2026-07-09	29.016
3620	58	2026-07-10	35.776
3621	58	2026-07-11	40.626
3622	58	2026-07-12	50.414
3623	58	2026-07-13	59.291
3624	58	2026-07-14	65.020
3625	58	2026-07-15	74.166
3626	58	2026-07-16	83.326
3627	58	2026-07-17	86.435
3628	58	2026-07-18	93.565
3629	58	2026-07-19	99.422
3630	58	2026-07-20	108.177
3631	58	2026-07-21	108.609
3632	58	2026-07-22	111.152
3633	58	2026-07-23	118.010
3634	58	2026-07-24	118.335
3635	58	2026-07-25	126.352
3636	58	2026-07-26	128.519
3637	58	2026-07-27	132.835
3638	58	2026-07-28	138.617
3639	58	2026-07-29	139.905
3640	58	2026-07-30	144.193
3641	59	2026-07-06	0.377
3642	59	2026-07-07	7.520
3643	59	2026-07-08	15.592
3644	59	2026-07-09	15.712
3645	59	2026-07-10	19.295
3646	59	2026-07-11	29.076
3647	59	2026-07-12	32.388
3648	59	2026-07-13	41.725
3649	59	2026-07-14	47.031
3650	59	2026-07-15	54.521
3651	59	2026-07-16	55.570
3652	59	2026-07-17	64.644
3653	59	2026-07-18	73.485
3654	59	2026-07-19	78.562
3655	59	2026-07-20	81.329
3656	59	2026-07-21	90.201
3657	59	2026-07-22	91.725
3658	59	2026-07-23	101.340
3659	59	2026-07-24	108.017
3660	59	2026-07-25	108.162
3661	59	2026-07-26	115.332
3662	59	2026-07-27	122.988
3663	59	2026-07-28	132.086
3664	59	2026-07-29	132.799
3665	59	2026-07-30	140.342
3666	60	2026-07-06	1.141
3667	60	2026-07-07	2.278
3668	60	2026-07-08	4.694
3669	60	2026-07-09	9.963
3670	60	2026-07-10	15.750
3671	60	2026-07-11	17.649
3672	60	2026-07-12	23.180
3673	60	2026-07-13	24.173
3674	60	2026-07-14	32.676
3675	60	2026-07-15	34.626
3676	60	2026-07-16	44.333
3677	60	2026-07-17	49.676
3678	60	2026-07-18	59.411
3679	60	2026-07-19	65.106
3680	60	2026-07-20	70.538
3681	60	2026-07-21	74.604
3682	60	2026-07-22	80.087
3683	60	2026-07-23	81.477
3684	60	2026-07-24	85.163
3685	60	2026-07-25	93.800
3686	60	2026-07-26	95.032
3687	60	2026-07-27	95.698
3688	60	2026-07-28	101.556
3689	60	2026-07-29	106.400
3690	60	2026-07-30	108.311
3691	61	2026-07-06	2.147
3692	61	2026-07-07	9.558
3693	61	2026-07-08	19.378
3694	61	2026-07-09	19.716
3695	61	2026-07-10	26.980
3696	61	2026-07-11	30.898
3697	61	2026-07-12	33.445
3698	61	2026-07-13	43.286
3699	61	2026-07-14	49.837
3700	61	2026-07-15	57.871
3701	61	2026-07-16	59.996
3702	61	2026-07-17	68.285
3703	61	2026-07-18	69.648
3704	61	2026-07-19	73.890
3705	61	2026-07-20	83.849
3706	61	2026-07-21	84.840
3707	61	2026-07-22	87.900
3708	61	2026-07-23	94.287
3709	61	2026-07-24	95.858
3710	61	2026-07-25	97.924
3711	61	2026-07-26	102.640
3712	61	2026-07-27	106.737
3713	61	2026-07-28	113.798
3714	61	2026-07-29	114.470
3715	61	2026-07-30	123.906
3716	62	2026-07-06	7.265
3717	62	2026-07-07	17.013
3718	62	2026-07-08	23.486
3719	62	2026-07-09	27.386
3720	62	2026-07-10	32.729
3721	62	2026-07-11	36.360
3722	62	2026-07-12	39.570
3723	62	2026-07-13	42.168
3724	62	2026-07-14	51.815
3725	62	2026-07-15	53.651
3726	62	2026-07-16	55.028
3727	62	2026-07-17	62.916
3728	62	2026-07-18	67.892
3729	62	2026-07-19	75.934
3730	62	2026-07-20	85.674
3731	62	2026-07-21	89.692
3732	62	2026-07-22	91.734
3733	62	2026-07-23	97.984
3734	62	2026-07-24	102.236
3735	62	2026-07-25	105.405
3736	62	2026-07-26	113.919
3737	62	2026-07-27	120.395
3738	62	2026-07-28	129.047
3739	62	2026-07-29	130.742
3740	62	2026-07-30	139.839
3741	63	2026-07-06	6.259
3742	63	2026-07-07	7.058
3743	63	2026-07-08	9.256
3744	63	2026-07-09	14.905
3745	63	2026-07-10	24.179
3746	63	2026-07-11	33.317
3747	63	2026-07-12	39.925
3748	63	2026-07-13	49.759
3749	63	2026-07-14	55.548
3750	63	2026-07-15	59.484
3751	63	2026-07-16	59.690
3752	63	2026-07-17	66.891
3753	63	2026-07-18	72.812
3754	63	2026-07-19	74.841
3755	63	2026-07-20	80.636
3756	63	2026-07-21	87.923
3757	63	2026-07-22	97.405
3758	63	2026-07-23	107.086
3759	63	2026-07-24	113.430
3760	63	2026-07-25	122.464
3761	63	2026-07-26	125.205
3762	63	2026-07-27	133.226
3763	63	2026-07-28	135.234
3764	63	2026-07-29	140.351
3765	63	2026-07-30	140.847
3766	64	2026-07-06	6.512
3767	64	2026-07-07	10.579
3768	64	2026-07-08	18.363
3769	64	2026-07-09	19.619
3770	64	2026-07-10	26.316
3771	64	2026-07-11	31.848
3772	64	2026-07-12	32.637
3773	64	2026-07-13	42.375
3774	64	2026-07-14	49.835
3775	64	2026-07-15	54.734
3776	64	2026-07-16	55.142
3777	64	2026-07-17	56.464
3778	64	2026-07-18	61.187
3779	64	2026-07-19	65.644
3780	64	2026-07-20	72.618
3781	64	2026-07-21	78.015
3782	64	2026-07-22	84.411
3783	64	2026-07-23	88.514
3784	64	2026-07-24	96.532
3785	64	2026-07-25	99.244
3786	64	2026-07-26	108.433
3787	64	2026-07-27	114.214
3788	64	2026-07-28	123.597
3789	64	2026-07-29	128.044
3790	64	2026-07-30	131.998
3791	65	2026-07-06	5.978
3792	65	2026-07-07	12.503
3793	65	2026-07-08	15.411
3794	65	2026-07-09	17.080
3795	65	2026-07-10	21.737
3796	65	2026-07-11	25.232
3797	65	2026-07-12	27.221
3798	65	2026-07-13	28.562
3799	65	2026-07-14	29.393
3800	65	2026-07-15	29.833
3801	65	2026-07-16	34.189
3802	65	2026-07-17	39.393
3803	65	2026-07-18	48.213
3804	65	2026-07-19	51.991
3805	65	2026-07-20	60.874
3806	65	2026-07-21	62.814
3807	65	2026-07-22	67.685
3808	65	2026-07-23	72.301
3809	65	2026-07-24	76.646
3810	65	2026-07-25	86.514
3811	65	2026-07-26	95.580
3812	65	2026-07-27	102.498
3813	65	2026-07-28	103.336
3814	65	2026-07-29	112.677
3815	65	2026-07-30	117.951
3816	66	2026-07-06	1.029
3817	66	2026-07-07	7.669
3818	66	2026-07-08	9.157
3819	66	2026-07-09	9.635
3820	66	2026-07-10	16.137
3821	66	2026-07-11	18.904
3822	66	2026-07-12	19.640
3823	66	2026-07-13	20.527
3824	66	2026-07-14	21.028
3825	66	2026-07-15	21.808
3826	66	2026-07-16	28.953
3827	66	2026-07-17	36.467
3828	66	2026-07-18	41.923
3829	66	2026-07-19	49.064
3830	66	2026-07-20	52.841
3831	66	2026-07-21	58.258
3832	66	2026-07-22	66.759
3833	66	2026-07-23	75.029
3834	66	2026-07-24	80.624
3835	66	2026-07-25	83.638
3836	66	2026-07-26	89.082
3837	66	2026-07-27	93.631
3838	66	2026-07-28	98.196
3839	66	2026-07-29	107.861
3840	66	2026-07-30	115.503
3841	67	2026-07-06	1.679
3842	67	2026-07-07	4.603
3843	67	2026-07-08	7.878
3844	67	2026-07-09	10.760
3845	67	2026-07-10	18.282
3846	67	2026-07-11	26.254
3847	67	2026-07-12	33.268
3848	67	2026-07-13	37.973
3849	67	2026-07-14	45.353
3850	67	2026-07-15	53.805
3851	67	2026-07-16	62.683
3852	67	2026-07-17	69.339
3853	67	2026-07-18	76.643
3854	67	2026-07-19	78.145
3855	67	2026-07-20	78.790
3856	67	2026-07-21	88.236
3857	67	2026-07-22	94.619
3858	67	2026-07-23	102.814
3859	67	2026-07-24	110.333
3860	67	2026-07-25	111.812
3861	67	2026-07-26	116.564
3862	67	2026-07-27	124.225
3863	67	2026-07-28	128.246
3864	67	2026-07-29	133.343
3865	67	2026-07-30	138.568
3866	68	2026-07-06	3.059
3867	68	2026-07-07	9.060
3868	68	2026-07-08	18.339
3869	68	2026-07-09	23.498
3870	68	2026-07-10	27.916
3871	68	2026-07-11	30.964
3872	68	2026-07-12	37.959
3873	68	2026-07-13	44.371
3874	68	2026-07-14	52.636
3875	68	2026-07-15	56.869
3876	68	2026-07-16	61.661
3877	68	2026-07-17	66.612
3878	68	2026-07-18	73.537
3879	68	2026-07-19	76.453
3880	68	2026-07-20	78.516
3881	68	2026-07-21	87.616
3882	68	2026-07-22	92.945
3883	68	2026-07-23	97.598
3884	68	2026-07-24	106.408
3885	68	2026-07-25	112.616
3886	68	2026-07-26	115.293
3887	68	2026-07-27	120.303
3888	68	2026-07-28	124.110
3889	68	2026-07-29	132.102
3890	68	2026-07-30	135.508
3891	69	2026-07-06	455.681
3892	69	2026-07-07	465.405
3893	69	2026-07-08	474.497
3894	69	2026-07-09	479.168
3895	69	2026-07-10	488.955
3896	69	2026-07-11	490.993
3897	69	2026-07-12	495.048
3898	69	2026-07-13	503.703
3899	69	2026-07-14	511.639
3900	69	2026-07-15	520.129
3901	69	2026-07-16	526.219
3902	69	2026-07-17	531.515
3903	69	2026-07-18	541.007
3904	69	2026-07-19	548.337
3905	69	2026-07-20	553.870
3906	69	2026-07-21	563.119
3907	69	2026-07-22	571.396
3908	69	2026-07-23	577.489
3909	69	2026-07-24	578.784
3910	69	2026-07-25	584.385
3911	69	2026-07-26	585.404
3912	69	2026-07-27	591.808
3913	69	2026-07-28	598.736
3914	69	2026-07-29	608.624
3915	69	2026-07-30	612.448
3916	70	2026-07-06	471.880
3917	70	2026-07-07	473.613
3918	70	2026-07-08	480.646
3919	70	2026-07-09	490.272
3920	70	2026-07-10	491.554
3921	70	2026-07-11	493.227
3922	70	2026-07-12	502.373
3923	70	2026-07-13	506.719
3924	70	2026-07-14	508.778
3925	70	2026-07-15	516.545
3926	70	2026-07-16	521.576
3927	70	2026-07-17	531.081
3928	70	2026-07-18	537.559
3929	70	2026-07-19	544.520
3930	70	2026-07-20	549.654
3931	70	2026-07-21	553.511
3932	70	2026-07-22	562.805
3933	70	2026-07-23	572.620
3934	70	2026-07-24	579.829
3935	70	2026-07-25	587.710
3936	70	2026-07-26	589.452
3937	70	2026-07-27	590.482
3938	70	2026-07-28	596.134
3939	70	2026-07-29	601.989
3940	70	2026-07-30	606.140
3941	88	2026-07-06	36.818
3942	88	2026-07-07	37.443
3943	88	2026-07-08	42.457
3944	88	2026-07-09	50.630
3945	88	2026-07-10	54.816
3946	88	2026-07-11	55.374
3947	88	2026-07-12	60.524
3948	88	2026-07-13	66.382
3949	88	2026-07-14	67.601
3950	88	2026-07-15	71.253
3951	88	2026-07-16	76.266
3952	88	2026-07-17	79.719
3953	88	2026-07-18	81.480
3954	88	2026-07-19	81.921
3955	88	2026-07-20	83.973
3956	88	2026-07-21	92.478
3957	88	2026-07-22	95.785
3958	88	2026-07-23	100.378
3959	88	2026-07-24	108.100
3960	88	2026-07-25	114.612
3961	88	2026-07-26	121.056
3962	88	2026-07-27	127.939
3963	88	2026-07-28	137.184
3964	88	2026-07-29	142.814
3965	88	2026-07-30	145.453
3966	89	2026-07-06	21.852
3967	89	2026-07-07	28.468
3968	89	2026-07-08	30.427
3969	89	2026-07-09	31.975
3970	89	2026-07-10	33.052
3971	89	2026-07-11	40.435
3972	89	2026-07-12	50.411
3973	89	2026-07-13	55.818
3974	89	2026-07-14	64.872
3975	89	2026-07-15	70.635
3976	89	2026-07-16	71.805
3977	89	2026-07-17	76.860
3978	89	2026-07-18	80.619
3979	89	2026-07-19	82.835
3980	89	2026-07-20	89.367
3981	89	2026-07-21	97.024
3982	89	2026-07-22	106.462
3983	89	2026-07-23	110.700
3984	89	2026-07-24	112.193
3985	89	2026-07-25	113.193
3986	89	2026-07-26	114.623
3987	89	2026-07-27	123.927
3988	89	2026-07-28	128.817
3989	89	2026-07-29	134.324
3990	89	2026-07-30	134.460
\.


--
-- TOC entry 5309 (class 0 OID 17241)
-- Dependencies: 227
-- Data for Name: t_device_installation; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.t_device_installation (device_installation_id, device_id, location_id, device_type_id, initial_value, start_date, end_date) FROM stdin;
55	3	1	3	0.000	2026-01-01	\N
56	4	1	4	0.000	2026-01-01	\N
58	6	2	2	0.000	2026-01-01	\N
59	7	2	3	0.000	2026-01-01	\N
60	8	2	4	0.000	2026-01-01	\N
61	9	3	1	0.000	2026-01-01	\N
62	10	3	2	0.000	2026-01-01	\N
63	11	3	3	0.000	2026-01-01	\N
64	12	3	4	0.000	2026-01-01	\N
65	13	4	1	0.000	2026-01-01	\N
66	14	4	2	0.000	2026-01-01	\N
67	15	4	3	0.000	2026-01-01	\N
68	16	4	4	0.000	2026-01-01	\N
53	1	1	1	0.000	2026-01-01	2026-03-31
69	1	5	2	455.483	2026-04-01	\N
54	2	1	2	0.000	2026-01-01	2026-03-31
70	2	1	1	466.266	2026-04-01	\N
57	5	2	1	0.000	2026-01-01	2026-07-05
88	5	7	1	30.087	2026-07-06	\N
71	19	1	2	0.000	2026-06-14	2026-07-05
89	19	2	1	18.071	2026-07-06	\N
\.


--
-- TOC entry 5303 (class 0 OID 16468)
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
-- TOC entry 5305 (class 0 OID 16482)
-- Dependencies: 223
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
-- TOC entry 5307 (class 0 OID 16493)
-- Dependencies: 225
-- Data for Name: t_dim_metering_device_type; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.t_dim_metering_device_type (device_type_id, device_type) FROM stdin;
1	Cold Water Meter
2	Hot Water Meter
3	Electricity Meter
4	Gas Meter
\.


--
-- TOC entry 5327 (class 0 OID 0)
-- Dependencies: 222
-- Name: seq_device_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_id', 19, true);


--
-- TOC entry 5328 (class 0 OID 0)
-- Dependencies: 226
-- Name: seq_device_installation_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_installation_id', 105, true);


--
-- TOC entry 5329 (class 0 OID 0)
-- Dependencies: 228
-- Name: seq_device_reading_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_reading_id', 3990, true);


--
-- TOC entry 5330 (class 0 OID 0)
-- Dependencies: 224
-- Name: seq_device_type_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_device_type_id', 4, true);


--
-- TOC entry 5331 (class 0 OID 0)
-- Dependencies: 220
-- Name: seq_location_id; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.seq_location_id', 13, true);


--
-- TOC entry 5129 (class 2606 OID 17289)
-- Name: fct_device_readings fct_device_readings_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings
    ADD CONSTRAINT fct_device_readings_pkey PRIMARY KEY (device_reading_id, reading_date);


--
-- TOC entry 5131 (class 2606 OID 17314)
-- Name: fct_device_readings_2026_01 fct_device_readings_2026_01_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_01
    ADD CONSTRAINT fct_device_readings_2026_01_pkey PRIMARY KEY (device_reading_id, reading_date);


--
-- TOC entry 5133 (class 2606 OID 17326)
-- Name: fct_device_readings_2026_02 fct_device_readings_2026_02_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_02
    ADD CONSTRAINT fct_device_readings_2026_02_pkey PRIMARY KEY (device_reading_id, reading_date);


--
-- TOC entry 5135 (class 2606 OID 17338)
-- Name: fct_device_readings_2026_03 fct_device_readings_2026_03_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_03
    ADD CONSTRAINT fct_device_readings_2026_03_pkey PRIMARY KEY (device_reading_id, reading_date);


--
-- TOC entry 5137 (class 2606 OID 17352)
-- Name: fct_device_readings_2026_04 fct_device_readings_2026_04_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_04
    ADD CONSTRAINT fct_device_readings_2026_04_pkey PRIMARY KEY (device_reading_id, reading_date);


--
-- TOC entry 5139 (class 2606 OID 17364)
-- Name: fct_device_readings_2026_05 fct_device_readings_2026_05_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_05
    ADD CONSTRAINT fct_device_readings_2026_05_pkey PRIMARY KEY (device_reading_id, reading_date);


--
-- TOC entry 5141 (class 2606 OID 17376)
-- Name: fct_device_readings_2026_06 fct_device_readings_2026_06_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_06
    ADD CONSTRAINT fct_device_readings_2026_06_pkey PRIMARY KEY (device_reading_id, reading_date);


--
-- TOC entry 5143 (class 2606 OID 17390)
-- Name: fct_device_readings_2026_07 fct_device_readings_2026_07_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.fct_device_readings_2026_07
    ADD CONSTRAINT fct_device_readings_2026_07_pkey PRIMARY KEY (device_reading_id, reading_date);


--
-- TOC entry 5123 (class 2606 OID 17253)
-- Name: t_device_installation reject_device_overlap; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT reject_device_overlap EXCLUDE USING gist (device_id WITH =, daterange(start_date, COALESCE(end_date, 'infinity'::date), '[]'::text) WITH &&);


--
-- TOC entry 5125 (class 2606 OID 17255)
-- Name: t_device_installation reject_location_type_overlap; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT reject_location_type_overlap EXCLUDE USING gist (location_id WITH =, device_type_id WITH =, daterange(start_date, COALESCE(end_date, 'infinity'::date), '[]'::text) WITH &&);


--
-- TOC entry 5127 (class 2606 OID 17251)
-- Name: t_device_installation t_device_installation_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_pkey PRIMARY KEY (device_installation_id);


--
-- TOC entry 5117 (class 2606 OID 16479)
-- Name: t_dim_location t_dim_location_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_location
    ADD CONSTRAINT t_dim_location_pkey PRIMARY KEY (location_id);


--
-- TOC entry 5119 (class 2606 OID 16491)
-- Name: t_dim_metering_device t_dim_metering_device_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device
    ADD CONSTRAINT t_dim_metering_device_pkey PRIMARY KEY (device_id);


--
-- TOC entry 5121 (class 2606 OID 16502)
-- Name: t_dim_metering_device_type t_dim_metering_device_type_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_dim_metering_device_type
    ADD CONSTRAINT t_dim_metering_device_type_pkey PRIMARY KEY (device_type_id);


--
-- TOC entry 5144 (class 0 OID 0)
-- Name: fct_device_readings_2026_01_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_01_pkey;


--
-- TOC entry 5145 (class 0 OID 0)
-- Name: fct_device_readings_2026_02_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_02_pkey;


--
-- TOC entry 5146 (class 0 OID 0)
-- Name: fct_device_readings_2026_03_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_03_pkey;


--
-- TOC entry 5147 (class 0 OID 0)
-- Name: fct_device_readings_2026_04_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_04_pkey;


--
-- TOC entry 5148 (class 0 OID 0)
-- Name: fct_device_readings_2026_05_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_05_pkey;


--
-- TOC entry 5149 (class 0 OID 0)
-- Name: fct_device_readings_2026_06_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_06_pkey;


--
-- TOC entry 5150 (class 0 OID 0)
-- Name: fct_device_readings_2026_07_pkey; Type: INDEX ATTACH; Schema: public; Owner: postgres
--

ALTER INDEX public.fct_device_readings_pkey ATTACH PARTITION public.fct_device_readings_2026_07_pkey;


--
-- TOC entry 5154 (class 2606 OID 17290)
-- Name: fct_device_readings fct_device_readings_installation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE public.fct_device_readings
    ADD CONSTRAINT fct_device_readings_installation_id_fkey FOREIGN KEY (installation_id) REFERENCES public.t_device_installation(device_installation_id) ON DELETE CASCADE;


--
-- TOC entry 5151 (class 2606 OID 17256)
-- Name: t_device_installation t_device_installation_device_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_device_id_fkey FOREIGN KEY (device_id) REFERENCES public.t_dim_metering_device(device_id) ON DELETE CASCADE;


--
-- TOC entry 5152 (class 2606 OID 17266)
-- Name: t_device_installation t_device_installation_device_type_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_device_type_id_fkey FOREIGN KEY (device_type_id) REFERENCES public.t_dim_metering_device_type(device_type_id) ON DELETE RESTRICT;


--
-- TOC entry 5153 (class 2606 OID 17261)
-- Name: t_device_installation t_device_installation_location_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.t_device_installation
    ADD CONSTRAINT t_device_installation_location_id_fkey FOREIGN KEY (location_id) REFERENCES public.t_dim_location(location_id) ON DELETE CASCADE;


-- Completed on 2026-06-14 02:23:17

--
-- PostgreSQL database dump complete
--

\unrestrict rnTbokuAOS2AQCN0dlcfiN4sS3VPjJkBWWx1nPTa5cjRQ9RpnmFs37l5ce6xM4N


CREATE EXTENSION IF NOT EXISTS btree_gist;


CREATE SEQUENCE SEQ_Device_installation_id
    START WITH 1
    INCREMENT BY 1;

CREATE TABLE T_DEVICE_INSTALLATION (
    Device_installation_id Int PRIMARY KEY DEFAULT nextval('SEQ_Device_installation_id'),
    Device_id INT REFERENCES T_DIM_METERING_DEVICE(Device_id) ON DELETE CASCADE,
    location_id INT REFERENCES T_DIM_LOCATION(location_id) ON DELETE CASCADE,
    Device_Type_id INT REFERENCES T_DIM_METERING_DEVICE_TYPE(Device_Type_id) ON DELETE RESTRICT,
    Initial_value NUMERIC(12, 3) NOT NULL DEFAULT 0.000,
    Start_date DATE NOT NULL,
    End_date DATE,
    
    CONSTRAINT reject_device_overlap EXCLUDE USING gist (
        Device_id WITH =,
        daterange(Start_date, COALESCE(End_date, 'infinity'), '[]') WITH &&
    ),
    
    CONSTRAINT reject_location_type_overlap EXCLUDE USING gist (
        location_id WITH =,
        Device_Type_id WITH =,
        daterange(Start_date, COALESCE(End_date, 'infinity'), '[]') WITH &&
    ),
    
    CONSTRAINT chk_dates CHECK (End_date IS NULL OR End_date >= Start_date)
);

INSERT INTO T_DEVICE_INSTALLATION
(Device_id, location_id, Device_Type_id, Initial_value, Start_date, End_date)
VALUES
(1, 1, 1, 0.000, '2026.01.01', null),
(2, 1, 2, 0.000, '2026.01.01', null),
(3, 1, 3, 0.000, '2026.01.01', null),
(4, 1, 4, 0.000, '2026.01.01', null),

(5, 2, 1, 0.000, '2026.01.01', null),
(6, 2, 2, 0.000, '2026.01.01', null),
(7, 2, 3, 0.000, '2026.01.01', null),
(8, 2, 4, 0.000, '2026.01.01', null),

(9,  3, 1, 0.000, '2026.01.01', null),
(10, 3, 2, 0.000, '2026.01.01', null),
(11, 3, 3, 0.000, '2026.01.01', null),
(12, 3, 4, 0.000, '2026.01.01', null),

(13,  4, 1, 0.000, '2026.01.01', null),
(14, 4, 2, 0.000, '2026.01.01', null),
(15, 4, 3, 0.000, '2026.01.01', null),
(16, 4, 4, 0.000, '2026.01.01', null);
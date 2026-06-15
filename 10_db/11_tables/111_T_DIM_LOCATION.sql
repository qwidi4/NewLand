CREATE SEQUENCE SEQ_LOCATION_ID
    START WITH 1
    INCREMENT BY 1;

	
CREATE TABLE T_DIM_LOCATION (
    location_id Int PRIMARY KEY DEFAULT nextval('SEQ_LOCATION_ID'),
    City Varchar NOT NULL,
	Street Varchar NOT NULL,
	house_number VARCHAR NOT NULL, 
	flat_number Int
);

ALTER SEQUENCE SEQ_LOCATION_ID OWNED BY T_DIM_LOCATION.location_id;

INSERT INTO T_DIM_LOCATION(City, Street, house_number, flat_number)
VALUES ('Minsk', 'Nezavisimosty', '177', 1),
	   ('Minsk', 'Nezavisimosty', '34', 5),
	   ('Minsk', 'Lenina', '21', 82);

INSERT INTO T_DIM_LOCATION(City, Street, house_number, flat_number) VALUES
('Minsk', 'Nezavisimosty', '177', 2),
('Minsk', 'Nezavisimosty', '177', 3),
('Minsk', 'Nezavisimosty', '177', 4),
('Minsk', 'Lenina', '21', 10),
('Minsk', 'Lenina', '21', 15),
('Minsk', 'Pushkina', '5', 1),
('Minsk', 'Pushkina', '5', 2),
('Minsk', 'Pushkina', '5', 3),
('Minsk', 'Pobediteley', '12', 45),
('Grodno', 'Sovetskaya', '8', 12);
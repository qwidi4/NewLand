CREATE OR REPLACE PROCEDURE SP_REGISTER_DEVICE_INSTALLATION(
    p_device_id INT,
    p_location_id INT,
    p_device_type_id INT
)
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
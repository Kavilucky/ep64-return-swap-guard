-- Эп. 64: приёмка возвратов интернет-магазина электроники. Серийный номер, вес, пломба, замок на повтор.
-- Все заказы, серийные номера, веса и цены ниже выдуманы (пример). Деньги хранятся в копейках целым числом.
-- Шаблон НЕ переводит деньги: он хранит статус возврата, а выплату делает человек в вашей платёжной системе.

-- Приводим серийный номер к одному виду: верхний регистр, похожие кириллические буквы заменены латинскими, без пробелов и дефисов.
CREATE FUNCTION norm_serial(p text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT regexp_replace(translate(upper(coalesce(p, '')), 'АВЕКМНОРСТУХ', 'ABEKMHOPCTYX'), '[^A-Z0-9]', '', 'g')
$$;

-- Реестр отгрузок: что, кому и с каким весом уехало.
CREATE TABLE shipments (
  id            bigserial PRIMARY KEY,
  order_id      text NOT NULL CHECK (order_id ~ '^[A-Z0-9-]{3,32}$'),
  serial_no     text NOT NULL CHECK (serial_no ~ '^[A-Z0-9]{4,40}$'),   -- в нормализованном виде
  product       text NOT NULL,
  price_kopeks  bigint NOT NULL CHECK (price_kopeks > 0),
  weight_g      int NOT NULL CHECK (weight_g > 0),                      -- вес упакованной коробки при отгрузке
  tolerance_g   int NOT NULL DEFAULT 15 CHECK (tolerance_g BETWEEN 0 AND 500),
  shipped_on    date NOT NULL DEFAULT current_date,
  UNIQUE (order_id, serial_no)
);

CREATE TABLE returns (
  id              bigserial PRIMARY KEY,
  order_id        text NOT NULL,
  serial_no       text NOT NULL,
  status          text NOT NULL DEFAULT 'CHECKING'
                  CHECK (status IN ('CHECKING', 'HOLD', 'CHECKS_PASSED', 'APPROVED', 'REJECTED', 'RELEASED')),
  serial_ok       boolean,      -- NULL: ещё не проверено; результат пишется один раз
  weight_return_g int,
  weight_ok       boolean,
  seal_ok         boolean,
  created_by      bigint NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  decided_by      bigint,
  decision_note   text NOT NULL DEFAULT '',
  FOREIGN KEY (order_id, serial_no) REFERENCES shipments (order_id, serial_no),
  -- Замок 1: пара «серийный номер + заказ» может быть в возврате только один раз.
  UNIQUE (serial_no, order_id)
);

-- Замок 2: тот же серийный номер по ДРУГОЙ накладной тоже не принимается, пока менеджер не снимет замок (/release).
CREATE UNIQUE INDEX returns_one_active_serial ON returns (serial_no) WHERE status <> 'RELEASED';

-- Журнал: попытки повтора, результаты проверок, решения.
CREATE TABLE return_events (
  id         bigserial PRIMARY KEY,
  return_id  bigint REFERENCES returns(id),
  order_id   text NOT NULL DEFAULT '',
  serial_no  text NOT NULL DEFAULT '',
  event      text NOT NULL,
  detail     text NOT NULL DEFAULT '',
  file_id    text NOT NULL DEFAULT '',   -- идентификатор фото в Telegram
  actor      bigint NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- Пересчёт статуса после очередной проверки. Деньги разблокируются только статусом CHECKS_PASSED и решением менеджера.
CREATE FUNCTION evaluate_return(p_id bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r returns%ROWTYPE; v_status text;
BEGIN
  SELECT * INTO r FROM returns WHERE id = p_id FOR UPDATE;
  IF r.status IN ('CHECKING', 'HOLD', 'CHECKS_PASSED') THEN
    v_status := CASE
      WHEN r.serial_ok IS FALSE OR r.weight_ok IS FALSE OR r.seal_ok IS FALSE THEN 'HOLD'
      WHEN r.serial_ok AND r.weight_ok AND r.seal_ok THEN 'CHECKS_PASSED'
      ELSE 'CHECKING' END;
    UPDATE returns SET status = v_status WHERE id = p_id;
  ELSE
    v_status := r.status;
  END IF;
  SELECT * INTO r FROM returns WHERE id = p_id;
  RETURN jsonb_build_object('ok', true, 'return_id', r.id, 'order_id', r.order_id, 'serial_no', r.serial_no, 'status', v_status,
    'serial_ok', r.serial_ok, 'weight_ok', r.weight_ok, 'seal_ok', r.seal_ok);
END $$;

-- Открыть возврат по номеру заказа. Повтор серийного номера получает RETURN_LOCKED и попадает в журнал.
CREATE FUNCTION open_return(p_order text, p_serial text, p_actor bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE s record; n int; v_id bigint; v_other record;
BEGIN
  SELECT count(*) INTO n FROM shipments
    WHERE order_id = upper(p_order) AND (coalesce(p_serial, '') = '' OR serial_no = norm_serial(p_serial));
  IF n = 0 THEN
    INSERT INTO return_events (order_id, serial_no, event, actor)
    VALUES (upper(p_order), norm_serial(p_serial), 'UNKNOWN_ORDER', p_actor);
    RETURN jsonb_build_object('ok', false, 'status', 'UNKNOWN', 'reason', 'такого заказа или серийного номера нет в отгрузках');
  END IF;
  IF n > 1 THEN RETURN jsonb_build_object('ok', false, 'status', 'AMBIGUOUS', 'reason', 'в заказе несколько приборов: /return ЗАКАЗ СЕРИЙНЫЙ'); END IF;
  SELECT * INTO s FROM shipments
    WHERE order_id = upper(p_order) AND (coalesce(p_serial, '') = '' OR serial_no = norm_serial(p_serial));
  BEGIN
    INSERT INTO returns (order_id, serial_no, created_by) VALUES (s.order_id, s.serial_no, p_actor) RETURNING id INTO v_id;
  EXCEPTION WHEN unique_violation THEN
    SELECT id, order_id, status INTO v_other FROM returns
      WHERE serial_no = s.serial_no AND (status <> 'RELEASED' OR order_id = s.order_id)
      ORDER BY (status <> 'RELEASED') DESC, id DESC LIMIT 1;
    INSERT INTO return_events (return_id, order_id, serial_no, event, detail, actor)
    VALUES (v_other.id, s.order_id, s.serial_no, 'RETURN_LOCKED', 'уже есть возврат ' || v_other.id || ' по заказу ' || v_other.order_id, p_actor);
    RETURN jsonb_build_object('ok', false, 'status', 'RETURN_LOCKED', 'order_id', s.order_id, 'serial_no', s.serial_no,
      'other_return_id', v_other.id, 'other_order_id', v_other.order_id);
  END;
  INSERT INTO return_events (return_id, order_id, serial_no, event, actor) VALUES (v_id, s.order_id, s.serial_no, 'OPENED', p_actor);
  RETURN jsonb_build_object('ok', true, 'status', 'CHECKING', 'return_id', v_id, 'order_id', s.order_id, 'serial_no', s.serial_no,
    'product', s.product);
END $$;

-- Записать одну проверку. p_kind: serial | weight | seal. Результат пишется один раз: переснять «до совпадения» нельзя.
-- Пустое значение (модель не прочитала, пломбу не разобрать) не записывается: можно прислать фото ещё раз.
CREATE FUNCTION record_check(p_id bigint, p_kind text, p_value text, p_file text, p_actor bigint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r returns%ROWTYPE; s shipments%ROWTYPE; v_ok boolean; v_detail text;
BEGIN
  SELECT * INTO r FROM returns WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'возврат не найден'); END IF;
  IF r.status NOT IN ('CHECKING', 'HOLD') THEN RETURN jsonb_build_object('ok', false, 'reason', 'возврат уже в статусе ' || r.status); END IF;
  SELECT * INTO s FROM shipments WHERE order_id = r.order_id AND serial_no = r.serial_no;
  IF p_kind = 'serial' THEN
    IF r.serial_ok IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'серийный номер уже проверен'); END IF;
    IF length(norm_serial(p_value)) < 4 THEN RETURN jsonb_build_object('ok', false, 'reason', 'номер не прочитан, переснимите крупнее'); END IF;
    v_ok := norm_serial(p_value) = r.serial_no;
    v_detail := 'на фото ' || norm_serial(p_value) || ', отгружен ' || r.serial_no;
    UPDATE returns SET serial_ok = v_ok WHERE id = p_id;
  ELSIF p_kind = 'weight' THEN
    IF r.weight_ok IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'вес уже записан, повторно не принимается'); END IF;
    IF coalesce(p_value, '') !~ '^[1-9][0-9]{0,5}$' THEN RETURN jsonb_build_object('ok', false, 'reason', 'вес укажите целым числом граммов'); END IF;
    v_ok := abs(p_value::int - s.weight_g) <= s.tolerance_g;
    v_detail := 'возврат ' || p_value || ' г, отгрузка ' || s.weight_g || ' г, допуск ' || s.tolerance_g || ' г';
    UPDATE returns SET weight_return_g = p_value::int, weight_ok = v_ok WHERE id = p_id;
  ELSIF p_kind = 'seal' THEN
    IF r.seal_ok IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'пломба уже проверена'); END IF;
    IF p_value NOT IN ('intact', 'broken') THEN RETURN jsonb_build_object('ok', false, 'reason', 'пломбу не разобрать, переснимите'); END IF;
    v_ok := p_value = 'intact';
    v_detail := CASE WHEN v_ok THEN 'модель: пломба цела' ELSE 'модель: пломба нарушена' END;
    UPDATE returns SET seal_ok = v_ok WHERE id = p_id;
  ELSE
    RETURN jsonb_build_object('ok', false, 'reason', 'неизвестная проверка');
  END IF;
  INSERT INTO return_events (return_id, order_id, serial_no, event, detail, file_id, actor)
  VALUES (p_id, r.order_id, r.serial_no, upper(p_kind) || CASE WHEN v_ok THEN '_OK' ELSE '_FAIL' END, v_detail, coalesce(p_file, ''), p_actor);
  RETURN evaluate_return(p_id) || jsonb_build_object('check', p_kind, 'check_ok', v_ok, 'detail', v_detail);
END $$;

-- Решение менеджера. approve: только после всех трёх проверок. override: ручное одобрение с обязательной причиной.
-- reject: отказ. release: снять замок с серийного номера (например, прибор вернулся на склад и продан снова).
CREATE FUNCTION decide_return(p_id bigint, p_action text, p_manager bigint, p_note text DEFAULT '') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r returns%ROWTYPE; v_status text;
BEGIN
  SELECT * INTO r FROM returns WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'возврат не найден'); END IF;
  IF p_action = 'approve' AND r.status = 'CHECKS_PASSED' THEN v_status := 'APPROVED';
  ELSIF p_action = 'override' AND r.status IN ('CHECKING', 'HOLD') AND length(trim(coalesce(p_note, ''))) >= 10 THEN v_status := 'APPROVED';
  ELSIF p_action = 'reject' AND r.status IN ('CHECKING', 'HOLD', 'CHECKS_PASSED') THEN v_status := 'REJECTED';
  ELSIF p_action = 'release' AND r.status IN ('APPROVED', 'REJECTED') THEN v_status := 'RELEASED';
  ELSE
    RETURN jsonb_build_object('ok', false, 'reason', 'действие «' || p_action || '» недоступно в статусе ' || r.status);
  END IF;
  UPDATE returns SET status = v_status, decided_by = p_manager, decision_note = coalesce(p_note, '') WHERE id = p_id;
  INSERT INTO return_events (return_id, order_id, serial_no, event, detail, actor)
  VALUES (p_id, r.order_id, r.serial_no, upper(p_action), coalesce(p_note, ''), p_manager);
  RETURN jsonb_build_object('ok', true, 'return_id', p_id, 'order_id', r.order_id, 'serial_no', r.serial_no, 'status', v_status);
END $$;

-- Выдуманные примеры. Замените своими отгрузками (импорт из учётной системы).
INSERT INTO shipments (order_id, serial_no, product, price_kopeks, weight_g) VALUES
  ('DEMO-0001', 'SN0000A', 'Автогаджет (пример)', 3500000, 640),
  ('DEMO-0002', 'SN0000A', 'Тот же прибор по второй накладной (пример)', 3500000, 640),
  ('DEMO-0003', 'SN0000B', 'Автогаджет (пример)', 3500000, 640);

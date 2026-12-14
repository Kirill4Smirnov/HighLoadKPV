-- PostgreSQL. Имена операций совпадают с CONTRACTS.
-- Токены проверяет control. SQL получает tenant_id из проверенной личности,
-- а не из пользовательского тела. Для операторов используется отдельный аккаунт.

CREATE TABLE domain_ownership (
    domain text PRIMARY KEY,
    tenant_id uuid NOT NULL,
    UNIQUE (domain, tenant_id)
);

CREATE TABLE fleet (
    pop_id text PRIMARY KEY,
    mode text NOT NULL DEFAULT 'enabled' CHECK (mode IN ('enabled', 'disabled')),
    state text NOT NULL DEFAULT 'catching_up'
        CHECK (state IN ('catching_up', 'serving', 'disabled')),
    session_id uuid,
    report_number bigint NOT NULL DEFAULT 0,
    applied_journal_id uuid,
    applied_version bigint NOT NULL DEFAULT 0,
    last_seen_at timestamptz
);

CREATE TABLE fleet_clock (
    id boolean PRIMARY KEY DEFAULT true CHECK (id),
    journal_id uuid NOT NULL DEFAULT gen_random_uuid(),
    head_version bigint NOT NULL DEFAULT 0,
    replay_floor bigint NOT NULL DEFAULT 0
);
INSERT INTO fleet_clock DEFAULT VALUES;

CREATE TABLE commands (
    version bigint PRIMARY KEY,
    operation_id uuid NOT NULL UNIQUE,
    tenant_id uuid NOT NULL,
    idempotency_key uuid NOT NULL,
    request_hash bytea NOT NULL,
    kind text NOT NULL CHECK (kind IN ('purge', 'config', 'popMode')),
    target text NOT NULL,
    payload jsonb NOT NULL,
    required_pops text[] NOT NULL,
    accepted_at timestamptz NOT NULL,
    completed_at timestamptz,
    UNIQUE (tenant_id, idempotency_key)
);
CREATE INDEX commands_pending ON commands (version) WHERE completed_at IS NULL;
CREATE INDEX commands_expiry ON commands (kind, accepted_at);

CREATE TABLE domain_configs (
    domain text PRIMARY KEY,
    tenant_id uuid NOT NULL,
    version bigint NOT NULL,
    payload jsonb NOT NULL,
    FOREIGN KEY (domain, tenant_id) REFERENCES domain_ownership (domain, tenant_id)
);

-- savePurge / saveConfig / savePopMode
-- Вызов целиком выполняется в одной транзакции. Блокировка строки fleet_clock
-- также используется syncPop: версия выдана только после commit предыдущей версии,
-- регистрация serving-точки и выбор её в required_pops имеют общий порядок.
CREATE FUNCTION save_command(
    actor uuid, idem uuid, fingerprint bytea, command_kind text,
    command_target text, command_payload jsonb
) RETURNS TABLE (operation_id uuid, version bigint, accepted_at timestamptz)
LANGUAGE plpgsql AS $$
DECLARE
    previous commands%ROWTYPE;
    next_version bigint;
    accepted timestamptz;
    operation uuid := gen_random_uuid();
    targets text[];
BEGIN
    PERFORM 1 FROM fleet_clock WHERE id FOR UPDATE;

    SELECT c.* INTO previous FROM commands c
    WHERE c.tenant_id = actor AND c.idempotency_key = idem;
    IF FOUND THEN
        IF previous.request_hash <> fingerprint THEN
            RAISE EXCEPTION 'Idempotency key conflict' USING ERRCODE = 'P0001';
        END IF;
        RETURN QUERY SELECT previous.operation_id, previous.version, previous.accepted_at;
        RETURN;
    END IF;

    IF command_kind IN ('config', 'purge') THEN
        PERFORM 1 FROM domain_ownership o
        WHERE o.domain = command_target AND o.tenant_id = actor FOR SHARE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Unknown domain' USING ERRCODE = 'P0002';
        END IF;
    ELSE
        PERFORM 1 FROM fleet f WHERE f.pop_id = command_target;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Unknown PoP' USING ERRCODE = 'P0002';
        END IF;
    END IF;

    accepted := clock_timestamp();
    SELECT ARRAY(
        SELECT f.pop_id FROM fleet f
        WHERE f.state = 'serving'
           OR (command_kind = 'popMode' AND f.pop_id = command_target)
        ORDER BY f.pop_id
    ) INTO targets;

    UPDATE fleet_clock SET head_version = head_version + 1
    WHERE id RETURNING head_version INTO next_version;

    INSERT INTO commands VALUES (next_version, operation, actor, idem, fingerprint,
        command_kind, command_target, command_payload, targets, accepted, NULL);

    IF command_kind = 'config' THEN
        INSERT INTO domain_configs VALUES (command_target, actor, next_version, command_payload)
        ON CONFLICT (domain) DO UPDATE
        SET version = EXCLUDED.version, payload = EXCLUDED.payload;
    ELSIF command_kind = 'popMode' THEN
        UPDATE fleet SET mode = command_payload->>'mode' WHERE pop_id = command_target;
    END IF;

    RETURN QUERY SELECT operation, next_version, accepted;
END;
$$;

PREPARE savePurge (uuid, uuid, bytea, text, jsonb) AS
SELECT * FROM save_command($1, $2, $3, 'purge', $4, $5);

PREPARE saveConfig (uuid, uuid, bytea, text, jsonb) AS
SELECT * FROM save_command($1, $2, $3, 'config', $4, $5);

PREPARE savePopMode (uuid, uuid, bytea, text, jsonb) AS
SELECT * FROM save_command($1, $2, $3, 'popMode', $4, $5);

PREPARE readOperation (uuid, uuid) AS
SELECT operation_id, version, accepted_at, completed_at FROM commands
WHERE tenant_id = $1 AND operation_id = $2
  AND accepted_at > now() - CASE WHEN kind = 'purge' THEN interval '30 days'
                                ELSE interval '1 year' END;

PREPARE readConfig (uuid, text) AS
SELECT c.version, c.payload - 'tlsPrivateKeyEnvelope' AS payload
FROM domain_configs c WHERE c.tenant_id = $1 AND c.domain = $2;

PREPARE readFleet AS
SELECT pop_id, mode,
    CASE WHEN last_seen_at IS NULL OR last_seen_at < clock_timestamp() - interval '3 seconds'
         THEN 'offline' ELSE state END AS state,
    last_seen_at, applied_version
FROM fleet ORDER BY pop_id;

-- syncPop: следующие запросы выполняются control в одной короткой транзакции.
-- Обычный serving-отчёт использует advanceServingPop и обновляет одну строку.
-- Смена допуска и сессии идёт через lockHead + advancePop/startPopSession.
-- Тем самым запись команды и смена множества serving упорядочены, а обычные
-- опросы разных точек не держат один общий lock до синхронного commit.
-- Страница снимка сама по себе не подтверждает версии.
PREPARE lockHead AS
SELECT journal_id, head_version, replay_floor FROM fleet_clock WHERE id FOR UPDATE;

-- Выдаётся control при регистрации нового экземпляра. Под lockHead меняем
-- сессию только после того, как прежний экземпляр прекратил принимать трафик.
-- Параметр $2 — ожидаемая прежняя сессия, $3 — новая.
PREPARE startPopSession (text, uuid, uuid) AS
UPDATE fleet SET session_id = $3, report_number = 0, applied_version = 0,
                 applied_journal_id = NULL, state = 'catching_up'
WHERE pop_id = $1 AND session_id IS NOT DISTINCT FROM $2 AND $3 IS DISTINCT FROM $2;

PREPARE advancePop (text, uuid, bigint, bigint, text, uuid) AS
UPDATE fleet AS f
SET report_number = $3,
    applied_journal_id = $6,
    applied_version = $4,
    state = CASE
        WHEN $5 = 'serving'
             AND ((f.state = 'serving' AND f.applied_journal_id = $6)
                  OR (f.mode = 'enabled' AND $4 = c.head_version)) THEN 'serving'
        WHEN $5 = 'disabled' THEN 'disabled'
        ELSE 'catching_up' END,
    last_seen_at = clock_timestamp()
FROM fleet_clock AS c
WHERE c.id AND c.journal_id = $6
  AND f.pop_id = $1 AND f.session_id = $2 AND f.report_number < $3
  AND $4 BETWEEN 0 AND c.head_version
  AND (f.applied_journal_id IS DISTINCT FROM $6 OR $4 >= f.applied_version);

-- Вызывать только для отчёта serving. При нуле строк control проверяет сессию
-- и журнал и либо отдаёт данные повторному опросу, либо идёт в медленный путь
-- для допуска точки. При устаревшем журнале возвращается 410.
PREPARE advanceServingPop (text, uuid, bigint, bigint, uuid) AS
UPDATE fleet AS f
SET report_number = $3,
    applied_version = $4,
    last_seen_at = clock_timestamp()
FROM fleet_clock AS c
WHERE c.id AND c.journal_id = $5
  AND f.pop_id = $1 AND f.session_id = $2 AND f.report_number < $3
  AND f.state = 'serving' AND f.applied_journal_id = $5
  AND $4 BETWEEN greatest(f.applied_version, c.replay_floor) AND c.head_version;

PREPARE readPopMode (text) AS
SELECT mode, state, session_id, applied_journal_id FROM fleet WHERE pop_id = $1;

-- Два одновременных ACK могут увидеть версии до commit друг друга.
-- Следующий опрос снова проверяет pending, пропущенная строка не теряется.
PREPARE finishReady AS
WITH ready AS (
    SELECT c.version
    FROM commands c CROSS JOIN fleet_clock AS clock
    WHERE clock.id AND c.completed_at IS NULL AND NOT EXISTS (
        SELECT 1 FROM unnest(c.required_pops) AS required(pop_id)
        LEFT JOIN fleet f ON f.pop_id = required.pop_id
        WHERE f.applied_journal_id IS DISTINCT FROM clock.journal_id
           OR f.applied_version < c.version
    )
    ORDER BY c.version LIMIT 64
    FOR UPDATE OF c SKIP LOCKED
)
UPDATE commands c SET completed_at = clock_timestamp()
FROM ready WHERE c.version = ready.version;

PREPARE readChanges (bigint) AS
SELECT version, kind, target, tenant_id, payload FROM commands
WHERE version > $1 ORDER BY version LIMIT 64;

PREPARE readSnapshot (text) AS
SELECT version, 'config' AS kind, domain AS target, tenant_id, payload
FROM domain_configs
WHERE domain > $1 ORDER BY domain LIMIT 64;

-- При региональном восстановлении после отключения записи на прежней базе,
-- до открытия API в новом регионе, под lockHead:
-- UPDATE fleet_clock SET journal_id = gen_random_uuid() WHERE id;
-- Журнал сменился, прежние ACK не считаются, но точки со state='serving'
-- по-прежнему входят в список целей новых команд, пока не подтвердят остановку.
--
-- Если журнал в запросе устарел или applied_version < replay_floor, возвращаем
-- 410 или страницу запрошенного снимка. canServe требует mode='enabled',
-- state='serving' и applied_journal_id текущего журнала.
-- control фиксирует head на первой странице снимка; последующие изменения
-- дочитываются с этой версии. На растущий ключ настроек переносится лишь более
-- новая версия. Точка становится serving только после догонки через advancePop.
-- Данные для Pg-аудита обслуживаются штатной задачей хранения: команды старше
-- 30/365 дней удаляются по kind/accepted_at, под lockHead в той же транзакции
-- replay_floor повышается до наибольшей удалённой версии. Результат завершения
-- записывается finishReady при следующем синке, даже если список targets пуст.

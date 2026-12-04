-- ClickHouse. LOGICAL DDL. В эксплуатации на каждом шарде используются
-- ReplicatedReplacingMergeTree и две реплики в РФ. Консистентные повторы
-- попадают на тот же шард: маршрутизация по hash(tenant_id, domain).
-- Все значения времени в UTC. Вставки подтверждаются с insert_quorum = 2.
CREATE TABLE request_raw (
    finished_at DateTime64(3, 'UTC'),
    request_id UUID,
    batch_id UUID,
    pop_id LowCardinality(String),
    tenant_id UUID,
    domain String,
    status UInt16,
    bytes_sent UInt64,
    ttfb_ms Nullable(UInt32),
    cache_path Enum8('hit' = 1, 'miss' = 2),
    outcome Enum8('complete' = 1, 'client_abort' = 2, 'server_abort' = 3)
)
ENGINE = ReplacingMergeTree
PARTITION BY toDate(finished_at)
ORDER BY (tenant_id, domain, finished_at, request_id)
TTL toDateTime(finished_at + INTERVAL 1 SECOND) + INTERVAL 30 DAY;

CREATE TABLE request_rollup (
    minute DateTime('UTC'),
    batch_id UUID,
    tenant_id UUID,
    domain String,
    status_class UInt8,
    requests UInt64,
    bytes UInt64,
    cache_hits UInt64,
    ttfb_ms_sum UInt64,
    ttfb_count UInt64
)
ENGINE = ReplacingMergeTree
PARTITION BY toYYYYMM(minute)
ORDER BY (tenant_id, domain, minute, status_class, batch_id)
TTL minute + INTERVAL 1 YEAR;

-- writeRaw: одна вставка на Kafka-пакет, все столбцы совпадают с таблицей.
-- writeRollup: одна вставка на Kafka-пакет, worker группирует его по минуте,
-- аккаунту, домену и классу статуса. ttfb_count считает запросы с первым
-- байтом, ttfb_ms_sum суммирует только их. Повтор той же вставки даёт те же ключи
-- и значения. Для разных шардов данные идут через точку входа аналитической БД;
-- ответ считается успешным только после вставки на всех затронутых шардах.
-- Драйвер подаёт данные форматом Native (при HTTP допустим JSONEachRow).
-- INSERT INTO request_raw FORMAT Native
-- INSERT INTO request_rollup FORMAT Native

-- queryStats: одну строку выдаём на класс статуса и час.
-- Нижняя и верхняя границы вычисляются control из параметра end.
-- На каждой реплике FINAL убирает дубли сразу, без ожидания фонового слияния.
WITH {start:DateTime('UTC')} AS start_utc, {end:DateTime('UTC')} AS end_utc
SELECT toStartOfHour(minute) AS hour,
       status_class AS statusClass,
       sum(requests) AS requests,
       sum(bytes) AS bytes,
       sum(cache_hits) AS cacheHits,
       sum(ttfb_ms_sum) / nullIf(sum(ttfb_count), 0) AS meanTtfbMs
FROM request_rollup FINAL
WHERE tenant_id = {tenant:UUID} AND domain = {domain:String}
  AND minute >= start_utc AND minute < end_utc
  AND minute >= now() - INTERVAL 1 YEAR
GROUP BY hour, status_class
ORDER BY hour, status_class;

-- TTL удаляет данные фоново. Сутки/месяцы целиком за сроком хранения можно
-- удалять штатной задачей. Запросы к сырым данным всегда фильтруют finished_at
-- по 30 суткам даже до физического удаления. TTL сырых данных округлён вверх
-- до секунды, чтобы не удалить запись с миллисекундами раньше срока.
-- Контроль фактического удаления описан в METRICS.

# ДЗ 4. Трафик, доставка и мониторинг CDN

Клиент отправляет команду очистки и получает `202`. Файлы в этот момент ещё могут оставаться в кэше. Поэтому для [сценария S3](2-architecture.md#s3-очистка-кэша) отдельно следим за ответом шлюза и за временем до подтверждения последней точки.

## MAPPING

[Шлюз и маршруты](../deploy/cloud/templates/routing.yaml) одинаковы в dev и prod. У шлюза ДЗ 3 метка `istio=ingressgateway`. Вместо TLS passthrough он завершает HTTPS, чтобы видеть метод, путь и статус. Два имени на одном IP разделяют клиентский API и опросы точек. В таблице A означает VirtualService `cdn-cloud-control`, B — `cdn-cloud-control-sync`. Время в мс. [Контракты](2-architecture.md#contracts) и [бюджеты](2-architecture.md#budget).

| Связь | Операция и идемпотентность | Бюджет / попытка × число / пауза | Ресурс и маршрут | timeout | retries |
| --- | --- | --- | --- | --- | --- |
| 2a | createPurge, да по ключу | 250 / 250 × 1 / нет | A · create-purge | 250ms | attempts: 0 |
| 2b | putConfig, да по ключу | 350 / 350 × 1 / нет | A · put-config | 350ms | attempts: 0 |
| 2c | setPopMode, да по ключу | 350 / 350 × 1 / нет | A · set-pop-mode | 350ms | attempts: 0 |
| 2d | getOperation, да | 350 / 350 × 1 / нет | A · get-operation | 350ms | attempts: 0 |
| 2e | getStats, да | 1 000 / 1 000 × 1 / нет | A · get-stats | 1s | attempts: 0 |
| 2f | getFleet, да | 350 / 350 × 1 / нет | A · get-fleet | 350ms | attempts: 0 |
| 2g | getConfig, да | 350 / 350 × 1 / нет | A · get-config | 350ms | attempts: 0 |
| 5, RTT ≤80 мс | syncEdge, да по номеру отчёта и курсору | 250 / 120 × 2 / 10 | B · sync-near | 250ms | attempts: 1, perTryTimeout: 120ms, retryOn: connect-failure,reset,503,504, backoff: 10ms |
| 5, RTT >80 мс | syncEdge, та же защита | 250 / 250 × 1 / нет | B · sync-distant | 250ms | attempts: 0 |

В 2a–2g повтор возможен только вручную, для записи с тем же ключом. У edge отключены автоповторы. При высоком RTT он отправляет `X-CDN-Link: distant`. Класс точки в [ApplicationSet](../deploy/argocd/pop.yaml) предварительный, его уточняют региональными пробами. Для ближней точки [Istio](https://istio.io/latest/docs/reference/config/networking/virtual-service/#HTTPRetry) может повторить запрос до ответа. Общий дедлайн клиента включает сеть, поэтому второй попытке может остаться меньше 120 мс.

До запуска в `istio-ingress` нужны секреты `cdn-api-tls` и `cdn-sync-tls`. Во втором есть CA точек. Шлюз проверяет сертификат, заменяет `X-Edge-Identity` его URI SAN и удаляет этот заголовок на публичных маршрутах. Control сверяет единственный URI с зарегистрированным popId. Порт 8080 доступен через `ISTIO_MUTUAL` только сервисному аккаунту шлюза. В namespace `cdn` действует `STRICT`, включая worker.

Вне mesh таймауты и повторы из BUDGET задают клиент раздачи (1), модуль edge для Unix-сокета и HTTPS к origin (3, 4), драйверы PostgreSQL и ClickHouse в control (6, 10), продюсер Kafka в edge (7), потребитель Kafka и клиент ClickHouse в worker (8, 9). Прямого HTTP-вызова между worker и control нет.

## POOL

[DestinationRule](../deploy/cloud/templates/routing.yaml) для control действует на каждом вызывающем прокси отдельно.

| Поле в trafficPolicy | Значение | Что происходит под нагрузкой |
| --- | --- | --- |
| loadBalancer.simple | LEAST_REQUEST | Из двух случайных реплик предпочтение получает менее занятая. Долгое чтение статистики снижает шанс получить следующий запрос. |
| connectionPool.tcp.maxConnections | 256 | Пул не открывает 257-е соединение. Для HTTP/1 очередь ограничена 64 запросами, при переполнении прокси отвечает 503. |
| outlierDetection.consecutive5xxErrors | 5 | После пяти 5xx подряд прокси может исключить реплику сначала на 30 с. Доля исключённых ограничена 33 %. |

## Доставка

[Проекты Argo CD](../deploy/argocd/projects.yaml) разрешают один репозиторий и конкретные пары кластер/namespace. Отдельные проекты выдают доступ к Telemetry в `istio-ingress` и к PodMonitor и PrometheusRule в `monitoring`. Кластерные ресурсы запрещены. Кластеры, пространства имён, секреты и CRD готовит оператор. Адреса кластеров условные. Для отслеживания ресурсов используем [аннотации Argo CD](https://argo-cd.readthedocs.io/en/stable/user-guide/resource_tracking/), чтобы сохранить метки релизов Helm.

- [Dev](../deploy/argocd/dev.yaml) следует за `homework-4`. Автосинхронизация удаляет устаревшие ресурсы и исправляет ручные изменения, чтобы проверять именно содержимое ветки.
- [Prod](../deploy/argocd/prod.yaml) фиксирует проверенный SHA для приложений и мониторинга. После проверки diff оператор синхронизирует облако и затем группы точек. Удаление подтверждает отдельно. Автоисправление выключено, чтобы сохранить аварийные изменения до разбора и переноса в Git.
- В prod чарт не задаёт `replicas` для control. Argo CD [пропускает поле при сравнении и синхронизации](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/#respect-ignore-differences-configs), HPA управляет 6–12 репликами. Аналогично у Lease точки сохраняется текущий владелец. Для остальных Deployment число реплик берём из Git.

## SCRAPE

Prometheus выбирает [PodMonitor](../monitoring/scrape/) и [PrometheusRule](../monitoring/rules/) с `release=monitoring`. Argo CD читает файлы верхнего уровня этих каталогов. Подкаталог `scrape/edge` приезжает с edge в `cdn-edge`, в prod по одному релизу в каждый из 20 кластеров. Там оператор ставит тот же kube-prometheus-stack с [локальными значениями](../infra/colo/monitoring-values.yaml). Метрики точки диагностические, живут до двух суток в emptyDir и могут пропасть при пересоздании пода.

| Источник | Ресурс | Namespace и селектор пода | Порт | Путь | interval |
| --- | --- | --- | --- | --- | --- |
| Входной Envoy | PodMonitor cdn-gateway | istio-ingress · istio=ingressgateway, app=ingress-gateway | http-envoy-prom (15090) | /stats/prometheus | 15s |
| control и его Envoy | PodMonitor cdn-cloud | cdn · instance=cdn-cloud, name=control | mesh-metrics (15020) | /stats/prometheus | 15s |
| stats-worker и его Envoy | PodMonitor cdn-cloud | cdn · instance=cdn-cloud, name=stats-worker | mesh-metrics (15020) | /stats/prometheus | 15s |
| edge | PodMonitor cdn-edge | cdn-edge · instance=cdn-edge, name=edge | health (8081) | /metrics | 15s |
| edge-cache | PodMonitor cdn-edge | cdn-edge · instance=cdn-edge, name=edge | cache-metrics (8082) | /metrics | 15s |

У `instance` и `name` префикс `app.kubernetes.io/`. [Агент Istio](https://istio.io/latest/docs/ops/integrations/prometheus/) забирает метрики приложений на 8081 внутри пода и объединяет их со своими. На служебном 15020 доступен общий ответ без сертификата. Отдельного опроса 8081 и 15090 этих подов нет. Публичный Service шлюза открывает только 443. В точках Istio отсутствует. В кратчайшее окно `rate[75s]` обычно входят пять измерений, при одном пропуске остаётся четыре.

## SLI

[Telemetry](../monitoring/gateway/telemetry.yaml) ставит метку по методу и шаблону пути. S3 означает POST очистки, S4 — настройки и точки, S3_S4 — общее чтение статуса. Для [A3](2-architecture.md#slo) нужны все три, для задержки очистки только S3. Статистика и синхронизация исключены. Вместо клиентских проб M2 берём `istio_requests_total` и `istio_request_duration_milliseconds_bucket` с `cdn_source="gateway", reporter="source"`. Шлюз не видит отказы до HTTP. В A3 учитываем 5xx, 429 и код 0 при обрыве, прочие 4xx исключаем.

| [НФТ](1-requirements.md) | SLO и окно | Бюджет ошибок по ДЗ 2 | Ряд в [monitoring/rules/purge.yaml](../monitoring/rules/purge.yaml) | Бакет | Алерт | Окна и порог | severity |
| --- | --- | --- | --- | --- | --- | --- | --- |
| A3 · доступность API | ≥99,9 % за календарный месяц | 0,1 %, 6 272 из 6 272 640 | `cdn:api:bad_ratio_month` | — | CdnApiAvailabilityFastBurn | 1 ч и 5 мин, >14,4× | page |
| L3 · p99 очистки ≤5 с | ≥99 % за 30 суток | 1 %, 25 920 из 2 592 000 | `cdn:purge_completion:slow_ratio30d`, на шлюзе `cdn:purge_gateway:slow_ratio30d` | 5 с, на шлюзе 5 000 мс | CdnPurgeLatencyFastBurn | 1 ч и 5 мин, >14,4× | page |

**Граница измерения.** Шлюз измеряет приём команды с таймаутом 250 мс. Его бакет 5 000 мс сам по себе пропустит зависшую очистку. Для L3 используем также гистограмму M6 из [METRICS](2-architecture.md#metrics). По контракту control учитывает каждую команду один раз, по последнему ACK либо как просроченную после 5 с, даже если ACK ещё нет. Образы приложений в ДЗ 3 условные, такую семантику нужно подтвердить при интеграции.

**Расчёт.** Сначала считаем скорость по каждому счётчику, потом суммируем реплики. Минутные значения взвешены трафиком. Для A3 каждой минуте присваиваем номер месяца по Москве. Из последних 31 суток берём только минуты с текущей меткой. В полночь последняя минута закрывает предыдущий месяц. Для L3 берём единицу минус отношение бакета порога к `+Inf`. Нулевой знаменатель не даёт результата. Пока история не накопилась, доступна только прошедшая часть окна.

Prometheus Operator загружает группу правил из `spec.groups`. Алерт требует превышения в обоих окнах одного показателя. При 14,4× за час тратится около 2 % бюджета 30 суток. Пороги равны 1,44 % ошибок и 14,4 % медленных операций. Уведомления принимает существующий Service `alertmanager` в `monitoring`, порт `web`.

## Хранение

В [prod](../infra/platform/monitoring-values-prod.yaml) вместо 7 суток храним 35. На каждую из двух реплик закладываем 100 000 рядов × 35 × 86 400 / 15 × 2 Б = 40,32 ГБ. С пятикратным запасом на WAL, индекс и рост получаем 201,6 ГБ. Это меньше лимита 250 GB и объёма PVC 300 ГиБ. При обновлении существующего кластера сначала расширяем оба PVC. В dev оставляем двое суток для проверки правил.

## Как проверить

Из корня репозитория запустить `bash scripts/check-platform.sh`. Нужны Terraform 1.13.5, Helm 3.19.0, kubeconform 0.7.0, istioctl 1.32.1, promtool 3.9.1, Ruby 2.6.10, Python 3.9.6, curl и tar. Скрипт использует сеть для загрузки провайдеров, чартов и схем. Доступ к кластеру и облачным ключам не нужен.

Скрипт проверяет формат и валидность обоих слоёв Terraform без backend, выполняет lint и рендер Helm, запускает анализ Istio и локально внедряет прокси из конфигурации istiod. Проверяет манифесты до и после инъекции в строгом режиме по [схемам Kubernetes 1.35.0](https://github.com/yannh/kubernetes-json-schema/tree/master/v1.35.0-standalone-strict). Для CRD берёт [OpenAPI Kubernetes](https://github.com/kubernetes/kubernetes/tree/v1.35.0/api/openapi-spec/v3), для пользовательских ресурсов извлекает схемы из Istio 1.32.1, kube-prometheus-stack 82.0.0 и [Argo CD 3.2.3](https://github.com/argoproj/argo-cd/tree/v3.2.3/manifests/crds). Для каждой из 20 точек отдельно проверяет параметры и рендер Helm. Затем сверяет маршруты с OpenAPI, права проектов с ресурсами и селекторы с подами, извлекает правила из `spec` и запускает `promtool check rules` и [тесты](../tests/operations.yaml).

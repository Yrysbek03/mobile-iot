# Лабораторная работа 4. REST API + FastAPI

**Цель.** Подключить приложение к реальному backend: типобезопасный клиент, пагинация телеметрии, обработка ошибок и ретраи.

Файлы этой лабы: результаты команд `*.txt` и `screenshots/` — рядом с этим отчётом (`docs/lab04/`).

## Что реализовано

- dio: base URL через --dart-define (Env), таймауты connect 10 с / receive 20 с / send 10 с; RedactingLogInterceptor скрывает Authorization, Cookie, пароли и токены.
- DTO на freezed + json_serializable: DeviceDto, TelemetryPointDto, TelemetryPageDto, ApiErrorDto; forward compatibility — неизвестный status → unknown (unknownEnumValue), id-число → строка, терпимый разбор показаний.
- Мапперы DTO → domain (DeviceMapper, TelemetryMapper); битые точки отбрасываются, а не роняют экран.
- DeviceRemoteDataSource: listDevices (ETag/If-None-Match), getDevice, getTelemetry(id, metric, from, to, agg, bucket, cursor, since), настройки, команды.
- ApiErrorMapper: 401/403/404/422(400,409)/429/5xx/сеть/таймаут → 6 классов AppFailure с request_id (заголовок X-Request-ID или тело) и UX-текстами.
- RetryInterceptor: только идемпотентные методы (GET/HEAD/OPTIONS/PUT/DELETE или Idempotency-Key), только сеть/429/5xx, экспоненциальный backoff + full jitter, уважает Retry-After.
- CircuitBreaker: 5 ошибок подряд → 30 с без запросов → half-open.
- DeviceRepositoryImpl + замена мока одной строкой в deviceRepositoryProvider (core/di/providers.dart).
- Экран истории: выбор периода и метрики, keyset-пагинация курсором, подгрузка при прокрутке, индикатор и ошибка следующей страницы.
- Тесты test/network — 15 (6 классов ошибок, DTO, ретраи с fake_async, POST не ретраится, circuit breaker, ETag, редакция логов).
- backend_patches: middleware X-Request-ID, ETag.
- scripts/experiments.py api-load — 200 запросов подряд, p50/p95.

## Как запустить и проверить

```bash
./run.sh app rest       # реальный backend (stand должен быть запущен)
./run.sh check          # тесты сетевого слоя
./run.sh token <email> <password> && ./run.sh exp api   # 200 запросов, p50/p95
```

## Сколько кода изменилось при смене транспорта

| Слой | Изменено |
|---|---|
| Виджеты (presentation/screens, widgets) | 0 файлов |
| Domain | 0 файлов |
| Регистрация в DI | 1 строка в core/di/providers.dart (deviceRepositoryProvider) |
| Добавлено новых классов (data/core) | DTO ×4, мапперы ×2, DeviceRemoteDataSource, DeviceRepositoryImpl, ApiErrorMapper, RetryInterceptor, CircuitBreaker(+Interceptor), RedactingLogInterceptor |

## Поведение при сбоях (проверено вручную)

| Сценарий | Что видит пользователь | Скриншот |
|---|---|---|
| Backend остановлен | «Нет связи с сервером…» + Повторить; при наличии кеша — баннер offline | [ЗАПОЛНИТЬ] |
| 404 | «Устройство не найдено…» | [ЗАПОЛНИТЬ] |
| 422 | «Проверьте поля: …» | [ЗАПОЛНИТЬ] |
| Медленная сеть | спиннер, затем таймаут «Сервер не ответил вовремя» | [ЗАПОЛНИТЬ] |

## Нагрузочная проверка и ETag

| Показатель | Значение |
|---|---|
| 200 запросов GET /devices: p50 / p95 | [ЗАПОЛНИТЬ] |
| ETag: доля ответов 304 | [ЗАПОЛНИТЬ] |
| ETag: сэкономлено байт | [ЗАПОЛНИТЬ] |

## Ответы на вопросы защиты

**1. Сколько файлов изменили при замене мока на REST?**

Виджеты и domain — 0. Изменилась одна строка выбора реализации в deviceRepositoryProvider. Остальное — новые классы в data/core. Так мало, потому что UI зависит от интерфейса DeviceRepository, а не от транспорта (архитектура Lab 3).

**2. Почему keyset-пагинация, а не offset?**

Телеметрия постоянно дописывается: при offset новые строки сдвигают страницы (дубли и пропуски), а OFFSET N на больших таблицах заставляет БД пропускать N строк (медленно на глубоких страницах). Курсор (ts последней точки) стабилен и использует индекс (device_id, ts).

**3. Что делает приложение при 401, 403, 429, 503?**

401 — AuthInterceptor делает один refresh и повторяет запрос; если refresh не удался — выход на /login с «Сессия истекла». 403 — «Недостаточно прав». 429 — ретрай GET с учётом Retry-After, пользователю «Повторите через N с». 503 — ретрай с backoff, после 5 подряд — circuit breaker, сообщение «Сервис временно недоступен».

**4. Какие запросы ретраите и почему только их?**

Только идемпотентные (GET/HEAD/OPTIONS/PUT/DELETE или с Idempotency-Key) и только при сетевых ошибках, 429 и 5xx. Повтор POST без ключа идемпотентности может выполнить действие дважды; 4xx — ошибка запроса, повтор ничего не изменит.

**5. Зачем jitter в backoff?**

Без jitter все клиенты, получившие ошибку одновременно, повторят запрос в одни и те же моменты — синхронная лавина добивает восстанавливающийся сервер. Full jitter (random(0, base·2^n)) равномерно размазывает повторы.

**6. Что будет, если backend добавит новое значение status?**

DeviceStatusDto помечен unknownEnumValue: unknown, поэтому "maintenance" превратится в unknown и отобразится как «Неизвестно» (тест и устройство d8 в моках). Краша нет.

**7. Как защищены логи от утечки токенов?**

RedactingLogInterceptor заменяет на [REDACTED] заголовки Authorization/Cookie/X-API-Key и поля password/access_token/refresh_token/token/secret в теле, включая вложенные; логгер включён только в debug (kDebugMode). Тест проверяет отсутствие секретов в выводе.

# 13. Deployment Guide

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

## 1. Требования к окружению

| Компонент | Версия (проверено) | Зачем |
|---|---|---|
| macOS / Linux, 8 ГБ RAM (16 рекомендуется: эмулятор + Docker) | macOS 15 (Darwin 24.6) | |
| Docker Desktop | 29.8 (Compose v2) | стенд: PostgreSQL/Timescale, Mosquitto, Redis, backend, Caddy, симулятор |
| Flutter SDK | 3.47.7 stable (минимум 3.32, Dart ≥ 3.8 — `mobile/pubspec.yaml`) | приложение |
| Android Studio + SDK, эмулятор | AVD `Pixel_8`, API 36, образ **Google Play** (нужен для FCM) | запуск приложения |
| Python 3.11+ | `.venv` создаёт `run.sh` сам | симуляторы и e2e-скрипты |
| openssl | системный | PKI стенда |
| gcloud CLI (необязательно) | — | только для создания своего Firebase-проекта |

## 2. Запуск с нуля

```bash
git clone <repo> MOBILE && cd MOBILE
cp .env.example .env                 # порты, пароли БД, JWT_SECRET (для dev любая строка)
#   если порт 1883 на хосте занят (как на машине автора) — MQTT_PORT=1884 в .env
./run.sh broker                      # Lab 6: пароли + ACL в Mosquitto (создаёт docker-compose.override.yml, mosquitto/passwd)
./run.sh stand                       # сертификаты (если нет) → docker compose up -d --build → миграции → smoke
#   ожидаемо: «итог: 5 ok, 0 fail»
./run.sh setup                       # flutter pub get + кодогенерация (build_runner --force-jit)
./run.sh app ws                      # приложение на эмуляторе против стенда (HTTP :8000)
./run.sh app tls                     # то же через HTTPS :8443 + SPKI-пиннинг (как в production)
```

Вход в приложение: `demo@miot.local / demo12345` (тенант t1) или `other@miot.local / other12345` (t2) — создаются
при старте backend (`seed_demo=true`).

Что делает `./run.sh stand` по шагам (можно выполнить руками):

1. `bash scripts/gen_lab11_certs.sh` — CA стенда, сертификат API (+ запасной ключ для пина), сертификаты
   Mosquitto и устройств (dev-000, dev-001, lab-dev-1), пины в `mobile/lib/core/security/pins.dart`.
2. `docker compose up -d --build` — сервисы стартуют по зависимостям: postgres (healthy) → **migrations**
   (`alembic upgrade head`, контейнер завершается) → backend (только после `service_completed_successfully`);
   mosquitto, redis, simulator, api-tls (Caddy).
3. `bash scripts/smoke.sh` — контейнеры, `/healthz`, OpenAPI, телеметрия в MQTT, Redis.

Проверка «с нуля» (2026-12-20): все 5 миграций на **пустой** БД в отдельном контейнере TimescaleDB — upgrade,
downgrade base и снова upgrade без ошибок (`docs/final/clean-migrations.txt`); smoke 5/5. Полный прогон на
другой машине не выполнялся — `[ЗАПОЛНИТЬ: проверить на чистой машине одногруппника]`.

## 3. Переменные окружения

| Переменная | Где | По умолчанию (dev) | Production |
|---|---|---|---|
| `POSTGRES_DB/USER/PASSWORD/PORT` | `.env` → postgres, backend | miot / miot / miot_dev_only / 5432 | секрет-менеджер, порт не публикуется |
| `JWT_SECRET` | backend | `change_me_in_env_file` | длинный случайный (или RS256-ключи), ротация |
| `ACCESS_TTL_MINUTES` / `REFRESH_TTL_DAYS` | backend | 15 / 30 | то же |
| `MQTT_PORT` / `MQTT_TLS_PORT` / `MQTT_WS_PORT` | порты хоста | 1883 (у автора 1884) / 8883 / 9001 | наружу только 8883 |
| `MQTT_USERNAME` / `MQTT_PASSWORD` | backend (override) | backend / backend-pass | секрет |
| **`MQTT_AUTO_PROVISION`** | backend | `true` (устройства создаются по первому сообщению) | **`false`** — только выпущенные и привязанные (threat model T-05) |
| `FACTORY_TOKEN` | backend | `factory-dev-only` | пусто = эндпоинты завода выключены (или mTLS завода) |
| `FCM_CREDENTIALS` | backend | `/run/secrets/firebase-admin.json` (монтируется из `secrets/`) | secret manager |
| `SEED_DEMO` | backend | true | **false** |
| `ALLOW_REGISTRATION` | backend | true (каждый новый пользователь — свой арендатор) | по политике: true или false (только приглашения) |
| `LOGIN_ATTEMPTS_PER_15MIN` / `REGISTER_PER_HOUR_PER_IP` | backend | 30 / 5 | по нагрузке |
| `COMMAND_RATE_PER_MIN` / `COMMAND_CLOCK_SKEW_SEC` | backend | 30 / 300 | по нагрузке |
| `REDIS_URL`, `DATABASE_URL` | backend | внутри docker-сети | managed-сервисы |
| `SIM_DEVICES` / `SIM_INTERVAL` | симулятор | 5 / 10 с | — |
| `API_TLS_PORT` | Caddy | 8443 | 443 |

Приложение настраивается при сборке `--dart-define` (`mobile/lib/core/config/env.dart`): `API_BASE_URL`,
`REALTIME` (`mock|none|mqtt|ws`), `MQTT_HOST`, `MQTT_PORT`, `API_TLS`, `BLE` (`real|sim`), `KEEP_REALTIME_IN_BG`
(только для замера батареи). В `run.sh` флаги стенда — массив `STAND_DEFINES` (см. troubleshooting №7).

## 4. Миграции

```bash
docker compose run --rm migrations                       # alembic upgrade head (то же делает compose при старте)
docker compose run --rm migrations alembic current       # текущая версия (0005_sync)
docker compose run --rm migrations alembic downgrade -1  # откат на шаг
```

Новая миграция — файл `backend/alembic/versions/0006_*.py` (`down_revision = "0005_sync"`), затем
`docker compose up -d --build migrations backend`. Continuous aggregates создаются вне транзакции
(`autocommit_block`, миграция 0002). Миграция локальной БД приложения — `schemaVersion` в
`mobile/lib/core/db/app_database.dart` + схема в `mobile/drift_schemas/app/vN.json` + тест
`test/offline/migration_test.dart`.

## 5. Сертификаты

```bash
./run.sh certs              # = bash scripts/gen_lab11_certs.sh: CA, API (основной + запасной ключ), Mosquitto, устройства
```

Результат: `certs/ca.*`, `certs/api/server.{crt,key}`, `certs/api/backup.key` (**хранить офлайн** — его пин уже
в приложении, нужен для ротации), `mosquitto/certs/*`, `mobile/lib/core/security/pins.dart`. После
перевыпуска ключа API приложение нужно пересобрать (новый основной пин); при ротации на заранее выпущенный
запасной ключ — нет. Проверка mTLS: `./run.sh mqtt-tls`.

## 6. Firebase (push)

```bash
gcloud auth login
./run.sh firebase-setup [PROJECT_ID]    # = scripts/firebase_setup.sh
```

Создаёт проект, Android-приложение `kz.enu.almakhan.mobile`, сервисный аккаунт с ролью только
`firebasecloudmessaging.admin`. Файлы (оба в `.gitignore`): `mobile/android/app/google-services.json` и
`secrets/firebase-admin.json` (монтируется в backend read-only). Без них backend работает, push просто не
отправляется (лог `FCM выключен: нет ключа сервисного аккаунта`). Проверка: `./run.sh push-matrix` (12 сценариев).

## 7. Сборка APK

```bash
cd mobile
# для эмулятора и стенда (HTTPS + WS + пиннинг)
flutter build apk --debug --dart-define=REALTIME=ws --dart-define=API_BASE_URL=https://10.0.2.2:8443 \
  --dart-define=MQTT_HOST=10.0.2.2 --dart-define=MQTT_PORT=1884
# release: обфускация + разбиение по ABI
flutter build apk --release --obfuscate --split-debug-info=build/symbols --split-per-abi \
  --dart-define=REALTIME=ws --dart-define=API_BASE_URL=https://<ваш-домен>
# магазин: flutter build appbundle --release …
```

Release-конфигурация (`docs/lab11/apk/release-manifest.txt`): cleartext запрещён, только системные CA,
`allowBackup=false`. **Подпись**: сейчас release подписывается debug-ключом (`android/app/build.gradle.kts`,
TODO шаблона) — для публикации создать upload-keystore (`keytool -genkey -v -keystore upload.jks …`), вынести
пароли в `key.properties` (не в git) и подключить `signingConfigs.release`. Проверка APK на секреты —
`scripts/apk_check.sh`.

## 8. Troubleshooting

| # | Симптом | Причина | Решение |
|---|---|---|---|
| 1 | Симулятор/скрипты не подключаются к MQTT на хосте, «Connection refused» | порт 1883 на хосте занят, стенд на **1884** (`.env`) | `docker port miot-mosquitto 1883/tcp`; в скриптах брать порт оттуда; приложению `--dart-define=MQTT_PORT=1884` |
| 2 | `Connection Refused: not authorised` | после `./run.sh broker` анонимный доступ выключен | логин из `mosquitto/passwd`: `backend/backend-pass`, `simulator/simulator-pass`, устройства `dev-XXX / dev-dev-XXX-pass` |
| 3 | Правки backend не применились | код в образе, **volume нет** | `docker compose up -d --build backend`; тесты: `docker run --rm -v "$PWD/backend:/app" -w /app miot-backend sh -c "pip install -q pytest; python -m pytest -q tests"` |
| 4 | `pip install` падает «externally-managed-environment» | Homebrew-Python запрещает `pip --user` | только `.venv/bin/python` (создаётся `run.sh`, функция `venv_py`) |
| 5 | `build_runner` падает при AOT-компиляции генератора | свежий SDK | `dart run build_runner build --force-jit` (так делает `./run.sh setup`) |
| 6 | Push не приходит после «закрытия» приложения | `adb shell am force-stop` переводит приложение в stopped-state — FCM ему не доставляет | «terminated» = HOME + `am kill`; на телефоне — смахнуть из недавних |
| 7 | Сборка молча ходит на `http://…:8000`, WS не подключается | в zsh строка `$D` с несколькими `--dart-define` не делится на слова | флаги — массив (`STAND_DEFINES` в `run.sh`), проверять экран «Диагностика» |
| 8 | Mosquitto и Caddy не стартуют | нет сертификатов | `./run.sh certs` (или `./run.sh stand` — сделает сам) |
| 9 | Подписка на чужой топик «Granted», но данных нет | Mosquitto 2.1 отвечает «Granted» на запрещённую ACL подписку | проверять доставку сообщений, а не SUBACK |
| 10 | Приложение «отклонило» сертификат, а пароль всё равно ушёл | dio `validateCertificate` вызывается после отправки запроса | пин только в `badCertificateCallback` (`core/security/tls_pinning.dart`) |
| 11 | `adb shell input text` не вводит кириллицу / обрезает строку | ограничение adb | латиница, куски по 6 символов; UI-скрипты — `scripts/adbui.py` |
| 12 | `flutter drive --profile` зависает на эмуляторе | DDS | `--no-dds` |
| 13 | Smoke: «MQTT: за 30 с сообщений нет» | смотрел анонимно (старый smoke) или симулятор упал | исправлено 2026-12-20: smoke берёт логин backend; `docker logs miot-simulator` |
| 14 | Хранилище приложения на эмуляторе не читается | образ Play Store без root | `adb shell run-as kz.enu.almakhan.mobile ls …` |
| 15 | FCM-токен «не тот» | `firebase_messaging` 17 `onRegistered` отдаёт Installation ID | брать `FirebaseMessaging.instance.getToken()` |

## 9. Отличия dev от production

| Аспект | Dev (стенд) | Production |
|---|---|---|
| Развёртывание | одна машина, Docker Compose | Kubernetes/VM, ≥ 2 инстанса backend за балансировщиком (WS fan-out через Redis уже есть — `./run.sh fanout`) |
| БД, Redis | контейнеры, данные в volume | managed PostgreSQL + TimescaleDB, бэкапы/PITR, managed Redis |
| TLS | Caddy с CA стенда, порт 8443 | сертификат публичного CA, 443, HSTS; пины — ключ сервера + запасной |
| MQTT | :1883 логин/пароль + общий логин `simulator`, :8883 mTLS | только :8883 mTLS, per-device сертификаты, :1883 закрыт; `MQTT_AUTO_PROVISION=false` |
| Секреты | `.env`, `secrets/` на диске | secret manager, ротация JWT-ключей |
| Завод | `X-Factory-Token: factory-dev-only` | токен пуст (выключено) или mTLS-канал завода |
| Демо-данные | `SEED_DEMO=true` (demo/other) | false |
| Порты наружу | 8000, 5432, 6379, 1883(4), 9001 опубликованы | только 443 и 8883 |
| Retention | выключен (история за год для графиков) | 30 дней сырых + агрегаты (`docs/architecture/database.md`) |
| APK | debug, cleartext к 10.0.2.2, user CA (debug-манифест) | release: обфускация, cleartext запрещён, только системные CA, подпись upload-ключом |
| Наблюдаемость | логи контейнеров, экран «Диагностика» | Crashlytics, структурные логи с X-Request-ID, метрики ingest |

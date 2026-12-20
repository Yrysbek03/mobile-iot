# Mobile IoT — мониторинг и управление климатическими датчиками

[![CI](https://github.com/Yrysbek03/mobile-iot/actions/workflows/ci.yml/badge.svg)](https://github.com/Yrysbek03/mobile-iot/actions/workflows/ci.yml)

Final Project курса «Мобильные приложения IoT систем». Версия 1.0 · 2026-12-20 · автор: студент курса.

Flutter-приложение для Android и серверный стенд: датчики (симуляторы) шлют телеметрию по MQTT, backend
пишет её в TimescaleDB и раздаёт приложению по REST и WebSocket, rule engine отправляет push через FCM.
Приложение показывает дашборд и графики, управляет реле с подтверждением, добавляет устройства по QR + BLE,
работает офлайн (очередь команд, синхронизация) и защищено TLS-пиннингом.

## Стек

| Слой | Технологии |
|---|---|
| Мобильное приложение | Flutter 3.47.7 (минимум 3.32), Dart 3.8; Riverpod 2, go_router, dio, drift (SQLite), web_socket_channel, mqtt_client, flutter_blue_plus, mobile_scanner, firebase_messaging, connectivity_plus, workmanager |
| Backend | Python 3.12, FastAPI, SQLAlchemy async, Alembic, aiomqtt, firebase-admin (`backend/requirements.txt`) |
| Данные | PostgreSQL 16 + TimescaleDB (гипертаблица, continuous aggregates, сжатие), Redis 7 |
| Связь | Mosquitto 2 (логин/пароль + ACL, mTLS :8883), Caddy (HTTPS :8443), FCM |
| Устройства | Python-симуляторы: `iot_simulator.py` (dev-000…004), `lab_device.py`, `ble_peripheral.py` (GATT), `provisionable_device.py` |
| Тесты | flutter_test, mocktail, fake_async, integration_test, pytest; e2e-скрипты против живого стенда |

## Быстрый старт

```bash
cp .env.example .env        # если порт 1883 на хосте занят: MQTT_PORT=1884
./run.sh broker             # пароли + ACL в Mosquitto
./run.sh stand              # сертификаты → docker compose up → миграции → smoke (ожидается «5 ok, 0 fail»)
./run.sh setup              # flutter pub get + кодогенерация
./run.sh app tls            # приложение на эмуляторе: HTTPS + пиннинг + WS
#   вход: demo@miot.local / demo12345
./run.sh help               # все команды по лабам
```

Подробно, с переменными окружения, сертификатами, Firebase, сборкой APK и troubleshooting —
[Deployment Guide](docs/deployment/README.md).

Проверка, что всё работает:

```bash
cd mobile && flutter analyze && flutter test          # 348 passed, 13 skipped (e2e без стенда)
docker run --rm -v "$PWD/../backend:/app" -w /app miot-backend sh -c "pip install -q pytest; python -m pytest -q tests"   # 57 passed
cd .. && .venv/bin/python scripts/security_checks.py   # 25/25
./run.sh prov-e2e                                      # 26 PASS
```

## Документация Final Project (14 документов)

| № | Документ | Файл |
|---|---|---|
| 1 | System Architecture | [docs/architecture/system.md](docs/architecture/system.md) |
| 2 | Mobile Application Architecture | [docs/architecture/mobile.md](docs/architecture/mobile.md) |
| 3 | IoT Architecture | [docs/architecture/iot.md](docs/architecture/iot.md) |
| 4 | Data Flow Diagram | [docs/architecture/dfd.md](docs/architecture/dfd.md) |
| 5 | Sequence Diagrams (6) | [docs/architecture/sequences.md](docs/architecture/sequences.md) (+ [provisioning-sequence.md](docs/architecture/provisioning-sequence.md)) |
| 6 | Database ER Diagram | [docs/architecture/database.md](docs/architecture/database.md) |
| 7 | API Documentation | [docs/api/README.md](docs/api/README.md) + [openapi.json](docs/api/openapi.json) |
| 8 | MQTT Topic Structure | [docs/architecture/mqtt-topics.md](docs/architecture/mqtt-topics.md) |
| 9 | Security Threat Model | [docs/security/threat-model.md](docs/security/threat-model.md) (+ [masvs-l1.md](docs/security/masvs-l1.md), [lab11-report.md](docs/security/lab11-report.md)) |
| 10 | Technology Selection Matrix + ADR | [docs/decisions/tech-selection.md](docs/decisions/tech-selection.md) |
| 11 | Performance Analysis | [docs/analysis/performance.md](docs/analysis/performance.md) (+ [lab12-offline-performance.md](docs/analysis/lab12-offline-performance.md)) |
| 12 | Test Plan | [docs/testing/test-plan.md](docs/testing/test-plan.md) |
| 13 | Deployment Guide | [docs/deployment/README.md](docs/deployment/README.md) |
| 14 | User Manual | [docs/user-manual.md](docs/user-manual.md) |

Дополнительно: [offline-sync.md](docs/architecture/offline-sync.md) (практика 14), [CHANGELOG.md](CHANGELOG.md),
[research/notes.md](docs/research/notes.md) и [research/paper-review.md](docs/research/paper-review.md) (каркасы —
личная работа студента), результаты измерений Final — [docs/final/](docs/final/), отчёты лаб — `docs/labNN/report.md`.

## Структура репозитория

```
mobile/        Flutter-приложение: lib/{core,domain,features/<feature>/{data,domain,presentation}}, test/, integration_test/
backend/       FastAPI: app/{routers,realtime,mqtt.py,rules.py,alerts.py,push.py,sync.py}, alembic/versions/0001…0005, tests/
simulator/     устройства: MQTT-симулятор, BLE-периферия, устройство с provisioning
mosquitto/     mosquitto.conf, acl, passwd, certs/
caddy/ certs/  TLS-прокси и PKI стенда
scripts/       e2e-проверки, бенчмарки, генераторы (security_checks.py, provision_e2e.py, lab12_*.py, adbui.py…)
docs/          14 документов Final, отчёты лаб, скриншоты, результаты измерений
run.sh         единая точка входа (./run.sh help)
docker-compose.yml   весь стенд одной командой
```

## Режимы приложения

| Команда | Источник данных | Лабы |
|---|---|---|
| `./run.sh app mock` | мок-данные, без сервера | 1, 3 |
| `./run.sh app rest` | REST + JWT | 4, 5 |
| `./run.sh app mqtt` | REST + live напрямую из MQTT (учебно) | 6 |
| `./run.sh app ws` | REST + live через WebSocket backend | 7 |
| `./run.sh app ble-sim` | + BLE через Python-периферию | 8 |
| `./run.sh app tls` | HTTPS :8443 + SPKI-пиннинг + push (как production) | 11–12 |

## Известные ограничения

Физического телефона и ESP32 нет: замеры батареи и кадров — на эмуляторе (относительные), BLE — через TCP-мост к
Python-периферии, Doze/OEM-ограничения не проверены. iOS не собирался. Подробно — раздел «Ограничения» в отчётах лаб и
[threat-model.md](docs/security/threat-model.md) (принятые риски).

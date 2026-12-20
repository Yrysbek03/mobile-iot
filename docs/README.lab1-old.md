# miot — Mobile IoT (лабораторные 1–7)

Мобильное IoT-приложение на Flutter + серверный стенд (FastAPI, PostgreSQL, Mosquitto, Redis, симулятор устройств).

## Требования

Flutter ≥ 3.27 (Dart ≥ 3.6), Android Studio (SDK + эмулятор API 34+), Docker Desktop, Python 3, Git.

## Быстрый старт

```bash
./run.sh doctor        # flutter doctor -v
./run.sh stand         # docker compose up -d + smoke-проверки (healthz, MQTT, Redis)
./run.sh check         # кодогенерация, analyze, все тесты лаб 1–7
./run.sh app mock      # приложение на мок-данных
./run.sh app ws        # приложение с реальным backend и live-данными
./run.sh               # список всех команд
```

Адрес backend подставляется сам: эмулятор → `10.0.2.2`, физический телефон → IP компьютера (`HOST=192.168.1.10 ./run.sh app ws` — вручную).

## Структура

```
mobile/            Flutter-приложение
  lib/domain/        сущности (freezed), парсер телеметрии — чистый Dart
  lib/core/          тема, роутер, сеть, потоки, правила, DI
  lib/features/      devices / auth / settings (domain · data · presentation)
  test/              unit, widget, golden, network, auth, realtime
  tools/             CLI обработки телеметрии (Lab 2)
backend/           FastAPI (шаблон курса)
backend_patches/   WS-хаб с Redis fan-out, X-Request-ID, ETag, ротация refresh
simulator/         симулятор шаблона + lab_device.py (LWT, команды, идемпотентность)
mosquitto/         конфигурация брокера, ACL (Lab 6)
scripts/           smoke.sh, dev.sh, experiments.py, mqtt_users.sh, gen_mqtt_certs.sh
docs/              отчёты по лабам, результаты (docs/results), скриншоты
docker-compose.yml
```

## Режимы приложения

| Команда | Источник данных | Лабы |
|---|---|---|
| `./run.sh app mock` | `assets/mock_devices.json`, мок-авторизация | 1, 3 |
| `./run.sh app rest` | REST + JWT | 4, 5 |
| `./run.sh app mqtt` | REST + live через MQTT | 6 |
| `./run.sh app ws` | REST + live через backend-WebSocket | 7 |

Демо-учётки в режиме mock: любой email; `viewer@…` — роль «только просмотр».

## Тесты и CI

`./run.sh check` — то же, что GitHub Actions (`.github/workflows/ci.yml`): `flutter analyze`, проверка чистоты domain-слоя, ~100 тестов с покрытием, pytest для backend-патчей.

## Отчёты

`docs/Otchet_Lab1-7_MobileIoT.docx` и `docs/analysis/*.md`, `docs/security/lab05-auth-report.md`. Числа экспериментов собираются командами `./run.sh exp …`, `fixture`, `bench`, `proof` в `docs/results/`.

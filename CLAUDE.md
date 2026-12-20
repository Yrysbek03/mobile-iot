# Mobile IoT — учебный проект (курс «Мобильные приложения IoT систем»)

Лабы по `SYLLABUS.md` (10 000+ строк — **не читать целиком**; нужные разделы уже выжаты в `PLAN.md`).
Пользователь пишет по-казахски («лаб 12ні жаса» = «сделай лабу 12») — отвечать по-казахски. Код, комментарии, отчёты — по-русски.

**Lab 12 и документы Final сделаны (2026-12-20).** Остатки — `PLAN.md`, раздел Б «Статус». На «жаса»/«сделай» — сразу действовать по нему, без уточнений. Lab 12 разбита на 3 этапа («1-кезең» = этап 1); если номер не назван — взять первый неотмеченный `[ ]` этап. В конце этапа отметить `[x]` и заполнить строку «Сделано / осталось» в `PLAN.md`.

## Статус

| Лаба | Тема | Отчёт |
|---|---|---|
| 1–9 | UI, домен, навигация, REST, JWT, MQTT, WebSocket, BLE, аналитика | `docs/labNN/report.md` |
| 10 | Provisioning: QR, BLE (AES-GCM), claim + proof-of-presence, desired/reported | `docs/lab10/report.md` |
| 11 | Push (FCM, rule engine) + security (SPKI pinning, mTLS, BOLA, APK) | `docs/lab11/report.md`, `docs/security/lab11-report.md`, `docs/security/masvs-l1.md` |
| 12 | Offline + sync | `docs/lab12/report.md`, `docs/analysis/lab12-offline-performance.md`, `docs/architecture/offline-sync.md` |
| Final | 14 документов + защита | `README.md` (ссылки на все 14), `docs/final/` (замеры, план защиты); осталось — см. PLAN.md Б |

## Структура

- `backend/` — FastAPI. `app/routers/` (auth, devices, provisioning, alerts, analytics), `app/rules.py` + `app/alerts.py` (rule engine), `app/push.py` (FCM), `app/mqtt.py` (ingest-мост), миграции `alembic/versions/0001…0005`, тесты `tests/` (57).
- `mobile/` — Flutter, Riverpod, go_router, dio, drift. `lib/features/<feature>/{data,domain,presentation}`; DI — `lib/core/di/providers.dart`; env — `lib/core/config/env.dart` (`--dart-define`); пины — `lib/core/security/pins.dart` (генерируется). Тесты `test/` (348 + 13 skip — e2e без стенда), `integration_test/` (3 + 2 бенча).
- `simulator/` — `iot_simulator.py` (dev-000…004 в docker), `lab_device.py`, `ble_peripheral.py` (:8766), `provisionable_device.py` (:8767).
- `scripts/` — генераторы и e2e-проверки по лабам; `run.sh help` — все команды (`./run.sh lab11`, `prov-e2e`, `app tls`…).
- `docs/labNN/` — отчёт, `*.txt` с результатами, `screenshots/`.

## Стенд — грабли (проверено)

- `./run.sh stand` поднимает docker. **MQTT на хосте — порт 1884** (`.env`), не 1883; в скриптах брать `docker port miot-mosquitto 1883/tcp`. HTTPS API — Caddy :8443, MQTT mTLS — :8883, API без TLS — :8000.
- Код backend в образе, **без volume**: после правок `docker compose up -d --build backend`. Тесты в образ не попадают: `docker run --rm -v "$PWD/backend:/app" -w /app miot-backend sh -c "pip install -q pytest; python -m pytest -q tests"`.
- Python-скрипты — только `.venv/bin/python` (Homebrew-Python запрещает `pip --user`); `run.sh` создаёт venv сам (`venv_py`).
- Аккаунты: `demo@miot.local / demo12345` (тенант t1), `other@miot.local / other12345` (t2). MQTT: `simulator/simulator-pass`, `backend/backend-pass`. Завод: заголовок `X-Factory-Token: factory-dev-only`.
- Firebase: проект `miot-lab-dc1f5k`; `mobile/android/app/google-services.json` и `secrets/firebase-admin.json` в `.gitignore`. PKI — `certs/`, `mosquitto/certs/` (`scripts/gen_lab11_certs.sh`).
- В приложении **id устройства = `device_key`** (dev-000, p-xxxx), не UUID; backend принимает в пути оба.
- Codegen: `cd mobile && dart run build_runner build --force-jit` (AOT-сборка генератора падает).
- Эмулятор `Pixel_8` (образ Play Store: FCM есть, root нет — хранилище смотреть `adb shell run-as kz.enu.almakhan.mobile …`). adb: `~/Library/Android/sdk/platform-tools`. Сборка для стенда: `flutter build apk --debug --dart-define=REALTIME=ws --dart-define=API_BASE_URL=https://10.0.2.2:8443 --dart-define=MQTT_HOST=10.0.2.2 --dart-define=MQTT_PORT=1884`.
- `adb shell input text`: кириллица не вводится, длинные строки обрываются — слать кусками по 6 символов. Вход в приложение: тап в поле Email (540,1194) → текст → тап в поле пароля → текст → ENTER (66). Координаты меняются при открытой клавиатуре — сверяться по скриншоту (`adb exec-out screencap -p`, `sips -Z 400`).
- «Terminated» для push = `am kill` после HOME, **не** `force-stop` (stopped-приложениям FCM не доставляет).
- Флаги сборки для стенда в `run.sh` — массив `STAND_DEFINES`; в zsh строка `$D` с несколькими `--dart-define` НЕ делится на слова (сборка молча уходит на http://…:8000). UI эмулятора скриптами — `scripts/adbui.py` (поиск по тексту через uiautomator, вход, скриншоты, airplane). `flutter drive --profile` на эмуляторе — только с `--no-dds`; эмулятор API 36 рендерит программно (SwiftShader) — raster-время условное.
- Final (2026-12-20): `MQTT_AUTO_PROVISION=true` на стенде (устройства создаются по первому сообщению — на этом держатся `security_checks.py`, push-matrix), production — `false`. Вход ограничен **30 попытками / 15 мин на email** (429) — частые скрипты с логином demo могут упереться: подождать или `docker exec miot-redis redis-cli --scan --pattern 'rl:login:*' | xargs docker exec -i miot-redis redis-cli del`. Эмулятор после многих часов работы упирается в RAM (swap, load ~13, холодный старт 18 с) — перезапускать перед замерами.
- Известные ловушки: `validateCertificate` у dio срабатывает ПОСЛЕ отправки запроса (пин — только в `badCertificateCallback`, см. `tls_pinning.dart`); `firebase_messaging` 17 `onRegistered` отдаёт Installation ID, не FCM-токен; Mosquitto 2.1 отвечает «Granted» на запрещённую подписку — проверять доставку.

## Как делается лаба (принятый стиль)

1. Прочитать раздел лабы в `PLAN.md` (а не силлабус); посмотреть, что уже есть в коде.
2. Backend → миграция → скрипт/симулятор → мобильная часть → тесты → **проверка на живом стенде и эмуляторе** (скриншоты в `docs/labNN/screenshots/`).
3. Команды в `run.sh` (+ раздел в `cmd_help`), результаты пишутся в `docs/labNN/*.txt`.
4. Отчёт `docs/labNN/report.md` по-русски: «Как запустить», «Что реализовано» (по пунктам силлабуса), «Результаты» (только измеренные числа), «Найдено и исправлено по ходу», «Ограничения», «Ответы на вопросы защиты».
5. Не утверждать непроверенное: не измерено — `[ЗАПОЛНИТЬ]` и почему. Перед финальным ответом: `flutter analyze` (без error/warning), `flutter test`, тесты backend.
6. Итог пользователю — коротко по-казахски: что сделано, числа, что не проверено, что изменилось на стенде.

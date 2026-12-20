# План защиты Final Project (25 минут)

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

## Перед защитой (за 15 минут)

```bash
open -a Docker && ./run.sh stand                  # «5 ok, 0 fail»
~/Library/Android/sdk/emulator/emulator -avd Pixel_8 &
./run.sh app tls                                  # приложение: HTTPS + пиннинг + WS
./run.sh prov-device                              # устройство в режиме настройки (для демо provisioning)
./run.sh make-device                              # QR-наклейка (открыть картинку на втором экране)
```

Запасной вариант при отказе техники: видео `docs/lab12/lab12-offline-demo.mp4`, скриншоты `docs/lab*/screenshots`.

## 1. Презентация — 7 минут

| Мин | Слайд / документ | Тезис |
|---|---|---|
| 1 | README, `system.md` | мониторинг и управление датчиками; устройства → MQTT → backend → WS/REST/FCM → приложение |
| 1 | `mobile.md` | Clean Architecture + Riverpod; смена транспорта = 0 файлов UI; drift — single source of truth |
| 1 | `tech-selection.md` | 5 матриц, ADR-003 «WS через backend, не MQTT из приложения» (безопасность 0,25) |
| 1 | `sequences.md` №6, `offline-sync.md` | outbox + TTL, push → pull, 3 стратегии конфликтов |
| 1,5 | `threat-model.md` | 24 угрозы STRIDE; top-5; найдено на финале и закрыто: cross-tenant auto-provisioning (T-05), нет лимита входа (T-03), чужой кеш после смены пользователя (T-24) |
| 1,5 | `performance.md` | WS p99 18 мс при 100 клиентах; команда → ack 157 мс (150 — устройство); хранение 50 ТБ → 0,4 ТБ; батарея фон до/после |

## 2. Демонстрация — 8 минут

1. Вход (`demo@miot.local`) → список, live-значения меняются раз в 10 с (WS).
2. Карточка → «Включить» → «Отправлено…» → «Выполнено ✓» (ack устройства).
3. Аналитика → 30 дней (агрегат, ≤ 1000 точек).
4. Добавить устройство: QR → Wi-Fi → 5 шагов → устройство в списке (≈ 2 с).
5. Push: `./run.sh alert threshold --device dev-000` → баннер / уведомление → тап → экран устройства.
6. Airplane Mode (`adb shell cmd connectivity airplane-mode enable`) → баннер «Нет соединения» → 2 команды →
   «Очередь: 2» → выключить airplane → «Выполнено ✓» за секунды.
7. (если спросят) mitmproxy: `./run.sh mitm` — 0 запросов у атакующего; BOLA: `.venv/bin/python scripts/security_checks.py` — 25/25.

## 3. Вопросы — готовые ответы

| Вопрос | Где ответ |
|---|---|
| Почему локальная БД не источник истины? | `docs/lab12/report.md`, вопрос 1; ADR-004 |
| Что будет при 10× пользователей? | `performance.md` §2–3: узкое место — CPU ingest одного процесса, не БД и не WS |
| Сколько файлов изменится при замене транспорта? | `mobile.md`: 0 в presentation/domain, 1 точка в `providers.dart` |
| Как устройство защищено от кражи по фото QR? | `sequences.md` №2, threat model T-06 (proof-of-presence) |
| Почему QoS 0 для телеметрии? | `mqtt-topics.md` |
| Что не проверено? | телефон/ESP32 нет: батарея и кадры относительные, Doze, iOS — `[ЗАПОЛНИТЬ]` в документах |
| Тесты | `test-plan.md`: 348 Flutter + 57 pytest + 5 e2e-скриптов, domain 80,9 % |

## Личный план доработки (≤ 5 пунктов)

1. Повторить замеры батареи и кадров на телефоне (`./run.sh battery`, `frame-bench`).
2. Привязать тенант в ACL Mosquitto (вместо паттерна с `+`) — закрыть T-05 и на стенде.
3. Вести историю коммитами по задачам (сейчас — 3 коммита; репозиторий github.com/Yrysbek03/mobile-iot, CI зелёный).
4. Заполнить research notes и paper review (личная работа).
5. Подпись release upload-ключом.

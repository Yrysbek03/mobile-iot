# Лабораторная работа 11. Push Notifications + Security Hardening

**Часть 1 (push)** — этот файл. **Часть 2 (безопасность)** — `docs/security/lab11-report.md`, чек-лист MASVS L1 — `docs/security/masvs-l1.md`.

Стенд: FastAPI + Mosquitto + Caddy (HTTPS :8443) в Docker, Firebase-проект `miot-lab-dc1f5k`, Android-эмулятор Pixel 8 с Google Play (API 37). Физического телефона нет — Doze, OEM-ограничения фона и реальная сеть не проверены.

## Как запустить

```bash
gcloud auth login && ./run.sh firebase-setup   # один раз: проект, google-services.json, ключ backend
./run.sh stand                                  # + Caddy :8443, Mosquitto :8883 (сертификаты создадутся)
./run.sh app tls                                # приложение по HTTPS с пином, push через FCM
./run.sh alert threshold|critical|anomaly|offline [--device X]
./run.sh push-matrix                            # 12 сценариев → push-matrix.txt + screenshots/
./run.sh lab11                                  # всё автоматическое: дребезг, BOLA, MQTT, mitm, APK, тесты
```

`google-services.json` и `secrets/firebase-admin.json` в `.gitignore`; создаются `scripts/firebase_setup.sh` через gcloud (нужен только вход в аккаунт). Сервисный аккаунт backend имеет одну роль — `firebasecloudmessaging.admin`.

## Архитектура доставки

```
устройство ─MQTT─► backend: ingest ─► rule engine (app/rules.py) ─► инцидент (alerts, dedup_key)
                                                                   ├─► FCM HTTP v1 (data-only) ─► телефон
                                                                   └─► WebSocket {"type":"alert"} (арендатор)
```

- **Data-only сообщения.** Уведомление рисует приложение: свой канал, стабильный id, группировка. Иначе в фоне Android показал бы системное уведомление без нашего id, и дедупликация бы сломалась.
- Приоритет FCM `high` для warning/critical (будит из Doze), `normal` для info. TTL: 30 минут для аварии, 4 часа для остальных. `collapse_key = dedup_key`.
- Мёртвые токены (UNREGISTERED, «not a valid FCM registration token») удаляются. Ошибка `INVALID_ARGUMENT` сама по себе — нет: так же отвечают на ошибку в payload, и тогда были бы удалены рабочие токены.

## Что реализовано

| П. | Что | Где |
|---|---|---|
| 1 | Firebase-проект, Android-приложение, `google-services.json` через API (без консоли); плагин Gradle подключается, только если файл есть | `scripts/firebase_setup.sh`, `android/app/build.gradle.kts` |
| 2 | `PushService`: запрос `POST_NOTIFICATIONS`, токен, `POST /push/register {install_id, token, platform, app_version}`, `onTokenRefresh` | `features/notifications/data/push_service.dart` |
| 3 | 4 канала: `info` (low, без звука), `device_status` (default), `threshold_warning` (high, heads-up), `critical_alert` (max, свет) | `notification_presenter.dart` |
| 4 | Background handler: top-level, `@pragma('vm:entry-point')`, свой `Firebase.initializeApp`, своё подключение к drift (`alerts.sqlite`, WAL), локальное уведомление | `push_service.dart`, `alert_store.dart` |
| 5 | Foreground: некритичное — in-app баннер, критичное — системное уведомление; тап — `onDidReceiveNotificationResponse`, холодный старт — `getNotificationAppLaunchDetails` (+ `onMessageOpenedApp`/`getInitialMessage` для notification-payload) | `push_service.dart`, `push_banner_host.dart` |
| 6 | Rule engine: порог (гистерезис 0.5 °C, `delay_on` 30 с, `cooldown` 10 мин), offline (LWT или 3 интервала тишины + грейс 60 с), аномалия (EWMA z-score ≥ 4, прогрев 30 точек, выброс не обучает модель), авария (`leak`/`smoke`/`gas` ≥ 1 — сразу) | `backend/app/rules.py`, `alerts.py` |
| 7 | `dedup_key = тип:устройство:метрика`, `notification_id = crc32(dedup_key)`; повтор обновляет инцидент (`count`) и то же уведомление; «снова в сети» заменяет «не в сети» | `rules.py`, частичный уникальный индекс `uq_alerts_active_key` |
| 8 | Группировка: Android `groupKey = miot.device.<id>`, iOS `threadIdentifier` | `notification_presenter.dart` |
| 9 | Экран «События»: вкладка, фильтр по уровню, ack, без сети — полученные push из drift | `events_screen.dart`, `GET /alerts`, `POST /alerts/{id}/ack` |
| 10 | Logout: сначала `DELETE /push/register/{install_id}` (пока access-токен жив), потом `deleteToken`, `cancelAll`, очистка истории | `PushService.onLogout`, `beforeSignOut` в `AuthController` |
| 11 | Настройки: типы (кроме аварий), тихие часы с часовым поясом — фильтрует backend; обнаружение выключенных уведомлений/каналов в ОС с кнопкой «Открыть» | `notification_settings_screen.dart`, `PUT /notifications/prefs` |
| adv | Эскалация: авария без ack — повтор через 120 с, до 3 раз (на стенде второй канал SMS/звонок — запись в журнал) | `AlertService.tick` |

## 12 сценариев (п. 12) — `push-matrix.txt`, `screenshots/push-*`

Для каждого состояния — своё устройство (`push-fg`, `push-bg`, `push-term`), иначе cooldown и дедупликация скрыли бы повтор. «term» — процесс убит системой (`am kill` после HOME), **не** `force-stop`: приложениям в состоянии stopped Android FCM не доставляет.

| Тип (канал) | Foreground | Background | Terminated |
|---|---|---|---|
| Порог (`threshold_warning`) | ✅ in-app баннер, в «Событиях» | ✅ уведомление, heads-up | ✅ уведомление (background-изолят) |
| Offline (`device_status`) | ✅ in-app баннер | ✅ уведомление | ✅ уведомление |
| Аномалия (`info`) | ✅ in-app баннер | ✅ тихое уведомление (раздел «Silent») | ✅ тихое уведомление |
| Авария (`critical_alert`) | ✅ системное уведомление (не баннер) | ✅ уведомление, звук, свет | ✅ уведомление |

Все 12 доставлены: в журнале приложения есть строка `PUSH <fg|bg> <тип>`, в `dumpsys notification` — уведомление с правильным каналом и id. Повторы аварии с префиксом 🔁 — эскалация неподтверждённой аварии, приходят с тем же `notification_id` и заменяют уведомление.

**Задержка доставки** (backend `last_ts` → обработчик в приложении, эмулятор, локальная сеть): от 0.1 до 4.1 с, обычно 0.5–2.5 с. Отрицательные значения в журнале — расхождение часов эмулятора и хоста около 0.5 с. FCM не даёт гарантии и SLA доставки; на реальном телефоне в Doze `normal`-приоритет откладывается до окна обслуживания (минуты–часы). Поэтому **для пожарной сигнализации push не годится как единственный канал**: нужна локальная сирена на устройстве и независимый второй канал (SMS или звонок через провайдера с подтверждением). Эскалация в backend — заготовка такого канала.

**Deep link** (`route = /devices/<device_key>` в payload) проверен тапом по уведомлению на эмуляторе:
- *background* — `onDidReceiveNotificationResponse` → экран устройства (`screenshots/07-deeplink-bg.png`);
- *terminated* — процесс поднят FCM-ом (`Start proc … for broadcast FlutterFirebaseMessagingReceiver`), тап → холодный старт → `getNotificationAppLaunchDetails` → экран устройства (`screenshots/08-deeplink-terminated.png`). На холодном старте тап приходил дважды (колбэк и launch details) — повторный переход в течение 3 с теперь подавляется.

## Дребезг у порога (п. 13) — `debounce.txt`

Симуляция 4 часов: точка раз в 10 с (1440 точек), медленный дрейф ±0.6 °C вокруг порога 30 °C, шум σ = 0.25 °C. 53 % точек выше порога, то есть датчик действительно «живёт» на пороге. Код правил — тот же, что в backend (`app/rules.py`). Среднее по 10 прогонам:

| Правило | Push за 4 ч | В час |
|---|---:|---:|
| Простой порог (каждое пересечение) | **116.0** (107–126) | 29.0 |
| + гистерезис 0.5 °C | 27.8 | 7.0 |
| + `delay_on` 30 с | 5.8 | 1.4 |
| + `cooldown` 10 мин (как в backend) | **5.3** (5–6) | 1.3 |

Гистерезис убирает дребезг от шума, `delay_on` — короткие выбросы. Оставшиеся ~5 — это реальные выходы за порог при медленном дрейфе (период 50 минут); их пользователь и должен видеть.

## Тесты

- Backend: `tests/test_rules.py` — 9 тестов (delay_on, гистерезис, cooldown, нижний порог, аномалия с прогревом, авария, offline с грейсом, стабильный id, тихие часы и критичные). Вместе с Lab 9–10 — 32.
- Flutter: `test/security/pinning_test.dart` — модель push (data-only → `AppAlert`, безопасные значения по умолчанию, критичные нельзя выключить, тихие часы с поясом), SPKI против openssl. Весь набор — в `tests.txt`.

## Найдено по ходу

- **firebase_messaging 17: `register()`/`onRegistered` вместо устаревшего `getToken`.** Новый API возвращает Firebase Installation ID, а `firebase-admin` адресует сообщения по registration token. Токен не регистрировался, пока не вернулся `getToken`/`onTokenRefresh`; комментарий в коде объясняет, почему используется устаревший API.
- **Logout вызывал `/auth/logout`, которого в backend не было** (404 с Lab 5): refresh-токен после выхода жил 30 дней. Исправлено, подробности — в отчёте по безопасности.
- **Гонка при регистрации токена → HTTP 500.** `getToken` и `onTokenRefresh` присылали регистрацию почти одновременно, «прочитать, потом вставить» падало на уникальном ключе. Теперь атомарный `INSERT … ON CONFLICT DO UPDATE`: 8 параллельных запросов → 8×204, одна строка.
- **Двойной переход при холодном старте из уведомления** (колбэк + launch details) — подавляется.
- **in-app баннер.** Первый скриншот был снят раньше, чем пришёл push (задержка около 1.3 с). Добавлен журнал `PUSH banner …`; баннер показывается (`screenshots/02-inapp-banner.png`).

## Ответы на вопросы защиты (push)

3. **Background handler.** Top-level функция с `@pragma('vm:entry-point')`. Android запускает её в отдельном изоляте и отдельном FlutterEngine даже при живом приложении. Там нет `ProviderScope`, роутера и состояния, поэтому handler сам инициализирует Firebase, открывает своё подключение к drift (WAL, `busy_timeout` — пишут два изолята) и рисует уведомление статическим `NotificationPresenter`.
4. **Сколько уведомлений без гистерезиса:** 116 за 4 часа (29 в час) против 5.3 с гистерезисом, `delay_on` и cooldown — см. таблицу выше.
5. **Зачем удалять FCM-токен при logout.** Токен привязан к установке, а не к человеку. Если не удалить его на backend, следующий, кто войдёт на этом телефоне (или любой, у кого окажется телефон), будет получать аварии и названия помещений прежнего владельца. Удаление идёт до сброса сессии: потом уже нечем авторизовать запрос.
9. **Задержка и пожарная сигнализация** — см. «Задержка доставки» выше.

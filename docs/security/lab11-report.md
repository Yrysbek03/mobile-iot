# Lab 11, часть 2. Security Hardening — отчёт

Стенд: backend (FastAPI) за Caddy (TLS, :8443), Mosquitto (:1883 логин/пароль, :8883 mTLS), Android-эмулятор Pixel 8 (API 37, образ Google Play — **не rooted**, проверка хранилища через `run-as` debug-сборки). Физического телефона нет — это отклонение от требования силлабуса; где оно влияет на вывод, сказано явно.

Все проверки воспроизводятся одной командой: `./run.sh lab11` (по отдельности — `mitm`, `security`, `mqtt-tls`, `scripts/apk_check.sh`). Журналы — в `docs/lab11/`.

## 1. Итоговая таблица

| # | Проверка | До | Мера | После | Остаточный риск |
|---|---|---|---|---|---|
| 1 | Перехват трафика mitmproxy (п. 14–16) | HTTP: атакующий видит пароль, Bearer-токен, список устройств, тело команды `relay on` | HTTPS (Caddy) + SPKI-пин **в рукопожатии TLS**, два пина | 0 запросов у атакующего, `HandshakeException`, событие `pin_mismatch` на backend | Срок и имя сертификата не проверяются (их заменяет пин ключа). Компрометация ключа сервера — ротация на запасной пин |
| 2 | Пин «как в документации dio» (`validateCertificate`) | — | — | **Найдена уязвимость**: проверка идёт после отправки запроса — пароль из `/auth/login` у атакующего, хотя приложение «отклонило» ответ | Устранено переносом проверки в `badCertificateCallback` (см. §2) |
| 3 | Ротация сертификата | Один пин = «бомба замедленного действия» | Запасной ключ выпущен заранее и хранится офлайн; его пин уже в приложении | Сервер на запасном ключе: HTTP 200 без обновления приложения | Нужна дисциплина хранения `certs/api/backup.key` |
| 4 | Токены на устройстве (п. 18) | (с Lab 5) secure storage | `flutter_secure_storage` (Keystore), `allowBackup=false`, `dataExtractionRules` | Access/refresh в открытом виде не найдены ни в одном файле приложения | FCM-токен хранит Firebase SDK открыто (это адрес, не учётные данные). `alerts.sqlite` (история уведомлений) не шифрована |
| 5 | BOLA/IDOR (п. 19) | 13 эндпоинтов + WS + списки, токен A против данных B | (с Lab 4) одна зависимость `get_device` с фильтром по арендатору; новые `/alerts/{id}/ack`, `/config`, `/audit`, `/claim` — через неё же | 404 везде (чужое неотличимо от несуществующего), WS-подписка `rejected` | Изоляция по арендатору, не по пользователю: внутри арендатора все пользователи видят всё (роли — Lab 5) |
| 6 | Logout (найдено при проверке п. 10) | `POST /auth/logout` → **404**: refresh-токен оставался действующим 30 дней | `/auth/logout` отзывает семью refresh, `/auth/logout-all` — все сессии пользователя; push-токен удаляется до выхода | refresh после logout → 401 `Session revoked`; push-токенов в БД 0, уведомлений на телефоне 0 | Access-токен живёт до 15 минут после выхода |
| 7 | Секреты в APK (п. 20) | В release-сборке — учебный AES-ключ BLE `000102…1f` | Ключ только в debug (`kDebugMode`), в release — из `--dart-define` или provisioning | Пароли MQTT/стенда, JWT, приватные ключи, демо-ключ — 0 совпадений | Firebase API key в `resources.arsc` — идентификатор, не секрет; ограничивается в Google Cloud по package + SHA-1 |
| 8 | MQTT (п. 21) | :1883 логин/пароль, общий логин `simulator` | :8883 TLS 1.2+, `require_certificate`, CN сертификата = username = device_key, те же ACL `%u` | Без сертификата / чужой CA / plain — отказ; dev-000 с подпиской `tenants/#` получает только свои топики; команда в топик dev-001 не доставлена | :1883 остаётся для стенда и backend внутри docker-сети |
| 9 | Команды: replay, свежесть, частота (п. 22) | Идемпотентность по `command_id` (Lab 6) | `client_ts` ±5 мин → 422; тот же `command_id` с другим телом → 409; 30 команд/мин на устройство → 429 + `Retry-After`; всё в `audit_log` | Каждое сработало, аудит: `command_stale`, `command_replay`, `command_rate_limited` | Лимит на инстанс Redis; без Redis — память процесса |
| 10 | Android-конфигурация (п. 17) | cleartext разрешён к 10.0.2.2 во всех сборках | release: `cleartextTrafficPermitted=false`, только системные CA; debug (`src/debug`): cleartext и user CA для экспериментов | `apktool d` release-APK: cleartext запрещён, только системные CA, бэкап и перенос выключены (`docs/lab11/apk/release-manifest.txt`) | Debug-сборки не должны уходить пользователям |

## 2. mitmproxy: до и после (п. 14–16)

Атака — на сетевой стек приложения (`PinningPolicy` из `lib/core/security/tls_pinning.dart`), трафик через `mitmdump`, CA mitmproxy доверен клиенту (худший случай: пользователь поставил сертификат атакующего). Каждый запрос помечен заголовком `X-Scenario` — в журнале атакующего (`docs/lab11/mitm/mitmdump.log`) видно, что ему досталось.

| Сценарий | Результат в приложении | Запросов у атакующего | Пароль | Bearer |
|---|---|---:|---:|---:|
| A. HTTP | всё работает | 3 | виден | виден |
| B. HTTPS без пина | всё работает | 3 | виден | виден |
| C. Пин в `validateCertificate` dio | `badCertificate` | **1** | **виден** | — |
| D. Пин в рукопожатии (итог) | `HandshakeException` | **0** | — | — |
| D2. WebSocket тем же клиентом | `HandshakeException` | 0 | — | — |
| E. Без атакующего | пин совпал, 2 события `pin_mismatch` доставлены на backend | — | — | — |

**Что видел атакующий до:** в сценарии A/B — `{"email": "demo@miot.local", "password": "demo12345"}`, `authorization: Bearer eyJhbGci…`, весь список устройств арендатора и тело команды `{"type":"relay","params":{"on":true}}`. С токеном он может 15 минут управлять реле, а с refresh-токеном (в ответе `/auth/login`) — 30 дней.

**Почему C — ловушка.** `IOHttpClientAdapter.validateCertificate` вызывается для ответа, т.е. после того, как запрос уже записан в TLS-канал атакующего. Приложение показывает ошибку, но пароль уже ушёл. Это и есть типичная ошибка №8 «pinning реализован, но не проверен mitmproxy».

**Как сделано (D).** `SecurityContext(withTrustedRoots: false)` — ни один корень не доверен, поэтому dart:io вызывает `badCertificateCallback` *внутри рукопожатия* для любого сертификата; колбэк сверяет `sha256(SubjectPublicKeyInfo)` с двумя пинами и (для REST) хост. Не совпало — рукопожатие обрывается до первого байта данных. Тот же `HttpClient` передаётся в `IOWebSocketChannel`, так что WebSocket тоже под пином. Пин считается из DER собственным разбором ASN.1; совпадение с `openssl … | openssl dgst -sha256` проверено тестом.

**pin_mismatch.** Отправить событие через атакуемый канал нельзя — оно копится в `SecurityEventQueue` и уходит `POST /api/v1/security/events` при первом честном соединении; backend пишет его в `audit_log` (`action = pin_mismatch`, хост, увиденный пин).

**Два пина и kill switch.**
- *Основной* — ключ `certs/api/server.key`, *запасной* — `certs/api/backup.key`, выпущен заранее, на сервере не стоит. При компрометации основного сервер переходит на запасной (проверено: сервер на запасном ключе, приложение — HTTP 200), затем выпускается новая версия приложения с новым запасным пином.
- С одним пином ротация сертификата на новом ключе = все установленные приложения перестают работать до обновления из магазина.
- *Kill switch (описан, не реализован):* флаг `pinning=report_only`, который приложение берёт из канала, не зависящего от пиннингованного API — Firebase Remote Config (свой TLS к Google) с подписью значения ключом, зашитым в приложение. Включается только при аварии с ключами; в режиме `report_only` приложение работает по обычной проверке цепочки и шлёт `pin_mismatch`. Не реализован: на стенде нет Remote Config, а реализация «на коленке» опаснее, чем её отсутствие (атакующий, подменивший флаг, отключает защиту).

## 3. Хранилище (п. 18) — `docs/lab11/storage-proof.txt`

- `FlutterSharedPreferences.xml`: `token|refresh|access|password` — не найдено.
- `FlutterSecureStorage.xml`: только шифртекст (`EncryptedSharedPreferences`, ключ в Android Keystore).
- Поиск `eyJhbGci` (JWT) по всем файлам приложения — единственное совпадение `no_backup/PersistedInstallation*.json`: токен Firebase Installations, выдаётся Google, к нашему API доступа не даёт.
- FCM registration token лежит открыто в `shared_prefs/com.google.android.gms.appid.xml` (Firebase SDK). Это адрес доставки: отправить на него push может только владелец ключа сервисного аккаунта.
- `files/alerts.sqlite` — история уведомлений (заголовки, имена устройств) в открытом виде. SQLCipher не подключён (advanced, не сделано): риск — утечка расписания присутствия при физическом доступе к разблокированному rooted-устройству; данные стираются при выходе из аккаунта.
- Rooted-устройства нет: проверка через `run-as` показывает то же, что увидел бы root, для debug-сборки.

## 4. BOLA (п. 19) — `docs/lab11/security-checks.txt`

A = `demo@miot.local` (t1), B = `other@miot.local` (t2). У B — устройство `b-dev`, команда, алерт. Запросы A с валидным токеном:

`GET /devices/{B}`, `GET /devices/b-dev`, `/state`, `/telemetry`, `/telemetry/series`, `POST /commands`, `GET /commands`, `GET /commands/{id}`, `GET/PATCH /config`, `GET /audit`, `DELETE /claim`, `POST /alerts/{id}/ack` — **все 404**. В списках `/devices` и `/alerts` A нет данных B; WS `subscribe b-dev` → `rejected`; конфигурация B после PATCH от A не изменилась. Уязвимостей не найдено, исправлять было нечего: доступ к устройству проходит через одну зависимость `get_device` (`backend/app/deps.py`), а алерты фильтруются по `tenant_id` пользователя в самом запросе.

## 5. APK (п. 20) — `docs/lab11/apk/apk-analysis.txt`

- Команда силлабуса `unzip -p app.apk | strings | grep -iE 'secret|password|api_key|mqtt'` даёт ~120 строк — почти все ложные: слова фреймворка и кода (`obscurePassword`, `SecretKey`, `e:mqtt_failed`). Поэтому дополнительно ищутся **конкретные значения**, которые были бы утечкой (пароли стенда, токены, ключи).
- Найдено и исправлено: учебный AES-ключ BLE (Lab 8) попадал в release как значение по умолчанию `--dart-define`.
- После исправления: `mobile-pass`, `simulator-pass`, `backend-pass`, `demo12345`, `factory-dev-only`, `PRIVATE KEY`, `eyJhbGci`, демо-ключ — 0 совпадений.
- `--obfuscate --split-debug-info`: APK 85.0 → 80.2 МБ, `libapp.so` 9.0 → 7.5 МБ; имена `PinningPolicy`, `spkiSha256Base64`, `ProvisioningController` из бинарника исчезают. Остаётся `firebaseBackgroundHandler` — `@pragma('vm:entry-point')` сохраняет имя для вызова из Java. jadx: в dex только `MainActivity` и плагины, логика — Dart AOT.

## 6. MQTT (п. 21) — `docs/lab11/mqtt-tls.txt`, `docs/lab11/mqtt-broker.log`

PKI: `scripts/gen_lab11_certs.sh` (CA, сервер брокера, клиентские сертификаты `dev-000`, `dev-001`, `lab-dev-1`; P-256, 397 дней). Mosquitto: `per_listener_settings true`, на :8883 `require_certificate true`, `use_identity_as_username true`, `tls_version tlsv1.2`, общий ACL.

| Попытка | Результат | В журнале брокера |
|---|---|---|
| Без клиентского сертификата | соединение закрыто | `peer did not return a certificate` |
| Самоподписанный сертификат с CN=dev-001 | соединение закрыто | `certificate verify failed` |
| Plain MQTT на :8883 | соединение закрыто | `wrong version number` |
| dev-000, подписка на свои команды | Granted | — |
| dev-000, подписка на `dev-001/commands/req` и `tenants/#` | SUBACK Granted, **но доставляется только своё** | — |
| dev-000 публикует команду в топик dev-001 | dev-001 ничего не получил | — |

Mosquitto 2.1 отвечает на подписку «Granted», а ACL применяет при доставке — поэтому изоляция проверяется по факту полученных сообщений, а не по SUBACK.

## 7. Остаточные риски, которые приняты

1. Access-токен действует до 15 минут после logout или кражи (нет denylist — короткий TTL дешевле).
2. Пин заменяет проверку срока и имени сертификата API.
3. `alerts.sqlite` не шифрована; FCM-токен лежит открыто в файлах Firebase SDK.
4. MQTT :1883 с паролями остаётся для стенда; в production — только :8883 и закрытая сеть backend↔брокер.
5. Нет проверки root/jailbreak: на стенде (эмулятор) её нечем проверить честно, а обходится она за минуты — не мера, а «шум».
6. Изоляция по арендатору; внутри арендатора — роли (Lab 5), без ACL на отдельные устройства.
7. Нет физического устройства: поведение Doze/App Standby и OEM-ограничений фоновой работы (Xiaomi, Huawei) не проверено.

Чек-лист OWASP MASVS L1 — `docs/security/masvs-l1.md`.

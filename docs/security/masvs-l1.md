# OWASP MASVS L1 — чек-лист (Lab 11, п. 23)

Приложение «Mobile IoT» (Flutter, Android), состояние после Lab 11. Статус: ✅ выполнено · ⚠️ частично / принятый риск · ❌ не выполнено · — неприменимо. «Доказательство» — файл, тест или журнал в репозитории.

## MASVS-STORAGE

| # | Требование | Статус | Обоснование | Доказательство |
|---|---|---|---|---|
| S-1 | Учётные данные и токены хранятся в защищённом хранилище платформы | ✅ | access/refresh — `flutter_secure_storage` (EncryptedSharedPreferences, ключ в Android Keystore) | `docs/lab11/storage-proof.txt`, `./run.sh proof` (Lab 5) |
| S-2 | Чувствительные данные не пишутся в открытые настройки | ✅ | В `FlutterSharedPreferences.xml` — только тема, режим BLE, install_id | `storage-proof.txt` |
| S-3 | Чувствительные данные не попадают в бэкапы | ✅ | `allowBackup=false`, `fullBackupContent` и `dataExtractionRules` исключают всё (облако и перенос) | `docs/lab11/apk/release-manifest.txt` |
| S-4 | Локальные БД с чувствительными данными защищены | ⚠️ | `alerts.sqlite`, кеш аналитики — без SQLCipher; очищаются при выходе; принятый риск | `security/lab11-report.md` §3 |
| S-5 | Чувствительные данные не утекают в логи | ⚠️ | `RedactingLogInterceptor` скрывает пароль/токены, только в debug; `PUSH …`-строки без персональных данных; в release `debugPrint` остаётся — содержит имя события и device_key | `lib/core/network/interceptors.dart` |
| S-6 | Буфер обмена/клавиатура не получают секреты | ✅ | Поля пароля `obscureText` (системная клавиатура не обучается); копирование — только кода передачи устройства по явной кнопке | `login_screen.dart`, `device_config_screen.dart` |
| S-7 | Данные удаляются при выходе | ✅ | logout: отзыв refresh на сервере, удаление push-токена, `cancelAll` уведомлений, очистка `alerts.sqlite` | лог logout, `security/lab11-report.md` §1 строка 6 |

## MASVS-CRYPTO

| # | Требование | Статус | Обоснование | Доказательство |
|---|---|---|---|---|
| C-1 | Стойкие примитивы | ✅ | AES-256-GCM (BLE-команды, Wi-Fi при provisioning), HKDF-SHA256, SHA-256 для пинов и секретов на backend, bcrypt для паролей | `secure_envelope.dart`, `backend/app/security.py` |
| C-2 | Нет захардкоженных ключей в release | ✅ | Найден и удалён учебный AES-ключ BLE; ключи устройств выводятся из claim_secret | `docs/lab11/apk/apk-analysis.txt` |
| C-3 | Уникальные nonce/IV | ✅ | nonce = направление + монотонный счётчик; счётчик же — защита от replay | `secure_envelope.dart`, тесты `test/ble` |
| C-4 | Генератор случайных чисел криптостойкий | ✅ | `Random.secure()` для pop; `secrets` на backend для claim-секретов | `provisioning_controller.dart`, `backend/app/provisioning.py` |

## MASVS-AUTH

| # | Требование | Статус | Обоснование | Доказательство |
|---|---|---|---|---|
| A-1 | Аутентификация на сервере, не на клиенте | ✅ | JWT проверяется backend на каждый запрос и WS | `backend/app/deps.py` |
| A-2 | Короткоживущий access, ротация refresh | ✅ | access 15 мин, refresh одноразовый с обнаружением повторного использования (Lab 5) | `refresh_store.py` |
| A-3 | Сессия завершается на сервере при выходе | ✅ | Добавлены `/auth/logout`, `/auth/logout-all` (до Lab 11 — 404) | refresh после logout → 401 |
| A-4 | Авторизация на уровне объекта (BOLA) | ✅ | Все эндпоинты устройства через `get_device` с фильтром арендатора; алерты — по `tenant_id` | `docs/lab11/security-checks.txt` |
| A-5 | Защита от перебора | ✅ | claim: 10 неверных секретов/час на пользователя, 20 на устройство; команды 30/мин | Lab 10 `e2e.txt`, `security-checks.txt` |
| A-6 | Локальная биометрия не подменяет серверную аутентификацию | ✅ | Биометрия только открывает экран; токены — с сервера (Lab 5) | `biometric_gate.dart` |

## MASVS-NETWORK

| # | Требование | Статус | Обоснование | Доказательство |
|---|---|---|---|---|
| N-1 | Весь трафик по TLS | ✅ | release: `cleartextTrafficPermitted=false`; API через HTTPS :8443, MQTT устройств :8883 | `release-manifest.txt` |
| N-2 | Проверка сертификата сервера | ✅ | SPKI-пин в рукопожатии, `badCertificateCallback` никогда не возвращает true без совпадения пина | `test/security/mitm_test.dart` |
| N-3 | Certificate pinning с запасным пином | ✅ | Два пина, ротация проверена сервером на запасном ключе | `docs/lab11/mitm/app-test.txt` |
| N-4 | Пользовательские CA не доверены в release | ✅ | `trust-anchors` = system; user CA — только `src/debug` | `network_security_config.xml` (main и debug) |
| N-5 | WebSocket и MQTT защищены так же, как REST | ⚠️ | WS — тот же пиннингованный клиент; MQTT из приложения (Lab 6, режим `mqtt`) — TLS с CA стенда без пина | `tls_pinning.dart`, `mqtt_transport.dart` |
| N-6 | TLS 1.2+ | ✅ | Caddy `protocols tls1.2 tls1.3`, Mosquitto `tls_version tlsv1.2` | `caddy/Caddyfile`, `mosquitto.conf` |

## MASVS-PLATFORM

| # | Требование | Статус | Обоснование | Доказательство |
|---|---|---|---|---|
| P-1 | Минимум разрешений, с объяснением | ✅ | BLE `neverForLocation`, камера `required=false`, уведомления — системный запрос + объяснение на экране настроек | `AndroidManifest.xml` |
| P-2 | Экспортируемые компоненты защищены | ✅ | Экспортирована только `MainActivity` (launcher, deep link `myiot://`); deep link ведёт на экран, данные грузятся с авторизацией | манифест, `authRedirect` |
| P-3 | Deep link не обходит авторизацию | ✅ | Guard роутера: без сессии → `/login?from=…` | `test/widget` (Lab 3) |
| P-4 | Уведомления не раскрывают лишнего на экране блокировки | ⚠️ | `visibility: private` (на заблокированном экране — без текста), но заголовок с именем устройства виден в шторке разблокированного телефона | `notification_presenter.dart` |
| P-5 | WebView не используется | — | WebView нет | — |

## MASVS-CODE

| # | Требование | Статус | Обоснование | Доказательство |
|---|---|---|---|---|
| CD-1 | Release собирается с обфускацией, символы вне APK | ✅ | `--obfuscate --split-debug-info=build/symbols` | `apk-analysis.txt` |
| CD-2 | Нет отладочных обходов в release | ✅ | `badCertificateCallback => true` нигде нет; доверие к CA атакующего — только в тесте | grep, `tls_pinning.dart` |
| CD-3 | Входные данные валидируются (QR, BLE, push) | ✅ | QR — версия/CRC/UUID; BLE — кадры и AEAD; push-payload — безопасные значения по умолчанию | `test/provisioning`, `test/security/pinning_test.dart` |
| CD-4 | Зависимости актуальны | ⚠️ | 47 пакетов имеют несовместимые новые версии; известных CVE в используемых не проверялось (`flutter pub outdated`) | — |

## MASVS-RESILIENCE (L1 не требует; для справки)

| # | Требование | Статус | Обоснование |
|---|---|---|---|
| R-1 | Обнаружение root/эмулятора | ❌ | Сознательно не делается: обходится за минуты, ложные срабатывания на эмуляторах стенда |
| R-2 | Защита от отладки | ❌ | Вне L1 |

**Итог L1:** 26 ✅, 5 ⚠️ (принятые риски с обоснованием), 1 — неприменимо. Два ❌ — RESILIENCE, вне уровня L1.

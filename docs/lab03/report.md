# Лабораторная работа 3. Flutter UI + Navigation

**Цель.** Построить многоэкранное приложение со слоистой архитектурой, навигацией и полным набором состояний UI (транспорт — мок).

Файлы этой лабы: результаты команд `*.txt` и `screenshots/` — рядом с этим отчётом (`docs/lab03/`).

## Что реализовано

- Feature-first структура: core/{theme,router,errors,widgets,di,network,...}, features/devices/{domain,data,presentation}, features/auth, features/settings.
- Domain: интерфейс DeviceRepository, сущности (DevicesSnapshot, DeviceSettings, TelemetryQuery/Page) — без импорта Flutter (scripts/check_domain_purity.sh).
- MockDeviceRepository: задержка 800 мс, режимы ошибки none/error/offline/empty/notFound (переключаются на экране диагностики в режиме USE_MOCK).
- Riverpod: deviceRepositoryProvider, devicesProvider (StreamProvider), deviceByIdProvider (autoDispose.family), фильтры.
- go_router: /login, /register, /devices, /devices/:id, /devices/:id/settings, /devices/:id/history, /settings, /settings/diagnostics, /settings/sessions; StatefulShellRoute.indexedStack с нижней навигацией (состояние вкладок сохраняется); redirect-guard (чистая функция authRedirect).
- Экраны: Login/Register, Device List (адаптивная сетка 2/3/4/6, поиск, фильтр статусов, pull-to-refresh), Device Detail (крупные значения, статус, actuator, live-график), Device Settings (Form + TextFormField + валидаторы + autovalidateMode), App Settings (тема, биометрия, роль, выход), Диагностика (версия, соединения, синхронизация, «Скопировать диагностику»).
- 5 состояний списка: loading (shimmer), data, empty (иллюстрация + подсказка), error (текст + request_id + «Повторить»), offline (баннер + кеш). AsyncValue.when на всех экранах.
- Переходное состояние кнопки actuator: idle → sending → sent → acked | failed | timeout (таймаут 15 с), защита от двойного тапа.
- Deep link myiot://device/{id} (обработка и полного URI, и только пути); несуществующее устройство → экран «не найдено».
- Анимации: AnimatedSwitcher между состояниями, появление карточек, Zoom/Cupertino переходы страниц.
- Тесты: test/widget — 19 тестов (4 статуса, «—», возраст, textScaler 2.0, breakpoints, 5 состояний списка, фильтр, навигация тап→деталь→назад, валидация формы, роль viewer) + golden 4 статуса × 2 темы.

## Как запустить и проверить

```bash
./run.sh app mock       # все экраны и состояния (режимы ошибок — Настройки → Диагностика)
./run.sh check          # чистота domain, widget- и golden-тесты
./run.sh deeplink d1    # deep link -> docs/lab03/deeplink.txt
./run.sh deeplink nope  # несуществующее устройство
./run.sh shot 3 detail-dark  # скриншоты экранов -> docs/lab03/screenshots/
```

## Доказательства

| Что | Где |
|---|---|
| Скриншоты всех экранов, светлая и тёмная тема | docs/lab03/screenshots/ [ЗАПОЛНИТЬ] |
| textScaler 1.5 / 2.0 без overflow | [ЗАПОЛНИТЬ] |
| Лог adb для deep link (существующее и несуществующее устройство) | [ЗАПОЛНИТЬ] |
| Вывод check_domain_purity.sh | ✔ domain-слой чистый |

## Ответы на вопросы защиты

**1. Покажите, что domain-слой не зависит от Flutter. Почему это важно?**

grep -r "package:flutter" lib/domain lib/features/*/domain — пусто (скрипт check_domain_purity.sh, шаг CI). Domain можно тестировать чистым Dart, переиспользовать в CLI (Lab 2), а смена UI-фреймворка или транспорта не трогает бизнес-логику.

**2. Как подменяете репозиторий в widget-тесте?**

Через overrides ProviderScope: deviceRepositoryProvider.overrideWithValue(mockRepo(mode: ...)). Виджеты зависят только от провайдера интерфейса, поэтому подмена не требует моков платформы (test/helpers.dart).

**3. Что будет при deep link на несуществующее устройство?**

Маршрут /devices/{id} открывается, deviceByIdProvider получает NotFoundFailure (мок или 404 от сервера) и экран показывает «Устройство не найдено» с кнопкой «К списку устройств» — без краша и пустого экрана.

**4. Почему в маршруте id, а не объект устройства?**

Маршрут должен быть сериализуемым: deep link, восстановление после убийства процесса и веб-URL содержат только строку. Объект в extra устаревает и теряется; по id экран всегда берёт свежие данные из репозитория.

**5. Покажите обработку error.**

ErrorView: понятный текст (userMessage конкретного AppFailure), код для поддержки (request_id) с копированием и кнопка «Повторить», которая вызывает refresh(). Тест «4. error» проверяет текст, request_id и успешный повтор.

**6. Как работает guard при переходе на /devices без авторизации?**

redirect вызывает authRedirect(state, uri): Unauthenticated → /login?from=/devices; после входа refreshListenable (ValueNotifier состояния авторизации) перезапускает redirect, и пользователь попадает на from. Пока состояние неизвестно — /splash.

**7. Зачем autoDispose у deviceByIdProvider?**

Без autoDispose провайдер на каждое когда-либо открытое устройство жил бы вечно: держал подписку на поток, память и (в Lab 7) подписку по видимости. С autoDispose он освобождается при уходе с экрана.

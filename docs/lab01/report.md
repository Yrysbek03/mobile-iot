# Лабораторная работа 1. Flutter Environment + IoT Dashboard

**Цель.** Развернуть среду разработки Mobile IoT (мобильную и серверную) и создать каркас приложения со статическим IoT-дашбордом.

Файлы этой лабы: результаты команд `*.txt` и `screenshots/` — рядом с этим отчётом (`docs/lab01/`).

## Что реализовано

- Монорепозиторий: mobile/, backend/, simulator/, mosquitto/, scripts/, docs/, docker-compose.yml, README.md, .gitignore (содержимое resources/ перенесено в корень, .idea и .env исключены из git).
- Docker-стенд (postgres, mosquitto, redis, backend, simulator) поднимается одной командой; scripts/smoke.sh проверяет /healthz, OpenAPI, наличие телеметрии в MQTT и Redis.
- Тема: ColorScheme.fromSeed, светлая и тёмная; семантические цвета статусов через ThemeExtension StatusColors (разные токены для тем); выбор темы в настройках.
- DeviceCard (StatelessWidget, const-конструктор): имя, тип (иконка), статус = цвет + иконка + текст, до 3 показателей, возраст данных («3 мин назад»), кнопка актуатора.
- Отсутствие данных — «—», а не 0 (formatValue/formatAge).
- DeviceListScreen: адаптивная сетка LayoutBuilder — 2/3/4/6 колонок по ширине (600/900/1200 dp), GridView.builder (не ListView(children)), высота ячейки растёт с textScaler — без overflow при 2.0.
- assets/mock_devices.json: 8 устройств — online ×4, stale ×2, offline ×1, unknown ×1 (статус "provisioning" с сервера → unknown); объявлен в pubspec.yaml.
- Pull-to-refresh, shimmer-заглушка на время загрузки, AnimatedSwitcher между состояниями и анимация появления карточек.
- GitHub Actions: flutter analyze + flutter test на каждый push (+ кодогенерация, проверка domain-слоя, покрытие).
- Widget-тесты DeviceCard: 4 статуса (цвет+иконка+текст), «—» вместо 0, возраст данных, textScaler 2.0 без overflow, breakpoints колонок; golden 4 статуса × 2 темы.

## Как запустить и проверить

```bash
./run.sh doctor            # flutter doctor -v -> docs/lab01/flutter-doctor.txt
./run.sh stand             # docker compose up -d + smoke -> docs/lab01/smoke.txt
./run.sh app mock          # дашборд на эмуляторе
./run.sh theme-shots       # скриншоты светлой/тёмной темы -> docs/lab01/screenshots/
./run.sh textscale 2.0     # крупный шрифт, затем ./run.sh shot 1 textscale-2 и ./run.sh textscale 1.0
./run.sh shot 1 tablet     # на эмуляторе Pixel Tablet — планшетная раскладка
./run.sh check             # analyze + все тесты
```

## Доказательства

| Что | Где |
|---|---|
| flutter doctor без критических ошибок | docs/lab01/flutter-doctor.txt |
| Стенд поднят, smoke-проверки зелёные | docs/lab01/smoke.txt |
| Скриншоты: светлая, тёмная тема | docs/lab01/screenshots/list-light.png, list-dark.png |
| Скриншот планшетной раскладки (эмулятор Pixel Tablet) | docs/lab01/screenshots/tablet.png, wide.png [ЗАПОЛНИТЬ] |
| Скриншот при textScaler 2.0 | docs/lab01/screenshots/textscale-2.png [ЗАПОЛНИТЬ] |
| CI зелёный (ссылка на Actions) | [ЗАПОЛНИТЬ] |
| Физическое устройство (для «Excellent») | [ЗАПОЛНИТЬ] |

## Ответы на вопросы защиты

**1. Что делает flutter doctor и какие компоненты проверяет?**

Проверяет установку и версии: Flutter SDK и Dart, Android toolchain (SDK, build-tools, принятие лицензий, Java), Xcode и CocoaPods (на macOS), Chrome (web), Android Studio/VS Code с плагинами, подключённые устройства и доступ к сети (pub, storage). -v показывает пути и версии. Типичная ошибка — непринятые Android licenses: flutter doctor --android-licenses.

**2. Почему карточка — StatelessWidget, а не StatefulWidget?**

Карточка не владеет состоянием: всё (device, now, колбэк) приходит снаружи, а изменения приходят новым объектом сверху (Riverpod). Это проще тестировать (один вход — один вывод), карточку можно создавать const, Flutter дешевле её перестраивает. Изменяемое состояние команды вынесено в отдельный провайдер.

**3. Как LayoutBuilder определяет число колонок и почему такие breakpoints?**

По ширине, которую выдаёт родитель (а не размер экрана): < 600 dp — 2 колонки (телефон), < 900 — 3 (большой телефон/планшет портрет), < 1200 — 4 (планшет ландшафт), иначе 6 (широкий экран). Это классы ширины Material (compact/medium/expanded) — карточка остаётся 150–250 dp, текст читаем.

**4. Что будет с раскладкой при textScaler = 2.0?**

Высота ячейки сетки умножается на коэффициент масштаба (cardExtent), тексты ограничены maxLines и ellipsis, строки показателей — Expanded/Flexible. Поэтому overflow нет; тест «textScaler 2.0 — без overflow». Демонстрация: ./run.sh textscale 2.0.

**5. Почему статус нельзя передавать только цветом?**

~8% мужчин имеют нарушения цветовосприятия, экран может быть на солнце или в ч/б режиме, скринридер не «видит» цвет. Поэтому статус = цвет + иконка + текст, плюс Semantics-метка «Статус: …» (требование WCAG 1.4.1).

**6. Какие сервисы поднимает docker-compose и зачем?**

postgres — хранение устройств, пользователей и телеметрии; mosquitto — MQTT-брокер, через него устройства шлют телеметрию и получают команды; redis — pub/sub для fan-out live-данных между инстансами backend и кеш; backend (FastAPI) — REST API, авторизация, ingest MQTT → БД, WebSocket; simulator — виртуальные устройства, публикующие телеметрию.

**7. Что такое const-конструктор виджета и что он даёт?**

Конструктор, все поля которого final, а аргументы — константы времени компиляции. const-экземпляр создаётся один раз (канонизируется), Flutter видит идентичный виджет и пропускает его перестроение — меньше аллокаций и работы при rebuild. Пример: const StatusBadge(...), const EmptyView(...).

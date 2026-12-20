# Self-review PR lab-01 → main

Отметьте пункты в описании PR. Автопроверка большинства пунктов: `./run.sh check` и `./run.sh stand`.

## Среда и стенд
- [ ] `flutter doctor -v` без критических ошибок (`docs/results/flutter-doctor.txt`)
- [ ] Android licenses приняты, эмулятор API 34+ / телефон в режиме разработчика
- [ ] `docker compose up -d` поднимает postgres, mosquitto, redis, backend, simulator
- [ ] `curl localhost:8000/healthz` → `{"status":"ok"}`; `mosquitto_sub -t '#' -v` показывает телеметрию (`./run.sh stand`)

## Репозиторий
- [ ] Структура: `mobile/ backend/ simulator/ docs/ scripts/ docker-compose.yml README.md .gitignore`
- [ ] В git нет `build/`, `.dart_tool/`, `.idea/`, `.env`
- [ ] README: требования и инструкция запуска
- [ ] Несколько осмысленных коммитов (не один «init»)
- [ ] CI (GitHub Actions) зелёный: analyze + test

## UI
- [ ] 8 карточек, 4 разных статуса (online / stale / offline / unknown)
- [ ] Статус = цвет + иконка + текст
- [ ] Нет данных → «—», не 0
- [ ] Возраст данных на карточке
- [ ] Сетка 2/3/4/6 колонок через `LayoutBuilder`, `GridView.builder`, без жёстких размеров
- [ ] Светлая и тёмная тема, цвета статусов из `ThemeExtension`
- [ ] Pull-to-refresh перечитывает моки
- [ ] Shimmer при загрузке, `AnimatedSwitcher`
- [ ] textScaler 2.0 — без overflow
- [ ] `assets/mock_devices.json` объявлен в `pubspec.yaml`

## Тесты и доказательства
- [ ] Widget-тест `DeviceCard`: все 4 статуса
- [ ] Скриншоты: светлая, тёмная тема, планшет (`docs/screenshots/`)

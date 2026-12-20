#!/usr/bin/env bash
# Единая точка запуска и проверки лаб 1–12.  Запуск без аргументов — справка.
# Всё, что получается при запуске, раскладывается по лабам:
#   docs/lab01/ … docs/lab07/  — отчёт report.md, результаты *.txt, screenshots/*.png
set -uo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
MOBILE="$ROOT/mobile"

# Android SDK: находим сами, даже если PATH не настроен в ~/.zshrc
for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/Library/Android/sdk" "$HOME/Android/Sdk"; do
  if [ -n "$sdk" ] && [ -x "$sdk/platform-tools/adb" ]; then
    export ANDROID_HOME="$sdk"
    export PATH="$sdk/platform-tools:$sdk/emulator:$sdk/cmdline-tools/latest/bin:$PATH"
    break
  fi
done

c_g='\033[32m'; c_r='\033[31m'; c_y='\033[33m'; c_b='\033[1m'; c_0='\033[0m'
ok()   { printf "${c_g}✔ %s${c_0}\n" "$*"; }
err()  { printf "${c_r}✘ %s${c_0}\n" "$*"; }
info() { printf "${c_b}▶ %s${c_0}\n" "$*"; }
warn() { printf "${c_y}! %s${c_0}\n" "$*"; }
need() { command -v "$1" >/dev/null 2>&1 || { err "не найден '$1' — $2"; exit 1; }; }

# L <номер лабы> -> папка лабы (создаётся при первом обращении)
L() { local d; d="$ROOT/docs/lab$(printf '%02d' "$1")"; mkdir -p "$d/screenshots"; echo "$d"; }
rel() { echo "${1#"$ROOT"/}"; }

lan_ip() {
  ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null \
    || hostname -I 2>/dev/null | awk '{print $1}'
}
has_android() { command -v adb >/dev/null && adb devices | awk 'NR>1 && $2=="device"' | grep -q .; }
app_id() {
  grep -hoE 'applicationId\s*=?\s*"[^"]+"' "$MOBILE"/android/app/build.gradle* 2>/dev/null \
    | head -1 | sed -E 's/.*"([^"]+)".*/\1/'
}
py_need() {  # py_need <module> <pip-name>
  python3 -c "import $1" 2>/dev/null || { info "pip install $2"; python3 -m pip install --user -q "$2"; }
}

# ------------------------------------------------------------------ подготовка
cmd_doctor() {
  need flutter "установите Flutter SDK"
  info "flutter doctor -v (Lab 1)"
  flutter doctor -v | tee "$(L 1)/flutter-doctor.txt"
  warn "Если ругается на Android licenses: flutter doctor --android-licenses"
}

cmd_setup() {
  need flutter "установите Flutter SDK"
  cd "$MOBILE" || exit 1
  info "flutter pub upgrade (свежий analyzer под вашу версию Dart)"
  rm -f pubspec.lock
  flutter pub upgrade || exit 1
  info "кодогенерация freezed/json_serializable"
  dart run build_runner clean >/dev/null 2>&1 || true
  local log; log="$(L 1)/build_runner.txt"
  local rc=0
  rm -rf .dart_tool/build
  # сразу JIT: на свежем SDK AOT-сборка генератора падает (проверено на вашем Mac)
  dart run build_runner build --force-jit > "$log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ] && grep -q "force-jit" "$log"; then
    rc=0; dart run build_runner build --delete-conflicting-outputs > "$log" 2>&1 || rc=$?
  fi
  tail -3 "$log"
  if [ "$rc" -ne 0 ]; then
    err "кодогенерация упала — пришлите docs/lab01/build_runner.txt"; exit 1
  fi
  ok "зависимости и сгенерированный код готовы"
}

cmd_check() {
  cmd_setup
  cd "$MOBILE" || exit 1
  local all; all="$(L 1)/check-all.txt"; : > "$all"
  local fails=0
  step() {  # step <лаба> <файл> <название> <команда...>  — лог в docs/lab0N/<файл>
    local lab="$1" file="$2" name="$3"; shift 3
    local log; log="$(L "$lab")/$file"
    info "$name  →  $(rel "$log")"
    if "$@" > "$log" 2>&1; then ok "$name"; else err "$name"; fails=$((fails+1)); tail -25 "$log"; fi
    { echo "===== $name"; cat "$log"; echo; } >> "$all"
  }
  step 1 analyze.txt "Lab 1: flutter analyze (как в CI)" flutter analyze --no-fatal-infos
  if [ ! -d test/golden/goldens ]; then
    step 3 golden-create.txt "Lab 3: golden — создание эталонов" flutter test --update-goldens test/golden
  fi
  step 1 tests.txt  "Lab 1: DeviceCard (4 статуса, «—», textScaler 2.0)" flutter test test/widget/device_card_test.dart
  step 2 tests.txt  "Lab 2: парсер, потоки, правила, конвейер" flutter test test/unit
  step 3 domain.txt "Lab 3: domain без Flutter" bash "$ROOT/scripts/check_domain_purity.sh"
  step 3 tests.txt  "Lab 3: 5 состояний, навигация, форма, golden" \
    flutter test test/widget/device_list_states_test.dart test/widget/settings_and_navigation_test.dart test/golden
  step 4 tests.txt  "Lab 4: ошибки, ретраи, circuit breaker, ETag" flutter test test/network
  step 5 tests.txt  "Lab 5: AuthInterceptor, TokenStore, guard" flutter test test/auth
  step 6 tests.txt  "Lab 6: MQTT" flutter test test/realtime/mqtt_source_test.dart
  step 7 tests.txt  "Lab 7: WebSocket, catch-up, backoff" flutter test test/realtime/ws_source_test.dart
  step 8 tests.txt  "Lab 8: BLE — декодирование, автомат, разрешения, команды" flutter test test/ble
  step 9 tests.txt  "Lab 9: bucket, LTTB, разрывы, статистика, кеш, экран" flutter test test/analytics
  if python3 -c "import pytest" 2>/dev/null; then
    step 9 backend-tests.txt "Lab 9: backend — bucket/LTTB/статистика (pytest)" \
      bash -c "cd '$ROOT/backend' && python3 -m pytest -q tests/test_analytics.py"
  else warn "pytest не установлен — backend-тесты Lab 9 пропущены (pip install pytest)"; fi
  info "покрытие кода (все тесты)  →  docs/lab02/coverage.txt"
  flutter test --coverage test/unit test/widget test/network test/auth test/realtime test/golden test/ble test/analytics 2>&1 \
    | tail -2 | tee "$(L 2)/coverage.txt" >> "$all"
  if command -v lcov >/dev/null; then lcov --summary coverage/lcov.info 2>&1 | tee -a "$(L 2)/coverage.txt"; fi
  echo
  if [ "$fails" -eq 0 ]; then ok "ВСЁ ЗЕЛЁНОЕ. Логи по лабам: docs/lab01 … docs/lab09"
  else err "Ошибок: $fails. Пришлите docs/lab01/check-all.txt — поправлю."; fi
  return "$fails"
}

cmd_stand() {
  need docker "установите Docker Desktop"
  cd "$ROOT" || exit 1
  # Lab 11: без сертификатов Mosquitto (:8883) и Caddy (:8443) не стартуют
  [ -f "$ROOT/mosquitto/certs/server.crt" ] || bash "$ROOT/scripts/gen_lab11_certs.sh"
  info "docker compose up -d (Lab 1)"
  docker compose up -d --build || exit 1
  sleep 3
  bash scripts/smoke.sh | tee "$(L 1)/smoke.txt"
}

# ------------------------------------------------------------------ приложение
cmd_app() {  # app <mock|rest|mqtt|ws|nothrottle|ble|ble-sim|chart-bench> [--profile|--release]
  need flutter "установите Flutter SDK"
  local mode="${1:-ws}"; shift || true
  local defs=()
  case "$mode" in
    mock|lab1|lab3) defs+=(--dart-define=USE_MOCK=true) ;;
    rest|lab4|lab5) defs+=(--dart-define=REALTIME=none) ;;
    mqtt|lab6)      defs+=(--dart-define=REALTIME=mqtt) ;;
    ws|lab7)        defs+=(--dart-define=REALTIME=ws) ;;
    nothrottle)     defs+=(--dart-define=REALTIME=ws --dart-define=THROTTLE=false) ;;
    # Lab 8: ble — настоящий Bluetooth (физический телефон); ble-sim — GATT-мост
    # к simulator/ble_peripheral.py (эмулятор); в mock BLE работает как fake.
    ble|lab8)       defs+=(--dart-define=REALTIME=ws --dart-define=BLE=real) ;;
    ble-sim)        defs+=(--dart-define=REALTIME=ws --dart-define=BLE=sim) ;;
    # Lab 11: HTTPS через Caddy (:8443) + SPKI pinning; push через Firebase
    tls|lab11)      defs+=(--dart-define=REALTIME=ws --dart-define=API_TLS=1) ;;
    # Lab 9, измерение 14c: мок отдаёт N точек без прореживания (POINTS=5000)
    chart-bench)    defs+=(--dart-define=USE_MOCK=true --dart-define=CHART_BENCH_POINTS="${POINTS:-5000}") ;;
    *) err "режим: mock|rest|mqtt|ws|nothrottle|ble|ble-sim|tls|chart-bench"; exit 1 ;;
  esac
  local host dev
  dev="$(android_device)" || exit 1
  if [ -n "${HOST:-}" ]; then host="$HOST"
  else case "$dev" in emulator-*) host=10.0.2.2 ;; *) host="$(lan_ip)" ;; esac; fi
  if [[ " ${defs[*]} " == *API_TLS=1* ]]; then
    defs+=(--dart-define=API_BASE_URL="https://$host:8443")
  else
    defs+=(--dart-define=API_BASE_URL="http://$host:8000")
  fi
  defs+=(--dart-define=MQTT_HOST="$host" --dart-define=MQTT_PORT="$(mqtt_port)")
  defs+=(--dart-define=BLE_SIM_HOST="$host")
  info "flutter run [$mode] на $dev, backend=http://$host:8000 $*"
  cd "$MOBILE" && flutter run -d "$dev" "${defs[@]}" "$@"
}

# Порт брокера на компьютере: берём из docker compose (у вас может быть 1884 и т.п.)
mqtt_port() {
  if [ -n "${MQTT_PORT:-}" ]; then echo "$MQTT_PORT"; return; fi
  local p
  p="$(cd "$ROOT" && docker compose port mosquitto 1883 2>/dev/null | tail -1 | sed 's/.*://')"
  echo "${p:-1883}"
}

# Android-устройство: подключённое или эмулятор, который запускаем сами.
android_device() {
  command -v adb >/dev/null || { err "adb не найден: в Android Studio → Settings → Android SDK → SDK Tools поставьте «Android SDK Platform-Tools»" >&2; return 1; }
  local d; d="$(adb devices | awk 'NR>1 && $2=="device"{print $1; exit}')"
  if [ -n "$d" ]; then echo "$d"; return 0; fi
  # какой эмулятор запускать: EMU=<id> ./run.sh app …  (по умолчанию — Pixel, если есть)
  local list emu; list="$(flutter emulators 2>/dev/null | awk -F'•' '/android/{gsub(/ /,"",$1); print $1}')"
  emu="${EMU:-}"
  [ -n "$emu" ] || emu="$(echo "$list" | grep -i pixel | head -1)"
  [ -n "$emu" ] || emu="$(echo "$list" | head -1)"
  [ -n "$emu" ] || { err "нет ни телефона, ни эмулятора. Создайте эмулятор: Android Studio → Device Manager" >&2; return 1; }
  info "запускаю эмулятор $emu (первый запуск ~1 мин)…" >&2
  flutter emulators --launch "$emu" >/dev/null 2>&1
  adb wait-for-device >/dev/null 2>&1
  # ждём полной загрузки: boot_completed И работающий менеджер пакетов (иначе
  # «Can't find service: package» при установке APK)
  local i; for i in $(seq 1 180); do
    [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] \
      && adb shell pm path android 2>/dev/null | grep -q '^package:' && break
    sleep 1
  done
  sleep 3
  adb devices | awk 'NR>1 && $2=="device"{print $1; exit}'
}

# ------------------------------------------------------------------ скриншоты
cmd_shot() {  # shot <лаба 1-12> <имя>  — скриншот экрана эмулятора/телефона
  local lab="${1:-}" name="${2:-}"
  case "$lab" in [1-9]|1[0-2]) ;; *) err "использование: ./run.sh shot <номер лабы 1-12> <имя>    пример: ./run.sh shot 1 list-dark"; exit 1 ;; esac
  has_android || { err "нет запущенного эмулятора/телефона"; exit 1; }
  name="${name:-screen-$(date +%H%M%S)}"
  local out; out="$(L "$lab")/screenshots/$name.png"
  adb exec-out screencap -p > "$out"
  if [ -s "$out" ]; then ok "$(rel "$out")"; else rm -f "$out"; err "скриншот не сохранён"; fi
}

cmd_theme_shots() {  # Lab 1: светлая/тёмная тема
  has_android || { err "нет запущенного эмулятора/телефона"; exit 1; }
  for mode in no yes; do
    adb shell cmd uimode night "$mode" >/dev/null; sleep 2
    if [ "$mode" = yes ]; then cmd_shot 1 list-dark; else cmd_shot 1 list-light; fi
  done
  adb shell cmd uimode night no >/dev/null
  warn "Для планшетной раскладки запустите эмулятор Pixel Tablet и: ./run.sh shot 1 tablet"
}

cmd_textscale() {  # Lab 1/3: крупный системный шрифт
  has_android || { err "нет запущенного эмулятора/телефона"; exit 1; }
  local s="${1:-2.0}"
  adb shell settings put system font_scale "$s" && ok "font_scale=$s (вернуть: ./run.sh textscale 1.0)"
}

cmd_deeplink() {  # Lab 3
  has_android || { err "deep link myiot:// проверяется только на Android-эмуляторе (./run.sh app mock)"; exit 1; }
  local id="${1:-d1}" pkg; pkg="$(app_id)"
  info "deep link myiot://device/$id -> $pkg"
  adb shell am start -W -a android.intent.action.VIEW -d "myiot://device/$id" "$pkg" \
    | tee -a "$(L 3)/deeplink.txt"
}

# ------------------------------------------------------------------ Лаба 2
cmd_fixture() {
  cd "$MOBILE" || exit 1
  local f="test/fixtures/telemetry_stream.jsonl"
  [ -f "$f" ] || { warn "нет $f — использую синтетический fixture"; f="test/fixtures/telemetry_synthetic.jsonl"; }
  local extra=(--now=auto)
  [ "$f" = "test/fixtures/telemetry_synthetic.jsonl" ] && extra=(--now=2026-10-01T02:39:30Z --interval=30)
  info "CLI на $f  →  docs/lab02/fixture.txt"
  dart run tools/telemetry_cli.dart "$f" "${extra[@]}" --quiet | tee "$(L 2)/fixture.txt"
}

cmd_live() {  # живой поток N секунд
  cd "$MOBILE" || exit 1
  local secs="${1:-300}"
  local h="${MQTT_HOST:-127.0.0.1}" port; port="$(mqtt_port)"
  if ! nc -z -G 3 "$h" "$port" 2>/dev/null && ! nc -z -w 3 "$h" "$port" 2>/dev/null; then
    err "MQTT-брокер недоступен на $h:$port"
    echo "   1) стенд запущен?         ./run.sh stand   (или docker compose ps)"
    echo "   2) порт проброшен наружу? docker compose port mosquitto 1883"
    echo "      пусто → в docker-compose.yml у сервиса mosquitto добавьте:"
    echo "        ports:"
    echo "          - \"1883:1883\""
    echo "      и выполните: docker compose up -d mosquitto"
    exit 1
  fi
  info "живой поток MQTT $h:$port, $secs с  →  docs/lab02/live.txt"
  dart run tools/telemetry_cli.dart --mqtt="$h:$port" \
    --topic='tenants/+/devices/+/telemetry' ${MQTT_USER:+--user=$MQTT_USER --pass=$MQTT_PASSWORD} \
    --duration="$secs" --quiet | tee "$(L 2)/live.txt"
}

cmd_bench() {
  cd "$MOBILE" || exit 1
  info "AOT-компиляция CLI (честный замер, не JIT)  →  docs/lab02/bench.txt"
  mkdir -p build
  dart compile exe tools/telemetry_cli.dart -o build/telemetry_cli >/dev/null && \
    ./build/telemetry_cli --bench="${1:-100000}" | tee "$(L 2)/bench.txt"
}

# ------------------------------------------------------------------ Лабы 4–7
cmd_token() {  # token <email> <password>  (нет такого пользователя → зарегистрирует)
  local email="${1:?email}" pass="${2:?password}"
  local base="${API:-http://localhost:8000}/api/v1/auth" body code
  post() {  # post <url> <json|form> <data> → тело в $body, код в $code
    local ct=(-H 'Content-Type: application/json'); [ "$2" = form ] && ct=()
    body="$(curl -sS -w $'\n%{http_code}' ${ct[@]+"${ct[@]}"} -d "$3" "$1")"; code="${body##*$'\n'}"; body="${body%$'\n'*}"
  }
  login() {
    post "$base/login" json "{\"email\":\"$email\",\"password\":\"$pass\"}"
    [ "$code" = 200 ] || { [ "$code" = 422 ] && post "$base/login" form "username=$email&password=$pass"; }
    [ "$code" = 200 ]
  }
  if ! login; then
    warn "логин: HTTP $code $body — пробую зарегистрировать $email"
    post "$base/register" json "{\"email\":\"$email\",\"password\":\"$pass\"}"
    case "$code" in 200|201) ok "зарегистрирован" ;; *) warn "регистрация: HTTP $code $body" ;; esac
    login || { err "логин не удался: HTTP $code $body"
      echo "   подсказка: 422 — сервер не принял email/пароль (нужен обычный email вроде student@example.com и пароль от 8 символов)"
      echo "   список эндпоинтов: ${API:-http://localhost:8000}/docs"; exit 1; }
  fi
  echo "$body" | python3 -c 'import sys,json;print(json.load(sys.stdin)["access_token"])' > "$ROOT/.token"
  ok "токен сохранён в .token (в .gitignore)"
}

cmd_device() {  # виртуальное устройство
  py_need paho paho-mqtt
  local id="${DEVICE:-lab-dev-1}"
  python3 -u "$ROOT/simulator/lab_device.py" --host 127.0.0.1 --port "$(mqtt_port)" --id "$id" --user "${DEV_USER:-$id}" \
    --password "${DEV_PASS:-dev-$id-pass}" --keepalive "${KEEPALIVE:-10}" "$@"
}

msub() {  # mosquitto_sub внутри контейнера брокера
  (cd "$ROOT" && docker compose exec -T mosquitto mosquitto_sub -h localhost "$@")
}

# Текущая команда сервиса simulator (+ CMD образа) с добавленными --user/--password, в JSON
sim_command_with_auth() {
  local ovr="docker-compose.override.yml" cfg img
  # конфиг без нашего override, чтобы не дописать аргументы дважды
  local base; base="$(ls docker-compose.yml docker-compose.yaml compose.yml compose.yaml 2>/dev/null | head -1)"
  cfg="$(docker compose -f "${base:-docker-compose.yml}" config --format json 2>/dev/null)" || return 0
  img="$(cd "$ROOT" && docker compose images -q simulator 2>/dev/null | head -1)"
  CFG="$cfg" IMG_CMD="$( [ -n "$img" ] && docker image inspect -f '{{json .Config.Cmd}}' "$img" 2>/dev/null)" python3 - <<'PY'
import json, os
svc = json.loads(os.environ["CFG"])["services"]["simulator"]
cmd = svc.get("command")
if not cmd:
    try: cmd = json.loads(os.environ.get("IMG_CMD") or "null")
    except Exception: cmd = None
if isinstance(cmd, str): cmd = ["sh", "-c", cmd + " --user simulator --password simulator-pass"]
elif cmd:
    out, skip = [], False
    for a in cmd:                       # убрать старые --user/--password, если были
        if skip: skip = False; continue
        if a in ("--user", "--password"): skip = True; continue
        if a.startswith(("--user=", "--password=")): continue
        out.append(a)
    cmd = out + ["--user", "simulator", "--password", "simulator-pass"]
if cmd: print(json.dumps(cmd))
PY
}

cmd_broker() {  # Lab 6: включить auth + ACL в Mosquitto (restore — откатить)
  cd "$ROOT" || exit 1
  local conf; conf="$(ls mosquitto/config/mosquitto.conf mosquitto/mosquitto.conf 2>/dev/null | head -1)"
  [ -n "$conf" ] || { err "не нашёл mosquitto/mosquitto.conf"; exit 1; }
  local dir; dir="$(dirname "$conf")"
  local ovr="docker-compose.override.yml" mark="# generated by run.sh broker (Lab 6)"
  local svcs; svcs="$(docker compose config --services 2>/dev/null)"
  if [ "${1:-}" = "restore" ]; then
    [ -f "$conf.orig" ] && mv "$conf.orig" "$conf"
    head -1 "$ovr" 2>/dev/null | grep -qF "$mark" && rm -f "$ovr"
    docker compose up -d >/dev/null 2>&1; docker compose restart mosquitto >/dev/null
    mosq_wait_running && ok "брокер снова без аутентификации (как в шаблоне)"
    return
  fi
  if [ -f "$ovr" ] && ! head -1 "$ovr" | grep -qF "$mark"; then
    err "уже есть свой $ovr — не трогаю его. Добавьте в него вручную тома passwd/acl (см. ниже) или переименуйте файл."
    exit 1
  fi
  [ -f "$conf.orig" ] || cp "$conf" "$conf.orig"

  # 1) конфиг: шаблонный lab6 + websocket-листенер 9001, как в исходном конфиге
  { cat mosquitto/config/mosquitto.lab6.conf
    grep -qE '^\s*listener\s+9001' "$conf.orig" && printf '\nlistener 9001\nprotocol websockets\n'
  } > "$conf.new"
  [ "$dir" = "mosquitto/config" ] || cp mosquitto/config/acl "$dir/acl"
  # 2) пользователи (хеши паролей)
  PASSWD_DIR="$dir" bash scripts/mqtt_users.sh 2>&1 | grep -vE "world readable|chmod 0700" | grep -v '^$' || true
  [ -s "$dir/passwd" ] || { err "passwd не создан"; rm -f "$conf.new"; exit 1; }
  chmod 644 "$dir/passwd" "$dir/acl"   # контейнер читает их под своим пользователем
  mv "$conf.new" "$conf"

  # 3) docker-compose.override.yml (compose подхватывает его сам, ваш compose не меняется):
  #    пробрасываем passwd/acl в контейнер и даём backend/simulator логины.
  {
    echo "$mark — удалить: ./run.sh broker restore"
    echo "services:"
    echo "  mosquitto:"
    echo "    volumes:"
    echo "      - ./$dir/passwd:/mosquitto/config/passwd:ro"
    echo "      - ./$dir/acl:/mosquitto/config/acl:ro"
    echo "    healthcheck:"
    echo "      test: [\"CMD-SHELL\", \"mosquitto_pub -h localhost -p 1883 -u backend -P backend-pass -t healthcheck -m ok -q 0 || exit 1\"]"
    if echo "$svcs" | grep -qx backend; then
      echo "  backend:"
      echo "    environment:"
      echo "      MQTT_USERNAME: backend"
      echo "      MQTT_PASSWORD: backend-pass"
    fi
    if echo "$svcs" | grep -qx simulator; then
      # симулятор курса берёт логин из аргументов --user/--password:
      # дописываем их к его текущей команде запуска
      local simcmd; simcmd="$(sim_command_with_auth)"
      echo "  simulator:"
      [ -n "$simcmd" ] && echo "    command: $simcmd"
      echo "    environment:"
      echo "      MQTT_USERNAME: simulator"
      echo "      MQTT_PASSWORD: simulator-pass"
    fi
  } > "$ovr"
  info "пересоздаю mosquitto, backend, simulator с новыми настройками"
  docker compose up -d >/dev/null 2>&1 || docker compose up -d

  if ! mosq_wait_running; then
    err "брокер с новым конфигом не стартует. Лог:"
    docker compose logs --tail=25 mosquitto 2>&1 | sed 's/^/   /'
    warn "откатываю"; cmd_broker restore; exit 1
  fi
  ok "Mosquitto: allow_anonymous=false, пароли, ACL"

  # 4) идёт ли телеметрия теперь, когда анонимов нет
  info "жду телеметрию от симулятора (до 30 с)…"
  local msg; msg="$(docker compose exec -T mosquitto sh -c "timeout 30 mosquitto_sub -h localhost -u backend -P backend-pass -t 'tenants/+/devices/+/telemetry' -v -C 1" 2>&1)"
  if [ -n "$msg" ] && ! echo "$msg" | grep -qiE "error|refused|not authori"; then
    ok "телеметрия идёт под логином: $(echo "$msg" | head -1 | cut -c1-90)"
  else
    warn "телеметрии нет: симулятор, видимо, не знает про логин/пароль. Лог симулятора:"
    docker compose logs --tail=10 simulator 2>&1 | sed 's/^/   /'
    echo "   Пришлите этот вывод — подскажу переменные. Откат: ./run.sh broker restore"
  fi
  echo "   анонимное подключение:"
  docker compose exec -T mosquitto sh -c "timeout 5 mosquitto_sub -h localhost -t '#' -C 1" 2>&1 | head -1 | sed 's/^/   /'
  warn "Проверка ACL: ./run.sh acl-test     Откат: ./run.sh broker restore"
}

# ждём, пока контейнер брокера реально запущен (не «restarting»), до 20 с
mosq_wait_running() {  # running и счётчик рестартов не растёт 4 с подряд
  local id st prev="" stable=0 i
  id="$(cd "$ROOT" && docker compose ps -aq mosquitto)"
  for i in $(seq 1 25); do
    st="$(docker inspect -f '{{.State.Status}} {{.RestartCount}}' "$id" 2>/dev/null)"
    if [ "${st%% *}" = running ] && [ "$st" = "$prev" ]; then stable=$((stable+1)); else stable=0; fi
    [ "$stable" -ge 4 ] && return 0
    prev="$st"; sleep 1
  done
  return 1
}

cmd_fanout() {  # Lab 7: второй инстанс backend; WS-клиент на нём получает точки, принятые первым
  cd "$ROOT" || exit 1
  local base; base="$(ls docker-compose.yml docker-compose.yaml compose.yml compose.yaml 2>/dev/null | head -1)"
  local files=(-f "$base"); [ -f docker-compose.override.yml ] && files+=(-f docker-compose.override.yml)
  files+=(-f docker-compose.fanout.yml)
  if [ "${1:-}" = "stop" ]; then
    docker compose "${files[@]}" rm -sf backend2 >/dev/null 2>&1; ok "backend2 остановлен"; return
  fi
  # docker compose --scale не подходит: у backend фиксированные container_name и порт 8000
  cat > docker-compose.fanout.yml <<YML
# generated by run.sh fanout (Lab 7) — второй инстанс backend на порту 8001
services:
  backend2:
    extends:
      file: $base
      service: backend
    container_name: miot-backend2
    ports: !override
      - "8001:8000"
    environment:
      ENABLE_MQTT: "false"   # MQTT принимает только первый инстанс
      SEED_DEMO: "false"
YML
  if [ -f docker-compose.override.yml ] && grep -q "MQTT_USERNAME" docker-compose.override.yml; then :; fi
  info "запускаю backend2 (порт 8001, без MQTT-ingest)"
  docker compose "${files[@]}" up -d --build backend2 || { err "не удалось запустить backend2"; exit 1; }
  local i; for i in $(seq 1 40); do curl -fsS localhost:8001/healthz >/dev/null 2>&1 && break; sleep 1; done
  curl -fsS localhost:8001/healthz >/dev/null 2>&1 || { err "backend2 не отвечает"; docker compose "${files[@]}" logs --tail=20 backend2; exit 1; }
  ok "backend2 работает: MQTT принимает backend (8000), WS-клиенты подключаются к backend2 (8001)"
  local tok=""; [ -f "$ROOT/.token" ] && tok="$(cat "$ROOT/.token")"
  [ -n "$tok" ] || { err "сначала ./run.sh token <email> <password>"; exit 1; }
  py_need websockets websockets
  info "10 WS-клиентов к backend2 × 20 с  →  docs/lab07/fanout.txt"
  { echo "== Redis fan-out: ingest на backend (8000), WS-клиенты на backend2 (8001)"
    python3 -u "$ROOT/scripts/experiments.py" ws-load --token "$tok" --clients 10 --seconds 20 \
      --ws ws://localhost:8001/ws/telemetry
    echo "Если n > 0: точки, принятые инстансом A, дошли до клиентов инстанса B через Redis pub/sub ✔"
  } | tee "$(L 7)/fanout.txt"
  warn "остановить второй инстанс: ./run.sh fanout stop"
}

cmd_acl_test() {  # Lab 6: скомпрометированное устройство не видит/не пишет чужие топики
  mosq_wait_running || { err "брокер не запущен (docker compose logs mosquitto)"; exit 1; }
  cd "$ROOT" || exit 1
  mx() { docker compose exec -T mosquitto sh -c "$1" 2>&1; }
  local T=tenants/t1/devices out
  out="$(L 6)/acl.txt"
  {
    echo "== $(date '+%F %T')  ACL-проверка: логин MQTT = dev-000"
    echo
    echo "1) dev-000 подписан на КОМАНДЫ чужого устройства dev-001; backend шлёт dev-001 команду"
    echo "   (Mosquitto 2 подтверждает подписку, но по ACL не доставляет чужие сообщения)"
    mx "timeout 6 mosquitto_sub -h localhost -u dev-000 -P dev-dev-000-pass -t '$T/dev-001/commands/req' -v | grep -c ACL-CMD" > /tmp/miot_acl_cmd.txt &
    sleep 1
    mx "mosquitto_pub -h localhost -u backend -P backend-pass -t '$T/dev-001/commands/req' -m '{\"command_id\":\"ACL-CMD\",\"action\":\"relay\",\"params\":{\"on\":true}}'" | sed 's/^/   /'
    wait
    local cmdn; cmdn="$(tr -dc 0-9 </tmp/miot_acl_cmd.txt)"; rm -f /tmp/miot_acl_cmd.txt
    [ "${cmdn:-0}" = 0 ] && echo "   получено dev-000: 0 → чужие команды не видны ✔" \
                         || echo "   получено dev-000: $cmdn ✘ ACL не сработал"
    echo
    echo "2) dev-000 публикует телеметрию ОТ ИМЕНИ dev-001; наблюдатель backend слушает 6 с"
    mx "timeout 6 mosquitto_sub -h localhost -u backend -P backend-pass -t '$T/+/telemetry' -v | grep -c ACL-FAKE" > /tmp/miot_acl_fake.txt &
    sleep 1
    mx "mosquitto_pub -h localhost -u dev-000 -P dev-dev-000-pass -t '$T/dev-001/telemetry' -m '{\"metric\":\"temperature\",\"value\":99,\"note\":\"ACL-FAKE\"}'" | sed 's/^/   /'
    wait
    local fake; fake="$(tr -dc 0-9 </tmp/miot_acl_fake.txt)"; rm -f /tmp/miot_acl_fake.txt
    [ "${fake:-0}" = 0 ] && echo "   доставлено подписчикам: 0 → брокер отбросил подделку ✔" \
                         || echo "   доставлено: $fake ✘ ACL не сработал"
    echo
    echo "3) контроль: dev-000 публикует СВОЮ телеметрию — она доходит"
    mx "timeout 6 mosquitto_sub -h localhost -u backend -P backend-pass -t '$T/dev-000/telemetry' -v | grep -c ACL-OWN" > /tmp/miot_acl_own.txt &
    sleep 1
    mx "mosquitto_pub -h localhost -u dev-000 -P dev-dev-000-pass -t '$T/dev-000/telemetry' -m '{\"metric\":\"temperature\",\"value\":21,\"note\":\"ACL-OWN\"}'" | sed 's/^/   /'
    wait
    local own; own="$(tr -dc 0-9 </tmp/miot_acl_own.txt)"; rm -f /tmp/miot_acl_own.txt
    [ "${own:-0}" -ge 1 ] && echo "   доставлено: $own ✔" || echo "   доставлено: 0 (проверьте пароль dev-000)"
    echo
    echo "4) анонимное подключение"
    mx "timeout 5 mosquitto_sub -h localhost -t '#' -C 1" | head -1 | sed 's/^/   /'
    echo
    echo "== лог брокера (отказы ACL):"
    docker compose logs --tail=80 mosquitto 2>&1 | grep -iE "denied|not authori" | tail -6 | sed 's/^/   /'
  } | tee "$out"
}

cmd_exp() {  # эксперименты: lwt | cmd | api | ws
  py_need paho paho-mqtt
  local what="${1:-}"; shift || true
  local tok=""; [ -f "$ROOT/.token" ] && tok="$(cat "$ROOT/.token")"
  case "$what" in
    lwt) info "≈ 1 мин: два обрыва связи и время до offline  →  docs/lab06/lwt.txt"
         python3 -u "$ROOT/scripts/experiments.py" lwt --port "$(mqtt_port)" --device "${DEVICE:-lab-dev-1}" \
           --user "${MQTT_USER:-backend}" --password "${MQTT_PASSWORD:-backend-pass}" "$@" | tee "$(L 6)/lwt.txt" ;;
    cmd) python3 -u "$ROOT/scripts/experiments.py" cmd-latency --port "$(mqtt_port)" --device "${DEVICE:-lab-dev-1}" -n 10 \
           --user "${MQTT_USER:-backend}" --password "${MQTT_PASSWORD:-backend-pass}" "$@" | tee "$(L 6)/cmd-latency.txt" ;;
    api) [ -n "$tok" ] || { err "сначала ./run.sh token <email> <password>"; exit 1; }
         python3 "$ROOT/scripts/experiments.py" api-load --token "$tok" -n 200 "$@" | tee "$(L 4)/api-load.txt" ;;
    ws)  [ -n "$tok" ] || { err "сначала ./run.sh token <email> <password>"; exit 1; }
         py_need websockets websockets
         info "100 WS-клиентов × 60 с, задержка доставки backend → клиент  →  docs/lab07/ws-load.txt"
         python3 -u "$ROOT/scripts/experiments.py" ws-load --token "$tok" --clients 100 --seconds 60 "$@" | tee "$(L 7)/ws-load.txt" ;;
    refresh) [ $# -ge 2 ] || { err "exp refresh <email> <password>"; exit 1; }
         bash "$ROOT/scripts/refresh_demo.sh" "$@" | tee "$(L 5)/refresh-flow.txt" ;;
    series) info "время ответа и размер ряда: 1 ч / 24 ч / 30 д / 1 год  →  docs/lab09/server-bench.txt"
         python3 -u "$ROOT/scripts/analytics_bench.py" --device "${DEVICE:-dev-000}" "$@" | tee "$(L 9)/server-bench.txt" ;;
    *) err "exp lwt|cmd|api|ws|refresh|series"; exit 1 ;;
  esac
}

# ------------------------------------------------------------------ Лабы 8–9
cmd_ble_device() {  # Lab 8: виртуальная BLE-периферия (TCP-мост; --transport ble — настоящий BLE)
  py_need cryptography cryptography
  info "периферия Lab 8: порт 8766 (эмулятор: ./run.sh app ble-sim). MTU 23: --max-mtu 23"
  python3 -u "$ROOT/simulator/ble_peripheral.py" --serial "${DEVICE:-MIOT-ENV-0001}" "$@"
}

cmd_ble_test() {  # Lab 8: приложение <-> Python-периферия при MTU 23 и 247
  py_need cryptography cryptography
  local log; log="$(L 8)/sim-bridge.txt"; : > "$log"
  for mtu in 23 247; do
    python3 -u "$ROOT/simulator/ble_peripheral.py" --port 8766 --max-mtu "$mtu" >> "$log" 2>&1 &
    local pid=$!; sleep 1.5
    echo "===== периферия max MTU $mtu" >> "$log"
    (cd "$MOBILE" && flutter test test/ble/sim_bridge_test.dart 2>&1 | grep -E "MTU=|passed|failed|\[E\]|skip") | tee -a "$log"
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  done
  ok "лог: $(rel "$log")"
}

cmd_history() {  # Lab 9: история в БД стенда + обновление агрегатов
  need docker "установите Docker Desktop"
  python3 -u "$ROOT/scripts/gen_history.py" --device "${DEVICE:-dev-000}" "$@" | tee "$(L 9)/history.txt"
}

cmd_proof() {  # Lab 5: токена нет в открытом виде в shared_prefs
  has_android || { err "проверка shared_prefs — только на Android-эмуляторе"; exit 1; }
  local pkg; pkg="$(app_id)"
  rcat() { adb shell "run-as $pkg cat shared_prefs/$1 2>/dev/null" </dev/null; }
  info "shared_prefs приложения $pkg  →  docs/lab05/proof-shared-prefs.txt"
  {
    echo "== файлы"; adb shell "run-as $pkg ls shared_prefs" </dev/null
    echo; echo "== 1) обычные настройки (FlutterSharedPreferences.xml): ищем token/refresh/access"
    rcat FlutterSharedPreferences.xml | grep -iE 'token|refresh|access' || echo "НЕ НАЙДЕНО ✔ (токенов в открытом виде нет)"
    echo; echo "== 2) защищённое хранилище (FlutterSecureStorage.xml): значения зашифрованы AES, ключ в Android Keystore"
    rcat FlutterSecureStorage.xml | sed -E 's/(>[^<]{24})[^<]*</\1…</' | head -8
  } | tee "$(L 5)/proof-shared-prefs.txt"
}

# ------------------------------------------------------------------ Lab 10
# Python для симуляторов Lab 10: venv в корне (Homebrew-Python не даёт pip --user)
venv_py() {
  local py="$ROOT/.venv/bin/python"
  if [ ! -x "$py" ]; then
    info "создаю .venv (cryptography, paho-mqtt, qrcode)"
    python3 -m venv "$ROOT/.venv" || exit 1
  fi
  "$py" -c "import cryptography, paho.mqtt, qrcode" 2>/dev/null \
    || "$py" -m pip install -q cryptography "paho-mqtt>=2" "qrcode[pil]" || exit 1
  echo "$py"
}

cmd_make_device() {  # make-device [--ttl-minutes 0|--reset <id>] — «завод»: QR-наклейка
  local py; py="$(venv_py)" || exit 1
  "$py" "$ROOT/scripts/make_device.py" "$@"
}

cmd_prov_device() {  # prov-device [--reject-config|--no-hello|--max-mtu 247] — устройство в режиме настройки
  local py qr; py="$(venv_py)" || exit 1
  [ -s "$(L 10)/qr/last.txt" ] || "$py" "$ROOT/scripts/make_device.py" >/dev/null || exit 1
  qr="$(cat "$(L 10)/qr/last.txt")"
  info "устройство из $(rel "$(L 10)/qr/last.txt"), BLE (GATT-over-TCP) :8767, брокер :$(mqtt_port)"
  info "сети: MIoT-Lab / miot-lab-2g (ок), MIoT-Lab-5G (5 ГГц), MIoT-NoInternet (без интернета)"
  "$py" -u "$ROOT/simulator/provisionable_device.py" --qr "$qr" --mqtt-port "$(mqtt_port)" "$@"
}

cmd_prov_e2e() {  # Lab 10: все сценарии + 5 замеров (Python-клиент и код приложения)
  local py; py="$(venv_py)" || exit 1
  local d; d="$(L 10)"
  info "сценарии provisioning (скрипт в роли приложения)  -> $(rel "$d")/e2e.txt"
  MQTT_PORT="$(mqtt_port)" "$py" -u "$ROOT/scripts/provision_e2e.py" --runs 5 2>&1 | tee "$d/e2e.txt"
  info "код приложения (BleProvisioner + REST) против стенда -> $(rel "$d")/app-e2e.txt"
  (cd "$MOBILE" && PROV_E2E=1 MQTT_PORT="$(mqtt_port)" flutter test test/provisioning/sim_provisioning_e2e_test.dart 2>&1 \
    | grep -v '\[device\]' | grep -E "замер|→|ИТОГ|passed|failed|\[E\]" ) | tee "$d/app-e2e.txt"
  info "unit/widget-тесты Lab 10 -> $(rel "$d")/tests.txt"
  (cd "$MOBILE" && flutter test test/provisioning 2>&1 | tail -3) | tee "$d/tests.txt"
  docker run --rm -v "$ROOT/backend:/app" -w /app miot-backend \
    sh -c "pip install -q pytest >/dev/null 2>&1; python -m pytest -q tests/test_provisioning.py 2>&1 | tail -2" \
    | tee -a "$d/tests.txt"
}

# ------------------------------------------------------------------ Lab 11
cmd_certs() {  # PKI стенда: CA, HTTPS API + запасной пин, MQTT TLS, сертификаты устройств
  bash "$ROOT/scripts/gen_lab11_certs.sh" "$@" && (cd "$ROOT" && docker compose restart api-tls mosquitto)
}

cmd_firebase_setup() {  # Firebase-проект через gcloud (нужен gcloud auth login)
  bash "$ROOT/scripts/firebase_setup.sh" "$@" && (cd "$ROOT" && docker compose up -d --build backend)
}

cmd_alert() {  # alert <threshold|critical|anomaly|offline|clear> [--device X]
  local py; py="$(venv_py)" || exit 1
  MQTT_PORT="$(mqtt_port)" "$py" "$ROOT/scripts/alert_scenarios.py" "$@"
}

cmd_push_matrix() {  # 4 типа × 3 состояния (нужен эмулятор с приложением в режиме tls)
  venv_py >/dev/null || exit 1
  bash "$ROOT/scripts/push_matrix.sh"
}

cmd_mitm() {  # mitmproxy против сетевого стека приложения: до/после pinning
  need mitmdump "brew install mitmproxy"
  local d; d="$(L 11)/mitm"; mkdir -p "$d"; local py; py="$(venv_py)" || exit 1
  [ -f "$ROOT/certs/api/backup.crt" ] || {
    openssl req -new -key "$ROOT/certs/api/backup.key" -subj "/O=MIoT Lab/CN=miot-api" -out /tmp/miot-b.csr 2>/dev/null
    printf "subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n" > /tmp/miot-b.ext
    openssl x509 -req -in /tmp/miot-b.csr -CA "$ROOT/certs/ca.crt" -CAkey "$ROOT/certs/ca.key" -CAcreateserial \
      -days 30 -extfile /tmp/miot-b.ext -out "$ROOT/certs/api/backup.crt" 2>/dev/null; }
  rm -f "$d/flows.mitm"
  mitmdump -p 8081 --set ssl_insecure=true --flow-detail 3 -w "$d/flows.mitm" > "$d/mitmdump.log" 2>&1 &
  local mp=$!
  (cd "$ROOT" && "$py" scripts/backup_key_server.py 8444) & local bp=$!
  sleep 4
  (cd "$MOBILE" && MITM_E2E=1 BACKUP_PORT=8444 MITM_CA="$HOME/.mitmproxy/mitmproxy-ca-cert.pem" \
    flutter test test/security/mitm_test.dart 2>&1 | grep -E "^\[|пин сервера|passed|failed") | tee "$d/app-test.txt"
  kill "$mp" "$bp" 2>/dev/null; wait "$mp" "$bp" 2>/dev/null
  {
    echo; echo "== что досталось атакующему (журнал mitmdump, по заголовку X-Scenario)"
    for sc in A-http B-https-no-pin C-pin-after-request D-pin-in-handshake; do
      printf "  %-22s запросов: %s, пароль: %s, Bearer-токен: %s\n" "$sc" \
        "$(grep -c "x-scenario: $sc" "$d/mitmdump.log")" \
        "$(grep -A12 "x-scenario: $sc" "$d/mitmdump.log" | grep -c '"password"')" \
        "$(grep -B2 -A3 "x-scenario: $sc" "$d/mitmdump.log" | grep -ci 'authorization: Bearer')"
    done
  } | tee -a "$d/app-test.txt"
  ok "журнал атакующего: $(rel "$d")/mitmdump.log"
}

cmd_security() {  # BOLA, rate limit, replay, свежесть client_ts, аудит
  local py; py="$(venv_py)" || exit 1
  "$py" -c "import websockets" 2>/dev/null || "$py" -m pip install -q websockets
  "$py" -u "$ROOT/scripts/security_checks.py" | tee "$(L 11)/security-checks.txt"
}

cmd_mqtt_tls() {  # mTLS :8883 и изоляция устройств по ACL
  local py; py="$(venv_py)" || exit 1
  (cd "$ROOT" && "$py" -u scripts/mqtt_tls_check.py) | tee "$(L 11)/mqtt-tls.txt"
}

cmd_lab11() {  # всё автоматическое Lab 11 подряд
  local py; py="$(venv_py)" || exit 1
  "$py" "$ROOT/scripts/debounce_calc.py" | tee "$(L 11)/debounce.txt"
  cmd_security; cmd_mqtt_tls; cmd_mitm
  bash "$ROOT/scripts/apk_check.sh"
  (cd "$MOBILE" && flutter test test/security test/provisioning 2>&1 | tail -1) | tee "$(L 11)/tests.txt"
  docker run --rm -v "$ROOT/backend:/app" -w /app miot-backend \
    sh -c "pip install -q pytest >/dev/null 2>&1; python -m pytest -q tests 2>&1 | tail -1" | tee -a "$(L 11)/tests.txt"
}

# ------------------------------------------------------------------ Lab 12
cmd_sync_check() {  # backend offline-sync на живом стенде: /sync, 410 expired, 409 conflict, LWW
  local py; py="$(venv_py)" || exit 1
  "$py" -u "$ROOT/scripts/lab12_sync_check.py" | tee "$(L 12)/sync-checks.txt"
}

cmd_offline_tests() {  # unit-тесты offline/sync (outbox, backoff, TTL, конфликты, кеш, миграция) + backend
  (cd "$MOBILE" && flutter test test/offline test/auth 2>&1 | tail -1) | tee "$(L 12)/unit-tests.txt"
  docker run --rm -v "$ROOT/backend:/app" -w /app miot-backend \
    sh -c "pip install -q pytest >/dev/null 2>&1; python -m pytest -q tests 2>&1 | tail -1" | tee -a "$(L 12)/unit-tests.txt"
}

# флаги сборки «эмулятор ↔ стенд» (массив: zsh/bash не склеивают их в одну строку)
STAND_DEFINES=(--dart-define=REALTIME=ws --dart-define=API_BASE_URL=https://10.0.2.2:8443
  --dart-define=MQTT_HOST=10.0.2.2 --dart-define=MQTT_PORT=1884)

need_emulator() { has_android || { err "нет запущенного эмулятора/телефона (adb devices)"; exit 1; }; }

cmd_offline_it() {  # integration: offline-команда → sync, просрочка, конфликт порога (эмулятор + стенд)
  need_emulator
  (cd "$MOBILE" && flutter test integration_test/offline_sync_test.dart "${STAND_DEFINES[@]}" 2>&1 \
    | grep -E "IT1|\+[0-9]+|All tests|failed|Expected|Actual") | tee "$(L 12)/integration-tests.txt"
}

cmd_offline_demo() {  # шаг 14: Airplane Mode, 3 команды, сеть, синхронизация; видео + скриншоты
  need_emulator
  local py; py="$(venv_py)" || exit 1
  info "сборка для стенда и установка"
  (cd "$MOBILE" && flutter build apk --debug "${STAND_DEFINES[@]}" >/dev/null && \
    adb install -r build/app/outputs/flutter-apk/app-debug.apk >/dev/null) || exit 1
  "$py" -u "$ROOT/scripts/lab12_offline_demo.py" | tee "$(L 12)/offline-demo.txt"
}

cmd_sync_bench() {  # 13d: «6 ч offline + 20 команд» → время до пустой очереди (5 повторов × 2 варианта)
  need_emulator
  (cd "$MOBILE" && flutter test integration_test/sync_bench_test.dart "${STAND_DEFINES[@]}" 2>&1 \
    | grep -E "BENCH|All tests|failed|Expected|Actual") | tee "$(L 12)/sync-bench.txt"
}

cmd_frame_bench() {  # 13b: frame timings дашборда до/после drift watch() (profile, 3 прогона)
  need_emulator
  local d; d="$(L 12)/frames"; mkdir -p "$d"
  for i in 1 2 3; do
    (cd "$MOBILE" && flutter drive --profile --no-dds --driver=test_driver/perf_driver.dart \
      --target=integration_test/dashboard_perf_test.dart 2>&1 | grep -E "All tests|failed" | tail -1)
    cp "$MOBILE/build/lab12_dashboard_frames.json" "$d/run$i.json"
  done
  "$(venv_py)" "$ROOT/scripts/lab12_frames_summary.py" "$d" | tee "$(L 12)/frame-timings.txt"
}

cmd_db_size() {  # 13a: размер БД после 24 ч потока (фикстура) с лимитом и без
  (cd "$MOBILE" && flutter test test/bench --dart-define=BENCH=true 2>&1 | grep -E "Фикстура|лимит|passed|fail") \
    | tee "$(L 12)/db-size-latest.txt"
}

cmd_battery() {  # 13c: батарея 2 ч fg + 2 ч bg (WS закрыт) + 2 ч bg (WS открыт), profile-сборки
  need_emulator
  local fg="${FG_MIN:-120}" bg="${BG_MIN:-120}" phases="${PHASES:-fg,bg_closed,bg_open}"
  # продолжение (PHASES задан) — те же APK, что у уже снятых фаз, без пересборки
  if [ -n "${PHASES:-}" ] && [ -f "$MOBILE/build/lab12-normal.apk" ] && [ -f "$MOBILE/build/lab12-keepws.apk" ]; then
    info "продолжение замера ($phases) на прежних APK"
  else
  (cd "$MOBILE" && flutter build apk --profile "${STAND_DEFINES[@]}" --dart-define=KEEP_REALTIME_IN_BG=true >/dev/null \
    && cp build/app/outputs/flutter-apk/app-profile.apk build/lab12-keepws.apk \
    && flutter build apk --profile "${STAND_DEFINES[@]}" >/dev/null \
    && cp build/app/outputs/flutter-apk/app-profile.apk build/lab12-normal.apk) || exit 1
  fi
  "$(venv_py)" -u "$ROOT/scripts/lab12_battery.py" "$fg" "$bg" "$phases"
  "$(venv_py)" "$ROOT/scripts/lab12_battery_summary.py" | tee "$(L 12)/battery.txt"
}

cmd_coverage() {  # покрытие: domain (цель ≥ 75 %) и слой sync
  (cd "$MOBILE" && flutter test --coverage >/dev/null 2>&1)
  "$(venv_py)" "$ROOT/scripts/lab12_coverage.py" "$MOBILE/coverage/lcov.info" | tee "$(L 12)/coverage.txt"
}

cmd_lab12() {  # всё автоматическое Lab 12 (кроме батареи — 6 ч, отдельно: ./run.sh battery)
  cmd_sync_check; cmd_offline_tests; cmd_coverage; cmd_db_size
  if has_android; then cmd_offline_it; cmd_sync_bench; cmd_frame_bench; cmd_offline_demo
  else warn "эмулятора нет — integration, sync-bench, frame-bench, offline-demo пропущены"; fi
  local py; py="$(venv_py)" || exit 1
  "$py" -u "$ROOT/scripts/security_checks.py" | tail -3 | tee "$(L 12)/regression-lab11.txt"
}

cmd_help() {
  cat <<'HELP'
Использование: ./run.sh <команда>
Результаты и скриншоты: docs/lab01 … docs/lab12, docs/security (report.md, *.txt, screenshots/)

  Подготовка и проверка
    doctor                    flutter doctor -v                           -> lab01
    stand                     docker compose up + smoke-тест стенда       -> lab01
    check                     analyze + тесты всех лаб                    -> lab01..lab07/tests.txt

  Приложение (эмулятор запускается сам)
    app mock                  мок-данные                                  Lab 1, 3
    app rest                  REST + JWT                                  Lab 4, 5
    app mqtt                  live через MQTT                             Lab 6
    app ws                    live через WebSocket                        Lab 7
    app nothrottle --profile  эксперимент 7a «без throttling»

  Скриншоты эмулятора
    shot <лаба> <имя>         пример: ./run.sh shot 3 detail-dark         -> lab0N/screenshots/
    theme-shots               светлая и тёмная тема                       -> lab01/screenshots/
    textscale 2.0             крупный шрифт (1.0 — вернуть)               Lab 1, 3
    deeplink [id]             myiot://device/<id>                         -> lab03

  Лаба 2
    fixture | live [сек] | bench [N]                                      -> lab02

  Лабы 4-7
    token <email> <pw>        access-токен для экспериментов
    exp api                   200 запросов, p50/p95                       -> lab04
    exp refresh <email> <pw>  п. 10c/10d: refresh и reuse detection      -> lab05
    proof                     токена нет в shared_prefs                   -> lab05
    broker [restore]          auth+ACL в Mosquitto                        Lab 6
    acl-test | exp lwt | exp cmd                                          -> lab06
    device [--no-ack|--hz 20] виртуальное устройство с LWT                Lab 6, 7
    exp ws                    100 WS-клиентов, p95                        -> lab07

  Лаба 8 (BLE)
    app mock                  BLE = виртуальное устройство в памяти (путь D)
    ble-device [--max-mtu 23] Python-периферия, GATT поверх TCP :8766
    app ble-sim               приложение на эмуляторе <-> ble-device
    app ble                   настоящий Bluetooth (физический телефон)
    ble-test                  приложение <-> периферия, MTU 23 и 247      -> lab08

  Лаба 9 (аналитика)
    history --days 30         история в БД + обновление агрегатов         -> lab09
    exp series                время ответа/размер: 1ч, 24ч, 30д, 1 год    -> lab09
    POINTS=5000 ./run.sh app chart-bench --profile   рендеринг N точек (DevTools)

  Лаба 10 (provisioning)
    make-device               «завод»: устройство + QR (терминал и PNG)  -> lab10/qr/
    make-device --ttl-minutes 0   код, который уже истёк (сценарий 410)
    prov-device               устройство в режиме настройки, BLE :8767
    prov-device --reject-config | --no-hello   отказ конфигурации / не выходит на связь
    app ble-sim               приложение на эмуляторе: «Добавить» -> «Ввести код вручную»
    app mock                  всё в памяти: кнопка «Демо-устройство», пароль miot-lab-2g
    prov-e2e                  все сценарии ошибок + 5 замеров              -> lab10

  Лаба 11 (push + безопасность)
    certs [--force]           PKI: CA, HTTPS :8443 + запасной пин, MQTT TLS :8883
    firebase-setup [ID]       Firebase-проект через gcloud (сначала: gcloud auth login)
    app tls                   приложение по HTTPS с SPKI-пином, push через FCM
    alert threshold|critical|anomaly|offline|clear [--device X]
    push-matrix               4 типа × 3 состояния на эмуляторе           -> lab11/push-matrix.txt
    mitm                      mitmproxy до/после pinning                  -> lab11/mitm/
    security                  BOLA, rate limit, replay, аудит            -> lab11/security-checks.txt
    mqtt-tls                  mTLS и изоляция устройств                   -> lab11/mqtt-tls.txt
    lab11                     всё автоматическое подряд (+ APK, дребезг, тесты)

  Lab 12 — offline + синхронизация (docs/architecture/offline-sync.md)
    sync-check                /sync, курсор, BOLA, 410 expired, 409 conflict, LWW -> lab12/sync-checks.txt
    offline-tests             unit: outbox, backoff, TTL, конфликты, кеш, миграция -> lab12/unit-tests.txt
    coverage                  покрытие domain / sync (lcov)               -> lab12/coverage.txt
    offline-it                integration на эмуляторе против стенда (3)   -> lab12/integration-tests.txt
    offline-demo              Airplane Mode: 3 команды → сеть → sync, видео -> lab12/offline-demo.txt, *.mp4
    sync-bench                13d: «6 ч offline + 20 команд», 5 повторов   -> lab12/sync-bench.txt
    frame-bench               13b: кадры дашборда до/после watch(), profile -> lab12/frame-timings.txt
    db-size                   13a: размер БД после 24 ч потока (фикстура) -> lab12/db-size-latest.txt
    battery                   13c: 2 ч fg + 2 ч bg ×2 (FG_MIN/BG_MIN, PHASES=bg_closed,bg_open — продолжить)      -> lab12/battery.txt, battery/
    lab12                     всё автоматическое подряд (кроме battery)
HELP
}

case "${1:-help}" in
  doctor) cmd_doctor ;;
  setup) cmd_setup ;;
  check) cmd_check ;;
  stand) cmd_stand ;;
  app) shift; cmd_app "$@" ;;
  shot) shift; cmd_shot "$@" ;;
  theme-shots) cmd_theme_shots ;;
  textscale) shift; cmd_textscale "$@" ;;
  deeplink) shift; cmd_deeplink "$@" ;;
  fixture) cmd_fixture ;;
  live) shift; cmd_live "$@" ;;
  bench) shift; cmd_bench "$@" ;;
  token) shift; cmd_token "$@" ;;
  device) shift; cmd_device "$@" ;;
  broker) shift; cmd_broker "$@" ;;
  acl-test) cmd_acl_test ;;
  fanout) shift; cmd_fanout "$@" ;;
  exp) shift; cmd_exp "$@" ;;
  proof) cmd_proof ;;
  ble-device) shift; cmd_ble_device "$@" ;;
  ble-test) cmd_ble_test ;;
  history) shift; cmd_history "$@" ;;
  make-device) shift; cmd_make_device "$@" ;;
  prov-device) shift; cmd_prov_device "$@" ;;
  prov-e2e) cmd_prov_e2e ;;
  certs) shift; cmd_certs "$@" ;;
  firebase-setup) shift; cmd_firebase_setup "$@" ;;
  alert) shift; cmd_alert "$@" ;;
  push-matrix) cmd_push_matrix ;;
  mitm) cmd_mitm ;;
  security) cmd_security ;;
  mqtt-tls) cmd_mqtt_tls ;;
  lab11) cmd_lab11 ;;
  sync-check) cmd_sync_check ;;
  offline-tests) cmd_offline_tests ;;
  coverage) cmd_coverage ;;
  offline-it) cmd_offline_it ;;
  offline-demo) cmd_offline_demo ;;
  sync-bench) cmd_sync_bench ;;
  frame-bench) cmd_frame_bench ;;
  db-size) cmd_db_size ;;
  battery) cmd_battery ;;
  lab12) cmd_lab12 ;;
  *) cmd_help ;;
esac

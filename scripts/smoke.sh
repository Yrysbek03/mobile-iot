#!/usr/bin/env bash
# Smoke-проверка стенда: контейнеры, backend /healthz, OpenAPI, телеметрия в MQTT, Redis.
#   bash scripts/smoke.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
API="${API:-http://localhost:8000}"

# логин MQTT берём из .env, если он там есть (шаблон курса может требовать авторизацию)
if [ -f .env ]; then
  for k in MQTT_USER MQTT_USERNAME MQTT_PASSWORD; do
    v="$(grep -E "^$k=" .env | tail -1 | cut -d= -f2- | tr -d '"'"'"'\r')"
    [ -n "$v" ] && [ -z "${!k:-}" ] && export "$k=$v"
  done
fi
MQTT_USER="${MQTT_USER:-${MQTT_USERNAME:-}}"
# Lab 6: после `run.sh broker` анонимный доступ выключен (docker-compose.override.yml) —
# проверяем учёткой backend, которая читает tenants/#
if [ -z "$MQTT_USER" ] && [ -f docker-compose.override.yml ] && grep -q "MQTT_USERNAME: backend" docker-compose.override.yml; then
  MQTT_USER=backend; MQTT_PASSWORD="${MQTT_PASSWORD:-backend-pass}"
fi
AUTH=()
[ -n "$MQTT_USER" ] && AUTH=(-u "$MQTT_USER" -P "${MQTT_PASSWORD:-}")

ok=0; fail=0
pass() { echo "✔ $1"; ok=$((ok+1)); }
bad()  { echo "✘ $1"; fail=$((fail+1)); }

# 1. контейнеры
running="$(docker compose ps --format '{{.Service}} {{.State}}' 2>/dev/null | awk '$2=="running"{print $1}' | sort | tr '\n' ' ')"
if echo " $running" | grep -q " backend "; then
  pass "docker compose: запущены сервисы: $running"
else
  bad "docker compose: backend не запущен (запущены: ${running:-ничего})"
fi

# 2-3. backend
curl -fsS "$API/healthz" 2>/dev/null | grep -q ok && pass "backend /healthz -> ok" || bad "backend /healthz не отвечает ($API/healthz)"
curl -fsS "$API/openapi.json" 2>/dev/null | grep -q openapi && pass "OpenAPI доступен ($API/docs)" || bad "OpenAPI недоступен"

# 4. телеметрия: симулятору нужно несколько секунд после старта — ждём до 30 с.
# Внутри контейнера используем `timeout`, а не `mosquitto_sub -W`
# (с -W через docker exec бывает «Bad file descriptor»).
# Сначала — внутри контейнера брокера (так же, как ручная проверка Lab 1).
# Локальный mosquitto_sub на macOS с «localhost» уходит на IPv6 и даёт
# «Error: Bad file descriptor», поэтому он только запасной вариант и с 127.0.0.1.
msg="$(docker compose exec -T mosquitto sh -c "timeout 30 mosquitto_sub -h localhost ${AUTH[*]:-} -t '#' -v -C 1" 2>&1)"
if { [ -z "$msg" ] || echo "$msg" | grep -qiE "^error"; } && command -v mosquitto_sub >/dev/null; then
  msg="$(perl -e 'alarm 30; exec @ARGV' mosquitto_sub -h "${MQTT_HOST:-127.0.0.1}" -p "$(docker compose port mosquitto 1883 2>/dev/null | sed "s/.*://" | grep . || echo 1883)" ${AUTH[@]+"${AUTH[@]}"} -t '#' -v -C 1 2>&1)"
fi
if [ -n "$msg" ] && ! echo "$msg" | grep -qiE "^error|refused|not authori"; then
  pass "MQTT: телеметрия идёт: $(echo "$msg" | head -1 | cut -c1-100)"
else
  bad "MQTT: за 30 с сообщений нет. Ответ: ${msg:-пусто}"
  echo "   ── клиенты, подключавшиеся к брокеру (кроме служебных auto-*):"
  docker compose logs mosquitto 2>&1 | grep -E "New client connected" | grep -v " as auto-" | tail -5 | sed 's/^/   /'
  echo "   ── последние строки simulator:"
  docker compose logs --tail=15 simulator 2>&1 | sed 's/^/   /'
fi

# 5. redis
docker compose exec -T redis redis-cli ping 2>/dev/null | grep -q PONG && pass "Redis отвечает" || bad "Redis не отвечает"

echo "---- итог: $ok ok, $fail fail"
[ "$fail" -eq 0 ]

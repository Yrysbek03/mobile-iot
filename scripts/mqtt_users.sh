#!/usr/bin/env bash
# Lab 6: создать пользователей Mosquitto (файл passwd с хешами).
# Запуск из корня репозитория:  bash scripts/mqtt_users.sh
set -euo pipefail
DIR="${PASSWD_DIR:-mosquitto/config}"
PASSWD="$DIR/passwd"
mkdir -p "$DIR"
: > "$PASSWD"

add() {  # add <user> <password>
  docker run --rm -v "$PWD/$DIR:/m" eclipse-mosquitto:2 \
    mosquitto_passwd -b /m/passwd "$1" "$2"
}

add backend   "${MQTT_BACKEND_PASSWORD:-backend-pass}"
add mobile    "${MQTT_MOBILE_PASSWORD:-mobile-pass}"
add simulator "${MQTT_SIMULATOR_PASSWORD:-simulator-pass}"
for d in dev-000 dev-001 dev-002 dev-003 dev-004 dev-005 dev-006 dev-007 d1 d2 lab-dev-1; do
  add "$d" "dev-$d-pass"
done
echo "Готово: $PASSWD. Перезапустите брокер: docker compose restart mosquitto"

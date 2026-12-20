#!/usr/bin/env bash
# Lab 6 (advanced): самоподписанный CA + серверный сертификат для MQTT over TLS.
#   bash scripts/gen_mqtt_certs.sh [SERVER_HOST]
# CA для приложения кладётся в mobile/assets/certs/ca.crt (добавьте в pubspec assets).
set -euo pipefail
HOST="${1:-localhost}"
D=mosquitto/certs
mkdir -p "$D" mobile/assets/certs
openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=miot-dev-ca" \
  -keyout "$D/ca.key" -out "$D/ca.crt"
openssl req -newkey rsa:2048 -nodes -subj "/CN=$HOST" -keyout "$D/server.key" -out "$D/server.csr"
printf "subjectAltName=DNS:%s,DNS:localhost,IP:127.0.0.1,IP:10.0.2.2\n" "$HOST" > "$D/san.ext"
openssl x509 -req -in "$D/server.csr" -CA "$D/ca.crt" -CAkey "$D/ca.key" -CAcreateserial \
  -days 365 -extfile "$D/san.ext" -out "$D/server.crt"
cp "$D/ca.crt" mobile/assets/certs/ca.crt
chmod 644 "$D"/*.crt "$D/server.key"
echo "OK. Проверка: mosquitto_sub --cafile $D/ca.crt -h $HOST -p 8883 -u mobile -P mobile-pass -t 'tenants/#' -v"

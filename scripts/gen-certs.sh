#!/usr/bin/env bash
# Генерация учебной PKI для MQTT over TLS + mTLS (Lab 11, часть 2).
# НЕ для production: ключи без парольной защиты, срок 825 дней.
set -euo pipefail
DIR=${1:-./mosquitto/certs}
mkdir -p "$DIR" && cd "$DIR"

# 1. Собственный CA курса
openssl req -new -x509 -days 825 -extensions v3_ca -nodes \
  -keyout ca.key -out ca.crt \
  -subj "/C=KZ/O=MIoT Course/CN=MIoT Course CA"

# 2. Сертификат брокера (CN должен совпадать с хостом подключения!)
openssl req -new -nodes -keyout server.key -out server.csr \
  -subj "/C=KZ/O=MIoT Course/CN=localhost"
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
  -out server.crt -days 825 \
  -extfile <(printf "subjectAltName=DNS:localhost,DNS:mosquitto,IP:127.0.0.1")

# 3. Клиентский сертификат устройства.
#    CN = tenant (станет username в ACL), клиентский id = device_id.
DEVICE_TENANT=${DEVICE_TENANT:-t1}
openssl req -new -nodes -keyout device.key -out device.csr \
  -subj "/C=KZ/O=MIoT Course/CN=${DEVICE_TENANT}"
openssl x509 -req -in device.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
  -out device.crt -days 825

rm -f server.csr device.csr
chmod 600 ./*.key
echo "Сертификаты созданы в $DIR"
echo
echo "SPKI-пин сервера (для certificate pinning в мобильном приложении):"
openssl x509 -in server.crt -pubkey -noout \
  | openssl pkey -pubin -outform der \
  | openssl dgst -sha256 -binary \
  | openssl enc -base64 | sed 's/^/  sha256\//'
echo
echo "Проверка подключения:"
echo "  mosquitto_pub -h localhost -p 8883 --cafile $DIR/ca.crt \\"
echo "    --cert $DIR/device.crt --key $DIR/device.key \\"
echo "    -i dev-000 -t tenants/${DEVICE_TENANT}/devices/dev-000/telemetry -m '{\"test\":1}'"

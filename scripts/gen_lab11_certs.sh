#!/usr/bin/env bash
# Lab 11: учебная PKI стенда. Запуск из корня: bash scripts/gen_lab11_certs.sh [--force]
#
#   certs/ca.{key,crt}                 CA стенда «MIoT Lab CA» (ключ — только здесь)
#   certs/api/server.{key,crt}         HTTPS API (Caddy, :8443): localhost, 127.0.0.1, 10.0.2.2, LAN-IP
#   certs/api/backup.key               ЗАПАСНОЙ ключ: на сервере не стоит, но его пин уже
#                                      зашит в приложение — ротация без выпуска новой версии
#   mosquitto/certs/{ca,server}.*      MQTT over TLS (:8883)
#   mosquitto/certs/devices/<id>.*     клиентский сертификат устройства, CN = device_key
#   mobile/assets/certs/ca.crt         CA для приложения (публичный)
#   mobile/lib/core/security/pins.dart SPKI-пины: основной + запасной
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
C=certs; M=mosquitto/certs
if [ -f "$C/ca.crt" ] && [ "${1:-}" != "--force" ]; then
  echo "PKI уже есть ($C/ca.crt). Перевыпустить: --force"; exit 0
fi
mkdir -p "$C/api" "$M/devices" mobile/assets/certs mobile/lib/core/security
LAN="$(ipconfig getifaddr en0 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || true)"

openssl req -x509 -newkey rsa:3072 -nodes -days 825 -subj "/O=MIoT Lab/CN=MIoT Lab CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -keyout "$C/ca.key" -out "$C/ca.crt" 2>/dev/null

leaf() {  # leaf <key> <crt> <CN> <SAN> <EKU>
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/O=MIoT Lab/CN=$3" \
    -keyout "$1" -out "$1.csr" 2>/dev/null
  printf "basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=%s\n%s" \
    "$5" "${4:+subjectAltName=$4}" > "$1.ext"
  openssl x509 -req -in "$1.csr" -CA "$C/ca.crt" -CAkey "$C/ca.key" -CAcreateserial \
    -days 397 -extfile "$1.ext" -out "$2" 2>/dev/null
  rm -f "$1.csr" "$1.ext"
}

SAN="DNS:localhost,IP:127.0.0.1,IP:10.0.2.2${LAN:+,IP:$LAN}"
leaf "$C/api/server.key" "$C/api/server.crt" "miot-api" "$SAN" serverAuth
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$C/api/backup.key" 2>/dev/null

cp "$C/ca.crt" "$M/ca.crt"
leaf "$M/server.key" "$M/server.crt" "mosquitto" "$SAN,DNS:mosquitto" serverAuth
for d in dev-000 dev-001 lab-dev-1; do
  leaf "$M/devices/$d.key" "$M/devices/$d.crt" "$d" "" clientAuth
done
chmod 644 "$M"/*.crt "$M"/devices/*.crt
chmod 644 "$M/server.key"            # читает uid mosquitto внутри контейнера (только стенд!)
chmod 600 "$C/ca.key" "$C/api/backup.key" "$M"/devices/*.key

cp "$C/ca.crt" mobile/assets/certs/ca.crt

spki() { openssl pkey -in "$1" -pubout -outform der 2>/dev/null | openssl dgst -sha256 -binary | openssl enc -base64; }
P1="$(spki "$C/api/server.key")"; P2="$(spki "$C/api/backup.key")"
cat > mobile/lib/core/security/pins.dart <<DART
// СГЕНЕРИРОВАНО scripts/gen_lab11_certs.sh — не править руками.
// SPKI-пины API (sha256 от SubjectPublicKeyInfo, base64).

/// Основной — ключ, который сейчас стоит на сервере; запасной — уже выпущенный,
/// но ещё не развёрнутый. При ротации сервер переходит на запасной ключ, и
/// старые версии приложения продолжают работать (типичная ошибка №7).
const apiPins = <String>{
  '$P1', // primary: certs/api/server.key
  '$P2', // backup:  certs/api/backup.key (офлайн)
};

/// CA стенда — единственный доверенный корень для API (публичный сертификат).
const apiCaPem = '''
$(cat "$C/ca.crt")
''';
DART
echo "OK: CA $C/ca.crt, API SAN=$SAN"
echo "пины: primary $P1"
echo "      backup  $P2"

#!/usr/bin/env bash
# Поднять стенд и запустить приложение одной командой.
#   bash scripts/dev.sh [mock|ws|mqtt]
set -euo pipefail
MODE="${1:-ws}"
docker compose up -d
bash scripts/smoke.sh || true
cd mobile
flutter pub get
dart run build_runner build --delete-conflicting-outputs
case "$MODE" in
  mock) flutter run --dart-define=USE_MOCK=true ;;
  mqtt) flutter run --dart-define=API_BASE_URL=http://10.0.2.2:8000 --dart-define=REALTIME=mqtt --dart-define=MQTT_HOST=10.0.2.2 ;;
  *)    flutter run --dart-define=API_BASE_URL=http://10.0.2.2:8000 --dart-define=REALTIME=ws ;;
esac

#!/usr/bin/env bash
# Lab 11, п. 1: Firebase-проект для push без консоли. Нужен только вход:
#   gcloud auth login
#   bash scripts/firebase_setup.sh [PROJECT_ID]
# Результат (оба файла в .gitignore):
#   mobile/android/app/google-services.json  — конфиг Android-приложения
#   secrets/firebase-admin.json               — ключ сервисного аккаунта backend
#                                                (роль только firebasecloudmessaging.admin)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
G="$(command -v gcloud || echo /opt/homebrew/share/google-cloud-sdk/bin/gcloud)"
PKG=kz.enu.almakhan.mobile
PID="${1:-miot-lab-$(LC_ALL=C tr -dc a-z0-9 </dev/urandom | head -c 6)}"
API=https://firebase.googleapis.com/v1beta1

"$G" projects describe "$PID" >/dev/null 2>&1 || "$G" projects create "$PID" --name="MIoT Lab"
"$G" config set project "$PID" >/dev/null 2>&1
"$G" services enable firebase.googleapis.com fcm.googleapis.com fcmregistrations.googleapis.com \
  firebaseinstallations.googleapis.com iam.googleapis.com
TOK="$("$G" auth print-access-token)"
fb() { curl -sf -H "Authorization: Bearer $TOK" -H "x-goog-user-project: $PID" -H "Content-Type: application/json" "$@"; }

fb "$API/projects/$PID" >/dev/null 2>&1 || fb -X POST "$API/projects/${PID}:addFirebase" -d '{}' >/dev/null
for _ in $(seq 1 30); do fb "$API/projects/$PID" 2>/dev/null | grep -q '"ACTIVE"' && break; sleep 4; done

APP="$(fb "$API/projects/$PID/androidApps" | python3 -c "import sys,json
for a in json.load(sys.stdin).get('apps',[]):
    if a['packageName']=='$PKG': print(a['appId'])")"
if [ -z "$APP" ]; then
  fb -X POST "$API/projects/$PID/androidApps" -d "{\"packageName\":\"$PKG\",\"displayName\":\"MIoT mobile\"}" >/dev/null
  for _ in $(seq 1 20); do
    APP="$(fb "$API/projects/$PID/androidApps" | python3 -c "import sys,json
for a in json.load(sys.stdin).get('apps',[]):
    if a['packageName']=='$PKG': print(a['appId'])")"
    [ -n "$APP" ] && break; sleep 3
  done
fi
fb "$API/projects/$PID/androidApps/$APP/config" \
  | python3 -c 'import sys,json,base64; sys.stdout.buffer.write(base64.b64decode(json.load(sys.stdin)["configFileContents"]))' \
  > mobile/android/app/google-services.json

SA="miot-backend-fcm@$PID.iam.gserviceaccount.com"
"$G" iam service-accounts describe "$SA" >/dev/null 2>&1 \
  || "$G" iam service-accounts create miot-backend-fcm --display-name="MIoT backend (FCM send only)"
"$G" projects add-iam-policy-binding "$PID" --member="serviceAccount:$SA" \
  --role=roles/firebasecloudmessaging.admin --condition=None >/dev/null
mkdir -p secrets
for _ in 1 2 3 4 5 6; do   # новый сервисный аккаунт виден IAM не сразу
  "$G" iam service-accounts keys create secrets/firebase-admin.json --iam-account="$SA" >/dev/null 2>&1 && break
  sleep 10
done
chmod 600 secrets/firebase-admin.json
echo "OK: проект $PID, приложение $APP"
echo "  mobile/android/app/google-services.json, secrets/firebase-admin.json (в git не попадают)"
echo "  backend: docker compose up -d --build backend  (роль может применяться до 2–3 минут)"

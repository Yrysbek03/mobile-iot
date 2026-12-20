#!/usr/bin/env bash
# Lab 11, п. 12: 4 типа уведомлений × 3 состояния приложения = 12 сценариев.
# Нужны: стенд, эмулятор/телефон с установленным приложением (вошли, разрешили уведомления).
#   bash scripts/push_matrix.sh            -> docs/lab11/push-matrix.txt + screenshots/
#
# Состояния:
#   fg   — приложение на экране
#   bg   — HOME: процесс жив, приложение свёрнуто
#   term — процесс убит системой (am kill после HOME). НЕ force-stop: Android
#          не доставляет FCM приложениям в состоянии «stopped».
# Для каждого состояния — своё устройство (push-fg, push-bg, push-term): иначе
# cooldown 10 мин и дедупликация скрыли бы повторное событие.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
export PATH="$HOME/Library/Android/sdk/platform-tools:$PATH"
PY="$ROOT/.venv/bin/python"; APP=kz.enu.almakhan.mobile
OUT=docs/lab11/push-matrix.txt; SH=docs/lab11/screenshots; mkdir -p "$SH"; : > "$OUT"
say() { echo "$*" | tee -a "$OUT"; }

app_state() {
  case "$1" in
    fg)   adb shell monkey -p $APP -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; sleep 6 ;;
    bg)   adb shell monkey -p $APP -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; sleep 6
          adb shell input keyevent KEYCODE_HOME; sleep 2 ;;
    term) adb shell monkey -p $APP -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; sleep 6
          adb shell input keyevent KEYCODE_HOME; sleep 2; adb shell am kill $APP; sleep 2 ;;
  esac
  local pid; pid="$(adb shell pidof $APP | tr -d '\r')"
  say "  процесс приложения: ${pid:-нет (убит)}"
}

notif() {  # строки уведомлений приложения: id, канал, заголовок
  adb shell dumpsys notification --noredact 2>/dev/null | tr -d '\r' | awk -v app="$APP" '
    /NotificationRecord\(/ { inrec = index($0, "pkg=" app) > 0; if (inrec) { match($0, /id=[-0-9]+/); id = substr($0, RSTART, RLENGTH) } }
    inrec && /channel=/ && !ch { match($0, /channel=[a-z_]+/); ch = substr($0, RSTART, RLENGTH) }
    inrec && /android.title=/ { t = $0; sub(/.*android.title=String \(/, "", t); sub(/\)$/, "", t); print id, ch, t; inrec = 0; ch = "" }'
}

for st in fg bg term; do
  dev="push-$st"
  say ""; say "===== состояние: $st (устройство $dev)"
  "$PY" scripts/alert_scenarios.py clear --device "$dev" >/dev/null 2>&1
  app_state "$st"
  adb logcat -c
  adb shell cmd notification cancel_all >/dev/null 2>&1 || true
  # offline занимает ~80 с — запускаем первым и параллельно
  "$PY" scripts/alert_scenarios.py offline --device "$dev" >/dev/null 2>&1 &
  for t in critical anomaly threshold; do
    "$PY" scripts/alert_scenarios.py "$t" --device "$dev" >/dev/null 2>&1
    sleep 3
  done
  say "  жду offline (LWT + грейс 60 с + тик 10 с)…"; sleep 85
  wait
  adb exec-out screencap -p > "$SH/push-$st-screen.png"
  adb shell cmd statusbar expand-notifications; sleep 2
  adb exec-out screencap -p > "$SH/push-$st-shade.png"
  adb shell cmd statusbar collapse
  say "  журнал приложения (PUSH <fg|bg> <тип> <dedup> id latency):"
  adb logcat -d -s flutter | grep -o "PUSH .*" | sed 's/^/    /' | tee -a "$OUT"
  say "  системные уведомления (id, канал, заголовок):"
  notif | sed 's/^/    /' | tee -a "$OUT"
done
"$PY" scripts/alert_scenarios.py clear --device push-fg >/dev/null 2>&1
say ""; say "скриншоты: $SH/push-*-screen.png, $SH/push-*-shade.png"

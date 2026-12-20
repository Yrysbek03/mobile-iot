#!/usr/bin/env bash
# Lab 11, п. 20: секреты в APK и эффект обфускации.  bash scripts/apk_check.sh -> docs/lab11/apk/
# Команда силлабуса `unzip -p app.apk | strings | grep` работает (libapp.so в APK
# хранится несжатым, а unzip -p и так распаковывает), но даёт ~сотню ложных
# совпадений (слова фреймворка). Решает поиск КОНКРЕТНЫХ секретов стенда.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT/mobile"
OUT="$ROOT/docs/lab11/apk"; mkdir -p "$OUT"; W="$(mktemp -d)"
DEF=(--dart-define=REALTIME=ws --dart-define=API_BASE_URL=https://10.0.2.2:8443)
flutter build apk --release "${DEF[@]}" >/dev/null 2>&1 && cp build/app/outputs/flutter-apk/app-release.apk "$W/plain.apk"
flutter build apk --release --obfuscate --split-debug-info=build/symbols "${DEF[@]}" >/dev/null 2>&1 \
  && cp build/app/outputs/flutter-apk/app-release.apk "$W/obf.apk"
cd "$W" && unzip -oq plain.apk -d plain && unzip -oq obf.apk -d obf
{
echo "# APK: release, $(date '+%Y-%m-%d %H:%M')"
echo
echo "## 1. Команда силлабуса"
echo "unzip -p obf.apk | strings | grep -ciE 'secret|password|api_key|mqtt' → $(unzip -p obf.apk | strings | grep -ciE 'secret|password|api_key|mqtt') строк"
echo "(в основном слова фреймворка и кода: obscurePassword, SecretKey, e:mqtt_failed — не секреты;"
echo " поэтому ниже — поиск конкретных значений, которые были бы утечкой)"
echo
echo "## 2. Распакованный obf.apk: конкретные секреты стенда"
for p in mobile-pass simulator-pass backend-pass demo12345 other12345 factory-dev-only \
         'BEGIN PRIVATE' 'PRIVATE KEY' eyJhbGci 000102030405060708090a0b0c0d0e0f AIza; do
  n=0; for f in $(find obf -type f); do c=$(strings "$f" | grep -c -- "$p"); n=$((n + c)); done
  printf "  %-36s %s\n" "$p" "$n"
done
echo "  (AIza… — Firebase API key из google-services.json: идентификатор проекта, не секрет;"
echo "   ограничивается в Google Cloud Console по package name + SHA-1 подписи)"
echo
echo "## 3. Слова из грепа силлабуса в libapp.so (obf) — что это на самом деле"
strings obf/lib/arm64-v8a/libapp.so | grep -iE 'secret|password|api_key|mqtt' | sort -u | head -40 | sed 's/^/  /'
echo
echo "## 4. Обфускация: размер и читаемость Dart-символов (libapp.so arm64)"
for v in plain obf; do
  L=$v/lib/arm64-v8a/libapp.so
  printf "  %-6s APK %s Б, libapp.so %s Б;" "$v" "$(stat -f%z $v.apk)" "$(stat -f%z $L)"
  for s in PinningPolicy spkiSha256Base64 ProvisioningController AlertsApi SecureEnvelope firebaseBackgroundHandler; do
    printf " %s:%s" "$s" "$(strings $L | grep -c "$s")"
  done; echo
done
echo "  firebaseBackgroundHandler остаётся: @pragma('vm:entry-point') сохраняет имя для вызова из Java."
echo "  Символы для расшифровки стектрейсов: mobile/build/symbols (в репозиторий и в APK не попадают)."
echo
echo "## 5. jadx: Java/Kotlin-часть (classes.dex)"
if command -v jadx >/dev/null; then
  jadx -q --no-res -d jx obf.apk >/dev/null 2>&1
  echo "  классов всего: $(find jx/sources -name '*.java' | wc -l | tr -d ' ')"
  echo "  классов приложения kz.enu.almakhan.mobile: $(find jx/sources -path '*kz/enu/almakhan*' -name '*.java' | wc -l | tr -d ' ')"
  echo "  (логика приложения — Dart AOT в libapp.so, в dex только MainActivity и плагины)"
  grep -rhoE '"(https?://[^"]+)"' jx/sources | sort -u | grep -vE 'google|android|schemas|w3.org|apache|firebase' | head -5 | sed 's/^/  URL в dex: /'
fi
} > "$OUT/apk-analysis.txt"
cat "$OUT/apk-analysis.txt"
rm -rf "$W"

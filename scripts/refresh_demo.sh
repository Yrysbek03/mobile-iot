#!/usr/bin/env bash
# Lab 5, п. 10c/10d: refresh-поток и reuse detection на реальном backend.
#   bash scripts/refresh_demo.sh <email> <password>
set -uo pipefail
EMAIL="${1:?email}"; PASS="${2:?password}"
API="${API:-http://localhost:8000}/api/v1"
short() { local t="$1"; [ ${#t} -gt 16 ] && echo "${t:0:8}…${t: -6}" || echo "$t"; }
req() {  # req <METHOD> <path> <auth|-> <json|-> → печатает строку, тело в $BODY, код в $CODE
  local h=(-H 'Content-Type: application/json'); [ "$3" != - ] && h+=(-H "Authorization: Bearer $3")
  local d=(); [ "$4" != - ] && d=(-d "$4")
  local out; out="$(curl -sS -w $'\n%{http_code}' -X "$1" "${h[@]}" ${d[@]+"${d[@]}"} "$API$2")"
  CODE="${out##*$'\n'}"; BODY="${out%$'\n'*}"
  printf '%-6s %-22s → %s\n' "$1" "$2" "$CODE"
}
field() { python3 -c "import sys,json;print(json.load(sys.stdin).get('$1') or '')" <<<"$BODY" 2>/dev/null; }

echo "== $(date '+%Y-%m-%d %H:%M:%S')  backend: $API  пользователь: $EMAIL"
echo
echo "1) вход"
req POST /auth/login - "{\"email\":\"$EMAIL\",\"password\":\"$PASS\"}"
if [ "$CODE" = 422 ]; then  # OAuth2-форма
  out="$(curl -sS -w $'\n%{http_code}' -d "username=$EMAIL&password=$PASS" "$API/auth/login")"
  CODE="${out##*$'\n'}"; BODY="${out%$'\n'*}"; echo "POST   /auth/login (form)     → $CODE"
fi
[ "$CODE" = 200 ] || { echo "   ✘ вход не удался: $BODY"; exit 1; }
A1="$(field access_token)"; R1="$(field refresh_token)"
echo "   access=$(short "$A1")  refresh=$(short "$R1")"
[ -n "$R1" ] || { echo "   ✘ backend не выдал refresh_token — refresh-поток невозможен"; exit 1; }

echo
echo "== 10c. Прозрачный refresh (то, что AuthInterceptor делает в приложении)"
echo "2) запрос с истёкшим/недействительным access"
req GET /auth/me "${A1}x" -
echo "3) обмен refresh → новая пара токенов"
req POST /auth/refresh - "{\"refresh_token\":\"$R1\"}"
A2="$(field access_token)"; R2="$(field refresh_token)"
echo "   access=$(short "$A2")  refresh=$(short "${R2:-<тот же>}")"
echo "4) повтор исходного запроса с новым access"
req GET /auth/me "$A2" -
C_OK=$([ "$CODE" = 200 ] && echo 1 || echo 0)

echo
echo "== 10d. Reuse detection: повторно предъявляем УЖЕ использованный refresh"
echo "5) тот же старый refresh ещё раз"
req POST /auth/refresh - "{\"refresh_token\":\"$R1\"}"
REUSE="$CODE"
if [ -n "$R2" ] && [ "$R2" != "$R1" ]; then
  echo "6) новый refresh из шага 3 (после reuse семья должна быть отозвана)"
  req POST /auth/refresh - "{\"refresh_token\":\"$R2\"}"
  FAMILY="$CODE"
else
  FAMILY="-"
fi

echo
echo "== итог"
[ "$C_OK" = 1 ] && echo "10c ✔ 401 → /auth/refresh → повтор 200" || echo "10c ✘ повтор после refresh не дал 200"
if [ "$REUSE" = 401 ] || [ "$REUSE" = 403 ]; then
  echo "10d ✔ повторный refresh отклонён ($REUSE)$([ "$FAMILY" = 401 ] || [ "$FAMILY" = 403 ] && echo ', вся сессия отозвана')"
else
  echo "10d ✘ повторный refresh принят ($REUSE): в backend нет ротации/reuse detection."
  echo "     Реализация для backend: backend_patches/app/auth/refresh_rotation.py (см. backend_patches/INTEGRATION.md)"
fi

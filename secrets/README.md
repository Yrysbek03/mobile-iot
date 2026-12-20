# Секреты стенда (в git не попадают)

* `firebase-admin.json` — ключ сервисного аккаунта Firebase для backend (FCM HTTP v1).
  Создаётся `./run.sh firebase-setup`. Монтируется в контейнер как `/run/secrets/firebase-admin.json`.

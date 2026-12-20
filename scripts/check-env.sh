#!/usr/bin/env bash
# Проверка готовности рабочего места студента (неделя 1, прикладывается к Lab 1).
echo "=== Flutter ==============================="; flutter --version 2>/dev/null || echo "НЕ УСТАНОВЛЕН"
echo "=== flutter doctor ========================"; flutter doctor 2>/dev/null || echo "НЕ УСТАНОВЛЕН"
echo "=== Dart =================================="; dart --version 2>/dev/null || echo "НЕ УСТАНОВЛЕН"
echo "=== Git ==================================="; git --version 2>/dev/null || echo "НЕ УСТАНОВЛЕН"
echo "=== Docker ================================"; docker --version 2>/dev/null && docker compose version 2>/dev/null || echo "НЕ УСТАНОВЛЕН"
echo "=== Python ================================"; python3 --version 2>/dev/null || echo "НЕ УСТАНОВЛЕН"
echo "=== Устройства/эмуляторы =================="; adb devices 2>/dev/null || echo "adb НЕ НАЙДЕН"
echo "=== Свободное место ======================="; df -h . | tail -1
echo "=== Стенд ================================="
curl -sf http://localhost:8000/healthz >/dev/null && echo "backend: OK" || echo "backend: НЕ ОТВЕЧАЕТ"
command -v mosquitto_sub >/dev/null && echo "mosquitto-clients: установлены" || echo "mosquitto-clients: НЕ установлены"
command -v jq >/dev/null && echo "jq: установлен" || echo "jq: НЕ установлен (нужен для smoke.sh)"

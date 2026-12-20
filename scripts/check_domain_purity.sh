#!/usr/bin/env bash
# Lab 3: domain-слой не должен импортировать Flutter.
set -euo pipefail
cd "$(dirname "$0")/../mobile"
if grep -rn "package:flutter" lib/domain lib/features/*/domain; then
  echo "✘ domain импортирует Flutter"; exit 1
fi
echo "✔ domain-слой чистый (нет package:flutter)"

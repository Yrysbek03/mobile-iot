#!/usr/bin/env python3
"""Lab 10: «завод» — выпустить устройство и напечатать его QR-наклейку.

  python scripts/make_device.py                       # новое устройство, QR в терминал + PNG
  python scripts/make_device.py --ttl-minutes 0       # уже просроченный код (сценарий 410)
  python scripts/make_device.py --reset <device_id>   # factory reset: ревокация + новый код

Секрет возвращается backend ОДИН раз (в БД — только SHA-256). Строка QR
пишется в docs/lab10/qr/<device_id>.txt и docs/lab10/qr/last.txt — её
принимает simulator/provisionable_device.py --qr.
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "docs" / "lab10" / "qr"


def call(api: str, path: str, token: str, body: dict | None = None) -> dict:
    req = urllib.request.Request(
        api.rstrip("/") + path, method="POST",
        data=json.dumps(body or {}).encode(),
        headers={"Content-Type": "application/json", "X-Factory-Token": token})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        sys.exit(f"HTTP {e.code}: {e.read().decode(errors='replace')}")
    except urllib.error.URLError as e:
        sys.exit(f"backend недоступен ({api}): {e.reason}. Запустите: ./run.sh stand")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--api", default=os.environ.get("API", "http://localhost:8000"))
    ap.add_argument("--token", default=os.environ.get("FACTORY_TOKEN", "factory-dev-only"))
    ap.add_argument("--model", default="ENV-1")
    ap.add_argument("--name")
    ap.add_argument("--ttl-minutes", type=int, default=60 * 24 * 30,
                    help="срок действия claim-кода (по умолчанию 30 дней)")
    ap.add_argument("--reset", metavar="DEVICE_ID", help="factory reset существующего")
    ap.add_argument("--quiet", action="store_true", help="напечатать только строку QR")
    a = ap.parse_args()

    if a.reset:
        out = call(a.api, f"/api/v1/factory/devices/{a.reset}/reset"
                          f"?ttl_minutes={a.ttl_minutes}", a.token)
    else:
        body = {"model": a.model, "ttl_minutes": a.ttl_minutes}
        if a.name:
            body["name"] = a.name
        out = call(a.api, "/api/v1/factory/devices", a.token, body)

    qr = out["qr_payload"]
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / f"{out['device_id']}.txt").write_text(qr + "\n")
    (OUT / "last.txt").write_text(qr + "\n")
    if a.quiet:
        print(qr)
        return

    print(f"device_id     {out['device_id']}")
    print(f"model         {out['model']}")
    print(f"claim до      {out['claim_expires_at']}")
    print(f"QR            {qr}")
    try:
        import qrcode
        q = qrcode.QRCode(border=2, error_correction=qrcode.constants.ERROR_CORRECT_M)
        q.add_data(qr)
        q.print_ascii(invert=True)
        png = OUT / f"{out['device_id']}.png"
        q.make_image().save(png)
        q.make_image().save(OUT / "last.png")
        print(f"PNG           {png.relative_to(ROOT)}")
    except ImportError:
        print("(pip install 'qrcode[pil]' — чтобы напечатать QR и сохранить PNG)")
    print(f"\nустройство:   ./run.sh prov-device   (возьмёт {(OUT / 'last.txt').relative_to(ROOT)})")


if __name__ == "__main__":
    main()

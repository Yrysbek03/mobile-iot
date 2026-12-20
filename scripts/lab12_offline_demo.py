"""Lab 12, шаг 14: демо Airplane Mode на эмуляторе с записью экрана.

Список (онлайн) → Airplane Mode → баннер → 3 команды в очередь → «Очередь»
→ сеть → синхронизация (засекаем время до «Выполнено ✓» у всех трёх) →
сверка с PostgreSQL. Скриншоты и видео — в docs/lab12/.
Требует: стенд (`./run.sh stand`), эмулятор с установленной сборкой для стенда.
"""
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import adbui as a  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "docs", "lab12")
SHOTS = os.path.join(OUT, "screenshots")
DEVICES = ["dev-000", "dev-001", "dev-002"]
t0 = time.time()


def log(msg):
    print(f"[{time.time() - t0:6.1f} с] {msg}", flush=True)


def shot(name):
    a.shot(os.path.join(SHOTS, name))
    log(f"скриншот screenshots/{name}")


def psql(q):
    return subprocess.run(
        ["docker", "exec", "miot-postgres", "sh", "-c", f'psql -U $POSTGRES_USER -d $POSTGRES_DB -At -c "{q}"'],
        capture_output=True, text=True).stdout.strip()


def power_button(device, ns=None):
    """Кнопка питания — безымянный clickable внутри карточки устройства."""
    ns = ns or a.nodes()
    card = next((b for t, d, b, c, _ in ns if c and d.startswith(device + "&#10;")), None)
    if card is None:
        return None
    for t, d, b, c, _ in ns:
        if c and not t and not d and card[0] <= b[0] and b[2] <= card[2] and card[1] <= b[1] and b[3] <= card[3]:
            return b
    return None


def go_list():
    a.tap(r"^Устройства&#10;Tab 1")
    time.sleep(1.5)


def main():
    os.makedirs(SHOTS, exist_ok=True)
    a.airplane(False)
    a.launch()
    time.sleep(5)
    if a.login():
        time.sleep(6)
    if a.find(r"^Allow$", timeout=2):
        a.tap(r"^Allow$")
    go_list()
    if a.find(r"Данные устарели", timeout=20) is None:
        raise SystemExit("не открылся список устройств")
    since = psql("select now()")
    rec = subprocess.Popen([a.ADB, "shell", "screenrecord", "--time-limit", "180", "--bit-rate", "4000000",
                            "/sdcard/lab12.mp4"])
    time.sleep(2)
    log("запись экрана начата; онлайн, список из drift")
    time.sleep(3)
    shot("09-demo-online.png")

    a.airplane(True)
    log("Airplane Mode ВКЛ")
    if a.find(r"Нет соединения", timeout=20) is None:
        log("ОШИБКА: баннер «Нет соединения» не появился за 20 с")
    else:
        log("баннер: " + next(l for l in a.screen_text().splitlines() if "Нет соединения" in l))
    time.sleep(2)
    shot("10-demo-offline-banner.png")

    ns = a.nodes()  # один дамп на все три: dump ждёт «тишины» экрана, это секунды
    for dev in DEVICES:
        b = power_button(dev, ns)
        if b is None:
            log(f"ОШИБКА: нет кнопки у {dev}")
            continue
        a.tap_xy((b[0] + b[2]) // 2, (b[1] + b[3]) // 2)
        log(f"команда на {dev} (без сети)")
        time.sleep(1.0)
    time.sleep(2)
    txt = a.screen_text()
    log("на экране: " + "; ".join(l for l in txt.splitlines() if "Очередь" in l or "отправлено" in l)[:300])
    shot("11-demo-3-queued.png")

    a.tap(r"^Очередь: \d+")
    time.sleep(2)
    shot("12-demo-queue-offline.png")
    log("экран «Очередь»: " + " | ".join(l for l in a.screen_text().splitlines() if "·" in l or "сети" in l)[:400])

    a.airplane(False)
    t_net = time.time()
    log("Airplane Mode ВЫКЛ — ждём синхронизацию")
    done_at = None
    while time.time() - t_net < 90:
        txt = a.screen_text()
        if txt.count("Выполнено") >= 3:
            done_at = time.time()
            break
        time.sleep(1)
    if done_at:
        log(f"все 3 команды «Выполнено ✓» через {done_at - t_net:.1f} с после выключения Airplane Mode")
    else:
        log("ОШИБКА: за 90 с не все команды выполнены:\n" + a.screen_text())
    time.sleep(1)
    shot("13-demo-queue-synced.png")
    go_list()
    time.sleep(2)
    shot("14-demo-online-again.png")
    time.sleep(3)
    rec.terminate()
    subprocess.run([a.ADB, "shell", "pkill", "-INT", "screenrecord"], capture_output=True)
    time.sleep(3)
    subprocess.run([a.ADB, "pull", "/sdcard/lab12.mp4", os.path.join(OUT, "lab12-offline-demo.mp4")],
                   capture_output=True)
    log("видео: docs/lab12/lab12-offline-demo.mp4")

    rows = psql("select d.device_key, c.type, c.status, c.ttl_sec, to_char(c.queued_at,'HH24:MI:SS'),"
                " to_char(c.created_at,'HH24:MI:SS'), to_char(c.expires_at,'HH24:MI:SS')"
                " from commands c join devices d on d.id=c.device_id"
                f" where c.created_at > '{since}' order by c.created_at")
    print("\nСервер (commands после начала демо): device | type | status | ttl_sec | queued_at | created_at | expires_at")
    print(rows or "(нет)")
    ok = done_at is not None and rows.count("|acked|") >= 3
    print("\nИТОГ:", "OK" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

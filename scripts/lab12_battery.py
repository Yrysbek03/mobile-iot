"""Lab 12, шаг 13c: батарея 2 ч foreground + 2 ч background, до/после закрытия WS в фоне.

Три фазы на эмуляторе (profile-сборки, стенд должен работать):
  fg         — приложение на экране «Устройства», WS онлайн, экран включён;
  bg_closed  — HOME + экран выключен, обычная сборка (WS закрывается в фоне) — «после»;
  bg_open    — то же со сборкой KEEP_REALTIME_IN_BG=true (WS живёт в фоне) — «до».
Перед каждой фазой `dumpsys batterystats --reset`, после — дамп по пакету.
Эмулятор: питание виртуальное (`dumpsys battery unplug`), профиль мощности
условный — сравнимы CPU-время, трафик, wakeup'ы; мА·ч — только относительно.

  .venv/bin/python scripts/lab12_battery.py [минут_fg] [минут_bg] [фазы]   (по умолчанию 120 120 fg,bg_closed,bg_open)
Продолжить прерванный замер: третьим аргументом — оставшиеся фазы (`bg_closed,bg_open`);
run.log тогда дописывается, готовые дампы не трогаются.
"""
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import adbui as a  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "docs", "lab12", "battery")
APK_NORMAL = os.path.join(ROOT, "mobile", "build", "lab12-normal.apk")
APK_KEEP = os.path.join(ROOT, "mobile", "build", "lab12-keepws.apk")
FG = int(sys.argv[1]) if len(sys.argv) > 1 else 120
BG = int(sys.argv[2]) if len(sys.argv) > 2 else 120
ALL = ("fg", "bg_closed", "bg_open")
PHASES = sys.argv[3].split(",") if len(sys.argv) > 3 else list(ALL)
t0 = time.time()
logf = None


def log(msg):
    line = f"[{time.strftime('%H:%M:%S')} +{(time.time() - t0) / 60:5.1f} мин] {msg}"
    print(line, flush=True)
    logf.write(line + "\n")
    logf.flush()


def install(apk):
    log("install " + os.path.basename(apk) + ": " + a.adb("install", "-r", apk).strip().splitlines()[-1])


def open_list():
    a.sh("input keyevent 224; wm dismiss-keyguard")
    a.launch()
    time.sleep(8)
    if a.login():
        time.sleep(6)
    if a.find(r"^Allow$", timeout=2):
        a.tap(r"^Allow$")
    b = a.find(r"^Устройства&#10;Tab 1", timeout=10)
    if b:
        a.tap_xy((b[0] + b[2]) // 2, (b[1] + b[3]) // 2)
    time.sleep(15)  # WS успевает подключиться
    st = next((l for l in a.screen_text().splitlines() if l.startswith("Соединение")), "?")
    log("экран «Устройства», " + st)
    return st


def phase(name, minutes, screen_off):
    if screen_off:
        a.sh("input keyevent 3")  # HOME — приложение в фон
        time.sleep(5)
        a.sh("svc power stayon false; input keyevent 223")  # экран выключить
    a.sh("dumpsys batterystats --reset")
    since = time.strftime("%Y-%m-%dT%H:%M:%S")
    log(f"фаза {name}: {minutes} мин, экран {'выкл' if screen_off else 'вкл'}")
    time.sleep(minutes * 60)
    # что видел сервер: открытия WS и запросы приложения за фазу
    be = subprocess.run(["docker", "logs", "--since", since, "miot-backend"], capture_output=True, text=True)
    lines = (be.stdout + be.stderr).splitlines()
    ws = sum("WebSocket /ws/telemetry" in l and "accepted" in l for l in lines)
    http = sum('HTTP/1.1"' in l and "/healthz" not in l for l in lines)
    log(f"фаза {name}: сервер — WS accepted {ws}, HTTP-запросов (без /healthz) {http}")
    with open(os.path.join(OUT, f"{name}.txt"), "w") as f:
        f.write(a.sh(f"dumpsys batterystats {a.PKG}"))
    with open(os.path.join(OUT, f"{name}.checkin.csv"), "w") as f:
        f.write(a.sh(f"dumpsys batterystats --checkin {a.PKG}"))
    log(f"фаза {name}: дамп сохранён")
    a.sh("input keyevent 224; wm dismiss-keyguard; svc power stayon true")


def main():
    global logf
    os.makedirs(OUT, exist_ok=True)
    resume = PHASES != list(ALL)
    logf = open(os.path.join(OUT, "run.log"), "a" if resume else "w")
    if resume:
        log("продолжение замера, фазы: " + ",".join(PHASES))
    a.sh("dumpsys battery unplug; svc power stayon true; settings put system screen_off_timeout 2147483647")
    a.airplane(False)

    if "fg" in PHASES or "bg_closed" in PHASES:
        install(APK_NORMAL)
        open_list()
    if "fg" in PHASES:
        phase("fg", FG, screen_off=False)
    if "bg_closed" in PHASES:
        phase("bg_closed", BG, screen_off=True)
    if "bg_open" in PHASES:
        install(APK_KEEP)
        open_list()
        phase("bg_open", BG, screen_off=True)

    install(APK_NORMAL)
    open_list()
    log("размер БД приложения: " + a.sh(f"run-as {a.PKG} ls -l app_flutter/ files/ databases/ 2>/dev/null").replace("\n", " | "))
    a.sh("dumpsys battery reset; svc power stayon false; settings put system screen_off_timeout 600000")
    log("готово")


if __name__ == "__main__":
    main()

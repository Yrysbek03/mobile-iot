"""Мини-драйвер UI эмулятора через adb (Lab 12: демо, замеры).

Элементы ищутся по тексту/content-desc из `uiautomator dump`, а не по
координатам (они меняются от клавиатуры и прокрутки).
"""
import os
import re
import subprocess
import sys
import time

ADB = os.path.expanduser("~/Library/Android/sdk/platform-tools/adb")
PKG = "kz.enu.almakhan.mobile"


def adb(*args, check=True, capture=True):
    r = subprocess.run([ADB, *args], capture_output=capture, text=True)
    if check and r.returncode != 0:
        raise RuntimeError(f"adb {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout


def sh(cmd):
    return adb("shell", cmd)


def nodes():
    """[(text, desc, (x1,y1,x2,y2), clickable)] текущего экрана."""
    out = ""
    for _ in range(6):
        # анимация на экране → «could not get idle state»: повторяем
        out = adb("shell", "rm -f /sdcard/ui.xml; uiautomator dump /sdcard/ui.xml >/dev/null 2>&1;"
                  " cat /sdcard/ui.xml 2>/dev/null", check=False)
        if "<hierarchy" in out:
            break
        time.sleep(1)
    res = []
    for m in re.finditer(r"<node ([^>]*)>", out) if out else []:
        a = dict(re.findall(r'([\w-]+)="([^"]*)"', m.group(1)))
        b = re.findall(r"\d+", a.get("bounds", ""))
        if len(b) != 4:
            continue
        res.append((a.get("text", ""), a.get("content-desc", ""), tuple(map(int, b)),
                    a.get("clickable") == "true", a.get("class", "")))
    return res


def find(pattern, timeout=10.0, clickable=None):
    rx = re.compile(pattern, re.S)
    end = time.time() + timeout
    while True:
        for t, d, b, c, _ in nodes():
            if (rx.search(t) or rx.search(d)) and (clickable is None or c == clickable):
                return b
        if time.time() > end:
            return None
        time.sleep(0.7)


def screen_text():
    return "\n".join(filter(None, (t or d for t, d, *_ in nodes())))


def tap_xy(x, y):
    sh(f"input tap {x} {y}")


def tap(pattern, timeout=10.0):
    b = find(pattern, timeout)
    if b is None:
        raise RuntimeError(f"на экране нет «{pattern}»:\n{screen_text()[:800]}")
    tap_xy((b[0] + b[2]) // 2, (b[1] + b[3]) // 2)
    return b


def type_text(s):
    # adb input text обрывает длинные строки — кусками по 6 символов
    while s:
        sh(f"input text '{s[:6]}'")
        s = s[6:]


def shot(path):
    with open(path, "wb") as f:
        f.write(subprocess.run([ADB, "exec-out", "screencap", "-p"], capture_output=True).stdout)


def airplane(on: bool):
    sh(f"cmd connectivity airplane-mode {'enable' if on else 'disable'}")


def launch():
    sh(f"monkey -p {PKG} -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1")


def edit_fields():
    return [b for t, d, b, c, cls in nodes() if cls == "android.widget.EditText"]


def fill(field, value):
    b = edit_fields()[field]
    tap_xy((b[0] + b[2]) // 2, (b[1] + b[3]) // 2)
    time.sleep(1.0)  # клавиатура открывается — первый символ иначе теряется
    sh("input keyevent 123; " + "input keyevent 67; " * 40)  # в конец и стереть
    type_text(value)


def login(email="demo@miot.local", password="demo12345"):
    """Войти, если открыт экран входа. True — вход выполнен сейчас."""
    if find(r"^Войти$", timeout=6) is None:
        return False
    fill(0, email)
    fill(1, password)
    sh("input keyevent 4")  # убрать клавиатуру
    time.sleep(0.5)
    tap(r"^Войти$")
    return True


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "text"
    if cmd == "text":
        print(screen_text())
    elif cmd == "login":
        print(login())
    elif cmd == "tap":
        print(tap(sys.argv[2]))

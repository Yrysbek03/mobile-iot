"""Покрытие строк по lcov.info: domain (цель ≥ 75 %), слой sync по файлам."""
import collections
import sys

cur, d = None, collections.defaultdict(lambda: [0, 0])
for line in open(sys.argv[1]):
    if line.startswith("SF:"):
        cur = line[3:].strip()
    elif line.startswith("DA:"):
        hits = int(line[3:].split(",")[1])
        d[cur][0] += 1
        d[cur][1] += hits > 0


def agg(pred):
    t = sum(v[0] for f, v in d.items() if pred(f))
    h = sum(v[1] for f, v in d.items() if pred(f))
    return f"{h}/{t} строк = {100 * h / t:.1f} %" if t else "нет файлов"


gen = (".g.dart", ".freezed.dart")
print("Весь domain (lib/**/domain, без сгенерированного):", agg(lambda f: "/domain/" in f and not f.endswith(gen)))
print("features/sync/domain:", agg(lambda f: "features/sync/domain" in f))
print("features/sync (все слои):", agg(lambda f: "features/sync/" in f))
print("Всё приложение:", agg(lambda f: not f.endswith(gen)))
print("\nПо файлам features/sync:")
for f, (t, h) in sorted(d.items()):
    if "features/sync/" in f:
        print(f"  {f.split('lib/')[-1]:55} {h:4}/{t:<4} {100 * h / t:5.1f} %")

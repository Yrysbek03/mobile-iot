"""Сводка frame timings (13b) по прогонам docs/lab12/frames/run*.json: медианы по прогонам."""
import glob
import json
import os
import statistics
import sys

d = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", "docs", "lab12", "frames")
runs = [json.load(open(f)) for f in sorted(glob.glob(os.path.join(d, "run*.json")))]
cols = [("average_frame_build_time_millis", "build avg"), ("90th_percentile_frame_build_time_millis", "build p90"),
        ("99th_percentile_frame_build_time_millis", "build p99"), ("worst_frame_build_time_millis", "build max"),
        ("average_frame_rasterizer_time_millis", "raster avg"), ("frame_count", "кадров"),
        ("missed_frame_build_budget_count", "build >16 мс"), ("events", "событий")]
print(f"Прогонов: {len(runs)}; значения — медиана по прогонам (в скобках min–max), мс")
print("вариант".ljust(20) + "".join(n.rjust(22) for _, n in cols))
for key, title in (("before_memory", "до: память"), ("after_drift_watch", "после: drift watch")):
    row = title.ljust(20)
    for c, _ in cols:
        vals = [r[key][c] for r in runs if key in r]
        row += f"{statistics.median(vals):.1f} ({min(vals):.0f}–{max(vals):.0f})".rjust(22)
    print(row)

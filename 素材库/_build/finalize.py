"""下载完后跑：按 must.py 生成 00_每期必备（独立副本）、来源清单.csv、试听.html。

用法: python3 finalize.py plan.json
"""
import csv, json, os, re, shutil, sys, html
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
SFX = os.path.join(ROOT, "声效")

plan = json.load(open(sys.argv[1]))
have = [p for p in plan if os.path.exists(os.path.join(SFX, p["file"]))]
missing = [p for p in plan if p not in have]

# ---- 00_每期必备：must.py 里手挑的总排名，复制一份（原分类里的不动） ----
from must import MUST
must = os.path.join(SFX, "00_每期必备")
os.makedirs(must, exist_ok=True)
for f in os.listdir(must):
    os.remove(os.path.join(must, f))
picks = []
for rank, (lab, rx, src) in enumerate(MUST, 1):
    m = [p for p in have if p["src"] == src and re.search(rx, p["name"])]
    if len(m) != 1:
        print(f"必备第 {rank} 个没对上（{len(m)} 个匹配）:", lab, rx, src)
        continue
    p = m[0]
    base = os.path.basename(p["file"]).split("_", 1)[1]   # 去掉 1-030-01 前缀
    name = f"{rank:02d}_{base}"
    shutil.copy2(os.path.join(SFX, p["file"]), os.path.join(must, name))
    picks.append(dict(p, file=f"00_每期必备/{name}"))

# ---- 来源清单 ----
with open(os.path.join(ROOT, "来源清单.csv"), "w", newline="", encoding="utf-8-sig") as f:
    w = csv.writer(f)
    w.writerow(["文件", "语境", "频度", "标签", "原名", "说明", "来源站", "页面", "音频URL"])
    for p in have:
        w.writerow([p["file"], p["folder"], p["tier"], p["label"], p["name"], p["desc"], p["src"], p["page"], p["url"]])

# ---- 试听页 ----
rows = [dict(f="声效/" + p["file"], g=p["folder"], t=p["tier"], l=p["label"], n=p["name"], d=p["desc"], s=p["src"], u=p["url"]) for p in picks + have]
TPL = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "preview_template.html"), encoding="utf-8").read()
out = TPL.replace("/*DATA*/[]", json.dumps(rows, ensure_ascii=False))
open(os.path.join(ROOT, "试听.html"), "w", encoding="utf-8").write(out)

print(f"有 {len(have)} 个，缺 {len(missing)} 个；每期必备 {len(picks)} 个")
for p in missing[:20]:
    print("缺:", p["file"])

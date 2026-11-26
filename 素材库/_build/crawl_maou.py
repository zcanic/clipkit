"""抓魔王魂效果音目录 → catalog_maou.json（字段与 all.json 一致）"""
import re, json, time, subprocess, sys, html as H
def get(u):
    r = subprocess.run(["curl", "-sL", "--retry", "3", "-A", "Mozilla/5.0", u], capture_output=True)
    return r.stdout.decode("utf-8", "replace")
items, p = [], 1
while True:
    u = f"https://maou.audio/se/?page={p}"
    h = get(u)
    cards = re.findall(r'<div class="se-card" data-se data-src="([^"]+)" data-title="([^"]*)".*?se-card__meta">(.*?)</div>.*?<a class="se-mini" data-dl href="([^"]+)"', h, re.S)
    if not cards:
        break
    for src, title, meta, dl in cards:
        parts = [H.unescape(x).strip() for x in meta.split("・")]
        cat = parts[0] if parts else ""
        desc = parts[2] if len(parts) > 2 else ""
        items.append(dict(src="魔王魂", page=u, ptitle=cat, section=cat, name=H.unescape(title), desc=desc,
                          url="https://maou.audio" + dl))
    if f"/se/?page={p+1}" not in h:
        break
    p += 1
    time.sleep(0.5)
json.dump(items, open(sys.argv[1], "w"), ensure_ascii=False, indent=0)
import collections
print(p, "pages", len(items), collections.Counter(i["section"] for i in items))

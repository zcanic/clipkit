"""抓ポケットサウンド效果音目录 → catalog_pocket.json（多一个 dl 字段：站上的累计下载数）"""
import re, json, time, subprocess, sys, html as H
def get(u):
    r = subprocess.run(["curl", "-sL", "--retry", "3", "-A", "Mozilla/5.0", u], capture_output=True)
    return r.stdout.decode("utf-8", "replace")
strip = lambda s: H.unescape(re.sub(r"<[^>]+>", "", s)).strip()
items, p = [], 1
while True:
    u = "https://pocket-se.info/archives/category/se/" + (f"page/{p}/" if p > 1 else "")
    h = get(u)
    blocks = h.split('<div class="player clearfix">')[1:]
    if not blocks:
        break
    for b in blocks:
        m = re.search(r'<h3><a href="([^"]+)">(.*?)</a></h3>.*?<audio src="([^"]+\.mp3)"', b, re.S)
        if not m:
            continue
        cat = re.findall(r'rel="category tag">(.*?)</a>', b)
        tags = re.findall(r'rel="tag">(.*?)</a>', b)
        dl = re.search(r"DL数：(\d+)", b)
        desc = re.search(r'<div class="desc">(.*?)</div>', b, re.S)
        name = re.sub(r"^【[^】]*】", "", strip(m.group(2)))
        items.append(dict(src="ポケットサウンド", page=m.group(1), ptitle="/".join(cat), section=" ".join(cat + tags),
                          name=name, desc=strip(desc.group(1)).replace("...", "")[:60] if desc else "", url=m.group(3),
                          dl=int(dl.group(1)) if dl else 0))
    if f"/se/page/{p+1}/" not in h:
        break
    p += 1
    time.sleep(0.4)
json.dump(items, open(sys.argv[1], "w"), ensure_ascii=False, indent=0)
import collections
print(p, "pages", len(items), collections.Counter(i["ptitle"] for i in items).most_common(20))
print("top DL:", [(i["name"], i["dl"]) for i in sorted(items, key=lambda x: -x["dl"])[:25]])

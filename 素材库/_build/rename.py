"""分类规则或命名变了以后，按音频 URL 把已下载的文件挪到新路径（不重新下载）。
用法: python3 rename.py 旧plan.json 新plan.json"""
import json, os, sys
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "声效")
old = {p["url"]: p["file"] for p in json.load(open(sys.argv[1]))}
new = {p["url"]: p["file"] for p in json.load(open(sys.argv[2]))}
moves = [(old[u], new[u]) for u in new if u in old and old[u] != new[u]]
tmp = []
for a, b in moves:  # 先挪到临时名，避免新旧名字互相覆盖
    src = os.path.join(ROOT, a)
    if os.path.exists(src):
        t = src + ".mv"
        os.rename(src, t)
        tmp.append((t, os.path.join(ROOT, b)))
for t, dst in tmp:
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    os.rename(t, dst)
print("renamed", len(tmp), "of", len(moves))

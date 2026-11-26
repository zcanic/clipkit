"""按 plan.json 下载到 ../声效/<语境>/<文件名>；已存在就跳过。"""
import json, os, subprocess, sys, time, threading, collections
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "声效")
plan = json.load(open(sys.argv[1]))
cnt = collections.Counter()
lock = threading.Lock()


def fetch(p):
    dst = os.path.join(ROOT, p["file"])
    if os.path.exists(dst) and os.path.getsize(dst) > 1000:
        return "skip"
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    tmp = dst + ".part"
    r = subprocess.run(["curl", "-sL", "--retry", "3", "--max-time", "90", "-A", "Mozilla/5.0",
                        "-e", p["page"], "-o", tmp, p["url"]])
    head = open(tmp, "rb").read(4) if os.path.exists(tmp) else b""
    if r.returncode == 0 and (head[:3] == b"ID3" or (len(head) > 1 and head[0] == 0xFF and head[1] & 0xE0 == 0xE0)):
        os.replace(tmp, dst)
        time.sleep(0.3)
        return "ok"
    if os.path.exists(tmp):
        os.remove(tmp)
    print("FAIL", p["url"], head, flush=True)
    return "bad"


def worker(items):
    for p in items:
        res = fetch(p)
        with lock:
            cnt[res] += 1
            if sum(cnt.values()) % 100 == 0:
                print(dict(cnt), flush=True)


by = collections.defaultdict(list)
for p in plan:
    by[p["src"]].append(p)   # 每个站一条线，站内仍逐个下载
ts = [threading.Thread(target=worker, args=(v,)) for v in by.values()]
for t in ts: t.start()
for t in ts: t.join()
print("done", dict(cnt))

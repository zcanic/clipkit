import re, json, time, urllib.request, urllib.parse, sys
BASE="https://soundeffect-lab.info"
def get(u):
    r=urllib.request.Request(u,headers={"User-Agent":"Mozilla/5.0"})
    return urllib.request.urlopen(r,timeout=30).read().decode("utf-8","replace")
cats=["animal","anime","battle","button","environment","machine","various","voice","life"]
seen=set(); queue=[f"{BASE}/sound/{c}/" for c in cats]+[f"{BASE}/sound/sub-category/business.html",f"{BASE}/sound/sub-category/summer.html"]
items=[]
while queue:
    u=queue.pop(0)
    if u in seen: continue
    seen.add(u)
    try: h=get(u)
    except Exception as e: print("ERR",u,e,file=sys.stderr); continue
    title=re.search(r"<title>(.*?)</title>",h,re.S); title=title.group(1).strip() if title else ""
    for m in re.finditer(r'href="(/sound/[^"#]*?(?:/|\.html))"',h):
        v=BASE+m.group(1)
        if v not in seen and "/mp3/" not in v: queue.append(v)
    secs=[(m.start(),m.group(1)) for m in re.finditer(r"<p>([^<]{1,60})</p>\s*<ul>",h)]
    for li in re.finditer(r'<li><span>(.*?)</span>(.*?)<a href="([^"]+\.mp3)"',h,re.S):
        sec=[t for p,t in secs if p<li.start()]
        items.append(dict(page=u,ptitle=title,section=sec[-1] if sec else "",name=re.sub("<.*?>","",li.group(1)),desc=re.sub("<.*?>","",li.group(2)).strip(),url=urllib.parse.urljoin(u,li.group(3))))
    time.sleep(0.5)
# dedupe by url
d={}
for it in items: d.setdefault(it["url"],it)
json.dump(list(d.values()),open(sys.argv[1],"w"),ensure_ascii=False,indent=0)
print(len(seen),"pages",len(d),"sounds")

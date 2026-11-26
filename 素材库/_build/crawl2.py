import re, json, time, subprocess, urllib.parse, sys, html as H
def get(u, enc="utf-8"):
    for k in range(3):
        r = subprocess.run(["curl","-sL","--retry","3","--compressed","-A","Mozilla/5.0",u], capture_output=True)
        if r.returncode == 0 and r.stdout: return r.stdout.decode(enc, "replace")
        time.sleep(2)
    print("ERR", u, file=sys.stderr); return ""
strip = lambda s: H.unescape(re.sub(r"<[^>]+>", "", s)).strip()
items = []
def add(**k): items.append(k)

# --- 効果音辞典 ---
seen=set(); q=["https://sounddictionary.info/%s-1/"%c for c in "anime battle machines life ambient interfaces nature".split()]
while q:
    u=q.pop(0)
    if u in seen: continue
    seen.add(u); h=get(u); time.sleep(0.4)
    if not h: continue
    for m in re.findall(r'href="(/[a-z]+-\d+/)"',h):
        v="https://sounddictionary.info"+m
        if v not in seen: q.append(v)
    t=strip(re.search(r"<h1>(.*?)</h1>",h,re.S).group(1)) if "<h1>" in h else ""
    secs=[(m.start(),strip(m.group(1))) for m in re.finditer(r"<caption>(.*?)</caption>",h,re.S)]
    for m in re.finditer(r'<dt>(.*?)</dt><dd>(.*?)</dd>.*?href="([^"]+\.mp3)"',h,re.S):
        s=[x for p,x in secs if p<m.start()]
        add(src="効果音辞典",page=u,ptitle=t,section=s[-1] if s else "",name=strip(m.group(1)),desc=strip(m.group(2)),url=urllib.parse.urljoin(u,m.group(3)))
print("dict pages",len(seen),file=sys.stderr)

# --- Springin ---
for c in "battle staging life machine environment system nature-animals retrogame voice".split():
    p=1
    while True:
        u=f"https://www.springin.org/sound-stock/category/{c}/" + (f"page/{p}/" if p>1 else "")
        h=get(u); time.sleep(0.4)
        found=0
        for m in re.finditer(r'<span class="title[^"]*">(.*?)</span>\s*<span class="description">(.*?)</span>.*?<div class="download"><a[^>]*href="([^"]+\.mp3)"',h,re.S):
            add(src="Springin",page=u,ptitle=c,section="",name=strip(m.group(1)),desc=strip(m.group(2)),url=m.group(3)); found+=1
        if not found or f"/category/{c}/page/{p+1}/" not in h: break
        p+=1

# --- 小森平 ---
pages="anime01 attack01 arms01 magic01 monster01 horror01 horror02 game01 retro01 sf01 human01 daily01 daily02 cooking01 eating01 electric01 pc01 event01 sports01 playing01 putting01 openclose01 knocking01 wetarea01 transfer01 car01 animals01 nature01 enviroment01 enviroment02 noise01 jidaigeki01 acoustica".split()
for pg in pages:
    u=f"https://taira-komori.net/{pg}.html"; h=get(u,"shift_jis"); time.sleep(0.4)
    t=strip(re.search(r"<title>(.*?)</title>",h,re.S|re.I).group(1)) if re.search("<title>",h,re.I) else pg
    secs=[(m.start(),strip(m.group(1))) for m in re.finditer(r'<FONT size="4">(.*?)</FONT>',h,re.S|re.I)]
    for m in re.finditer(r'<DIV align="right">(.*?)</DIV>.*?<audio src="([^"]+\.mp3)"',h,re.S|re.I):
        s=[x for p,x in secs if p<m.start()]
        add(src="小森平",page=u,ptitle=t,section=s[-1] if s else "",name=strip(m.group(1)),desc="",url=urllib.parse.urljoin(u,m.group(2)))

# --- On-Jin ---
for pg in "ani hito kan meka muci nori sei sen spo ta".split():
    u=f"https://on-jin.com/sound/{pg}.php"; h=get(u); time.sleep(0.4)
    t=strip(re.search(r"<title>(.*?)</title>",h,re.S).group(1)) if "<title>" in h else pg
    for m in re.finditer(r'listshow\.php\?([^"]+)"[^>]*>(.*?)</a>.*?<a href="([^"]+\.mp3)" download="([^"]+)"',h,re.S):
        qs=urllib.parse.parse_qs(H.unescape(m.group(1)))
        add(src="On-Jin",page=u,ptitle=qs.get("janl",[t])[0],section=qs.get("kate",[""])[0]+"/"+qs.get("bunr",[""])[0],name=strip(m.group(2)),desc="",url=urllib.parse.urljoin(u,m.group(3)))

d={}
for i in items: d.setdefault(i["url"],i)
json.dump(list(d.values()),open(sys.argv[1],"w"),ensure_ascii=False,indent=0)
import collections; print(collections.Counter(i["src"] for i in d.values()))

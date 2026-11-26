#!/usr/bin/env python3
"""侦察整场直播：哪里值得切？

只下载元数据、自动字幕和聊天回放，不下载视频。按分钟对齐三种信号：
    热度   YouTube「最多重播」曲线（播放量够才有）
    弹幕   每分钟聊天条数 + 反应词（草/ｗ、かわいい、？？/えっ、スパチャ）
    字幕   那一分钟说了什么（YouTube 自动字幕，去重后）

用法：
    .venv/bin/python scout.py URL
    .venv/bin/python scout.py URL --no-chat      # 不拉聊天（长直播的聊天文件可能上百 MB）

输出（streams/<视频ID>/，一场直播的所有文件都在这里）：
    heatmap.html  三轨图：台词密度 / 重播热度 / 弹幕数量，悬停看字幕，点击跳到 YouTube
    timeline.md   每分钟一行：分数、热度、弹幕、反应词、字幕全文 → 给 Claude 读、挑片段
    peaks.md      综合分最高的时段（相邻分钟合并），附前后字幕
    src/          原始数据（info.json / 字幕 vtt / live_chat.json）

挑好以后：.venv/bin/python fetch.py URL 起点 终点 --name ep01
"""
from __future__ import annotations

import argparse
import json
import math
import re
import subprocess
import sys
from collections import Counter, defaultdict
from pathlib import Path

from fetch import YTDLP, dedupe_rolling, parse_vtt

HERE = Path(__file__).resolve().parent

REACTIONS = {
    "笑": re.compile(r"草|ｗ|w{2,}|W{2,}|笑|lol|LOL|🤣|😂|wwww"),
    "可爱": re.compile(r"かわい|可愛|カワイイ|kawaii|cute|てぇてぇ|尊|💕|❤"),
    "惊": re.compile(r"[?？]{2,}|[!！][?？]|えっ|ええ|まじ|マジ|嘘|やば|！！"),
}


def mmss(sec: float) -> str:
    sec = int(sec)
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m:02d}:{s:02d}"


# ---------- 聊天回放 ----------

def _runs_text(msg: dict) -> str:
    out = []
    for r in msg.get("runs", []):
        if "text" in r:
            out.append(r["text"])
        elif "emoji" in r:
            sc = r["emoji"].get("shortcuts") or []
            out.append(sc[0] if sc else r["emoji"].get("emojiId", ""))
    return "".join(out)


def parse_live_chat(path: Path) -> list[tuple[float, str, bool]]:
    """→ [(秒, 文本, 是否スパチャ)]。yt-dlp 的 live_chat.json 是一行一个 JSON。"""
    msgs = []
    with path.open(encoding="utf-8") as f:
        for line in f:
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                continue
            replay = obj.get("replayChatItemAction") or {}
            try:
                t = int(replay.get("videoOffsetTimeMsec", "0")) / 1000
            except ValueError:
                continue
            for act in replay.get("actions", []):
                item = (act.get("addChatItemAction") or {}).get("item") or {}
                if "liveChatTextMessageRenderer" in item:
                    r = item["liveChatTextMessageRenderer"]
                    msgs.append((t, _runs_text(r.get("message", {})), False))
                elif "liveChatPaidMessageRenderer" in item:
                    r = item["liveChatPaidMessageRenderer"]
                    msgs.append((t, _runs_text(r.get("message", {})), True))
                elif "liveChatPaidStickerRenderer" in item or "liveChatMembershipItemRenderer" in item:
                    msgs.append((t, "", True))
    return msgs


# ---------- 汇总 ----------

def zscores(values: list[float]) -> list[float]:
    if not values:
        return []
    mu = sum(values) / len(values)
    sd = math.sqrt(sum((v - mu) ** 2 for v in values) / len(values)) or 1.0
    return [(v - mu) / sd for v in values]


def build(duration: float, subs, chat, heatmap):
    n = max(1, math.ceil(duration / 60))
    text = defaultdict(list)
    for s, _e, t in subs:
        text[min(int(s // 60), n - 1)].append(t)

    rate = [0] * n
    sc = [0] * n
    react = [Counter() for _ in range(n)]
    for t, body, paid in chat:
        i = min(int(t // 60), n - 1)
        if i < 0:
            continue
        rate[i] += 1
        sc[i] += paid
        for k, rx in REACTIONS.items():
            if rx.search(body):
                react[i][k] += 1

    heat = [0.0] * n
    if heatmap:
        acc = defaultdict(list)
        for h in heatmap:
            mid = (h["start_time"] + h["end_time"]) / 2
            acc[min(int(mid // 60), n - 1)].append(h["value"])
        for i in range(n):
            if acc[i]:
                heat[i] = max(acc[i])
            elif i:  # 热度桶比 1 分钟粗时，沿用上一格
                heat[i] = heat[i - 1]

    # 综合分：弹幕量、反应词、热度的 z 分数加权；直播开头结尾的寒暄会自然偏低
    react_total = [sum(c.values()) for c in react]
    zr, zx, zh = zscores(rate), zscores(react_total), zscores(heat)
    has_chat, has_heat = any(rate), any(heat)
    score = []
    for i in range(n):
        s = 0.0
        if has_chat:
            s += 0.4 * zr[i] + 0.6 * zx[i]
        if has_heat:
            s += 1.0 * zh[i]
        score.append(s)

    def chars(i):  # 台词密度：这一分钟字幕的字数（去空白）
        return len(re.sub(r"\s", "", "".join(text[i])))

    return [dict(i=i, start=i * 60, score=score[i], heat=heat[i], rate=rate[i], sc=sc[i],
                 react=react[i], text=" ".join(text[i]), chars=chars(i))
            for i in range(n)], has_chat, has_heat


def find_peaks(rows, top: int):
    """取综合分最高的若干分钟，相邻（间隔 ≤1 分钟）的合并成一个时段。"""
    ranked = sorted(rows, key=lambda r: r["score"], reverse=True)
    picked = sorted(r["i"] for r in ranked[: top * 2] if r["score"] > 0.5)
    spans = []
    for i in picked:
        if spans and i - spans[-1][1] <= 2:
            spans[-1][1] = i
        else:
            spans.append([i, i])
    spans = [(a, b, max(rows[k]["score"] for k in range(a, b + 1))) for a, b in spans]
    return sorted(spans, key=lambda x: x[2], reverse=True)[:top]


def fmt_react(c: Counter) -> str:
    return " ".join(f"{k}{v}" for k, v in c.most_common()) or "-"


def write_timeline(rows, path: Path, title: str, has_chat: bool, has_heat: bool):
    lines = [f"# {title}", "",
             f"信号：{'热度 ✓' if has_heat else '热度 ✗（播放量不够或未生成）'} · "
             f"{'弹幕 ✓' if has_chat else '弹幕 ✗'}", "",
             "| 时间 | 分数 | 热度 | 弹幕/分 | 反应 | SC | 字幕 |",
             "|---|---|---|---|---|---|---|"]
    for r in rows:
        bar = "🔥" if r["score"] > 1.5 else ("·" if r["score"] > 0.5 else "")
        t = r["text"].replace("|", "｜")
        lines.append(f"| {mmss(r['start'])} | {r['score']:+.1f}{bar} | {r['heat']:.2f} | {r['rate']} | "
                     f"{fmt_react(r['react'])} | {r['sc'] or ''} | {t} |")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


EMOJI_RE = re.compile(r":[^:\s]+:")


def chat_quotes(chat, start: float, end: float, k: int = 8) -> list[str]:
    """这一分钟里有文字内容的弹幕（去掉纯表情、去重），最多 k 条。"""
    seen, out = set(), []
    for t, body, _paid in chat:
        if start <= t < end:
            text = EMOJI_RE.sub("", body).strip()
            if len(text) >= 3 and text not in seen:
                seen.add(text)
                out.append(text)
    return out[:k]


def write_peaks(rows, spans, path: Path, url: str, chat=()):
    lines = ["# 候选高光（按综合分排序）", "",
             "数字只是线索：分数高说明观众有反应，有没有梗、能不能独立成片要看字幕和画面。", ""]
    for n, (a, b, s) in enumerate(spans, 1):
        st, en = rows[a]["start"], rows[b]["start"] + 60
        lines += [f"## {n}. {mmss(st)} – {mmss(en)}　综合分 {s:+.1f}",
                  f"[跳转]({url}&t={int(st)}s)" if "?" in url else f"[跳转]({url}?t={int(st)}s)", ""]
        for k in range(max(0, a - 1), min(len(rows), b + 2)):
            r = rows[k]
            mark = "▶" if a <= k <= b else "　"
            lines.append(f"- {mark} **{mmss(r['start'])}** 弹幕 {r['rate']} · {fmt_react(r['react'])}  \n  {r['text'] or '（无字幕）'}")
            quotes = chat_quotes(chat, r["start"], r["start"] + 60) if a <= k <= b else []
            if quotes:
                lines.append("  > 💬 " + " / ".join(quotes))
        lines.append("")
    path.write_text("\n".join(lines), encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("url")
    ap.add_argument("--no-chat", action="store_true", help="不下载聊天回放")
    ap.add_argument("--top", type=int, default=10, help="peaks.md 列出几个候选")
    ap.add_argument("--reuse", action="store_true", help="已下载过就直接重算，不再联网")
    ap.add_argument("--cookies-from-browser", metavar="BROWSER",
                    help="YouTube 要求登录（Sign in to confirm you're not a bot）时用，如 chrome / safari")
    ap.add_argument("--cookies", metavar="FILE", help="Netscape 格式的 cookies.txt（浏览器扩展导出）")
    args = ap.parse_args()

    ytdlp = YTDLP[:]
    if args.cookies_from_browser:
        ytdlp += ["--cookies-from-browser", args.cookies_from_browser]
    if args.cookies:
        ytdlp += ["--cookies", str(Path(args.cookies).expanduser())]

    vid = re.search(r"(?:v=|/live/|youtu\.be/|/shorts/)([\w-]{11})", args.url)
    vid = vid.group(1) if vid else None
    if not args.reuse:
        p = subprocess.run(ytdlp + ["--print", "id", "--skip-download", args.url],
                           capture_output=True, text=True)
        if p.returncode != 0:
            err = p.stderr.strip().splitlines()[-1] if p.stderr.strip() else "未知错误"
            if "not a bot" in err or "Sign in" in err:
                sys.exit("YouTube 要求登录验证。加上 --cookies cookies.txt 或 --cookies-from-browser chrome 再跑一次。")
            sys.exit(err)
        vid = p.stdout.strip().splitlines()[-1]
    if not vid:
        sys.exit("从链接里认不出视频 ID")
    out = HERE / "streams" / vid
    src = out / "src"
    src.mkdir(parents=True, exist_ok=True)

    if not args.reuse:
        langs = "ja,ja-orig,ja-JP" + ("" if args.no_chat else ",live_chat")
        print("[1/2] 下载元数据、日语字幕" + ("" if args.no_chat else "、聊天回放（长直播要几分钟）"), flush=True)
        subprocess.run(ytdlp + [
            "--skip-download", "--write-info-json", "--write-auto-subs", "--write-subs",
            "--sub-langs", langs, "--sub-format", "vtt/json/best",
            "-o", str(src / "src.%(ext)s"), args.url,
        ], check=True)

    info = json.loads((src / "src.info.json").read_text(encoding="utf-8"))
    duration = float(info.get("duration") or 0)
    vtts = sorted(src.glob("src.*.vtt"))
    subs = dedupe_rolling(parse_vtt(vtts[0].read_text(encoding="utf-8"))) if vtts else []
    chat_file = src / "src.live_chat.json"
    chat = parse_live_chat(chat_file) if chat_file.exists() else []
    heatmap = info.get("heatmap") or []
    if not duration:
        duration = max([e for _s, e, _t in subs] + [t for t, *_ in chat] + [60])

    print(f"[2/2] 汇总：{mmss(duration)}，字幕 {len(subs)} 行，弹幕 {len(chat)} 条，热度 {len(heatmap)} 格")
    if not subs:
        print("      ⚠️  没拿到日语字幕（存档刚公开时常见，过几小时再跑）")

    rows, has_chat, has_heat = build(duration, subs, chat, heatmap)
    title = f"{info.get('title', vid)}（{info.get('channel', '')}）"
    write_timeline(rows, out / "timeline.md", title, has_chat, has_heat)
    url = info.get("webpage_url") or args.url
    spans = find_peaks(rows, args.top)
    write_peaks(rows, spans, out / "peaks.md", url, chat)
    from scout_chart import write_chart
    write_chart(rows, spans, out / "heatmap.html", title, url, has_chat, has_heat)
    print(f"完成：{out / 'heatmap.html'}\n      {out / 'peaks.md'}\n      {out / 'timeline.md'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

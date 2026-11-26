#!/usr/bin/env python3
"""从 YouTube 直播存档截取片段，并顺带拉日语自动字幕。

用法：
    .venv/bin/python fetch.py URL 1:23:45 1:28:30
    .venv/bin/python fetch.py URL 1:23:45 1:28:30 --name ep01
    .venv/bin/python fetch.py URL 1:23:45 1:28:30 --subs-only   # 只要字幕

输出（streams/<视频ID>/video/）：
    <name>.mp4         片段视频（切点强制关键帧，起止精确，会重新编码切点附近）
    <name>.yt.ja.srt   YouTube 自动字幕，已去掉滚动重复、时间平移到片段内
    <name>.yt.ja.vtt   原始字幕（整场，未裁剪），留档

YouTube 自动字幕的用处：给 LLM 校对时当第二份参考，和 ASR 对比 CER 时当基线。
它的时间轴是滚动式的，不要直接当成品用。
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
YTDLP = [str(HERE / ".venv" / "bin" / "yt-dlp"), "--js-runtimes", "node"]


def parse_hms(s: str) -> float:
    parts = [float(p) for p in s.split(":")]
    sec = 0.0
    for p in parts:
        sec = sec * 60 + p
    return sec


def fmt_hms(sec: float) -> str:
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    return f"{int(h)}:{int(m):02d}:{s:06.3f}"


def fmt_srt(sec: float) -> str:
    ms = max(0, round(sec * 1000))
    h, ms = divmod(ms, 3_600_000)
    m, ms = divmod(ms, 60_000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"


TS_RE = re.compile(r"(\d+):(\d{2}):(\d{2})\.(\d{3})\s+-->\s+(\d+):(\d{2}):(\d{2})\.(\d{3})")
TAG_RE = re.compile(r"<[^>]+>")


def parse_vtt(text: str) -> list[tuple[float, float, list[str]]]:
    # 逐行解析：YouTube 的 cue 里会夹只有空格的行，不能按空行分块
    cues = []
    for ln in text.replace("\r\n", "\n").split("\n"):
        m = TS_RE.search(ln)
        if m:
            g = [int(x) for x in m.groups()]
            start = g[0] * 3600 + g[1] * 60 + g[2] + g[3] / 1000
            end = g[4] * 3600 + g[5] * 60 + g[6] + g[7] / 1000
            cues.append((start, end, []))
        elif cues:
            t = TAG_RE.sub("", ln).strip()
            if t:
                cues[-1][2].append(t)
    return cues


def dedupe_rolling(cues):
    """YouTube 自动字幕每条带上一行 + 新的一行，并夹着 10ms 的过渡条。
    只保留第一次出现的新行，起点取它首次出现的时间，终点取下一行出现的时间。"""
    lines: list[list] = []  # [start, end, text]
    last = None
    for start, end, body in cues:
        if end - start < 0.05:  # 过渡条
            continue
        for text in body:
            if text == last:
                continue
            if lines and lines[-1][1] > start:
                lines[-1][1] = start
            lines.append([start, end, text])
            last = text
    return lines


def clip_and_shift(lines, t0: float, t1: float):
    out = []
    for s, e, text in lines:
        if e <= t0 or s >= t1:
            continue
        out.append((max(s, t0) - t0, min(e, t1) - t0, text))
    return out


def write_srt(lines, path: Path) -> None:
    buf = []
    for i, (s, e, text) in enumerate(lines, 1):
        buf += [str(i), f"{fmt_srt(s)} --> {fmt_srt(e)}", text, ""]
    path.write_text("\n".join(buf), encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("url")
    ap.add_argument("start", help="起点，如 1:23:45 或 83:45.5")
    ap.add_argument("end", help="终点")
    ap.add_argument("--name", help="输出名（默认 视频ID_起点）")
    ap.add_argument("--subs-only", action="store_true", help="只拉字幕，不下视频")
    ap.add_argument("--cookies-from-browser", metavar="BROWSER",
                    help="需要登录才能看的存档时用，如 chrome / safari")
    ap.add_argument("--cookies", metavar="FILE", help="Netscape 格式的 cookies.txt（浏览器扩展导出）")
    args = ap.parse_args()

    t0, t1 = parse_hms(args.start), parse_hms(args.end)
    if t1 <= t0:
        sys.exit("终点要晚于起点")

    common = YTDLP[:]
    if args.cookies_from_browser:
        common += ["--cookies-from-browser", args.cookies_from_browser]
    if args.cookies:
        common += ["--cookies", str(Path(args.cookies).expanduser())]

    vid = subprocess.run(common + ["--print", "id", "--skip-download", args.url],
                         check=True, capture_output=True, text=True).stdout.strip().splitlines()[-1]
    name = args.name or f"{vid}_{args.start.replace(':', '')}"
    out = HERE / "streams" / vid / "video"
    out.mkdir(parents=True, exist_ok=True)

    # 1) 字幕：整场下载（yt-dlp 的分段下载不裁字幕），本地再裁
    print("[1/2] 拉日语字幕", flush=True)
    subprocess.run(common + [
        "--skip-download", "--write-auto-subs", "--write-subs",
        "--sub-langs", "ja,ja-orig,ja-JP", "--sub-format", "vtt",
        "-o", str(out / f"{name}.yt.%(ext)s"), args.url,
    ], check=True)
    vtts = sorted(out.glob(f"{name}.yt.*.vtt"))
    if vtts:
        vtt = vtts[0]
        lines = clip_and_shift(dedupe_rolling(parse_vtt(vtt.read_text(encoding="utf-8"))), t0, t1)
        srt = out / f"{name}.yt.ja.srt"
        write_srt(lines, srt)
        print(f"      {len(lines)} 行 → {srt.name}（来源 {vtt.name}）")
    else:
        print("      ⚠️  这场没有日语字幕（直播存档的自动字幕有时要过几小时才生成）")

    # 2) 视频片段
    if not args.subs_only:
        print(f"[2/2] 下载片段 {fmt_hms(t0)} – {fmt_hms(t1)}", flush=True)
        subprocess.run(common + [
            "--download-sections", f"*{t0}-{t1}", "--force-keyframes-at-cuts",
            "-f", "bv*[ext=mp4][height<=1080]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b",
            "--merge-output-format", "mp4",
            "-o", str(out / f"{name}.%(ext)s"), args.url,
        ], check=True)

    print(f"完成：{out}")
    print(f"下一步：.venv/bin/python transcribe.py {out / (name + '.mp4')} --context context.txt")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""整场转写：没有 YouTube 字幕，或想通读整场挑合集高光时用。

用法：
    .venv/bin/python asr_full.py streams/<视频ID> --cookies cookies.txt

步骤：
    1. 下载整场音频 → streams/<ID>/audio/full.m4a（已存在就跳过）
    2. 切成 30 分钟一段 → audio/part_<起始秒>.m4a（无损切分，很快）
    3. 逐段跑 transcribe.py → asr/part_<起始秒>.ja.srt（已转过的跳过，中断后重跑能接着做）
    4. merge_view.py → merged.md（台词 + 弹幕按整场时间穿插的通读稿）

M4 实测约 8–11 倍实时：6 小时的直播约 40 分钟。
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
PY = str(HERE / ".venv" / "bin" / "python")
PART_SEC = 1800


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("stream_dir", type=Path, help="streams/<视频ID>（先跑过 scout.py）")
    ap.add_argument("--cookies", metavar="FILE")
    ap.add_argument("--cookies-from-browser", metavar="BROWSER", help="直接读浏览器登录状态，如 chrome")
    ap.add_argument("--context", default=None, help="偏置词文件或字符串；默认 streams/<ID>/context.txt，其次 context.txt")
    ap.add_argument("--json-progress", action="store_true", help="输出 \"@@ \" 开头的 JSON 进度行（ClipKit 用）")
    args = ap.parse_args()

    def emit(**kw):
        if args.json_progress:
            print("@@ " + json.dumps(kw, ensure_ascii=False), flush=True)

    root = args.stream_dir.resolve()
    info = json.loads((root / "src" / "src.info.json").read_text(encoding="utf-8"))
    audio, asr = root / "audio", root / "asr"
    audio.mkdir(exist_ok=True)
    full = audio / "full.m4a"

    if not full.exists():
        print("[1/4] 下载整场音频", flush=True)
        emit(stage="download")
        cmd = [str(HERE / ".venv" / "bin" / "yt-dlp"), "--js-runtimes", "node", "-f", "ba[ext=m4a]/ba",
               "-o", str(audio / "full.%(ext)s"), info["webpage_url"]]
        if args.cookies_from_browser:
            cmd[1:1] = ["--cookies-from-browser", args.cookies_from_browser]
        elif args.cookies:
            cmd[1:1] = ["--cookies", args.cookies]
        subprocess.run(cmd, check=True)
    else:
        print("[1/4] 整场音频已存在", flush=True)

    duration = int(info.get("duration") or 0)
    print(f"[2/4] 切成 {PART_SEC // 60} 分钟一段", flush=True)
    parts = []
    for start in range(0, duration, PART_SEC):
        p = audio / f"part_{start:05d}.m4a"
        if not p.exists():
            subprocess.run(["ffmpeg", "-nostdin", "-y", "-loglevel", "error", "-ss", str(start), "-t", str(PART_SEC),
                            "-i", str(full), "-c", "copy", str(p)], check=True)
        parts.append((start, p))

    local_ctx = root / "context.txt"
    context = args.context or str(local_ctx if local_ctx.exists() else HERE / "context.txt")
    print(f"[3/4] 转写 {len(parts)} 段", flush=True)
    for i, (start, p) in enumerate(parts, 1):
        # 输出 asr/part_<起始秒>.ja.srt，merge_view 按文件名里的秒数换算整场时间
        if (asr / f"{p.stem}.ja.srt").exists():
            print(f"      {i}/{len(parts)} 已转过，跳过", flush=True)
            emit(stage="part", index=i, total=len(parts), start=start, skipped=True)
            continue
        emit(stage="part", index=i, total=len(parts), start=start, skipped=False)
        print(f"      {i}/{len(parts)} 从 {start // 3600}:{start % 3600 // 60:02d}:00 开始", flush=True)
        cmd = [PY, str(HERE / "transcribe.py"), str(p), "-o", str(asr), "--context", context]
        subprocess.run(cmd + (["--json-progress"] if args.json_progress else []), check=True)

    print("[4/4] 生成通读稿", flush=True)
    subprocess.run([PY, str(HERE / "merge_view.py"), str(root)], check=True)
    emit(stage="merged", path=str(root / "merged.md"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

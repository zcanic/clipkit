#!/usr/bin/env python3
"""补台词之后：把 ASR 台词和弹幕按整场时间穿插成一份通读稿。

用法：
    .venv/bin/python merge_view.py streams/<视频ID>

读取 streams/<ID>/asr/seg_<起始秒>.ja.srt 和 streams/<ID>/src/src.live_chat.json，
写出 streams/<ID>/merged.md：每行「整场时间  台词」或「整场时间 💬 弹幕」。
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from scout import EMOJI_RE, parse_live_chat  # noqa: E402


def hms(s: float) -> str:
    s = int(s)
    return f"{s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}"


def read_srt(p: Path):
    cues = []
    for block in p.read_text(encoding="utf-8").strip().split("\n\n"):
        lines = block.split("\n")
        if len(lines) < 3:
            continue
        h, m, rest = lines[1].split(" --> ")[0].split(":")
        s, ms = rest.split(",")
        cues.append((int(h) * 3600 + int(m) * 60 + int(s) + int(ms) / 1000, " ".join(lines[2:])))
    return cues


def main() -> int:
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    root = Path(sys.argv[1])
    chat_file = root / "src" / "src.live_chat.json"
    chat = parse_live_chat(chat_file) if chat_file.exists() else []
    out = []
    files = [f for f in (root / "asr").glob("*.ja.srt") if re.match(r"(seg|part)_\d+\.", f.name)]
    for f in sorted(files, key=lambda f: int(re.search(r"_(\d+)\.", f.name).group(1))):
        off = int(re.search(r"_(\d+)\.", f.name).group(1))
        cues = [(t + off, x) for t, x in read_srt(f)]
        if not cues:
            continue
        end = cues[-1][0] + 5
        msgs = [(t, EMOJI_RE.sub("", x).strip() or x) for t, x, _ in chat if off <= t < end]
        events = sorted([(t, "  ", x) for t, x in cues] + [(t, "💬", x) for t, x in msgs])
        out.append(f"\n## 段 {hms(off)}\n")
        out += [f"{hms(t)} {k} {x}" for t, k, x in events]
    dst = root / "merged.md"
    dst.write_text("\n".join(out) + "\n", encoding="utf-8")
    print(dst)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

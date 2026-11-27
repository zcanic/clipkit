#!/usr/bin/env python3
"""日语直播片段 → SRT（Qwen3-ASR 转写 + Qwen3-ForcedAligner 对齐）。

用法：
    .venv/bin/python transcribe.py clips/xxx.mp4
    .venv/bin/python transcribe.py clips/xxx.mkv --context context.txt

输出（默认：streams/<视频ID>/asr/；不在 streams 下的文件写到 out/<文件名>/）：
    <name>.ja.srt     句级字幕，直接拖进字幕轻预览 / 达芬奇
    <name>.words.json 逐字时间戳 + 全文，留给 CER 对比和重新分句
    <name>.txt        纯文本，方便贴给 LLM 校对

原则：时间戳只来自对齐模型，后续 LLM 只改文本。
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

DEFAULT_MODEL = "Qwen/Qwen3-ASR-1.7B"
DEFAULT_ALIGNER = "Qwen/Qwen3-ForcedAligner-0.6B"


def extract_audio(src: Path, dst: Path) -> None:
    """用 ffmpeg 抽成 16 kHz 单声道 wav（mkv/mp4/m4a 都行）。"""
    cmd = ["ffmpeg", "-nostdin", "-y", "-loglevel", "error", "-i", str(src),
           "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", str(dst)]
    subprocess.run(cmd, check=True)


def fmt_ts(sec: float) -> str:
    ms = max(0, round(sec * 1000))
    h, ms = divmod(ms, 3_600_000)
    m, ms = divmod(ms, 60_000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"


def write_srt(cues: list[dict], path: Path) -> None:
    lines = []
    for i, c in enumerate(cues, 1):
        lines += [str(i), f"{fmt_ts(c['start'])} --> {fmt_ts(c['end'])}", c["text"], ""]
    path.write_text("\n".join(lines), encoding="utf-8")


def load_context(arg: str | None) -> str:
    """--context 可以直接给词，也可以给一个文件（每行一个词，# 开头是注释）。"""
    if not arg:
        return ""
    p = Path(arg)
    if p.is_file():
        words = [ln.strip() for ln in p.read_text(encoding="utf-8").splitlines()]
        return " ".join(w for w in words if w and not w.startswith("#"))
    return arg


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("input", type=Path, help="视频或音频文件")
    ap.add_argument("-o", "--out-dir", type=Path, help="输出目录（默认 out/<文件名>/）")
    ap.add_argument("--model", default=DEFAULT_MODEL)
    ap.add_argument("--aligner", default=DEFAULT_ALIGNER)
    ap.add_argument("--context", help="偏置词：V 的名字、梗、游戏术语。可给文件路径")
    ap.add_argument("--max-chars", type=int, default=32,
                    help="每条字幕最大显示宽度（全角算 2），默认 32 ≈ 16 个汉字/假名")
    ap.add_argument("--max-dur", type=float, default=5.0, help="每条字幕最长秒数")
    ap.add_argument("--max-gap", type=float, default=0.6, help="超过这么长的停顿就断句（秒）")
    ap.add_argument("--json-progress", action="store_true",
                    help="输出机器可读进度：以 \"@@ \" 开头的 JSON 行（ClipKit 用）")
    args = ap.parse_args()

    def emit(**kw):
        if args.json_progress:
            print("@@ " + json.dumps(kw, ensure_ascii=False), flush=True)

    src = args.input.expanduser().resolve()
    if not src.exists():
        sys.exit(f"找不到文件：{src}")
    name = src.stem
    # 默认输出：在 streams/<ID>/ 下的文件 → streams/<ID>/asr/；其他 → out/<文件名>/
    stream_dir = next((p for p in src.parents if p.parent.name == "streams"), None)
    default = stream_dir / "asr" if stream_dir else Path(__file__).parent / "out" / name
    out = (args.out_dir or default).resolve()
    out.mkdir(parents=True, exist_ok=True)

    # 模型已缓存时走离线模式：否则每次加载都会联网检查更新，
    # 网络抖一下（实测：代理 503）整段转写就失败。
    hub = Path(os.environ.get("HF_HOME", Path.home() / ".cache" / "huggingface")) / "hub"
    if all((hub / f"models--{m.replace('/', '--')}" / "snapshots").exists() for m in (args.model, args.aligner)):
        os.environ.setdefault("HF_HUB_OFFLINE", "1")

    # 延迟导入：--help 时不用加载 MLX
    from mlx_qwen3_asr import transcribe
    from mlx_qwen3_asr.writers import group_subtitle_segments
    # MLX 默认把用过的显存全留着当缓存：16 GB 的机器上峰值实测 11.9 GB，挤进 swap 后看着像卡死。
    # 限 1 GB 缓存后峰值 8.9 GB，结果和速度不变（11-27，5 分钟音频）
    import mlx.core as mx
    mx.set_cache_limit(int(float(os.environ.get("CLIPKIT_MLX_CACHE_GB", "1")) * (1 << 30)))

    context = load_context(args.context)
    with tempfile.TemporaryDirectory() as tmp:
        wav = Path(tmp) / "audio.wav"
        print(f"[1/3] 抽音轨：{src.name}", flush=True)
        emit(stage="extract", progress=0.0)
        extract_audio(src, wav)

        print(f"[2/3] 转写 + 对齐（{args.model}；首次运行会下载模型）", flush=True)
        emit(stage="load")   # 加载两个模型 + 第一块要十几秒，期间没有别的进度
        t0 = time.time()
        result = transcribe(
            str(wav),
            model=args.model,
            forced_aligner=args.aligner,
            language="Japanese",
            context=context,
            return_timestamps=True,
            return_chunks=True,
            on_progress=(lambda e: emit(stage="asr", progress=round(float(e.get("progress") or 0), 4))
                         if e.get("event") == "chunk_completed" else
                         emit(stage="align") if e.get("event") == "completed" else None)
            if args.json_progress else None,
        )
        elapsed = time.time() - t0

    if not result.segments:
        sys.exit("没有拿到时间戳（对齐失败？）。全文：\n" + result.text)

    cues = group_subtitle_segments(
        result.segments, language=result.language, text=result.text,
        max_chars=args.max_chars, max_duration_sec=args.max_dur, max_gap_sec=args.max_gap,
    )

    # 偏置词泄漏：静音片段里模型会把 context 原文当台词「念」出来
    # （实测：「鹿乃まほろまほろミリプロミリ鯖マイクラお馬さん」反复出现）。
    # 一条字幕如果去掉标点后完全是偏置词串的一部分、且长度 ≥5，就当作泄漏删掉。
    if context:
        joined = re.sub(r"\s", "", context)
        before = len(cues)
        cues = [c for c in cues
                if not ((t := re.sub(r"[\s、。，,.!?！？…]", "", c["text"])) and len(t) >= 5 and t in joined)]
        if len(cues) < before:
            print(f"      已删除 {before - len(cues)} 条偏置词泄漏")

    srt = out / f"{name}.ja.srt"
    write_srt(cues, srt)
    (out / f"{name}.txt").write_text(result.text + "\n", encoding="utf-8")
    (out / f"{name}.words.json").write_text(json.dumps({
        "source": str(src), "model": args.model, "aligner": args.aligner,
        "context": context, "language": result.language, "elapsed_sec": round(elapsed, 1),
        "truncated": result.truncated, "text": result.text,
        "chunks": result.chunks, "words": result.segments,
    }, ensure_ascii=False, indent=1), encoding="utf-8")

    dur = cues[-1]["end"] if cues else 0
    print(f"[3/3] 完成：{len(cues)} 条字幕，音频约 {dur:.0f} 秒，用时 {elapsed:.0f} 秒")
    emit(stage="done", cues=len(cues), audio_sec=round(dur, 1), elapsed_sec=round(elapsed, 1), srt=str(srt))
    if result.truncated:
        print("⚠️  有分块因 max_new_tokens 被截断，检查一下结尾是否缺字")
    print(f"      {srt}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

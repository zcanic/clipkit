"""渲染集中线叠加层：1920x1080 30fps，ProRes 4444 带透明通道（达芬奇直接放 V2 轨）。
其他图形动效用户自己找。

用法: python3 -I motion.py [效果名 ...]   不给名字就全部渲染
"""
import math, os, subprocess, sys
import numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageFilter

W, H, FPS, S = 1920, 1080, 60, 2  # S = 超采样倍数（抗锯齿）
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
FONT = "/System/Library/Fonts/ヒラギノ角ゴシック W8.ttc"
CX, CY = W * S / 2, H * S / 2

EFFECTS = {}


def fx(folder, name, dur, desc, fps=60):
    def deco(fn):
        EFFECTS[name] = (folder, dur, desc, fn, fps)
        return fn
    return deco


# ---------- 小工具 ----------
def clamp(x, a=0.0, b=1.0):
    return max(a, min(b, x))


def ease_out(x):
    x = clamp(x)
    return 1 - (1 - x) ** 3


def ease_in(x):
    x = clamp(x)
    return x**3


def back(x, k=2.2):
    """带回弹的弹出"""
    x = clamp(x)
    return 1 + (k + 1) * (x - 1) ** 3 + k * (x - 1) ** 2


def canvas():
    return Image.new("RGBA", (W * S, H * S), (0, 0, 0, 0))


def fade_alpha(img, a):
    if a >= 1:
        return img
    r, g, b, al = img.split()
    al = al.point(lambda v: int(v * clamp(a)))
    return Image.merge("RGBA", (r, g, b, al))


def paste_icon(base, icon, cx, cy, scale=1.0, rot=0.0, alpha=1.0):
    if scale <= 0.01 or alpha <= 0:
        return
    w, h = icon.size
    ic = icon.resize((max(1, int(w * scale)), max(1, int(h * scale))), Image.LANCZOS)
    if rot:
        ic = ic.rotate(rot, Image.BICUBIC, expand=True)
    ic = fade_alpha(ic, alpha)
    base.alpha_composite(ic, (int(cx - ic.size[0] / 2), int(cy - ic.size[1] / 2)))


def text_icon(ch, size, fill, stroke, sw):
    f = ImageFont.truetype(FONT, size * S)
    tmp = ImageDraw.Draw(Image.new("RGBA", (10, 10)))
    x0, y0, x1, y1 = tmp.textbbox((0, 0), ch, font=f, stroke_width=sw * S)
    im = Image.new("RGBA", (x1 - x0 + 20, y1 - y0 + 20), (0, 0, 0, 0))
    ImageDraw.Draw(im).text((10 - x0, 10 - y0), ch, font=f, fill=fill, stroke_width=sw * S, stroke_fill=stroke)
    return im


def star4(d, cx, cy, r, fill, thin=0.22):
    pts = []
    for k in range(8):
        a = math.pi / 4 * k - math.pi / 2
        rr = r if k % 2 == 0 else r * thin
        pts.append((cx + rr * math.cos(a), cy + rr * math.sin(a)))
    d.polygon(pts, fill=fill)


def heart_pts(cx, cy, r, n=120):
    pts = []
    for k in range(n):
        t = 2 * math.pi * k / n
        x = 16 * math.sin(t) ** 3
        y = 13 * math.cos(t) - 5 * math.cos(2 * t) - 2 * math.cos(3 * t) - math.cos(4 * t)
        pts.append((cx + x * r / 16, cy - y * r / 16))
    return pts


# ---------- 强调 ----------
@fx("动效", "集中线_白", 2.0, "白色集中线，闪烁循环，中间留空。配吐槽、爆点", 30)
def speedlines_white(i, t, color=(255, 255, 255, 235)):
    im = canvas()
    d = ImageDraw.Draw(im)
    rng = np.random.default_rng(i)  # 每帧换一次（30fps），产生闪烁
    R = math.hypot(CX, CY) * 1.05
    for _ in range(110):
        a = rng.uniform(0, 2 * math.pi)
        r_in = R * rng.uniform(0.38, 0.72)
        wdt = rng.uniform(0.004, 0.016)
        p1 = (CX + R * math.cos(a - wdt), CY + R * math.sin(a - wdt))
        p2 = (CX + R * math.cos(a + wdt), CY + R * math.sin(a + wdt))
        p3 = (CX + r_in * math.cos(a), CY + r_in * math.sin(a))
        d.polygon([p1, p2, p3], fill=color)
    return im


@fx("动效", "集中线_黑", 2.0, "黑色集中线，适合亮画面或严肃吐槽", 30)
def speedlines_black(i, t):
    return speedlines_white(i, t, (10, 10, 10, 235))


# ---------- 渲染 ----------
def render(name):
    folder, dur, desc, fn, fps = EFFECTS[name]
    os.makedirs(os.path.join(OUT, folder), exist_ok=True)
    out = os.path.join(OUT, folder, f"{name}.mov")
    nfr = int(round(dur * fps))
    enc = subprocess.Popen(["ffmpeg", "-y", "-loglevel", "error", "-f", "rawvideo", "-pix_fmt", "rgba", "-s", f"{W}x{H}", "-r", str(fps), "-i", "-",
                            "-c:v", "prores_ks", "-profile:v", "4444", "-pix_fmt", "yuva444p10le", "-alpha_bits", "16", "-vendor", "apl0",
                            "-metadata", f"comment={desc}", out], stdin=subprocess.PIPE)
    for k in range(nfr):
        img = fn(k, k / fps).resize((W, H), Image.LANCZOS)
        enc.stdin.write(img.tobytes())
    enc.stdin.close()
    enc.wait()
    print(f"{folder}/{name}.mov  {dur}s  {os.path.getsize(out) / 1e6:.1f} MB", flush=True)


if __name__ == "__main__":
    names = sys.argv[1:] or list(EFFECTS)
    for nme in names:
        render(nme)

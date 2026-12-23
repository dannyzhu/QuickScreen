# /// script
# dependencies = ["numpy==2.5.5", "pillow==12.2.0"]
# ///
"""Original landscapes, no source photos. Run with uv run scripts/generate-wallpapers.py."""
from pathlib import Path
import numpy as np
from PIL import Image, ImageDraw

root = Path(__file__).resolve().parents[1]
W, H = 3840, 2160
x = np.arange(W, dtype=np.float32)[None, :] / W
y = np.arange(H, dtype=np.float32)[:, None] / H

def color(s):
    return np.array(list(bytes.fromhex(s)), dtype=np.float32)

def mix(a, b, t):
    return a + (b-a) * np.clip(t, 0, 1)[..., None]

def field(w, h):
    return np.asarray(Image.fromarray(rng.standard_normal((h,w), dtype=np.float32)).resize(
        (W,H), Image.Resampling.BICUBIC))

def ridge(n):
    return np.interp(x, np.linspace(0, 1, n), rng.uniform(-1,1,n)).astype(np.float32)

def paint(name, seed, horizon, top, edge, sun, base, high, low, water):
    global rng
    rng = np.random.default_rng(seed)
    sx, sy, radius = sun
    d = np.hypot((x-sx)*W/H, y-sy)
    sky = mix(color(top), color(edge), y/horizon) + np.zeros_like(d[...,None])
    haze = sum(field(6*2**i, 35*2**i) * .61**i for i in range(6))
    sky += (np.maximum(haze,0) * 7 * np.sin(y*4)**2)[...,None]
    sky = mix(sky, color("ffe8bd"), .72*np.exp(-5*d))
    sky = mix(sky, color("fff7dc"), np.clip((radius-d)*H,0,1))
    desert = name == "dunes"
    for i in range(7):
        p = i/6
        if desert:
            line = .47 + p*.49 + .082*np.cos(7*x+2.7*i) + .042*np.sin(14*x-i*.9)
            line += .003*np.sin(47*x+2*i)
            slope = np.gradient(line, axis=1)*W
            shade = np.clip(.47+slope*.7 + (y-line)*2.6, 0, 1)
            sand = mix(color(low),color(high), shade)
            sand = mix(sand, color(base), .2+p*.36+2*(y-line))
            layer = mix(sand,color(edge),.58*(1-p)**3)
        else:
            rough = .18 if name=="alpine" else .068
            noise = sum(ridge(10*2**j)*.56**j for j in range(10))
            line = horizon-.14+p*.21 - (.20+.16*p)*abs(x-sx)*1.4 + rough*noise*.64
            if name=="coast":
                line = horizon-.07+p*.145 + .115*np.cos(6*x-2+i*.3)+rough*noise*.48
            layer = mix(color(high), color(low), np.array(p**.78))
            layer = mix(layer, color(edge), (y-line)*1.25*(1-p))
        sky = np.where((y>=line)[...,None], layer, sky)
    if not desert:
        depth = np.clip((y-horizon)/(1-horizon),0,1)
        waves = field(100,1400)+field(29,510)*.8+field(90,950)*.35
        rows = np.clip(((2*horizon-y)*H + (6+35*depth)*waves).astype(int),0,H-1)
        sea = mix(sky[rows,np.arange(W)], mix(color(water),color(base),depth**.55), .42+.41*depth)
        glint = np.exp(-((x-sx)/(.02+depth*.15))**2)*np.maximum(waves-1.15,0)
        sea = mix(sea,color("ffdfae"),glint*.61)
        sky = np.where((y>horizon)[...,None],sea,sky)
    sky += rng.normal(0,1.32,(H,W,1)).astype(np.float32)
    img = Image.fromarray(np.clip(sky,0,255).astype(np.uint8))
    if not desert:
        pen=ImageDraw.Draw(img)
        for _ in range(9):
            cx,cy=int(W*rng.uniform(.52,.64)),int(H*rng.uniform(.22,.29))
            r=int(rng.integers(6,18))
            pen.line([(cx-r,cy-3),(cx-r//2,cy-3),(cx,cy+2),(cx+r//2,cy-4),(cx+r,cy-6)],fill="#34405b",width=3)
    for directory in ("macos/Sources/QuickScreenSystem/StandbyAssets/wallpapers","windows/internal/receiver/wallpapers"):
        img.save(root/directory/(name+".jpg"), quality=94, subsampling=0, optimize=True)

paint("alpine",42,.682,"385482","ffd3b4",(.39,.375,.058),"13243b","c99299","122c4c","e0abb0")
paint("coast",50,.553,"092659","6fbbcd",(.28,.22,.048),"061832","41819e","072345","59b9c1")
paint("dunes",68,.56,"61445d","ffca8d",(.61,.276,.066),"2b142c","ffab58","8d3640",None)

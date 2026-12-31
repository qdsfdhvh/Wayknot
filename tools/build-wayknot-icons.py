#!/usr/bin/env python3
"""Render Wayknot B icons from design/icons/B SVG masters into Assets.xcassets."""
from __future__ import annotations
import json, shutil, subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "design" / "icons" / "B"
ASSETS = ROOT / "ConcordiOS" / "Assets.xcassets"
RSVG = shutil.which("rsvg-convert")
if not RSVG:
    raise SystemExit("rsvg-convert is required")

def render(stem: str, out: Path, size: int = 1024) -> None:
    out.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run([RSVG, "-w", str(size), "-h", str(size), "-f", "png", str(SRC / f"{stem}.svg"), "-o", str(out)], check=True)

def info() -> dict:
    return {"author": "xcode", "version": 1}

def write_json(path: Path, obj: dict) -> None:
    path.write_text(json.dumps(obj, indent=2, ensure_ascii=False) + "\n")

def appicon_set(name: str, specs: list[tuple[str, str | None]]) -> None:
    folder = ASSETS / f"{name}.appiconset"
    if folder.exists():
        shutil.rmtree(folder)
    folder.mkdir(parents=True)
    images = []
    for stem, appearance in specs:
        filename = f"{name}-{stem}.png"
        render(stem, folder / filename)
        item = {"filename": filename, "idiom": "universal", "platform": "ios", "size": "1024x1024"}
        if appearance:
            item["appearances"] = [{"appearance": "luminosity", "value": appearance}]
        images.append(item)
    write_json(folder / "Contents.json", {"images": images, "info": info()})

def imageset(name: str, stem: str) -> None:
    folder = ASSETS / f"{name}.imageset"
    if folder.exists():
        shutil.rmtree(folder)
    folder.mkdir(parents=True)
    render(stem, folder / "icon.png")
    write_json(folder / "Contents.json", {"images": [{"filename": "icon.png", "idiom": "universal", "scale": "1x"}], "info": info()})

appicon_set("AppIcon", [("main", None), ("dark", "dark"), ("tinted", "tinted")])
for key, stem in [("B1", "B1-pure-bw"), ("B2", "B2-paper-color"), ("B3", "B3-night"),
                  ("B5", "B5-line-art"), ("B7", "B7-tonal"), ("B8", "B8-celadon")]:
    appicon_set(key, [(stem, None)])
    imageset(f"WayknotIcon{key}", stem)
imageset("WayknotIconMain", "main")
imageset("WayknotLogo", "main")
print("Wayknot icons written to", ASSETS)

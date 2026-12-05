#!/usr/bin/env python3
"""Build the Qwen-Image 2.1 LoRA dataset from the hand-built character folders.

ai-toolkit wants one flat folder per subject: the images plus a .txt caption
with the same stem. The source folders carry no captions, so every image gets
the character trigger word and a short descriptor. Identity lives in the
trigger; the descriptor only stops the model from binding clothes, framing or
background to it.

    python3 train/build_dataset.py           # writes train/out/dataset
    python3 train/build_dataset.py --zip     # plus train/out/dataset.zip

Edit CAPTIONS below if you want a different trigger or descriptor. Per-image
captions later (same stem as the image) are picked up untouched.
"""

from __future__ import annotations

import argparse
import shutil
import sys
import zipfile
from pathlib import Path

try:
    from PIL import Image
except ImportError:  # pragma: no cover
    sys.exit("Pillow is required: pip install pillow")

SOURCE = Path.home() / "Resimler" / "bir hatayla gelen uyanış comic" / "lora-datasets"
OUT = Path(__file__).resolve().parent / "out" / "dataset"

# folder name -> (trigger, descriptor)
CAPTIONS = {
    "ece": ("ohwx_ece", "a woman"),
    "asli": ("ohwx_asli", "a woman"),
    "ali_bey": ("ohwx_ali", "a man"),
    "ahmet_bey": ("ohwx_ahmet", "a man"),
    "burak": ("ohwx_burak", "a man"),
    "sinan": ("ohwx_sinan", "a man"),
}

EXTS = {".png", ".jpg", ".jpeg", ".webp", ".bmp"}
# below this the crop has too few pixels left to teach a face
MIN_SIDE = 240
# the long side is capped here; ai-toolkit buckets down from this anyway
MAX_LONG = 1536


def convert(src: Path, dst: Path) -> bool:
    try:
        with Image.open(src) as im:
            im = im.convert("RGB")
            w, h = im.size
            if min(w, h) < MIN_SIDE:
                return False
            long_side = max(w, h)
            if long_side > MAX_LONG:
                scale = MAX_LONG / long_side
                im = im.resize((round(w * scale), round(h * scale)), Image.LANCZOS)
            im.save(dst, "JPEG", quality=95, optimize=True)
            return True
    except Exception as exc:  # noqa: BLE001 - one bad file must not stop the build
        print(f"  ! {src.name}: {exc}")
        return False


def build(char_dir: Path, out_dir: Path, trigger: str, descriptor: str) -> tuple[int, int]:
    images = sorted(p for p in char_dir.iterdir() if p.suffix.lower() in EXTS)
    kept = 0
    for src in images:
        dst = out_dir / f"{src.stem}.jpg"
        if not convert(src, dst):
            continue
        caption = out_dir / f"{src.stem}.txt"
        if not caption.exists():
            caption.write_text(f"{trigger}, {descriptor}\n", encoding="utf-8")
        kept += 1
    return len(images), kept


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--zip", action="store_true", help="also write out/dataset.zip")
    ap.add_argument("--source", type=Path, default=SOURCE)
    ap.add_argument("--out", type=Path, default=OUT)
    args = ap.parse_args()

    if not args.source.is_dir():
        return f"source not found: {args.source}"

    if args.out.exists():
        shutil.rmtree(args.out)

    total_kept = 0
    for char_dir in sorted(p for p in args.source.iterdir() if p.is_dir()):
        name = char_dir.name
        if name not in CAPTIONS:
            print(f"- {name}: no entry in CAPTIONS, skipped")
            continue
        trigger, descriptor = CAPTIONS[name]
        out_dir = args.out / name
        out_dir.mkdir(parents=True)
        found, kept = build(char_dir, out_dir, trigger, descriptor)
        total_kept += kept
        print(f"+ {name}: {kept}/{found} images, trigger {trigger}")

    if args.zip:
        zpath = args.out.parent / "dataset.zip"
        with zipfile.ZipFile(zpath, "w", zipfile.ZIP_STORED) as zf:
            for p in sorted(args.out.rglob("*")):
                if p.is_file():
                    zf.write(p, p.relative_to(args.out))
        print(f"zip: {zpath} ({zpath.stat().st_size / 1_048_576:.1f} MB)")

    print(f"total: {total_kept} images in {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

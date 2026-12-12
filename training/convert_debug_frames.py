"""
Run with: python convert_debug_frames.py
Expects to be run from C:\\skool_courses\\2_1\\RPG_AI_Arena\\training
Reads every .npy in debug_frames\\ and writes a matching .png into debug_frames_converted\\
"""

from pathlib import Path
import numpy as np
from PIL import Image

SOURCE_DIR = Path("debug_frames")
OUTPUT_DIR = Path("debug_frames_converted")

OUTPUT_DIR.mkdir(exist_ok=True)

npy_files = sorted(SOURCE_DIR.glob("*.npy"))
print(f"Found {len(npy_files)} frames in {SOURCE_DIR}/")

for i, npy_path in enumerate(npy_files):
    arr = np.load(npy_path)
    img = Image.fromarray(arr.squeeze().astype(np.uint8))
    out_path = OUTPUT_DIR / (npy_path.stem + ".png")
    img.save(out_path)
    if (i + 1) % 50 == 0 or (i + 1) == len(npy_files):
        print(f"Converted {i + 1}/{len(npy_files)}")

print(f"Done. PNGs saved to {OUTPUT_DIR}/")

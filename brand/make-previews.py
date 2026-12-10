# Placeholder pictures for the control window (ui/app/preview*.jpg), shown until the first live frame arrives:
# soft light in the brand colours on the dark slate of the icon, generated so that nothing in the app is someone
# else's picture.  python3 brand/make-previews.py
import numpy as np
from PIL import Image

W, H = 1280, 720
y, x = np.mgrid[0:H, 0:W] / H
base = np.array([14, 16, 20], float)  # icon slate
looks = [  # (centre x, centre y, radius, colour) per light
    [(0.45, 0.30, 0.55, (0, 106, 217)), (1.45, 0.85, 0.60, (108, 176, 255)), (0.90, 1.10, 0.45, (44, 52, 66))],
    [(1.40, 0.25, 0.60, (0, 106, 217)), (0.35, 0.95, 0.55, (90, 70, 200)), (0.95, 0.55, 0.35, (108, 176, 255))],
    [(0.85, 0.20, 0.70, (40, 120, 200)), (0.20, 0.70, 0.45, (0, 106, 217)), (1.55, 1.00, 0.55, (70, 90, 160))],
]
rng = np.random.default_rng(60)
for i, look in enumerate(looks):
    img = np.broadcast_to(base, (H, W, 3)).copy()
    for cx, cy, r, col in look:
        glow = np.exp(-((x - cx) ** 2 + (y - cy) ** 2) / (2 * (r / 2) ** 2))[..., None]
        img += glow * (np.array(col, float) - base) * 0.55
    img += rng.normal(0, 1.2, img.shape)  # a little grain against banding
    name = "preview.jpg" if i == 0 else f"preview{i + 1}.jpg"
    Image.fromarray(np.clip(img, 0, 255).astype(np.uint8)).save(f"ui/app/{name}", quality=88)
    print("ui/app/" + name)

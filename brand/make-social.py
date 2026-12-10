# Social preview of the public repository (GitHub → Settings → Social preview, 1280x640) and README header:
# icon, name and what VIctor does on the placeholder light of ui/app/preview.jpg (brand/make-previews.py).
# python3 brand/make-social.py   (renders the icon with make-logo.py into a temporary folder first)
import subprocess, sys, tempfile
from PIL import Image, ImageDraw, ImageFont

W, H = 1280, 640
bg = Image.open("ui/app/preview.jpg").convert("RGB").crop((0, 40, W, 40 + H))
bg = Image.blend(bg, Image.new("RGB", (W, H), (14, 16, 20)), 0.25)
tmp = tempfile.mkdtemp()
subprocess.run([sys.executable, "brand/make-logo.py", tmp], check=True, capture_output=True)
icon = Image.open(f"{tmp}/VIctor-Dark.png").convert("RGBA").resize((300, 300), Image.LANCZOS)
bg.paste(icon, (110, (H - 300) // 2), icon)

def font(size, weight):  # SF Pro axes: width, optical size, grade, weight
    f = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", size)
    f.set_variation_by_axes([100, min(96, max(17, size)), 400, weight])
    return f

d = ImageDraw.Draw(bg)
x = 480
d.text((x, 175), "VIctor", font=font(104, 700), fill=(255, 255, 255))
d.text((x, 315), "Frame generation for", font=font(42, 500), fill=(235, 238, 245))
d.text((x, 367), "console games on the Mac", font=font(42, 500), fill=(235, 238, 245))
d.text((x, 445), "GTA 6 · PS5 · Xbox   30 → 60–180 fps, live", font=font(28, 400), fill=(108, 176, 255))
bg.save("brand/social-preview.png", optimize=True)
print("brand/social-preview.png")

#!/usr/bin/env python3
"""VIctor app icon: writes brand/VIctor.icon (Icon Composer format) and renders previews with Icon Composer's ictool.

The mark: a white V (a real frame, --real of the Glas theme) with two blue echoes trailing up-left along its motion
vector (generated in-between frames, --gen) and a blue I. VI = the Roman six. Layers are white masks on transparent
1024² canvases; colours, glass, shadow and translucency live in icon.json, per appearance (dark brand look everywhere,
the system tints it). make-app.sh compiles the .icon with actool. Run: python3 brand/make-logo.py [preview-dir]
"""
import json, os, subprocess, sys
from PIL import Image, ImageDraw

HERE = os.path.dirname(os.path.abspath(__file__))
ICON = os.path.join(HERE, "VIctor.icon")
ICTOOL = "/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
N, SS = 1024, 4                          # canvas, supersampling for smooth edges

W = 84                                   # stroke width (round caps)
H, VW, GAP = 334, 292, 150               # letter height, V width, V→I distance (axis to axis)
ECHO = (40, 28)                          # echo offset per step (up-left: the motion vector)
REAL, GEN = (237, 239, 241), (108, 176, 255)
BG = [((44, 52, 66), (14, 16, 20)),      # default: slate → near black (like the Glas theme)
      ((36, 41, 50), (8, 9, 12))]        # dark: a little deeper


def c(rgb, a=1.0): return "extended-srgb:%.5f,%.5f,%.5f,%.5f" % (rgb[0] / 255, rgb[1] / 255, rgb[2] / 255, a)


def mask(path, dx=0.0, dy=0.0):
    im = Image.new("L", (N * SS, N * SS), 0); d = ImageDraw.Draw(im); r = W * SS / 2
    q = [((x + dx) * SS, (y + dy) * SS) for x, y in path]
    d.line(q, fill=255, width=int(W * SS), joint="curve")
    for x, y in q: d.ellipse((x - r, y - r, x + r, y + r), fill=255)
    out = Image.new("RGBA", (N, N), (255, 255, 255, 0)); out.putalpha(im.resize((N, N), Image.LANCZOS)); return out


def layer(name, rgb, opacity=None, tinted=1.0):
    l = {"image-name": name + ".png", "name": name, "glass": True, "fill-specializations": [
        {"value": {"solid": c(rgb)}}, {"appearance": "dark", "value": {"solid": c(rgb)}},
        {"appearance": "tinted", "value": {"solid": c((255, 255, 255), tinted)}}]}
    if opacity is not None: l["opacity"] = opacity
    return l


def group(layers, translucency):
    return {"layers": layers, "shadow": {"kind": "neutral", "opacity": 0.5}, "translucency": {"enabled": True, "value": translucency}}


def main():
    V = [(0, 0), (VW / 2, H), (VW, 0)]; I = [(VW + GAP, 0), (VW + GAP, H)]
    # centre the letters, then nudge right/down by about half the echo trail so mark + echoes sit in the middle
    x0, x1, y0, y1 = 0 - W / 2, VW + GAP + W / 2, 0 - W / 2, H + W / 2
    dx = N / 2 - (x0 + x1) / 2 + ECHO[0] * 0.6; dy = N / 2 - (y0 + y1) / 2 + ECHO[1] * 0.6
    V = [(x + dx, y + dy) for x, y in V]; I = [(x + dx, y + dy) for x, y in I]
    a = os.path.join(ICON, "Assets"); os.makedirs(a, exist_ok=True)
    for name, im in {"V": mask(V), "I": mask(I), "echo1": mask(V, -ECHO[0], -ECHO[1]),
                     "echo2": mask(V, -2 * ECHO[0], -2 * ECHO[1])}.items():
        im.save(os.path.join(a, name + ".png"))
    o = {"start": {"x": 0.5, "y": 0}, "stop": {"x": 0.5, "y": 0.9}}
    icon = {"fill-specializations": [{"value": {"linear-gradient": [c(BG[0][0]), c(BG[0][1])], "orientation": o}},
                                     {"appearance": "dark", "value": {"linear-gradient": [c(BG[1][0]), c(BG[1][1])], "orientation": o}}],
            "groups": [group([layer("V", REAL), layer("I", GEN)], 0.4),
                       group([layer("echo1", GEN, 0.7), layer("echo2", GEN, 0.32, 0.5)], 0.55)],
            "supported-platforms": {"squares": "shared"}}
    json.dump(icon, open(os.path.join(ICON, "icon.json"), "w"), indent=2)
    print("wrote", ICON)
    if len(sys.argv) > 1:
        out = sys.argv[1]; os.makedirs(out, exist_ok=True)
        for r in ["Default", "Dark", "ClearLight", "ClearDark", "TintedLight", "TintedDark"]:
            subprocess.run([ICTOOL, ICON, "--export-image", "--output-file", os.path.join(out, "VIctor-%s.png" % r), "--platform", "macOS",
                            "--rendition", r, "--width", "1024", "--height", "1024", "--scale", "1"], check=True, capture_output=True)
        print("previews in", out)


if __name__ == "__main__":
    main()

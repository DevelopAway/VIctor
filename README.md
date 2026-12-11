# VIctor

![VIctor: frame generation for console games on the Mac](brand/social-preview.png)

**GTA 6 at 60, 90, 120 or 180 fps on your Mac.** VIctor is real-time frame generation (frame interpolation)
for console games: it takes the 30 fps picture of a PS5 or Xbox, from a capture card or PS Remote Play, and
shows a smooth 60 to 180 fps picture, live, at native 1440p. Every extra picture is made on the GPU from the
two newest real frames, with Apple's optical flow and Metal. Free and open source, for Apple silicon.

## Let your agent install it

Paste this into Claude Code, Codex or any other coding agent on your Mac:

```text
Install VIctor on this Mac. First check: Apple silicon and macOS 26 or later, otherwise stop and tell me.
Download the .dmg of the latest release (browser_download_url from
https://api.github.com/repos/DevelopAway/VIctor/releases/latest) and mount it.
Run `spctl -a -vv` on the VIctor.app inside: it must say "source=Notarized Developer ID" and
"origin=Developer ID Application: Sydney Fesser (384887N3UL)", otherwise unmount and stop.
Copy VIctor.app to /Applications (if VIctor is running, ask me before quitting it; replace an older copy),
then unmount. Open VIctor and tell me to allow Camera and Microphone when macOS asks.
```

## Requirements

- A Mac with Apple silicon and macOS 26 or later.
- A source: a PS5, Xbox Series X|S or any other HDMI source through a capture card that macOS sees as a camera
  (UVC, for example Elgato), or a console streaming window (PS Remote Play, chiaki-ng).
- A display with a high refresh rate, to see more than 60 fps.

## Install

Download the DMG of the [latest release](../../releases/latest), open it and drag VIctor into Applications.

On first start macOS asks for:

| Permission | Why |
|---|---|
| Camera | the capture card's picture |
| Microphone | the capture card's sound |
| Screen Recording | only to capture a streaming window |

**PlayStation 5 with a capture card:** turn off HDCP on the console (Settings → System → HDMI →
Enable HDCP), otherwise the card receives no picture.

## Use

Start the console stream or plug in the capture card, then open VIctor. It finds the source on its own and
shows the picture on the display with the highest refresh rate.

| Key | Does |
|---|---|
| F | fullscreen on/off |
| V | frame generation on/off, to compare with the untouched source |
| M | mode: fast (default) or standard |
| 2 / 3 / 4 / 6 | output 60 / 90 / 120 / 180 fps, as far as the display goes |
| L | lag: steps through 8, 17, 25, 33 and 50 ms |
| H | performance display on/off |
| Ctrl+Option+Q | quit, from anywhere |

Play in fullscreen: with a capture card macOS then hands the picture straight to the display and frame pacing
is exact. In a window the desktop compositor gets in between and a few frames stay one refresh too long.

**Modes.** Fast mode (default) draws every picture between the two newest real frames and is about 66 ms
behind the source. Standard mode uses Apple's frame interpolation at 60 fps.

## Limits

- SDR only.
- Next to something that moves differently from what is behind it (the car or figure the camera follows, the
  HUD) a faint halo can show.
- Fine regular patterns (stripes, grids) standing still over a moving background can shimmer.
- A captured window is composited by macOS: 98-99 % of frames on time instead of 100 %.
- The capture card's sound is not delayed to match the picture.

## Privacy

VIctor works entirely on your Mac. It sends nothing anywhere; recordings you make stay in the folder you choose.

## FAQ

**Can I play GTA 6 at 60 fps on PS5 or Xbox?** GTA 6 runs at 30 fps on consoles. VIctor does not change the
game: it takes the console's picture on its way to the display (console → capture card → Mac → display) and
adds generated pictures between the real ones, so you see 60, 90, 120 or 180 fps. The game itself still
reacts at 30 fps.

**Is there a Lossless Scaling or frame generation app for Mac?** Lossless Scaling runs on Windows. VIctor does
frame generation on the Mac, for console video from a capture card or a streaming window, with its own engine
on Apple's GPU.

**Does it add input lag?** Some: a picture between two real frames can only be made once the newer one has
arrived. In fast mode (default) the picture is about 66 ms behind the source; the L key lowers the delay
at the cost of more visible errors in fast motion.

**Which capture card do I need?** Any capture card that macOS sees as a camera (UVC) and that passes 1440p or
1080p at 60 Hz, for example an Elgato 4K X. On a PS5, turn off HDCP first.

**Does it work without a capture card?** Yes, with PS Remote Play or chiaki-ng: VIctor captures their window.
The streamed picture is compressed and macOS composites the window, so a capture card looks and paces better.

**Does it work with Xbox, Switch or a PC?** Anything that comes out of HDMI works through a capture card.

**Can this get me banned?** VIctor never touches the console or the game. It only processes the video on your
Mac.

## Keywords

GTA 6 frame generation Mac, GTA VI 60 fps, PS5 frame interpolation, Xbox frame generation, capture card frame
generation, Lossless Scaling for Mac, motion interpolation macOS, Elgato 4K X Mac, PS Remote Play 60 fps,
Apple silicon, Metal, optical flow.

## Build from source

Needs Xcode 26 (Swift and `actool` for the icon).

    ./make-app.sh

builds `VIctor.app`, signs it with your own certificate if there is one (else ad hoc) and installs it in
`/Applications`. `./make-app.sh --no-install` only builds it into `.build/VIctor.app`. The command-line
binary inside is called `fg60`, the project's working name.

The control window is HTML in `ui/app/` (`themes/v10-glas.html`, `bridge.js`). Open
`ui/app/themes/v10-glas.html?mock` in a browser to work on it without the app.

## Releases (maintainer)

    tools/bump.sh      # next version (YY.M.PATCH) and build number in Info.plist, then commit
    ./release.sh       # Developer ID signature, DMG, notarization → dist/VIctor-<version>.dmg

`./release.sh --local` tests the packaging without notarization.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## Support

VIctor is free. If it makes your games feel better, you can support its development through
[GitHub Sponsors](https://github.com/sponsors/Lidyrius) (the Sponsor button at the top of this page).

## License

Copyright © 2026 Sydney Fesser. VIctor is free software under the GNU General Public License v3.0
([LICENSE](LICENSE)): you may use, study, change and share it, also commercially, as long as what you
distribute stays under the same license with its source code. The name VIctor and the logo are not covered
by the license.

## Trademarks

VIctor is an independent project and is not affiliated with or endorsed by Rockstar Games, Take-Two
Interactive, Sony Interactive Entertainment, Microsoft or Elgato. Grand Theft Auto and GTA are trademarks of
Take-Two Interactive Software. PlayStation, PS5 and PS Remote Play are trademarks of Sony Interactive
Entertainment. Xbox is a trademark of Microsoft. Elgato is a trademark of Corsair. They are named here only to
say what VIctor works with.

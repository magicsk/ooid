<p align="center">
  <img src="docs/images/icon.png" width="128" alt="Ooid app icon">
</p>

<h1 align="center">Ooid</h1>

<p align="center">
  <b>Living wallpapers for your Mac.</b><br>
  37 interactive GPU shaders that react to your cursor. Run them in a window,<br>
  behind your desktop icons as a live wallpaper, or as your screensaver.
</p>

<p align="center">
  <a href="https://github.com/magicsk/ooid/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/magicsk/ooid"></a>
  <img alt="macOS 13 or later" src="https://img.shields.io/badge/macOS-13%2B-blue">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-arm64-lightgray">
  <a href="LICENSE"><img alt="License: GPL-3.0" src="https://img.shields.io/badge/license-GPL--3.0-green"></a>
</p>

<p align="center">
  <a href="https://github.com/magicsk/ooid/releases/latest/download/Ooid.dmg"><b>Download Ooid.dmg</b></a>
  &nbsp;·&nbsp;
  <a href="#install">Homebrew</a>
  &nbsp;·&nbsp;
  <a href="#gallery">See all 37 scenes</a>
</p>

![Ooid showing the Sky lanterns scene, with its title, description and the list of scenes along the bottom](docs/images/hero.webp)

Ooid fills your screen with moving scenes like liquid mercury, ferrofluid, rain on a window
or jellyfish in deep water. They aren't videos. Each scene is a small physics-inspired
program written in Metal and drawn live by your Mac's GPU. Move the mouse and the
scene reacts. Click and something happens: a stone drops into the water, a lantern
lifts off, a supernova goes off.

## Features

- **37 scenes.** They range from glossy materials (mercury, holographic foil, bismuth)
  and physics toys (a ripple tank, reaction–diffusion coral, a pendulum wave) to calm night
  scenes (sky lanterns, snow in a pine forest, the northern lights).
- **A collection for your screensaver.** Out of the box the list shows the 22 calm, dark
  scenes that make the best screensavers. Add or remove any scene in **View → Collection**.
- **Interactive.** In each scene your cursor plays a part: a magnet, a heat source, a breeze, a rake.
- **Window, wallpaper or screensaver.** Watch it in a window or full screen, put it
  behind your desktop icons as a live wallpaper, or let it take over when you step away.
- **Works as your screensaver.** It starts from a hot corner or when you've been idle a
  while, and the idle timer waits while a video or presentation keeps the display awake.
  Want the macOS screensaver back for a while? Switch to it for good, for 1 to 8 hours,
  or on a daily schedule, such as every night from 22:00 to 07:00.
- **Ooid Black included.** A plain black macOS screensaver that uses no GPU, for the
  hours the macOS screensaver runs. Ooid installs it for you.
- **Make it yours.** Seventeen scenes have sliders and color presets, and you can pick your
  own colors too. Ooid remembers your changes and the last scene you picked.
- **Light on the battery.** 30 fps by default, 15 fps while nothing is moving, fully
  paused when the window is hidden, and a resolution setting from Battery saver to native.
- **Menu bar mode.** An optional menu bar icon starts the screensaver, toggles wallpaper
  mode and opens the window. Closing the window then keeps Ooid running without a Dock icon.
- **Open at login.** Ooid starts quietly when you log in, with no window, so the
  screensaver is always ready.
- **Native and signed.** Swift and Metal with no web view. Signed with a Developer ID,
  notarized by Apple, and it updates itself.

## Gallery

<table>
  <tr>
    <td valign="top" width="33%"><img src="docs/images/shaders/01-mercury.webp" alt="Mercury"><br><b>01 · Mercury</b><br><sub>A mirrored metal pool. Your cursor is a gravity well that bends the caustics.</sub></td>
    <td valign="top" width="33%"><img src="docs/images/shaders/02-aurora.webp" alt="Aurora"><br><b>02 · Aurora</b><br><sub>Volumetric aurora smoke, stirred by the warmth of your cursor.</sub></td>
    <td valign="top" width="33%"><img src="docs/images/shaders/03-soap-film.webp" alt="Soap film"><br><b>03 · Soap film</b><br><sub>Thin-film rainbows on a membrane you can pinch.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/04-crystal.webp" alt="Crystal"><br><b>04 · Crystal</b><br><sub>A rotating crystal lattice that splits the light into its spectrum.</sub></td>
    <td valign="top"><img src="docs/images/shaders/05-plasma-silk.webp" alt="Plasma silk"><br><b>05 · Plasma silk</b><br><sub>Woven silk lit by a hovering point of plasma.</sub></td>
    <td valign="top"><img src="docs/images/shaders/06-foil.webp" alt="Foil"><br><b>06 · Foil</b><br><sub>Holographic foil. The rainbow slides across as you move.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/07-ferrofluid.webp" alt="Ferrofluid"><br><b>07 · Ferrofluid</b><br><sub>Iron spikes rise and follow your cursor like a magnet.</sub></td>
    <td valign="top"><img src="docs/images/shaders/08-oil.webp" alt="Oil"><br><b>08 · Oil</b><br><sub>Oil on water, shifting color with every ripple.</sub></td>
    <td valign="top"><img src="docs/images/shaders/09-bismuth.webp" alt="Bismuth"><br><b>09 · Bismuth</b><br><sub>A bismuth crystal growing in iridescent terraces.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/10-lens.webp" alt="Lens"><br><b>10 · Lens</b><br><sub>A black hole that bends the starlight around your cursor.</sub></td>
    <td valign="top"><img src="docs/images/shaders/11-drift.webp" alt="Drift"><br><b>11 · Drift</b><br><sub>Pastel ribbons meandering through a flow field.</sub></td>
    <td valign="top"><img src="docs/images/shaders/12-flow-field.webp" alt="Flow field"><br><b>12 · Flow field</b> ★<br><sub>Copper rods lined up along a slowly turning current.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/13-ripple.webp" alt="Ripple"><br><b>13 · Ripple</b><br><sub>Waves crossing in a ripple tank. Click to drop a stone.</sub></td>
    <td valign="top"><img src="docs/images/shaders/14-contours.webp" alt="Contours"><br><b>14 · Contours</b> ★<br><sub>An eroding landscape drawn as contour lines.</sub></td>
    <td valign="top"><img src="docs/images/shaders/15-marbling.webp" alt="Marbling"><br><b>15 · Marbling</b><br><sub>Suminagashi ink rings blooming on still water.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/16-lava.webp" alt="Lava"><br><b>16 · Lava</b> ★<br><sub>A lava lamp: wax heats, rises, cools and sinks.</sub></td>
    <td valign="top"><img src="docs/images/shaders/17-galaxy.webp" alt="Galaxy"><br><b>17 · Galaxy</b> ★<br><sub>A spiral galaxy you can tilt. Click for a supernova.</sub></td>
    <td valign="top"><img src="docs/images/shaders/18-halftone.webp" alt="Halftone"><br><b>18 · Halftone</b><br><sub>Three rotated dot screens printing a rolling swell.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/19-glass.webp" alt="Glass"><br><b>19 · Glass</b><br><sub>Stained glass with the sun moving behind it.</sub></td>
    <td valign="top"><img src="docs/images/shaders/20-fireflies.webp" alt="Fireflies"><br><b>20 · Fireflies</b> ★<br><sub>Fireflies at dusk that slowly start flashing in sync.</sub></td>
    <td valign="top"><img src="docs/images/shaders/21-phosphor.webp" alt="Phosphor"><br><b>21 · Phosphor</b> ★<br><sub>An oscilloscope tracing a Lissajous knot on glowing phosphor.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/22-turing.webp" alt="Turing"><br><b>22 · Turing</b> ★<br><sub>Reaction–diffusion coral that keeps growing and never settles.</sub></td>
    <td valign="top"><img src="docs/images/shaders/23-rain.webp" alt="Rain"><br><b>23 · Rain</b> ★<br><sub>Raindrops on a misted window, lit by the street outside.</sub></td>
    <td valign="top"><img src="docs/images/shaders/24-jellyfish.webp" alt="Jellyfish"><br><b>24 · Jellyfish</b> ★<br><sub>Glowing jellyfish pulsing through dark water.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/25-lanterns.webp" alt="Lanterns"><br><b>25 · Lanterns</b> ★<br><sub>Sky lanterns rising over a still lake at dusk.</sub></td>
    <td valign="top"><img src="docs/images/shaders/26-moonlit-sea.webp" alt="Moonlit sea"><br><b>26 · Moonlit sea</b> ★<br><sub>A slow swell under a low moon. Click and a fish jumps.</sub></td>
    <td valign="top"><img src="docs/images/shaders/27-zen-garden.webp" alt="Zen garden"><br><b>27 · Zen garden</b> ★<br><sub>Raked gravel, and your cursor is the rake.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/28-snowfall.webp" alt="Snowfall"><br><b>28 · Snowfall</b> ★<br><sub>Snow drifting through a spruce forest at night. Your cursor is the breeze.</sub></td>
    <td valign="top"><img src="docs/images/shaders/29-northern-lights.webp" alt="Northern lights"><br><b>29 · Northern lights</b> ★<br><sub>Aurora curtains folding over a frozen lake. Click for a surge.</sub></td>
    <td valign="top"><img src="docs/images/shaders/30-embers.webp" alt="Embers"><br><b>30 · Embers</b> ★<br><sub>Campfire sparks rising and cooling into the dark. Click to toss on a log.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/31-koi-pond.webp" alt="Koi pond"><br><b>31 · Koi pond</b> ★<br><sub>Koi gliding under lily pads. Click to drop a pellet.</sub></td>
    <td valign="top"><img src="docs/images/shaders/32-star-trails.webp" alt="Star trails"><br><b>32 · Star trails</b> ★<br><sub>A long exposure running live: stars wheel around the pole.</sub></td>
    <td valign="top"><img src="docs/images/shaders/33-incense.webp" alt="Incense smoke"><br><b>33 · Incense smoke</b> ★<br><sub>Ribbons of smoke curling up in the dark. Click to puff a smoke ring.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/34-night-earth.webp" alt="Night Earth"><br><b>34 · Night Earth</b> ★<br><sub>City lights sliding by from low orbit. Click for a storm.</sub></td>
    <td valign="top"><img src="docs/images/shaders/35-pendulums.webp" alt="Pendulum wave"><br><b>35 · Pendulum wave</b> ★<br><sub>Glowing pendulums swinging into waves and snakes, back in line every minute.</sub></td>
    <td valign="top"><img src="docs/images/shaders/36-mountain-mist.webp" alt="Mountain mist"><br><b>36 · Mountain mist</b> ★<br><sub>Ridges and valley fog at blue hour. Click to flush a flock of birds.</sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/images/shaders/37-chladni-plate.webp" alt="Chladni plate"><br><b>37 · Chladni plate</b> ★<br><sub>Sand drawing the nodal lines of a singing plate. Click to bow it.</sub></td>
    <td></td>
    <td></td>
  </tr>
</table>

These are single frames rendered by Ooid itself. They look better in motion. Scenes marked
★ are in the default collection.

## Install

You need an Apple Silicon Mac with macOS 13 Ventura or later.

**Download:** get `Ooid.dmg` from the
[latest release](https://github.com/magicsk/ooid/releases/latest) and drag Ooid into
Applications. It's signed with a Developer ID and notarized by Apple, so it opens like
any other app.

**Homebrew:**

```sh
brew tap magicsk/ooid https://github.com/magicsk/ooid
brew install --cask magicsk/ooid/ooid
```

**Updates:** Ooid checks for new versions itself (via [Sparkle](https://sparkle-project.org)).
To check right away, choose **Check for Updates…** in the Ooid menu. Homebrew installs
leave updates to the app, so `brew upgrade` won't change it.

## Using Ooid

### Browse the scenes

Ooid opens in a window. Click a name in the list along the bottom, or press <kbd>←</kbd>
<kbd>→</kbd> or <kbd>Space</kbd> to step through them. Move the mouse to play with the
scene, and click to disturb it. <kbd>F</kbd> toggles full screen.

The list is your **collection**. It starts with the 22 calm, dark scenes that make the
best screensavers (★ in the [gallery](#gallery)). To add or remove a scene, choose it in
**View → Collection**. **All Scenes** puts every scene in the list, and **Default
Collection** goes back to the starting set. The arrow keys, <kbd>Space</kbd> and the
number keys only step through the scenes in your collection.

### Live wallpaper

Press <kbd>W</kbd> or click **Wallpaper**. Ooid moves behind your app windows and
desktop icons, so the scene becomes your desktop. Clicks on empty desktop still reach
the scene; clicks on icons go to Finder as usual. Press <kbd>W</kbd> or <kbd>Esc</kbd>
while Ooid is focused, or use the menu bar icon, to bring the window back.

### Screensaver

Press <kbd>S</kbd> or click **Screensaver** to start it now. Ooid fills the screen, hides
the cursor and plays the scene by itself, with an invisible cursor that drifts and
clicks now and then. Any key, click or mouse movement ends it.

To have it start on its own, open **Settings** (<kbd>⌘</kbd> <kbd>,</kbd>) and pick how
long **Start when idle** waits, from 1 to 30 minutes. The idle timer waits while a video
or a presentation is keeping your display awake. You can also set a **Hot corner** that
starts it right away.

**Ooid or the macOS screensaver?** The **Screensaver** submenu, in the View menu and
in the menu bar icon, chooses which one the idle timer and hot corner start: **Ooid**,
**macOS**, or **On a Schedule**. Settings has the same choice. You can also swap to the
other one for 1, 2, 4 or 8 hours, and it switches back by itself. While a schedule or a
swap is in charge, the top of the submenu says which one would start now, and until when.

macOS has its own **Start Screen Saver when inactive** timer in **System Settings → Lock
Screen**, and it starts the macOS screensaver by itself, whichever one Ooid would pick.
Ooid's screensaver doesn't lock your Mac. The macOS one asks for your password according
to **Require password after screen saver begins or display is turned off**, on the same
page. To see Ooid's first and have the macOS one take over later, set the macOS timer
longer than Ooid's **Start when idle** delay.

**On a Schedule**, the idle timer and hot corner start the macOS screensaver between two
times each day, 22:00 to 07:00 to begin with, and Ooid's the rest of the day. To change
the times, choose **Edit Schedule…** in the Screensaver submenu, or set **Switch to macOS
at** and **Switch back to Ooid at** in Settings. If Ooid's screensaver is on when the
macOS time starts, it hands over to the macOS one.

### Ooid Black

Ooid comes with **Ooid Black**, a macOS screensaver that shows a black screen and does
nothing else, so it uses no GPU. Pair it with the schedule to keep the screen dark
overnight. In Settings, click **Install…** next to Ooid Black. Ooid adds it to your screen
savers and opens System Settings, where you pick Ooid Black (under Other) in
**Wallpaper → Screen Saver…** (on macOS 15 and earlier, in **Screen Saver**). Because
it's a real macOS screensaver, "Require password after screen saver begins or display is
turned off" works as usual.

### Tune a scene

Click **Tune** to open the options panel.

![The Tune panel open on the Lava scene, with Flow, Wax, Blob size and Glow sliders, a color preset menu and three color wells](docs/images/tune.webp)

- **Sliders.** Flow field, Lava, Rain, Jellyfish, Lanterns, Moonlit sea, Zen garden and
  the ten scenes from Snowfall on each have four. Lava, for example, has Flow, Wax, Blob
  size and Glow.
- **Colors.** The same 17 scenes come with color presets, plus three color wells
  for making your own palette.
- **Mouse effects** turns cursor interaction on or off for every scene.

Your changes are saved per scene and kept across launches.

### Settings

Open it with <kbd>⌘</kbd> <kbd>,</kbd>, from the Ooid menu or the menu bar icon, or with
the **Settings…** link at the bottom of the Tune panel.

<img src="docs/images/settings.webp" width="500" alt="The Settings window in four groups: Screensaver (start when idle, hot corner), Ooid or macOS (the screensaver choice, the two schedule times, Install Ooid Black), Rendering (frame rate, resolution, 15 fps when idle) and General (open at login, show in menu bar)">

- **Screensaver:** **Start when idle** (Never, or after 1, 2, 5, 10, 15, 20 or 30 minutes) and
  **Hot corner**.
- **Ooid or macOS:** which screensaver to use (Ooid, macOS or On a Schedule), the times
  the schedule switches at, and **Install…** for [Ooid Black](#ooid-black).
- **Rendering:**
  - **Frame rate:** 30 (the default), 60 or 120 fps.
  - **Resolution:** Battery saver, Balanced, High (the default) or Display (native).
    Higher looks sharper and uses more GPU. <kbd>-</kbd> and <kbd>=</kbd> step through
    them while Ooid is in front.
  - **Reduce to 15 fps when idle:** saves GPU while you're not interacting. Turn it off
    for perfectly steady motion.
- **General:**
  - **Open at login:** Ooid starts with no window when you log in, ready to run the
    screensaver. Open it from the menu bar icon, or from the Dock without one.
  - **Show in menu bar:** adds the menu bar icon. Closing the window then hides Ooid
    from the Dock instead of quitting.

## Keyboard and mouse

| Input | What it does |
|---|---|
| Move the mouse | Plays with the scene. Each one reacts differently: a gravity well, a magnet, heat, a breeze, a black hole… |
| Click | Disturbs it: a shockwave, a stone, a lantern, a supernova… |
| <kbd>1</kbd>…<kbd>9</kbd>, <kbd>0</kbd> | Jump to scene 1–10 of your collection |
| <kbd>←</kbd> <kbd>→</kbd>, <kbd>Space</kbd> | Previous / next scene in your collection |
| <kbd>W</kbd> | Wallpaper mode on or off |
| <kbd>S</kbd> | Start the screensaver |
| <kbd>-</kbd> <kbd>=</kbd> | Lower / raise the resolution |
| <kbd>F</kbd> | Full screen |
| <kbd>Esc</kbd> | Leave wallpaper mode |
| <kbd>⌘</kbd> <kbd>,</kbd> | Settings |
| <kbd>Q</kbd> | Quit |

## Under the hood

Ooid began as a WebGL prototype called Shader Wallpapers, which pushed every frame
through a browser. Talking to the GPU directly through Metal makes the same pictures
much cheaper to draw:

- **No driver overhead.** Metal's command encoder goes straight to the GPU scheduler,
  with no GL state machine and no context switching.
- **Unified memory on Apple Silicon.** Uniforms are visible to both CPU and GPU
  without copies (`.storageModeShared`).
- **Compile once.** Pipeline states are built at launch, and later launches load them
  from the on-disk Metal shader cache.
- **Precise frame pacing.** `MTKView` follows the display link and pauses by itself
  when the window is hidden or minimized.

<details>
<summary>GPU-efficiency choices compared with the web prototype</summary>

| Concern                | Web prototype                | Metal port |
|------------------------|------------------------------|------------|
| Vertices per frame     | 4 (triangle strip quad)      | **3** (fullscreen triangle, no vertex buffer) |
| Pipeline compile       | every shader at load         | same, but cached in Metal shader cache after first run |
| Uniform upload         | `gl.uniformNf` per draw      | `set*Bytes` copy into the command buffer — no ring, no fences |
| CPU→GPU sync           | implicit in WebGL            | none needed: the 3-deep drawable pool paces the CPU |
| MSAA / depth / stencil | `antialias: false`           | `sampleCount=1`, `depthStencilPixelFormat=.invalid` |
| Load action            | default = load               | `.dontCare` (every shader writes every pixel) |
| Blending               | implicit                     | explicitly disabled |
| Precision              | `highp`                      | `-ffast-math` enabled via `MTLCompileOptions.fastMathEnabled` |
| Occlusion              | browser keeps rendering      | paused on `didChangeOcclusionState` + `didMiniaturize` |
| Vsync                  | driver-controlled            | `CAMetalLayer.displaySyncEnabled = true` |
| Framebuffer copy       | intermediate surface         | `framebufferOnly = true`, tile memory only |
| Swapchain depth        | varies                       | `maximumDrawableCount = 3` (lockstep with the uniform ring) |

</details>

## Build from source

You need Swift 5.9 or later (Xcode 15+) on an Apple Silicon Mac.

```sh
swift run -c release
```

The first launch compiles the shaders (about 100 ms). Later launches hit the Metal
shader cache and start instantly.

**Benchmark:** `swift run -c release Ooid --bench [--png DIR]` renders every shader
offscreen and prints its GPU ms per frame against the 120 fps budget, and with `--png`
saves a frame of each (that's how the gallery above was made).

- `--quality Q` mirrors the Resolution setting (1 = Battery saver, 4 = High, 10 = Display).
- `--paced FPS` measures real-time GPU busy % and CPU % instead.
- `--only NAME` limits the run to matching shaders.

<details>
<summary>Project layout</summary>

```
Ooid/
├── Package.swift
├── Casks/ooid.rb                 # Homebrew cask
├── Scripts/build-dmg.sh          # Builds the .app and DMG
├── docs/images/                  # README screenshots
├── Sources/Ooid/
│   ├── main.swift                # NSApp bootstrap, window, menu, updater
│   ├── AppResources.swift        # Resource lookup that avoids Bundle.module
│   ├── SettingsWindow.swift      # Settings window
│   ├── SaverSchedule.swift       # the daily macOS-screensaver window
│   ├── Renderer.swift            # MTKViewDelegate, pipeline cache, uniform ring
│   ├── MetalContentView.swift    # Custom MTKView: input + occlusion pause
│   ├── OverlayView.swift         # AppKit overlay (brand / stage / nav)
│   ├── ShaderCatalog.swift       # per-shader metadata: title, copy, params, render scale
│   ├── Bench.swift               # `--bench`: offscreen GPU timing through the real Renderer
│   └── Shaders.metal             # All shaders (and their pre-passes) in Metal Shading Language
└── Sources/OoidBlack/
    └── OoidBlackView.swift       # Ooid Black, the bundled black macOS screensaver
```

All shaders share one file so helper functions and the noise toolkit are compiled
once. Each shader prefixes its private helpers (`s1_*`, `s2_*`, …) to avoid collisions.

</details>

## Releasing

Push a version tag. The [release workflow](.github/workflows/release.yml) builds the
DMG, signs it with the Developer ID, notarizes it, signs the update, and publishes the
GitHub release that Sparkle and Homebrew read.

```sh
git tag v1.2.3 && git push origin v1.2.3
```

Tags must be numeric (`v1.2.3`) and always increase, because Sparkle compares them to
decide what counts as an update.

The workflow needs these repository secrets: `DEVELOPER_ID_P12` (base64),
`DEVELOPER_ID_P12_PASSWORD`, `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD`
(app-specific) and `SPARKLE_ED_KEY`. `SPARKLE_ED_KEY` is the private key from
`generate_keys -x` (in `.build/artifacts/sparkle/Sparkle/bin/` after a build). Back it
up: without it you can't ship updates to existing installs.

## License

[GPL-3.0](LICENSE). Sparkle is bundled under [its own license](https://github.com/sparkle-project/Sparkle/blob/2.x/LICENSE).

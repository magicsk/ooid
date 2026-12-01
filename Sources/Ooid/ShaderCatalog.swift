import Foundation
import simd

struct ShaderOption {
    let name: String
    let defaultValue: Float    // 0..1
    let units: String?         // optional suffix for the slider readout
}

// 3-stop color palette, fed to the `col0..2` uniforms. What each stop means
// is up to the shader; its entry names them in `colorLabels`.
struct ColorPreset {
    let name: String
    let shadow: SIMD4<Float>
    let mid:    SIMD4<Float>
    let hot:    SIMD4<Float>
}

struct ShaderEntry {
    let fragmentFunction: String
    let shortLabel: String
    let num: String
    let sub: String
    let title: String         // plain-text title
    let emWord: String        // word rendered as "em" (italicised) in the overlay
    let desc: String
    let params: [(String, String)]
    let options: [ShaderOption]   // 0..4 options; maps to uniform opt.xyzw
    // Pixels per point at the Battery saver resolution (capped at native; the
    // layer bilinear-upscales the rest). Tuned so each shader stays under
    // ~0.24 ms of M1 Max GPU per frame on a 16" MBP there — below that the GPU
    // idles between frames and reads ~0% busy, just above it jumps to 11–15%.
    // The Resolution setting multiplies it (SettingsController.resolutionOptions),
    // so shaders must size features in screen units, never in pixels.
    // Re-tune with `swift run -c release Ooid --bench [--quality Q]`.
    let renderScale: CGFloat
    // Non-empty = the options panel shows a color section; the first preset is
    // the default palette. `colorLabels` names the three wells.
    let colorPresets: [ColorPreset]
    let colorLabels: [String]

    init(fragmentFunction: String, shortLabel: String, num: String, sub: String,
         title: String, emWord: String, desc: String, params: [(String, String)],
         options: [ShaderOption] = [], renderScale: CGFloat = 1,
         colorPresets: [ColorPreset] = [], colorLabels: [String] = ["SHADOW", "MID", "HOT"]) {
        self.fragmentFunction = fragmentFunction
        self.shortLabel = shortLabel
        self.num = num
        self.sub = sub
        self.title = title
        self.emWord = emWord
        self.desc = desc
        self.params = params
        self.options = options
        self.renderScale = renderScale
        self.colorPresets = colorPresets
        self.colorLabels = colorLabels
    }
}

enum ShaderCatalog {
    static let entries: [ShaderEntry] = [
        ShaderEntry(
            fragmentFunction: "fs1_mercury",
            shortLabel: "Mercury",
            num: "SURFACE 01",
            sub: "Refractive metal surface",
            title: "Liquid mercury caustics",
            emWord: "caustics",
            desc: "A mirrored metal pool. The cursor becomes a gravity well, bending the surface and refracting caustics onto the depth below.",
            params: [("material", "Hg-alloy"), ("light", "HDRI · cold"), ("ior", "1.89")],
            renderScale: 0.68
        ),
        ShaderEntry(
            fragmentFunction: "fs2_aurora",
            shortLabel: "Aurora",
            num: "SURFACE 02",
            sub: "Raymarched volumetric gas",
            title: "Volumetric aurora smoke",
            emWord: "smoke",
            desc: "Charged particles drift through a magnetic field. Your cursor is a warm thermal — convection stirs the plume and pulls color along the field lines.",
            params: [("material", "ionised gas"), ("light", "emissive"), ("density", "0.42")],
            renderScale: 0.2
        ),
        ShaderEntry(
            fragmentFunction: "fs3_soap",
            shortLabel: "Soap film",
            num: "SURFACE 03",
            sub: "Thin-film interference",
            title: "Iridescent soap film",
            emWord: "soap film",
            desc: "A nanometer-thin membrane stretched across the screen. The cursor pinches it — thickness shifts, and so does the wavelength of constructive interference.",
            params: [("material", "thin film"), ("light", "broadband"), ("thickness", "120–540nm")]
        ),
        ShaderEntry(
            fragmentFunction: "fs4_crystal",
            shortLabel: "Crystal",
            num: "SURFACE 04",
            sub: "Prismatic light splitting",
            title: "Diffraction crystal",
            emWord: "crystal",
            desc: "A rotating lattice of transparent crystals. The cursor is the sun — it splits into its spectrum as it refracts through each facet.",
            params: [("material", "quartz lattice"), ("light", "collimated"), ("dispersion", "0.14")],
            renderScale: 0.6
        ),
        ShaderEntry(
            fragmentFunction: "fs5_silk",
            shortLabel: "Plasma silk",
            num: "SURFACE 05",
            sub: "Anisotropic fiber scattering",
            title: "Plasma silk",
            emWord: "silk",
            desc: "Woven silk threads with anisotropic highlights, lit by a hovering point of plasma. Strands catch light perpendicular to their weave.",
            params: [("material", "spider silk"), ("light", "plasma arc"), ("fibers", "2400/mm")],
            renderScale: 0.96
        ),
        ShaderEntry(
            fragmentFunction: "fs6_foil",
            shortLabel: "Foil",
            num: "SURFACE 06",
            sub: "Surface-relief diffraction grating",
            title: "Holographic foil",
            emWord: "foil",
            desc: "An embossed holographic foil. Microscopic grooves split white light by angle — tilt your cursor and the entire rainbow spectrum slides across the surface.",
            params: [("material", "Mylar foil"), ("light", "halogen"), ("pitch", "1200 lines/mm")],
            renderScale: 0.8
        ),
        ShaderEntry(
            fragmentFunction: "fs7_ferro",
            shortLabel: "Ferrofluid",
            num: "SURFACE 07",
            sub: "Magnetic fluid instability",
            title: "Ferrofluid spikes",
            emWord: "spikes",
            desc: "A pool of magnetised nanoparticle oil. The cursor is a rare-earth magnet — the Rosensweig instability erupts into a crown of iron spikes that track it.",
            params: [("material", "Fe₃O₄ oil"), ("light", "raking"), ("flux", "0.8 T")],
            renderScale: 0.62
        ),
        ShaderEntry(
            fragmentFunction: "fs8_oil",
            shortLabel: "Oil",
            num: "SURFACE 08",
            sub: "Iridescent floating film",
            title: "Oil on water",
            emWord: "water",
            desc: "A thin film of petroleum floating on still water, lit from below. Your cursor disturbs the surface — ripples change the film thickness, cycling the spectrum.",
            params: [("material", "hydrocarbon"), ("light", "underlit"), ("film", "80–400nm")],
            renderScale: 0.75
        ),
        ShaderEntry(
            fragmentFunction: "fs9_bismuth",
            shortLabel: "Bismuth",
            num: "SURFACE 09",
            sub: "Stepped crystal oxidation",
            title: "Bismuth hopper",
            emWord: "hopper",
            desc: "A bismuth hopper crystal growing in real time. Its terraced staircases catch iridescent oxide color. The cursor is heat — it dissolves and reforms structure.",
            params: [("material", "Bi₂O₃ skin"), ("light", "warm ambient"), ("steps", "8 tiers")],
            renderScale: 0.55
        ),
        ShaderEntry(
            fragmentFunction: "fs10_lens",
            shortLabel: "Lens",
            num: "SURFACE 10",
            sub: "Schwarzschild light bending",
            title: "Gravitational lens",
            emWord: "lens",
            desc: "A cursor-sized black hole warps the stars behind it. Light rays bend by GM/rc², forming a photon ring and an accretion disk of relativistic plasma.",
            params: [("material", "spacetime"), ("light", "starfield"), ("rs", "0.15")],
            renderScale: 0.85
        ),
        ShaderEntry(
            fragmentFunction: "fs11_drift",
            shortLabel: "Drift",
            num: "SURFACE 11",
            sub: "Flow-field color drift",
            title: "Color drift",
            emWord: "drift",
            desc: "Seven layers of pastel ribbons meander through a noise-warped flow field. Your cursor bends the current — the ribbons curl toward it before drifting past and recomposing.",
            params: [("material", "flow field"), ("light", "pastel emissive"), ("layers", "7")],
            renderScale: 0.4
        ),
        ShaderEntry(
            fragmentFunction: "fs12_flowfield",
            shortLabel: "Flow field",
            num: "SURFACE 12",
            sub: "Oriented copper stipple field",
            title: "Copper flow field",
            emWord: "flow",
            desc: "A dense grid of copper rods aligned to a slowly-evolving curl field. Vortex eyes open where the density mask dips to zero. Your cursor bends nearby streaks toward it and packs them tighter.",
            params: [("material", "copper stipple"), ("light", "additive"), ("density", "36/u²")],
            options: [
                ShaderOption(name: "Darkness",   defaultValue: 0.40, units: nil),
                ShaderOption(name: "Rod length", defaultValue: 1.00, units: nil),
                ShaderOption(name: "Swirl",      defaultValue: 1.00, units: nil),
                ShaderOption(name: "Wind speed", defaultValue: 0.70, units: nil),
            ],
            renderScale: 1.7,   // instanced rods are cheap; thin rods want the pixels
            colorPresets: flowFieldPresets
        ),
        ShaderEntry(
            fragmentFunction: "fs13_ripple",
            shortLabel: "Ripple",
            num: "SURFACE 13",
            sub: "Shadowgraph wave interference",
            title: "Ripple tank interference",
            emWord: "interference",
            desc: "Three dippers beat on a shallow tank and their wavefronts cross into nodal lines. The cursor is a fourth source — sweep it to bend the fringes. Click to drop a stone.",
            params: [("medium", "water, 4 mm"), ("light", "overhead point"), ("λ", "22 mm")]
        ),
        ShaderEntry(
            fragmentFunction: "fs14_contour",
            shortLabel: "Contours",
            num: "SURFACE 14",
            sub: "Isoline terrain survey",
            title: "Topographic contours",
            emWord: "contours",
            desc: "A slowly eroding landscape surveyed in isolines, every fifth one an index contour, soundings below sea level. Your cursor is tectonic uplift — a summit rises and the lines bunch. Click for a meteor crater.",
            params: [("interval", "50 m"), ("index", "every 5th"), ("datum", "sea level")],
            renderScale: 1.2
        ),
        ShaderEntry(
            fragmentFunction: "fs15_marble",
            shortLabel: "Marbling",
            num: "SURFACE 15",
            sub: "Suminagashi floating ink",
            title: "Suminagashi marbling",
            emWord: "marbling",
            desc: "Drops of ink and clear water bloom on still water in bursts, each one shouldering every older ring aside. Your cursor is a fan across the surface; click to let a drop fall.",
            params: [("ink", "sumi · bengara"), ("medium", "still water"), ("drops", "90 live")],
            renderScale: 0.8
        ),
        ShaderEntry(
            fragmentFunction: "fs16_lava",
            shortLabel: "Lava",
            num: "SURFACE 16",
            sub: "Paraffin convection",
            title: "Lava lamp wax",
            emWord: "wax",
            desc: "Blobs of paraffin heat at the base, rise, cool and sink through a tinted solvent, merging and splitting as they pass. The cursor is a heating coil — wax swells toward it. Click to calve a bubble.",
            params: [("material", "paraffin"), ("light", "bulb, below"), ("blobs", "4–14")],
            options: [
                ShaderOption(name: "Flow",      defaultValue: 0.40, units: nil),
                ShaderOption(name: "Wax",       defaultValue: 0.50, units: nil),
                ShaderOption(name: "Blob size", defaultValue: 0.45, units: nil),
                ShaderOption(name: "Glow",      defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.5,   // smooth field, analytic edge AA: upscales cleanly
            colorPresets: lavaPresets,
            colorLabels: ["SOLVENT", "WAX", "GLOW"]
        ),
        ShaderEntry(
            fragmentFunction: "fs17_galaxy",
            shortLabel: "Galaxy",
            num: "SURFACE 17",
            sub: "Grand-design spiral",
            title: "Spiral galaxy",
            emWord: "galaxy",
            desc: "A two-armed density wave turning through a disk of old stars, dust lanes trailing each arm and pink nurseries flaring along them. Your cursor tilts the disk; click for a supernova.",
            params: [("type", "SAc"), ("arms", "m = 2"), ("pitch", "13°")]
        ),
        ShaderEntry(
            fragmentFunction: "fs18_halftone",
            shortLabel: "Halftone",
            num: "SURFACE 18",
            sub: "Three-screen dot modulation",
            title: "Halftone tide",
            emWord: "tide",
            desc: "Three rotated dot screens — red, green, blue — sample a rolling swell, each dot sized by the wave beneath it, mixing to white where they overlap. The cursor is a loupe; click to send a ripple through.",
            params: [("screens", "15° 45° 75°"), ("ruling", "24 lpi"), ("mix", "additive")],
            renderScale: 1.1
        ),
        ShaderEntry(
            fragmentFunction: "fs19_glass",
            shortLabel: "Glass",
            num: "SURFACE 19",
            sub: "Leaded Voronoi glazing",
            title: "Stained glass",
            emWord: "glass",
            desc: "Jewel-toned panes cut from a slowly drifting Voronoi diagram and leaded along every seam. Your cursor is the sun behind the window; click and a pulse of light runs pane to pane.",
            params: [("panes", "Voronoi"), ("came", "lead, 6 mm"), ("light", "transmitted")],
            renderScale: 0.8
        ),
        ShaderEntry(
            fragmentFunction: "fs20_fireflies",
            shortLabel: "Fireflies",
            num: "SURFACE 20",
            sub: "Synchronous bioluminescence",
            title: "Synchronous fireflies",
            emWord: "fireflies",
            desc: "Fireflies drift over a meadow at dusk, flashing in trains that slowly fall into step across the whole swarm. They gather toward your cursor; click and they all answer at once.",
            params: [("species", "P. carolinus"), ("swarm", "480"), ("flash", "5 × 0.4 s")]
        ),
        ShaderEntry(
            fragmentFunction: "fs21_phosphor",
            shortLabel: "Phosphor",
            num: "SURFACE 21",
            sub: "Persistence oscilloscope",
            title: "Phosphor Lissajous",
            emWord: "Lissajous",
            desc: "A three-axis Lissajous knot traced by an electron beam on long-persistence phosphor; where the beam slows it burns brightest. Cursor X sets the frequency ratio, Y the phase. Click to spike the beam.",
            params: [("phosphor", "P31"), ("beam", "1024 seg"), ("decay", "120 ms")]
        ),
        ShaderEntry(
            fragmentFunction: "fs22_turing",
            shortLabel: "Turing",
            num: "SURFACE 22",
            sub: "Gray–Scott reaction–diffusion",
            title: "Turing coral",
            emWord: "coral",
            desc: "Two chemicals feed, react and diffuse on a live grid, and spots, worms and coral grow out of nothing. Feed and kill rates drift, so the reef never settles. Your moving cursor drips catalyst; click to seed a ring.",
            params: [("model", "Gray–Scott"), ("feed", "0.055"), ("kill", "0.062")]
        ),
        ShaderEntry(
            fragmentFunction: "fs23_rain",
            shortLabel: "Rain",
            num: "SURFACE 23",
            sub: "Refracting droplets on misted glass",
            title: "Rain on glass",
            emWord: "Rain",
            desc: "Drops cling to a misted pane, creep, then let go and run, each one a tiny lens holding the street lights upside down. Your cursor is a warm palm that clears the mist around it; click to land a fresh drop.",
            params: [("pane", "float glass, 4 mm"), ("outside", "sodium · f/1.4"), ("rain", "0.6 mm/h")],
            options: [
                ShaderOption(name: "Rain",      defaultValue: 0.50, units: nil),
                ShaderOption(name: "Drop size", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Mist",      defaultValue: 0.50, units: nil),
                ShaderOption(name: "Lights",    defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.5,   // defocused lights; drops are sized on screen, only their edges in pixels
            colorPresets: [
                ColorPreset(name: "Sodium",
                            shadow: SIMD4<Float>(0.24, 0.46, 1.00, 1),
                            mid:    SIMD4<Float>(1.00, 0.56, 0.20, 1),
                            hot:    SIMD4<Float>(1.00, 0.17, 0.13, 1)),
                ColorPreset(name: "Neon",
                            shadow: SIMD4<Float>(0.46, 0.24, 1.00, 1),
                            mid:    SIMD4<Float>(1.00, 0.24, 0.66, 1),
                            hot:    SIMD4<Float>(0.10, 0.84, 1.00, 1)),
                ColorPreset(name: "Harbor",
                            shadow: SIMD4<Float>(0.08, 0.52, 0.60, 1),
                            mid:    SIMD4<Float>(1.00, 0.84, 0.56, 1),
                            hot:    SIMD4<Float>(0.16, 0.92, 0.56, 1)),
                ColorPreset(name: "Ember",
                            shadow: SIMD4<Float>(0.56, 0.22, 0.34, 1),
                            mid:    SIMD4<Float>(1.00, 0.42, 0.12, 1),
                            hot:    SIMD4<Float>(1.00, 0.76, 0.30, 1)),
                ColorPreset(name: "Moonlight",
                            shadow: SIMD4<Float>(0.34, 0.44, 0.62, 1),
                            mid:    SIMD4<Float>(0.80, 0.88, 1.00, 1),
                            hot:    SIMD4<Float>(0.44, 0.60, 1.00, 1)),
                ColorPreset(name: "Mono",
                            shadow: SIMD4<Float>(0.40, 0.40, 0.42, 1),
                            mid:    SIMD4<Float>(0.92, 0.90, 0.86, 1),
                            hot:    SIMD4<Float>(0.60, 0.60, 0.60, 1)),
            ],
            colorLabels: ["DUSK", "LAMPS", "ACCENT"]
        ),
        ShaderEntry(
            fragmentFunction: "fs24_jelly",
            shortLabel: "Jellyfish",
            num: "SURFACE 24",
            sub: "Deep-water bioluminescence",
            title: "Bioluminescent jellyfish",
            emWord: "jellyfish",
            desc: "A small bloom of jellies pulses through dark water, bells squeezing and tentacles trailing, marine snow sinking past. Your cursor is a gentle current that eases them aside; click and a flash ripples from jelly to jelly.",
            params: [("species", "A. victoria"), ("depth", "−180 m"), ("bloom", "1–8")],
            options: [
                ShaderOption(name: "Bloom", defaultValue: 0.7143, units: nil),
                ShaderOption(name: "Tempo", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Glow",  defaultValue: 0.50, units: nil),
                ShaderOption(name: "Snow",  defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.6,   // additive glows on dark water; tentacles and snow keep their size on screen
            colorPresets: [
                ColorPreset(name: "Abyss",
                            shadow: SIMD4<Float>(0.12, 0.52, 1.00, 1),
                            mid:    SIMD4<Float>(0.14, 0.62, 1.00, 1),
                            hot:    SIMD4<Float>(1.00, 0.50, 0.62, 1)),
                ColorPreset(name: "Lagoon",
                            shadow: SIMD4<Float>(0.04, 0.70, 0.56, 1),
                            mid:    SIMD4<Float>(0.36, 1.00, 0.76, 1),
                            hot:    SIMD4<Float>(1.00, 0.86, 0.42, 1)),
                ColorPreset(name: "Sea nettle",
                            shadow: SIMD4<Float>(0.08, 0.34, 0.90, 1),
                            mid:    SIMD4<Float>(1.00, 0.56, 0.18, 1),
                            hot:    SIMD4<Float>(1.00, 0.30, 0.24, 1)),
                ColorPreset(name: "Ultraviolet",
                            shadow: SIMD4<Float>(0.30, 0.14, 0.90, 1),
                            mid:    SIMD4<Float>(0.76, 0.36, 1.00, 1),
                            hot:    SIMD4<Float>(0.36, 1.00, 0.90, 1)),
                ColorPreset(name: "Crimson",
                            shadow: SIMD4<Float>(0.52, 0.06, 0.14, 1),
                            mid:    SIMD4<Float>(1.00, 0.30, 0.34, 1),
                            hot:    SIMD4<Float>(1.00, 0.80, 0.56, 1)),
                ColorPreset(name: "Ghost",
                            shadow: SIMD4<Float>(0.26, 0.32, 0.42, 1),
                            mid:    SIMD4<Float>(0.82, 0.90, 1.00, 1),
                            hot:    SIMD4<Float>(0.76, 0.80, 1.00, 1)),
            ],
            colorLabels: ["WATER", "BELL", "HEART"]
        ),
        ShaderEntry(
            fragmentFunction: "fs25_lanterns",
            shortLabel: "Lanterns",
            num: "SURFACE 25",
            sub: "Paper lanterns over still water",
            title: "Sky lanterns",
            emWord: "lanterns",
            desc: "Paper lanterns lift off a far shore and climb into the dusk, each flame doubled in the still water below. Your cursor is a breeze that leans them and ruffles the reflection; click to release one of your own.",
            params: [("paper", "rice, oiled"), ("fuel", "wax, 12 min"), ("ascent", "0.4 m/s")],
            options: [
                ShaderOption(name: "Lanterns", defaultValue: 1.00, units: nil),
                ShaderOption(name: "Rise",     defaultValue: 0.50, units: nil),
                ShaderOption(name: "Ripple",   defaultValue: 0.50, units: nil),
                ShaderOption(name: "Glow",     defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.55,   // soft glows; stars and shore lamps keep their size on screen
            colorPresets: [
                ColorPreset(name: "Dusk",
                            shadow: SIMD4<Float>(0.32, 0.34, 1.00, 1),
                            mid:    SIMD4<Float>(1.00, 0.45, 0.16, 1),
                            hot:    SIMD4<Float>(1.00, 0.54, 0.13, 1)),
                ColorPreset(name: "Sakura",
                            shadow: SIMD4<Float>(0.46, 0.30, 0.86, 1),
                            mid:    SIMD4<Float>(1.00, 0.52, 0.72, 1),
                            hot:    SIMD4<Float>(1.00, 0.58, 0.70, 1)),
                ColorPreset(name: "Jade",
                            shadow: SIMD4<Float>(0.08, 0.44, 0.58, 1),
                            mid:    SIMD4<Float>(0.40, 0.94, 0.62, 1),
                            hot:    SIMD4<Float>(0.56, 1.00, 0.52, 1)),
                ColorPreset(name: "Ember",
                            shadow: SIMD4<Float>(0.52, 0.16, 0.30, 1),
                            mid:    SIMD4<Float>(1.00, 0.30, 0.10, 1),
                            hot:    SIMD4<Float>(1.00, 0.34, 0.08, 1)),
                ColorPreset(name: "Midnight",
                            shadow: SIMD4<Float>(0.14, 0.24, 0.90, 1),
                            mid:    SIMD4<Float>(0.24, 0.44, 1.00, 1),
                            hot:    SIMD4<Float>(1.00, 0.86, 0.56, 1)),
                ColorPreset(name: "Frost",
                            shadow: SIMD4<Float>(0.30, 0.46, 0.90, 1),
                            mid:    SIMD4<Float>(0.66, 0.86, 1.00, 1),
                            hot:    SIMD4<Float>(0.76, 0.90, 1.00, 1)),
            ],
            colorLabels: ["SKY", "HORIZON", "PAPER"]
        ),
        ShaderEntry(
            fragmentFunction: "fs26_sea",
            shortLabel: "Moonlit sea",
            num: "SURFACE 26",
            sub: "Night swell, specular glitter",
            title: "Moonlit sea",
            emWord: "sea",
            desc: "A slow swell rolls in under a low moon and a sky of faint stars, and a path of glitter runs across the water to your feet. The cursor carries the moon along the horizon; click and a fish jumps, leaving rings to spread and settle.",
            params: [("swell", "0.2 Hz"), ("moon", "waxing, 2°"), ("wind", "Beaufort 1")],
            options: [
                ShaderOption(name: "Swell",     defaultValue: 0.50, units: nil),
                ShaderOption(name: "Moon size", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Clouds",    defaultValue: 0.50, units: nil),
                ShaderOption(name: "Stars",     defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.5,   // soft sky and water; glitter holds up
            colorPresets: [
                ColorPreset(name: "Moonlight",
                            shadow: SIMD4<Float>(0.46, 0.67, 1.00, 1),
                            mid:    SIMD4<Float>(1.00, 0.96, 0.88, 1),
                            hot:    SIMD4<Float>(0.67, 0.79, 1.00, 1)),
                ColorPreset(name: "Dusk",
                            shadow: SIMD4<Float>(1.00, 0.60, 0.82, 1),
                            mid:    SIMD4<Float>(1.00, 0.84, 0.66, 1),
                            hot:    SIMD4<Float>(1.00, 0.62, 0.52, 1)),
                ColorPreset(name: "Harvest moon",
                            shadow: SIMD4<Float>(0.52, 0.52, 0.80, 1),
                            mid:    SIMD4<Float>(1.00, 0.72, 0.36, 1),
                            hot:    SIMD4<Float>(0.96, 0.66, 0.42, 1)),
                ColorPreset(name: "Aurora",
                            shadow: SIMD4<Float>(0.30, 0.88, 0.78, 1),
                            mid:    SIMD4<Float>(0.86, 1.00, 0.92, 1),
                            hot:    SIMD4<Float>(0.40, 1.00, 0.68, 1)),
                ColorPreset(name: "Ink",
                            shadow: SIMD4<Float>(0.30, 0.30, 0.34, 1),
                            mid:    SIMD4<Float>(0.96, 0.96, 0.96, 1),
                            hot:    SIMD4<Float>(0.70, 0.70, 0.74, 1)),
            ],
            colorLabels: ["NIGHT", "MOON", "HALO"]
        ),
        ShaderEntry(
            fragmentFunction: "fs27_zen",
            shortLabel: "Zen garden",
            num: "SURFACE 27",
            sub: "Karesansui raked sand",
            title: "Zen garden",
            emWord: "garden",
            desc: "Raked gravel in low late-afternoon sun: furrows ring three stones and run straight across the rest. Your cursor is a rake, combing grooves that slowly heal back into the pattern; click to set down a pebble and watch it get its own rings.",
            params: [("gravel", "shirakawa-suna"), ("tines", "5 × 6 cm"), ("sun", "17° · west")],
            options: [
                ShaderOption(name: "Relief",     defaultValue: 0.50, units: nil),
                ShaderOption(name: "Sun height", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Leaf shade", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Heal time",  defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.5,   // furrows are ~13 px apart even here
            colorPresets: [
                ColorPreset(name: "Late afternoon",
                            shadow: SIMD4<Float>(0.80, 0.76, 0.68, 1),
                            mid:    SIMD4<Float>(0.52, 0.50, 0.46, 1),
                            hot:    SIMD4<Float>(1.00, 0.80, 0.58, 1)),
                ColorPreset(name: "White gravel",
                            shadow: SIMD4<Float>(0.90, 0.89, 0.86, 1),
                            mid:    SIMD4<Float>(0.44, 0.44, 0.44, 1),
                            hot:    SIMD4<Float>(1.00, 0.94, 0.86, 1)),
                ColorPreset(name: "Slate",
                            shadow: SIMD4<Float>(0.30, 0.31, 0.33, 1),
                            mid:    SIMD4<Float>(0.60, 0.61, 0.62, 1),
                            hot:    SIMD4<Float>(1.00, 0.86, 0.70, 1)),
                ColorPreset(name: "Rose evening",
                            shadow: SIMD4<Float>(0.84, 0.77, 0.75, 1),
                            mid:    SIMD4<Float>(0.46, 0.40, 0.42, 1),
                            hot:    SIMD4<Float>(1.00, 0.72, 0.64, 1)),
                ColorPreset(name: "Snow",
                            shadow: SIMD4<Float>(0.97, 0.98, 1.00, 1),
                            mid:    SIMD4<Float>(0.36, 0.37, 0.40, 1),
                            hot:    SIMD4<Float>(0.92, 0.94, 1.00, 1)),
                ColorPreset(name: "Moonlit",
                            shadow: SIMD4<Float>(0.62, 0.66, 0.74, 1),
                            mid:    SIMD4<Float>(0.40, 0.42, 0.46, 1),
                            hot:    SIMD4<Float>(0.42, 0.52, 0.72, 1)),
            ],
            colorLabels: ["GRAVEL", "STONE", "SUN"]
        ),
        ShaderEntry(
            fragmentFunction: "fs28_snow",
            shortLabel: "Snowfall",
            num: "SURFACE 28",
            sub: "Night snow in a spruce forest",
            title: "Snowfall",
            emWord: "Snowfall",
            desc: "Snow drifts down through a spruce forest at night, the far ranks of trees fading into moonlit mist. Your cursor is a breeze that leans the fall and stirs the flakes around it; click and a gust swirls them and shakes powder off the boughs.",
            params: [("flakes", "dendrite, 4 mm"), ("fall", "1 m/s"), ("air", "−6 °C, still")],
            options: [
                ShaderOption(name: "Snowfall",   defaultValue: 0.50, units: nil),
                ShaderOption(name: "Wind",       defaultValue: 0.35, units: nil),
                ShaderOption(name: "Fog",        defaultValue: 0.50, units: nil),
                ShaderOption(name: "Flake size", defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.5,   // soft mist and blurred flakes; the smallest flakes are drawn pixel-sized
            colorPresets: [
                ColorPreset(name: "Moonlight",
                            shadow: SIMD4<Float>(0.40, 0.56, 1.00, 1),
                            mid:    SIMD4<Float>(0.86, 0.92, 1.00, 1),
                            hot:    SIMD4<Float>(0.94, 0.97, 1.00, 1)),
                ColorPreset(name: "Blue hour",
                            shadow: SIMD4<Float>(0.30, 0.44, 1.00, 1),
                            mid:    SIMD4<Float>(0.52, 0.68, 1.00, 1),
                            hot:    SIMD4<Float>(0.80, 0.88, 1.00, 1)),
                ColorPreset(name: "Dawn",
                            shadow: SIMD4<Float>(0.62, 0.50, 0.92, 1),
                            mid:    SIMD4<Float>(1.00, 0.72, 0.60, 1),
                            hot:    SIMD4<Float>(1.00, 0.93, 0.92, 1)),
                ColorPreset(name: "Lamplight",
                            shadow: SIMD4<Float>(0.36, 0.40, 0.68, 1),
                            mid:    SIMD4<Float>(1.00, 0.70, 0.38, 1),
                            hot:    SIMD4<Float>(1.00, 0.90, 0.78, 1)),
                ColorPreset(name: "Mono",
                            shadow: SIMD4<Float>(0.52, 0.52, 0.52, 1),
                            mid:    SIMD4<Float>(0.90, 0.90, 0.90, 1),
                            hot:    SIMD4<Float>(0.96, 0.96, 0.96, 1)),
            ],
            colorLabels: ["NIGHT", "MOON", "SNOW"]
        ),
        ShaderEntry(
            fragmentFunction: "fs29_aurora",
            shortLabel: "Northern lights",
            num: "SURFACE 29",
            sub: "Aurora curtains over a frozen lake",
            title: "Northern lights",
            emWord: "lights",
            desc: "Curtains of aurora fold and ripple over a snowy range, green at their lower edge and fading to violet above, mirrored faintly in a frozen lake. Your cursor draws the nearest curtains toward it; click and a slow surge of light runs out along them.",
            params: [("altitude", "100–300 km"), ("oxygen", "557.7 nm"), ("Kp", "5")],
            options: [
                ShaderOption(name: "Activity", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Height",   defaultValue: 0.50, units: nil),
                ShaderOption(name: "Stars",    defaultValue: 0.50, units: nil),
                ShaderOption(name: "Glow",     defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.4,   // soft curtains (the march costs per pixel); stars keep a fixed size on screen
            colorPresets: [
                ColorPreset(name: "Classic green",
                            shadow: SIMD4<Float>(0.30, 1.00, 0.55, 1),
                            mid:    SIMD4<Float>(0.95, 0.32, 0.72, 1),
                            hot:    SIMD4<Float>(0.30, 0.45, 1.00, 1)),
                ColorPreset(name: "Red aurora",
                            shadow: SIMD4<Float>(1.00, 0.36, 0.30, 1),
                            mid:    SIMD4<Float>(0.80, 0.18, 0.46, 1),
                            hot:    SIMD4<Float>(0.48, 0.34, 0.80, 1)),
                ColorPreset(name: "Violet",
                            shadow: SIMD4<Float>(0.62, 0.46, 1.00, 1),
                            mid:    SIMD4<Float>(1.00, 0.40, 0.86, 1),
                            hot:    SIMD4<Float>(0.36, 0.30, 0.90, 1)),
                ColorPreset(name: "Teal",
                            shadow: SIMD4<Float>(0.20, 0.95, 0.85, 1),
                            mid:    SIMD4<Float>(0.30, 0.55, 1.00, 1),
                            hot:    SIMD4<Float>(0.20, 0.45, 0.85, 1)),
                ColorPreset(name: "Mono",
                            shadow: SIMD4<Float>(0.86, 0.88, 0.92, 1),
                            mid:    SIMD4<Float>(0.56, 0.58, 0.62, 1),
                            hot:    SIMD4<Float>(0.45, 0.45, 0.48, 1)),
            ],
            colorLabels: ["LOW", "HIGH", "SKY"]
        ),
        ShaderEntry(
            fragmentFunction: "fs30_embers",
            shortLabel: "Embers",
            num: "SURFACE 30",
            sub: "Campfire sparks at night",
            title: "Embers",
            emWord: "Embers",
            desc: "Sparks lift off a campfire just out of sight and ride the warm air up into the dark, cooling from white-yellow through orange to a last deep red. Your cursor is a breeze that bends the column aside; click to toss a log on and send up a fresh puff of sparks.",
            params: [("fire", "oak · 900 °C"), ("draft", "0.3 m/s"), ("night", "new moon")],
            options: [
                ShaderOption(name: "Sparks", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Heat",   defaultValue: 0.50, units: nil),
                ShaderOption(name: "Wind",   defaultValue: 0.40, units: nil),
                ShaderOption(name: "Smoke",  defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.5,   // ~0.13 ms; sparks are never drawn finer than a pixel, so higher only sharpens them
            colorPresets: [
                ColorPreset(name: "Campfire",
                            shadow: SIMD4<Float>(0.30, 0.36, 0.58, 1),
                            mid:    SIMD4<Float>(0.86, 0.16, 0.03, 1),
                            hot:    SIMD4<Float>(1.00, 0.56, 0.16, 1)),
                ColorPreset(name: "Driftwood",
                            shadow: SIMD4<Float>(0.22, 0.34, 0.46, 1),
                            mid:    SIMD4<Float>(0.10, 0.62, 0.40, 1),
                            hot:    SIMD4<Float>(0.45, 0.95, 0.80, 1)),
                ColorPreset(name: "Birch",
                            shadow: SIMD4<Float>(0.40, 0.40, 0.48, 1),
                            mid:    SIMD4<Float>(0.95, 0.36, 0.08, 1),
                            hot:    SIMD4<Float>(1.00, 0.80, 0.42, 1)),
                ColorPreset(name: "Coals",
                            shadow: SIMD4<Float>(0.36, 0.20, 0.22, 1),
                            mid:    SIMD4<Float>(0.62, 0.04, 0.03, 1),
                            hot:    SIMD4<Float>(0.96, 0.26, 0.06, 1)),
                ColorPreset(name: "Potash",
                            shadow: SIMD4<Float>(0.30, 0.26, 0.48, 1),
                            mid:    SIMD4<Float>(0.46, 0.14, 0.70, 1),
                            hot:    SIMD4<Float>(0.80, 0.58, 1.00, 1)),
                ColorPreset(name: "Mono",
                            shadow: SIMD4<Float>(0.30, 0.30, 0.32, 1),
                            mid:    SIMD4<Float>(0.40, 0.40, 0.42, 1),
                            hot:    SIMD4<Float>(0.92, 0.92, 0.94, 1)),
            ],
            colorLabels: ["NIGHT", "EMBER", "FLAME"]
        ),
        ShaderEntry(
            fragmentFunction: "fs31_koi",
            shortLabel: "Koi pond",
            num: "SURFACE 31",
            sub: "A garden pond from above",
            title: "Koi pond",
            emWord: "Koi",
            desc: "Looking down into a still garden pond: koi glide over the dark bed under drifting lily pads, their shadows trailing them through the dappled light. Fish near your cursor drift over to look and the water ripples under it; click to drop a pellet and watch them all come for it.",
            params: [("depth", "80 cm"), ("koi", "kohaku · showa · ogon"), ("light", "through maples")],
            options: [
                ShaderOption(name: "Koi",        defaultValue: 0.50, units: nil),
                ShaderOption(name: "Swim speed", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Lily pads",  defaultValue: 0.60, units: nil),
                ShaderOption(name: "Ripples",    defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.5,   // ~0.15 ms; a koi is ~90 px long even here, fins and eyes still read
            colorPresets: [
                ColorPreset(name: "Garden",
                            shadow: SIMD4<Float>(0.22, 0.34, 0.28, 1),
                            mid:    SIMD4<Float>(1.00, 0.40, 0.08, 1),
                            hot:    SIMD4<Float>(0.97, 0.94, 0.86, 1)),
                ColorPreset(name: "Moonlit",
                            shadow: SIMD4<Float>(0.14, 0.22, 0.36, 1),
                            mid:    SIMD4<Float>(0.86, 0.42, 0.24, 1),
                            hot:    SIMD4<Float>(0.70, 0.80, 1.00, 1)),
                ColorPreset(name: "Jade",
                            shadow: SIMD4<Float>(0.16, 0.40, 0.34, 1),
                            mid:    SIMD4<Float>(1.00, 0.30, 0.16, 1),
                            hot:    SIMD4<Float>(0.92, 1.00, 0.90, 1)),
                ColorPreset(name: "Ink",
                            shadow: SIMD4<Float>(0.30, 0.30, 0.31, 1),
                            mid:    SIMD4<Float>(0.10, 0.10, 0.11, 1),
                            hot:    SIMD4<Float>(0.95, 0.95, 0.93, 1)),
                ColorPreset(name: "Autumn",
                            shadow: SIMD4<Float>(0.30, 0.26, 0.16, 1),
                            mid:    SIMD4<Float>(0.95, 0.52, 0.06, 1),
                            hot:    SIMD4<Float>(1.00, 0.86, 0.62, 1)),
            ],
            colorLabels: ["WATER", "KOI", "ACCENT"]
        ),
        ShaderEntry(
            fragmentFunction: "fs32_startrails",
            shortLabel: "Star trails",
            num: "SURFACE 32",
            sub: "Long exposure, live",
            title: "Star trails",
            emWord: "trails",
            desc: "A long exposure running live over a dark ridge: the sky wheels about the pole and every star draws its arc, until the frame fades into a fresh one. Your cursor tilts the camera; click and a meteor streaks through that patch of sky.",
            params: [("shutter", "bulb, f/2.8"), ("pole", "Polaris, 0.7°"), ("sky", "Bortle 3")],
            options: [
                ShaderOption(name: "Exposure",     defaultValue: 0.50, units: nil),
                ShaderOption(name: "Stars",        defaultValue: 0.50, units: nil),
                ShaderOption(name: "Horizon glow", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Meteors",      defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.55,   // thin arcs, but the cell walk costs; trails keep their width on screen
            colorPresets: [
                ColorPreset(name: "Desert night",
                            shadow: SIMD4<Float>(0.30, 0.42, 1.00, 1),
                            mid:    SIMD4<Float>(1.00, 0.97, 0.92, 1),
                            hot:    SIMD4<Float>(1.00, 0.55, 0.24, 1)),
                ColorPreset(name: "Alpine",
                            shadow: SIMD4<Float>(0.22, 0.40, 1.00, 1),
                            mid:    SIMD4<Float>(0.86, 0.93, 1.00, 1),
                            hot:    SIMD4<Float>(0.52, 0.62, 1.00, 1)),
                ColorPreset(name: "Twilight",
                            shadow: SIMD4<Float>(0.62, 0.40, 1.00, 1),
                            mid:    SIMD4<Float>(1.00, 0.90, 0.86, 1),
                            hot:    SIMD4<Float>(1.00, 0.42, 0.46, 1)),
                ColorPreset(name: "Aurora",
                            shadow: SIMD4<Float>(0.16, 0.60, 0.80, 1),
                            mid:    SIMD4<Float>(0.88, 1.00, 0.94, 1),
                            hot:    SIMD4<Float>(0.24, 1.00, 0.52, 1)),
                ColorPreset(name: "Mono",
                            shadow: SIMD4<Float>(0.50, 0.50, 0.52, 1),
                            mid:    SIMD4<Float>(0.92, 0.92, 0.92, 1),
                            hot:    SIMD4<Float>(0.60, 0.60, 0.62, 1)),
            ],
            colorLabels: ["SKY", "STARS", "HORIZON"]
        ),
        ShaderEntry(
            fragmentFunction: "fs33_smoke",
            shortLabel: "Incense",
            num: "SURFACE 33",
            sub: "Backlit smoke, curl flow",
            title: "Incense smoke",
            emWord: "smoke",
            desc: "Thin ribbons of smoke rise straight off glowing incense, then waver, fold and curl apart in the dark, lit from behind. Your cursor is a draft that bends the plumes aside; click to puff a smoke ring up through them.",
            params: [("stick", "sandalwood, 2 mm"), ("plume", "laminar to 4 cm"), ("burn", "40 min")],
            options: [
                ShaderOption(name: "Plumes",     defaultValue: 0.50, units: nil),
                ShaderOption(name: "Draft",      defaultValue: 0.40, units: nil),
                ShaderOption(name: "Turbulence", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Light",      defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.6,   // soft smoke; the rims are AA-widened by their own screen-space footprint
            colorPresets: [
                ColorPreset(name: "Sandalwood",
                            shadow: SIMD4<Float>(0.70, 0.62, 0.56, 1),
                            mid:    SIMD4<Float>(0.86, 0.84, 0.82, 1),
                            hot:    SIMD4<Float>(1.00, 0.84, 0.64, 1)),
                ColorPreset(name: "Blue hour",
                            shadow: SIMD4<Float>(0.30, 0.42, 0.90, 1),
                            mid:    SIMD4<Float>(0.70, 0.80, 0.96, 1),
                            hot:    SIMD4<Float>(0.66, 0.82, 1.00, 1)),
                ColorPreset(name: "Ember",
                            shadow: SIMD4<Float>(0.80, 0.30, 0.16, 1),
                            mid:    SIMD4<Float>(0.90, 0.66, 0.54, 1),
                            hot:    SIMD4<Float>(1.00, 0.56, 0.26, 1)),
                ColorPreset(name: "Jade",
                            shadow: SIMD4<Float>(0.22, 0.60, 0.50, 1),
                            mid:    SIMD4<Float>(0.70, 0.90, 0.80, 1),
                            hot:    SIMD4<Float>(0.60, 1.00, 0.78, 1)),
                ColorPreset(name: "Mono",
                            shadow: SIMD4<Float>(0.50, 0.50, 0.50, 1),
                            mid:    SIMD4<Float>(0.86, 0.86, 0.86, 1),
                            hot:    SIMD4<Float>(1.00, 1.00, 1.00, 1)),
            ],
            colorLabels: ["AIR", "SMOKE", "LIGHT"]
        ),
        ShaderEntry(
            fragmentFunction: "fs34_earth",
            shortLabel: "Night Earth",
            num: "SURFACE 34",
            sub: "City lights from low orbit",
            title: "Night Earth",
            emWord: "Earth",
            desc: "The night side of the planet slides by from low orbit: coastlines traced in city lights, roads threading between them, moonlit clouds drifting over, and a thin rim of air along the limb with dawn just beyond it. The cursor turns your heading and raises or lowers the horizon; click to set a storm flickering in the clouds below.",
            params: [("altitude", "700 km"), ("ground speed", "11 km/s"), ("local time", "02:40")],
            options: [
                ShaderOption(name: "Cities",       defaultValue: 0.50, units: nil),
                ShaderOption(name: "Clouds",       defaultValue: 0.50, units: nil),
                ShaderOption(name: "Atmosphere",   defaultValue: 0.50, units: nil),
                ShaderOption(name: "Orbit speed",  defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.6,   // city lights are points: worth the sharper edge; noise is sized in screen units
            colorPresets: [
                ColorPreset(name: "Sodium",
                            shadow: SIMD4<Float>(0.40, 0.58, 1.00, 1),
                            mid:    SIMD4<Float>(1.00, 0.62, 0.24, 1),
                            hot:    SIMD4<Float>(0.36, 0.62, 1.00, 1)),
                ColorPreset(name: "LED white",
                            shadow: SIMD4<Float>(0.46, 0.56, 0.80, 1),
                            mid:    SIMD4<Float>(0.90, 0.92, 1.00, 1),
                            hot:    SIMD4<Float>(0.44, 0.70, 1.00, 1)),
                ColorPreset(name: "Aurora",
                            shadow: SIMD4<Float>(0.36, 0.70, 0.80, 1),
                            mid:    SIMD4<Float>(1.00, 0.76, 0.40, 1),
                            hot:    SIMD4<Float>(0.30, 1.00, 0.56, 1)),
                ColorPreset(name: "Dusk",
                            shadow: SIMD4<Float>(0.70, 0.46, 0.90, 1),
                            mid:    SIMD4<Float>(1.00, 0.52, 0.36, 1),
                            hot:    SIMD4<Float>(1.00, 0.50, 0.62, 1)),
                ColorPreset(name: "Mono",
                            shadow: SIMD4<Float>(0.60, 0.60, 0.62, 1),
                            mid:    SIMD4<Float>(0.92, 0.92, 0.92, 1),
                            hot:    SIMD4<Float>(0.70, 0.70, 0.72, 1)),
            ],
            colorLabels: ["OCEAN", "CITY", "AIR"]
        ),
        ShaderEntry(
            fragmentFunction: "fs35_pendulum",
            shortLabel: "Pendulums",
            num: "SURFACE 35",
            sub: "Tuned pendulums drifting in and out of step",
            title: "Pendulum wave",
            emWord: "wave",
            desc: "A row of glowing pendulums, each a little shorter than the last, swings out of step into traveling waves, snakes and interleaved groups, then falls back into line once a minute. The cursor walks the camera around and above the row; click to nudge the pendulums nearest it into a wider swing.",
            params: [("cycle", "60 s"), ("swings", "30 – 53 / cycle"), ("strings", "1.45 – 0.47 m")],
            options: [
                ShaderOption(name: "Pendulums", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Swing",     defaultValue: 0.50, units: nil),
                ShaderOption(name: "Trails",    defaultValue: 0.50, units: nil),
                ShaderOption(name: "Glow",      defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.5,   // soft glows; strings and the bar are antialiased to the pixel
            colorPresets: [
                ColorPreset(name: "Brass",
                            shadow: SIMD4<Float>(0.62, 0.50, 0.40, 1),
                            mid:    SIMD4<Float>(1.00, 0.78, 0.42, 1),
                            hot:    SIMD4<Float>(1.00, 0.56, 0.20, 1)),
                ColorPreset(name: "Neon",
                            shadow: SIMD4<Float>(0.46, 0.30, 0.80, 1),
                            mid:    SIMD4<Float>(1.00, 0.40, 0.86, 1),
                            hot:    SIMD4<Float>(0.24, 0.86, 1.00, 1)),
                ColorPreset(name: "Ice",
                            shadow: SIMD4<Float>(0.34, 0.46, 0.70, 1),
                            mid:    SIMD4<Float>(0.86, 0.94, 1.00, 1),
                            hot:    SIMD4<Float>(0.36, 0.70, 1.00, 1)),
                ColorPreset(name: "Ember",
                            shadow: SIMD4<Float>(0.60, 0.30, 0.28, 1),
                            mid:    SIMD4<Float>(1.00, 0.52, 0.22, 1),
                            hot:    SIMD4<Float>(1.00, 0.22, 0.10, 1)),
                ColorPreset(name: "Mono",
                            shadow: SIMD4<Float>(0.50, 0.50, 0.52, 1),
                            mid:    SIMD4<Float>(0.94, 0.94, 0.94, 1),
                            hot:    SIMD4<Float>(0.72, 0.72, 0.76, 1)),
            ],
            colorLabels: ["BACKDROP", "BOB", "GLOW"]
        ),
        ShaderEntry(
            fragmentFunction: "fs36_mist",
            shortLabel: "Mountain mist",
            num: "SURFACE 36",
            sub: "Blue hour, layered ridges",
            title: "Mountain mist",
            emWord: "mist",
            desc: "Ridge after ridge fades toward a last glow on the horizon while banks of valley fog drift between them and the first stars come out. The cursor shifts your viewpoint so the ranges slide past each other; click to flush a flock of birds from the valley below.",
            params: [("ranges", "6 ridgelines"), ("hour", "civil dusk"), ("fog", "radiation, valley")],
            options: [
                ShaderOption(name: "Mist",   defaultValue: 0.50, units: nil),
                ShaderOption(name: "Ridges", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Drift",  defaultValue: 0.50, units: nil),
                ShaderOption(name: "Stars",  defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.5,   // soft fog and sky; ridge, pine and bird edges are antialiased in pixels
            colorPresets: [
                ColorPreset(name: "Blue hour",
                            shadow: SIMD4<Float>(0.30, 0.44, 1.00, 1),
                            mid:    SIMD4<Float>(0.62, 0.70, 0.92, 1),
                            hot:    SIMD4<Float>(1.00, 0.62, 0.40, 1)),
                ColorPreset(name: "Dawn",
                            shadow: SIMD4<Float>(0.50, 0.56, 0.90, 1),
                            mid:    SIMD4<Float>(0.95, 0.84, 0.80, 1),
                            hot:    SIMD4<Float>(1.00, 0.72, 0.42, 1)),
                ColorPreset(name: "Dusk rose",
                            shadow: SIMD4<Float>(0.50, 0.36, 0.82, 1),
                            mid:    SIMD4<Float>(0.90, 0.68, 0.80, 1),
                            hot:    SIMD4<Float>(1.00, 0.48, 0.50, 1)),
                ColorPreset(name: "Misty green",
                            shadow: SIMD4<Float>(0.28, 0.56, 0.62, 1),
                            mid:    SIMD4<Float>(0.70, 0.86, 0.78, 1),
                            hot:    SIMD4<Float>(0.96, 0.86, 0.60, 1)),
                ColorPreset(name: "Moonrise",
                            shadow: SIMD4<Float>(0.16, 0.24, 0.66, 1),
                            mid:    SIMD4<Float>(0.40, 0.48, 0.72, 1),
                            hot:    SIMD4<Float>(0.62, 0.70, 0.90, 1)),
                ColorPreset(name: "Mono",
                            shadow: SIMD4<Float>(0.44, 0.44, 0.47, 1),
                            mid:    SIMD4<Float>(0.80, 0.80, 0.80, 1),
                            hot:    SIMD4<Float>(0.90, 0.90, 0.90, 1)),
            ],
            colorLabels: ["SKY", "MIST", "GLOW"]
        ),
        ShaderEntry(
            fragmentFunction: "fs37_chladni",
            shortLabel: "Chladni plate",
            num: "SURFACE 37",
            sub: "Sand on a bowed metal plate",
            title: "Chladni plate",
            emWord: "plate",
            desc: "A metal plate sings in a standing wave, and fine sand gathers on its still lines to draw a Chladni figure. Every half minute the note changes and the sand hops off the new antinodes to settle into the next figure. The cursor tunes the mode across the plate; click to draw a bow along the nearest edge and scatter the sand into a new figure.",
            params: [("plate", "30 cm, square"), ("mode", "(n, m) ≤ 7"), ("sand", "quartz, 0.2 mm")],
            options: [
                ShaderOption(name: "Sand",        defaultValue: 0.50, units: nil),
                ShaderOption(name: "Change rate", defaultValue: 0.50, units: nil),
                ShaderOption(name: "Shimmer",     defaultValue: 0.50, units: nil),
                ShaderOption(name: "Light",       defaultValue: 0.50, units: nil),
            ],
            renderScale: 0.6,   // grains are ~3.3 px apart even here and sized on screen; finer drawables only sharpen them
            colorPresets: [
                ColorPreset(name: "Brass",
                            shadow: SIMD4<Float>(0.78, 0.60, 0.32, 1),
                            mid:    SIMD4<Float>(0.98, 0.93, 0.82, 1),
                            hot:    SIMD4<Float>(1.00, 0.90, 0.74, 1)),
                ColorPreset(name: "Steel",
                            shadow: SIMD4<Float>(0.62, 0.68, 0.76, 1),
                            mid:    SIMD4<Float>(0.96, 0.95, 0.92, 1),
                            hot:    SIMD4<Float>(0.86, 0.92, 1.00, 1)),
                ColorPreset(name: "Slate",
                            shadow: SIMD4<Float>(0.40, 0.44, 0.50, 1),
                            mid:    SIMD4<Float>(1.00, 1.00, 1.00, 1),
                            hot:    SIMD4<Float>(1.00, 0.96, 0.90, 1)),
                ColorPreset(name: "Copper",
                            shadow: SIMD4<Float>(0.86, 0.46, 0.28, 1),
                            mid:    SIMD4<Float>(0.98, 0.88, 0.74, 1),
                            hot:    SIMD4<Float>(1.00, 0.78, 0.60, 1)),
                ColorPreset(name: "Verdigris",
                            shadow: SIMD4<Float>(0.36, 0.66, 0.58, 1),
                            mid:    SIMD4<Float>(0.94, 0.92, 0.84, 1),
                            hot:    SIMD4<Float>(0.80, 1.00, 0.92, 1)),
                ColorPreset(name: "Mono",
                            shadow: SIMD4<Float>(0.60, 0.60, 0.60, 1),
                            mid:    SIMD4<Float>(0.95, 0.95, 0.95, 1),
                            hot:    SIMD4<Float>(1.00, 1.00, 1.00, 1)),
            ],
            colorLabels: ["PLATE", "SAND", "LIGHT"]
        ),
    ]

    // The scenes in the list out of the box: the calm, mostly dark ones that
    // suit a screensaver. The rest are one click away in View → Collection,
    // which saves only the user's changes, so scenes added here later still
    // show up for everyone who hasn't removed them.
    static let defaultCollection: Set<String> = [
        "fs12_flowfield", "fs14_contour", "fs16_lava", "fs17_galaxy", "fs20_fireflies", "fs21_phosphor",
        "fs22_turing", "fs23_rain", "fs24_jelly", "fs25_lanterns", "fs26_sea", "fs27_zen",
        "fs28_snow", "fs29_aurora", "fs30_embers", "fs31_koi", "fs32_startrails", "fs33_smoke",
        "fs34_earth", "fs35_pendulum", "fs36_mist", "fs37_chladni",
    ]

    // Returns the default opt.xyzw vector for a given shader index — used
    // as the "starting value" for sliders and when the user hasn't touched
    // anything yet.
    static func defaultOptionVector(for shaderIndex: Int) -> SIMD4<Float> {
        guard shaderIndex >= 0 && shaderIndex < entries.count else {
            return SIMD4<Float>(0, 0, 0, 0)
        }
        let opts = entries[shaderIndex].options
        return SIMD4<Float>(
            opts.count > 0 ? opts[0].defaultValue : 0,
            opts.count > 1 ? opts[1].defaultValue : 0,
            opts.count > 2 ? opts[2].defaultValue : 0,
            opts.count > 3 ? opts[3].defaultValue : 0
        )
    }

    // Color presets. The values are in NSColorWell-friendly 0..1 sRGB space;
    // the flow field boosts them internally for HDR pop through the tonemap.
    static let flowFieldPresets: [ColorPreset] = [
        ColorPreset(name: "Copper",
                    shadow: SIMD4<Float>(0.35, 0.07, 0.015, 1),
                    mid:    SIMD4<Float>(1.00, 0.42, 0.10,  1),
                    hot:    SIMD4<Float>(1.00, 0.78, 0.25,  1)),
        ColorPreset(name: "Emerald",
                    shadow: SIMD4<Float>(0.04, 0.22, 0.10,  1),
                    mid:    SIMD4<Float>(0.15, 0.95, 0.45,  1),
                    hot:    SIMD4<Float>(0.75, 1.00, 0.85,  1)),
        ColorPreset(name: "Sapphire",
                    shadow: SIMD4<Float>(0.04, 0.08, 0.32,  1),
                    mid:    SIMD4<Float>(0.20, 0.50, 1.00,  1),
                    hot:    SIMD4<Float>(0.75, 0.92, 1.00,  1)),
        ColorPreset(name: "Amethyst",
                    shadow: SIMD4<Float>(0.22, 0.05, 0.30,  1),
                    mid:    SIMD4<Float>(0.70, 0.25, 1.00,  1),
                    hot:    SIMD4<Float>(1.00, 0.75, 1.00,  1)),
        ColorPreset(name: "Crimson",
                    shadow: SIMD4<Float>(0.35, 0.03, 0.08,  1),
                    mid:    SIMD4<Float>(1.00, 0.18, 0.22,  1),
                    hot:    SIMD4<Float>(1.00, 0.65, 0.45,  1)),
        ColorPreset(name: "Monochrome",
                    shadow: SIMD4<Float>(0.08, 0.08, 0.08,  1),
                    mid:    SIMD4<Float>(0.55, 0.55, 0.55,  1),
                    hot:    SIMD4<Float>(1.00, 1.00, 1.00,  1)),
    ]

    // Lava lamp: solvent / wax / glow.
    static let lavaPresets: [ColorPreset] = [
        ColorPreset(name: "Classic",
                    shadow: SIMD4<Float>(0.34, 0.04, 0.12, 1),
                    mid:    SIMD4<Float>(0.98, 0.32, 0.06, 1),
                    hot:    SIMD4<Float>(1.00, 0.74, 0.30, 1)),
        ColorPreset(name: "Lagoon",
                    shadow: SIMD4<Float>(0.03, 0.10, 0.26, 1),
                    mid:    SIMD4<Float>(0.10, 0.78, 0.72, 1),
                    hot:    SIMD4<Float>(0.70, 1.00, 0.92, 1)),
        ColorPreset(name: "Ultraviolet",
                    shadow: SIMD4<Float>(0.12, 0.04, 0.30, 1),
                    mid:    SIMD4<Float>(1.00, 0.26, 0.62, 1),
                    hot:    SIMD4<Float>(1.00, 0.76, 0.92, 1)),
        ColorPreset(name: "Absinthe",
                    shadow: SIMD4<Float>(0.03, 0.14, 0.10, 1),
                    mid:    SIMD4<Float>(0.52, 0.92, 0.14, 1),
                    hot:    SIMD4<Float>(0.94, 1.00, 0.62, 1)),
        ColorPreset(name: "Sunset",
                    shadow: SIMD4<Float>(0.50, 0.30, 0.04, 1),
                    mid:    SIMD4<Float>(0.86, 0.10, 0.08, 1),
                    hot:    SIMD4<Float>(1.00, 0.70, 0.36, 1)),
        ColorPreset(name: "Smoke",
                    shadow: SIMD4<Float>(0.11, 0.11, 0.13, 1),
                    mid:    SIMD4<Float>(0.80, 0.78, 0.74, 1),
                    hot:    SIMD4<Float>(1.00, 0.96, 0.88, 1)),
    ]

    // Shaders without a palette ignore col0..2, so white is as good as anything.
    static func defaultColorSet(for shaderIndex: Int)
        -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
    {
        guard entries.indices.contains(shaderIndex), let p = entries[shaderIndex].colorPresets.first else {
            return (SIMD4<Float>(1, 1, 1, 1), SIMD4<Float>(1, 1, 1, 1), SIMD4<Float>(1, 1, 1, 1))
        }
        return (p.shadow, p.mid, p.hot)
    }
}

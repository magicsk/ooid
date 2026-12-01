#include <metal_stdlib>
using namespace metal;

// Uniforms shared by every fragment shader. One buffer, ring-rotated by renderer.
struct Uniforms {
    float2 res;
    float2 mouse;         // normalized 0..1, y-up
    float2 mouseV;
    float  time;
    float  click;         // decays from 1 on click
    float2 clickPos;      // 0..1, y-up
    float  mouseEffects;  // 1 = enabled, 0 = disabled
    float  dt;            // seconds since the previous frame
    float4 opt;           // shader-specific tunables, interpreted per shader
    float4 col0;          // palette stop 0 (shadow)  .xyz used, .w reserved
    float4 col1;          // palette stop 1 (mid)
    float4 col2;          // palette stop 2 (hot)
};

struct VSOut { float4 position [[position]]; };

// Fullscreen triangle — three verts, no index or vertex buffer needed. Cheaper than a quad.
vertex VSOut vs_fullscreen(uint vid [[vertex_id]]) {
    float2 p = float2((vid == 1) ? 3.0 : -1.0,
                      (vid == 2) ? 3.0 : -1.0);
    VSOut o; o.position = float4(p, 0.0, 1.0); return o;
}

constant float PI = 3.14159265359;

// GLSL-semantics modulo (fmod differs for negative inputs).
static inline float glmod(float x, float y) { return x - y * floor(x / y); }

static inline float2x2 rot(float a) {
    float c = cos(a), s = sin(a);
    return float2x2(c, -s, s, c);
}

// ---------- shared noise toolkit (mirrors the HTML prototype) ----------
static inline float hash12(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}
static inline float2 hash22(float2 p) {
    p = float2(dot(p, float2(127.1, 311.7)),
               dot(p, float2(269.5, 183.3)));
    return fract(sin(p) * 43758.5453);
}
// Value noise over a 256² random lattice texture uploaded once by the
// renderer. Fast path: Hermite-warp the coordinate and let the filter unit do
// the bilinear blend — one sample() instead of four hash12() calls (~3× cheaper).
constexpr sampler noiseSampler(filter::linear, address::repeat);
static inline float vnoise(float2 p, texture2d<float> nt) {
    float2 i = floor(p), f = fract(p);
    return nt.sample(noiseSampler, (i + f * f * (3.0 - 2.0 * f) + 0.5) / 256.0, level(0)).r;  // level: also runs in vs12_rod
}
// Exact path for heights that get finite-differenced into normals: the filter
// unit's 8-bit sub-texel weights show up as streaks in tight speculars, so
// gather the four corners and blend in float ALU instead (~1.3× the fast path).
static inline float vnoiseExact(float2 p, texture2d<float> nt) {
    float2 i = floor(p), f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float4 g = nt.gather(noiseSampler, (i + 1.0) / 256.0);  // w=(0,0) z=(1,0) x=(0,1) y=(1,1)
    return mix(mix(g.w, g.z, u.x), mix(g.x, g.y, u.x), u.y);
}
// 5-octave fbm. The 6th octave of the original contributes ≤3% of the
// amplitude — inaudible in motion — so we drop it for a clean 17% saving
// across every noise call in the whole library.
static inline float fbm(float2 p, texture2d<float> nt) {
    float s = 0.0, a = 0.5;
    for (int i = 0; i < 5; i++) { s += a * vnoise(p, nt); p *= 2.02; a *= 0.5; }
    return s;
}
static inline float fbmExact(float2 p, texture2d<float> nt) {
    float s = 0.0, a = 0.5;
    for (int i = 0; i < 5; i++) { s += a * vnoiseExact(p, nt); p *= 2.02; a *= 0.5; }
    return s;
}

// Static film grain: 320² cells of white noise stretched over the view and
// overlay-blended at up to 6%. This used to be an AppKit layer with an overlay
// compositing filter, which made WindowServer re-blend the whole window every
// frame (~7% GPU full-screen). Overlay-blending white at alpha g lifts each
// channel by g·min(c, 1 − c).
static inline float3 grain(float3 col, float4 position, float2 res, texture2d<float> nt) {
    float g = 0.06 * nt.sample(noiseSampler, position.xy / res * (320.0 / 256.0)).r;
    col = saturate(col);
    return col + g * min(col, 1.0 - col);
}

// Convert Metal's top-left pixel coord to the GLSL bottom-left gl_FragCoord convention.
static inline float2 fragCoordFromPosition(float4 position, float2 res) {
    return float2(position.x, res.y - position.y);
}

// Aspect-corrected mouse (matches `m.x *= uRes.x/uRes.y` in the prototype).
static inline float2 aspectCorrectedMouse(float2 mouseNorm, float2 res) {
    float2 m = mouseNorm * 2.0 - 1.0;
    m.x *= res.x / res.y;
    return m;
}

// ======================================================================
// SHADER 01 — Liquid mercury caustics
// ======================================================================
static float3 s1_sky(float3 d) {
    float y = d.y;
    float3 top    = float3(0.78, 0.86, 0.98);
    float3 horiz  = float3(0.95, 0.72, 0.55);
    float3 floorC = float3(0.04, 0.05, 0.08);
    float3 col = mix(horiz, top, smoothstep(-0.05, 0.6, y));
    col = mix(floorC, col, smoothstep(-0.25, 0.02, y));
    float sun = pow(max(dot(d, normalize(float3(0.6, 0.65, 0.4))), 0.0), 64.0);
    col += float3(1.2, 0.9, 0.7) * sun * 1.2;
    float rim = pow(max(dot(d, normalize(float3(-0.7, 0.2, -0.3))), 0.0), 16.0);
    col += float3(0.3, 0.5, 0.9) * rim * 0.8;
    return col;
}
static float s1_mercuryH(float2 p, constant Uniforms& u, texture2d<float> nt) {
    float t = u.time * 0.25;
    float h = 0.0;
    h += 0.06 * sin(length(p * 3.0) - t * 2.5);
    h += 0.05 * fbmExact(p * 1.6 + float2(t * 0.3, -t * 0.2), nt);
    h += 0.03 * fbmExact(p * 4.0 - float2(t * 0.5), nt);
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float d = length(p - m);
    h -= 0.20 * exp(-d * d * 8.0);
    h += 0.08 * sin(d * 24.0 - u.time * 6.0) * exp(-d * 2.0);
    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float cd = length(p - cp);
    h += 0.22 * u.click * sin(cd * 30.0 - (1.0 - u.click) * 40.0) * exp(-cd * 3.0);
    return h;
}
static float3 s1_mercuryN(float2 p, constant Uniforms& u, texture2d<float> nt) {
    float e = 0.006;
    float h  = s1_mercuryH(p, u, nt);
    float hx = s1_mercuryH(p + float2(e, 0.0), u, nt);
    float hy = s1_mercuryH(p + float2(0.0, e), u, nt);
    return normalize(float3((h - hx) / e, (h - hy) / e, 1.0));
}
fragment float4 fs1_mercury(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;

    float3 n = s1_mercuryN(p, u, nt);
    float3 v = float3(0.0, 0.0, -1.0);
    float3 r = reflect(v, n);

    float f0 = 0.88;
    float fres = f0 + (1.0 - f0) * pow(1.0 - max(dot(-v, n), 0.0), 5.0);
    float3 reflCol = s1_sky(r);

    float3 refr = refract(v, n, 1.0 / 1.89);
    float t = (-1.2) / refr.z;
    float2 floorP = p + refr.xy * t;
    float caustic = 0.0;
    caustic += pow(fbm(floorP * 3.0 + u.time * 0.2, nt), 3.0) * 2.4;
    caustic += pow(abs(sin(floorP.x * 6.0 + u.time) * sin(floorP.y * 6.0 - u.time * 0.7)), 5.0) * 1.8;
    float3 floorCol = mix(float3(0.02, 0.025, 0.04), float3(0.7, 0.85, 1.1), caustic);

    float3 mercuryTint = float3(0.86, 0.9, 0.98);
    reflCol *= mercuryTint;

    float3 col = mix(floorCol * 0.35, reflCol, fres);

    float3 L = normalize(float3(0.3, 0.5, 0.7));
    float spec = pow(max(dot(r, L), 0.0), 180.0);
    col += spec * float3(1.4, 1.2, 1.0);

    col *= 1.0 - 0.25 * length(p) * 0.5;
    col.r = mix(col.r, col.r * 1.02, fres * 0.5);
    col.b = mix(col.b, col.b * 1.04, fres * 0.5);

    return float4(grain(pow(col, float3(0.92)), in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 02 — Volumetric aurora smoke
// ======================================================================
static float s2_density(float3 p, constant Uniforms& u, texture2d<float> nt) {
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float d = length(p.xz - m);
    float thermal = exp(-d * 1.2) * (0.8 + 0.2 * sin(u.time * 2.0 + d * 4.0));

    float3 q = p;
    q.y -= u.time * 0.18;
    q.xz += float2(sin(p.y * 1.2 + u.time * 0.4), cos(p.y * 1.0 - u.time * 0.3)) * 0.25;

    float f = fbm(q.xz * 1.4 + q.y * 0.6, nt);
    float g = fbm(q.xz * 3.0 - q.y * 0.8 + 3.3, nt);
    float dens = smoothstep(0.35, 0.9, f * 0.7 + g * 0.5);

    dens += thermal * 0.8;
    dens *= smoothstep(1.6, 0.0, abs(p.y));
    return dens;
}
static float3 s2_aurora(float t) {
    float3 a = float3(0.20, 0.08, 0.35);
    float3 b = float3(0.10, 0.85, 0.75);
    float3 c = float3(0.95, 0.30, 0.65);
    float3 d = float3(0.30, 0.45, 1.10);
    float x = fract(t);
    return a + b * cos(2.0 * PI * (c * x + d * 0.25));
}
fragment float4 fs2_aurora(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;

    float3 ro = float3(0.0, 0.0, -3.0);
    float3 rd = normalize(float3(p, 1.4));

    float3 col = float3(0.02, 0.01, 0.03);
    float T = 1.0;

    // The absorption formula `1 - exp(-d*dt*k)` is step-size independent
    // (Beer-Lambert), so halving the step count doesn't brighten or darken
    // the volume — it only coarsens the silhouette. 28 steps already hits
    // the early-out (T < 0.02) on anything dense, so cutting from 40 saves
    // work only on thin/empty rays where coarser sampling is imperceptible.
    const int STEPS = 28;
    float tStart = 1.2, tEnd = 4.2;
    float dt = (tEnd - tStart) / float(STEPS);

    for (int i = 0; i < STEPS; i++) {
        float t = tStart + float(i) * dt;
        float3 pos = ro + rd * t;
        float d = s2_density(pos, u, nt);
        if (d > 0.01) {
            float hue = 0.5 + 0.5 * sin(pos.x * 0.6 + pos.y * 0.4 + u.time * 0.3);
            float3 em = s2_aurora(hue + pos.y * 0.1);
            float2 m = aspectCorrectedMouse(u.mouse, u.res);
            float ml = exp(-length(pos.xz - m) * 1.2);
            em += float3(1.3, 0.7, 0.4) * ml * 1.4;
            float a = 1.0 - exp(-d * dt * 2.4);
            col += T * a * em;
            T *= (1.0 - a);
            if (T < 0.02) break;
        }
    }

    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float cd = length(p - cp);
    col += u.click * float3(1.0, 0.6, 0.9) * 0.6 * exp(-cd * 2.0) * sin(cd * 20.0 - (1.0 - u.click) * 28.0);

    col = col / (1.0 + col);
    col = pow(col, float3(0.88));
    col *= 1.0 - 0.35 * length(p) * 0.6;
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 03 — Iridescent soap film
// ======================================================================
static float3 s3_thinFilm(float thickness_nm, float cosTheta) {
    float n = 1.33;
    float opd = 2.0 * n * thickness_nm * cosTheta;
    float phR = 2.0 * PI * opd / 650.0;
    float phG = 2.0 * PI * opd / 550.0;
    float phB = 2.0 * PI * opd / 450.0;
    float3 I = 0.5 + 0.5 * float3(cos(phR), cos(phG), cos(phB));
    float mgray = (I.r + I.g + I.b) / 3.0;
    I = mix(float3(mgray), I, 1.5);
    return clamp(I, 0.0, 1.0);
}
static float s3_thickness(float2 p, constant Uniforms& u, texture2d<float> nt) {
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float d = length(p - m);
    float base = 300.0;
    base += 120.0 * fbm(p * 1.5 + u.time * 0.08, nt);
    base += 60.0  * sin(p.x * 3.2 + u.time * 0.4) * sin(p.y * 2.4 - u.time * 0.3);
    base -= 220.0 * exp(-d * d * 4.0);
    base += 35.0 * sin(d * 18.0 - u.time * 4.0) * exp(-d * 1.4);
    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float cd = length(p - cp);
    base += 160.0 * u.click * sin(cd * 22.0 - (1.0 - u.click) * 30.0) * exp(-cd * 2.0);
    return clamp(base, 60.0, 620.0);
}
fragment float4 fs3_soap(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;

    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float e = 0.004;
    float d0 = length(p - m);
    float dx = length(p + float2(e, 0.0) - m);
    float dy = length(p + float2(0.0, e) - m);
    float h0 = -exp(-d0 * d0 * 4.0) * 0.35;
    float hx = -exp(-dx * dx * 4.0) * 0.35;
    float hy = -exp(-dy * dy * 4.0) * 0.35;
    float3 n = normalize(float3((h0 - hx) / e, (h0 - hy) / e, 1.0));
    float3 v = float3(0.0, 0.0, -1.0);
    float cosTheta = max(dot(-v, n), 0.05);

    float t_nm = s3_thickness(p, u, nt);
    float3 tf = s3_thinFilm(t_nm, cosTheta);

    float3 bg = float3(0.03, 0.035, 0.05);
    bg += 0.15 * fbm(p * 3.0 + u.time * 0.1, nt);
    bg *= float3(0.7, 0.8, 1.0);

    float fres = pow(1.0 - cosTheta, 2.2);
    float3 col = mix(bg, tf, 0.55 + 0.45 * fres);

    float3 L = normalize(float3(0.3, 0.6, 1.0));
    float3 r = reflect(v, n);
    float spec = pow(max(dot(r, L), 0.0), 120.0);
    col += spec * float3(1.1, 1.05, 1.0) * 0.5;

    float shim = fbm(p * 8.0 + u.time * 0.6, nt);
    col += 0.04 * shim * tf;

    float thinEdge = smoothstep(120.0, 70.0, t_nm);
    col = mix(col, float3(0.0), thinEdge * 0.8);

    col *= 1.0 - 0.25 * length(p) * 0.5;
    return float4(grain(pow(col, float3(0.95)), in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 04 — Diffraction crystal lattice
// ======================================================================
static float3 s4_palette(float t) {
    return 0.5 + 0.5 * cos(2.0 * PI * (float3(1.0) * t + float3(0.00, 0.33, 0.67)));
}
static float2 s4_fold(float2 p, float n) {
    float a = atan2(p.y, p.x);
    float r = length(p);
    float sect = 2.0 * PI / n;
    a = glmod(a, sect) - sect * 0.5;
    return float2(cos(a), sin(a)) * r;
}
static float s4_facet(float2 p, float time) {
    float s = 0.0;
    for (int i = 0; i < 4; i++) {
        float fi = float(i);
        float2 q = p * (1.0 + fi * 0.35);
        q = rot(time * 0.1 + fi * 0.7) * q;
        q = s4_fold(q, 6.0 + fi);
        float d = abs(q.x) + abs(q.y) * 0.5;
        s += smoothstep(0.9, 0.0, d) * (1.0 - fi * 0.15);
    }
    return s;
}
static float3 s4_sampleField(float2 p, float shift, constant Uniforms& u) {
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float2 dir = normalize(p - m + float2(0.0001));
    float2 q = p + dir * shift * 0.18;
    float ang = u.time * 0.15 + (m.x * 0.6 + m.y * 0.4);
    q = rot(ang) * q;
    float f = s4_facet(q, u.time);
    float ring = 0.5 + 0.5 * sin(length(q - m) * 34.0 - u.time * 2.0 + shift * 8.0);
    ring = pow(ring, 3.0);
    float2 gv = rot(u.time * 0.3) * q;
    float grat = 0.5 + 0.5 * sin(gv.x * 60.0 + shift * 6.0);
    grat = pow(grat, 6.0);
    float v = f * 0.8 + ring * 0.4 + grat * 0.25;
    float beam = exp(-length(p - m) * 1.2);
    v += beam * (0.6 + 0.4 * sin(u.time * 3.0));
    return s4_palette(v + shift) * v;
}
fragment float4 fs4_crystal(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;

    float3 col = float3(0.0);
    col.r = s4_sampleField(p, -0.6, u).r * 1.05;
    col.g = s4_sampleField(p,  0.0, u).g * 1.0;
    col.b = s4_sampleField(p,  0.6, u).b * 1.05;
    float3 mid = s4_sampleField(p, 0.3, u);
    col += mid * 0.25;

    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float cd = length(p - cp);
    col += u.click * s4_palette(cd * 2.0 + u.time) * exp(-cd * 1.5) * (0.5 + 0.5 * sin(cd * 30.0));

    col *= 1.0 - 0.28 * length(p);
    col = col / (1.0 + col * 0.7);
    col = pow(col, float3(0.9));
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 05 — Plasma silk
// ======================================================================
static float2 s5_weaveDir(float2 p) {
    float2 cell = floor(p * float2(18.0, 18.0));
    float parity = glmod(cell.x + cell.y, 2.0);
    float2 t1 = float2(1.0, 0.08);
    float2 t2 = float2(0.08, 1.0);
    return normalize(mix(t1, t2, parity));
}
static float s5_anisoSpec(float2 T, float2 L, float2 V, float sh) {
    float tl = dot(T, L);
    float tv = dot(T, V);
    float s = sqrt(max(0.0, 1.0 - tl * tl)) * sqrt(max(0.0, 1.0 - tv * tv));
    return pow(clamp(s, 0.0, 1.0), sh);
}
fragment float4 fs5_silk(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;

    float2 ps = p + float2(fbm(p * 0.8 + u.time * 0.05, nt),
                           fbm(p * 0.8 - u.time * 0.05, nt)) * 0.04;
    float2 m = aspectCorrectedMouse(u.mouse, u.res);

    float3 col = float3(0.0);
    float3 base = float3(0.09, 0.08, 0.13);
    col += base;

    float2 q = ps * 48.0;
    float weave = 0.5 + 0.5 * sin(q.x) * 0.5 + 0.5 * sin(q.y);
    col += 0.02 * weave * float3(0.9, 0.9, 1.0);

    float3 lightPos = float3(m, 0.35);
    float3 surfP = float3(ps, 0.0);
    float3 toL = lightPos - surfP;
    float dist = length(toL);
    float3 L3 = toL / dist;
    float3 V3 = normalize(float3(0.0, 0.0, 1.0) - surfP);

    float pulse = 0.8 + 0.3 * sin(u.time * 6.0) + 0.2 * sin(u.time * 13.0);
    float atten = pulse / (0.4 + dist * dist * 1.2);

    for (int i = 0; i < 3; i++) {
        float fi = float(i);
        float2 pp = ps * (1.0 + fi * 0.3);
        float cs = cos(fi * 0.6), sn = sin(fi * 0.6);
        pp = float2x2(cs, -sn, sn, cs) * pp;
        float2 T = s5_weaveDir(pp);
        float sh = 40.0 + fi * 30.0;
        float a = s5_anisoSpec(T, L3.xy, V3.xy, sh);
        float3 plasma = float3(0.8, 0.4, 1.2) * (1.0 - fi * 0.2) + float3(0.2, 0.8, 1.0) * fi * 0.25;
        col += a * plasma * atten * (1.2 - fi * 0.25);
    }

    float wrap = clamp(dot(float3(0, 0, 1), L3) * 0.5 + 0.5, 0.0, 1.0);
    col += wrap * float3(0.25, 0.20, 0.35) * atten * 0.8;

    float3 H = normalize(L3 + V3);
    float hn = max(H.z, 0.0);
    float3 sheen = 0.5 + 0.5 * cos(2.0 * PI * (float3(1.0) * hn + float3(0.0, 0.33, 0.67)));
    col += pow(hn, 8.0) * sheen * atten * 0.6;

    float core = exp(-length(p - m) * 3.0);
    col += core * float3(1.2, 0.9, 1.6) * pulse * 0.6;

    float2 rd = normalize(p - m + float2(0.0001));
    float streak = pow(max(dot(normalize(s5_weaveDir(ps)), rd), 0.0), 6.0);
    col += streak * float3(0.6, 0.4, 0.9) * atten * 0.3;

    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float cd = length(p - cp);
    col += u.click * float3(1.0, 0.7, 1.4) * exp(-cd * 2.5) * (0.6 + 0.4 * sin(cd * 18.0));

    col *= 1.0 - 0.35 * length(p) * 0.55;
    col = col / (1.0 + col * 0.8);
    col = pow(col, float3(0.92));
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 06 — Holographic foil
// ======================================================================
static float3 s6_spectrum(float t) {
    t = clamp(t, 0.0, 1.0);
    float3 c;
    c.r = smoothstep(0.0, 0.15, t) * (1.0 - smoothstep(0.55, 0.85, t));
    c.g = smoothstep(0.15, 0.45, t) * (1.0 - smoothstep(0.75, 1.0, t));
    c.b = smoothstep(0.45, 0.75, t);
    c.r += smoothstep(0.85, 1.0, t) * 0.6;
    c.b += smoothstep(0.85, 1.0, t) * 0.8;
    return c;
}
fragment float4 fs6_foil(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float2 m  = aspectCorrectedMouse(u.mouse, u.res);

    float emboss = fbm(p * 3.0, nt) * 0.3 + 0.7;

    float2 pp = p * 2.5;
    float2 tId = floor(pp);
    float2 tF  = fract(pp) - 0.5;

    float3 V = normalize(float3(-p, 2.0));
    float3 L = normalize(float3(m - p * 0.2, 1.2));
    float3 H = normalize(L + V);

    // 2×2 neighbor loop (4 taps) — the exp(-d²·2.2) Gaussian weight on
    // opposite-corner cells contributes <0.02 per tap to any given pixel,
    // so dropping the full 3×3 (9 taps) removes ~55% of the shader cost
    // with no perceptible change to the foil texture.
    float3 col = float3(0.0);
    float2 baseOff = float2(tF.x >= 0.0 ? 0.0 : -1.0,
                            tF.y >= 0.0 ? 0.0 : -1.0);
    for (int j = 0; j < 2; j++) {
        for (int i = 0; i < 2; i++) {
            float2 ot = baseOff + float2(float(i), float(j));
            float2 t = tId + ot;
            float seed = hash12(t);
            float ang = seed * PI * 2.0 + u.time * 0.08 * sign(seed - 0.5);
            float2 gd = float2(cos(ang), sin(ang));
            float2 d = tF - ot;
            float w = exp(-dot(d, d) * 2.2);

            float phase = dot(float2(H.x, H.y), float2(-gd.y, gd.x)) * 14.0 + seed * 10.0 + u.time * 0.4;
            phase += length(p - m) * 2.5 * sign(dot(p - m, gd));
            float hue = fract(phase * 0.08 + 0.5);
            float3 sp = s6_spectrum(hue);

            float ridge = abs(sin(dot(p - m, gd) * 60.0 + phase));
            float bright = pow(ridge, 3.0) * 0.6 + 0.4;
            col += sp * bright * w;
        }
    }
    col /= 1.6;

    float crumple = fbm(p * 6.0 + u.time * 0.03, nt);
    col *= emboss * (0.6 + 0.6 * crumple);

    float sp2 = exp(-length(p - m) * 2.0);
    col += sp2 * float3(1.2, 1.1, 1.0) * 0.35;

    float sparkle = pow(fract(sin(dot(floor(p * 160.0), float2(12.9898, 78.233))) * 43758.5), 64.0);
    col += sparkle * 0.8 * s6_spectrum(fract(u.time * 0.5 + length(p - m)));

    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float cd = length(p - cp);
    col += u.click * s6_spectrum(fract(cd - (1.0 - u.click) * 2.0)) * exp(-cd * 1.8) * 0.8;

    col *= 1.0 - 0.25 * length(p) * 0.5;
    col = col / (1.0 + col * 0.6);
    col = pow(col, float3(0.9));
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 07 — Ferrofluid spikes
// ======================================================================
// Heights at p, p+(e,0), p+(0,e) in one pass. Hash, mouse field and wobble
// are per-cell, so the three finite-difference taps share them and only the
// Gaussian differs — ~3× cheaper than three separate 9-cell passes. Taps use
// p's cell neighborhood (e is 1/40 of a cell, so it's the same one almost
// everywhere).
static float3 s7_spikeHeights(float2 p, float e, constant Uniforms& u) {
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float2 px = p + float2(e, 0.0), py = p + float2(0.0, e);

    float2 q = p * 6.0;
    float2 a = float2(1.0, 0.0);
    float2 b = float2(0.5, 0.866);
    float hx = dot(q, float2(1.0, -0.577));
    float hy = dot(q, float2(0.0,  1.155));
    float2 hi = floor(float2(hx, hy));
    float3 h = 0.0;
    for (int j = -1; j <= 1; j++) {
        for (int i = -1; i <= 1; i++) {
            float2 cell = hi + float2(float(i), float(j));
            float2 cp = cell.x * a + cell.y * b;
            cp = cp / 6.0;
            cp += (hash22(cell) - 0.5) * 0.08;
            float mField = exp(-length(cp - m) * 0.9);
            float sz = 0.18 * mField + 0.04;
            float amp = (0.7 + 0.3 * sin(u.time * 2.0 + hash12(cell) * 10.0))
                      * smoothstep(0.05, 0.45, mField);
            float3 d2 = float3(length_squared(p - cp), length_squared(px - cp), length_squared(py - cp));
            h = max(h, exp(-d2 / (sz * sz * 0.8)) * amp);
        }
    }
    h += 0.15 * exp(-float3(length(p - m), length(px - m), length(py - m)) * 0.9);

    float2 cp2 = aspectCorrectedMouse(u.clickPos, u.res);
    float3 cd2 = float3(length_squared(p - cp2), length_squared(px - cp2), length_squared(py - cp2));
    h -= u.click * 0.3 * exp(-cd2 * 6.0);
    return h;
}
fragment float4 fs7_ferro(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float2 m  = aspectCorrectedMouse(u.mouse, u.res);

    float e = 0.004;
    float3 hs = s7_spikeHeights(p, e, u);
    float h = hs.x;
    float3 n = normalize(float3((h - hs.y) / e, (h - hs.z) / e, 1.0));
    float3 V = float3(0.0, 0.0, -1.0);
    float3 r = reflect(V, n);

    float3 L = normalize(float3(-0.5, 0.8, 0.7));
    float3 H = normalize(L - V);
    float NdotL = max(dot(n, L), 0.0);
    float spec = pow(max(dot(n, H), 0.0), 80.0);

    float3 L2 = normalize(float3(0.6, -0.3, 0.5));
    float rim = pow(max(dot(n, L2), 0.0), 16.0);

    float3 base = float3(0.015, 0.018, 0.025);
    float f = 0.04 + 0.96 * pow(1.0 - max(dot(-V, n), 0.0), 5.0);
    float3 refl = mix(float3(0.02, 0.05, 0.12), float3(0.85, 0.9, 1.1), max(r.y, 0.0));

    float3 col = base;
    col = mix(col, refl, f * 0.6);
    col += float3(1.0, 0.95, 0.9) * spec * 1.4;
    col += float3(0.4, 0.5, 0.9) * rim * 0.4;
    col += float3(0.9, 0.8, 0.7) * NdotL * 0.15;

    col += float3(1.0, 0.9, 0.8) * smoothstep(0.25, 0.55, h) * 0.5;

    col += float3(0.3, 0.25, 0.4) * exp(-length(p - m) * 2.5) * 0.25;

    float thin = 1.0 - smoothstep(0.0, 0.12, h);
    col += thin * float3(0.12, 0.06, 0.18) * 0.3;

    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float cd = length(p - cp);
    col += u.click * float3(0.8, 0.9, 1.2) * exp(-cd * cd * 6.0) * 0.5;

    col *= 1.0 - 0.3 * length(p) * 0.5;
    col = pow(col, float3(0.92));
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 08 — Oil on water
// ======================================================================
static float3 s8_thinFilmCol(float t_nm, float cosTheta) {
    float n = 1.45;
    float opd = 2.0 * n * t_nm * cosTheta;
    float phR = 2.0 * PI * opd / 680.0;
    float phG = 2.0 * PI * opd / 545.0;
    float phB = 2.0 * PI * opd / 450.0;
    float3 I = 0.5 + 0.5 * float3(cos(phR), cos(phG), cos(phB));
    float mu = (I.r + I.g + I.b) / 3.0;
    I = mix(float3(mu), I, 1.6);
    return clamp(I, 0.0, 1.0);
}
static float s8_wave(float2 p, constant Uniforms& u, texture2d<float> nt) {
    float t = u.time;
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float d = length(p - m);

    float w = 0.0;
    w += 0.08 * sin(d * 10.0 - t * 3.0) * exp(-d * 1.0);
    w += 0.05 * sin(dot(p, float2(3.0, 2.0)) + t * 0.8);
    w += 0.04 * sin(dot(p, float2(-2.5, 3.5)) - t * 0.6);
    w += 0.03 * fbmExact(p * 2.5 + t * 0.1, nt);

    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float cd = length(p - cp);
    w += 0.15 * u.click * sin(cd * 22.0 - (1.0 - u.click) * 26.0) * exp(-cd * 1.8);
    return w;
}
fragment float4 fs8_oil(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float2 m  = aspectCorrectedMouse(u.mouse, u.res);

    float e = 0.005;
    float h  = s8_wave(p, u, nt);
    float hx = s8_wave(p + float2(e, 0.0), u, nt);
    float hy = s8_wave(p + float2(0.0, e), u, nt);
    float3 n = normalize(float3((h - hx) / e, (h - hy) / e, 1.0));
    float3 V = float3(0.0, 0.0, -1.0);
    float cosT = max(dot(-V, n), 0.05);

    float t_nm = 180.0
               + 120.0 * fbm(p * 1.2 + float2(u.time * 0.08, -u.time * 0.06), nt)
               + 160.0 * h
               + 40.0  * sin(p.x * 3.0 + u.time * 0.3);
    t_nm += 80.0 * exp(-length(p - m) * 1.5);
    t_nm = clamp(t_nm, 40.0, 520.0);

    float3 film = s8_thinFilmCol(t_nm, cosT);

    float3 refr = refract(V, n, 1.0 / 1.33);
    float tt = (-0.6) / refr.z;
    float2 wp = p + refr.xy * tt;
    float caus = pow(fbm(wp * 3.5 + u.time * 0.2, nt), 3.0) * 2.2
               + pow(abs(sin(wp.x * 7.0 + u.time * 0.8) * sin(wp.y * 6.0 - u.time * 0.6)), 5.0) * 1.5;
    float3 water = mix(float3(0.02, 0.05, 0.08), float3(0.7, 0.95, 1.2), caus) * 0.8;

    float fres = pow(1.0 - cosT, 2.0);
    float3 col = mix(water * 0.6, film, 0.55 + 0.45 * fres);
    col += water * 0.25;

    float3 L = normalize(float3(0.3, 0.6, 1.0));
    float3 H = normalize(L - V);
    col += pow(max(dot(n, H), 0.0), 160.0) * float3(1.2, 1.15, 1.0) * 0.9;

    float edge = smoothstep(60.0, 30.0, t_nm);
    col = mix(col, float3(0.02, 0.02, 0.03), edge * 0.8);

    col *= 1.0 - 0.3 * length(p) * 0.55;
    col = pow(col, float3(0.95));
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 09 — Bismuth hopper
// ======================================================================
static float s9_steps(float2 p, float time, texture2d<float> nt) {
    float2 q = p;
    q = rot(time * 0.08) * q;
    q += 0.15 * float2(fbmExact(p * 1.2, nt), fbmExact(p * 1.2 + 3.7, nt));
    float d = max(abs(q.x), abs(q.y));
    float tiers = 8.0;
    float s = floor(d * tiers);
    float inner = fract(d * tiers);
    float shelf = smoothstep(0.85, 1.0, inner);
    return s + shelf * 0.5;
}
static float s9_heightAt(float2 p, constant Uniforms& u, texture2d<float> nt) {
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float heat = exp(-length(p - m) * 1.6);
    float2 pp = p - m * heat * 0.3;
    float s = s9_steps(pp, u.time, nt);
    float h = -s * 0.08;
    h += heat * 0.25;
    return h;
}
static float3 s9_oxide(float thickness_nm) {
    float phR = 2.0 * PI * 2.0 * 1.4 * thickness_nm / 680.0;
    float phG = 2.0 * PI * 2.0 * 1.4 * thickness_nm / 550.0;
    float phB = 2.0 * PI * 2.0 * 1.4 * thickness_nm / 440.0;
    return 0.5 + 0.5 * float3(cos(phR), cos(phG), cos(phB));
}
fragment float4 fs9_bismuth(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float2 m  = aspectCorrectedMouse(u.mouse, u.res);

    float e = 0.004;
    float h  = s9_heightAt(p, u, nt);
    float hx = s9_heightAt(p + float2(e, 0.0), u, nt);
    float hy = s9_heightAt(p + float2(0.0, e), u, nt);
    float3 n = normalize(float3((h - hx) / e, (h - hy) / e, 1.0));

    float3 L = normalize(float3(0.6, 0.7, 0.4));
    float3 V = float3(0.0, 0.0, -1.0);
    float3 H = normalize(L - V);
    float NdotL = max(dot(n, L), 0.0);
    float spec = pow(max(dot(n, H), 0.0), 60.0);

    float tier = s9_steps(p, u.time, nt);
    float t_nm = 180.0 + tier * 60.0 + fbm(p * 4.0, nt) * 80.0 + exp(-length(p - m) * 1.6) * 120.0;
    float3 oxCol = s9_oxide(t_nm);

    float3 metal = float3(0.55, 0.56, 0.6);
    float oxMix = 0.7 + 0.3 * fbm(p * 5.0, nt);
    float3 base = mix(metal, oxCol, oxMix);

    float edge = smoothstep(0.3, 1.0, length(float2(h - hx, h - hy)) / e);
    float3 col = base * (0.35 + 0.75 * NdotL);
    col += spec * mix(float3(1.0), oxCol, 0.5) * 1.2;
    col += edge * oxCol * 0.4;

    float3 L2 = normalize(float3(-0.3, -0.6, 0.5));
    col += float3(0.3, 0.45, 0.7) * max(dot(n, L2), 0.0) * 0.15;

    float heat = exp(-length(p - m) * 1.8);
    col += float3(1.3, 0.4, 0.1) * heat * 0.35 * (0.7 + 0.3 * sin(u.time * 6.0));

    float cracks = smoothstep(0.45, 0.5, fract(tier * 0.5));
    col *= 1.0 - cracks * 0.25;

    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float cd = length(p - cp);
    col += u.click * s9_oxide(120.0 + cd * 600.0) * exp(-cd * 1.8) * 0.8;

    col *= 1.0 - 0.25 * length(p) * 0.55;
    col = pow(col, float3(0.92));
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 10 — Gravitational lens
// ======================================================================
static float s10_stars(float2 p, float time, texture2d<float> nt) {
    float s = 0.0;
    for (int i = 0; i < 3; i++) {
        float fi = float(i);
        float2 q = p * (3.0 + fi * 5.0);
        float2 id = floor(q); float2 f = fract(q);
        float h = hash12(id + fi * 17.3);
        if (h > 0.985 - fi * 0.005) {
            float2 c = f - 0.5;
            float br = pow(1.0 - length(c) * 2.2, 16.0);
            float tw = 0.6 + 0.4 * sin(time * 3.0 + h * 40.0);
            s += br * tw * (1.0 - fi * 0.3);
        }
    }
    s += 0.18 * pow(smoothstep(0.55, 1.0, fbm(p * 1.2 + float2(0.0, time * 0.02), nt)), 2.0);
    return s;
}
static float3 s10_starColor(float2 p, float time, texture2d<float> nt) {
    float s = s10_stars(p, time, nt);
    float t = fbm(p * 0.6, nt);
    float3 tint = mix(float3(1.1, 0.95, 0.8), float3(0.8, 0.9, 1.2), t);
    float3 milky = mix(float3(0.04, 0.03, 0.08), float3(0.35, 0.25, 0.45), fbm(p * 2.0 + float2(time * 0.01, 0.0), nt));
    return tint * s + milky * 0.15;
}
static float3 s10_disk(float2 p, float2 m, float rs, float time, texture2d<float> nt) {
    float r = length(p - m);
    float a = atan2(p.y - m.y, p.x - m.x);
    float innerR = rs * 2.2;
    float outerR = rs * 6.5;
    if (r < innerR || r > outerR) return float3(0.0);
    float ang = a + time * 0.4 / (r * r + 0.2);
    float swirl = fbm(float2(cos(ang) * r * 2.0, sin(ang) * r * 2.0) + time * 0.2, nt);
    float beam = 0.5 + 0.5 * sin(ang * 1.0);
    float temp = smoothstep(outerR, innerR, r);
    float3 hot = mix(float3(1.4, 0.4, 0.1), float3(1.5, 1.3, 0.9), temp);
    float3 c = hot * swirl * (0.5 + 1.4 * beam) * temp;
    float edge = smoothstep(innerR * 0.95, innerR * 1.05, r) * (1.0 - smoothstep(outerR * 0.85, outerR, r));
    return c * edge;
}
fragment float4 fs10_lens(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float2 m  = aspectCorrectedMouse(u.mouse, u.res);

    float rs = 0.15;
    rs *= 1.0 + u.click * 0.8;

    float2 d = p - m;
    float r = length(d);

    if (r < rs) {
        float glow = smoothstep(rs, rs * 0.9, r);
        return float4(grain(float3(glow * 0.15, glow * 0.05, 0.0), in.position, u.res, nt), 1.0);
    }

    float alpha = 2.0 * rs / r;
    alpha = min(alpha, 1.2);
    float2 sampleP = p - normalize(d) * alpha * rs * 2.5;

    float ring  = smoothstep(0.02, 0.0, abs(r - 1.5 * rs));
    float ering = smoothstep(0.05, 0.0, abs(r - 2.2 * rs)) * 0.6;

    float3 bg = s10_starColor(sampleP, u.time, nt);
    float3 dk = s10_disk(sampleP, m, rs, u.time, nt);

    float3 col = bg + dk;
    col += float3(1.3, 0.8, 0.4) * ring * 1.2;
    col += float3(0.9, 0.7, 1.0) * ering;

    float a = atan2(d.y, d.x);
    float dopp = smoothstep(-1.2, 1.2, sin(a)) * smoothstep(1.0, 3.0, 1.0 / max(r, 0.01));
    col += float3(-0.1, 0.05, 0.3) * dopp;

    col += float3(0.3, 0.15, 0.45) * exp(-r * 4.0) * 0.1;
    col *= 1.0 - 0.2 * length(p) * 0.4;
    col = col / (1.0 + col * 0.6);
    col = pow(col, float3(0.92));
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 11 — Color drift (macOS Drift-style flow-field ribbons)
// ======================================================================
// Nine layers of noise-warped ribbons, each with its own scale, drift speed
// and palette phase. The mouse is a soft attractor that bends the flow
// field toward itself — gentle enough that the ribbons feel like they're
// floating, not tethered.
static float3 s11_palette(float t) {
    return 0.55 + 0.45 * cos(2.0 * PI * (float3(1.0) * t + float3(0.10, 0.40, 0.62)));
}

fragment float4 fs11_drift(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float2 m  = aspectCorrectedMouse(u.mouse, u.res);

    float3 col = float3(0.014, 0.018, 0.028);

    // Mouse deforms the flow field; falls off with distance so the rest of
    // the screen keeps its own motion.
    float2 mouseBend = (m - p) * 0.18 * exp(-length(p - m) * 1.1);

    // Seven layers — the 8th and 9th in the original were the "far thick
    // slow" band whose brightness mix value sat below 0.23, i.e. they
    // contributed <10% of the frame's luminance despite running two full
    // fbm() calls each. Dropping them saves ≈22% of the shader's fbm
    // evaluations; the remaining 7 layers still span near-thin-fast through
    // mid-range, so the ribbon silhouette is unchanged.
    const int LAYERS = 7;
    for (int i = 0; i < LAYERS; i++) {
        float fi = float(i);
        float layer = fi / float(LAYERS - 1);     // 0 = near-thin-fast, 1 = far-thick-slow

        float speed     = mix(0.38, 0.11, layer);
        float scale     = mix(1.60, 0.55, layer);
        float thickness = mix(0.045, 0.20, layer);
        float brightness = mix(0.85, 0.18, layer);

        // Coord in this layer's frame, drifting sideways with time.
        float2 q = p * scale + float2(u.time * speed * 0.25, 0.0);
        q += mouseBend * (0.35 + 0.65 * layer);

        // Two fbm-driven warps give that glassy, fluid, non-repeating motion.
        q += 0.42 * float2(
            fbm(q * 0.55 + float2(u.time * speed, fi * 11.3), nt),
            fbm(q * 0.55 + float2(fi * 7.1, -u.time * speed), nt)
        );

        // The ribbon lives at the 0.5 iso-contour of a slowly-drifting noise
        // field — i.e. the boundary between "light" and "dark" halves of
        // an fbm, which naturally traces long smooth curves.
        float field = fbm(q * 0.40 + float2(u.time * speed * 0.10, fi), nt);
        float d = field - 0.5;

        // Gaussian cross-section for soft, filmy edges.
        float alpha = exp(-(d * d) / (thickness * thickness) * 2.2);

        // Color drifts slowly per-layer; noise breaks the banding.
        float colorT = fi * 0.11 + u.time * 0.025 + fbm(q * 0.8, nt) * 0.35;
        float3 c = s11_palette(colorT);

        col += c * alpha * brightness;
    }

    // Click releases a rainbow pulse.
    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float cd = length(p - cp);
    col += u.click * s11_palette(cd * 1.2 + u.time * 0.4) * exp(-cd * 1.8) * 0.75;

    // Gentle Reinhard tonemap + gamma.
    col = col / (1.0 + col * 0.42);
    col = pow(col, float3(0.86));

    // Subtle radial falloff so the center pops.
    col *= 1.0 - 0.28 * length(p) * 0.5;

    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 12 — Copper flow field
// ======================================================================
// Grid of oriented copper streaks aligned to a curled, slowly-evolving flow
// field. Rods are long thin capsules (rounded caps, tapered brightness
// from tail to head). A separate noise masks density so most of the frame
// stays black — only the densest regions render streaks, giving the deep
// contrast of the reference image.
//
// Base motion: a gentle global "wind" advects the noise sample, so the
// whole field slowly drifts and individual rods sway in different phases.
// The cursor adds a local counter-clockwise vortex (hand-held fan), whose
// strength falls off with distance and ramps up with mouse speed.

// Single-octave angle field with strong wind advection — the whole pattern
// drifts visibly and individual angles turn noticeably over a few seconds.
// A second fine-scale octave used to add ~±0.8π extra jitter, but one
// octave already covers the full 2π rotation range, so dropping it halves
// the angle-field cost with no perceptible change to rod orientation.
static float s12_angleField(float2 p, float time, texture2d<float> nt) {
    float2 wind = float2(0.12, 0.06);
    float2 q    = p + time * wind;
    return vnoise(q * 0.55 + float2(time * 0.11, time * 0.08), nt) * 2.0 * PI;
}

// Density mask. Two-octave fbm-style sum. A third octave used to add
// ±0.166 amplitude; removing it barely shifts the statistics (mean ≈ 0.43,
// range ≈ [0, 0.85] vs. 0.44 / 0.88) but saves one vnoise call per rod.
//
// densityBias: shader opt.x  (default 0.45)  — higher = more dark zones
static float s12_density(float2 p, float time, float densityBias, texture2d<float> nt) {
    float2 q = p * 0.45 + float2(-time * 0.040, time * 0.034);
    float d  = 0.55 * vnoise(q, nt);
    d       += 0.3025 * vnoise(q * 2.03, nt);
    return d - densityBias * 0.55;
}

// Per-rod sway — faster phase and slightly larger amplitude than before
// so rods actively flutter, not just rotate.
static float2 s12_rodWobble(float2 cellHash, float2 seedG, float time) {
    return float2(
        sin(time * 0.85 + cellHash.x * 6.2831853 + seedG.y * 0.30),
        cos(time * 0.72 + cellHash.y * 6.2831853 + seedG.x * 0.30)
    ) * 0.14;
}

// Rods are drawn as instanced quads, one per grid cell, additively into an
// r16Float accumulation texture (pass 1), which fs12_flowfield then maps
// through the palette (pass 2). Each covered pixel pays for one capsule test
// per rod that actually touches it, instead of every pixel testing all nine
// neighboring cells — about 1/20 of the fragment work at default settings.
//
// Options consumed from uniform `opt`:
//   opt.x = density bias     (0..1, default 0.40)  — higher = more dark
//   opt.y = rod length       (0..1, default 1.00)  — mapped to halfL
//   opt.z = swirl/curl amt   (0..1, default 1.00)  — scales angle-field
//   opt.w = wind speed       (0..1, default 0.70)  — scales time drift
constant float S12_SCALE = 30.0;   // grid cells per unit of p; Renderer sizes the instance grid from it
constant float S12_RAD   = 0.075;  // rod half-width, in cells

struct RodOut {
    float4 position [[position]];
    float2 local;              // (along, across) the rod axis, in cells, from the seed
    float  weight [[flat]];    // density fade for the whole rod
};

// grid = (first cell x, first cell y, cells per row, unused)
vertex RodOut vs12_rod(uint vid [[vertex_id]], uint iid [[instance_id]],
                       constant Uniforms& u [[buffer(0)]],
                       constant int4& grid [[buffer(1)]],
                       texture2d<float> nt [[texture(0)]]) {
    float2 cellId = float2(grid.x + int(iid) % grid.z, grid.y + int(iid) / grid.z);
    float timeScaled = u.time * (0.6 + u.opt.w * 1.4);
    float halfL = mix(0.40, 1.10, u.opt.y);
    float2 mouseW = aspectCorrectedMouse(u.mouse, u.res);

    float2 rand   = hash22(cellId);
    float2 seedG  = cellId + 0.5 + (rand - 0.5) * 0.55;
    seedG        += s12_rodWobble(rand, seedG, timeScaled);
    float2 seedW  = seedG / S12_SCALE;

    // Density sampled at the seed: rods fade or vanish as a whole.
    float mDist   = length(seedW - mouseW);
    float mPull   = u.mouseEffects * exp(-mDist * 1.2);
    float dens    = s12_density(seedW, timeScaled, u.opt.x, nt) + 0.70 * mPull;

    // Angle field. At swirl=0, rods align to a constant wind direction; at
    // swirl=1, the full curled noise field takes over.
    float ang     = s12_angleField(seedW, timeScaled, nt);
    ang           = mix(0.35, ang, clamp(0.10 + u.opt.z * 0.95, 0.0, 1.0));
    float2 dir    = float2(cos(ang), sin(ang));

    // Cursor vortex — only when mouse effects are on and the pull is
    // strong enough to matter (exp(-1.2 × 3.2) ≈ 0.021).
    if (u.mouseEffects > 0.5 && mPull > 0.02) {
        float2 radial = (seedW - mouseW) / max(mDist, 0.0001);
        float2 swirl  = float2(-radial.y, radial.x);
        float swirlStrength = mPull * (0.75 + min(length(u.mouseV) * 22.0, 1.5));
        dir           = normalize(mix(dir, swirl, clamp(swirlStrength, 0.0, 1.0)));
    }

    // Triangle-strip corner of the capsule's bounding box.
    float2 local = float2((vid & 1) ? 1.0 : -1.0, (vid & 2) ? 1.0 : -1.0)
                 * float2(halfL + S12_RAD, S12_RAD);
    float2 p = (seedG + dir * local.x + float2(-dir.y, dir.x) * local.y) / S12_SCALE;

    RodOut o;
    // Rods in low-density regions collapse off-screen and are never rasterised.
    o.position = dens < 0.12 ? float4(-2.0, -2.0, 0.0, 1.0)
                             : float4(p.x * u.res.y / u.res.x, p.y, 0.0, 1.0);
    o.local    = local;
    o.weight   = smoothstep(0.08, 0.50, dens);
    return o;
}

fragment float fs12_rod(RodOut in [[stage_in]], constant Uniforms& u [[buffer(0)]]) {
    float halfL = mix(0.40, 1.10, u.opt.y);
    float al    = in.local.x, pe = in.local.y;
    float dEnd  = abs(al) - halfL;
    float dSeg  = (dEnd > 0.0) ? length(float2(dEnd, pe)) : abs(pe);
    float alpha = 1.0 - smoothstep(S12_RAD * 0.25, S12_RAD, dSeg);
    // Head-to-tail taper: tail fades, head stays bright.
    alpha      *= smoothstep(-0.18, 0.75, (al + halfL) / (2.0 * halfL));
    return alpha * in.weight;
}

fragment float4 fs12_flowfield(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]],
                            texture2d<float> rods [[texture(1)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float total = rods.read(uint2(in.position.xy)).r;

    // User-configurable 3-stop palette. Boost past 1.0 so near-white stops
    // keep pop through the tonemap below.
    float3 black  = float3(0.0);
    float3 shadow = u.col0.xyz * 1.15;
    float3 mid    = u.col1.xyz * 1.30;
    float3 hot    = u.col2.xyz * 1.45;

    float3 col = mix(black,  shadow, smoothstep(0.06, 0.28, total));
    col        = mix(col,    mid,    smoothstep(0.30, 0.75, total));
    col        = mix(col,    hot,    smoothstep(0.95, 1.45, total));

    // Click shockwave uses the mid stop so it reads as part of the palette.
    float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
    float  cd = length(p - cp);
    float  ringT = u.click * 2.4;
    col += u.click * mid * exp(-abs(cd - (1.0 - u.click) * ringT) * 3.0) * 0.7;

    // Softer Reinhard — preserves more of the bright mid-range without
    // letting the hot band clip to white.
    col = col / (1.0 + col * 0.18);
    col = pow(col, float3(0.95));

    // Softer vignette so corners don't go pitch-black.
    col *= 1.0 - 0.22 * length(p) * 0.40;

    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// Shared by the pre-pass shaders below (13–22 were designed to fit a
// ~0.15 ms/frame budget on a 16" MBP at 1 px/pt; see `--bench`).
// ======================================================================
constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);

// Phosphor persistence: drawn over the accumulation texture with blend
// factors (zero, blendColor), so it scales what's there by the renderer's
// per-frame decay without reading it here.
fragment float fs_fade(VSOut in [[stage_in]]) { return 0.0; }

static inline float3 s_tonemap(float3 col, float k, float gamma) {
    col = col / (1.0 + col * k);
    return pow(max(col, 0.0), float3(gamma));
}

// ======================================================================
// SHADER 13 — Ripple tank interference
// ======================================================================
// Three dippers (plus the cursor) drive circular waves of one wavelength, so
// the surface is a plain sum of sines and its slope comes analytically from
// the same terms — a few sin/cos per pixel, no noise. Crests focus the
// overhead light into bright lines (the tank's shadowgraph); the floor grid
// is displaced by the slope.
static float s13_source(float2 p, float2 s, float phase, float amp, float t, thread float2& grad) {
    float2 d = p - s;
    float r = length(d) + 1e-4;
    float a = amp / sqrt(1.0 + 5.0 * r);
    float w = 40.0 * r - 3.0 * t + phase;
    grad += a * 40.0 * cos(w) * d / r;
    return a * sin(w);
}
fragment float4 fs13_ripple(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t   = u.time;

    float2 g = 0.0;
    float h = 0.0;
    for (int i = 0; i < 3; i++) {
        float fi = float(i);
        float2 s = float2(0.8 * cos(t * 0.045 + fi * 2.094), 0.55 * sin(t * 0.031 + fi * 2.094 + 0.6));
        h += s13_source(p, s, fi * 1.7, 0.36, t, g);
    }
    h += s13_source(p, aspectCorrectedMouse(u.mouse, u.res), 0.0, 0.36 * u.mouseEffects, t, g);

    // Dropped stone: a wave packet riding outward as the click decays.
    float cr = length(p - aspectCorrectedMouse(u.clickPos, u.res)) - (1.0 - u.click) * 1.8;
    h += 0.9 * u.click * exp(-cr * cr * 50.0) * sin(cr * 40.0);

    float crest = pow(saturate(0.55 + 0.8 * h), 5.0);       // crests converge light into lines
    float2 gl = abs(fract((p + g * 0.0015) * 6.0) - 0.5);   // floor tiles, refracted
    float grid = smoothstep(0.485, 0.5, max(gl.x, gl.y));

    float3 col = float3(0.008, 0.035, 0.05) + float3(0.04, 0.11, 0.13) * saturate(0.5 + 0.5 * h);
    col += float3(0.35, 0.88, 1.0) * crest * 1.6;
    col += float3(0.55, 0.85, 1.0) * grid * 0.035;
    col *= 1.0 - 0.15 * length(p);
    return float4(grain(s_tonemap(col, 0.55, 0.95), in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 14 — Topographic contours
// ======================================================================
// Four noise octaves of terrain, surveyed as isolines held at a fixed share of
// the screen height with fwidth(). Below sea level the lines turn to soundings.
// Exact noise: the fast path's 8-bit filter weights step the height every few
// pixels at native resolution, and fwidth() turns those steps into ragged lines.
static float s14_height(float2 p, constant Uniforms& u, texture2d<float> nt) {
    float t = u.time * 0.012;
    float h = 0.52 * vnoiseExact(p * 0.85 + float2(t, -0.6 * t), nt)
            + 0.26 * vnoiseExact(p * 1.9 + float2(-0.8 * t, 0.5 * t) + 7.3, nt)
            + 0.13 * vnoiseExact(p * 4.1 + float2(1.3 * t, t) + 3.1, nt)
            + 0.07 * vnoiseExact(p * 8.7 + 11.9, nt);
    h += 0.42 * u.mouseEffects * exp(-length_squared(p - aspectCorrectedMouse(u.mouse, u.res)) * 5.0);
    // Meteor: a crater that opens and heals as the click decays.
    float cd = length(p - aspectCorrectedMouse(u.clickPos, u.res));
    float cr = 0.03 + 0.15 * sqrt(1.0 - u.click);
    h += u.click * (-0.3 * exp(-cd * cd / (cr * cr)) + 0.1 * exp(-(cd - cr) * (cd - cr) * 500.0));
    return h;
}
fragment float4 fs14_contour(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                             texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float h = s14_height(p, u, nt);

    // Line widths were tuned in pixels at 1340 px of screen height; scale them
    // with the height so the ink weight is the same at every resolution.
    float wpx = max(1.0, u.res.y / 1340.0);
    float L  = h * 22.0;                                     // 22 isolines per unit
    float aa = max(fwidth(L), 1e-4) * wpx;
    float line  = saturate(1.0 - (0.5 - abs(fract(L) - 0.5)) / (aa * 1.1));
    float index = saturate(1.0 - (0.5 - abs(fract(L / 5.0) - 0.5)) * 5.0 / (aa * 1.9));

    const float sea = 0.36;
    float hAA  = max(fwidth(h), 1e-4);
    float land = smoothstep(sea - hAA, sea + hAA, h);
    float coast = saturate(1.0 - abs(h - sea) / (hAA * wpx * 1.4));

    // Hillshade from the screen-space slope (2×2-quad granularity is fine for
    // a shade this soft).
    float2 slope = float2(dfdx(h), -dfdy(h)) * u.res.y * 0.5;
    float shade = 0.85 + 0.35 * dot(normalize(float3(-slope * 0.12, 1.0)), normalize(float3(-0.6, 0.7, 0.6)));

    float3 ground = mix(float3(0.060, 0.072, 0.064), float3(0.15, 0.13, 0.095), smoothstep(sea, 0.95, h));
    float3 water  = mix(float3(0.016, 0.040, 0.075), float3(0.035, 0.085, 0.13), smoothstep(0.0, sea, h));
    float3 col = mix(water, ground * shade, land);

    float3 ink = mix(float3(0.45, 0.70, 0.90), mix(float3(0.84, 0.79, 0.66), float3(1.0, 0.78, 0.45),
                                                   smoothstep(0.7, 1.05, h)), land);
    col = mix(col, ink, max(line * mix(0.18, 0.36, land), index * mix(0.35, 0.75, land)));
    col = mix(col, float3(0.92, 0.88, 0.76), coast * 0.8);
    col *= 1.0 - 0.18 * length(p) * 0.5;
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 15 — Suminagashi marbling
// ======================================================================
// Mathematical marbling (Jaffer & Lu): an ink drop of radius R at c pushes
// every point outward to c + d·sqrt(1 + R²/|d|²). Drops land in bursts of
// nine at one spot, alternating ink and clear water. Equal drops at one
// center just nest, so a whole burst unwinds in a single step (its total
// area) and its rings follow from r² alone — ten bursts, back to front,
// compositing each one's ink, with no stored state.
constant int   S15_BURSTS = 10;
constant float S15_PER    = 9.0;           // drops per burst
constant float S15_PERIOD = 0.9;           // seconds between drops
constant float S15_R0     = 0.095;         // one drop's radius
constant float3 S15_WATER = float3(0.030, 0.038, 0.055);

static float3 s15_ink(float b, float k) {      // burst b, drop k (0 = first to land)
    if (glmod(k, 2.0) == 1.0) return S15_WATER;
    float c = glmod(b * 2.0 + floor(k * 0.5), 3.0);
    return c < 1.0 ? float3(0.86, 0.83, 0.76)               // rice-paper white
         : c < 2.0 ? float3(0.20, 0.30, 0.62)               // indigo
                   : float3(0.74, 0.25, 0.15);              // bengara red
}
// Burst n (0 = newest): scene[n] = (center, total area, drops landed),
// scene[16 + n] = (newest drop's growth, burst id).
kernel void setup_fs15_marble(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                              uint n [[thread_position_in_grid]]) {
    if (n >= uint(S15_BURSTS)) return;
    float t = u.time, aspect = u.res.x / u.res.y;
    float b = floor(t / (S15_PER * S15_PERIOD)) - float(n);
    float since = t / S15_PERIOD - b * S15_PER;             // drops landed so far
    float landed = min(floor(since) + 1.0, S15_PER);
    float grow = since < S15_PER ? 1.0 - pow(1.0 - saturate(fract(since) / 0.75), 3.0) : 1.0;
    // The pouring spot wanders, so each burst lands beside the last few and shoulders them aside.
    float2 c = float2(aspect * 0.62 * sin(b * 0.83 + 1.3), 0.62 * sin(b * 1.31))
             + (float2(hash12(float2(b, 3.7)), hash12(float2(b, 8.1))) - 0.5) * 0.3;
    scene[n] = float4(c, (landed - 1.0 + grow) * S15_R0 * S15_R0, landed);
    scene[16 + n] = float4(grow, b, 0.0, 0.0);
}
fragment float4 fs15_marble(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            constant float4* scene [[buffer(1)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float aspect = u.res.x / u.res.y;
    float t = u.time;

    // The water slowly turns, and the cursor drags the surface the way it moves.
    float2 q = rot(0.35 * sin(t * 0.06) * exp(-dot(p, p) * 0.7)) * p;
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float2 vel = u.mouseV * float2(2.0 * aspect, 2.0) / max(u.dt, 1e-3);
    q -= u.mouseEffects * clamp(vel, -3.0, 3.0) * 0.05 * exp(-length_squared(p - m) * 20.0);

    float pix = 2.0 / u.res.y;
    float stretch = 1.0;                    // radial stretch picked up while unwinding
    float3 col = 0.0;
    float rem = 1.0;
    const float a0 = S15_R0 * S15_R0;       // one drop's area, in r² units

    // A click is the newest drop: it swells, then relaxes away.
    {
        float Rc = u.click * (1.0 - u.click) * 0.8;
        float2 cp = aspectCorrectedMouse(u.clickPos, u.res);
        float2 d = q - cp;
        float r = length(d) + 1e-5;
        float inside = smoothstep(Rc + pix, Rc - pix, r);
        col += inside * float3(0.95, 0.55, 0.30);
        rem = 1.0 - inside;
        q = cp + d * sqrt(max(1.0 - Rc * Rc / (r * r), 0.0));
    }

    for (int n = 0; n < S15_BURSTS && rem > 0.01; n++) {
        float4 B = scene[n];                                 // center, total area, drops landed
        float2 c = B.xy;
        float A = B.z, landed = B.w;
        float grow = scene[16 + n].x, b = scene[16 + n].y;
        float2 d = q - c;
        float r2 = dot(d, d) + 1e-10;
        float r = sqrt(r2);
        float aa = pix * stretch;
        float inside = smoothstep(sqrt(A) + aa, sqrt(A) - aa, r);
        if (inside > 0.0) {
            // Rings by area: the newest drop is the center disc, older ones
            // nest outward, one drop's area each.
            float x = (r2 - grow * a0) / a0;
            float k = x < 0.0 ? landed - 1.0 : landed - 2.0 - floor(x);
            float f = fract(x);
            float edge = aa * 2.0 * r / a0;                  // one pixel, in x units
            float3 ring = s15_ink(b, k);
            float3 other = s15_ink(b, k + 1.0);              // inks alternate with water
            float w = x < 0.0 ? 0.0 : 0.5 * saturate(1.0 - min(f, 1.0 - f) / max(edge, 1e-4));
            float3 ink = mix(ring, other, w);
            ink = mix(ink, S15_WATER, smoothstep(0.6, 1.0, float(n) / float(S15_BURSTS)));
            col += rem * inside * ink;
            rem *= 1.0 - inside;
        }
        float r0 = sqrt(max(r2 - A, 1e-10));                 // undo the burst
        stretch = min(stretch * r / r0, 60.0);
        q = c + d * (r0 / r);
    }
    col += rem * S15_WATER;
    col *= 1.0 - 0.2 * length(p) * 0.5;
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 16 — Lava lamp wax
// ======================================================================
// Wax rides a convection cycle: blobs bulge out of a molten pool over the
// bulb, rise while hot (stretched by the climb), cool and linger near the top,
// then sink back and melt in, merging and splitting as their paths cross. The
// field is f = Σ r²/|d|² plus the pool's r²/dy². setup_fs16_lava places the
// wax once per frame and keeps its own clock in scene[63], so the Flow slider
// changes speed without the blobs jumping. The pixel loop sums f, its gradient
// and a field-weighted temperature in one pass; the dome normal comes from
// h = √(1 − 1/f), which is an exact hemisphere for a lone blob.
// opt = (flow, wax amount, blob size, glow); col0 solvent, col1 wax, col2 glow.
// scene[0] = (term count, clock), scene[1+k] = (center, r², 1/stretch),
// scene[33+k].x = temperature, scene[63] = (whole seconds, tag, fraction).
constant int   S16_BLOBS = 14;                 // at full wax
constant float S16_TAG   = 16.0625;
constant float S16_W     = 2.0 * PI / 3600.0;  // every motion repeats on the hour-long clock wrap
kernel void setup_fs16_lava(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                            uint i [[thread_position_in_grid]]) {
    // Clock as whole seconds + fraction, wrapped hourly: float stays exact for days.
    float4 st = scene[63];
    bool ok = st.y == S16_TAG;
    float lo = (ok ? st.z : 0.0) + u.dt * exp2((u.opt.x - 0.4) * 3.5);
    float hi = glmod((ok ? st.x : 0.0) + floor(lo), 3600.0);
    lo = fract(lo);
    float clock = hi + lo;
    threadgroup_barrier(mem_flags::mem_device);         // everyone has read scene[63]

    float waxN = mix(4.0, float(S16_BLOBS), u.opt.y);
    float size = mix(0.7, 1.4, u.opt.z);
    if (i == 0) {
        scene[63] = float4(hi, S16_TAG, lo, 0.0);
        scene[0] = float4(2.0 + ceil(waxN), clock, 0.0, 0.0);
    }
    if (i >= uint(2 + S16_BLOBS)) return;
    float aspect = u.res.x / u.res.y;
    float2 c; float r, st2 = 1.0, T = 1.0;
    if (i == 0) {                       // the heating coil: wax gathers at the cursor
        c = aspectCorrectedMouse(u.mouse, u.res);
        r = 0.085 * size * u.mouseEffects;
    } else if (i == 1) {                // a calved bubble rising from the click
        c = aspectCorrectedMouse(u.clickPos, u.res) + float2(0.0, (1.0 - u.click) * 1.1);
        r = 0.12 * size * sqrt(u.click);
    } else {
        float j = float(i - 2);
        float h1 = hash12(float2(j, 4.2)), h2 = hash12(float2(j, 8.1)), h3 = hash12(float2(j, 1.7));
        // One lap every 38–56 s: a brisk hot climb (40%), a slow cool sink (60%).
        float ph = fract(clock * (64.0 + floor(h1 * 31.0)) / 3600.0 + h2);
        float q = ph < 0.4 ? ph * 1.25 : 0.5 + (ph - 0.4) * (0.5 / 0.6);
        float s = 0.5 - 0.5 * cos(2.0 * PI * q);
        s = mix(s, s * s * (3.0 - 2.0 * s), 0.6);         // dwell in the pool and under the cap
        c.y = mix(-1.22, 0.45 + 0.6 * h3, s);
        c.x = (fract(j * 0.618034 + 0.13) * 2.0 - 1.0) * aspect * 0.8
            + 0.25 * sin(clock * S16_W * (5.0 + floor(h3 * 5.0)) + h1 * 6.28)
            + 0.05 * sin(4.0 * PI * q + j);
        float climb = abs(sin(2.0 * PI * q));
        T = 0.5 + 0.5 * cos(2.0 * PI * (q - 0.12));        // hottest just after leaving the pool
        st2 = 1.0 + climb * (q < 0.5 ? 0.45 : 0.2);         // stretched by the climb
        r = (0.10 + 0.075 * h2) * size * (0.9 + 0.15 * T) * saturate(waxN - j);
    }
    scene[1 + i]  = float4(c, r * r, 1.0 / st2);
    scene[33 + i] = float4(T, 0.0, 0.0, 0.0);
}
fragment float4 fs16_lava(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                          constant float4* scene [[buffer(1)]],
                          texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float4 hd = scene[0];
    int n = int(hd.x);
    float glow = mix(0.25, 1.75, u.opt.w);

    // The pool: molten wax lying over the bulb, its surface slowly heaving.
    float py = p.y + 1.14 - 0.035 * sin(p.x * 2.3 + hd.y * S16_W * 120.0) - 0.02 * sin(p.x * 5.1 - hd.y * S16_W * 77.0);
    py = max(py, 0.02);
    float f = 0.028 / (py * py);
    float Tw = 0.7 * f;
    float2 g = float2(0.0, -2.0 * f / py);
    for (int k = 1; k <= n; k++) {
        float4 b = scene[k];
        float2 d = p - b.xy;
        d.y *= b.w;
        float inv = 1.0 / (dot(d, d) + 1e-4);
        float kk = b.z * inv;
        f += kk;
        Tw += kk * scene[32 + k].x;
        g -= (2.0 * kk * inv) * float2(d.x, d.y * b.w);
    }
    float T = Tw / f;

    // Edge AA from the analytic gradient: f's change across one pixel.
    float aa = length(g) * (1.5 / u.res.y) + 1e-4;
    float body = smoothstep(1.0 - aa, 1.0 + aa, f);

    // Lamp light: the bulb under the glass, fading upward.
    float bulb = exp(-(p.y + 1.0) * 1.25) * (1.0 - 0.1 * p.x * p.x);

    // Wax: dome normal, lit through from below; thin edges and hot wax glow.
    float h = sqrt(max(1.0 - 1.0 / f, 1e-3));
    float3 nrm = normalize(float3(g * (-0.07 / (h * f * f)), 1.0));
    float wrap = saturate((dot(nrm, float3(0.0, -0.8, 0.6)) + 0.5) / 1.5);
    float spec = saturate(dot(nrm, float3(-0.28, 0.34, 0.9)));            // soft sheen from the room, upper left
    spec *= spec; spec *= spec; spec *= spec; spec *= spec;
    float thin = (1.0 - h) * (1.0 - h);
    float3 wax = u.col1.rgb * (0.3 + 0.8 * wrap) * (0.55 + 0.6 * bulb + 0.3 * T);
    wax = mix(wax, u.col2.rgb, saturate(0.35 * T * T * glow));
    wax += u.col2.rgb * thin * (0.25 + 0.6 * T) * glow;
    wax += spec * 0.16;

    // Solvent: tinted by the bulb, with the wax's glow scattered around it.
    float3 liquid = u.col0.rgb * (0.22 + 0.95 * bulb * glow);
    liquid += u.col2.rgb * smoothstep(0.2, 1.0, f) * (0.06 + 0.22 * T) * glow;

    float3 col = mix(liquid, wax, body);
    col *= 1.25 - 0.11 * length(p);                     // exposure and vignette
    return float4(grain(col / (1.0 + 0.35 * col), in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 17 — Spiral galaxy
// ======================================================================
// Arms are a log-spiral density wave in closed form (rotating rigidly, as
// density waves do — no winding up over hours); one fast noise sample adds
// star-forming knots, and the background stars are one cell per layer.
static float3 s17_stars(float2 p, float t) {
    float3 s = 0.0;
    for (int l = 0; l < 2; l++) {
        float2 q = p * (16.0 + 22.0 * float(l)) + float(l) * 31.7;
        float2 id = floor(q);
        float h = hash12(id);
        if (h > 0.92) {
            float2 o = float2(hash12(id + 7.1), hash12(id + 3.3)) * 0.6 + 0.2;
            float d2 = length_squared(fract(q) - o);
            float tw = 0.7 + 0.3 * sin(t * 1.7 + h * 60.0);
            s += mix(float3(0.7, 0.8, 1.0), float3(1.0, 0.85, 0.65), fract(h * 37.0))
               * exp(-d2 * 900.0) * tw * (1.0 - 0.4 * float(l));
        }
    }
    return s;
}
fragment float4 fs17_galaxy(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time;

    // The cursor tilts and turns the disk.
    float2 mo = (u.mouse - 0.5) * u.mouseEffects;
    float2 q = rot(0.45 + mo.x * 1.4) * p * 0.62;
    q.y /= max(cos(0.85 + mo.y * 0.9), 0.2);
    float r = length(q);
    float spin = t * 0.025;
    float psi = 2.0 * (atan2(q.y, q.x) - spin) - log(r + 1e-3) * 4.4;

    float arm  = pow(0.5 + 0.5 * cos(psi), 3.0);
    float dust = pow(0.5 + 0.5 * cos(psi + 0.9), 10.0) * smoothstep(0.05, 0.25, r);
    float disk = exp(-r * 3.0);
    float2 qk = rot(spin + 0.6) * q;
    float knots = smoothstep(0.66, 0.9, 0.6 * vnoise(qk * 13.0, nt) + 0.4 * vnoise(rot(1.1) * qk * 29.0 + 5.0, nt))
                * smoothstep(0.3, 0.85, arm);

    float3 col = float3(0.42, 0.58, 1.0) * disk * (0.22 + 1.5 * arm);
    col += float3(1.0, 0.38, 0.62) * knots * disk * 2.6;
    col *= 1.0 - 0.75 * dust;
    col += float3(1.0, 0.82, 0.56) * (exp(-r * r * 60.0) * 2.2 + exp(-r * 9.0) * 0.45);   // bulge
    col += float3(0.14, 0.11, 0.24) * exp(-r * 1.3) * 0.3;                                // halo
    col += s17_stars(p, t) * saturate(1.0 - disk * 2.5);

    // Supernova: a flare with diffraction spikes, fading with the click.
    float2 d = p - aspectCorrectedMouse(u.clickPos, u.res);
    float2 ad = abs(d);
    col += u.click * float3(1.0, 0.92, 0.82) * (exp(-dot(d, d) * 900.0) * 4.0
         + (exp(-ad.x * 70.0 - ad.y * 2.5) + exp(-ad.y * 70.0 - ad.x * 2.5)) * 0.7);

    col *= 1.0 - 0.12 * length(p);
    return float4(grain(s_tonemap(col, 0.6, 0.9), in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 18 — Halftone tide
// ======================================================================
// Three rotated dot screens (R, G, B) over a rolling swell. Each pixel looks
// at one cell per screen and evaluates the swell at that cell's center, so
// every dot is a clean disc and dots never need their neighbors.
static float s18_swell(float2 p, constant Uniforms& u, texture2d<float> nt, float shift) {
    float t = u.time;
    float v = 0.5 + 0.28 * sin(p.x * 1.7 + t * 0.5 + shift + 1.2 * sin(p.y * 1.3 - t * 0.29));
    v += 0.24 * (vnoise(p * 1.4 + float2(t * 0.05, -t * 0.035) + shift, nt) - 0.5);
    v += 0.55 * u.mouseEffects * exp(-length_squared(p - aspectCorrectedMouse(u.mouse, u.res)) * 7.0);
    float cd = length(p - aspectCorrectedMouse(u.clickPos, u.res)) - (1.0 - u.click) * 1.5;
    v += 0.6 * u.click * exp(-cd * cd * 40.0);
    return saturate(v);
}
fragment float4 fs18_halftone(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                              texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    const float cell = 1.0 / 24.0;
    float aa = 2.0 / (u.res.y * cell);                      // one pixel, in cell units

    float3 col = float3(0.022, 0.022, 0.028);
    for (int c = 0; c < 3; c++) {
        float a = 0.26 + 0.52 * float(c);                   // 15°, 45°, 75°
        float2x2 R = rot(a);
        float2 q = R * p / cell;
        float2 id = floor(q) + 0.5;
        float v = s18_swell(transpose(R) * (id * cell), u, nt, float(c) * 0.35);
        float dotMask = smoothstep(0.5 * sqrt(v) + aa, 0.5 * sqrt(v) - aa, length(q - id));
        col += (c == 0 ? float3(1.0, 0.22, 0.30) : c == 1 ? float3(0.15, 0.95, 0.55) : float3(0.22, 0.42, 1.0))
             * dotMask * 0.85;
    }
    col *= 1.0 - 0.15 * length(p) * 0.5;
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 19 — Stained glass
// ======================================================================
// One 3×3 Voronoi search gives the nearest and second-nearest seeds; their
// distance gap is the lead came. Color, texture and light are per pane.
// sin(2πx) to within ~5%, without a transcendental — plenty for a wobble.
static inline float2 s_psin(float2 x) { float2 s = fract(x) - 0.5; return -8.0 * s * (1.0 - 2.0 * abs(s)); }

constant float3 S19_PANES[6] = {
    float3(0.78, 0.06, 0.10), float3(0.07, 0.20, 0.78), float3(0.04, 0.55, 0.24),
    float3(0.92, 0.55, 0.06), float3(0.46, 0.10, 0.66), float3(0.70, 0.74, 0.66),
};
fragment float4 fs19_glass(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                           texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    const float scale = 4.2;
    float2 q = p * scale;
    float2 n = floor(q), f = fract(q);

    float d1 = 8.0, d2 = 8.0;
    float2 id = 0.0, seed = 0.0;
    for (int j = -1; j <= 1; j++) {
        for (int i = -1; i <= 1; i++) {
            float2 g = float2(float(i), float(j));
            float3 h3 = fract(float3((n + g).xyx) * float3(0.1031, 0.1030, 0.0973));
            h3 += dot(h3, h3.yzx + 33.33);
            float2 o = 0.5 + 0.38 * s_psin(u.time * 0.016 + fract((h3.xx + h3.yz) * h3.zy));
            float2 r = g + o - f;
            float d = dot(r, r);
            if (d < d1) { d2 = d1; d1 = d; id = n + g; seed = n + g + o; }
            else if (d < d2) { d2 = d; }
        }
    }
    float gap = sqrt(d2) - sqrt(d1);                        // 0 on a seam
    float px  = scale * 2.0 / u.res.y;
    float lead = 1.0 - smoothstep(0.06, 0.06 + 2.0 * px, gap);

    float h = hash12(id * 1.37 + 0.5);
    float3 pane = S19_PANES[int(h * 5.999)] * (0.7 + 0.55 * fract(h * 17.0));
    float streaks = vnoise(q * float2(6.0, 1.4) + id * 3.1, nt);     // cathedral-glass ripple

    // The sun behind the window sits at the cursor (or upper right).
    float aspect = u.res.x / u.res.y;
    float2 sun = mix(float2(0.55 * aspect, 0.5), aspectCorrectedMouse(u.mouse, u.res), u.mouseEffects);
    float light = 0.26 + 1.7 * exp(-length_squared(p - sun) * 2.2);
    // Click: a pulse of light runs pane to pane, keyed on each pane's seed.
    float cd = length(seed / scale - aspectCorrectedMouse(u.clickPos, u.res)) - (1.0 - u.click) * 2.2;
    light += 1.6 * u.click * exp(-cd * cd * 10.0);

    float3 col = pane * light * (0.82 + 0.35 * streaks);
    col *= 0.6 + 0.4 * smoothstep(0.0, 0.35, gap);          // darker toward the leading
    col = mix(col, float3(0.022, 0.022, 0.026), lead);
    col += float3(1.0, 0.85, 0.6) * exp(-length(p - sun) * 2.6) * 0.12;
    col *= 1.0 - 0.15 * length(p) * 0.5;
    return float4(grain(s_tonemap(col, 0.4, 0.95), in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 20 — Synchronous fireflies
// ======================================================================
// 480 instanced glow sprites summed into the accumulation texture. Fireflies
// between flashes collapse off-screen, so only the lit ones cost fragments.
// Flash trains (five pulses, then dark) drift in and out of step across the
// swarm, like Photinus carolinus.
struct FlyOut {
    float4 position [[position]];
    float2 local;                       // -1..1 across the sprite
    float  brightness [[flat]];
};
vertex FlyOut vs20_fly(uint vid [[vertex_id]], uint iid [[instance_id]],
                       constant Uniforms& u [[buffer(0)]]) {
    float i = float(iid);
    float aspect = u.res.x / u.res.y;
    float t = u.time;
    float h1 = hash12(float2(i, 1.7)), h2 = hash12(float2(i, 5.3));
    float h3 = hash12(float2(i, 9.1)), h4 = hash12(float2(i, 2.9));
    float depth = 0.35 + 0.65 * h3;                         // 1 = near

    // Home over the meadow (denser near the grass), slow wander and bob.
    float2 pos = float2((h1 * 2.0 - 1.0) * aspect * 1.08, mix(-0.92, 0.45, h2 * h2));
    pos.x += 0.22 * sin(t * (0.05 + 0.04 * h4) + h1 * 40.0) + 0.05 * sin(t * 0.33 + h2 * 20.0);
    pos.y += 0.07 * sin(t * (0.09 + 0.05 * h1) + h3 * 30.0) + 0.02 * sin(t * 1.1 + h4 * 50.0);
    float2 dm = aspectCorrectedMouse(u.mouse, u.res) - pos;     // drawn to the cursor
    pos += dm * 0.45 * u.mouseEffects * exp(-dot(dm, dm) * 3.0);

    // Five pulses over 2.2 s every 5.2 s; `sync` slowly pulls the phases together.
    float sync = smoothstep(0.15, 0.85, 0.5 + 0.5 * sin(t * 0.04));
    float tau = glmod(t + mix(h4, 0.0, sync) * 4.6 + h1 * 0.15, 4.6);
    float flash = tau < 2.6 ? pow(max(0.0, sin(tau * PI / 0.52)), 3.0) : 0.0;
    flash = max(flash, u.click * u.click);                  // click: the swarm answers at once

    float2 corner = float2((vid & 1) ? 1.0 : -1.0, (vid & 2) ? 1.0 : -1.0);
    float2 pp = pos + corner * (0.04 + 0.07 * depth);
    FlyOut o;
    o.position = flash < 0.01 ? float4(-2.0, -2.0, 0.0, 1.0) : float4(pp.x / aspect, pp.y, 0.0, 1.0);
    o.local = corner;
    o.brightness = flash * (0.35 + 0.65 * depth);
    return o;
}
fragment float fs20_fly(FlyOut in [[stage_in]]) {
    float d2 = dot(in.local, in.local);
    return in.brightness * (1.4 * exp(-d2 * 60.0) + 0.22 * exp(-d2 * 6.0));
}
fragment float4 fs20_fireflies(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                               texture2d<float> nt [[texture(0)]],
                               texture2d<float> glowTex [[texture(1)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time;
    float px = 2.0 / u.res.y;
    float glow = glowTex.read(uint2(in.position.xy)).r;

    float3 col = mix(float3(0.012, 0.022, 0.035), float3(0.035, 0.05, 0.085), smoothstep(-0.3, 1.0, p.y));
    // Distant tree line and a foreground of grass blades, both silhouettes.
    float tl = -0.12 + 0.2 * vnoise(float2(p.x * 2.0, 0.5), nt) + 0.07 * vnoise(float2(p.x * 9.0, 3.5), nt);
    col = mix(col, float3(0.006, 0.012, 0.012), smoothstep(tl + px, tl - px, p.y));
    col += float3(0.03, 0.045, 0.05) * smoothstep(-0.9, -0.35, p.y) * smoothstep(0.1, -0.5, p.y)
         * vnoise(p * float2(1.2, 3.0) + float2(t * 0.02, 0.0), nt);   // low mist
    float bx = p.x * 70.0 + 0.6 * sin(t * 0.7 + p.x * 3.0) * (p.y + 1.0);
    float top = -0.80 + 0.13 * hash12(float2(floor(bx), 2.0)) * (1.0 - 2.0 * abs(fract(bx) - 0.5));
    col = mix(col, float3(0.004, 0.008, 0.006), smoothstep(top + px, top - px, p.y));

    col += float3(0.62, 1.0, 0.22) * glow * 1.2 + float3(1.0, 1.0, 0.75) * saturate(glow - 0.6) * 0.8;
    return float4(grain(s_tonemap(col, 0.4, 0.95), in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 21 — Phosphor Lissajous
// ======================================================================
// A three-axis Lissajous knot tumbling in 3-D, drawn as 1024 instanced beam
// segments into the accumulation texture. The renderer fades that texture
// (120 ms half-life) instead of clearing it — the phosphor's persistence.
// Each segment adds the Gaussian beam integrated along its length (erf), so
// joints don't double up, scaled by 1/length: a slow beam burns brighter.
constant float S21_SEGMENTS = 1024.0;
constant float S21_SPAN     = 2.0 * 6.2831853;              // two passes of the figure

static float3 s21_beam(float s, constant Uniforms& u) {
    float t = u.time;
    float2 mo = (u.mouse - 0.5) * u.mouseEffects;
    float b = 2.0 + 0.5 * sin(t * 0.021) + mo.x * 1.2;       // cursor X: frequency ratio
    float c = 5.0 + 0.5 * sin(t * 0.013);
    float3 v = float3(sin(3.0 * s + t * 0.11), sin(b * s + 1.3 + mo.y * PI), sin(c * s + t * 0.07));
    v.xz = rot(t * 0.17) * v.xz;                             // slow tumble
    v.yz = rot(0.4 + 0.3 * sin(t * 0.05)) * v.yz;
    return v;
}
static inline float s21_erf(float x) { return tanh(1.2027 * x); }   // close enough for a glow

struct TraceOut {
    float4 position [[position]];
    float2 local;                      // (along, across) from the segment start, in p units
    float  len [[flat]];
    float  energy [[flat]];
};
vertex TraceOut vs21_trace(uint vid [[vertex_id]], uint iid [[instance_id]],
                           constant Uniforms& u [[buffer(0)]]) {
    float ds = S21_SPAN / S21_SEGMENTS;
    float3 A = s21_beam(float(iid) * ds, u), B = s21_beam(float(iid + 1) * ds, u);
    float2 a = A.xy * 0.8, b = B.xy * 0.8;
    float len = max(length(b - a), 1e-5);
    float2 dir = (b - a) / len, nrm = float2(-dir.y, dir.x);
    const float w = 0.03;                                    // covers the halo
    float along = (vid & 1) ? len + w : -w;
    float across = (vid & 2) ? w : -w;
    float2 pos = a + dir * along + nrm * across;

    TraceOut o;
    o.position = float4(pos.x * u.res.y / u.res.x, pos.y, 0.0, 1.0);
    o.local = float2(along, across);
    o.len = len;
    float depth = 0.55 + 0.45 * (0.5 + 0.25 * (A.z + B.z));  // near side brighter
    o.energy = u.dt * 2.2 * (ds / len) * depth * (1.0 + 4.0 * u.click);
    return o;
}
fragment float fs21_trace(TraceOut in [[stage_in]]) {
    float x = in.local.x, y = in.local.y;
    float core = exp(-y * y / (0.0035 * 0.0035)) * (s21_erf((in.len - x) / 0.0035) + s21_erf(x / 0.0035));
    float halo = exp(-y * y / (0.012 * 0.012)) * (s21_erf((in.len - x) / 0.012) + s21_erf(x / 0.012));
    return in.energy * (core * 0.0035 + halo * 0.012 * 0.3) * 160.0;
}
fragment float4 fs21_phosphor(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                              texture2d<float> nt [[texture(0)]],
                              texture2d<float> trace [[texture(1)]]) {
    // A little barrel distortion, read through the curved glass.
    float2 uv = in.position.xy / u.res;
    float2 c = uv - 0.5;
    float2 uvb = 0.5 + c * (1.0 + 0.07 * dot(c, c));
    float e = trace.sample(linearClamp, uvb).r;

    float2 g = uvb * float2(10.0, 8.0);                      // graticule
    float2 gp = abs(fract(g + 0.5) - 0.5) / fwidth(g);
    float grid = saturate(1.0 - min(gp.x, gp.y)) * 0.5;
    float2 cc = abs(uvb - 0.5) * float2(10.0, 8.0);
    float ticks = (min(cc.x, cc.y) < 0.06 ? 1.0 : 0.0) * (fract(max(cc.x, cc.y) * 5.0) < 0.12 ? 1.0 : 0.0);

    float3 col = float3(0.010, 0.022, 0.018) * (1.0 - 0.7 * dot(c, c) * 2.0);
    col += float3(0.30, 0.55, 0.40) * (grid * 0.12 + ticks * 0.12);
    col += float3(0.10, 0.85, 0.36) * (1.0 - exp(-e * 1.6)) + float3(0.75, 1.0, 0.82) * smoothstep(1.4, 3.5, e);
    col *= step(abs(uvb.x - 0.5), 0.5) * step(abs(uvb.y - 0.5), 0.5);   // bezel
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 22 — Turing coral (Gray–Scott)
// ======================================================================
// State lives in an rg16Float texture 372 cells tall, whatever the drawable
// (the pattern's scale is set in cells, so a fixed grid keeps it): R = U (feed),
// G = V (catalyst). The renderer runs ks22_step ~480×/s, ping-ponging two
// textures; fs22_turing only shades the latest one. Feed and kill rates drift
// across the screen and through time, so spots, worms and coral keep trading
// places instead of freezing into one finished pattern.
fragment float2 fs22_seed(VSOut in [[stage_in]]) {
    float v = step(0.97, hash12(floor(in.position.xy / 6.0)));
    return float2(1.0 - 0.5 * v, 0.25 * v);
}
// One step per compute dispatch: a chain of dependent dispatches costs far
// less than a chain of render passes (~40 µs of fixed overhead each on Apple
// GPUs). The repeat sampler wraps the toroidal 3×3 neighborhood in hardware.
constexpr sampler s22_wrap(filter::nearest, address::repeat);
kernel void ks22_step(constant Uniforms& u [[buffer(0)]],
                      texture2d<float> src [[texture(0)]],
                      texture2d<float, access::write> dst [[texture(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 sz = float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(gid) + 0.5) / sz;
    float2 v = src.sample(s22_wrap, uv).rg;
    float2 lap = -v
        + 0.20 * (src.sample(s22_wrap, uv, int2(1, 0)).rg + src.sample(s22_wrap, uv, int2(-1, 0)).rg
                + src.sample(s22_wrap, uv, int2(0, 1)).rg + src.sample(s22_wrap, uv, int2(0, -1)).rg)
        + 0.05 * (src.sample(s22_wrap, uv, int2(1, 1)).rg + src.sample(s22_wrap, uv, int2(-1, -1)).rg
                + src.sample(s22_wrap, uv, int2(1, -1)).rg + src.sample(s22_wrap, uv, int2(-1, 1)).rg);
    int2 c = int2(gid);
    float F = 0.0545 + 0.007 * sin(uv.x * 4.0 + u.time * 0.021);
    float k = 0.0620 + 0.0016 * sin(uv.y * 5.0 - u.time * 0.017);
    float r = v.x * v.y * v.y;
    float2 n = saturate(v + float2(1.0 * lap.x - r + F * (1.0 - v.x),
                                   0.5 * lap.y + r - (F + k) * v.y));

    // The moving cursor drips catalyst; a click seeds a ring.
    float2 cell = float2(c);
    float md = length(cell - float2(u.mouse.x, 1.0 - u.mouse.y) * float2(sz));
    float moving = smoothstep(0.0002, 0.0015, length(u.mouseV));
    n.y = max(n.y, 0.35 * u.mouseEffects * moving * (1.0 - smoothstep(2.0, 3.5, md)));
    float cr = abs(length(cell - float2(u.clickPos.x, 1.0 - u.clickPos.y) * float2(sz)) - 24.0);
    n.y = max(n.y, 0.35 * step(0.96, u.click) * (1.0 - smoothstep(1.0, 2.5, cr)));
    dst.write(float4(n, 0.0, 0.0), gid);
}
fragment float4 fs22_turing(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            texture2d<float> nt [[texture(0)]],
                            texture2d<float> state [[texture(1)]]) {
    float2 uv = in.position.xy / u.res;
    float2 tx = 1.0 / float2(state.get_width(), state.get_height());
    float V  = state.sample(linearClamp, uv).g;
    float Vr = state.sample(linearClamp, uv + float2(tx.x, 0)).g;
    float Vd = state.sample(linearClamp, uv + float2(0, tx.y)).g;
    float3 n = normalize(float3(V - Vr, Vd - V, 0.06));     // V read as height (uv y runs down)
    float diff = max(dot(n, normalize(float3(-0.5, 0.6, 0.75))), 0.0);
    float spec = pow(max(n.z * 0.95 + dot(n.xy, float2(-0.25, 0.3)), 0.0), 24.0);

    float body = smoothstep(0.10, 0.28, V);
    float3 coral = mix(float3(0.80, 0.22, 0.20), float3(1.0, 0.82, 0.62), smoothstep(0.24, 0.42, V));
    float3 sea = mix(float3(0.012, 0.05, 0.085), float3(0.02, 0.09, 0.13), uv.y);
    float3 col = mix(sea, coral * (0.35 + 0.85 * diff) + spec * 0.35, body);
    float2 p = uv * 2.0 - 1.0;
    col *= 1.0 - 0.18 * length(p) * 0.5;
    return float4(grain(col, in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 23 — Rain on glass
// ======================================================================
// A misted pane in front of defocused street lights. Drops live one per grid
// cell, so no pixel searches its neighbors: the grid itself scrolls down
// while each drop climbs its cell, so a drop clings, creeps, then lets go and
// runs (the stick-slip trick from Martijn Steinrucken's "Heartfelt"). Every
// drop is a small lens: it bends the lookup into the lights and sees them
// sharp, where the mist around it sees them wide and soft. A click's drop
// needs no stored state: the click impulse decays on a known curve, so its
// value is the drop's age.
// opt = (rain, drop size, mist, lights); col0 dusk, col1 lamps, col2 accent.
constant float S23_PERIOD = 22.0;           // seconds per cling-and-run cycle

// Shared by shaders 23–25.
// ±½ LSB of per-pixel white noise. grain() scales with brightness, so it leaves
// dark, smooth gradients (night sky, deep water) free to band in 8 bits.
static inline float3 s_dither(float3 col, float4 position, texture2d<float> nt) {
    return col + (nt.sample(noiseSampler, position.xy / 256.0).r - 0.5) / 255.0;
}
// A clock a speed slider can drive without anything jumping. A setup kernel
// keeps it in `scene` as (whole seconds, tag, fraction), wrapped hourly so
// float stays exact for days; every motion built on it repeats on the hour,
// as a multiple of S_HOUR. Returns (whole, fraction) advanced by `step`: all
// threads read, then one stores it back after a threadgroup_barrier.
constant float S_HOUR = 2.0 * PI / 3600.0;
static inline float2 s_tick(float4 st, float tag, float step) {
    bool ok = st.y == tag;
    float lo = (ok ? st.z : 0.0) + step;
    return float2(glmod((ok ? st.x : 0.0) + floor(lo), 3600.0), fract(lo));
}

struct S23Glass { float2 off; float mask; float trail; float dark; float spec; };

static inline float s23_saw(float b, float t) { return smoothstep(0.0, b, t) * smoothstep(1.0, b, t); }

// One drop of radius R seen from offset d: lens offset, mask, rim shade and glint.
// Sizes are in screen units; only the edge's width is in pixels. A drop finer
// than the pixel grid is drawn pixel-sized and fainter, so it fades out
// instead of flickering or vanishing at a size that depends on resolution.
static inline void s23_drop(float2 d, float R, float px, thread S23Glass& g) {
    if (R < 1e-4) return;
    float Rc = max(R, 0.75 * px);
    float r2 = dot(d, d) / (Rc * Rc);
    if (r2 >= 1.0) return;
    float m = smoothstep(1.0, max(1.0 - 2.5 * px / Rc, 0.0), sqrt(r2)) * (R * R) / (Rc * Rc);
    g.off  += d / Rc * (0.18 + 0.60 * r2) * m;               // a fisheye: the whole street, upside down
    g.mask  = max(g.mask, m);
    g.dark  = max(g.dark, m * r2 * r2 * r2 * r2);
    float2 hl = d / Rc - float2(-0.32, 0.40);
    g.spec += m * exp(-dot(hl, hl) * 18.0);
}
// The wavering line a clicked drop runs down from c, as x at height y.
static inline float s23_run(float y, float2 c, float w) {
    return c.x + 0.022 * (sin(y * 8.0 + w) - sin(c.y * 8.0 + w)) * smoothstep(0.0, 0.35, c.y - y);
}
// One layer of running drops: columns colW wide, cells cellH tall, t in cycles.
// rain = (amount, 1 = as designed; drop size). A cell holds a drop if its hash
// is under `fill`; the last few under it are small, so the slider grows drops
// in rather than popping them.
static void s23_slide(float2 p, float t, float colW, float cellH, float seed, float fill0, float2 rain, float px,
                      thread S23Glass& g) {
    float fill = min(fill0 * rain.x, 1.0);
    float2 q = float2(p.x / colW + seed * 7.31, p.y / cellH);
    float column = floor(q.x);
    q.y += t * 1.25 + hash12(float2(column, seed)) * 13.0;
    float h = hash12(float2(column, glmod(floor(q.y), 289.0)) + seed);
    if (h >= fill) return;
    float3 n = float3(fract(h * 57.0), fract(h / fill0), fract(h * 131.0));     // one hash, three digits of it
    float2 st = float2(fract(q.x) - 0.5, fract(q.y));
    // Climbing 0.66 of a cell at most as fast as the grid falls: it hangs still mid-cling and never creeps up.
    float y = (s23_saw(0.8, fract(t + n.z)) - 0.5) * 0.66 + 0.5;
    float R = colW * (0.11 + 0.12 * n.y) * rain.y * saturate((fill - h) / 0.06);
    if (st.y < y - 1.2 * R / cellH) return;                 // nothing hangs below a drop
    float xf = min(1.0, (0.5425 - 0.23 * rain.y) / 0.3125); // big drops keep clear of the column's edges
    float x = (n.x - 0.5) * 0.4;
    float wig = (0.5 - abs(x)) * (n.z - 0.5) * 0.45;
    if (abs(st.x - x * xf) > abs(wig) * xf + R / colW) return;      // drop, trail and beads all lie within R of the path
    float wy = p.y * 6.0 + n.z * 6.283;                     // the path is fixed on the glass
    x = (x + sin(wy + sin(wy * 1.7)) * wig) * xf;
    float2 d = float2((st.x - x) * colW, (st.y - y) * cellH);
    s23_drop(d * float2(1.0, 0.86), R, px, g);

    // The wiped trail above it mists over again towards the top of the cell.
    float above = smoothstep(-0.3 * R, 0.6 * R, d.y);
    float len = sqrt(smoothstep(1.0, y, st.y));
    float w = R * 0.72 * len;
    float tr = saturate((w - abs(d.x)) / (0.45 * w + px)) * above * len;
    g.trail = max(g.trail, tr);
    g.off.x += d.x * tr * 0.5;                              // a film of water bends the light a little (1 or more would fold it over)
    // ...and keeps a string of beads, fixed on the glass.
    float sp = 2.7 * R;
    float by = p.y / sp + n.x * 5.0;
    float bh = hash12(float2(floor(by), n.z * 91.0));
    s23_drop(float2(d.x + (bh - 0.5) * R * 0.5, (fract(by) - 0.5) * sp),
             R * (0.2 + 0.25 * bh) * len * above, px, g);
}
// Out-of-focus street lights through the pane. blur: 1 through mist, 0 through water.
// edge: inner radius of a disc's rim, as a fraction (small = soft). lights: their gain.
static float3 s23_lights(float2 uv, float blur, float edge, float lights, constant Uniforms& u,
                         texture2d<float> nt) {
    float t = u.time;
    float street = uv.y + 0.22;
    float3 dusk = u.col0.rgb * 0.125;
    float3 col = mix(dusk, dusk * 0.42, smoothstep(0.0, 1.3, uv.y));
    col += ((0.55 * u.col1.rgb + 0.45 * u.col2.rgb) * 0.27 + dusk * 0.3) * mix(1.0, lights, 0.6)
         * exp(-street * street * 3.6)                                      // the city's glow in the wet air
         * (0.35 + vnoise(uv * float2(0.8, 0.5) + float2(t * 0.004, 3.0), nt));
    col *= 0.3 + 0.7 * smoothstep(-1.3, -0.35, uv.y);                       // the dark street below
    float tight = mix(0.55, 1.0, blur);                     // a smaller disc carries the same light
    float gain = 0.66 * lights / (tight * tight);
    for (int l = 0; l < 2; l++) {
        float fl = float(l);
        float sc = 1.45 + 1.25 * fl;
        float2 q = uv * sc + float2(fl * 13.7 + t * 0.004 * (2.0 * fl - 1.0), fl * 5.3);
        float2 b = floor(q - 0.5);
        for (int k = 0; k < 4; k++) {
            float2 id = b + float2(float(k & 1), float(k >> 1));
            if (any(abs(q - id - 0.5) > 0.35 + 0.36 * tight)) continue;     // its light, wherever it sits in the cell, falls short
            float e = hash12(id * 1.31 + fl * 17.0);
            float sy = (id.y + 0.5 - fl * 5.3) / sc + 0.22; // lights gather at street level
            float thin = 1.0 + sy * sy * 5.0;
            if (e * thin > 0.22 * thin + 0.62) continue;
            float3 h = fract(e * float3(57.0, 131.0, 239.0));
            float r = (0.13 + 0.23 * h.x * h.x) * tight;
            float d2 = length_squared(q - id - 0.5 - (h.xy - 0.5) * 0.7);
            if (d2 >= r * r) continue;                      // most pixels: outside this light's disc
            float disc = smoothstep(r, r * edge, sqrt(d2));
            float3 tint = h.z < 0.54 ? u.col1.rgb                                   // sodium
                        : h.z < 0.76 ? u.col1.rgb * 0.4 + float3(0.6, 0.576, 0.5)   // warm white
                        : h.z < 0.89 ? u.col2.rgb                                   // tail light
                                     : 0.2 + 0.66 * (1.0 - u.col2.rgb);             // signal, its complement
            col += tint * disc * (gain - 0.06 * fl * lights) * (0.82 + 0.18 * sin(t * (0.25 + 0.4 * h.y) + e * 40.0));
        }
    }
    return col;
}
fragment float4 fs23_rain(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                          texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time, px = 2.0 / u.res.y;
    float tc = t / S23_PERIOD;
    float2 rain = float2(u.opt.x * 2.0, mix(0.6, 1.4, u.opt.y));

    S23Glass g = { float2(0.0), 0.0, 0.0, 0.0, 0.0 };
    s23_slide(p, tc, 0.21, 1.0, 0.0, 0.62, rain, px, g);
    s23_slide(p, tc * 1.13 + 0.4, 0.125, 0.62, 5.0, 0.5, rain, px, g);

    // A click lands one more drop: it clings a moment, then runs and thins away with
    // the click. click decays as 0.94^(60 t), so its value is the drop's age.
    float2 c0 = aspectCorrectedMouse(u.clickPos, u.res);
    if (u.click > 0.0 && abs(p.x - c0.x) < 0.06 + 0.1 * rain.y) {      // as far as its wandering path plus its radius reach
        float age = -log(u.click) / 3.712;
        float run = max(age - 0.4, 0.0);
        float live = u.mouseEffects * smoothstep(0.002, 0.035, u.click);
        float w = hash12(u.clickPos * 37.0) * 6.283;
        float y = c0.y - 0.5 * run * run;
        float R = 0.05 * rain.y * (smoothstep(0.0, 0.14, age) + 0.3 * exp(-age * 7.0) * sin(age * 26.0)) * sqrt(live);
        s23_drop(float2(p.x - s23_run(y, c0, w), (p.y - y) * 0.86), R, px, g);
        float len = live * smoothstep(y - 0.01, y + 0.03, p.y) * smoothstep(c0.y + 0.02, c0.y - 0.02, p.y);
        float tw = 0.03 * rain.y * len;
        float tr = saturate((tw - abs(p.x - s23_run(p.y, c0, w))) / (0.45 * tw + px)) * len;
        g.trail = max(g.trail, tr);
    }

    // Condensation: small beads that land and slowly dry, wiped by every trail.
    {
        float2 q = p / 0.055;
        float2 id = floor(q);
        float3 n = fract(hash12(id * 1.37 + 5.0) * float3(57.0, 131.0, 1.0));
        float have = saturate((n.z - 1.0 + 0.6 * rain.x) / 0.06);       // more rain, more cells beaded
        float jit = min(0.4, 1.0 - 0.6 * rain.y);                       // bigger beads sit nearer their cell's middle
        float2 d = (fract(q) - 0.5 - (n.xy - 0.5) * jit) * 0.055;
        float size = fract(n.z * 239.0);
        float R = 0.055 * rain.y * (0.10 + 0.19 * size * size);         // at its fullest
        if (have > 0.0 && dot(d, d) < R * R)
            s23_drop(d, R * sqrt(s23_saw(0.04, fract(tc * 0.45 + n.z)) * have) * (1.0 - g.trail), px, g);
    }

    // The cursor is a warm palm: the mist clears around it. Past the slider's
    // middle the mist goes on thickening: wider, softer lights under a heavier veil.
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float heavy = max(u.opt.z * 2.0 - 1.0, 0.0);
    float mist = (1.0 - 0.8 * u.mouseEffects * exp(-length_squared(p - m) * 5.0)) * (min(u.opt.z * 2.0, 1.0) + 0.35 * heavy);
    float blur = mist * (1.0 - max(g.mask, 0.75 * g.trail));

    // A drop shows the same wide view wherever it sits, so pull its lookup towards the middle.
    // Its fisheye shrinks the lights to points, so their rims go soft or they would crawl.
    float3 col = s23_lights(p * (1.0 - 0.3 * g.mask) - g.off, blur, mix(mix(0.86, 0.45, blur), 0.1, g.mask),
                            exp2((u.opt.w - 0.5) * 2.4), u, nt);
    col = col * (1.0 - 0.2 * blur) + (0.016 + u.col0.rgb * 0.03) * blur * (1.0 + 0.9 * heavy);   // light scattered in the mist
    col *= (1.0 + 0.6 * g.mask) * (1.0 - 0.45 * g.dark);                       // a drop gathers light; its rim loses it
    col += float3(0.75, 0.85, 1.0) * min(g.spec, 1.0) * 0.12;
    col *= 1.0 - 0.14 * length(p);
    return float4(s_dither(grain(s_tonemap(col, 0.5, 0.95), in.position, u.res, nt), in.position, nt), 1.0);
}

// ======================================================================
// SHADER 24 — Bioluminescent jellyfish
// ======================================================================
// Up to eight jellies. setup_fs24_jelly swims them once per frame (wander,
// pulse, the cursor's current, the click's flash) on its own clock, so the
// Tempo slider changes speed without a jump, and bins their bounding circles
// into 8×4 screen tiles: a pixel reads one bitmask and only visits jellies
// that can reach it. Inside, the bell is a pair of nested half-ellipses and
// every tentacle is a distance to a travelling sine.
// opt = (bloom, tempo, glow, snow); col0 water, col1 bell, col2 heart.
// Jelly i lives at slot s = 4i (+4 from the seventh on, stepping over the snow):
// scene[s] = (bounding circle xy, r²), [s+1] = (center, axis),
// [s+2] = (radius, squeeze, phase, lag), [s+3] = (bell color × light, tentacle length).
constant int   S24_MAX   = 8;
constant int   S24_SNOW  = 24;              // (each snow layer's sideways drift, light shaft drift)
constant int   S24_CLOCK = 25;              // the clock, as s_tick keeps it
constant int   S24_FALL  = 26;              // (each snow layer's fall, second light shaft drift)
constant int   S24_HEART = 36;              // scene[36 + i].xyz = jelly i's heart color × light
constant int   S24_TILES = 44;              // scene[44 + k][j] = bitmask of jellies reaching tile 4k + j
constant float S24_TAG   = 24.0625;
constant float S24_RANK[8] = { 3.0, 5.0, 1.0, 4.0, 2.0, 0.0, 6.0, 7.0 };    // the order the bloom slider brings them in
constant float S24_RIM[7] = { 0.976, 0.784, 0.436, 0.0, -0.436, -0.784, -0.976 };   // where tentacles hang, across the rim

static inline int s24_slot(int i) { return 4 * i + (i >= 6 ? 4 : 0); }
// Turn a color's hue about the gray axis (cs = cos and sin of the angle).
static inline float3 s24_hue(float3 v, float2 cs) {
    return v * cs.x + float3(v.z - v.y, v.x - v.z, v.y - v.x) * (cs.y * 0.57735) + dot(v, float3(1.0 / 3.0)) * (1.0 - cs.x);
}
// Two sines per axis: a single one would park every jelly at the edges.
static inline float2 s24_path(float c, float fi, float h1, float h2, float aspect) {
    float ka = round((0.017 + 0.010 * h1) / S_HOUR), kb = round((0.014 + 0.009 * h2) / S_HOUR);
    float a0 = fi * 2.4 + h2 * 3.0, b0 = fi * 1.7;
    return float2(aspect * (0.52 * sin(c * S_HOUR * ka + a0) + 0.34 * sin(c * S_HOUR * round(ka * 0.61) + a0 * 0.61 + fi)),
                  0.40 * sin(c * S_HOUR * kb + b0) + 0.26 * sin(c * S_HOUR * round(kb * 0.57) + b0 * 0.57 + fi * 4.0) + 0.16);
}
kernel void setup_fs24_jelly(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                             uint i [[thread_position_in_grid]]) {
    float2 ck = s_tick(scene[S24_CLOCK], S24_TAG, u.dt * exp2((u.opt.y - 0.5) * 3.0));
    threadgroup_barrier(mem_flags::mem_device);         // everyone has read the clock
    float c = ck.x + ck.y, aspect = u.res.x / u.res.y;
    if (i == 0) {
        scene[S24_CLOCK] = float4(ck.x, S24_TAG, ck.y, 0.0);
        // Marine snow sways and sinks, and the light shafts wander, on the same clock.
        scene[S24_SNOW] = float4(0.7 * sin(c * S_HOUR * 26.0 + float3(0.0, 2.0, 4.0)), 17.0 * sin(c * S_HOUR));
        scene[S24_FALL] = float4(fmod(c * float3(2.0, 6.0, 12.0) * (128.0 / 3600.0), 128.0), 26.0 * sin(c * S_HOUR + 1.3));
    }
    if (i < uint(S24_MAX)) {
        float fi = float(i);
        float h1 = hash12(float2(fi, 3.7)), h2 = hash12(float2(fi, 6.1)), h3 = hash12(float2(fi, 9.4));
        float depth = i < 6 ? (fi + 1.0) / 6.0 : (i == 6 ? 0.55 : 0.38);     // 1 = nearest
        float R = mix(0.065, 0.20, depth * depth);

        float2 pos = s24_path(c, fi, h1, h2, aspect);
        float2 v = (s24_path(c + 2.0, fi, h1, h2, aspect) - pos) * 25.0;    // ~1 at cruising speed
        float2 axis = normalize(float2(v.x, v.y * 0.5 + 1.3));              // bell leads, mostly upward
        float ph = c * S_HOUR * 10.0 * round((0.75 + 0.35 * h3) / (10.0 * S_HOUR)) + h1 * 6.283;
        float squeeze = pow(0.5 + 0.5 * sin(ph), 2.0);
        pos += axis * R * 0.22 * sin(ph - 0.5);                             // each stroke is a small surge

        // The cursor is a current: it eases them aside and tips their bells.
        float2 dm = pos - aspectCorrectedMouse(u.mouse, u.res);
        float push = u.mouseEffects * exp(-dot(dm, dm) * 3.5);
        pos += dm * 0.55 * push;
        axis = normalize(axis + dm * push * 1.5);
        // A click is a flash that ripples outward, jelly to jelly.
        float w = length(pos - aspectCorrectedMouse(u.clickPos, u.res)) - (1.0 - u.click) * 2.6;
        float flash = u.mouseEffects * u.click * exp(-w * w * 4.0);

        // The bloom slider fades jellies in and out; glow is their light.
        float vis = saturate(mix(1.0, float(S24_MAX), u.opt.x) - S24_RANK[i]);
        float light = (0.6 + 0.8 * depth) * (1.0 + 2.5 * flash) * mix(0.4, 1.6, u.opt.z) * vis * vis * (3.0 - 2.0 * vis);
        // Each wears the bell and heart colors, or their hue-turned siblings, or something between.
        float3 bell  = mix(u.col1.rgb, mix(saturate(s24_hue(u.col1.rgb, float2(0.673, 0.740))), float3(1.0), 0.14), h2);
        float3 heart = mix(u.col2.rgb, mix(saturate(s24_hue(u.col2.rgb, float2(-0.990, 0.141))), float3(1.0), 0.33), fract(h2 * 7.3));

        float2 side = float2(axis.y, -axis.x);
        float lag = -0.05 / R * clamp(dot(v, side), -1.0, 1.0);             // tentacles trail a sideways drift
        float L = R * (3.6 + 1.8 * h3);
        // Everything drawn fits a box 2R above the rim, L below, 1.7R to each side, sheared by the lag.
        float2 ext = float2(1.7 * R + 0.5 * abs(lag) * L * L, 0.5 * (2.0 * R + L));
        int s = s24_slot(int(i));
        scene[s]     = float4(pos + axis * (R - 0.5 * L) + side * (0.5 * lag * L * L), vis > 0.0 ? dot(ext, ext) : 0.0, 0.0);
        scene[s + 1] = float4(pos, axis);
        scene[s + 2] = float4(R, squeeze, ph, lag);
        scene[s + 3] = float4(bell * light, L);
        scene[S24_HEART + i] = float4(heart * light, 0.0);
    }
    threadgroup_barrier(mem_flags::mem_device);         // every bounding circle is written
    if (i < 8) {                                        // four tiles each; row 0 is the top of the screen
        float4 masks = 0.0;
        for (int j = 0; j < 4; j++) {
            float2 lo = float2(aspect * (float(j) * 0.25 - 1.0), 0.5 - 0.5 * float(i >> 1));
            if (i & 1) lo.x += aspect;
            uint mask = 0;
            for (int k = 0; k < S24_MAX; k++) {
                float4 b = scene[s24_slot(k)];
                if (length_squared(b.xy - clamp(b.xy, lo, lo + float2(0.25 * aspect, 0.5))) < b.z) mask |= 1u << k;
            }
            masks[j] = float(mask);
        }
        scene[S24_TILES + i] = masks;
    }
}
static float3 s24_jelly(float2 p, float4 A, float4 B, float4 C, float3 heart, float px) {
    float2 d = p - A.xy;
    float R = B.x, sq = B.y;
    float2 l = float2(d.x * A.w - d.y * A.z, dot(d, A.zw));     // x across the bell, y along its axis
    float s = max(-l.y, 0.0);                               // distance trailed behind the bell
    float lx = l.x - B.w * s * s;                           // everything trailing lags a sideways drift
    float L = C.w;
    if (abs(lx) > R * 1.7 || l.y > R * 2.0 || s > L) return 0.0;

    float2 hd = float2(lx, l.y - 0.3 * R) / (R * 1.7);
    float halo = saturate(1.0 - dot(hd, hd));
    float light = 0.15 * halo * halo * halo, core = 0.0;    // glow in the water, gone by the box's edge

    float Rw = R * (1.0 - 0.20 * sq), Hh = R * (0.74 + 0.20 * sq);
    float aa = 3.0 * px / R;
    float2 e = float2(l.x / Rw, l.y / Hh);
    float lip = l.y / (Rw * 0.16);
    float ring = e.x * e.x + lip * lip;                     // the bell's opening, seen at a slant
    if (l.y > -0.2 * R && l.y < R * 1.1) {
        float rr = e.y >= 0.0 ? dot(e, e) : ring;           // dome above, the near lip below
        float ar = e.y >= 0.0 ? aa : 3.0 * px * length(float2(e.x, lip * 6.25)) / Rw;   // the lip's edge is 6× steeper
        float inside = smoothstep(1.0 + ar, 1.0 - ar, rr) * (0.55 + 0.45 * smoothstep(-0.5, 0.0, lip));
        float2 ei = float2(l.x / (Rw * 0.84), l.y / (Hh * 0.60));
        float ri = dot(ei, ei);
        float dome = step(0.0, e.y);
        float lon = clamp(e.x / sqrt(max(1.0 - e.y * e.y, 0.03)), -1.0, 1.0);
        float ribs = pow(0.5 + 0.5 * cos(asin(lon) * 8.0 + B.z * 0.1), 6.0) * (1.0 - e.y * e.y);
        float dots = pow(0.5 + 0.5 * cos(asin(clamp(e.x, -1.0, 1.0)) * 18.0 + B.z * 0.1), 3.0);
        light += inside * (0.16 + 0.55 * rr * rr * rr * dome                    // membrane, brighter at the limb
                         + 0.10 * smoothstep(0.9, 1.1, ri) * dome              // the thick of the bell
                         + 0.22 * exp(-(ri - 1.0) * (ri - 1.0) * 14.0) * dome  // its inner surface
                         + 0.16 * ribs * dome);
        light += inside * exp(-(ring - 1.0) * (ring - 1.0) * 9.0)
               * (0.10 + 0.60 * dots);                                          // the margin and its lights
        core += inside * exp(-(e.x * e.x * 5.0 + (e.y - 0.42) * (e.y - 0.42) * 9.0)) * (0.55 + 0.45 * sq);
    }

    float k = 2.4 / R;
    if (s > 0.0) {
        float sn = s / L;
        float sway = R * (0.03 + 0.32 * sn);
        float thread0 = max(0.0024, R * 0.013);                // a tentacle's width on screen
        float tw = max(thread0, 0.8 * px);                      // never finer than the pixel grid; dimmer to match
        float tx = lx - 0.5 * sway * sin(s * k * 0.45 - B.z * 0.5);     // one slow swing shared by all seven
        float tent = 0.0;
        for (int j = 0; j < 7; j++) {
            float fj = float(j);
            float x0 = Rw * 0.94 * S24_RIM[j] * (1.0 - 0.3 * sn);
            if (abs(tx - x0) > sway + 2.7 * tw) continue;              // this one never swings this far
            float dx = (tx - x0 - sway * sin(s * k * (0.78 + 0.07 * fj) - B.z + fj * 2.1)) / tw;
            tent += exp(-dx * dx) * (0.55 + 0.45 * fract(fj * 0.618));
        }
        light += tent * (1.0 - sn) * (1.0 - sn) * 0.5 * thread0 / tw;
    }
    // Frilled oral arms, hanging from the heart of the bell.
    float sa = (0.3 * Hh - l.y) / (R * 2.1);
    if (sa > 0.0 && sa < 1.0 && abs(lx) < 0.7 * R) {
        float so = sa * R * 2.1;
        float arms = 0.0;
        for (int j = 0; j < 3; j++) {
            float fj = float(j) - 1.0;
            float xa = fj * Rw * 0.2 * (0.4 + 1.2 * sa) + R * 0.14 * sa * sin(so * k * 1.2 - B.z + fj * 2.6);
            float dx = (lx - xa) / (R * (0.02 + 0.075 * (1.0 - sa)));
            arms += exp(-dx * dx) * (0.72 + 0.28 * sin(so * 34.0 / R + fj * 3.0 + dx * 2.5));
        }
        core += arms * (1.0 - sa) * smoothstep(0.0, 0.12, sa) * 0.42;
    }
    return C.rgb * light + heart * core;
}
fragment float4 fs24_jelly(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                           constant float4* scene [[buffer(1)]],
                           texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float px = 2.0 / u.res.y;
    float4 sway = scene[S24_SNOW], fall = scene[S24_FALL];
    float3 water = u.col0.rgb;

    // Deep water, a little surface light still filtering down.
    float3 col = water * mix(0.030, 0.112, smoothstep(-1.1, 1.2, p.y));
    float shaft = vnoise(float2(p.x * 2.1 + p.y * 0.55, sway.w), nt)
                * vnoise(float2(p.x * 4.7 + p.y * 1.20 + 7.0, fall.w), nt);
    col += (0.9 * water + 0.1) * 0.14 * shaft * smoothstep(-0.7, 1.0, p.y);

    // Marine snow, three depths, sinking; the cursor's current parts it. Each
    // cell's four random numbers are one gather of the noise texture.
    float snow = u.opt.w * 2.0;
    if (snow > 0.0) {
        float3 flake = mix(water, float3(1.0), 0.6) * (0.78 * snow);
        float2 dm = p - aspectCorrectedMouse(u.mouse, u.res);
        float2 part = dm * 0.35 * u.mouseEffects * exp(-dot(dm, dm) * 5.0);
        for (int l = 0; l < 3; l++) {
            float fl = float(l);
            float sc = 6.0 + 7.0 * fl;
            float2 q = (p - part) * sc + float2(sway[l] + fl * 7.3, fall[l]);
            float2 id = floor(q);
            float4 n = nt.gather(noiseSampler, (id * 2.0 + float2(fl * 38.0 + 1.0, 1.0)) / 256.0);
            if (n.w > 0.5) {
                // A mote is never smaller on screen than 0.0021, nor finer than the
                // pixel grid; one drawn larger than it is glows fainter, same light.
                float r = mix(0.11, 0.035, fl * 0.5) * (0.6 + 0.8 * n.z);
                float rc = max(r, sc * max(0.0021, 0.7 * px));
                float edge = max(0.2, 1.7 * rc);                // keeps the whole mote inside its cell
                float d2 = length_squared(fract(q) - edge - (1.0 - 2.0 * edge) * n.xy) / (rc * rc);
                if (d2 < 7.0) col += flake * exp(-d2) * (0.055 + 0.075 * fl) * (r * r) / (rc * rc);
            }
        }
    }

    // Only the jellies whose bounding circles reach this pixel's tile.
    int2 tile = min(int2(in.position.xy / u.res * float2(8.0, 4.0)), int2(7, 3));
    int ti = tile.y * 8 + tile.x;
    uint reach = uint(scene[S24_TILES + (ti >> 2)][ti & 3]);
    while (reach != 0) {
        int i = int(ctz(reach)), s = s24_slot(i);
        reach &= reach - 1;
        float4 bound = scene[s];
        if (length_squared(p - bound.xy) < bound.z)
            col += s24_jelly(p, scene[s + 1], scene[s + 2], scene[s + 3], scene[S24_HEART + i].rgb, px);
    }

    // The click's flash, passing through the water itself.
    if (u.click > 0.0) {
        float w = length(p - aspectCorrectedMouse(u.clickPos, u.res)) - (1.0 - u.click) * 2.6;
        col += mix(water, u.col1.rgb, 0.5) * 0.06 * u.mouseEffects * u.click * exp(-w * w * 6.0);
    }

    col *= 1.12 - 0.18 * length(p);
    return float4(s_dither(grain(col / (1.0 + col * 0.45), in.position, u.res, nt), in.position, nt), 1.0);
}

// ======================================================================
// SHADER 25 — Sky lanterns
// ======================================================================
// Up to eighteen lanterns on a loop from the far shore to the top of the sky,
// far to near, plus up to four released by clicks, which keep their release
// point and time in `scene`. Water pixels mirror the lookup about the horizon
// and jitter it with stretched noise, so every flame drags a broken column of
// light across the lake; sky and lanterns are evaluated once either way. The
// kernel flies them on its own clock (the Rise slider changes speed without
// a jump) and bins their glows into 8×5 tiles of sky, so a pixel reads one
// bitmask instead of testing all twenty-two.
// opt = (lanterns, rise, ripple, glow); col0 sky, col1 horizon, col2 paper.
constant float S25_HORIZON = -0.30;         // p.y of the waterline
constant float S25_MAGIC   = 2525.0;
constant float S25_TAG     = 25.0625;
constant float S25_REACH   = 6.5;           // a lantern's glow ends this many half-widths out
constant int   S25_N       = 18;
constant int   S25_CLICKS  = 4;
constant int   S25_ALL     = 22;            // scene[i] = (center, 1 / half-width, glow × lit), scene[22 + i] = (sin lean, cos lean, glow, lit)
constant int   S25_CLOCK   = 44;            // the clock, as s_tick keeps it
constant int   S25_PAPER   = 45;            // scene[45..47].rgb = the paper's glow, its unlit depth, the flame through it
constant int   S25_STATE   = 48;            // scene[48 + k] = (release x, height now, release time, seed), scene[52] = ring header
constant int   S25_TILES   = 53;            // scene[53 + k][j] = bitmask of lanterns whose glow reaches tile 4k + j

// glow: how bright this lantern burns; lit: 0 before the flame catches and after it gutters, 1 between.
static inline void s25_place(device float4* scene, int slot, float2 c, float size, float glow, float lit, float lean,
                             float seed, constant Uniforms& u) {
    // The cursor is a breeze: lanterns lean and slide away from it.
    float2 dm = c - aspectCorrectedMouse(u.mouse, u.res);
    float push = u.mouseEffects * exp(-dot(dm, dm) * 4.0);
    c += dm * 0.4 * push;
    lean -= dm.x * push * 0.9;
    glow *= mix(0.4, 1.6, u.opt.w)
          * (0.93 + 0.07 * sin(u.time * 2.3 + seed * 50.0) * sin(u.time * 1.1 + seed * 20.0));  // the flame breathes
    scene[slot] = float4(c, lit > 0.0 ? 1.0 / size : 0.0, glow * lit);     // 0 = out, and left out of every tile
    scene[S25_ALL + slot] = float4(sin(lean), cos(lean), glow, lit);
}
kernel void setup_fs25_lanterns(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                                uint i [[thread_position_in_grid]]) {
    float rise = exp2((u.opt.y - 0.5) * 2.6);
    float2 ck = s_tick(scene[S25_CLOCK], S25_TAG, u.dt * rise);
    threadgroup_barrier(mem_flags::mem_device);         // everyone has read the clock
    float c = ck.x + ck.y, t = u.time, aspect = u.res.x / u.res.y;
    if (i == 0) {
        scene[S25_CLOCK] = float4(ck.x, S25_TAG, ck.y, 0.0);
        // The paper's colors, worked out once here: in the fragment they would be hoisted
        // out of the lantern loop and paid for by every pixel, lantern or not.
        float3 paper = u.col2.rgb;
        scene[S25_PAPER]     = float4(mix(paper, paper * paper, 0.5), 0.0);
        scene[S25_PAPER + 1] = float4(0.8 * paper * paper * paper + float3(0.0, 0.0, 0.02), 0.0);
        scene[S25_PAPER + 2] = float4(max(sqrt(paper), 0.25) * 1.3, 0.0);     // the flame shows even through black paper
    }
    if (i < uint(S25_N)) {
        float fi = float(i);
        float near = (fi + 0.5) / float(S25_N);             // 1 = nearest, drawn last
        near *= near;
        float h1 = hash12(float2(fi, 2.3)), h2 = hash12(float2(fi, 7.7));
        float laps = round(3600.0 / (mix(170.0, 85.0, near) * (0.85 + 0.3 * h2)));     // whole laps an hour
        float turn = c * laps / 3600.0 + h1 + fi * 0.618;
        float a = fract(turn);
        float h3 = hash12(float2(fi, glmod(floor(turn), laps) + 4.9));      // a new launch spot each time round
        float lift = pow(a, 1.25);
        float size = mix(0.012, 0.074, near) * mix(1.0, 0.72, lift);
        float2 pos = float2((h3 * 2.0 - 1.0) * aspect * 0.98 + 0.28 * (lift - 0.4) * (0.4 + near)
                            + 0.02 * sin(c * S_HOUR * 120.0 + fi * 5.0),
                            S25_HORIZON + 0.015 + size * 1.5 + lift * 1.75 * mix(0.68, 1.0, near));
        // The lanterns slider lets them gutter out one by one, near and far in turn.
        float lit = smoothstep(0.0, 0.04, a) * smoothstep(1.0, 0.86, a)
                  * saturate(mix(4.0, float(S25_N), u.opt.x) - glmod(fi * 7.0, float(S25_N)));
        s25_place(scene, int(i), pos, size, 0.5 + 0.5 * near, lit, 0.05 * sin(c * S_HOUR * 155.0 + fi * 3.0) - 0.03, h1, u);
    } else if (i == 63) {                                   // one thread walks the click ring: no races
        float4 head = scene[S25_STATE + S25_CLICKS];
        if (head.w != S25_MAGIC) {
            head = float4(0.0, -1e4, 0.0, S25_MAGIC);
            for (int k = 0; k < S25_CLICKS; k++) scene[S25_STATE + k] = float4(0.0, 0.0, -1e4, 0.0);
        }
        float t0 = t + log(max(u.click, 1e-3)) / 3.712;     // click decays as 0.94^(60 t)
        if (u.click > 0.3 && abs(t0 - head.y) > 0.25) {
            head.x = glmod(head.x + 1.0, float(S25_CLICKS));
            head.y = t0;
            float2 at = aspectCorrectedMouse(u.clickPos, u.res);
            at.y = max(at.y, S25_HORIZON + 0.13);           // released from the water's edge at lowest
            scene[S25_STATE + int(head.x)] = float4(at, t0, hash12(at * 37.0 + fract(t0)));
        }
        scene[S25_STATE + S25_CLICKS] = head;
        for (int k = 0; k < S25_CLICKS; k++) {
            float4 s = scene[S25_STATE + k];
            float age = t - s.z;
            float lit = u.mouseEffects * smoothstep(0.0, 1.2, age) * smoothstep(62.0, 50.0, age);
            if (lit > 0.0) {                                // it climbs by integration, so Rise can change mid-flight
                s.y += u.dt * rise * 0.042 * (1.0 - exp(-age / 3.0));
                scene[S25_STATE + k] = s;
            }
            float2 pos = float2(s.x + 0.010 * age + 0.03 * sin(age * 0.33 + s.w * 6.283), s.y);
            s25_place(scene, S25_N + k, pos, 0.074 * mix(1.0, 0.62, saturate(age / 55.0)), 1.0, lit,
                      0.05 * sin(age * 0.4 + s.w * 9.0) - 0.03, s.w, u);
        }
    }
    threadgroup_barrier(mem_flags::mem_device);         // every lantern is placed
    if (i < 10) {                                       // four tiles each; the outer ones run on to infinity
        float4 masks = 0.0;
        for (int j = 0; j < 4; j++) {
            int tx = int(i & 1) * 4 + j, ty = int(i >> 1);
            float2 lo = float2(tx == 0 ? -1e9 : aspect * (float(tx) * 0.25 - 1.0), ty == 0 ? -1e9 : S25_HORIZON + 0.26 * float(ty));
            float2 hi = float2(tx == 7 ?  1e9 : aspect * (float(tx) * 0.25 - 0.75), ty == 4 ?  1e9 : S25_HORIZON + 0.26 * float(ty + 1));
            uint mask = 0;
            for (int k = 0; k < S25_ALL; k++) {
                float4 A = scene[k];
                if (A.z > 0.0 && length_squared(A.xy - clamp(A.xy, lo, hi)) * A.z * A.z < S25_REACH * S25_REACH) mask |= 1u << k;
            }
            masks[j] = float(mask);
        }
        scene[S25_TILES + i] = masks;
    }
}
static float3 s25_sky(float2 p, float t, float px, constant Uniforms& u, texture2d<float> nt) {
    float h = p.y - S25_HORIZON;
    float3 sky = u.col0.rgb, glow = u.col1.rgb;
    float3 band = 0.33 * glow + 0.14 * sky;                 // the horizon: afterglow through the last of the sky
    float3 col = mix(band, 0.2 * sky + 0.1 * band, smoothstep(0.0, 0.55, h));
    col = mix(col, 0.065 * sky, smoothstep(0.25, 1.3, h));
    col += glow * (exp(-h * 7.0) * 0.275 + exp(-h * 26.0) * 0.2);           // the last of the afterglow
    float cl = vnoise(float2(p.x * 0.9 + t * 0.004, h * 7.0), nt)
             * vnoise(float2(p.x * 2.3 - t * 0.003, h * 16.0 + 3.0), nt);
    col += band * 0.75 * smoothstep(0.22, 0.6, cl) * exp(-h * 2.2);         // thin cloud bars
    // A few early stars, a fixed size on screen; where even that is finer than
    // the pixel grid they are drawn wider and fainter, the same light.
    if (h > 0.35) {
        float2 q = p * 21.0;
        float2 id = floor(q);
        float sh = hash12(id);
        if (sh > 0.9) {
            float2 o = float2(hash12(id + 7.1), hash12(id + 3.3)) * 0.6 + 0.2;
            float tightness = min(330.0, 0.0035 / (px * px));
            col += float3(0.8, 0.85, 1.0) * exp(-length_squared(fract(q) - o) * tightness) * (tightness / 330.0)
                 * smoothstep(0.35, 1.1, h) * (0.45 + 0.25 * sin(t * 1.3 + sh * 60.0));
        }
    }
    if (h > 0.13) return col;
    // The far shore (never taller than that), and the few lamps along it.
    float ridge = 0.03 + 0.075 * vnoise(float2(p.x * 1.3 + 4.0, 0.5), nt) + 0.018 * vnoise(float2(p.x * 6.0, 2.5), nt);
    col = mix(col, 0.058 * sky + 0.012 * glow, smoothstep(ridge + px, ridge - px, h) * 0.93);
    if (h < 0.05) {
        float lx = p.x * 16.0;
        float lh = hash12(float2(floor(lx), 8.3));
        if (lh > 0.62) {
            float2 ld = float2((fract(lx) - 0.2 - 0.6 * fract(lh * 57.0)) / 16.0, h - 0.006 - 0.012 * fract(lh * 131.0));
            float spread = max(2.66e-5, 2.5 * px * px);        // a lamp's size on screen, or the pixel grid's if coarser
            col += mix(u.col2.rgb, sqrt(u.col2.rgb), 0.4) * exp(-dot(ld, ld) / spread) * (2.66e-5 / spread)
                 * (0.3 + 0.5 * fract(lh * 239.0));
        }
    }
    return col;
}
fragment float4 fs25_lanterns(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                              constant float4* scene [[buffer(1)]],
                              texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time, px = 2.0 / u.res.y, aspect = u.res.x / u.res.y;

    // Below the waterline, look up the mirror image through slow ripples that
    // bunch towards the horizon; the breeze roughens them under the cursor.
    float dep = S25_HORIZON - p.y;
    float2 sp = p;
    if (dep > 0.0) {
        float2 dm = p - aspectCorrectedMouse(u.mouse, u.res);
        float rough = u.opt.z * 2.0 * (1.0 + 2.5 * u.mouseEffects * exp(-dot(dm, dm) * 6.0));
        float v = log(dep + 0.03) * 9.0;                    // thin slivers, thinner far away
        float X = p.x * 0.9 / (dep + 0.22);
        float n = vnoise(float2(X, v + t * 0.14), nt) + 0.5 * vnoise(float2(X * 2.3 + 9.0, v * 2.7 - t * 0.21), nt) - 0.75;
        sp.y = S25_HORIZON + dep + n * (0.006 + 0.30 * dep) * rough;
        sp.x += n * 0.02 * rough;
    }

    float3 col = s25_sky(sp, t, px, u, nt);
    // Only the lanterns whose glow reaches this point's tile of sky, far to near.
    int2 tile = clamp(int2(floor(float2(sp.x / (2.0 * aspect) + 0.5, (sp.y - S25_HORIZON) / 1.3) * float2(8.0, 5.0))),
                      int2(0), int2(7, 4));
    int ti = tile.y * 8 + tile.x;
    uint reach = uint(scene[S25_TILES + (ti >> 2)][ti & 3]);
    while (reach != 0) {
        int i = int(ctz(reach));
        reach &= reach - 1;
        float4 A = scene[i];
        float2 d = (sp - A.xy) * A.z;
        float r2 = dot(d, d);
        if (r2 >= S25_REACH * S25_REACH) continue;
        col += scene[S25_PAPER].rgb * A.w * (0.30 * exp(-r2 * 0.32) + 0.07 * (exp(-r2 * 0.07) - 0.0520));   // glow in the haze, zero at its reach
        if (r2 < 4.0) {
            float4 B = scene[S25_ALL + i];
            float2 l = float2(d.x * B.y - d.y * B.x, d.x * B.x + d.y * B.y);
            float ty = l.y / 1.4;                           // -1 at the open base, 1 at the crown
            float ax = abs(l.x) / mix(0.62, 1.0, smoothstep(-1.0, 0.4, ty));
            float e = ax * ax * ax + pow(abs(ty), ty > 0.0 ? 3.5 : 9.0);
            float aa = 3.0 * px * A.z;
            float body = smoothstep(1.0 + aa, 1.0 - aa, e);
            float flame = exp(-(l.x * l.x * 1.6 + (ty + 0.85) * (ty + 0.85) * 2.2));
            float3 lamp = mix(scene[S25_PAPER + 1].rgb, u.col2.rgb, flame) + scene[S25_PAPER + 2].rgb * flame * flame;
            lamp *= (1.0 - 0.22 * ax * ax) * (1.0 - 0.4 * smoothstep(0.1, 1.0, ty));     // round, and dimmer at the crown
            col = mix(col, lamp * (0.55 + 0.9 * B.z) * (0.08 + 0.92 * B.w), body * saturate(B.w * 12.0));
        }
    }

    if (dep > 0.0) {                                        // still water: dimmer, and darker close in
        col = col * mix(0.82, 0.42, smoothstep(0.0, 0.7, dep)) + 0.026 * u.col0.rgb;
    }
    if (abs(dep) < 0.25) col += (0.33 * u.col1.rgb + 0.14 * u.col0.rgb) * 0.2 * exp(-abs(dep) * 34.0);    // mist on the far shore
    col *= 1.0 - 0.14 * length(p);
    return float4(s_dither(grain(s_tonemap(col, 0.5, 0.95), in.position, u.res, nt), in.position, nt), 1.0);
}

// ======================================================================
// SHADER 26 — Moonlit sea
// ======================================================================
// A fixed eye a meter above open water, looking out to a low moon. The sea is
// fourteen directional swells summed in closed form with an analytic slope.
// Each swell fades out once it shrinks below a pixel, and the slope variance
// it takes with it widens the moon's highlight, so the glints near the eye
// blur into a smooth moon path toward the horizon instead of shimmering; once
// the rest are all sub-pixel the loop stops and adds their variance from a
// table. A click is a fish jumping: setup_fs26_sea casts the click onto the
// water and keeps its time, so the rings spread for fourteen seconds.
// opt = (swell, moon size, clouds, stars); col0 night sky, col1 moonlight,
// col2 halo. Every color below is its default times (well / default well).
constant float S26_HZ  = 0.22;      // horizon, in p.y
constant float S26_F   = 1.6;       // focal length
constant float S26_EYE = 1.0;       // eye height above the water
constant float3 S26_NIGHT = float3(0.46, 0.67, 1.00);   // the default wells
constant float3 S26_MOON  = float3(1.00, 0.96, 0.88);
constant float3 S26_HALO  = float3(0.67, 0.79, 1.00);
constant float4 S26_WAVE[14] = {    // (heading x, heading z, wavenumber, angular speed)
    float4(0.19867, -0.98007, 0.55000, 0.97509), float4(0.67500, -0.73782, 0.77550, 1.15785),
    float4(-0.56222, -0.82699, 1.09345, 1.37487), float4(0.74027, -0.67231, 1.54177, 1.63257),
    float4(0.06365, -0.99797, 2.17390, 1.93857), float4(-0.23054, -0.97306, 3.06520, 2.30193),
    float4(0.82701, -0.56219, 4.32193, 2.73339), float4(-0.48596, -0.87398, 6.09392, 3.24572),
    float4(0.45167, -0.89219, 8.59242, 3.85407), float4(0.48961, -0.87194, 12.11531, 4.57646),
    float4(-0.50365, -0.86391, 17.08259, 5.43425), float4(0.81962, -0.57290, 24.08646, 6.45281),
    float4(-0.19190, -0.98141, 33.96190, 7.66229), float4(0.01845, -0.99983, 47.88629, 9.09846),
};
constant float S26_PXREF = 2.0 / 559.0;   // look scale, in p: one pixel at renderScale 0.5 on 1117 pt
constant float S26_TAIL[14] = {     // Σ (a·k)² over swells i.. (slope variance ×2 still to come)
    0.0310395, 0.028854, 0.0266636, 0.0244684, 0.0222684, 0.0200635, 0.0178538,
    0.0156392, 0.0134197, 0.0111954, 0.00896615, 0.006732, 0.00449293, 0.00224894,
};

// scene[0] = (splash xz on the water, splash time, last frame's click), scene[1].x = tag
kernel void setup_fs26_sea(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                           uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    float4 s = scene[1].x == 2626.0 ? scene[0] : float4(0.0, 0.0, -1e4, 0.0);
    if (u.click > s.w + 0.01) {                      // a new click (click only ever decays otherwise)
        float2 c = aspectCorrectedMouse(u.clickPos, u.res);
        float dy = min(c.y - S26_HZ, -0.1);          // a click in the sky lands out near the horizon
        s.xy = float2(c.x, S26_F) * (S26_EYE / -dy);
        s.z = u.time;
    }
    s.w = u.click;
    scene[0] = s;
    scene[1] = float4(2626.0, 0.0, 0.0, 0.0);
}
// Height and slope (h, dh/dx, dh/dz) at unit swell; `lost` gathers the slope
// variance of everything filtered out below the pixel footprint fp.
static float3 s26_waves(float2 x, float t, float fp, thread float& lost) {
    float3 w = 0.0;
    float a = 0.085;
    lost = 0.0;
    for (int i = 0; i < 14; i++) {
        float4 c = S26_WAVE[i];
        float kf = c.z * fp;
        if (kf > 3.7) { lost += S26_TAIL[i]; break; }        // this and every finer swell: sub-pixel
        float f = exp(-0.5 * kf * kf);
        float ph = c.z * dot(c.xy, x) - c.w * t + float(i) * 1.93;
        float A = a * f, cp, sp = sincos(ph, cp);
        w.x  += A * sp;
        w.yz += A * c.z * cp * c.xy;
        lost += (1.0 - f * f) * a * a * c.z * c.z;
        a *= 0.71;
    }
    lost *= 0.5;
    return w;
}
static float3 s26_sky(float3 d, float3 m, float3 horizon, float3 halo) {
    float3 c = mix(horizon, horizon * float3(0.182, 0.225, 0.375), sqrt(saturate(d.y * 2.5)));
    float lc = log2(max(dot(d, m), 1e-4));
    return c + halo * (0.06 * exp2(3.0 * lc) + 0.16 * exp2(14.0 * lc) + 0.22 * exp2(220.0 * lc));
}
fragment float4 fs26_sea(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                         constant float4* scene [[buffer(1)]],
                         texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time, me = u.mouseEffects;
    float px = 2.0 / u.res.y;
    // Every feature (wave detail, glitter, star size) is sized at a fixed screen
    // scale, the Battery saver pixel on a 16" MBP, so higher resolutions draw the
    // same picture, only sharper. Only edge AA uses the real pixel.
    float pxL = max(px, S26_PXREF);
    float3 horizon = float3(0.055, 0.080, 0.120) * u.col0.rgb / S26_NIGHT;
    float3 moonC   = u.col1.rgb / S26_MOON;
    float3 halo    = float3(0.32, 0.38, 0.48) * u.col2.rgb / S26_HALO;
    float moonR = exp2((u.opt.y - 0.5) * 1.4);           // moon size, 0.62–1.6×

    // The cursor carries the moon along the horizon and lifts or lowers it.
    float3 m = normalize(float3(mix(0.32, (u.mouse.x - 0.5) * 1.6, me), mix(0.14, 0.06 + 0.2 * u.mouse.y, me), 1.0));
    float3 d = normalize(float3(p.x, p.y - S26_HZ, S26_F));
    float3 col;
    if (d.y > 0.0) {
        col = s26_sky(d, m, horizon, halo);
        float cm = dot(d, m);
        // Thin stratus, silvered near the moon; the Clouds slider lowers the
        // threshold and, past its default, lets the deck climb the sky.
        float cover = u.opt.z;
        float top = 0.5 + 1.6 * max(cover - 0.5, 0.0);
        float band = smoothstep(0.02, 0.12, d.y) * smoothstep(top, 0.2, d.y);
        float cl = 0.0;
        if (band * cover > 0.0) {
            float lo = mix(0.9, 0.1, cover);
            cl = vnoise(float2(p.x * 1.1 + t * 0.006, p.y * 7.0), nt) * 0.6
               + vnoise(float2(p.x * 2.6 - t * 0.004, p.y * 15.0) + 5.3, nt) * 0.4;
            cl = smoothstep(lo, lo + 0.35, cl) * band;
            col = mix(col, horizon * float3(1.27, 1.06, 0.92) + halo * float3(1.56, 1.45, 1.25) * pow(saturate(cm), 60.0), cl * 0.55);
        }

        // Stars: one candidate per cell, a reference pixel or so across, slowly breathing.
        float2 g = p * 60.0, ci = floor(g);
        float h = hash12(ci);
        if (h > 1.0 - 0.3 * u.opt.w) {
            float2 sp = ci + 0.15 + 0.7 * hash22(ci + 3.1);
            float sd = length(g - sp) / (60.0 * pxL);
            float star = exp(-sd * sd * 0.8) * (0.15 + 0.85 * pow(fract(h * 13.7), 4.0))
                       * (0.75 + 0.25 * sin(t * (0.4 + h) + h * 40.0));
            star *= smoothstep(0.02, 0.2, d.y) * smoothstep(0.985, 0.94, cm) * (1.0 - cl);
            col += star * float3(0.75, 0.82, 1.0) * 0.9;
        }

        // The moon, with faint maria.
        float rm = 0.03 * moonR;
        float th = sqrt(max(2.0 * (1.0 - cm), 0.0));
        if (th < rm + px) {
            float disk = smoothstep(rm + px / S26_F, rm - px / S26_F, th);
            float2 q = (d.xy / d.z - m.xy / m.z) / rm;
            float mare = vnoise(q * 1.7 + 3.0, nt) * 0.65 + vnoise(q * 3.9 + 9.0, nt) * 0.35;
            float3 moon = float3(1.0, 0.96, 0.88) * moonC * (2.4 - 0.8 * smoothstep(0.45, 0.7, mare)) * (1.0 - 0.25 * dot(q, q));
            col = mix(col, moon, disk * (1.0 - 0.6 * cl));
        }
    } else {
        float tt = S26_EYE / -d.y;
        float2 x = tt * d.xz;
        float fp = tt * pxL / (S26_F * sqrt(-d.y));           // (reference) pixel footprint on the water
        float swell = exp2((u.opt.x - 0.5) * 2.0);            // 0.5–2× the default sea state
        float lost;
        float3 w = s26_waves(x, t, fp, lost) * swell;
        lost *= swell * swell;

        // A fish jumped: a train of rings rides outward and settles.
        float4 s = scene[0];
        float age = t - s.z, glint = 0.0;
        if (age < 14.0 && me > 0.0) {
            float2 dv = x - s.xy;
            float r = length(dv) + 1e-4;
            const float k = 11.0;
            float x0 = r - 0.32 * age;
            float env = exp(-x0 * x0 / (0.02 + 0.06 * age)) * exp(-0.28 * age) * smoothstep(0.0, 0.3, age)
                      + 1.5 * exp(-r * r * 60.0) * exp(-2.0 * age);   // the splash itself
            float f = exp(-0.5 * k * k * fp * fp);
            float A = 0.022 * env;
            w.x  += A * f * sin(k * x0);
            w.yz += A * f * k * cos(k * x0) * dv / r;
            lost += 0.5 * (1.0 - f * f) * A * A * k * k;
            glint = min(env, 1.0) * f * pow(max(sin(k * x0 + 0.7), 0.0), 6.0);   // crests catch the moon
        }

        float3 n = normalize(float3(-w.y, 1.0, -w.z));
        float3 r = reflect(d, n);
        r.y = abs(r.y);
        float c5 = 1.0 - saturate(-dot(d, n)), c2 = c5 * c5;
        float fres = 0.02 + 0.98 * c2 * c2 * c5;
        float s2 = 0.0025 * moonR * moonR + 4.0 * lost;      // highlight lobe: moon disc, capillary ripples, unresolved swell
        float spec = exp(-(1.0 - dot(r, m)) / s2) * (0.0035 * moonR * moonR / s2);
        float fl = saturate(dot(n, m) * 2.5);
        col = horizon * float3(0.055, 0.112, 0.117)
            + fres * (s26_sky(r, m, horizon, halo) + float3(1.0, 0.95, 0.85) * moonC * spec * 9.0)
            + halo * float3(0.156, 0.171, 0.177) * fl * fl                // moonlight on the facets
            + halo * float3(0.206, 0.189, 0.175) * glint;
        col = mix(s26_sky(normalize(float3(d.x, 0.0, d.z)), m, horizon, halo), col, exp(-tt * 0.025));  // haze to the horizon
    }
    col *= 1.0 - 0.18 * length(p) * 0.5;
    return float4(grain(s_tonemap(col * 1.25, 0.6, 0.95), in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 27 — Zen garden (karesansui)
// ======================================================================
// Raked sand as a height field h = cos(2π·φ/S) of a "rake phase" φ: straight
// furrows φ ≈ y out in the open, and the level sets of a smooth union of
// distances around the stones, so a group shares its rings. Gradients are
// analytic, so the low sun picks out every furrow without derivatives.
// setup_fs27_zen keeps the cursor's recent path (a ring of points, each
// stamped with its time) and the pebbles clicks have placed; the rake's tines
// comb grooves along that path which heal back over half a minute.
// opt = (relief, sun height, leaf shade, heal time); col0 gravel, col1 stone,
// col2 sunlight.
constant float S27_S    = 0.046;    // rake tine spacing
constant float S27_W    = 2.6 * S27_S;  // half-width of the cursor's rake
constant int   S27_PATH = 32;       // path ring: scene[26 .. 57]
static inline float s27_heal(constant Uniforms& u) { return 36.0 * exp2((u.opt.w - 0.5) * 4.0); }   // 9–144 s
constant int   S27_P0   = 26;
constant int   S27_PEB  = 58;       // pebbles: scene[58 .. 61]; scene[62].x = newest pebble
constant float S27_TAG  = 2727.0;   // scene[63] = (tag, -, last frame's click, newest path point)

kernel void setup_fs27_zen(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                           uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    float4 hd = scene[63];
    if (hd.x != S27_TAG) {                           // first run, or another shader used the buffer
        hd = float4(S27_TAG, 0.0, 0.0, 0.0);
        for (int k = 0; k < S27_PATH; k++) scene[S27_P0 + k] = 0.0;
        for (int k = 0; k < 4; k++) scene[S27_PEB + k] = 0.0;
        scene[62] = 0.0;
    }
    int head = int(hd.w);
    float4 last = scene[S27_P0 + head];
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    if (u.mouseEffects > 0.5 && (last.w != S27_TAG + float(head) || distance(m, last.xy) > 0.04)) {
        head = (head + 1) % S27_PATH;
        scene[S27_P0 + head] = float4(m, u.time, S27_TAG + float(head));
        hd.w = float(head);
    }
    if (u.click > hd.z + 0.01) {                     // a new click: set down a pebble
        int k = (int(scene[62].x) + 1) % 4;
        scene[62].x = float(k);
        scene[S27_PEB + k] = float4(aspectCorrectedMouse(u.clickPos, u.res), u.time, S27_TAG);
    }
    hd.z = u.click;
    scene[63] = hd;
    // Bounds of the still-visible grooves for each run of 8 segments
    // (scene[2..5], redone every frame), so most pixels skip most of the path.
    // Segment k runs from the point k steps back to the one k−1 back (k = 0: to the cursor).
    float4 bb[4] = { float4(m, m), float4(1e3, 1e3, -1e3, -1e3), float4(1e3, 1e3, -1e3, -1e3), float4(1e3, 1e3, -1e3, -1e3) };
    float heal = s27_heal(u);
    for (int k = 0; k < S27_PATH; k++) {
        int ix = (head - k + S27_PATH) % S27_PATH;
        float4 q = scene[S27_P0 + ix];
        if (q.w != S27_TAG + float(ix) || u.time - q.z > heal) continue;
        int c0 = k / 8, c1 = min((k + 1) / 8, 3);
        bb[c0] = float4(min(bb[c0].xy, q.xy), max(bb[c0].zw, q.xy));
        bb[c1] = float4(min(bb[c1].xy, q.xy), max(bb[c1].zw, q.xy));
    }
    for (int c = 0; c < 4; c++) scene[2 + c] = bb[c] + float4(-1.0, -1.0, 1.0, 1.0) * S27_W;
}
constant float4 S27_SHAPE[7] = {                   // per-island outline phases (cos φ₁, sin φ₁, cos φ₂, sin φ₂)
    float4(1.0000, 0.0000, 1.0000, 0.0000),   float4(0.2675, 0.9636, -0.9710, 0.2392),
    float4(-0.8569, 0.5155, 0.8855, -0.4646), float4(-0.7259, -0.6878, -0.7486, 0.6630),
    float4(0.4685, -0.8835, 0.5683, -0.8228), float4(0.9766, 0.2151, -0.3549, 0.9349),
    float4(0.0540, 0.9985, 0.1209, -0.9927),
};
// Polynomial smooth min; its gradient is exactly the h-blend of the two.
static float s27_smin(float a, float b, float k, thread float2& ga, float2 gb) {
    float h = saturate(0.5 + 0.5 * (b - a) / k);
    ga = mix(gb, ga, h);
    return mix(b, a, h) - k * h * (1.0 - h);
}
fragment float4 fs27_zen(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                         constant float4* scene [[buffer(1)]],
                         texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time, aspect = u.res.x / u.res.y;
    float px = 2.0 / u.res.y;
    const float TAU = 2.0 * PI;
    // Sun height: 14°–42°, 24° by default; shadows stretch as 1/tan.
    float elev = 0.4241 * exp2((u.opt.y - 0.5) * 1.6);
    const float2 away = float2(0.8804, -0.4742);          // the shadows' heading
    float3 L = float3(-away * cos(elev), sin(elev));
    float lenS = 0.4512 / tan(elev);

    // Open sand: long furrows with a slow, breathing sway.
    float w1 = 0.9 * p.x + 0.7 + 0.5 * sin(t * 0.021), w2 = 2.3 * p.x - t * 0.017;
    float phiP = p.y + 0.035 * sin(w1) + 0.012 * sin(w2);
    float2 gP = float2(0.035 * 0.9 * cos(w1) + 0.012 * 2.3 * cos(w2), 1.0);

    // Islands: three set stones and up to four placed pebbles. F = smooth union
    // of (distance past the island's edge − its ring band); F < 0 is ringed sand.
    float F = 1e3; float2 gF = float2(0.0, 1.0);
    float stoneD = 1e3; float2 stoneV = 0.0; float stoneR = 1.0, stoneId = 0.0;
    float shadow = 0.0, placed = -1e4, pw = 0.0;   // the newest-weighted pebble ring band here: when, and how much
    for (int j = 0; j < 7; j++) {
        float2 c; float R, rings, tz = -1e4;
        if (j == 0)      { c = float2(-0.50 * aspect,  0.22); R = 0.165; rings = 6.0; }
        else if (j == 1) { c = float2(-0.30 * aspect,  0.00); R = 0.080; rings = 5.0; }
        else if (j == 2) { c = float2( 0.52 * aspect, -0.36); R = 0.120; rings = 6.0; }
        else {
            float4 pb = scene[S27_PEB + j - 3];
            if (pb.w != S27_TAG) continue;
            float age = t - pb.z;
            c = pb.xy; tz = pb.z;
            R = (0.035 + 0.02 * hash12(float2(pb.z, 1.7))) * smoothstep(0.0, 0.35, age);
            rings = 3.0 * smoothstep(0.2, 4.0, age);           // the rake circles it, ring by ring
        }
        // Outline R·(1 + 0.10 sin(2θ+φ₁) + 0.05 sin(3θ+φ₂)), multiple angles
        // expanded from cos θ, sin θ so the loop needs no trig.
        float2 v = p - c;
        float r = length(v) + 1e-5;
        float cs = v.x / r, sn = v.y / r;
        float s2 = 2.0 * sn * cs, c2 = cs * cs - sn * sn;
        float s3 = sn * (3.0 - 4.0 * sn * sn), c3 = cs * (4.0 * cs * cs - 3.0);
        float4 ph = S27_SHAPE[j];
        float edge  = R * (1.0 + 0.10 * (s2 * ph.x + c2 * ph.y) + 0.05 * (s3 * ph.z + c3 * ph.w));
        float dEdge = R * (0.20 * (c2 * ph.x - s2 * ph.y) + 0.15 * (c3 * ph.z - s3 * ph.w));   // d edge / dθ
        float dd = r - edge;
        float2 g = float2(cs, sn) - dEdge / r * float2(-sn, cs);
        if (dd < stoneD) { stoneD = dd; stoneV = v; stoneR = edge; stoneId = float(j); }
        float f = dd - rings * S27_S;
        float wj = smoothstep(0.5 * S27_S, -0.5 * S27_S, f);
        if (tz > -1e3 && wj > pw) { pw = wj; placed = tz; }
        F = s27_smin(f, F, 0.12, gF, g);
        // A long soft shadow thrown away from the low sun.
        float2 sv = v - away * R * (1.9 * lenS - 0.85);
        float2 sl = float2(dot(sv, away), dot(sv, float2(-away.y, away.x))) / (max(R, 1e-3) * float2(1.9 * lenS, 1.0));
        shadow = max(shadow, max(smoothstep(1.0, 0.5, length(sl)), 0.6 * smoothstep(0.035, 0.0, dd)) * step(1e-3, R));
    }
    // h = cos of the phase: the rings below F = 0 meet the open furrows at a ridge.
    float wz = smoothstep(0.2 * S27_S, -0.2 * S27_S, F);
    float h  = mix(cos(TAU * phiP / S27_S), cos(TAU * F / S27_S), wz);
    float2 g = mix(-sin(TAU * phiP / S27_S) * gP, -sin(TAU * F / S27_S) * gF, wz) * (TAU / S27_S);

    // The rake: the cursor's path, oldest segment first so newer passes comb over
    // older ones. Grooves made before a pebble landed are smoothed under its rings.
    const float h0 = h; const float2 g0 = g;
    if (u.mouseEffects > 0.0) {
        int head = int(scene[63].w);
        float2 m = aspectCorrectedMouse(u.mouse, u.res);
        float heal = s27_heal(u);
        for (int c = 3; c >= 0; c--) {
            float4 bb = scene[2 + c];
            if (any(p < bb.xy) || any(p > bb.zw)) continue;
            for (int k = c * 8 + 7; k >= c * 8; k--) {
                int ia = (head - k + S27_PATH) % S27_PATH, ib = (ia + 1) % S27_PATH;
                float4 a = scene[S27_P0 + ia];
                float4 b = k == 0 ? float4(m, t, 0.0) : scene[S27_P0 + ib];
                if (a.w != S27_TAG + float(ia) || (k > 0 && b.w != S27_TAG + float(ib))) continue;
                float2 ab = b.xy - a.xy, ap = p - a.xy;
                float ab2 = dot(ab, ab);
                float l = dot(ap, ab) / max(ab2, 1e-8);
                if (l < 0.0) continue;               // flat start, round end: the older segment's cap fills each bend
                l = min(l, 1.0);
                float2 dv = ap - ab * l;
                float dist = length(dv) + 1e-5;
                if (dist > S27_W) continue;
                float made = mix(a.z, b.z, l), age = t - made;
                float cover = smoothstep(S27_W, S27_W - 0.5 * S27_S, dist)
                            * smoothstep(0.0, 1e-4, ab2)                         // a resting rake leaves no mark
                            * (made > placed ? 1.0 : 1.0 - pw);
                float fresh = (1.0 - smoothstep(2.0, heal, age))                // heals
                            * saturate((float(S27_PATH - 1 - k) + l) / 5.0);    // the ring's tail, smooth along the path
                // Each pass replaces what it covers with its own half-healed furrows,
                // so overlapping neighbors at a joint don't double up.
                float ph = TAU * dist / S27_S;
                h = mix(h, mix(h0, cos(ph), fresh), cover);
                g = mix(g, mix(g0, -sin(ph) * (TAU / S27_S) * dv / dist, fresh), cover);
            }
        }
    }

    // Light: a low late-afternoon sun from the upper left, a cool sky above.
    float3 n = normalize(float3(-g * (0.003 * exp2((u.opt.x - 0.5) * 2.0)), 1.0));   // relief 0.5–2×
    // Dappled shade from an unseen maple at the top right, swaying slowly.
    float shade = min(1.4 * u.opt.z, 0.95);
    float canopy = shade * smoothstep(0.1 - (u.opt.z - 0.5) * 0.8, 1.2, p.x / aspect * 0.7 + p.y * 0.8);
    float dapple = 1.0;
    if (canopy > 0.0) {
        float2 lp = p * 2.6 + float2(0.05 * sin(t * 0.13), 0.04 * sin(t * 0.17 + 1.0));
        float leaf = vnoise(lp, nt) * 0.55 + vnoise(lp * 2.3 + 4.1, nt) * 0.3 + vnoise(lp * 5.1 + 8.7, nt) * 0.15;
        dapple = 1.0 - smoothstep(0.42, 0.58, leaf) * canopy;
    }
    float3 sun = u.col2.rgb * 1.7;
    float diff = max(dot(n, L), 0.0);
    float3 sand = u.col0.rgb * (0.97 + 0.06 * vnoise(p * 140.0, nt));
    float3 col = sand * (sun * diff * dapple * (1.0 - 0.7 * shadow)
                       + float3(0.40, 0.46, 0.58) * 0.42 * (0.88 + 0.12 * h) * (1.0 - 0.3 * shadow));

    // Stones: weathered granite domes with a moss collar.
    float body = smoothstep(px * 1.2, -px * 1.2, stoneD);
    if (body > 0.0) {
        float rho = saturate(length(stoneV) / stoneR);
        float2 q = stoneV / stoneR * 3.0 + stoneId * 7.3;
        float tex = vnoise(q, nt) * 0.6 + vnoise(q * 2.7, nt) * 0.4;
        float speck = vnoise(q * 11.0, nt);
        float2 bump = float2(vnoise(q * 1.6 + 0.3, nt), vnoise(q * 1.6 + 5.1, nt)) - 0.5;
        float3 sn = normalize(float3(stoneV / stoneR + bump * 0.35, sqrt(max(1.0 - rho * rho, 0.0)) + 0.2));
        float3 rock = mix(float3(0.30, 0.30, 0.29), float3(0.52, 0.50, 0.46), tex) * (0.85 + 0.3 * speck);
        rock = mix(rock, float3(0.22, 0.27, 0.13), smoothstep(0.75, 1.0, rho) * smoothstep(0.4, 0.65, tex) * 0.7);
        rock *= u.col1.rgb / float3(0.52, 0.50, 0.46);       // tinted by the STONE well (its default is the light tone)
        float sd = saturate(dot(sn, L) * 0.85 + 0.15);
        float sp = pow(max(dot(reflect(-L, sn), float3(0, 0, 1)), 0.0), 10.0);
        float3 sc = rock * (sun * sd * dapple + float3(0.40, 0.46, 0.58) * (0.25 + 0.35 * sn.z))
                  + sun * float3(0.035, 0.0375, 0.0396) * sp * dapple;
        col = mix(col, sc, body);
    }
    col *= 1.0 - 0.22 * length(p) * 0.5;
    return float4(grain(s_tonemap(col, 0.45, 1.0), in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 28 — Snowfall in a pine forest
// ======================================================================
// Night snow over ranks of spruce that fade back into mist. The view is a
// stack of depths composited front to back: five sheets of flakes interleaved
// with five bands of forest and the fog between them (denser near the
// ground), so far ridges go pale and the walk stops at the first opaque band.
// A flake sheet is a grid of cells holding at most one flake each. Every
// sheet has the same cell size in the world, so one fall-and-drift offset,
// kept in cells, moves them all with the right parallax; setup_fs28_snow
// integrates it, so the wind can change without anything jumping. It also
// walks the moon and keeps the last gust. The cursor is a breeze: it leans
// the fall and twists the flakes around it. A click throws a gust that
// swirls them away and lets them settle back, and shakes a puff of powder
// off a bough.
// opt = (snowfall, wind, fog, flake size); col0 night, col1 moonlight, col2 snow.
constant float S28_HZ    = 0.02;     // horizon, in p.y
constant float S28_EYE   = 0.6;      // eye height, in world units
constant float S28_CELL  = 0.16;     // a flake's cell, in world units
constant float S28_FALL  = 0.30;     // fall speed, world units per second
constant float S28_FOCUS = 2.5;      // the depth in focus: nearer and farther flakes blur
constant float S28_TAG   = 2828.0;
constant float3 S28_NIGHT = float3(0.40, 0.56, 1.00);   // the default night well

// scene[0] = (drift, fall) in cells, wrapped at 289 like the cell hash
// scene[1] = the clock, as s_tick keeps it;  scene[2] = (gust center in p, gust time, last frame's click)
// scene[3] = (moon center in p, -, -);  scene[4].x = tag
kernel void setup_fs28_snow(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                            uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    bool ok = scene[4].x == S28_TAG;
    float dt = min(u.dt, 0.1);
    float4 st = ok ? scene[1] : float4(floor(glmod(u.time, 3600.0)), S28_TAG, fract(u.time), 0.0);
    float2 clk = s_tick(st, S28_TAG, dt);
    float a = (clk.x + clk.y) * S_HOUR;
    // The slider's steady breeze with slow gusts in it, and the cursor's lean.
    float gust = 0.55 * sin(a * 23.0) + 0.30 * sin(a * 61.0 + 1.0) + 0.15 * sin(a * 149.0 + 2.0);
    float wind = u.opt.y * 0.9 * (1.0 + 0.4 * gust) + 0.08 * gust + u.mouseEffects * (u.mouse.x - 0.5) * 1.1;
    float v = dt * S28_FALL / S28_CELL * mix(0.8, 1.25, u.opt.x);      // heavier snow falls a little faster
    float2 s = ok ? scene[0].xy : 0.0;
    scene[0] = float4(glmod(s.x + v * wind, 289.0), glmod(s.y + v, 289.0), 0.0, 0.0);
    scene[1] = float4(clk.x, S28_TAG, clk.y, 0.0);
    float4 g = ok ? scene[2] : float4(0.0, 0.0, -1e4, 0.0);
    if (u.click > g.w + 0.01 && u.mouseEffects > 0.5) { g.xy = aspectCorrectedMouse(u.clickPos, u.res); g.z = u.time; }
    g.w = u.click;
    scene[2] = g;
    float aspect = u.res.x / u.res.y;               // the moon wanders a slow loop, once an hour
    scene[3] = float4(aspect * (0.30 + 0.14 * sin(a)), 0.62 + 0.07 * cos(a), 0.0, 0.0);
    scene[4] = float4(S28_TAG, 0.0, 0.0, 0.0);
}

// One sheet of flakes at depth z: their opacity at p. off = (drift, fall), in cells.
// Sizes are in screen units; a flake finer than a pixel is drawn pixel-sized and
// fainter. Out of focus a flake spreads its light over a wider, dimmer disc.
static float s28_flakes(float2 p, float z, float2 off, float seed, float fill, float size, float th, float px) {
    float cs = S28_CELL / z;
    float2 q = float2(p.x / cs - off.x, p.y / cs + off.y) + seed * float2(37.1, 11.3);
    float2 id = floor(q);
    id -= 289.0 * floor(id / 289.0);
    float h = hash12(id + seed * 0.37);
    if (h >= fill) return 0.0;
    float3 n = fract(h / fill * float3(1.0, 57.0, 131.0));   // one hash, several digits of it
    float2 j = fract(n.x * float2(211.0, 307.0));
    float r = 0.012 * size * (0.55 + 0.9 * n.y * n.y) / z;
    float b = 0.016 * abs(1.0 / z - 1.0 / S28_FOCUS);
    float R = max(r + b, 0.75 * px);
    // It wanders the cell (sways side to side, bobs a little) but never leaves it.
    float room = max(0.5 - R / cs, 0.0);
    float sway = min(0.14, 0.5 * room);
    float w = floor(260.0 + 520.0 * n.z) * S_HOUR * th + j.x * 6.2832;  // 0.45–1.4 rad/s, whole turns an hour
    float cw, sw = sincos(w, cw);                    // a sway, with a bob at twice its rate
    float2 c = 0.5 + (j - 0.5) * 2.0 * (room - sway) + sway * float2(sw, 0.6 * sw * cw);
    float d = length(fract(q) - c) * cs;
    if (d >= R) return 0.0;
    float soft = min(R, 0.5 * b + px);
    return smoothstep(R, R - soft, d) * 0.95 * (r * r) / (R * R) * (0.8 + 0.2 * cw);   // tumbling
}

struct S28Lit { float3 needle, snowLit, snowShade, ground; float moonX; float th; };

// Ground height (world) at world x, depth z: the land rises with distance into low hills.
static inline float s28_hill(float x, float z, float seed) {
    return 0.016 * z * z + (0.03 + 0.03 * z) * (0.6 * sin(0.7 * x + seed) + 0.4 * sin(1.9 * x + 2.0 * seed));
}
// One band of forest at depth z: spruce on a snowy rise. Returns its coverage of p and
// sets col to its (unfogged) color. keep = the share of spots with a tree; scale = tree
// size; edge widens the antialiasing so far bands stay soft; gap = the clearing in the
// middle (screen units) that the framing band leaves open.
static float s28_forest(float2 p, float z, float seed, float keep, float scale, float edge, float gap, float px,
                        S28Lit L, texture2d<float> nt, thread float3& col) {
    float x = p.x * z + seed * 31.7;                 // world x
    float y = S28_EYE + (p.y - S28_HZ) * z;          // the ray's height at depth z
    float pw = px * z * edge;
    if (y > 0.016 * z * z + 0.03 * z + 0.03 + 1.31 * scale) { col = 0.0; return 0.0; }   // above every hill and treetop
    float G = s28_hill(x, z, seed);
    float ground = saturate((G - y) / pw + 0.5);
    float cover = 0.0, snow = 0.0, side = 0.0;
    // A tree per cell at most, kept within 0.2 cells of its middle and at most 0.6
    // cells wide either side, so only this cell and the nearer neighbor can reach x.
    float S = 0.36 * scale;
    if (y < G + 1.35 * scale && abs(p.x) > gap - 0.3 * scale / z) {   // under the tallest tree's top
        float xs = x / S, ci = floor(xs);
        for (int k = 0; k < 2; k++) {
            float c, cx;
            float3 n;
            if (gap > 0.0) {                         // the framing band: one tree each side of the clearing
                c = float(k) + 5.0;
                n = k == 0 ? float3(0.3, 0.8, 0.6) : float3(0.7, 0.5, 0.2);
                cx = seed * 31.7 + (k == 0 ? -1.0 : 1.04) * gap * z;
            } else {
                c = ci + (k == 0 ? 0.0 : (fract(xs) < 0.5 ? -1.0 : 1.0));
                float h = hash12(float2(c, seed));
                if (h >= keep) continue;
                n = fract(h / keep * float3(1.0, 29.0, 71.0));
                cx = (c + 0.5 + (n.x - 0.5) * 0.4) * S;
            }
            float H = (0.75 + 0.55 * n.y) * scale;
            float W = (0.16 + 0.06 * fract(n.z * 7.0)) * H;
            if (abs(x - cx) > W + pw) continue;
            // Its base follows the hill under the pixel: a shear of a few percent at most.
            float2 v = float2(x - cx, y - G + 0.04 * scale);
            if (v.y > H) continue;
            float yy = v.y / H;
            float ty = yy * floor(6.0 + 4.0 * n.z + 4.0 * (scale - 1.0)) + n.x * 7.0 + 0.3 * sin(yy * 11.0 + c);   // the tiers of branches, unevenly spaced
            float f = fract(ty);
            float reach = 0.8 + 0.4 * hash12(float2(floor(ty * 2.0), c + seed));
            if (z < 3.0) reach *= 0.92 + 0.16 * hash12(float2(floor(ty * 7.0), c - seed));   // and ragged clumps of needles, near enough to see
            float taper = 1.0 - yy;
            float hw = W * (taper * (0.40 + 0.60 * (1.0 - f) * sqrt(1.0 - f) * reach) + 0.015);
            float e = hw - abs(v.x);                 // how far inside the silhouette
            float cv = saturate(e / pw + 0.5);
            if (cv > cover) {
                cover = cv;
                if (z > 3.0) continue;               // too far to make out snow on the boughs
                // Snow lies in a crisp, lumpy layer along the upper slope of each tier,
                // brightest at its top edge.
                float lump = hash12(float2(floor(ty), c * 3.0 + sign(v.x)));
                float wb = (0.06 + 0.16 * lump) * W * taper * (0.7 + 0.3 * sin(v.x / W * 23.0 + lump * 40.0))
                         * smoothstep(0.02, 0.14, f) * smoothstep(1.0, 0.6, f) * step(0.25, lump);
                snow = smoothstep(wb + pw, wb - pw, e) * (0.6 + 0.4 * smoothstep(wb, 0.0, e));
                side = v.x * (L.moonX - p.x);
            }
        }
    }
    float3 tree = mix(L.needle, side > 0.0 ? L.snowLit : L.snowShade, snow);
    float3 g = L.ground;
    if (z < 2.0 && ground > 0.0) {
        // Drifts on the flat ground in front of the band, seen in perspective.
        float zg = (S28_EYE - 0.02) / max(S28_HZ - p.y, 0.05);
        g *= 0.78 + 0.4 * vnoise(float2(p.x * zg * 2.2, zg * 5.0) + seed, nt);
        float2 sc = p * 110.0, si = floor(sc);       // and glints, here and there
        float sh = hash12(si + seed);
        if (sh > 0.97) {
            float tw = sin(floor(300.0 + 900.0 * fract(sh * 91.0)) * S_HOUR * L.th + sh * 40.0);
            g += L.snowLit * 2.5 * max(tw, 0.0) * smoothstep(0.35, 0.0, length(sc - si - 0.5));
        }
    }
    col = mix(tree, g, ground);
    return max(cover, ground);
}
// Fog between depths za and zb along this pixel's ray. fog = (haze, ground mist) densities.
static inline void s28_fog(thread float3& col, thread float& T, float y, float za, float zb, float2 fog, float3 fogC) {
    float zm = 0.5 * (za + zb);
    float hg = max(S28_EYE + (y - S28_HZ) * zm - 0.016 * zm * zm, 0.0);   // the ray's height above the ground there
    float e = exp(-(zb - za) * (fog.x * (0.35 + 0.65 * exp(-hg * 1.2)) + fog.y * exp(-hg * 4.0)));
    col += T * (1.0 - e) * fogC;
    T *= e;
}
static inline void s28_snow(thread float3& col, thread float& T, float a, float3 c) {
    col += T * a * c;
    T *= 1.0 - a;
}
fragment float4 fs28_snow(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                          constant float4* scene [[buffer(1)]],
                          texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float px = 2.0 / u.res.y, me = u.mouseEffects;
    float2 off = scene[0].xy;
    float th = scene[1].x + scene[1].z;
    float2 moon = scene[3].xy;
    float3 nightK = u.col0.rgb / S28_NIGHT;
    float3 moonL = u.col1.rgb, snowA = u.col2.rgb;

    // Light: hazy moonlight scattered in the falling snow, brightest around the moon.
    float2 dm = p - moon;
    float d2 = dot(dm, dm);
    float glow = exp(-d2 * 2.0);
    float3 fogC = float3(0.050, 0.064, 0.098) * nightK + moonL * (0.035 + 0.10 * glow);
    float3 flakeC = snowA * (moonL * 0.45 + fogC * 1.5) + moonL * 0.4 * glow;
    S28Lit L;
    L.needle    = float3(0.006, 0.010, 0.012) * nightK + moonL * 0.004;
    L.snowLit   = snowA * (moonL * 0.30 + fogC * 0.6);
    L.snowShade = snowA * (moonL * 0.08 + fogC * 0.9);
    L.ground    = snowA * (moonL * 0.20 + fogC * 1.2);
    L.moonX = moon.x;
    L.th = th;

    // Mist drifts in slow banks (256 noise units an hour: seamless at the clock's wrap).
    float mist = vnoise(float2(p.x * 2.2 + th * (256.0 / 3600.0), p.y * 5.0), nt);
    float fogK = exp2((u.opt.z - 0.5) * 2.4);
    float2 fog = float2(0.20, 1.3 * (0.3 + 1.4 * mist)) * fogK;

    // The breeze: flakes near the cursor twist around it; a click's gust swirls
    // wider and pushes them out, then lets go so they settle back.
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    float2 v = p - m;
    float2 q = m + rot(me * 0.9 * exp(-dot(v, v) * 6.0)) * v;
    float4 g = scene[2];
    float age = u.time - g.z, puff = 0.0;
    if (me > 0.0 && age < 10.0) {
        float2 w = q - g.xy;
        float rg = 0.16 + 0.22 * sqrt(age);
        float env = smoothstep(0.0, 0.5, age) * exp(-age * 0.45) * exp(-dot(w, w) / (rg * rg));
        q = g.xy + rot(2.6 * env) * w * (1.0 - 0.3 * env);
        // ...and shakes a puff of powder off a bough: it blooms, sinks and thins away.
        float2 pc = g.xy + float2(0.05, -0.06) * age;
        float R = 0.05 + 0.2 * (1.0 - exp(-age * 0.9));
        float2 v2 = (p - pc) / R;
        float r2 = dot(v2, v2);
        if (r2 < 6.0)
            puff = min(0.5, 0.42 * exp(-r2) * (0.3 + vnoise(v2 * 2.5 + g.xy * 17.0, nt)) * smoothstep(0.0, 0.2, age) * exp(-age * 0.55));
    }

    float fill = mix(0.05, 0.75, u.opt.x);
    float size = exp2((u.opt.w - 0.5) * 1.4);
    float3 col = 0.0, c;
    float T = 1.0, a;
    do {   // nearest first; stop once nothing behind can show
        // Each sheet of flakes is drawn in front of the fog of the stretch it opens.
        s28_snow(col, T, puff, flakeC * 0.8);
        s28_snow(col, T, s28_flakes(q, 0.45, off, 1.0, fill, size, th, px), flakeC);
        s28_fog(col, T, p.y, 0.0, 0.7, fog, fogC);
        a = s28_forest(p, 0.7, 4.0, 1.0, 1.6, 1.0, 0.7 * u.res.x / u.res.y, px, L, nt, c);
        col += T * a * c; T *= 1.0 - a;
        if (T < 0.004) break;
        s28_snow(col, T, s28_flakes(q, 0.95, off, 2.0, fill, size, th, px), flakeC);
        s28_fog(col, T, p.y, 0.7, 1.25, fog, fogC);
        a = s28_forest(p, 1.25, 7.0, 0.55, 1.0, 1.0, 0.0, px, L, nt, c);
        col += T * a * c; T *= 1.0 - a;
        if (T < 0.004) break;
        s28_snow(col, T, s28_flakes(mix(p, q, 0.85), 1.7, off, 3.0, fill, size, th, px), flakeC);
        s28_fog(col, T, p.y, 1.25, 2.3, fog, fogC);
        a = s28_forest(p, 2.3, 11.0, 0.7, 1.0, 1.2, 0.0, px, L, nt, c);
        col += T * a * c; T *= 1.0 - a;
        if (T < 0.004) break;
        s28_snow(col, T, s28_flakes(mix(p, q, 0.6), 3.0, off, 4.0, fill, size, th, px), flakeC);
        s28_fog(col, T, p.y, 2.3, 4.2, fog, fogC);
        a = s28_forest(p, 4.2, 13.0, 0.8, 1.0, 1.5, 0.0, px, L, nt, c);
        col += T * a * c; T *= 1.0 - a;
        if (T < 0.004) break;
        s28_snow(col, T, s28_flakes(mix(p, q, 0.4), 5.6, off, 5.0, fill, size, th, px), flakeC);
        s28_fog(col, T, p.y, 4.2, 8.0, fog, fogC);
        a = s28_forest(p, 8.0, 17.0, 0.85, 1.0, 2.0, 0.0, px, L, nt, c);
        col += T * a * c; T *= 1.0 - a;
        if (T < 0.004) break;
        // The sky: thin cloud drifting over a hazy moon.
        float cl = vnoise(float2(p.x * 1.4 + th * (256.0 / 3600.0), p.y * 2.8 + 7.0), nt);
        float veil = 0.6 + 0.5 * cl;
        float3 top = float3(0.006, 0.009, 0.018) * nightK
                   + moonL * (0.05 * exp(-d2 * 0.7) + 0.14 * exp(-d2 * 6.0) + 0.25 * exp(-d2 * 40.0)) * veil;
        float3 sky = mix(fogC, top, smoothstep(-0.05, 0.7, p.y - S28_HZ));
        sky += moonL * 1.1 * smoothstep(0.046, 0.038, sqrt(d2)) * (1.15 - 0.5 * cl);
        col += T * sky;
    } while (false);
    col *= 1.0 - 0.10 * length(p) * 0.5;
    return float4(s_dither(grain(s_tonemap(col * 1.1, 0.5, 0.95), in.position, u.res, nt), in.position, nt), 1.0);
}

// ======================================================================
// SHADER 29 — Northern lights
// ======================================================================
// Aurora curtains over a snowy range and a frozen lake, seen from a camera
// tilted up so their rays lean in toward the zenith. A curtain is a vertical
// sheet hanging along a folded line (three traveling sine folds, seen from
// above), lit from a ragged lower border up through green into a faint
// red-violet top and broken into rays by noise along the sheet. Two curtains
// are marched (see s29_sheet); a third, far off behind the range, is only its
// glow. Where a ray grazes a fold it stays inside the sheet for long, so
// folds turn into the bright edges real curtains show. The lake mirrors the
// sky at a lower step count. setup_fs29_aurora keeps the fold phases on its
// own clock (the Activity slider is its speed), the cursor's pull and the
// last click: the cursor draws the curtains toward it, a click sends a slow
// surge of light running both ways along them.
// opt = (activity, height, stars, glow); col0 low (the border), col1 high (the top fringe), col2 sky.
constant float S29_HZ    = -0.45;    // the lake's far shore, in p.y
constant float S29_F     = 1.3;      // focal length
constant float S29_W     = 0.28;     // a curtain's thickness scale, in world units
constant float S29_TAG   = 2929.0;
constant float S29_PXREF = 2.0 / 447.0;   // look scale: one pixel at renderScale 0.4 on 1117 pt
constant float3 S29_SKY  = float3(0.30, 0.45, 1.00);   // the default sky well
constant float3 S29_K    = float3(0.45, 1.10, 2.30);   // fold wavenumbers, per world unit
constant float4 S29_SHEET[2] = {     // (mean distance, lower border altitude, brightness, seed)
    float4(3.4, 1.35, 1.00, 0.0), float4(6.0, 1.45, 0.75, 37.0),
};
constant float3 S29_RATE[2] = {      // fold phase speeds, in turns an hour (whole: seamless at the wrap)
    float3(41.0, -67.0, 113.0), float3(-29.0, 53.0, -97.0),
};

// scene[0] = the clock, as s_tick keeps it;  scene[1] = (click in p, click time, last frame's click)
// scene[2] = (ray time, faster ray time, patch drift, tag)
// scene[4 + i] = sheet i's fold phases;  scene[8 + i] = its fold amplitudes, reach
// scene[12 + i] = (the cursor's x on sheet i, pull toward it, click's x on it, -)  (i < 2)
kernel void setup_fs29_aurora(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                              uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    bool ok = scene[2].w == S29_TAG;
    float dt = min(u.dt, 0.1);
    float act = u.opt.x;
    float4 st = ok ? scene[0] : float4(floor(glmod(u.time, 3600.0)), S29_TAG, fract(u.time), 0.0);
    float2 clk = s_tick(st, S29_TAG, dt * mix(0.4, 1.7, act));
    float th = clk.x + clk.y, a = th * S_HOUR;
    scene[0] = float4(clk.x, S29_TAG, clk.y, 0.0);
    // Noise coordinates that advance a whole number of 256-unit lattice periods an hour.
    scene[2] = float4(glmod(th * (512.0 / 3600.0), 256.0), glmod(th * (1024.0 / 3600.0), 256.0),
                      glmod(th * (256.0 / 3600.0), 256.0), S29_TAG);
    float4 c = ok ? scene[1] : float4(0.0, 0.0, -1e4, 0.0);
    if (u.click > c.w + 0.01 && u.mouseEffects > 0.5) { c.xy = aspectCorrectedMouse(u.clickPos, u.res); c.z = u.time; }
    c.w = u.click;
    scene[1] = c;
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    const float pc = 0.9384, ps = 0.3249;          // the camera's pitch, as in s29_view
    float3 dm = float3(m.x, m.y * pc + S29_F * ps, S29_F * pc - m.y * ps);
    float3 dc = float3(c.x, c.y * pc + S29_F * ps, S29_F * pc - c.y * ps);
    float amp = mix(0.5, 1.35, act);
    for (int k = 0; k < 2; k++) {
        float4 sh = S29_SHEET[k];
        float fk = float(k);
        float3 ph = S29_RATE[k] * a + float3(1.3, 4.1, 2.2) * (fk + 1.0);
        ph -= 2.0 * PI * floor(ph / (2.0 * PI));
        scene[4 + k] = float4(ph, 0.0);
        // The folds breathe: deeper for a few minutes, then slacker.
        float3 am = float3(1.00, 0.50, 0.07) * amp * (1.0 + 0.3 * sin(a * float3(3.0, 5.0, 7.0) + fk * 2.0));
        // The cursor pulls the sheet's lower border toward its height: nearer when it is high.
        float zt = sh.y * dm.z / max(dm.y, 0.05);
        float pull = u.mouseEffects * clamp(zt - sh.x, -0.45 * sh.x, 0.5 * sh.x) * 0.8;
        float4 cp = ok ? scene[12 + k] : float4(0.0);
        cp.y = mix(cp.y, pull, 1.0 - exp(-dt * 1.5));
        if (u.mouseEffects > 0.5) cp.x = dm.x / dm.z * sh.x;   // off: the bend fades where it is
        cp.z = dc.x / dc.z * sh.x;
        scene[12 + k] = cp;
        scene[8 + k] = float4(am, am.x + am.y + am.z + abs(cp.y) + 2.2 * S29_W);
    }
}

// One curtain's light along direction d (any length, d.z > 0); sh, ph, am, cp as the
// kernel lays them out, pulse = (age, strength). The depths the folds can reach are cut
// into `steps` pieces; within each, the ray's offset from the sheet is taken as linear,
// so the sheet's density exp(-g²) integrates exactly (through erf). A run of pieces the
// sheet adds to is one crossing: its light is read once, at the run's density-weighted
// position, so the costly part runs once or twice per curtain, not once per step. A ray
// that grazes a fold stays inside the sheet for a long run: the fold's bright edge.
static inline float s29_erf(float x) {          // tanh(x (2/√π + 0.1 x²)), its tanh a Padé form: all ALU, within 2%
    float y = clamp(x * (1.1283792 + 0.1009 * x * x), -3.0, 3.0), y2 = y * y;
    return y * (27.0 + y2) / (27.0 + 9.0 * y2);
}
// The light of one crossing of total density I at mean position X, height h; rip = the
// border ripple there (the fold harmonics' sin k₂X, cos k₃X).
static float3 s29_glow(float I, float X, float h, float2 rip, float4 sh, float4 cp, float4 rt, float2 pulse,
                       float hsc, float3 low, float3 high, texture2d<float> nt) {
    // The lower border ripples, and dips where a surge passes.
    float wave = 0.0;
    if (pulse.y > 0.001) {
        float xc = X - cp.z, xa = xc - 0.7 * pulse.x, xb = xc + 0.7 * pulse.x;
        wave = pulse.y * (exp(-xa * xa) + exp(-xb * xb) + 0.6 * exp(-xc * xc / (0.3 + pulse.x)));
    }
    float hh = h - (sh.y + 0.10 * rip.x + 0.09 * rip.y - 0.12 * wave);
    I = 1.2 * tanh(min(I, 6.0) / 1.2);              // an edge-on fold glows, but doesn't blow out
    float prof = smoothstep(-0.04, 0.03, hh) * (exp(-hh / (0.45 * hsc)) + 0.22 * exp(-hh / (2.0 * hsc)) + 0.9 * exp(-hh * 14.0));
    float r1 = vnoise(float2(X * 5.0 + sh.w, rt.x), nt), r2 = vnoise(float2(X * 13.0 + sh.w, rt.y), nt);
    float rays = 0.1 + 2.4 * (0.6 * r1 * r1 * r1 + 0.4 * r2 * r2);
    float patch = smoothstep(0.2, 0.7, vnoise(float2(X * 0.35 + rt.z, sh.w + 3.0), nt));
    float e = I * prof * mix(1.0, rays, smoothstep(-0.05, 0.4, hh)) * (0.12 + 1.3 * patch * patch) * (1.0 + 1.4 * wave);
    return e * mix(low, high, smoothstep(0.2, 1.4, hh / hsc));
}
// The cursor's bend: a smooth bump, (1 − x²/8)⁴ ≈ exp(−x²/2), all ALU.
static inline float s29_bump(float x) { float b = max(1.0 - 0.125 * x * x, 0.0); b *= b; return b * b; }
static float3 s29_sheet(float3 d, float4 sh, float4 ph, float4 am, float4 cp, float4 rt, float2 pulse,
                        int steps, float hsc, float3 low, float3 high, texture2d<float> nt) {
    float sx = d.x / d.z, sy = d.y / d.z;
    float z0 = sh.x - am.w, z1 = sh.x + am.w;
    if (z1 * sy < sh.y - 0.35) return 0.0;           // below the lower border all the way through
    float dz = (z1 - z0) / float(steps);
    float z = z0, X = z0 * sx, dX = dz * sx;
    float3 cs, sn = sincos(S29_K * X + ph.xyz, cs);
    float3 dc, ds = sincos(S29_K * dX, dc);
    const float iw = 1.0 / S29_W;
    float ga = (z - sh.x - dot(am.xyz, sn) - cp.y * s29_bump(X - cp.x)) * iw;
    float3 accC = 0.0;
    float4 run = 0.0;                                // the current crossing: Σ I, Σ I·X, Σ I·h, Σ I·sin k₂X
    float runC = 0.0;                                //   and Σ I·cos k₃X
    for (int k = 0; k < steps; k++) {
        float3 sb = sn * dc + cs * ds, cb = cs * dc - sn * ds;
        float Xb = X + dX, zb = z + dz;
        float gb = (zb - sh.x - dot(am.xyz, sb) - cp.y * s29_bump(Xb - cp.x)) * iw;
        if (min(abs(ga), abs(gb)) < 2.4 || ga * gb < 0.0) {   // the sheet is near in this piece
            float dg = gb - ga;
            float t = abs(dg) > 1e-5 ? saturate(-ga / dg) : 0.5;   // where |g| is least: the crossing, or the nearer end
            float I = abs(dg) < 0.25 ? dz * exp(-0.25 * (ga + gb) * (ga + gb))
                                     : dz * 0.8862269 * (s29_erf(gb) - s29_erf(ga)) / dg;
            run += I * float4(1.0, X + t * dX, (z + t * dz) * sy, mix(sn.y, sb.y, t));
            runC += I * mix(cs.z, cb.z, t);
        } else if (run.x > 0.0) {
            accC += s29_glow(run.x, run.y / run.x, run.z / run.x, float2(run.w, runC) / run.x, sh, cp, rt, pulse, hsc, low, high, nt);
            run = 0.0; runC = 0.0;
        }
        sn = sb; cs = cb; X = Xb; z = zb; ga = gb;
    }
    if (run.x > 0.0)
        accC += s29_glow(run.x, run.y / run.x, run.z / run.x, float2(run.w, runC) / run.x, sh, cp, rt, pulse, hsc, low, high, nt);
    return accC * (sh.z * length(d) / d.z);
}
static float s29_ridge(float x, float seed, texture2d<float> nt) {
    float r = 0.0, a = 0.5;
    for (int o = 0; o < 5; o++) {
        float n = vnoise(float2(x, seed + 17.0 * float(o)), nt);
        r += a * (1.0 - abs(2.0 * n - 1.0));
        x *= 2.13; a *= 0.5;
    }
    return r;
}
// Sky, stars, curtains and mountains, seen along screen point q (above the shore).
static float3 s29_view(float2 q, int steps, float px, float pxL, float3 amb, float2 pulse,
                       constant Uniforms& u, constant float4* scene, texture2d<float> nt) {
    float3 skyK = u.col2.rgb / S29_SKY;
    float e = q.y - S29_HZ;
    // Two ranges: high snowfields far off, a darker ridge in front.
    float far = -1.0, near = -1.0;               // (none: above the highest peak)
    if (e < 0.62) {                                   // the highest peak can reach
        far  = S29_HZ + 0.025 + 0.95 * pow(max(s29_ridge(q.x * 0.42 + 3.0, 5.0, nt) - 0.3, 0.0), 1.15);
        near = S29_HZ + 0.005 + 0.15 * s29_ridge(q.x * 0.9 + 11.0, 41.0, nt);
    }
    float mFar = smoothstep(far + px, far - px, q.y), mNear = smoothstep(near + px, near - px, q.y);
    float3 hor = float3(0.010, 0.018, 0.030) * skyK + amb * 0.18;
    float3 col = 0.0;
    if (mNear < 1.0 && mFar < 1.0) {
        col = mix(hor, float3(0.002, 0.004, 0.012) * skyK, smoothstep(0.0, 1.2, e));
        // Stars: one candidate per cell, a reference pixel or so across, slowly breathing.
        float2 g = q * 60.0, ci = floor(g);
        float hs = hash12(ci);
        if (hs > 1.0 - 0.35 * u.opt.z) {
            float2 sp = ci + 0.15 + 0.7 * hash22(ci + 3.1);
            float sd = length(g - sp) / (60.0 * pxL);
            float th = scene[0].x + scene[0].z;
            float star = exp(-sd * sd * 0.8) * (0.15 + 0.85 * pow(fract(hs * 13.7), 4.0))
                       * (0.75 + 0.25 * sin(floor(200.0 + 600.0 * fract(hs * 7.1)) * S_HOUR * th + hs * 40.0));
            col += star * float3(0.75, 0.82, 1.0) * 0.8 * smoothstep(0.0, 0.25, e);
        }
        // The camera looks up 19°, the horizon held at S29_HZ: vertical rays lean in toward the zenith.
        const float pc = 0.9384, ps = 0.3249;      // cos, sin of atan(-S29_HZ / S29_F)
        float3 d = float3(q.x, q.y * pc + S29_F * ps, S29_F * pc - q.y * ps);
        float hsc = exp2((u.opt.y - 0.5) * 1.4);
        float4 rt = scene[2];
        float3 aur = s29_sheet(d, S29_SHEET[0], scene[4], scene[8], scene[12], rt, pulse, steps, hsc, u.col0.rgb, u.col1.rgb, nt)
                   + s29_sheet(d, S29_SHEET[1], scene[5], scene[9], scene[13], rt, pulse, steps * 3 / 4, hsc, u.col0.rgb, u.col1.rgb, nt);
        // A farther display low behind the range: only its glow, rayed, is left at this distance.
        float far3 = vnoise(float2(q.x * 2.2 + rt.z, 5.0), nt);
        aur += u.col0.rgb * 0.12 * smoothstep(0.0, 0.08, e) * exp(-max(e - 0.12, 0.0) * 7.0) * (0.3 + far3 * far3 * 1.6) * mix(0.6, 1.3, u.opt.x);
        col += aur * exp2((u.opt.w - 0.5) * 2.0);
    }
    // Snow on the far range, lit by the curtains above it: upper slopes brighter, the
    // crest catching a rim, gullies of bare rock streaking down between snowfields.
    if (mFar > 0.0) {
        // Faces turned to the brighter sky on the right take more light: the crest's
        // slope above a point, carried a little way down the face.
        float slope = (S29_HZ + 0.025 + 0.95 * pow(max(s29_ridge(q.x * 0.42 + 3.04, 5.0, nt) - 0.3, 0.0), 1.15) - far) / 0.095;
        float face = mix(0.55 + 0.45 * tanh(slope * 1.5 + 0.2), 0.6, smoothstep(0.0, 0.12, far - q.y));
        // Gullies run down the fall line, which leans the way the crest above slopes.
        float fall = q.x + clamp(slope, -1.5, 1.5) * (far - q.y) * 0.9;
        float gully = smoothstep(0.3, 0.7, vnoise(float2(fall * 14.0, q.y * 2.5), nt));
        float3 snow = (amb * 6.0 + float3(0.02, 0.028, 0.045) * skyK) * face * (0.15 + 0.85 * gully)
                    * (0.3 + 0.7 * smoothstep(-0.3, 0.0, q.y - far))
                    + amb * 4.0 * exp(min(q.y - far, 0.0) * 120.0) + hor * 0.5;
        col = mix(col, snow, mFar);
    }
    float3 ridge = amb * 0.25 * (0.4 + vnoise(float2(q.x * 14.0, q.y * 4.0), nt)) + amb * 0.6 * exp(min(q.y - near, 0.0) * 150.0) + hor * 0.15;
    return mix(col, ridge, mNear);
}
fragment float4 fs29_aurora(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            constant float4* scene [[buffer(1)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float px = 2.0 / u.res.y;
    float pxL = max(px, S29_PXREF);
    // A click's surge: rises over a second, runs out along the curtains both ways, fades over fifteen.
    float age = u.time - scene[1].z;
    float2 pulse = float2(age, u.mouseEffects * smoothstep(0.0, 1.2, age) * exp(-age * 0.25) * step(age, 18.0));
    float act = u.opt.x;
    float3 amb = (u.col0.rgb * 0.8 + u.col1.rgb * 0.2) * 0.07 * mix(0.6, 1.3, act)
               * exp2((u.opt.w - 0.5) * 2.0) * (1.0 + 0.4 * pulse.y);       // the curtains' light on the snow
    float3 col;
    if (p.y >= S29_HZ) {
        col = s29_view(p, 12, px, pxL, amb, pulse, u, scene, nt);
    } else {
        // The frozen lake: a dim, soft mirror under drifts of snow.
        float zl = S29_F / (S29_HZ - p.y);
        float2 w = float2(p.x * zl / S29_F, zl);
        float drift = smoothstep(0.45, 0.75, vnoise(float2(w.x * 0.6, w.y * 2.2) + 9.0, nt) * 0.7
                                           + vnoise(float2(w.x * 2.0, w.y * 6.0), nt) * 0.3);
        float3 refl = s29_view(float2(p.x, 2.0 * S29_HZ - p.y), 4, px, pxL, amb, pulse, u, scene, nt);
        float fres = 0.35 + 0.45 * smoothstep(1.0, 6.0, zl);
        col = refl * fres * (1.0 - 0.8 * drift) + amb * 0.8 * drift + amb * 0.08;
    }
    col *= 1.0 - 0.12 * length(p) * 0.5;
    return float4(s_dither(grain(s_tonemap(col, 0.6, 0.95), in.position, u.res, nt), in.position, nt), 1.0);
}


// ======================================================================
// SHADER 30 — Embers
// ======================================================================
// Sparks over a campfire that burns just below the bottom edge. Every spark
// lives one per grid cell in three depth layers that scroll up through the
// screen; one shared warp (the wind's bend, two octaves of rising turbulence,
// the cursor's breeze) moves the lookup, so each spark rides a curving path
// and its short motion streak lies along it. A spark's color is its
// temperature: it cools with height, at a rate of its own, from white-yellow
// through orange to deep red and out. setup_fs30_embers keeps the clock (the
// Heat slider changes the draft without a jump), the wind, and two puffs: a
// click's, and the fire's own pops every so often, which light an extra
// dense layer of sparks inside them as they rise.
// opt = (sparks, heat, wind, smoke); col0 night, col1 ember, col2 flame.
constant float S30_TAG   = 30.0625;
constant float S30_WRAP  = 720.0;            // grid rows hashed before they repeat; an hour is whole wraps
constant float S30_SCALE[4] = { 7.0, 11.0, 17.0, 16.0 };   // cells per unit: near, mid, far, the puffs' layer
constant float S30_RATE[4]  = { 2.2, 2.6, 2.8, 5.4 };      // cells per second at the default draft (multiples of 0.2)
constant float S30_FLOW  = 1024.0 / 3600.0;  // turbulence rise in noise cells per second: whole texture wraps an hour
// scene[0] = clock, [1] = (scroll of layers 0..2, turbulence scroll), [2] = (wind, sway, fire flicker, -),
// [3] = (twinkle phases, scroll of the puffs' layer, -), [4..5] = puffs (x, y, 1 / radius, strength),
// [6] = (click x, click time on the clock, last frame's click, tag)
static inline float s30_draft(constant Uniforms& u) { return exp2(u.opt.y - 0.5); }      // 0.71–1.41×
// A phase that turns f times a second on the clock and stays exact for the
// whole hour; f·3600 is whole, so it meets itself when the clock wraps.
static inline float s30_phase(float2 ck, float f) { return 2.0 * PI * fract(fract(ck.x * f) + ck.y * f); }

kernel void setup_fs30_embers(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                              uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    float2 ck = s_tick(scene[0], S30_TAG, u.dt * s30_draft(u));
    scene[0] = float4(ck.x, S30_TAG, ck.y, 0.0);
    float c = ck.x + ck.y;
    float4 sc;
    for (int k = 0; k < 3; k++) sc[k] = glmod(glmod(ck.x * S30_RATE[k], S30_WRAP) + ck.y * S30_RATE[k], S30_WRAP);
    sc.w = glmod((ck.x + ck.y) * S30_FLOW, 256.0);
    scene[1] = sc;
    // The wind gusts, dies and now and then turns about; the column sways a little in any case.
    float wind = u.opt.z * (0.15 + 0.55 * sin(c * S_HOUR * 4.0 + 0.8) + 0.3 * sin(c * S_HOUR * 13.0 + 2.0));
    float sway = 0.05 * sin(c * S_HOUR * 47.0) + 0.03 * sin(c * S_HOUR * 101.0 + 1.0);
    float flick = 1.0 + 0.06 * sin(s30_phase(ck, 0.55)) + 0.05 * sin(s30_phase(ck, 2.1)) + 0.04 * sin(s30_phase(ck, 0.31));
    scene[2] = float4(wind, sway, flick, 0.0);
    scene[3] = float4(s30_phase(ck, 1.4325), s30_phase(ck, 0.8975),
                      glmod(glmod(ck.x * S30_RATE[3], S30_WRAP) + ck.y * S30_RATE[3], S30_WRAP), 0.0);

    // A click tosses a log on: a puff of extra sparks from the fire below it.
    float aspect = u.res.x / u.res.y;
    float4 cl = scene[6];
    if (cl.w != S30_TAG) cl = float4(1e4, 0.0, 0.0, S30_TAG);
    if (u.click > cl.z + 0.01) cl.xy = float2(clamp(aspectCorrectedMouse(u.clickPos, u.res).x, -0.8 * aspect, 0.8 * aspect), c);
    cl.z = u.click;
    float age = glmod(c - cl.y, 3600.0);
    if (age > 60.0) cl.x = 1e4;                     // spent: never comes back round when the clock wraps
    float on = cl.x < 1e3 ? u.mouseEffects * smoothstep(0.0, 0.25, age) * exp(-age / 5.0) : 0.0;
    scene[4] = float4(cl.x, -1.08 + 0.33 * age, 1.0 / (0.12 + 0.05 * age), on);
    scene[6] = cl;
    // And the fire pops by itself, two times in three every eighteen seconds.
    float k = floor(c / 18.0), a = c - 18.0 * k;
    float pop = step(0.33, hash12(float2(k, 7.7))) * 0.6 * smoothstep(0.0, 0.25, a) * exp(-a / 4.0);
    scene[5] = float4((hash12(float2(k, 3.1)) - 0.5) * 0.8, -1.08 + 0.33 * a, 1.0 / (0.13 + 0.04 * a), pop);
}

// White-yellow, orange, deep red, out: T is what is left of a spark's heat.
static inline float3 s30_heat(float T, float3 ember, float3 flame) {
    float3 c = ember * smoothstep(0.0, 0.3, T);
    c = mix(c, flame, smoothstep(0.25, 0.65, T));
    c = mix(c, mix(flame, float3(1.0), 0.7), smoothstep(0.72, 1.0, T));
    return c * (0.6 + 3.4 * T * T);
}
// One layer of sparks at grid point b (warped screen space). k picks the
// layer; dens is the share of cells with a spark, life stretches how high they climb.
static float3 s30_layer(float2 b, int k, float scroll, float dens, float life, float px, float4 tw,
                        float3 ember, float3 flame) {
    float sc = S30_SCALE[k], fk = float(k);
    float dep = k == 3 ? 0.5 : fk * 0.5;                // 0 near, 1 far; the puffs' layer sits mid-depth
    float2 g = b * sc;
    float col = floor(g.x);
    g.y += -scroll + hash12(float2(col, fk + 0.5)) * 11.0;  // no two columns in step
    float2 id = float2(col, glmod(floor(g.y), S30_WRAP));
    float hs = hash12(id + fk * 31.7);
    if (hs > dens) return 0.0;
    float2 h2 = hash22(id + fk * 17.3 + 0.5);
    float hl = hash12(id * 1.37 + 9.1 + fk);
    // Height above the fire, and the heat left at it; most die low, a few climb high.
    float T = 1.0 - (b.y + 1.06) / (life * mix(0.35, 2.3, hl * hl));
    if (T <= 0.0) return 0.0;
    float2 sp = float2(0.3 + 0.4 * h2.x + 0.11 * sin(b.y * sc * 0.8 + hs * 60.0), 0.3 + 0.4 * h2.y);
    float2 d = fract(g) - sp;
    float r = mix(0.034, 0.05, dep);               // a spark's core, in cells: about 0.005 units on screen
    float len = mix(0.17, 0.12, dep) * (0.5 + 0.5 * T);   // its streak, trailing below
    float ty = clamp(d.y, -len, 0.0);
    float2 dd = float2(d.x, d.y - ty);
    float rc = max(r, 0.75 * px * sc);                  // never finer than the pixel grid; dimmer to match
    float q = dot(dd, dd) / (rc * rc);
    if (q > 30.0) return 0.0;
    float tail = 1.0 - 0.8 * ty / -len;
    float twinkle = 0.6 + 0.4 * sin(tw.x + hs * 53.0) * sin(tw.y + hl * 31.0);
    float bright = (exp(-q) + 0.05 * exp(-q * 0.13)) * (r * r) / (rc * rc) * tail * twinkle;
    float wide = 0.5 + 0.42 * (b.y + 1.0);
    float plume = exp(-b.x * b.x / (wide * wide));
    return s30_heat(T, ember, flame) * bright * plume * mix(1.0, 0.55, dep);
}

fragment float4 fs30_embers(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                            constant float4* scene [[buffer(1)]],
                            texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float px = 2.0 / u.res.y, t = u.time;
    float4 flow = scene[1], air = scene[2], tw = scene[3];
    float3 night = u.col0.rgb, ember = u.col1.rgb, flame = u.col2.rgb;
    float heat = u.opt.y;
    float h = p.y + 1.0;                                // height above the bottom edge

    // Heat shimmer: a fine rising wobble over the fire.
    float2 w = p;
    float shim = smoothstep(0.8, 0.0, h);
    if (shim > 0.0) w.x += (vnoise(float2(p.x * 9.0, p.y * 6.0 - flow.w * 5.0), nt) - 0.5) * 0.024 * shim;

    // The air the sparks ride: rising turbulence, the wind's bend, the cursor's breeze.
    float2 tq = float2(w.x * 1.3, w.y * 1.1 - flow.w);
    float2 turb = float2(vnoise(tq, nt), vnoise(tq + float2(31.7, 17.3), nt)) - 0.5;
    float2 tq2 = float2(w.x * 2.9 + 11.0, w.y * 2.5 - 2.0 * flow.w);
    turb += 0.5 * (float2(vnoise(tq2, nt), vnoise(tq2 + float2(7.9, 43.1), nt)) - 0.5);
    float2 b = w + turb * (0.07 + 0.19 * h) * (0.8 + 0.6 * u.opt.z);
    b.x -= air.x * 0.32 * h * h + air.y * h;
    float2 dm = p - aspectCorrectedMouse(u.mouse, u.res);
    // Sparks that pass the cursor are pushed aside and stay bent above it (slope < 1: no folds).
    float wake = dm.y < 0.0 ? exp(-dm.y * dm.y * 14.0) : 1.0 / (1.0 + dm.y * 1.8);
    b.x -= u.mouseEffects * 0.21 * (dm.x / 0.27) * exp(-dm.x * dm.x / 0.073) * wake;

    // Night sky, a little warm light from the fire still reaching it.
    float profile = exp(-p.x * p.x * 0.35);
    float3 col = night * (0.018 + 0.03 * exp(-h * 0.9));
    col += ember * 0.10 * exp(-h * 1.3) * profile * air.z * mix(0.6, 1.4, heat);
    // A few faint stars high up, turning slowly with the sky.
    if (h > 1.0) {
        float2 sq = float2(p.x + t * 0.0015, p.y) * 24.0;
        float2 sid = floor(sq);
        float sh = hash12(sid + 0.3);
        if (sh > 0.93) {
            float2 so = hash22(sid) * 0.6 + 0.2;
            float tight = min(260.0, 0.004 / (px * px));
            col += mix(night, float3(1.0), 0.6) * exp(-length_squared(fract(sq) - so) * tight) * (tight / 260.0)
                 * smoothstep(1.0, 1.6, h) * (0.12 + 0.08 * sin(t * 0.9 + sh * 70.0));
        }
    }

    // Smoke: a faint haze rising off the fire, lit from below, bent like the sparks.
    float smoke = 0.0;
    if (u.opt.w > 0.0) {
        float2 sq = float2(b.x * 1.1, w.y * 0.8 - flow.w);
        float sm = vnoise(sq, nt) * 0.6 + vnoise(sq * 2.0 + float2(3.3, 0.0), nt) * 0.4;
        float wide = 0.55 + 0.45 * h;
        smoke = smoothstep(0.25, 0.8, sm) * exp(-b.x * b.x / (wide * wide)) * exp(-h * 0.6) * u.opt.w * 2.0;
        float3 sc = mix(night * 0.4 + 0.02, flame * 0.3 + ember * 0.12, exp(-h * 1.4) * air.z);
        col = mix(col, sc, saturate(smoke * 0.5));
    }

    // The fire's glow and the tips of its flames, just over the edge.
    float lick = vnoise(float2(w.x * 6.5, h * 3.0 - flow.w * 5.0), nt) * 0.7 + vnoise(float2(w.x * 2.1 + 9.0, h * 1.5 - flow.w * 3.0), nt) * 0.3;
    float3 glow = flame * (0.36 * exp(-h * 3.6) * (0.75 + 0.5 * lick) + 0.10 * exp(-h * 1.6)) * profile * air.z * mix(0.55, 1.5, heat);
    // Soft licks of flame reaching up past the edge here and there, never more than a finger high.
    float tip = saturate((lick - 0.45) * 2.2 - h * 7.0) * profile;
    glow += mix(ember, flame, tip) * tip * tip * 1.2 * air.z * mix(0.6, 1.3, heat);
    // A click's log: the fire flares a little where it landed.
    float4 P0 = scene[4];
    if (P0.w > 0.0) glow += flame * 0.4 * P0.w * exp(-(p.x - P0.x) * (p.x - P0.x) * 5.0) * exp(-h * 4.0);
    col += glow;

    // Sparks, far to near.
    float dens = mix(0.1, 0.75, u.opt.x);
    float life = mix(0.75, 1.3, heat);
    float3 sparks = 0.0;
    for (int k = 2; k >= 0; k--) sparks += s30_layer(b, k, flow[k], dens * (k == 0 ? 0.7 : 1.0), life, px, tw, ember, flame);
    // The puffs' layer: dense, hot sparks, only inside a rising puff.
    float puff = 0.0;
    for (int j = 0; j < 2; j++) {
        float4 P = scene[4 + j];
        float2 d = (b - P.xy) * P.z * float2(1.0, 0.7);
        puff += P.w * exp(-dot(d, d));
    }
    if (puff > 0.01) sparks += s30_layer(b, 3, tw.z, 0.9, life * 1.3, px, tw, ember, flame) * min(puff, 1.0) * 2.2;
    col += sparks * (1.0 - 0.35 * saturate(smoke));

    col *= 1.0 - 0.12 * length(p) * 0.5;
    return float4(s_dither(grain(s_tonemap(col, 0.5, 0.95), in.position, u.res, nt), in.position, nt), 1.0);
}

// ======================================================================
// SHADER 31 — Koi pond
// ======================================================================
// Looking straight down into a garden pond. setup_fs31_koi swims up to nine
// koi as a small flock with state in `scene`: each steers by a slow wander
// of its own, keeps off the banks and out of the others' way, drifts over to
// look at the cursor and makes for a food pellet when a click drops one, then
// eats it. Its turn rate bends the body along the arc it swims, and a wave
// runs down it to the tail faster the faster it goes. The kernel bins the
// fish into 8×4 screen tiles (as in shader 24), so a pixel only draws the
// few that can reach it. The fragment refracts the pond bed and the fish
// through faint ripples (wind, the cursor's finger, the pellet's rings),
// lights them with dappled sun and caustics, shades the bed under every fish
// and lily pad, then lays the pads and their flowers on the surface.
// opt = (koi, swim speed, lily pads, ripples); col0 water, col1 koi, col2 accent
// (the koi's white, and the light).
constant int   S31_N     = 9;
constant int   S31_B     = 9;       // scene[9 + i]  = (speed, turn rate, shown, -); scene[i] = (nose xy, heading, tail phase)
constant int   S31_C     = 18;      // scene[18 + i] = (heading cos, sin, length, bend: curvature × length)
constant int   S31_BOUND = 27;      // scene[27 + i] = (bounding circle xy, r², shown)
constant int   S31_PADS  = 36;      // scene[36 + k] = (center, radius or 0 if hidden, turn), k < 5
constant int   S31_FOOD  = 41;      // (pellet xy, landing time, eaten time: below landing time = still floating)
constant int   S31_HEAD  = 42;      // (tag, last frame's click, the cursor's stir, -)
constant int   S31_TILES = 43;      // scene[43 + k][j] = bitmask of fish reaching tile 4k + j
constant float S31_TAG   = 3131.0;
constant float S31_RANK[9] = { 2.0, 6.0, 0.0, 4.0, 1.0, 7.0, 3.0, 5.0, 8.0 };   // the order the Koi slider brings them in
// Variety, by fish: 0 kohaku, 1 ogon, 2 sanke, 3 showa, 4 tancho, 5 yamabuki, 6 kohaku (more red), 7 chagoi, 8 asagi.
constant int   S31_KIND[9] = { 5, 7, 0, 1, 2, 8, 4, 3, 6 };
constant float2 S31_SHADOW = float2(0.045, -0.035);     // the bed's shadows fall this far from what casts them, per unit of height
constant float2 S31_PADAT[5] = { float2(-0.74, 0.56), float2(0.66, 0.62), float2(0.80, -0.52), float2(-0.60, -0.64), float2(0.04, 0.78) };

static inline float s31_depth(int i) { return 1.0 - float(i) / float(S31_N - 1); }     // 1 = deepest, drawn first
static inline float4 s31_start(int i, float aspect) {    // where each fish first appears, and its heading
    float fi = float(i);
    return float4((hash12(float2(fi, 1.3)) * 1.5 - 0.75) * aspect, hash12(float2(fi, 4.1)) * 1.3 - 0.65,
                  hash12(float2(fi, 6.6)) * 2.0 * PI, hash12(float2(fi, 9.2)) * 2.0 * PI);
}
static inline float s31_count(constant Uniforms& u) { return round(mix(2.0, 9.0, u.opt.x)); }

kernel void setup_fs31_koi(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                           uint i [[thread_position_in_grid]]) {
    float aspect = u.res.x / u.res.y, t = u.time, me = u.mouseEffects;
    float4 head = scene[S31_HEAD];
    bool ok = head.x == S31_TAG;
    float4 food = ok ? scene[S31_FOOD] : float4(0.0, 0.0, -1e4, -2e4);
    if (!ok) head = float4(S31_TAG, 0.0, 0.0, 0.0);
    if (me > 0.0 && u.click > head.y + 0.01) food = float4(aspectCorrectedMouse(u.clickPos, u.res), t, -1e4);
    float fage = t - food.z;
    bool hungry = me > 0.0 && fage < 45.0 && food.w < food.z;   // a pellet still floating
    float count = s31_count(u);

    // Everyone reads the last frame before anyone writes this one.
    float2 others[S31_N]; float shown[S31_N];
    for (int j = 0; j < S31_N; j++) {
        others[j] = ok ? scene[j].xy : s31_start(j, aspect).xy;
        shown[j]  = ok ? scene[S31_B + j].z : (S31_RANK[j] < count ? 1.0 : 0.0);
    }
    float4 A = 0.0, B = 0.0;
    if (i < uint(S31_N)) {
        A = ok ? scene[i] : s31_start(int(i), aspect);
        B = ok ? scene[S31_B + i] : float4(0.08, 0.0, shown[i], 0.0);
    }
    threadgroup_barrier(mem_flags::mem_device);

    if (i < uint(S31_N)) {
        float fi = float(i);
        float h1 = hash12(float2(fi, 2.7)), h2 = hash12(float2(fi, 8.3)), h3 = hash12(float2(fi, 5.9));
        float dt = min(u.dt, 0.1) * exp2((u.opt.y - 0.5) * 2.0);      // swim speed 0.5–2×
        float2 P = A.xy;
        float hd = A.z;
        float2 D = float2(cos(hd), sin(hd));
        float depth = s31_depth(int(i));
        float L = mix(0.27, 0.38, h2) * (1.0 - 0.15 * depth);

        // A slow wander of its own...
        float want = 0.30 * sin(t * (0.11 + 0.07 * h1) + h2 * 6.283) + 0.22 * sin(t * (0.047 + 0.03 * h2) + h3 * 6.283);
        float2 steer = 0.0;
        // ...kept off the banks...
        float xm = aspect - 0.1, ym = 0.9;
        steer.x -= smoothstep(xm - 0.45, xm, P.x) - smoothstep(-xm + 0.45, -xm, P.x);
        steer.y -= smoothstep(ym - 0.4, ym, P.y) - smoothstep(-ym + 0.4, -ym, P.y);
        steer *= 2.5;
        // ...and out of the others' way.
        for (int j = 0; j < S31_N; j++) {
            float2 dv = P - others[j];
            float d2 = dot(dv, dv);
            if (j != int(i) && d2 < 0.06 && d2 > 1e-6) steer += dv * rsqrt(d2) * (0.245 - sqrt(d2)) * 5.0 * shown[j];
        }
        // Curious: the cursor draws the nearer ones over, and they idle beside it.
        float2 dmv = aspectCorrectedMouse(u.mouse, u.res) - P;
        float dmc = length(dmv) + 1e-4;
        float curious = me * (0.35 + 0.65 * h3) * exp(-dmc * dmc * 1.4);
        steer += dmv / dmc * curious * smoothstep(0.1, 0.3, dmc) * 1.6;
        float speed = 0.085 * (0.8 + 0.3 * h1) * (0.85 + 0.3 * sin(t * (0.06 + 0.04 * h2) + h1 * 9.0));
        speed *= mix(1.0, 0.45, curious * exp(-dmc * dmc * 14.0));
        // Hungry: every fish makes for the pellet, and mills about it.
        if (hungry) {
            float2 dv = food.xy - P;
            float df = length(dv) + 1e-4;
            float go = smoothstep(0.3, 1.5, fage);           // they notice after a moment
            steer += dv / df * 3.5 * go;
            speed *= mix(1.0, 1.8 * mix(0.45, 1.0, smoothstep(0.03, 0.25, df)), go);
        }
        float sl = length(steer);
        if (sl > 1e-4) want += atan2(D.x * steer.y - D.y * steer.x, dot(D, steer)) * min(sl, 2.0);
        float spd = B.x + (speed - B.x) * min(1.0, dt * 1.5);
        float most = 0.15 + spd / 0.24;                  // turns no tighter than a 0.24-unit circle
        float tr = B.y + (clamp(want, -most, most) - B.y) * min(1.0, dt * 1.5);
        hd = glmod(hd + tr * dt, 2.0 * PI);
        D = float2(cos(hd), sin(hd));
        P = clamp(P + D * spd * dt, float2(-aspect - 0.3, -1.3), float2(aspect + 0.3, 1.3));
        float ph = glmod(A.w + dt * 2.0 * PI * (0.4 + 7.0 * spd), 2.0 * PI);
        // The Koi slider: fish come and go by fading over two seconds, swimming on regardless.
        float vis = B.z + clamp((S31_RANK[i] < count ? 1.0 : 0.0) - B.z, -0.5 * u.dt, 0.5 * u.dt);
        float bend = clamp(tr / max(spd, 0.05) * L * 0.4, -0.5, 0.5);

        scene[i] = float4(P, hd, ph);
        scene[S31_B + i] = float4(spd, tr, vis, 0.0);
        scene[S31_C + i] = float4(D, L, bend);
        // Everything drawn (tail, fins, the shadow on the bed, refraction) fits this circle.
        float2 sh = S31_SHADOW * (0.6 + 1.4 * (1.0 - depth));
        scene[S31_BOUND + i] = float4(P - D * 0.6 * L + 0.5 * sh, vis > 0.0 ? pow(1.0 * L + 0.5 * length(sh) + 0.03, 2.0) : 0.0, vis);
    } else if (i == 63) {
        // Eaten once a nose reaches it.
        if (hungry) for (int j = 0; j < S31_N; j++)
            if (shown[j] > 0.5 && fage > 0.8 && distance(others[j], food.xy) < 0.03) food.w = t;
        float stir = min(length(u.mouseV) / max(u.dt, 1e-3) * 2.5, 1.0);
        head.z += (stir - head.z) * min(1.0, u.dt * 2.0);
        head.y = u.click;
        scene[S31_HEAD] = head;
        scene[S31_FOOD] = food;
    } else if (i >= 32 && i < 37) {
        // Lily pads drift on slow loops and turn a little; the cursor nudges them aside.
        int k = int(i) - 32;
        float fk = float(k);
        float2 c = S31_PADAT[k] * float2(aspect, 1.0)
                 + float2(0.16 * sin(t * S_HOUR * (9.0 + 2.0 * fk) + fk * 2.0), 0.10 * sin(t * S_HOUR * (13.0 + fk) + fk));
        float R = mix(0.10, 0.15, hash12(float2(fk, 1.9)));
        float2 dm = c - aspectCorrectedMouse(u.mouse, u.res);
        c += normalize(dm + 1e-4) * me * 0.05 * exp(-dot(dm, dm) / ((R + 0.1) * (R + 0.1)));
        scene[S31_PADS + k] = float4(c, fk < round(u.opt.z * 5.0) ? R : 0.0, fk * 1.7 + 0.5 * sin(t * S_HOUR * (5.0 + fk)));
    }
    threadgroup_barrier(mem_flags::mem_device);         // every bounding circle is written
    if (i < 8) {                                        // four tiles each; row 0 is the top of the screen
        float4 masks = 0.0;
        for (int j = 0; j < 4; j++) {
            float2 lo = float2(aspect * (float(j) * 0.25 - 1.0), 0.5 - 0.5 * float(i >> 1));
            if (i & 1) lo.x += aspect;
            uint mask = 0;
            for (int k = 0; k < S31_N; k++) {
                float4 b = scene[S31_BOUND + k];
                if (length_squared(b.xy - clamp(b.xy, lo, lo + float2(0.25 * aspect, 0.5))) < b.z) mask |= 1u << k;
            }
            masks[j] = float(mask);
        }
        scene[S31_TILES + i] = masks;
    }
}

// Half-width of the body, in body lengths, s from the nose (0) to the tail's root (1).
static inline float s31_width(float s) {
    return s < 0.3 ? 0.15 * sqrt(saturate(s / 0.3 * (2.0 - s / 0.3)))
                   : 0.03 + 0.12 * pow(0.5 + 0.5 * cos(PI * min(s - 0.3, 0.7) / 0.7), 0.9);
}
// One koi at q: premultiplied color and coverage.
static float4 s31_fish(float2 q, float4 A, float4 C, int i, float3 koi, float3 acc, float3 water, float px,
                       texture2d<float> nt) {
    float2 D = C.xy;
    float L = C.z;
    float2 d = (q - A.xy) / L;
    float s = -dot(d, D);                                   // body lengths behind the nose
    if (s < -0.03 || s > 1.42) return 0.0;
    // The spine: bent along the arc it swims, and a wave running down to the tail.
    float lv = d.x * -D.y + d.y * D.x - (0.5 * C.w * s * s + (0.006 + 0.04 * s * s) * sin(A.w - s * 5.2));
    float aa = 1.3 * px / L;
    float w = s31_width(s);
    float across = abs(lv);
    if (across > 0.3) return 0.0;
    int kind = S31_KIND[i];
    float fi = float(i);

    // Scales of color: patches that wrap the body, and sumi spots.
    float2 P = float2(s * 3.4, lv / max(w, 0.03) * 0.9) + float2(fi * 7.31, fi * 3.17);
    float n1 = vnoise(P, nt) * 0.65 + vnoise(P * 2.2 + 5.0, nt) * 0.35;
    float n2 = vnoise(P * 2.6 + 19.0, nt);
    float red = smoothstep(0.46, 0.54, n1 + (kind == 6 ? 0.08 : 0.0));
    float sumi = smoothstep(0.64, 0.70, n2);
    float3 white = acc, ink = float3(0.06, 0.06, 0.065), base;
    if (kind == 1)      base = koi * 1.1;                                               // ogon: one bright color
    else if (kind == 3) base = mix(mix(ink, koi, red), white, smoothstep(0.5, 0.58, 1.0 - n2) * (1.0 - red));   // showa
    else if (kind == 4) base = mix(white, koi, smoothstep(1.05, 0.9, length(float2((s - 0.14) / 0.075, lv / 0.075))));  // tancho
    else if (kind == 5) base = mix(koi, acc, 0.45) * 1.05;                              // yamabuki
    else if (kind == 7) base = koi * 0.42 + acc * 0.1;                                  // chagoi
    else if (kind == 8) base = mix(mix(acc, water * 1.4, 0.55), koi, smoothstep(0.55, 0.85, across / max(w, 1e-3)));  // asagi
    else {
        base = mix(white, koi, red);                                                    // kohaku
        if (kind == 2) base = mix(base, ink, sumi);                                     // sanke
    }
    float3 fin = mix(base, acc, 0.5) * 0.9;

    float4 o = 0.0;
    // Tail: a forked fan, translucent, with rays.
    float st = s - 0.93;
    if (st > 0.0) {
        float span = min(0.03 + 0.55 * st, 0.19);
        float end = 0.2 + 0.12 * pow(saturate(across / 0.19), 1.5);
        float cov = smoothstep(aa, -aa, across - span) * smoothstep(aa, -aa, st - end);
        float rays = 0.8 + 0.2 * cos(lv / (st + 0.03) * 22.0);
        float a = cov * 0.6 * (1.0 - 0.6 * st / end);
        o = float4(fin * rays * a, a);
    }
    // Pectoral and pelvic fins, one of each to a side, sculling.
    for (int f = 0; f < 4; f++) {
        float side = (f & 1) ? 1.0 : -1.0;
        bool front = f < 2;
        float s0 = front ? 0.25 : 0.56;
        float2 root = float2(s0, side * s31_width(s0) * 0.8);
        float th = (front ? 0.95 : 0.7) + 0.3 * sin(A.w + side * 1.5 + (front ? 0.0 : 2.0));
        float2 dir = float2(cos(th), side * sin(th));
        float2 rad = front ? float2(0.075, 0.034) : float2(0.045, 0.022);
        float2 fd = float2(s, lv) - root - dir * rad.x;
        float2 fl = float2(dot(fd, dir), fd.y * dir.x - fd.x * dir.y) / rad;
        float r2 = dot(fl, fl);
        if (r2 < 1.3) {
            float a = smoothstep(1.0 + aa * 30.0, 1.0 - aa * 30.0, r2) * 0.55 * (0.6 + 0.4 * (fl.x * 0.5 + 0.5));
            o = o * (1.0 - a) + float4(fin * a, a);
        }
    }
    // The body, rounded under the light, with a wet sheen along the back.
    if (s > -0.03 && s < 1.0) {
        float cov = smoothstep(aa, -aa, across - w) * smoothstep(-0.03, 0.0, s);
        if (cov > 0.0) {
            float x = saturate(across / max(w, 1e-3));
            float z = sqrt(1.0 - x * x);
            float3 c = base * (0.5 + 0.5 * z);
            c += mix(acc, float3(1.0), 0.5) * pow(z, 6.0) * (kind == 1 || kind == 5 ? 0.35 : 0.12);
            c *= 1.0 - 0.3 * smoothstep(0.03, 0.01, across) * smoothstep(0.35, 0.42, s) * smoothstep(0.8, 0.72, s);   // the dorsal fin, edge on
            float eye = smoothstep(1.2, 0.7, length(float2((s - 0.08) / 0.02, (across - 0.075) / 0.02)));
            c = mix(c, ink, eye * 0.8);
            o = o * (1.0 - cov) + float4(c * cov, cov);
        }
    }
    return o;
}

fragment float4 fs31_koi(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                         constant float4* scene [[buffer(1)]],
                         texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time, px = 2.0 / u.res.y, me = u.mouseEffects;
    float tm = glmod(t, 60.0);                          // every ripple's frequency is a whole number of turns a minute
    float3 water = u.col0.rgb, koi = u.col1.rgb, acc = u.col2.rgb;
    float3 sun = mix(float3(1.0), acc, 0.4);

    // The surface's slope: catspaws of wind, the cursor's finger, the pellet's rings.
    float2 g = 0.0;
    float gust = vnoise(p * 0.8 + float2(t * 0.013, -t * 0.009), nt);
    float amb = u.opt.w * 2.0 * (0.25 + 0.75 * smoothstep(0.35, 0.75, gust));
    if (amb > 0.0) {
        const float4 W[4] = { float4(0.83, 0.56, 22.0, 9.0), float4(-0.42, 0.91, 31.0, 12.0),
                              float4(0.97, -0.24, 17.0, 7.0), float4(-0.71, -0.70, 43.0, 15.0) };
        for (int k = 0; k < 4; k++) {
            float ph = W[k].z * dot(W[k].xy, p) - tm * W[k].w * (2.0 * PI / 60.0) + float(k) * 1.7;
            g += 0.0045 * amb * cos(ph) * W[k].xy;          // every train the same slope: finer ones are lower
        }
    }
    float4 head = scene[S31_HEAD], food = scene[S31_FOOD];
    if (me > 0.0) {
        float2 dm = p - aspectCorrectedMouse(u.mouse, u.res);
        float r = length(dm) + 1e-4;
        if (r < 0.7) g += 0.016 * (0.35 + 0.65 * head.z) * cos(48.0 * r - tm * 20.0 * (2.0 * PI / 60.0)) * exp(-r * 6.0) * dm / r;
        float age = t - food.z;
        if (age < 14.0) {
            float2 dv = p - food.xy;
            float rr = length(dv) + 1e-4, x0 = rr - 0.26 * age;
            float env = exp(-x0 * x0 / (0.003 + 0.012 * age)) * exp(-0.3 * age) * smoothstep(0.0, 0.1, age);
            g += 0.05 * env * cos(60.0 * x0) * dv / rr;
        }
        float ate = t - food.w;
        if (food.w > food.z && ate < 6.0) {             // a gulp at the surface
            float2 dv = p - food.xy;
            float rr = length(dv) + 1e-4, x0 = rr - 0.18 * ate;
            g += 0.03 * exp(-x0 * x0 / (0.002 + 0.008 * ate)) * exp(-0.6 * ate) * cos(70.0 * x0) * dv / rr;
        }
    }
    float2 pb = p - g * 0.9;                            // what the bed and the fish look like through it

    // Shadows on the bed: the fish (a soft oval each) and the pads.
    int2 tile = min(int2(in.position.xy / u.res * float2(8.0, 4.0)), int2(7, 3));
    int ti = tile.y * 8 + tile.x;
    uint fish = uint(scene[S31_TILES + (ti >> 2)][ti & 3]);
    float shade = 0.0;
    for (uint reach = fish; reach != 0; reach &= reach - 1) {
        int i = int(ctz(reach));
        float4 A = scene[i], C = scene[S31_C + i];
        float lift = 0.6 + 1.4 * (1.0 - s31_depth(i));
        float2 d = (pb - S31_SHADOW * lift - A.xy) / C.z;
        float2 l = float2(-dot(d, C.xy) - 0.5, d.x * -C.y + d.y * C.x) / float2(0.55, 0.13 + 0.05 * lift);
        shade = max(shade, exp(-dot(l, l) * 1.6) * (0.55 - 0.12 * lift) * scene[S31_BOUND + i].w);
    }
    float padShade = 0.0;
    for (int k = 0; k < 5; k++) {
        float4 P = scene[S31_PADS + k];
        if (P.z <= 0.0) continue;
        float r = length(pb - S31_SHADOW * 2.2 - P.xy);
        padShade = max(padShade, smoothstep(P.z * 1.15, P.z * 0.75, r) * 0.7);
    }

    // The light reaching the bed: sun dappled through leaves above, and caustics.
    float2 dq = pb * 1.1 + float2(0.03 * sin(t * 0.11), 0.02 * sin(t * 0.07 + 1.0));
    float dap = vnoise(dq, nt) * 0.6 + vnoise(dq * 2.3 + 5.0, nt) * 0.4;
    float light = mix(0.5, 1.35, smoothstep(0.38, 0.7, dap));
    float2 cq = pb * 7.0;
    float caus = pow(saturate(1.0 - abs(vnoise(cq + float2(t * 0.05, t * 0.03), nt) - vnoise(cq * 1.1 + float2(9.1 - t * 0.04, t * 0.06), nt)) * 3.0), 6.0);
    caus *= 1.0 + 1.5 * amb;
    // The bed: dark pebbles, a little deeper toward the middle.
    float2 bq = pb * 5.0;
    float peb = vnoise(bq, nt) * 0.55 + vnoise(bq * 2.3 + 3.7, nt) * 0.3 + vnoise(bq * 5.1 + 1.3, nt) * 0.15;
    float3 col = water * (0.16 + 0.3 * smoothstep(0.3, 0.8, peb)) * (1.0 - 0.25 * smoothstep(0.3, 1.4, length(p * float2(0.7, 1.0))));
    col *= (light + caus * 0.45 * light * sun) * (1.0 - shade) * (1.0 - padShade);

    // The koi, deepest first.
    for (uint reach = fish; reach != 0; reach &= reach - 1) {
        int i = int(ctz(reach));
        float4 bd = scene[S31_BOUND + i];
        if (length_squared(pb - bd.xy) > bd.z) continue;
        float4 f = s31_fish(pb, scene[i], scene[S31_C + i], i, koi, acc, water, px, nt) * bd.w;
        if (f.a <= 0.0) continue;
        float depth = s31_depth(i);
        float3 lit = f.rgb * (light * 0.75 + 0.25 + caus * 0.25 * sun) * (1.0 - 0.7 * padShade);
        lit = mix(lit, water * 0.12 * f.a, 0.3 * depth);    // deeper fish, hazier
        col = col * (1.0 - f.a) + lit;
    }

    // The pellet, floating.
    if (me > 0.0 && t - food.z < 45.0 && food.w < food.z) {
        float r = length(p - food.xy);
        float a = smoothstep(0.011, 0.008, r) * smoothstep(45.0, 40.0, t - food.z);
        col = mix(col, float3(0.42, 0.30, 0.17) * (0.7 + 0.6 * smoothstep(0.009, 0.0, length(p - food.xy - float2(-0.003, 0.003)))), a);
    }

    // The surface: ripples catch the sky and glint.
    float2 L2 = float2(-0.55, 0.83);
    float tilt = dot(g, L2);
    col *= 1.0 + tilt * 12.0;
    col += sun * (0.012 + 0.06 * pow(saturate(tilt / 0.025), 4.0)) * mix(0.6, 1.2, light);

    // Lily pads, and a flower on two of them.
    float3 padC = mix(float3(dot(water, float3(0.3, 0.5, 0.2))), water * float3(0.75, 1.25, 0.55), smoothstep(0.03, 0.15, max3(water.r, water.g, water.b) - min3(water.r, water.g, water.b)));
    for (int k = 0; k < 5; k++) {
        float4 P = scene[S31_PADS + k];
        float2 d = p - P.xy;
        float r = length(d);
        if (P.z <= 0.0 || r > P.z * 1.1) continue;
        float ang = atan2(d.y, d.x) - P.w;
        ang = glmod(ang + PI, 2.0 * PI) - PI;
        float edge = P.z * (1.0 + 0.025 * sin(ang * 5.0 + float(k) * 3.0) + 0.015 * sin(ang * 11.0 + float(k)));
        float notch = smoothstep(-px, px, r * sin(min(abs(ang) - 0.16, 0.5)) + 0.004);
        col *= 1.0 - 0.35 * smoothstep(edge * 1.08, edge, r) * notch;                 // a dark wet line round it
        float cov = smoothstep(px, -px, r - edge) * notch;
        if (cov <= 0.0) continue;
        float x = r / P.z;
        float veins = pow(0.5 + 0.5 * cos(ang * 13.0), 10.0) * smoothstep(0.15, 0.5, x) * (1.0 - x);
        float blotch = vnoise(d / P.z * 2.5 + float(k) * 9.0, nt);
        float3 pc = padC * (0.55 + 0.25 * smoothstep(0.3, 0.7, blotch)) * (0.85 + 0.15 * x) + padC * 0.4 * veins;
        pc = mix(pc, mix(koi, padC, 0.5) * 0.7, smoothstep(0.88, 1.0, x) * 0.6);      // the curled rim
        pc *= (0.55 + 0.6 * light) * (1.0 + 0.25 * dot(normalize(d + 1e-4), L2) * x);
        pc += sun * 0.05 * pow(saturate(1.0 - abs(x - 0.45) * 3.0), 2.0) * light;       // a waxy sheen
        col = mix(col, pc, cov);
        if (k == 1 || k == 3) {
            float2 fd = d - P.z * 0.3 * float2(cos(P.w + PI), sin(P.w + PI));
            float fr = length(fd), fa = atan2(fd.y, fd.x) + P.w;
            float rf = P.z * 0.4;
            if (fr < rf) {
                float outer = rf * (0.55 + 0.45 * pow(abs(cos(fa * 4.0)), 0.6));
                float inner = rf * 0.68 * (0.55 + 0.45 * pow(abs(cos(fa * 4.0 + PI / 4.0)), 0.6));
                float3 petal = mix(acc, koi, 0.22);
                float a1 = smoothstep(px, -px, fr - outer), a2 = smoothstep(px, -px, fr - inner), a3 = smoothstep(px, -px, fr - rf * 0.17);
                col = mix(col, petal * (0.55 + 0.45 * fr / outer) * (0.7 + 0.4 * light), a1);
                col = mix(col, petal * 1.15 * (0.75 + 0.35 * fr / inner) * (0.7 + 0.4 * light), a2);
                col = mix(col, mix(koi, float3(1.0, 0.85, 0.3), 0.6) * (0.8 + 0.3 * light), a3);
            }
        }
    }

    col *= 1.0 - 0.25 * length(p) * 0.5;
    return float4(s_dither(grain(s_tonemap(col, 0.45, 0.95), in.position, u.res, nt), in.position, nt), 1.0);
}

// ======================================================================
// SHADER 32 — Star trails
// ======================================================================
// A long exposure taken live: the sky turns about the celestial pole and
// every star draws its arc. Nothing accumulates. A trail is the set of
// sky-frame angles a star has passed since the shutter opened, so each pixel
// asks, in polar coordinates around the pole, which stars of its ring passed
// overhead during the exposure. Rings are thin annuli split into cells of
// equal arc length, one star (or none) per cell; a pixel checks its own ring
// and the nearest neighbor and walks only the cells an arc of the current
// length can reach. setup_fs32_startrails keeps the sky's angle and the
// exposure clock. When an exposure ends a fresh one opens at the current sky
// and the old frame fades out over it, so the long tails dissolve and new
// short arcs grow out of their heads. A click sends a meteor through that
// point; the Meteors slider sets how often one falls on its own.
// opt = (exposure, stars, horizon glow, meteors); col0 sky, col1 stars,
// col2 horizon glow.
constant float S32_TAG  = 3232.0;
constant float S32_OMEGA = 0.006;   // sky rotation, rad/s (the real sky's 7.3e-5, sped up)
constant float S32_DR   = 0.0085;   // ring width, in p
constant float S32_L    = 0.3;      // arc length of a star cell, in p
constant float2 S32_POLE = float2(-0.42, 0.40);
static inline float s32_exposure(constant Uniforms& u) { return 40.0 * exp2(u.opt.x * 3.0); }   // 40–320 s, 113 by default
static inline float s32_fadeTime(float exposure) { return min(40.0, 0.7 * exposure); }

// scene[0] = (sky angle, exposure clock, sky angle at this exposure's start, at the previous one's)
// scene[1] = (tag, last frame's click, meteor launch time, -), scene[2] = (meteor start, heading)
kernel void setup_fs32_startrails(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                                  uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    float exposure = s32_exposure(u);
    float4 s = scene[0], h = scene[1], m = scene[2];
    if (h.x != S32_TAG) {                           // open the shutter partway through, so the first look has arcs
        float clk = 0.6 * exposure;
        s = float4(1.3, clk, 1.3 - S32_OMEGA * clk, 1.3 - S32_OMEGA * clk);
        h = float4(S32_TAG, u.click, -1e4, 0.0);
        m = 0.0;
    }
    s.x = glmod(s.x + S32_OMEGA * u.dt, 2.0 * PI);
    s.y += u.dt;
    if (s.y >= exposure) { s.w = s.z; s.z = s.x; s.y = 0.0; }   // a fresh exposure; the old one fades out over it
    if (u.click > h.y + 0.01 && u.mouseEffects > 0.5) {
        float2 c = aspectCorrectedMouse(u.clickPos, u.res);
        float a = -PI * (0.18 + 0.64 * hash12(float2(u.time, 3.7)));        // heading down, left or right
        float2 dir = float2(cos(a), sin(a));
        m = float4(c - dir * 0.22, dir);            // the streak passes through the click
        h.z = u.time;
    }
    h.y = u.click;
    scene[0] = s; scene[1] = h; scene[2] = m;
}

// Mountain profile: one softened ridged octave for the peaks, two plain ones for detail.
static float s32_ridge(float x, float seed, texture2d<float> nt) {
    float a = 2.0 * vnoise(float2(x * 1.3 + seed, 0.5), nt) - 1.0;
    a = 1.0 - sqrt(a * a + 0.01);
    return a * a * 0.7 + vnoise(float2(x * 3.7 + seed, 4.5), nt) * 0.2 + vnoise(float2(x * 11.0 + seed, 8.5), nt) * 0.1;
}
// A meteor launched at `age` seconds ago from a with heading dir and length len:
// the head runs out in 0.6 s, the streak fades behind it and a faint train lingers.
static float s32_meteor(float2 p, float2 a, float2 dir, float len, float age, float px) {
    if (age < 0.0 || age > 4.0) return 0.0;
    float2 v = p - a;
    float along = dot(v, dir), across = dot(v, float2(-dir.y, dir.x));
    float head = len * saturate(age / 0.6);
    float tail = len * saturate((age - 0.15) / 0.8) * 0.9;
    if (along < tail - 0.02 || along > head + 0.02) return 0.0;
    float aa = 1.5 * px;
    float seg = smoothstep(tail - aa, tail + 0.04, along) * smoothstep(head + aa, head - aa, along);
    float w2 = 0.002 * 0.002 + px * px * 0.36;
    float core = exp(-across * across / w2) * 0.002 / sqrt(w2);
    float glow = exp(-across * across / 0.0002);
    float hot = 0.25 + 0.75 * smoothstep(tail, head, along);         // brightest at the head
    float fade = exp(-max(age - 0.6, 0.0) * 2.4);
    float train = 0.08 * exp(-age * 0.8) * smoothstep(0.0, 0.3, along) * smoothstep(len, len * 0.6, along)
                * exp(-across * across / 0.00005);
    return (core * 4.0 * hot + glow * 0.3 * hot) * seg * fade + train * smoothstep(0.4, 0.9, age);
}

fragment float4 fs32_startrails(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                                constant float4* scene [[buffer(1)]],
                                texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time, me = u.mouseEffects;
    float px = 2.0 / u.res.y;
    const float TAU = 2.0 * PI;
    bool ok = scene[1].x == S32_TAG;
    float4 st = ok ? scene[0] : float4(1.3, 60.0, 1.3 - S32_OMEGA * 60.0, 1.3 - S32_OMEGA * 60.0);
    float exposure = s32_exposure(u);

    // The camera tilts after the cursor: sky and land slide together.
    float2 q = p - me * (u.mouse - 0.5) * float2(0.16, 0.10);

    // Land: a hazy far range and a black near ridge.
    float yFar  = -0.56 + 0.30 * s32_ridge(q.x, 3.0, nt);
    float glowK = 2.0 * u.opt.z;                                  // horizon glow 0–2×
    float hz = q.y - yFar;
    float city = exp(-(q.x - 0.9) * (q.x - 0.9) * 1.2);           // the town over the hill, off to the right
    float3 glowC = u.col2.rgb * glowK * (0.06 + 0.16 * city);
    float3 sky = u.col0.rgb * mix(0.075, 0.022, smoothstep(-0.1, 1.2, hz))   // night sky, lighter low down
               + glowC * (exp(-max(hz, 0.0) * 5.0) + 0.25 * exp(-max(hz, 0.0) * 1.4));

    float3 col = sky;
    float skyMask = smoothstep(-px, px, hz);
    if (skyMask > 0.0) {
        float2 rel = q - S32_POLE;
        float r = length(rel) + 1e-6;
        float phi = st.x;
        // Milky Way: one frame's worth, turning with the sky (stacked trail shots keep one sharp frame).
        float2 sf = rot(phi) * rel;
        float band = dot(sf, float2(0.83, 0.56)) - 0.62 + 0.10 * sin(dot(sf, float2(-0.56, 0.83)) * 1.7);
        float mw = exp(-band * band * 10.0);
        if (mw > 0.01) {
            float2 np = sf * 2.3;
            float cloud = vnoise(np, nt) * 0.6 + vnoise(np * 2.4 + 7.1, nt) * 0.4;
            float dust = smoothstep(0.45, 0.75, vnoise(np * 1.6 + 2.3, nt) * 0.7 + vnoise(np * 4.1, nt) * 0.3);
            col += u.col1.rgb * float3(0.085, 0.080, 0.095) * mw * (0.4 + cloud) * (1.0 - 0.75 * dust * smoothstep(0.2, 0.7, mw))
                 * smoothstep(0.0, 0.35, hz);
        }

        // Trails. Sky-frame angle of this pixel; a star whose head is at sky angle θ0
        // covers it when θ0 − α ∈ [0, ℓ], ℓ being how far the sky has turned this exposure.
        float alpha = glmod(atan2(rel.y, rel.x) - phi, TAU);
        float lCur  = glmod(phi - st.z, TAU);
        float lPrev = glmod(phi - st.w, TAU);
        float fPrev = 1.0 - smoothstep(0.0, s32_fadeTime(exposure), st.y);
        fPrev *= fPrev;
        float lMax = fPrev > 0.002 ? max(lPrev, lCur) : lCur;
        float density = 0.1 + 0.5 * u.opt.y;
        float fr = r / S32_DR;
        float i0 = floor(fr);
        float3 trails = 0.0;
        for (int ring = 0; ring < 2; ring++) {
            float ri = ring == 0 ? i0 : (fract(fr) < 0.5 ? i0 - 1.0 : i0 + 1.0);
            if (ri < 0.0) continue;
            float rc = (ri + 0.5) * S32_DR;
            float n = max(1.0, floor(TAU * rc / S32_L));
            float c = TAU / n;
            float k0 = floor(alpha / c);
            int cells = int(min(min(floor((alpha + lMax) / c) - k0 + 1.0, n), 28.0));
            for (int j = 0; j < cells; j++) {
                float kk = glmod(k0 + float(j), n);
                float2 id = float2(kk, ri);
                float h0 = hash12(id + float2(0.37, 11.3));
                if (h0 > density) continue;
                h0 /= density;                                     // uniform again; the rest derive from it
                float2 h12 = fract(h0 * float2(97.31, 61.79) + float2(0.13, 0.71));
                float dr = r - rc - (h12.y - 0.5) * 0.45 * S32_DR;
                float h3 = fract(h0 * 43.17 + 0.29);
                float mag = h3 * h3 * h3 * h3;                     // many faint stars, a few bright
                float w = 0.0008 + 0.0014 * mag;
                float s2 = w * w + 0.3 * px * px;
                if (dr * dr > 9.0 * s2) continue;
                float behind = glmod(kk * c + h12.x * c - alpha + 0.5, TAU) - 0.5;   // radians behind the head
                float arc = behind * r;
                float aa = sqrt(s2);
                float head = smoothstep(-aa, aa, arc);
                float cover = max(smoothstep(-aa, aa, (lCur - behind) * r),
                                  fPrev * smoothstep(-aa, aa, (lPrev - behind) * r)) * head;
                if (cover <= 0.0) continue;
                // Atmospheric scintillation along the arc, and a faint glint where the star is now.
                float scint = 0.85 + 0.15 * sin(arc * 97.0 + h0 * 60.0);
                float glint = 1.0 + 1.2 * exp(-arc * arc / (9.0 * s2));
                float b = (0.07 + 1.7 * mag) * w / aa * exp(-dr * dr / (2.0 * s2)) * cover * scint * glint;
                // Color temperature: blue-white through white to orange.
                float temp = fract(h0 * 17.3 + h3 * 5.1);
                float3 sc = temp < 0.5 ? mix(float3(0.70, 0.82, 1.0), float3(1.0, 0.97, 0.92), temp * 2.0)
                                       : mix(float3(1.0, 0.97, 0.92), float3(1.0, 0.70, 0.42), (temp - 0.5) * 2.0);
                trails += sc * b;
            }
        }
        col += trails * u.col1.rgb * smoothstep(0.0, 0.08, hz) * (1.0 - 0.5 * exp(-max(hz, 0.0) * 4.0) * min(glowK, 1.0));

        // Meteors: the click's, and now and then one of the sky's own.
        float3 met = 0.0;
        float age = t - scene[1].z;
        if (ok && me > 0.0 && age < 4.0) met += s32_meteor(q, scene[2].xy, scene[2].zw, 0.55, age, px);
        const float SLOT = 6.0;
        float slot = floor(t / SLOT);
        for (int k = 0; k < 2; k++) {
            float sl = slot - float(k);
            float2 hh = hash22(float2(sl, 7.7));
            if (hh.x > 0.32 * u.opt.w) continue;
            float a = -PI * (0.15 + 0.7 * fract(hh.y * 13.1));
            float2 dir = float2(cos(a), sin(a));
            float2 a0 = float2((fract(hh.y * 7.3) * 2.0 - 1.0) * 1.3, 0.25 + 0.6 * fract(hh.x * 31.7));
            met += 0.8 * s32_meteor(q, a0, dir, 0.4 + 0.3 * fract(hh.y * 3.9), t - sl * SLOT - 1.5 * fract(hh.x * 5.3), px);
        }
        col += met * mix(float3(0.80, 1.0, 0.90), u.col1.rgb, 0.3) * smoothstep(0.0, 0.03, hz);
        col = mix(sky, col, skyMask);
    }
    // The far range catches the town's glow; the near ridge is black.
    float3 far = u.col0.rgb * 0.012 + glowC * 0.18;
    col = mix(far, col, skyMask);
    if (q.y < yFar + px) {
        float yNear = -0.86 + 0.30 * s32_ridge(q.x * 0.7, 21.0, nt);
        col = mix(u.col0.rgb * 0.004, col, smoothstep(-px, px, q.y - yNear));
    }
    col *= 1.0 - 0.2 * length(p) * 0.5;
    return float4(s_dither(grain(s_tonemap(col * 1.3, 0.5, 0.95), in.position, u.res, nt), in.position, nt), 1.0);
}

// ======================================================================
// SHADER 33 — Incense smoke
// ======================================================================
// Ribbons of smoke off glowing incense, backlit against the dark. Each plume
// is a plain vertical sheet, seen edge-on as a soft core with two bright
// rims, drawn in a coordinate that has been traced back three steps through
// a curl-noise flow climbing at the smoke's own speed. The flow's strength
// grows with height, so the ribbon rises laminar, starts to wave, then folds
// and curls; where a fold stacks the rims the sheet glows brighter, as real
// smoke does. Noise and its gradient come from one gather per octave, so the
// whole flow costs six texture reads a pixel. A draft leans the plumes and
// the cursor is a current that pushes them aside. A click puffs a smoke ring:
// setup_fs33_smoke keeps the last two, and each rises as a pair of
// counter-rotating swirls that roll the plumes around them as it passes.
// opt = (plumes, draft, turbulence, light); col0 air, col1 smoke, col2 light.
constant float  S33_TAG  = 3333.0;
constant float  S33_RISE = 0.085;   // how fast the flow's pattern climbs, in p/s
constant float  S33_TIPY = -0.62;   // where the flow starts to stir
constant float3 S33_STICK[3] = {    // (tip x, tip y, phase)
    float3(-0.16, -0.58, 0.0), float3(0.46, -0.67, 2.1), float3(-0.80, -0.63, 4.3),
};

// scene[0], scene[1] = smoke rings (center xy, birth time, tag); scene[2] = (tag, last frame's click, newest ring, -)
kernel void setup_fs33_smoke(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                             uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    float4 hd = scene[2];
    if (hd.x != S33_TAG) {                           // first run, or another shader used the buffer
        hd = float4(S33_TAG, u.click, 0.0, 0.0);
        scene[0] = 0.0; scene[1] = 0.0;
    }
    if (u.click > hd.y + 0.01 && u.mouseEffects > 0.5) {
        int k = 1 - int(hd.z);
        hd.z = float(k);
        scene[k] = float4(aspectCorrectedMouse(u.clickPos, u.res), u.time, S33_TAG);
    }
    hd.y = u.click;
    scene[2] = hd;
}

// Value noise and its gradient from one gather (the corners vnoiseExact blends).
static inline float3 s33_noised(float2 p, texture2d<float> nt) {
    float2 i = floor(p), f = p - i;
    float2 w = f * f * (3.0 - 2.0 * f), dw = 6.0 * f * (1.0 - f);
    float4 g = nt.gather(noiseSampler, (i + 1.0) / 256.0);  // w=(0,0) z=(1,0) x=(0,1) y=(1,1)
    float k1 = g.z - g.w, k2 = g.x - g.w, k3 = g.w - g.z - g.x + g.y;
    return float3(g.w + k1 * w.x + k2 * w.y + k3 * w.x * w.y,
                  dw * float2(k1 + k3 * w.y, k2 + k3 * w.x));
}

fragment float4 fs33_smoke(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                           constant float4* scene [[buffer(1)]],
                           texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time, me = u.mouseEffects;
    float px = 2.0 / u.res.y;
    float h = p.y - S33_TIPY;
    float2 q = p;

    // The draft: a steady lean with slow gusts; smoke drifts further the higher it climbs.
    float draft = u.opt.y * (0.6 + 0.28 * sin(t * 0.031) + 0.12 * sin(t * 0.087 + 1.3));
    q.x -= draft * 0.4 * max(h, 0.0) * smoothstep(0.0, 0.7, h);

    // The cursor is a current at its own height: each plume above it is pushed
    // aside whole (a warp here would stretch the ribbon), and the air around it stirs.
    float stir = 1.0, above = 0.0;
    float2 m = aspectCorrectedMouse(u.mouse, u.res);
    if (me > 0.0) {
        above = smoothstep(m.y - 0.3, m.y + 0.2, p.y) * exp(-max(p.y - m.y, 0.0) * 0.7);
        float2 dm = p - m;
        stir += 0.7 * exp(-dot(dm, dm) * 8.0);
    }
    float leanM = draft * 0.4 * max(m.y - S33_TIPY, 0.0) * smoothstep(0.0, 0.7, m.y - S33_TIPY);

    // Smoke rings: each rises as two counter-rotating swirls and rolls the plumes around it.
    float ringSmoke = 0.0;
    for (int k = 0; k < 2; k++) {
        float4 pf = scene[k];
        float age = t - pf.z;
        if (me <= 0.0 || pf.w != S33_TAG || age > 16.0 || age < 0.0) continue;
        float2 c = pf.xy + float2(0.0, 0.7 * (1.0 - exp(-0.28 * age)));
        float R = 0.08 + 0.08 * (1.0 - exp(-0.3 * age));
        float str = smoothstep(0.0, 0.5, age) * exp(-0.2 * age);
        for (int sgn = -1; sgn <= 1; sgn += 2) {
            float2 v = q - c - float2(float(sgn) * R, 0.0);
            float ang = float(sgn) * 3.2 * str * exp(-dot(v, v) / (1.1 * R * R));
            q = c + float2(float(sgn) * R, 0.0) + rot(ang) * v;
        }
        // The ring itself, a torus seen from a little below: an ellipse, its near side brighter.
        float2 e2 = (p - c) / float2(R, 0.3 * R);
        float e = length(e2) + 1e-5;
        float2 ge = e2 / (e * float2(R, 0.3 * R));
        float d = (e - 1.0) / max(length(ge), 1e-3);
        float th = 0.012 + 0.005 * age;
        if (d < 4.0 * th) {
            float lumpy = 0.5 + 0.85 * vnoise(e2 * 2.2 + float2(pf.z * 0.37, 0.4 * age), nt);   // uneven, like a real puff
            ringSmoke += (exp(-d * d / (th * th)) + 0.25 * exp(-d * d / (9.0 * th * th))) * str * lumpy
                       * (0.5 + 0.5 * smoothstep(0.3, -0.6, e2.y)) * 0.6;
        }
    }

    // Trace back through the climbing curl flow: still near the tips, curling higher up.
    float env = 2.0 * u.opt.z * smoothstep(0.03, 0.9, h) * (0.35 + 0.65 * smoothstep(0.3, 1.5, h)) * stir;
    float2 o1 = float2(glmod(t * 0.011, 256.0), glmod(t * S33_RISE * 1.5, 256.0));
    float2 o2 = float2(0.0, glmod(t * S33_RISE * 1.25 * 3.7, 256.0));
    if (env > 0.0) {
        for (int k = 0; k < 3; k++) {
            float2 g = s33_noised(q * 1.5 - o1, nt).yz * 1.5 + s33_noised(q * 3.7 - o2 + 17.0, nt).yz * (3.7 * 0.4);
            q += float2(g.y, -g.x) * (0.05 * env);
        }
    }
    float2 fq = fwidth(q);
    float fw = fq.x + 0.3 * fq.y;
    float wisp = 0.55 + 0.9 * vnoise(q * float2(3.0, 7.0) - float2(0.0, glmod(t * S33_RISE * 7.0, 256.0)), nt);

    // The plumes: a sheet with a soft core and bright rims in the traced-back coordinate.
    float plumes = 1.0 + 2.0 * u.opt.x;
    float core = 0.0, rim = 0.0, ember = 0.0, stick = 0.0;
    for (int j = 0; j < 3; j++) {
        float wj = saturate(plumes - float(j));
        if (wj <= 0.0) break;
        float3 sk = S33_STICK[j];
        float hp = p.y - sk.y, hh = max(q.y - sk.y, 0.0);
        // The ember and the stick below it.
        float2 de = p - sk.xy;
        // 67 and 30 whole turns per 600 s, so the wrap is seamless.
        float pulse = 0.85 + 0.15 * sin(glmod(t, 600.0) * (2.0 * PI * 67.0 / 600.0) + sk.z)
                                  * sin(glmod(t, 600.0) * (2.0 * PI * 30.0 / 600.0) + 2.0 * sk.z);
        ember += wj * pulse * (2.4 * exp(-dot(de, de) / 0.000022) + 0.10 * exp(-dot(de, de) / 0.004));
        float sx = de.x + 0.04 * de.y * (j == 1 ? -1.0 : 1.0);           // the sticks lean a little
        stick = max(stick, wj * smoothstep(0.003 + px, 0.003, abs(sx)) * smoothstep(0.004, -0.004, de.y));
        if (hp < -0.02) continue;
        // Sinuous instability before the curl takes over.
        float a = 0.028 * smoothstep(0.04, 0.5, hh) * (0.6 + 0.4 * sin(t * 0.05 + sk.z));
        float uj = (sk.x + leanM - m.x) / 0.34;
        float xc = sk.x + 0.2 * tanh(2.5 * uj) * exp(-0.6 * uj * uj) * above + a * sin(hh * 11.0 - glmod(t, 2.0 * PI / 1.7) * 1.7 + sk.z);
        float w = 0.003 + 0.016 * hh + 0.02 * hh * hh;
        float d = q.x - xc, s = d / w;
        float fade = wj * exp(-1.4 * hh) * sqrt(0.025 / (w + 0.025)) * smoothstep(-0.02, 0.01, hp);
        float ew = 0.16 * w, es2 = ew * ew + fw * fw;
        float er = abs(d) - 0.78 * w;
        core += fade * 0.6 * exp(-s * s * 1.3);
        rim  += fade * 1.3 * exp(-er * er / es2) * ew / sqrt(es2);
    }
    core = core * wisp + ringSmoke;
    rim *= wisp;

    // Backlight: a soft beam from the upper left, which the smoke scatters toward us.
    float beam = exp(-pow(p.x + 0.45 * p.y + 0.05, 2.0) * 0.9) * (0.45 + 0.55 * smoothstep(-0.9, 0.9, p.y));
    float light = 2.0 * u.opt.w;
    float3 emberC = mix(float3(1.0, 0.42, 0.12), u.col2.rgb, 0.25);
    float3 col = u.col0.rgb * (0.010 + 0.035 * beam * light);
    col += u.col1.rgb * core * (0.08 + 0.40 * beam * light);
    col += u.col2.rgb * rim * (0.10 + 1.0 * beam * light);
    col += emberC * 0.5 * (core + rim) * exp(-max(h, 0.0) * 9.0);      // the smoke right over the tips glows warm
    col = mix(col, float3(0.030, 0.020, 0.014) + emberC * 0.25 * exp(-max(S33_TIPY - p.y + 0.04, 0.0) * 30.0), stick);
    col += emberC * ember;
    col *= 1.0 - 0.2 * length(p) * 0.5;
    return float4(s_dither(grain(s_tonemap(col * 1.3, 0.5, 0.95), in.position, u.res, nt), in.position, nt), 1.0);
}

// ======================================================================
// SHADER 34 — Night Earth
// ======================================================================
// Low orbit over the night side. A ray from an eye 700 km up meets a unit
// planet, and the hit point's (longitude along the ground track, latitude
// across it) addresses every layer. The track closes on itself once round,
// so continents and weather come from 3D value noise on a cylinder around it
// (two 2D slices blended in z), and every finer layer runs at 256·2^k cells
// per lap: the noise texture's own period, so nothing has a seam. City
// lights, roads and clouds melt into their average as their cells shrink
// below the pixel footprint, which stretches toward the limb.
// setup_fs34_earth flies the orbit on its own clock (one lap per clock hour
// at the default speed), aims the camera, and casts a click down onto the
// ground, where a storm flickers for a few seconds as the ground carries it.
// opt = (cities, clouds, atmosphere, orbit speed); col0 night (moonlit ocean,
// land and cloud), col1 city lights, col2 the air at the limb.
constant float S34_H     = 0.11;            // eye altitude, planet radii (~700 km)
constant float S34_F     = 1.25;            // focal length
constant float S34_G     = 128.0 / PI;      // cells per radian: 256 round the track
constant float S34_TAG   = 34.0625;
constant float S34_PXREF = 2.0 / 559.0;     // feature scale: one Battery saver pixel on a 16" MBP
// scene[0..2] = camera right / up / forward, their .w = (orbit angle, track drift, sunrise),
// scene[3] = the clock, scene[4] = storm (lon, lat, time, last frame's click), scene[5].xyz = toward the sun,
// scene[6..11] = the storm's flashes (offset from its center, start time, strength)
constant int   S34_FLASHES = 6;

// Ground coordinates of a point on the unit sphere: (longitude along the track, latitude across it).
static inline float2 s34_ground(float3 P, float th, float drift) {
    return float2(glmod(th + atan2(P.z, P.y), 2.0 * PI), asin(clamp(P.x, -1.0, 1.0)) + drift);
}
// 3D value noise from two 2D slices; on the cylinder (cos lon, sin lon, lat) it wraps round the track.
static float s34_n3(float3 q, texture2d<float> nt) {
    float zi = floor(q.z), zf = q.z - zi;
    zf = zf * zf * (3.0 - 2.0 * zf);
    return mix(vnoise(q.xy + zi * float2(41.0, 29.0), nt), vnoise(q.xy + (zi + 1.0) * float2(41.0, 29.0), nt), zf);
}
// One noise octave at f cells per radian (f = S34_G·2^k), centered on 0 and
// faded out as a cell nears the footprint fp.
static inline float s34_oct(float2 g, float f, float fp, float2 off, texture2d<float> nt) {
    float w = saturate(2.0 - 2.0 * fp * f);
    return w > 0.0 ? (vnoise(g * f + off, nt) - 0.5) * w : 0.0;
}
// Lights scattered one per cell at f cells per radian: each cell holds a blob
// with probability `chance`. Each blob widens to the footprint keeping its total
// light, and once cells are sub-pixel the layer becomes its mean.
static float s34_blobs(float2 g, float f, float fp, float chance, float rmax, float seed) {
    float cells = fp * f;
    float mean = chance * PI * 0.2966 * rmax * rmax;      // E[r²] of the size law below
    if (cells > 0.8) return mean;
    float2 x = g * f;
    float2 id = floor(x);
    id.x = glmod(id.x, 256.0 * f / S34_G);
    float h = hash12(id + seed);
    float b = 0.0;
    if (h < chance) {
        float2 o = 0.3 + 0.4 * hash22(id + seed + 7.7);
        float r = rmax * (0.35 + 0.65 * pow(fract(h * 31.7 + 0.13), 3.0));
        float2 dv = x - id - o;
        float s2 = r * r + 0.35 * cells * cells;
        b = exp(-dot(dv, dv) / s2) * (r * r / s2) * saturate((chance - h) * 12.0);
    }
    return mix(b, mean, smoothstep(0.35, 0.8, cells));
}

kernel void setup_fs34_earth(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                             uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    bool fresh = scene[3].y != S34_TAG;
    float2 ck = s_tick(scene[3], S34_TAG, u.dt * exp2((u.opt.w - 0.5) * 4.0));     // orbit speed 0.25–4×
    scene[3] = float4(ck.x, S34_TAG, ck.y, 0.0);
    float th = glmod((ck.x + ck.y) * (2.0 * PI / 3600.0) + 4.1, 2.0 * PI);   // one lap per clock hour, from over a coast
    float t = u.time;
    // The track wanders north and south over hours, so no lap repeats the last.
    float drift = 0.20 * sin(t * (2.0 * PI / 9100.0)) + 0.08 * sin(t * (2.0 * PI / 2300.0) + 1.0);
    // The cursor turns the heading and raises or lowers the limb; a slow sway of
    // its own keeps the view breathing with the cursor parked or switched off.
    float2 m = mix(float2(0.5), u.mouse, u.mouseEffects);
    float yaw   = 0.32 * (m.x - 0.5) + 0.05 * sin(t * 0.011);
    float limb  = -0.12 - 0.26 * (m.y - 0.5) + 0.03 * sin(t * 0.0083 + 2.0);   // the limb's height mid-screen
    float roll  = 0.04 - 0.10 * (m.x - 0.5);
    float pitch = acos(1.0 / (1.0 + S34_H)) + atan(limb / S34_F);
    float cy = cos(yaw), sy = sin(yaw), cp = cos(pitch), sp = sin(pitch);
    float3 fwd = float3(sy * cp, -sp, cy * cp);
    float3 rgt = float3(cy, 0.0, -sy);
    float3 up  = cross(fwd, rgt);
    float cr = cos(roll), sr = sin(roll);
    float3 r2 = rgt * cr + up * sr;
    up = up * cr - rgt * sr; rgt = r2;
    float sunrise = u.opt.z * 2.0 * (0.55 + 0.45 * sin(t * (2.0 * PI / 517.0)));    // dawn waxes and wanes
    scene[0] = float4(rgt, th);
    scene[1] = float4(up, drift);
    scene[2] = float4(fwd, sunrise);
    scene[5] = float4(normalize(float3(0.86, 0.0, 0.5)), 0.0);   // dawn: ahead and to the right, below the limb

    float4 st = fresh ? float4(0.0, 0.0, -1e4, 0.0) : scene[4];
    if (u.click > st.w + 0.01) {                            // a new click: cast it onto the ground
        float2 c = aspectCorrectedMouse(u.clickPos, u.res);
        const float3 C = float3(0.0, 1.0 + S34_H, 0.0);
        for (int k = 0; k < 64; k++) {                      // a click in the sky lands just inside the limb
            float3 d = normalize(c.x * rgt + c.y * up + S34_F * fwd);
            float b = dot(C, d), disc = b * b - dot(C, C) + 1.0;
            if (b < 0.0 && disc > 0.002) {
                st.xy = s34_ground(C + d * (-b - sqrt(disc)), th, drift);
                st.z = t;
                break;
            }
            c.y -= 0.02;
        }
    }
    st.w = u.click;
    scene[4] = st;
    float sd = fract(st.z * 0.618);
    for (int k = 0; k < S34_FLASHES; k++) {                // a few flickers, hopping about inside the cloud
        float fk = float(k);
        scene[6 + k] = float4((hash22(float2(sd * 13.0, fk)) - 0.5) * 0.022,
                              st.z + fk * 0.55 + 0.35 * hash12(float2(sd, fk)), 0.4 + 0.6 * hash12(float2(fk, sd * 7.0)));
    }
}

fragment float4 fs34_earth(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                           constant float4* scene [[buffer(1)]],
                           texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time, px = 2.0 / u.res.y;
    float pxL = max(px, S34_PXREF);     // features keep their size on screen at any resolution
    float4 R0 = scene[0], R1 = scene[1], R2 = scene[2];
    float3 d = normalize(p.x * R0.xyz + p.y * R1.xyz + S34_F * R2.xyz);
    float th = R0.w, drift = R1.w, sunrise = R2.w;
    float3 night = u.col0.rgb, city = u.col1.rgb, air = u.col2.rgb;
    float atm = mix(0.25, 1.75, u.opt.z);

    const float3 C = float3(0.0, 1.0 + S34_H, 0.0);
    float b = dot(C, d);
    float c2 = dot(C, C) - b * b;                           // the ray's closest approach to the center, squared
    float ht = b < 0.0 ? sqrt(c2) - 1.0 : S34_H;            // ...as a height: below 0 the ray meets the ground
    // Dawn, beyond the limb toward the sun; warm low down, the air's own color higher up.
    float2 dh = normalize(d.xz + 1e-5);
    float az = saturate(dot(dh, scene[5].xz));
    float lobe = sunrise * (0.9 * pow(az, 8.0) + 0.6 * pow(az, 50.0));
    float3 warm = city * city;                              // the city color, deeper: Sodium dawns orange, Mono gray

    float3 col;
    if (ht >= 0.0) {
        // Sky: the bright rim of air at the limb, the faint airglow layer above it, dawn, stars.
        float band = exp(-(ht - 0.016) * (ht - 0.016) / (0.0032 * 0.0032));
        col = air * atm * (0.30 * exp(-ht / 0.007) + 0.07 * exp(-ht / 0.03) + 0.10 * band)
            + mix(warm, air * 1.2, smoothstep(0.0, 0.03, ht)) * lobe * (0.55 * exp(-ht / 0.012) + 0.12 * exp(-ht / 0.06));
        col += night * float3(0.004, 0.005, 0.009);
        // Stars stay put in space, so they rise slowly ahead as the orbit carries us on.
        const float NS = 900.0;
        float2 sg = float2((atan2(d.y, d.z) - th) * (NS / (2.0 * PI)), asin(d.x) * (NS / (2.0 * PI)));
        float2 ci = floor(sg);
        ci.x = glmod(ci.x, NS);
        float h = hash12(ci);
        if (h > 0.975) {
            float2 sp = floor(sg) + 0.2 + 0.6 * hash22(ci + 3.1);
            float sd = length(sg - sp) * (2.0 * PI / NS) * S34_F / pxL;
            float star = exp(-sd * sd * 0.9) * (0.06 + 0.94 * pow(fract(h * 29.3), 7.0))
                       * (0.8 + 0.2 * sin(t * (0.5 + h) + h * 70.0));
            col += star * float3(0.8, 0.86, 1.0) * smoothstep(0.005, 0.06, ht) * (1.0 - min(lobe, 1.0));
        }
    } else {
        float tt = -b - sqrt(max(1.0 - c2, 0.0));           // distance to the ground
        float3 P = C + d * tt;
        float mu = max(-dot(d, P), 1e-3);                   // how squarely we look down at it
        float fp = tt * pxL / (S34_F * sqrt(mu));           // the pixel's footprint, radians of arc
        float2 g = s34_ground(P, th, drift);
        float3 cyl = float3(cos(g.x), sin(g.x), g.y);

        // Land: two octaves on the cylinder for the continents, finer ones for the coasts.
        float c1 = s34_n3(cyl * 4.0, nt), cm = s34_n3(cyl * 9.0 + 5.0, nt);
        float lv = 0.62 * c1 + 0.38 * cm - 0.53
                 + 0.10 * s34_oct(g, S34_G, fp, 0.0, nt) + 0.05 * s34_oct(g, 2.0 * S34_G, fp, 31.0, nt)
                 + 0.025 * s34_oct(g, 4.0 * S34_G, fp, 57.0, nt);
        float e = 0.003 + 3.0 * fp;
        float land = smoothstep(-e, e, lv);

        // People crowd the coasts and gather inland in clusters; deep interiors stay dark.
        float lights = 0.0;
        if (land > 0.0) {
            float coast = exp(-max(lv, 0.0) / 0.03);
            float inland = smoothstep(0.45, 0.8, vnoise(g * S34_G + float2(13.0, 71.0), nt));
            float pop = land * saturate(0.85 * coast + inland * exp(-max(lv, 0.0) / 0.14));
            float dens = u.opt.x * 2.0;
            float metro = s34_blobs(g, 2.0 * S34_G, fp, saturate(dens * pop * 0.8), 0.30, 1.3);
            float town  = s34_blobs(g, 8.0 * S34_G, fp, saturate(dens * pop * 0.7), 0.26, 4.1);
            // Roads: the zero line of a noise octave, a road's width wide, thread the land between towns.
            float rn = vnoise(g * 4.0 * S34_G + 200.0, nt) - 0.5;
            float rw = max(0.03, fp * 4.0 * S34_G * 0.7);
            float road = exp(-rn * rn / (rw * rw)) * (0.03 / rw) * smoothstep(0.1, 0.5, pop);
            float rn2 = vnoise(g * 8.0 * S34_G + 90.0, nt) - 0.5;
            float rw2 = max(0.04, fp * 8.0 * S34_G * 0.7);
            road += 0.6 * exp(-rn2 * rn2 / (rw2 * rw2)) * (0.04 / rw2) * smoothstep(0.35, 0.8, pop);
            // Inside a city: blocks and dark parks, two fine octaves whose product averages 1.
            float sw = saturate(2.0 - 2.0 * fp * 16.0 * S34_G);
            float sparkle = 1.0;
            if (sw > 0.0) {
                float n1 = vnoise(g * 16.0 * S34_G + 7.0, nt), n2 = vnoise(g * 32.0 * S34_G + 3.0, nt);
                sparkle = mix(1.0, 0.15 + 4.2 * n1 * mix(0.5, n2, saturate(2.0 - 2.0 * fp * 32.0 * S34_G)), sw);
            }
            lights = (2.0 * metro + 1.5 * town) * sparkle + (0.30 * road + 0.05 * pop) * min(dens, 1.4);
            lights *= land;
        }

        // Clouds: weather systems on the cylinder, worked by drifting finer octaves; moonlit
        // from above, glowing faintly where a city lies beneath, and dimming its lights.
        float2 w1 = float2(glmod(t * 0.0040, 256.0), glmod(t * 0.0013, 256.0));
        float2 w2 = float2(glmod(t * -0.0061, 256.0), glmod(t * 0.0029, 256.0));
        float cv = 0.55 * s34_n3(cyl * 6.0 + float3(20.0, 20.0, t * 0.00012), nt) + 0.5 * 0.45
                 + 0.24 * s34_oct(g, S34_G, fp, w1, nt) + 0.14 * s34_oct(g, 2.0 * S34_G, fp, w2, nt)
                 + 0.07 * s34_oct(g, 4.0 * S34_G, fp, w1 * 2.0, nt);
        float cover = mix(0.78, 0.38, u.opt.y);
        float cloud = smoothstep(cover, cover + 0.22, cv) * saturate(u.opt.y * 6.0);
        cloud = saturate(cloud * (1.0 + 0.8 * (1.0 - mu)));    // thicker seen edge-on

        // A storm: a few soft flickers inside the cloud, hopping about within it.
        float4 st = scene[4];
        float age = t - st.z;
        float flash = 0.0, puff = 0.0;
        if (age < 6.0 && u.mouseEffects > 0.0) {
            float2 dg = g - st.xy;
            dg.x = glmod(dg.x + PI, 2.0 * PI) - PI;
            float r2 = dot(dg, dg);
            if (r2 < 0.0036) {
                puff = exp(-r2 / (0.018 * 0.018)) * smoothstep(0.0, 0.4, age) * smoothstep(6.0, 3.5, age);
                for (int k = 0; k < S34_FLASHES; k++) {
                    float4 fl = scene[6 + k];
                    float ek = t - fl.z;
                    if (ek < 0.0) continue;
                    float rr = length_squared(dg - fl.xy);
                    flash += exp(-ek * 9.0) * fl.w * (exp(-rr / (0.009 * 0.009)) + 0.25 * exp(-rr / (0.024 * 0.024)));
                }
            }
        }
        cloud = max(cloud, 0.8 * puff);

        float trans = exp(-0.03 / max(mu, 0.02));          // a long path through the air near the limb
        float3 lightC = city * (1.0 + 0.5 * min(lights, 2.0)) + 0.15 * min(lights, 2.0);   // brighter cores whiten
        col = mix(night * float3(0.004, 0.006, 0.011), night * float3(0.010, 0.010, 0.010) * (0.8 + 0.5 * cm), land);
        col += lightC * lights * 0.55 * trans * (1.0 - 0.88 * cloud);
        // A high moon, out of view ahead and to the left, leaves a soft sheen on the open sea.
        float sheen = pow(saturate(dot(reflect(d, P), normalize(float3(-0.35, 0.8, 0.5)))), 24.0);
        col += night * float3(0.05, 0.06, 0.08) * sheen * (1.0 - land) * (1.0 - cloud);
        col += cloud * (night * 0.09 * (0.6 + 0.8 * cv) + city * 0.05 * min(lights + land * 0.1, 1.0));
        col += mix(float3(0.85, 0.88, 1.0), air, 0.3) * flash * (0.3 + 1.6 * cloud) * 1.4;
        // Haze thickening toward the limb, and dawn on the far ground.
        float limbGlow = exp(ht / 0.004);
        col = col * (1.0 - 0.6 * limbGlow) + air * atm * (0.30 * limbGlow + 0.02 * (1.0 - mu))
            + warm * lobe * 0.35 * exp(ht / 0.01);
    }
    col *= 1.0 - 0.10 * length(p);
    return float4(s_dither(grain(s_tonemap(col * 1.2, 0.55, 0.95), in.position, u.res, nt), in.position, nt), 1.0);
}

// ======================================================================
// SHADER 35 — Pendulum wave
// ======================================================================
// A row of pendulums whose lengths are tuned so pendulum n makes exactly
// K + n swings every S35_T seconds: released together, they drift out of step
// into traveling waves, snakes and two, three and four interleaved groups, and
// all realign once a cycle. Lengths follow the physics (l ∝ 1/f²), hung from
// a curved bar so the bobs rest in one level line, and every phase is a
// fraction of the cycle, so the motion stays exact however long it runs.
// setup_fs35_pendulum works each pendulum out once a frame in 3D and projects
// its pivot, bob, two points of its recent path and its image in the floor to
// the screen, keeps the swing each click adds, and bins the pendulums into 24
// strips of screen; a pixel only measures distances to the few pendulums
// whose glow reaches its strip.
// opt = (pendulums, swing, trails, glow); col0 backdrop, col1 bob, col2 glow.
constant float S35_T     = 60.0;            // seconds to realign
constant float S35_K     = 30.0;            // swings per cycle of the longest pendulum
constant int   S35_N     = 24;
constant float S35_FLOOR = -0.30;           // the bobs rest at y = 0
constant float S35_LMAX  = 1.40;            // the longest string
constant float S35_DX    = 0.13;            // spacing along the bar
constant float S35_BOB   = 0.040;           // bob radius
constant float S35_F     = 2.7;             // focal length
constant float S35_DIST  = 3.5;             // camera distance
constant float S35_TAG   = 3535.0;
constant int   S35_BOOST = 48;              // scene[48 .. 53]: each pendulum's extra swing, four per slot
constant int   S35_STRIP = 54;              // scene[54 .. 59]: per strip, a bitmask of the pendulums that reach it
// scene[i] = (bob, pivot) on screen; scene[24 + i] = half2-packed (trail midpoint, trail end, image in
// the floor, (radius on screen, light)); scene[60] = (tag, -, -, pendulums);
// scene[61..63] = camera right / up / forward, .w = its position
static inline float s35_reach(float rad, float glow) { return rad * 7.0 * sqrt(glow); }
static inline float s35_glow(constant Uniforms& u) { return mix(0.45, 1.8, u.opt.w); }

static inline float s35_len(float n) { float r = S35_K / (S35_K + n); return S35_LMAX * r * r; }
static inline float2 s35_project(float3 X, float3 cam, float3 r, float3 up, float3 f) {
    float3 q = X - cam;
    return float2(dot(q, r), dot(q, up)) * (S35_F / max(dot(q, f), 0.05));
}
static inline float s35_pack(float2 v) { return as_type<float>(half2(v)); }
static inline float2 s35_unpack(float v) { return float2(as_type<half2>(v)); }

kernel void setup_fs35_pendulum(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                                uint i [[thread_position_in_grid]]) {
    float t = u.time;
    bool fresh = scene[60].x != S35_TAG;
    // The camera: the cursor swings it round the row and up over it, from a
    // low side view to nearly straight down; it also wanders slowly on its own.
    float2 m = mix(float2(0.55, 0.5), u.mouse, u.mouseEffects);
    float yaw = mix(-0.55, 0.85, m.x) + 0.12 * sin(t * 0.021);
    float el  = mix(0.22, 1.20, m.y) + 0.06 * sin(t * 0.016 + 1.0);
    const float3 target = float3(0.0, 0.32, 0.0);
    float3 cam = target + S35_DIST * float3(sin(yaw) * cos(el), sin(el), cos(yaw) * cos(el));
    float3 f = normalize(target - cam);
    float3 r = normalize(cross(f, float3(0.0, 1.0, 0.0)));
    float3 up = cross(r, f);
    float nf = mix(12.0, float(S35_N), u.opt.x);            // pendulums: 12–24, the newest fading in
    float x0 = -0.5 * (nf - 1.0) * S35_DX;
    device float* boosts = (device float*)(scene + S35_BOOST);
    threadgroup float4 box[S35_N];

    if (i < uint(S35_N)) {
        float n = float(i);
        float l = s35_len(n);
        float3 pivot = float3(x0 + n * S35_DX, l, 0.0);
        // A click nudges the pendulums near it. The swing is fed by the click impulse
        // itself, which decays over a third of a second (∫ click dt = 0.27 s), so
        // nothing jumps; the extra swing then dies away over several seconds.
        float boost = fresh ? 0.0 : boosts[i];
        if (u.click > 0.0) {
            float2 c = aspectCorrectedMouse(u.clickPos, u.res);
            float2 a = s35_project(pivot, cam, r, up, f), b = s35_project(pivot - float3(0.0, l, 0.0), cam, r, up, f);
            float2 ab = b - a;
            float2 dv = c - a - ab * saturate(dot(c - a, ab) / max(dot(ab, ab), 1e-6));
            boost += 3.0 * u.click * u.dt * exp(-dot(dv, dv) / (0.15 * 0.15));
        }
        boost *= exp(-u.dt / 7.0);
        boosts[i] = boost;

        // Pendulum n swings K + n times a cycle; its phase is a fraction of the cycle, exact at any hour.
        float swing = mix(0.10, 0.36, u.opt.y) * (1.0 + 0.12 * sin(t * (2.0 * PI / 271.0)));
        float amp = min(swing * sqrt(S35_LMAX / l) * (1.0 + u.mouseEffects * min(boost, 1.5)), 1.0);
        float tau = mix(0.10, 0.60, u.opt.z);               // trail length, seconds
        float cyc = glmod(t, S35_T) / S35_T * (S35_K + n);
        float2 pt[3];
        float3 bob = pivot;
        for (int j = 0; j < 3; j++) {                       // now, half a trail ago, a trail ago
            float a = amp * cos(2.0 * PI * fract(cyc - float(j) * 0.5 * tau * (S35_K + n) / S35_T));
            float3 X = pivot + l * float3(0.0, -cos(a), sin(a));
            if (j == 0) bob = X;
            pt[j] = s35_project(X, cam, r, up, f);
        }
        float light = saturate(nf - n);
        float2 pv = s35_project(pivot, cam, r, up, f);
        float2 im = s35_project(float3(bob.x, 2.0 * S35_FLOOR - bob.y, bob.z), cam, r, up, f);
        float rad = S35_BOB * S35_F / dot(bob - cam, f);
        scene[i] = float4(pt[0], pv);
        scene[24 + i] = float4(s35_pack(pt[1]), s35_pack(pt[2]), s35_pack(im), s35_pack(float2(rad, light)));
        // The bar runs from this pivot to the next, so its piece counts toward this box.
        float2 nx = s35_project(float3(x0 + (n + 1.0) * S35_DX, s35_len(n + 1.0), 0.0), cam, r, up, f);
        float R = s35_reach(rad, s35_glow(u)) + 0.01;
        float2 lo = min(min(min(pt[0], pt[1]), min(pt[2], pv)), min(im, nx)), hi = max(max(max(pt[0], pt[1]), max(pt[2], pv)), max(im, nx));
        box[i] = light > 0.0 ? float4(lo - R, hi + R) : float4(1e4, 1e4, -1e4, -1e4);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i < uint(S35_N)) {                                  // strip i: which pendulums can touch it
        float aspect = u.res.x / u.res.y, w = 2.0 * aspect / float(S35_N);
        float a = -aspect + float(i) * w, b = a + w;
        if (i == 0) a = -1e4;
        if (i == uint(S35_N - 1)) b = 1e4;
        uint mask = 0;
        for (int k = 0; k < S35_N; k++) if (box[k].x < b && box[k].z > a) mask |= 1u << k;
        ((device float*)(scene + S35_STRIP))[i] = float(mask);   // a scalar store: four threads share each float4
    }
    if (i == 63) {
        scene[60] = float4(S35_TAG, 0.0, 0.0, nf);
        scene[61] = float4(r, cam.x);
        scene[62] = float4(up, cam.y);
        scene[63] = float4(f, cam.z);
    }
}

// Distance from p to segment ab, and how far along it the nearest point lies.
static inline float2 s35_seg(float2 p, float2 a, float2 b) {
    float2 ab = b - a, ap = p - a;
    float h = saturate(dot(ap, ab) / max(dot(ab, ab), 1e-8));
    return float2(length(ap - ab * h), h);
}

fragment float4 fs35_pendulum(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                              constant float4* scene [[buffer(1)]],
                              texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float px = 2.0 / u.res.y;
    float3 back = u.col0.rgb, bobC = u.col1.rgb, glowC = u.col2.rgb;
    float3 r = scene[61].xyz, up = scene[62].xyz, f = scene[63].xyz;
    float3 cam = float3(scene[61].w, scene[62].w, scene[63].w);
    float nf = scene[60].w;
    float glow = s35_glow(u);
    float trails = u.opt.z, aspect = u.res.x / u.res.y;

    // The room: a dark backdrop, and a glossy floor fading into the dark with a pool of light under the row.
    float3 d = normalize(p.x * r + p.y * up + S35_F * f);
    float3 col = back * (0.03 + 0.03 * saturate(p.y * 0.5 + 0.5));
    float floorK = 0.0;
    float halfW = 0.5 * nf * S35_DX;
    if (d.y < 0.0) {
        float tf = (S35_FLOOR - cam.y) / d.y;
        float3 X = cam + d * tf;
        floorK = exp(-max(tf - S35_DIST, 0.0) * 0.45) * smoothstep(0.0, 0.03, -d.y);
        float pool = exp(-max(abs(X.x) - halfW, 0.0) * 3.0 - X.z * X.z * 2.5);
        col = mix(col, back * 0.018 + glowC * 0.07 * glow * pool, floorK);
    }
    float2 c = s35_project(float3(0.0, 0.35, 0.0), cam, r, up, f);
    col += glowC * 0.04 * glow * exp(-length_squared((p - c) * float2(0.5, 0.9)));     // light hanging in the air

    float3 lit = 0.0;
    float3 string = mix(bobC, float3(1.0), 0.3) * 0.2;
    float barW = 0.0045, bar = 0.0;
    int strip = clamp(int((p.x / aspect + 1.0) * 0.5 * float(S35_N)), 0, S35_N - 1);
    uint mask = uint(scene[S35_STRIP + (strip >> 2)][strip & 3]);
    while (mask != 0) {
        int i = int(ctz(mask));
        mask &= mask - 1;
        float4 A = scene[i], B = scene[24 + i];
        float2 rl = s35_unpack(B.w);
        float rad = rl.x, light = rl.y;
        float R = s35_reach(rad, glow);
        float2 nx = float(i + 1) < nf ? scene[i + 1].zw : A.zw;
        float2 m1 = s35_unpack(B.x), m2 = s35_unpack(B.y), rp = s35_unpack(B.z);
        // Each part only where its own box holds the pixel.
        float e = barW + 2.0 * px;
        if (all(abs(p - 0.5 * (A.zw + nx)) <= 0.5 * abs(A.zw - nx) + e)) {
            // The bar: a curved rail through the pivots, this piece from mine to the next.
            bar = max(bar, smoothstep(barW + px, barW - px, s35_seg(p, A.zw, nx).x) * light);
        }
        if (all(abs(p - 0.5 * (A.zw + A.xy)) <= 0.5 * abs(A.zw - A.xy) + e)) {
            // String: a hairline, faded to its average once thinner than a pixel.
            float2 sg = s35_seg(p, A.zw, A.xy);
            float sw = max(0.0011, px);
            lit += string * (0.0011 / sw) * smoothstep(sw * 1.5, 0.0, sg.x) * (0.35 + 0.65 * sg.y) * light;
        }
        float2 lo = min(min(A.xy, m1), m2) - R, hi = max(max(A.xy, m1), m2) + R;
        if (all(p >= lo) && all(p <= hi)) {
            // Bobs shade from the bob color toward the glow color along the row.
            float3 bc = mix(bobC, glowC, 0.3 * float(i) / float(S35_N));
            // Trail: two chords of the recent arc, fading behind the bob.
            if (trails > 0.0) {
                float2 s1 = s35_seg(p, A.xy, m1), s2 = s35_seg(p, m1, m2);
                float a1 = 1.0 - 0.5 * s1.y, a2 = 0.5 - 0.5 * s2.y;
                float w1 = rad * mix(1.0, 0.65, s1.y), w2 = rad * mix(0.65, 0.25, s2.y);
                float tr = a1 * a1 * exp(-s1.x * s1.x / (w1 * w1)) + a2 * a2 * exp(-s2.x * s2.x / (w2 * w2));
                lit += mix(glowC, bc, 0.3) * tr * 1.1 * sqrt(trails) * light;
            }
            // Bob: a glowing bead with a hot core, in a soft halo.
            float2 db = p - A.xy;
            float d2 = dot(db, db);
            float body = smoothstep(rad + px, rad - px, sqrt(d2));
            float core = exp(-d2 / (rad * rad * 0.35));
            float halo = exp(-d2 / (R * R * 0.12)) * 0.32 + exp(-d2 / (R * R * 0.45)) * 0.08;
            lit += (bc * (0.8 * body + 0.9 * core) + 0.45 * core * core + glowC * halo * glow) * light;
        }
        if (floorK > 0.0 && all(abs(p - rp) <= float2(R, R / 0.6))) {
            // Its blurred image in the floor.
            float3 bc = mix(bobC, glowC, 0.3 * float(i) / float(S35_N));
            float2 dr = (p - rp) * float2(1.0, 0.6);
            float r2 = dot(dr, dr);
            lit += (bc * 0.22 * exp(-r2 / (rad * rad * 2.0)) + glowC * 0.10 * glow * exp(-r2 / (R * R * 0.2))) * floorK * light;
        }
    }
    col = mix(col, mix(back, bobC, 0.5) * 0.30, bar) + lit;
    col *= 1.0 - 0.12 * length(p);
    return float4(s_dither(grain(s_tonemap(col, 0.6, 0.95), in.position, u.res, nt), in.position, nt), 1.0);
}

// ======================================================================
// SHADER 36 — Mountain mist
// ======================================================================
// Blue hour over ranges of mountains. Six ridgelines, each a 1D profile of
// value noise with a ridged octave for sharp crests, are composited front to
// back with the valley fog that lies in front of each; the near ones are dark
// and carry pine silhouettes, the far ones fade into the mist and the glow
// (aerial perspective), and the loop stops once a pixel is opaque, so the
// ground pays for one or two ridges and only the sky for all six. The fog
// drifts at a pace the Drift slider sets, so the fog never jumps while you
// drag it. The cursor shifts the eye: the layers parallax by depth. A click
// flushes a flock of birds from the valley below it; setup_fs36_mist flies
// three flocks of seven and gives each a bounding box, so a pixel tests birds
// only where a flock is.
// opt = (mist, ridges, drift, stars); col0 sky, col1 mist, col2 glow.
constant float  S36_TAG   = 3636.0;       // scene[1] = (tag, last frame's click, newest flock, -)
constant int    S36_FLOCK = 2;            // scene[2..4] = (start xy, start time, heading)
constant int    S36_BOX   = 5;            // scene[5..7] = bounds of each flock (min xy, max xy)
constant int    S36_BIRD  = 8;            // scene[8 + 7k + j] = (center, half-span, wing lift)
constant int    S36_NB    = 7;            // birds per flock
constant float  S36_LIFE  = 24.0;         // seconds a flock is in the air
constant float  S36_HZ    = -0.02;        // p.y of the horizon behind the farthest ridge
constant float  S36_V     = 256.0 / 3600.0;  // the fog's drift, in noise cells per second at the default pace
constant int    S36_DRIFT = 29;           // scene[29..31] = the fog's drift per layer, 6 billow then 6 wisp offsets
constant float  S36_Y[6]  = { 0.03, -0.06, -0.17, -0.31, -0.47, -0.68 };   // mean height of each ridge, far to near
constant float  S36_A[6]  = { 0.26, 0.32, 0.38, 0.42, 0.48, 0.56 };      // and its relief
constant float  S36_F[6]  = { 2.4, 1.9, 1.5, 1.2, 0.95, 0.75 };          // features grow toward the eye
constant float  S36_TREE[6] = { 0.0, 0.0, 0.0, 0.010, 0.019, 0.034 };    // pine spacing (0: none)

kernel void setup_fs36_mist(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                            uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    float rate = 0.5 * exp2((u.opt.z - 0.5) * 3.0);      // Drift: 0.18–1.4× the default
    // Each fog layer's drift, kept modulo the noise's 256-cell period so it
    // runs on for hours without losing precision or jumping. (The renderer
    // zeroes `scene` whenever the scene changes, so they start at 0.)
    for (int k = 0; k < 12; k++) {
        float near = float(k % 6) / 5.0, f = k < 6 ? 0.7 : 1.9;
        int s = S36_DRIFT + k / 4;
        float4 v = scene[s];
        v[k % 4] = glmod(v[k % 4] + u.dt * rate * S36_V * (1.0 + near) * f, 256.0);
        scene[s] = v;
    }
    float4 hd = scene[1];
    if (hd.x != S36_TAG) {                                // first run, or another shader used the buffer
        hd = float4(S36_TAG, 0.0, 0.0, 0.0);
        for (int k = 0; k < 3; k++) scene[S36_FLOCK + k] = float4(0.0, 0.0, -1e4, 1.0);
    }
    if (u.click > hd.y + 0.01 && u.mouseEffects > 0.5) {   // a new click flushes a flock from the valley below it
        int k = (int(hd.z) + 1) % 3;
        hd.z = float(k);
        float2 c = aspectCorrectedMouse(u.clickPos, u.res);
        scene[S36_FLOCK + k] = float4(c.x, min(c.y, -0.12), u.time, c.x > 0.0 ? -1.0 : 1.0);
    }
    hd.y = u.click;
    scene[1] = hd;
    for (int k = 0; k < 3; k++) {
        float4 f = scene[S36_FLOCK + k];
        float a = u.time - f.z;
        float4 bb = float4(1e3, 1e3, -1e3, -1e3);
        for (int j = 0; j < S36_NB; j++) {
            float4 b = 0.0;
            if (a > 0.0 && a < S36_LIFE) {
                float h1 = hash12(float2(f.z * 0.37 + float(j), 3.1)), h2 = hash12(float2(float(j), f.z * 0.53 + 7.7));
                float h3 = hash12(float2(h1 * 91.0, h2 * 37.0));
                // A tight cluster that bursts upward, banks toward the far side and
                // spreads out as it climbs; each bird keeps its own lag and bob.
                float la = max(a - 0.35 * h3, 0.0);
                float2 off = (float2(h1, h2) - 0.5) * float2(0.16, 0.07) * (0.35 + 0.09 * la);
                float2 c = f.xy + float2(f.w * 0.085 * la,
                                         0.42 * (1.0 - exp(-0.32 * la)) + 0.012 * la)
                         + off + float2(0.0, 0.008 * sin(la * (0.9 + h3) + h1 * 6.3));
                float size = 0.025 * (0.8 + 0.4 * h3) * mix(1.0, 0.45, la / S36_LIFE)
                           * smoothstep(0.0, 0.5, la) * smoothstep(S36_LIFE, S36_LIFE - 4.0, a);
                // Wingbeats (faster on the climb), with the odd glide.
                float beat = la * (8.5 + 2.0 * h2) * (1.0 + 0.6 * exp(-0.5 * la)) + h1 * 20.0;
                float glide = smoothstep(0.3, 0.7, sin(la * 0.45 + h2 * 9.0)) * smoothstep(3.0, 5.0, la);
                b = float4(c, size, mix(sin(beat), 0.15, glide));
                if (size > 0.0) bb = float4(min(bb.xy, c), max(bb.zw, c));
            }
            scene[S36_BIRD + k * S36_NB + j] = b;
        }
        scene[S36_BOX + k] = bb + float4(-1.0, -1.0, 1.0, 1.0) * 0.03;
    }
}

// A ridge's height at x: a broad swell for the massifs, then two ridged
// octaves (sharp crests) that grow tallest on the high ground, and a little
// roughness. Octave ratios are irrational-ish so the lattice never shows.
static float s36_ridge(float x, int i, float rug, texture2d<float> nt) {
    float f = S36_F[i], s = float(i) * 37.0 + 11.0;
    float a = vnoise(float2(x * f * 0.43, s), nt);
    float b = vnoise(float2(x * f * 1.13 + 5.1, s + 7.0), nt);
    float c = vnoise(float2(x * f * 2.71 + 2.7, s + 19.0), nt);
    float r1 = 1.0 - abs(2.0 * b - 1.0), r2 = 1.0 - abs(2.0 * c - 1.0);
    float prof = 0.55 * a + (0.25 + 0.5 * a) * (0.42 * r1 * r1 + 0.16 * r2 * r2) * (0.4 + 1.2 * rug);
    return S36_Y[i] + S36_A[i] * (prof - 0.42);
}
// Pines poking above ridge i near x (cells of spacing w, rooted on the ridge
// at their own x). Returns coverage.
static float s36_pines(float2 q, int i, float hx, float rug, float px, texture2d<float> nt) {
    float w = S36_TREE[i];
    if (w == 0.0 || q.y < hx - 0.5 * w || q.y > hx + 4.5 * w) return 0.0;
    float cell = floor(q.x / w);
    float h = hash12(float2(cell, float(i) * 7.0));
    float forest = smoothstep(0.35, 0.65, vnoise(float2(cell * w * 2.2, float(i) * 5.0 + 40.0), nt));
    if (h > 0.25 + 0.75 * forest) return 0.0;
    float cx = (cell + 0.5 + 0.3 * (fract(h * 17.0) - 0.5)) * w;
    float H = w * (2.4 + 1.8 * fract(h * 31.0));
    float base = s36_ridge(cx, i, rug, nt) - 0.15 * H;
    float dy = (q.y - base) / H;
    if (dy < 0.0 || dy > 1.0) return 0.0;
    float tier = 1.0 - fract(dy * 4.0 + 0.6);             // four drooping tiers
    float hw = H * 0.30 * (1.0 - dy) * (0.62 + 0.38 * tier) + 0.25 * px;
    return smoothstep(-px, px, hw - abs(q.x - cx)) * smoothstep(1.0, 0.97, dy);
}
fragment float4 fs36_mist(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                          constant float4* scene [[buffer(1)]],
                          texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time, me = u.mouseEffects, aspect = u.res.x / u.res.y;
    float px = 2.0 / u.res.y;
    float mist = u.opt.x * 2.0, rug = 0.35 + 1.3 * u.opt.y;
    float2 eye = (u.mouse - 0.5) * me;                      // the cursor moves the eye
    float3 sky = u.col0.rgb, fogC = u.col1.rgb, glow = u.col2.rgb;
    // The light: a glow low on the left that ebbs and returns over twenty minutes.
    float breath = 0.85 + 0.15 * sin(glmod(t, 1200.0) * (2.0 * PI / 1200.0));
    const float glowX = -0.55 * aspect;
    float3 haze = sky * 0.22 + fogC * 0.08;               // what the farthest ridge fades to: about the horizon sky

    // Front to back: the fog in front of ridge i, then ridge i; c gathers color, T what still shows through.
    float3 c = 0.0;
    float T = 1.0;
    for (int i = 5; i >= 0 && T > 0.004; i--) {
        float near = float(i) / 5.0, far = 1.0 - near;
        float k = 0.012 + 0.2 * near * near;              // parallax by depth
        float2 q = p + eye * float2(k, 0.35 * k);
        // The light each layer stands in: far ones in the glow, near ones in shadow.
        float gx = q.x - glowX;
        float3 lit = fogC * (0.30 + 0.16 * far * far) + glow * (0.12 * far * far * breath) * exp(-gx * gx * 0.25);

        // Valley fog: a bank lying low in front of ridge i, billowing as it drifts.
        float ftop = S36_Y[i] + 0.01 - 0.03 * near;     // up to about the mean ridge line: peaks stand out of it
        if (q.y < ftop + 0.12 && mist > 0.0) {
            float fx = q.x * (2.6 - near);
            float morph = t * 0.004 + float(i) * 17.0;
            float b = vnoise(float2(fx * 0.7 + scene[S36_DRIFT + i / 4][i % 4], morph), nt);
            float w = vnoise(float2(fx * 1.9 + 3.0 + scene[S36_DRIFT + (6 + i) / 4][(6 + i) % 4],
                                    q.y * 7.0 + morph * 2.0), nt);
            float top = ftop + 0.12 * (b - 0.5) + 0.04 * (w - 0.5);
            float d = smoothstep(top + 0.03, top - 0.12, q.y) * (0.4 + 0.9 * w) * mist * (0.8 - 0.25 * far);
            d = saturate(d) * (i == 5 ? 0.55 : 1.0);       // the nearest bank is thin, the eye stands in it
            c += T * d * lit * 1.25;
            T *= 1.0 - d;
        }

        // Ridge i, softer and paler with distance, lighter toward its foot where the fog thickens.
        if (q.y < S36_Y[i] + S36_A[i] * (0.13 + 0.55 * rug) + 5.0 * S36_TREE[i]) {
            float h = s36_ridge(q.x, i, rug, nt);
            float soft = px * (1.0 + 4.0 * far);
            float cov = smoothstep(-soft, soft, h - q.y);
            cov = max(cov, s36_pines(q, i, h, rug, px, nt));
            if (cov > 0.0) {
                float3 rc = mix(sky * 0.012 + fogC * 0.01, haze, 0.12 + 0.8 * pow(far, 1.3));
                rc = mix(rc, lit, saturate(0.5 * mist) * smoothstep(h - 0.02, h - 0.3, q.y) * (0.35 + 0.4 * far));
                // A faint rim where the crest catches the glow.
                rc += glow * 0.06 * far * breath * exp(-max(h - q.y, 0.0) / (0.006 + 0.01 * far)) * exp(-gx * gx * 0.3);
                c += T * cov * rc;
                T *= 1.0 - cov;
            }
        }
    }

    if (T > 0.004) {
        // Sky: deep blue overhead, paling to the glow at the horizon.
        float2 q = p + eye * 0.01;
        float y = q.y - S36_HZ;
        float gx = q.x - glowX;
        float3 s = mix(sky * 0.30 + fogC * 0.05, sky * 0.03, pow(smoothstep(-0.05, 1.2, y), 0.6));
        float hy = max(y, 0.0);
        s += glow * breath * (0.07 * exp(-hy * 3.0) * (0.3 + 0.7 * exp(-gx * gx * 0.25))
                            + 0.70 * exp(-hy * 9.0) * exp(-gx * gx * 0.3));
        s += fogC * 0.06 * exp(-hy * 9.0);                 // haze over the far range

        // A thin crescent, lit from the glow side, with a faint halo. It wanders
        // a little over an hour and a half, so nothing bright stays put all night.
        float mt = glmod(t, 5400.0) * (2.0 * PI / 5400.0);
        float2 mc = float2((0.42 + 0.12 * sin(mt)) * aspect, 0.56 + 0.07 * sin(2.0 * mt + 1.0));
        float2 mv = q - mc;
        float md = length(mv);
        const float mr = 0.032;
        s += glow * 0.05 * exp(-md * 9.0) + fogC * 0.03 * exp(-md * 3.0);
        if (md < mr + 2.0 * px) {
            float disk = smoothstep(mr + px, mr - px, md);
            float2 lv = normalize(float2(glowX, S36_HZ - 0.3) - mc);
            float shadowD = length(mv + lv * mr * 0.42);
            float crescent = disk * smoothstep(mr * 0.97 - px, mr * 0.97 + px, shadowD);
            s += (glow * 0.4 + 0.9) * crescent * 0.9 + sky * 0.03 * disk;   // and earthshine on the dark side
        }

        // Early stars, only where the glow has faded.
        float2 g = q * 55.0, ci = floor(g);
        float hs = hash12(ci);
        if (hs > 1.0 - 0.09 * u.opt.w) {
            float2 sp = ci + 0.15 + 0.7 * hash22(ci + 3.1);
            float sd = length(g - sp) / (55.0 * max(px, 0.0028));
            float st = exp(-sd * sd * 0.9) * (0.12 + 0.88 * pow(fract(hs * 13.7), 5.0))
                     * (0.7 + 0.3 * sin(t * (0.3 + hs) + hs * 40.0));
            st *= smoothstep(0.25, 0.85, y) * smoothstep(0.0, 0.08, md - mr);
            s += st * float3(0.8, 0.86, 1.0) * 0.8;
        }
        c += T * s;
    }

    // Birds, dark against the sky and fog.
    if (me > 0.0) {
        float3 birdC = sky * 0.012 + fogC * 0.02;
        for (int k = 0; k < 3; k++) {
            float4 bb = scene[S36_BOX + k];
            if (any(p < bb.xy) || any(p > bb.zw)) continue;
            for (int j = 0; j < S36_NB; j++) {
                float4 b = scene[S36_BIRD + k * S36_NB + j];
                if (b.z <= 0.0) continue;
                float sz = max(b.z, 1.5 * px);
                float2 v = (p - b.xy) / sz;
                float ax = abs(v.x);
                if (ax > 1.1 || abs(v.y) > 1.0) continue;
                float lift = 0.75 * b.w;                     // wings from down-stroke to up-stroke
                float yw = lift * ax - 0.45 * ax * ax + 0.12 * ax;
                float sl = lift - 0.9 * ax + 0.12;
                float dist = abs(v.y - yw) / sqrt(1.0 + sl * sl);
                float th = 0.11 * (1.0 - 0.7 * ax) + 0.09 * exp(-ax * ax * 40.0);
                float pq = px / sz;
                float cov = smoothstep(th + pq, th - pq, dist) * smoothstep(1.0, 0.85, ax) * min(b.z / sz, 1.0);
                c = mix(c, birdC, cov * 0.9);
            }
        }
    }

    c *= 1.0 - 0.16 * length(p) * 0.5;
    c = s_tonemap(c * 1.3, 0.5, 0.95);
    return float4(grain(s_dither(c, in.position, nt), in.position, u.res, nt), 1.0);
}

// ======================================================================
// SHADER 37 — Chladni plate
// ======================================================================
// A square metal plate bowed into a standing wave, with sand gathered on its
// nodal lines. The mode is the classic Chladni sum
//   F = cos(nπX)·cos(mπY) ± cos(mπX)·cos(nπY)
// over the plate (X, Y in [0, 1], or centered), and the sand's density is a
// Gaussian of the distance to F = 0, taken as |F| / |∇F| with an analytic
// gradient so the lines keep one width. The sand is grains, one per cell of
// a fine grid with a random offset: a grain is there when its own random
// threshold is under the density, so lines come out granular, not smooth.
// When the mode changes (every half minute, or at a click) each grain leaves
// the old line at its own moment (sooner where the new mode shakes harder, or
// nearer the bow), hops as stray dust, and lands on the new line, which starts
// wide and tightens as the sand settles. setup_fs37_chladni keeps the two
// modes, when the change began and where the bow touched, and the cursor's
// smoothed pull on the mode numbers.
// opt = (sand, change rate, shimmer, light); col0 plate, col1 sand, col2 light.
constant float S37_TAG  = 3737.0;   // scene[3] = (tag, seconds into this figure, figures so far, last frame's click)
constant float S37_HALF = 0.86;     // the plate's half-width, in p
constant float S37_CELL = 0.0115;   // grain spacing, in plate units (plate = [-1, 1]²)
constant float S37_W    = 0.026;    // half-width of a settled nodal line, in plate units
constant float S37_HOLD = 30.0;     // seconds per figure at the default change rate

// A new figure (n, m, sign, domain offset), never the current one.
static float4 s37_pick(float k, float4 cur) {
    for (int a = 0; a < 12; a++) {
        float2 h = hash22(float2(k * 1.37 + float(a) * 7.1, 4.2));
        float h2 = hash12(float2(k + float(a) * 3.3, 9.7));
        float n = 1.0 + floor(h.x * 7.0), m = 1.0 + floor(h.y * 7.0);
        float4 f = float4(n, m, h2 < 0.6 ? -1.0 : 1.0, fract(h2 * 7.3) < 0.5 ? 0.0 : 1.0);
        if (n != m && n + m >= 4.0 && n + m <= 11.0 && any(f.xy != cur.xy) && any(f.xy != cur.yx)) return f;
    }
    return float4(2.0, 5.0, -1.0, 1.0);
}
// scene[0] = new figure, scene[1] = old figure, scene[2] = (change time, bow point, 1 if bowed), scene[4].xy = cursor pull
kernel void setup_fs37_chladni(constant Uniforms& u [[buffer(0)]], device float4* scene [[buffer(1)]],
                               uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    float4 hd = scene[3];
    if (hd.x != S37_TAG) {                           // first run, or another shader used the buffer
        hd = float4(S37_TAG, 0.0, 0.0, 0.0);
        float4 f = s37_pick(0.0, 0.0);
        scene[0] = f; scene[1] = f;
        scene[2] = float4(-1e4, 0.0, 0.0, 0.0);
        scene[4] = 0.0;
    }
    hd.y += u.dt * exp2((u.opt.y - 0.5) * 2.0);      // Change rate: a figure every 15–60 s
    // A bow while grains are still in flight would make them jump, so the
    // sand gets 7 s to settle before the next one takes.
    bool bow = u.click > hd.w + 0.01 && u.mouseEffects > 0.5 && u.time - scene[2].x > 7.0;
    if (hd.y >= S37_HOLD || bow) {
        hd.y = 0.0;
        hd.z += 1.0;
        scene[1] = scene[0];
        scene[0] = s37_pick(hd.z, scene[0]);
        float2 bp = 0.0;
        if (bow) {                                   // the bow meets the edge nearest the click
            float2 c = aspectCorrectedMouse(u.clickPos, u.res) / S37_HALF;
            bp = abs(c.x) > abs(c.y) ? float2(sign(c.x), clamp(c.y, -0.9, 0.9)) : float2(clamp(c.x, -0.9, 0.9), sign(c.y));
        }
        scene[2] = float4(u.time, bp, bow ? 1.0 : 0.0);
    }
    hd.w = u.click;
    scene[3] = hd;
    // The cursor pulls the mode numbers up to ±1.2, lazily, so the lines slide rather than jump.
    float2 target = (u.mouse - 0.5) * 2.4 * u.mouseEffects;
    float4 sm = scene[4];
    sm.xy += (target - sm.xy) * (1.0 - exp(-u.dt * 0.7));
    scene[4] = sm;
}
// The mode's value at plate point q, and its gradient (per plate unit).
static float s37_mode(float2 q, float4 f, float2 pull, thread float2& g) {
    float2 X = (q + f.w) * 0.5;
    float n = f.x + pull.x, m = f.y + pull.y;
    float cnx, snx = sincos(PI * n * X.x, cnx), cmx, smx = sincos(PI * m * X.x, cmx);
    float cny, sny = sincos(PI * n * X.y, cny), cmy, smy = sincos(PI * m * X.y, cmy);
    g = 0.5 * PI * float2(-n * snx * cmy - f.z * m * smx * cny,
                          -m * cnx * smy - f.z * n * cmx * sny);
    return cnx * cmy + f.z * cmx * cny;
}
// Sand density of a line of half-width w along F = 0.
static inline float s37_line(float F, float2 g, float w) {
    float d = abs(F) * rsqrt(dot(g, g) + 4.0);       // the +4 keeps saddles from flaring
    return exp(-d * d / (w * w));
}
static inline float s37_box(float2 q, float r) {
    float2 b = abs(q) - (1.0 - r);
    return length(max(b, 0.0)) + min(max(b.x, b.y), 0.0) - r;
}
fragment float4 fs37_chladni(VSOut in [[stage_in]], constant Uniforms& u [[buffer(0)]],
                             constant float4* scene [[buffer(1)]],
                             texture2d<float> nt [[texture(0)]]) {
    float2 fc = fragCoordFromPosition(in.position, u.res);
    float2 p  = (fc * 2.0 - u.res) / u.res.y;
    float t = u.time, px = 2.0 / u.res.y;
    float2 P = p / S37_HALF;
    float pxP = px / S37_HALF;
    float tt = glmod(t, 20.0 * PI);                   // fast phases below are whole turns of this
    bool ok = scene[3].x == S37_TAG;
    float4 fN = ok ? scene[0] : float4(2.0, 5.0, -1.0, 1.0), fO = ok ? scene[1] : fN;
    float4 ch = ok ? scene[2] : float4(-1e4, 0.0, 0.0, 0.0);
    float2 pull = ok ? scene[4].xy : 0.0;
    float age = t - ch.x;
    float3 plateC = u.col0.rgb, sandC = u.col1.rgb, lightC = u.col2.rgb;
    float sand = u.opt.x, shim = u.opt.z * 2.0;
    float lamp = exp2((u.opt.w - 0.5) * 1.6);         // Light: 0.57–1.7× the lamp
    const float2 lampP = float2(-0.38, 0.46);         // where the lamp's reflection sits, plate units

    float pd = s37_box(P, 0.035);
    float inside = smoothstep(pxP, -pxP, pd);
    // The table: near black, the plate's soft shadow thrown down and right.
    float3 col = plateC * 0.010 * (1.0 - 0.3 * length(p) * 0.5);
    if (inside < 1.0) col *= 1.0 - 0.85 * smoothstep(0.18, -0.06, s37_box(P - float2(0.035, -0.055), 0.08));
    if (inside > 0.0) {
        // Brushed plate under a soft lamp: a broad sheen stretched across the grain of the brushing.
        float2 lv = P - lampP;
        float sheen = exp(-(lv.x * lv.x * 0.9 + lv.y * lv.y * 2.2)) * lamp;
        float br = vnoise(float2(P.x * 3.0, P.y * 230.0), nt) * 0.6 + vnoise(float2(P.x * 7.0 + 3.0, P.y * 520.0), nt) * 0.4;
        float3 plate = plateC * (0.030 + 0.30 * sheen * (0.7 + 0.6 * br) + 0.015 * br);

        // The vibration: time-averaged fringes on the antinodes, slowly flowing,
        // with a faint haze where the plate moves most.
        float2 gN;
        float FN = s37_mode(P, fN, pull, gN);
        float amp = saturate(abs(FN) * 0.5);
        float fr = 0.5 + 0.5 * cos(amp * 22.0 - tt * 0.6);
        plate += lightC * shim * amp * (0.010 + 0.018 * fr * fr) * (0.4 + sheen);

        // Grains: one per cell, offset at random, so a pixel can only touch the
        // grains of its four nearest cells. Each is judged at its own spot, the
        // modes extrapolated there along their gradients.
        float2 gO = 0.0;
        bool landed = age > 12.0;                      // every grain is on the new figure by now
        float FO = landed ? 1e3 : s37_mode(P, fO, pull, gO);
        float w = S37_W * (0.55 + 0.9 * sand);
        float sandK = min(sand * 2.0, 1.0);
        float2 c0 = floor(P / S37_CELL - 0.5);
        float settleHere = 1.0, cover = 0.0;
        float3 grains = 0.0;
        float shade = 1.0;
        float2 toLamp = normalize(lampP - P);
        // Once every grain has landed (delays reach ~10 s), pixels well off the
        // new lines can only touch strays, so most cells stop at their first hash.
        float strays = 0.02 * sand;
        bool quiet = landed && abs(FN) * rsqrt(dot(gN, gN) + 4.0) > S37_CELL + 2.2 * w;
        for (int k = 0; k < 4; k++) {
            float2 cell = c0 + float2(k & 1, k >> 1);
            float h1 = hash12(cell);
            if (quiet && h1 > strays + 0.05) continue;
            float2 hh = hash22(cell + 17.0);
            float h3 = fract(hh.x * 31.7 + h1 * 7.3), h2 = fract(h1 * 57.3 + hh.y * 13.1);
            float2 gp = (cell + 0.5 + (hh - 0.5) * 0.6) * S37_CELL;
            float2 dg = gp - P;
            float FOg = FO + dot(gO, dg), FNg = FN + dot(gN, dg);
            float aG = saturate(abs(FNg) * 0.6);
            // This grain's move: it leaves the old line when the new mode shakes it loose
            // (or the wave from the bow reaches it), hops as dust, and lands on the new one.
            float delay = 2.4 * h2 * (1.2 - 0.7 * aG) + ch.w * 1.1 * length(gp - ch.yz);
            float a = age - delay;
            float wOld = 1.0 - smoothstep(0.0, 0.5, a);
            float settle = smoothstep(1.0, 4.5, a);
            float wNew = smoothstep(1.0, 2.6, a);
            float fly = (1.0 - wOld) * (1.0 - wNew);
            float D = wOld * s37_line(FOg, gO, w) + wNew * s37_line(FNg, gN, w * (1.0 + 2.5 * (1.0 - settle))) + 0.3 * fly;
            D = D * sandK + strays;                    // and a few strays everywhere
            float here = smoothstep(h1 - 0.05, h1 + 0.05, D);
            settleHere = min(settleHere, settle);
            if (here <= 0.0) continue;
            // Grains on the antinodes dance; hopping ones jump further.
            float vib = S37_CELL * (0.08 * aG * (0.3 + shim) + 0.2 * fly);
            float2 jt = vib * float2(sin(7.0 * tt + h1 * 40.0), cos(6.3 * tt + h3 * 30.0));
            float r = S37_CELL * (0.30 + 0.18 * saturate(D)) * (0.8 + 0.4 * h3);
            float2 dv = -dg - jt;
            // Its shadow, cast away from the lamp, then the grain, lit on the lamp side.
            shade *= 1.0 - 0.55 * here * smoothstep(r * 1.2, r * 0.4, length(dv + toLamp * r * 0.7));
            float cv = smoothstep(r + pxP, r - pxP, length(dv)) * here;
            float lit = 0.5 + 0.5 * saturate(dot(toLamp, dv) / r * 0.8 + 0.5);
            float glint = exp2(60.0 * log2(saturate(sin(h3 * 80.0 + tt * (0.3 + 0.4 * h1))) + 1e-6)) * (0.5 + sheen);
            float3 gc = sandC * (0.30 + 0.30 * h3 + 0.40 * sheen) * lit + lightC * glint;
            grains = mix(grains, gc, cv);              // later cells overlap earlier ones
            cover = max(cover, cv);
        }
        plate *= shade;
        // Underneath the grains, where the sand lies thick, it reads as one bank.
        float Dp = s37_line(FN, gN, w) * settleHere * sandK;
        plate = mix(plate, sandC * (0.10 + 0.20 * sheen), 0.4 * Dp);
        plate = mix(plate, grains / max(cover, 1e-4), cover);

        // The bow's touch at the edge: a brief warm glow that fades.
        if (ch.w > 0.0) {
            float2 bv = P - ch.yz;
            plate += lightC * 0.5 * exp(-dot(bv, bv) * 300.0) * exp(-age * 1.2) * smoothstep(0.0, 0.05, age);
        }
        // The bevel: lit along the edges facing the lamp.
        float bev = smoothstep(-0.02, -0.002, pd);
        float2 en = normalize(P * float2(abs(P.x) > abs(P.y) ? 1.0 : 0.0, abs(P.x) > abs(P.y) ? 0.0 : 1.0) + 1e-5);
        plate += lightC * plateC * bev * (0.06 + 0.25 * saturate(dot(en, normalize(lampP)))) * lamp;
        col = mix(col, plate, inside);
    }
    col *= 1.0 - 0.18 * length(p) * 0.5;
    col = s_tonemap(col * 1.4, 0.5, 1.0);
    return float4(grain(s_dither(col, in.position, nt), in.position, u.res, nt), 1.0);
}

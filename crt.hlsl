// CRT emulation

// Define map for PS input
struct PSInput {
  float4 pos : SV_POSITION;
  float2 uv : TEXCOORD0;
};

// The terminal graphics as a texture
Texture2D shaderTexture : register(t0);
SamplerState samplerState : register(s0);

// Terminal settings such as the resolution of the texture
cbuffer PixelShaderSettings : register(b0) {
  // The number of seconds since the pixel shader was enabled
  float  Time;
  // UI Scale
  float  Scale;
  // Resolution of the shaderTexture
  float2 Resolution;
  // Background color as rgba
  float4 Background;
};

// Shader Options
#define ENABLE_CURVE            1
#define ENABLE_BEZEL            1   // plastic shell around the glass: directional bevel, screen-bias tint, rim reflection, deep-black seam, matte noise
#define ENABLE_GLASS            1   // glass faceplate effects: ambient dome lift, ultra-low-frequency screen haze, inner-rim vignette
#define ENABLE_CHROMA           1   // radial chromatic aberration + fixed RGB convergence offsets
#define ENABLE_BLOOM            1
#define ENABLE_PHOSPHOR_VEIL    1   // extra ultra-wide low-threshold bloom ("phosphor haze")
#define ENABLE_BLUR             1
#define ENABLE_GRAYSCALE        0
#define ENABLE_BLACKLEVEL       1
#define ENABLE_REFRESHLINE      0
#define ENABLE_CRT_MASK         1   // horizontal scanlines + vertical phosphor-stripe mask, unified
#define ENABLE_HALATION_RING    0   // warm inner glow rim (CRT tube-wall halation). Off – we let the FRAME stage handle the seam between glass and plastic, cool-retro-term style.
#define ENABLE_TINT             0
#define ENABLE_GRAIN            0
#define ENABLE_VIGNETTE         1
#define ENABLE_BRIGHTNESS       1
#define ENABLE_TONEMAP          1

// =====================================================================
// PARAMETER MAP — quick reference for tuning, top to bottom
// =====================================================================
//
// All knobs are #define'd next to the feature that consumes them. This
// map tells you WHICH feature each knob lives near and sketches the
// physical CRT layout from the OUTERMOST layer (viewport edge) INWARD
// to the glowing terminal pixels.
//
// Naming convention:
//   <REGION>_<PROPERTY>     all caps, single underscore between words.
//   <REGION>                where in the CRT the parameter lives.
//   <PROPERTY>              what aspect of that region it controls.
//   …_PX                    distance / size in PHYSICAL PIXELS
//                            (resolution-independent).
//   …_GAIN / _STRENGTH      strength of an additive contribution.
//   …_COLOR                 base RGB (linear).
//
// Region prefixes (outer → inner):
//   BEZEL_*       plastic shell of the simulated CRT box
//   GLASS_*       glass faceplate (curvature, rim, surface effects)
//   CHROMA_*      lens / phosphor convergence error
//   BLOOM_/VEIL_  light leaking from the gun + faceplate haze
//   GRAIN_/MASK_  sensor grit + shadow-mask grid on the picture
//   VIGNETTE_     elliptic darkening inside the glass
//   BRIGHTNESS_/  electron-gun drive (front-panel knobs)
//   TONEMAP_      monitor display adaptation (very last step)
//
// ──────────────────────────────────────────────────────────────────────
//   CROSS-SECTION  (left to right = outside → centre, all sizes in PX)
// ──────────────────────────────────────────────────────────────────────
//
//   |←──────────── BEZEL_OUTER_PX ────────────→|       (per side)
//   ┌───────────────────────────────────────────┬──────────────────┐
//   │              plastic shading              │    glass         │
//   │  full plastic │  seam ramp  │ black ring  │← rim ─→ ...      │
//   │     (rest)    │ BEZEL_SEAM  │ BEZEL_BLACK │   AA              │
//   │               │   _PX       │  _RING_PX   │ GLASS_EDGE_SOFT  │
//   │               │             │             │   _PX            │
//   └───────────────────────────────────────────┴──────────────────┘
//   ↑viewport edge                              ↑glass aperture
//   (rounded corners use GLASS_RADIUS_PX)
//
//   Once inside the glass, walking further toward the centre:
//
//   ┌────────────────────────────────────────────────────────────┐
//   │ inner-rim  │      full-bright glass       │ inner-rim      │
//   │  vignette  │     (post-fx terminal)       │  vignette      │
//   │ GLASS_     │                              │ GLASS_         │
//   │ VIGNETTE_  │     ┌────────────────┐       │ VIGNETTE_      │
//   │ PX         │     │  text gutter   │       │ PX             │
//   │ (FLOOR=    │     │ SCREEN_PADDING │       │                │
//   │  rim mult.)│     │  (uv units)    │       │                │
//   │            │     │                │       │                │
//   │            │     │   text...      │       │                │
//   │            │     │                │       │                │
//   │            │     └────────────────┘       │                │
//   └────────────────────────────────────────────────────────────┘
//
// All bezel/glass distances above are PIXEL units except SCREEN_PADDING
// (a uv ratio). Plastic thickness is equal on all four sides because
// BEZEL_OUTER_PX is an absolute pixel count, not a uv ratio.
//
// CONSTRAINT: BEZEL_BLACK_RING_PX + BEZEL_SEAM_PX must be < BEZEL_OUTER_PX,
// or the seam ramp consumes the whole plastic strip and you stop seeing
// the directional bevel. With defaults (10 + 30 = 40, 100) you have 60 px
// of "full plastic" left.
//
// ──────────────────────────────────────────────────────────────────────
//   PARAMETERS BY REGION  (file-search anchors)
// ──────────────────────────────────────────────────────────────────────
//
//   GLOBAL / LAYOUT
//     SCREEN_PADDING               background gutter inside glass (uv)
//     CURVE_INTENSITY              barrel-distortion strength
//
//   BEZEL  (plastic shell)
//     BEZEL_OUTER_PX               plastic thickness per side, pixels
//     BEZEL_CURVE_COMP             curve-bulge compensation (paired
//                                  with CURVE_INTENSITY; advanced)
//     BEZEL_COLOR                  base plastic colour
//     BEZEL_DIRECTIONAL_GAIN       "light from above" bevel strength
//     BEZEL_NOISE_STRENGTH         matte-finish micro speckle
//     BEZEL_BIAS_GAIN              screen-content tint on plastic
//     BEZEL_REFLECTION_PX          rim-glow falloff distance (px)
//     BEZEL_REFLECTION_GAIN        rim-glow strength
//     BEZEL_BLACK_RING_PX          deep-black ring width at the seam (px)
//     BEZEL_SEAM_PX                ramp-out width past the ring (px)
//     BEZEL_AO_STRENGTH            AO depth on the seam ramp (0..1+)
//
//   GLASS  (faceplate)
//     GLASS_RADIUS_PX              corner rounding of the glass aperture
//     GLASS_EDGE_SOFT_PX           rim AA softening (px)
//     GLASS_DOME_GAIN              parabolic curved-faceplate ambient
//     GLASS_HAZE_GAIN              ultra-low-frequency content bloom
//     GLASS_HAZE_DOME              haze-dome shape exponent
//     GLASS_VIGNETTE_PX            inner-rim dimming band width (px)
//     GLASS_VIGNETTE_FLOOR         brightness multiplier at the rim
//     GLASS_VIGNETTE_CURVE         shape of the inner-rim ramp
//     GLASS_VIGNETTE_BANDS         optional concentric-ring sub-stepping
//
//   PICTURE-SIDE  (gun / phosphor / camera-on-CRT artefacts)
//     BRIGHTNESS_EXPOSURE          electron-gun drive
//     BRIGHTNESS_LIFT              shadow lift
//     CHROMA_RADIAL                chromatic aberration peak (px)
//     CHROMA_FALLOFF / CENTER_DEAD shape of the radial CA
//     CHROMA_CONV_R / G / B        per-channel convergence offsets
//     BLOOM_THRESHOLD              prefilter cut for highlight bloom
//     BLOOM_SOFT_KNEE              prefilter softness
//     BLOOM_INTENSITY              overall bloom strength
//     BLOOM_CORE_SIGMA             narrow gaussian sigma (px)
//     BLOOM_HALO_SIGMA             wide gaussian sigma (px)
//     BLOOM_HALO_WEIGHT            halo vs core balance
//     BLOOM_DIRECTIONS             isotropy budget
//     VEIL_SIGMA                   phosphor-haze sigma (px)
//     VEIL_WEIGHT                  phosphor-haze strength
//     VEIL_DIRECTIONS              veil isotropy budget
//     BLUR_MULTIPLIER / STRENGTH / OFFSET    soft uniform smear
//     BLACKLEVEL_FLOOR             black is never pure black
//     REFRESHLINE_*                beam-sweep effect (multiple knobs)
//     MASK_ROW_PITCH / COL_PITCH   scanline + phosphor grid pitch (px)
//     MASK_LINE_WIDTH / DARKNESS   grid hairline
//     TINT_COLOR                   monochrome phosphor tint preset
//     GRAIN_INTENSITY              animated CRT speckle
//     VIGNETTE_START/END/INTENSITY/CURVE   elliptic corner darkening
//     HALATION_COLOR/STRENGTH      warm tube-wall glow ring (legacy,
//                                  off; superseded by GLASS_VIGNETTE)
//     TONEMAP_ROLLOFF              monitor-side knee strength
// =====================================================================

// =====================================================================
// Layout / framing parameters that don't belong to any single effect:
// they are read directly by main() to lay out where text vs. glass vs.
// bezel sits in the viewport.
// =====================================================================

// Margin of background colour INSIDE the glass, between the terminal
// text and the glass edge (so the last row/column of text isn't kissing
// the dark rim). Independent of the bezel – it affects only the layout
// of the terminal content within the glass.
//   0.00 -> text fills the glass edge-to-edge
//   0.04 -> comfortable padding
//   0.10 -> chunky, very inset text
#define SCREEN_PADDING          0.003

// All the DEBUG settings are optional
// At a minimum, #define DEBUG 1 will pass debug visualizations
// through, but that can be refined with the additional settings
// #define SHOW_UV and SHOW_POS can be useful for seeing the
// coordinates but this is more valuable when trying to see these
// coordinates when applied to the Windows Terminal, a capability
// disabled by default. SHOW_UV and SHOW_POS are independant of
// DEBUG and effectively replace the shader code being written. This
// can be useful to temporarily disable the shader code with a
// minumum output which renders during development.

// Settings - Debug
#define DEBUG                   1
//#define DEBUG_ROTATION          0.25
//#define DEBUG_SEGMENTS          1
//#define DEBUG_OFFSET            0.425
//#define DEBUG_WIDTH             0.15
#define SHOW_UV                 0
#define SHOW_POS                0

#if SHADERed
// Must be inlined to the shader or it breaks single-step debugging
PSInput patchCoordinates(PSInput pin);

struct DebugOut {
  bool show;
  float4 color;
};
DebugOut debug(float4 pos, float2 uv);
#endif

#if ENABLE_CURVE
// Strength of the barrel transform that bulges the terminal image into
// a CRT faceplate shape. 0.0 = flat (no curvature), 0.4 = default mild
// CRT bulge, 0.8 = pronounced fishbowl. Drives several downstream
// effects: scanlines bow along the same curvature, the bezel knows how
// far the curve pushes the corners outward, etc.
#define CURVE_INTENSITY         0.1

float2 transformCurve(float2 uv) {
  uv -= 0.5;				// offcenter screen
  float r = (uv.x * uv.x + uv.y * uv.y) * CURVE_INTENSITY; 	// get ratio
  uv *= 4.2 + r;				// apply ratio
  uv *= 0.25;				// zoom
  uv += 0.5;				// move back to center
  return uv;
}
#endif

// =========================================================================
// FRAME geometry — shared by both BEZEL (plastic shell) and GLASS (faceplate)
//
// The bezel and the glass live in the same coordinate system: a [0,1]²
// glass aperture, anything outside it is the plastic shell. Both
// effects compute their shading from a single signed distance to that
// rounded-rect aperture, in PIXEL units, so smoothstep widths stay
// resolution-independent and the two sides automatically agree on
// where the rim is. Everything in this section is unconditional
// infrastructure – disabling ENABLE_BEZEL or ENABLE_GLASS just turns
// off the helpers below that consume these primitives, never the
// primitives themselves.
//
// Inspired by cool-retro-term's terminal_frame.frag, but cleanly split
// between the two material concerns:
//
//   BEZEL  – plastic. Directional bevel "light from above", tight
//             black ring at the rim, ramp out to full plastic, faint
//             screen-bias tint, single-pass bloom-buffer reflection
//             approximation, matte-finish frame noise.
//   GLASS  – faceplate. Subtle parabolic dome lift (curved-screen
//             ambient), ultra-low-frequency screen haze (wide-bloom /
//             content-aware blacklevel hybrid) and inner vignette
//             that fuses the glass→ring→plastic transition.

// === Layout (used by both BEZEL and GLASS) ===

// Glass-aperture corner radius in PHYSICAL PIXELS. The glass is a
// rounded rectangle, so the dark seam between plastic and glass is
// also rounded.
//   0   -> sharp 90° corners (purist CRT look)
//   12  -> very subtle rounding
//   24  -> noticeably round (default, "consumer monitor")
//   60  -> very round, almost porthole
#define GLASS_RADIUS_PX         2.0

// AA softening width for the glass-rim mask, in pixels.
// 1.0 = single-pixel antialias band; raise for a softer rim.
#define GLASS_EDGE_SOFT_PX      1.0

// Portion of the viewport taken up by the plastic, on each side of
// the glass, in PHYSICAL PIXELS. Equal-thickness on all four sides
// regardless of viewport aspect ratio (the previous BEZEL_OUTER_WIDTH
// used uv units which made L/R thicker than T/B on a 16:9 window).
//   60   -> thin trim
//   100  -> default
//   180  -> chunky old-TV bezel
#define BEZEL_OUTER_PX          8.0

// Curve-bulge compensation in UV units. Must match how much
// CURVE_INTENSITY pushes the corners of the glass past the [0,1] uv
// range. This is approximated by the empirical fit at the edge
// midpoint of the barrel transform:
//
//     bulge_at_edge_midpoint ≈ 0.025 + 0.0313 * CURVE_INTENSITY
//
// (The CORNER bulge is slightly larger – about
//  0.025 + 0.0625 * CURVE_INTENSITY – so right at the four corners
//  the visible plastic strip will be a couple of pixels thicker than
//  BEZEL_OUTER_PX. That's a feature, not a bug: it reads as the
//  faceplate curving outward into the corners, like a real CRT.)
//
// CURVE_INTENSITY=0.10 → ~0.028
// CURVE_INTENSITY=0.25 → ~0.033 (default)
// CURVE_INTENSITY=0.40 → ~0.038
//
// Wrapped in parentheses so it can be used as a constant expression.
#define BEZEL_CURVE_COMP        (0.025 + 0.0313 * CURVE_INTENSITY)

// === Shared helpers (SDF, noise, screen-bias grid) ===

// Signed distance from `coords` (in [0,1] glass-aperture space) to
// the rounded-rect glass boundary, in PIXELS. Positive outside the
// glass, negative inside. Direct port of cool-retro-term's
// `roundedRectSdfPixels`.
float glassSdfPixels(float2 coords)
{
  float2 sizePixels   = Resolution;
  float2 centerPixels = 0.5 * Resolution;
  float2 localPixels  = coords * Resolution - centerPixels;
  float2 halfSize     = sizePixels * 0.5 - float2(GLASS_RADIUS_PX, GLASS_RADIUS_PX);
  float2 d            = abs(localPixels) - halfSize;
  return length(max(d, float2(0.0, 0.0)))
       + min(max(d.x, d.y), 0.0)
       - GLASS_RADIUS_PX;
}

// Soft glass-area mask. Returns 1 well inside the glass, 0 well
// outside, with a GLASS_EDGE_SOFT_PX antialias band across the rim.
float glassInScreen(float distPixels)
{
  return smoothstep(0.0, GLASS_EDGE_SOFT_PX, -distPixels);
}

// Hash for static frame noise (frame-coherent micro-texture, never
// animated). cool-retro-term's classic sin/dot trick.
float frameNoise(float2 v)
{
  return frac(sin(dot(v, float2(12.9898, 78.233))) * 43758.5453);
}

// 8×8 average-colour grid of the screen content, bilinearly blended.
// Used by both BEZEL (rim tint + reflection) and GLASS (low-frequency
// haze) to read what's currently on screen at very low spatial
// frequency. Lives in the shared block because deactivating either
// half shouldn't cost the other half its data source.
//
// SCREEN_BIAS_GRID controls the resolution of this grid (NxN cells
// covering the whole screen).
//   4   -> very coarse, blocky colour patches; cheapest
//   8   -> default; good balance of locality vs. cost
//   16  -> finer hue tracking near rim/haze, ~4x more samples
//   32  -> phosphor-veil-like detail in the bias source; ~16x cost
// Cost: each pixel that calls screenAmbientBias() does 4 * 5 = 20
// texture samples (4 corner cells, 5 taps each). At GRID=32 the per-
// pixel cost is unchanged — what grows is the number of *distinct*
// regions across the screen, not the work done at any one pixel. So
// raising this is essentially free at runtime; the only effect is
// finer spatial frequency in the bias signal.
#define SCREEN_BIAS_GRID        32

float3 screenRegionColour(int gx, int gy)
{
  const int N = SCREEN_BIAS_GRID;
  float inv = 1.0 / (float)N;
  float2 cellMid = (float2((float)gx, (float)gy) + 0.5) * inv;

  // 5-tap intra-cell average so each region is a real spatial average.
  float3 acc = shaderTexture.Sample(samplerState, cellMid).rgb * 0.4;
  const float2 offs[4] = {
    float2(-0.25, -0.25), float2( 0.25, -0.25),
    float2(-0.25,  0.25), float2( 0.25,  0.25)
  };
  [unroll]
  for (int i = 0; i < 4; ++i)
  {
    float2 p = cellMid + offs[i] * inv;
    acc += shaderTexture.Sample(samplerState, saturate(p)).rgb * 0.15;
  }
  return acc;
}

// Bilinearly-blended 8×8 average of the screen at glass-uv `projUV`
// (clamped to [0,1]). Smoothstepped tap fractions so cell boundaries
// don't show up.
float3 screenAmbientBias(float2 projUV)
{
  const float N = (float)SCREEN_BIAS_GRID;
  float2 g = projUV * N - 0.5;
  float2 g0 = floor(g);
  float2 t  = saturate(g - g0);
  float2 ts = t * t * (3.0 - 2.0 * t);

  int x0 = (int)clamp(g0.x,       0.0, N - 1.0);
  int y0 = (int)clamp(g0.y,       0.0, N - 1.0);
  int x1 = (int)clamp(g0.x + 1.0, 0.0, N - 1.0);
  int y1 = (int)clamp(g0.y + 1.0, 0.0, N - 1.0);

  float3 c00 = screenRegionColour(x0, y0);
  float3 c10 = screenRegionColour(x1, y0);
  float3 c01 = screenRegionColour(x0, y1);
  float3 c11 = screenRegionColour(x1, y1);
  return lerp(lerp(c00, c10, ts.x), lerp(c01, c11, ts.x), ts.y);
}

// Depth-integrated screen bias for rim reflection. Instead of reading
// a single point on the screen boundary (edge column / row), take
// several taps starting from the nearest boundary point and moving
// INWARD along the surface normal, then weight-average them. This
// approximates the "form factor" a real emitter–receiver pair would
// see: the plastic point receives light from the full visible strip
// of screen, not just the closest 1 px, and the deeper strips
// contribute with diminishing weight.
//
// Every depth tap ALSO does a 3-point average along the TANGENT
// (parallel to the boundary) direction, using a fixed
// ±tangentSpreadUV width regardless of depth. This is the primary
// knob that fights the high-frequency "one bright spot per terminal
// row" look — the shallowest tap has the highest depth weight, so
// if it samples a single point the whole reflection reads sharp no
// matter what deeper taps do. Making the tangent width constant
// across depth ensures even the near-boundary read is a soft strip.
// Set tangentSpreadUV = 0 to disable and get point taps.
//
// projUV        the boundary landing point (usually saturate(coords))
// normalUV      unit vector pointing FROM boundary INTO the screen
// spreadUV      how far the deepest tap reaches along the normal, UV
// falloff       exponent on (1-t) depth weight (bigger = tighter to
//               boundary; smaller = distant strips contribute more).
// tangentSpreadUV   tangent (along-boundary) half-width applied to
//               EVERY depth tap. 0 collapses to point taps.
float3 screenBiasIntegrated(float2 projUV, float2 normalUV,
                            float spreadUV, float falloff,
                            float tangentSpreadUV)
{
  // Tangent = 90° rotation of the normal. In UV space this is the
  // "along the boundary" direction.
  float2 tangent = float2(-normalUV.y, normalUV.x);

  const int DEPTH_TAPS = 4;
  float3 acc = 0.0;
  float  wSum = 0.0;
  [unroll]
  for (int i = 0; i < DEPTH_TAPS; ++i)
  {
    float t = (float)i / (float)(DEPTH_TAPS - 1);
    float depthW = pow(1.0 - t, falloff);
    // Tangent width is CONSTANT across depths so the shallowest tap
    // (highest depth weight) is also a soft strip, not a single point.
    float tw = tangentSpreadUV;
    float2 base = projUV + normalUV * (t * spreadUV);

    // Triangular tangent weights (0.25, 0.5, 0.25). Sums to 1 so
    // depthW alone controls each depth's total contribution.
    float2 pC = saturate(base);
    float2 pL = saturate(base - tangent * tw);
    float2 pR = saturate(base + tangent * tw);
    float3 tapC = screenAmbientBias(pC) * 0.5;
    float3 tapL = screenAmbientBias(pL) * 0.25;
    float3 tapR = screenAmbientBias(pR) * 0.25;
    acc  += (tapC + tapL + tapR) * depthW;
    wSum += depthW;
  }
  return acc / max(wSum, 1e-5);
}


#if ENABLE_BEZEL
// =========================================================================
// BEZEL — the plastic shell around the glass.
//
// Independent of ENABLE_GLASS. The bezel is a flat rectangular strip
// outside [0,1] in `coords` space; this stage gives it the look of
// moulded matte plastic with directional lighting, a tight black
// seam at the glass rim, optional screen-content tint and rim
// reflection, and a static matte-finish noise.
//
// Mathematical model (1:1 with cool-retro-term's frame.frag):
//   * 4 directional masks N/S/E/W via diagonal smoothsteps on
//     coords.x ± coords.y. Asymmetric weights bake "light from above":
//     top edge brightest, bottom edge darkest.
//   * frameShadow = (e*0.66 + w*0.66 + n*0.33 + s*1.00) * seamRamp,
//     where seamRamp goes 0 inside BEZEL_BLACK_RING_PX of the glass
//     and ramps to 1 over BEZEL_SEAM_PX – producing the embossed
//     black ring + soft fade out to full plastic.
//   * frameTint = BEZEL_COLOR * frameShadow * biasTint + reflection
//                 + matte noise.

// Solid plastic colour BEFORE any shading. cool-retro-term hard-codes
// near-black plastic so the bevel and seam read as "darker variations
// of dark", not "dark gaps in a bright frame".
//   0.05..0.10 -> JVC / black bezel look
//   0.16       -> default (very dark grey, reads as black)
//   0.20       -> dark grey
//   0.55       -> 80s beige PC monitor (needs lower NOISE_STRENGTH)
//   0.85       -> Apple IIc cream
#define BEZEL_COLOR             float3(0.5, 0.5, 0.5)

// === Bezel directional bevel ===
// Strength of the asymmetric "light from above" shading. 0 = flat
// plastic at BEZEL_COLOR brightness, 1 = full asymmetric crush
// (cool-retro-term's value).
#define BEZEL_DIRECTIONAL_GAIN  1.0

// === Bezel rim seam (deep-black ring + ramp out) ===
// 1. PURE-BLACK RING at the glass edge: the first BEZEL_BLACK_RING_PX
//    pixels OUTSIDE the glass are forced fully black.
// 2. RAMP back to full plastic over BEZEL_SEAM_PX pixels.
// At distPixels < BLACK_RING_PX                      -> 0 (ring)
// At distPixels in [BLACK_RING_PX, +SEAM_PX]         -> 0..1 ramp
// At distPixels > BLACK_RING_PX + SEAM_PX            -> 1 (full plastic)
//
// Tuned for narrow bezels (~20 px): tight ring + dominant ramp gives
// a visible AO gradient without crowding out the lit-plastic region.
//   ring 2 + ramp 8 + plastic 10  → AO covers half the bezel.
#define BEZEL_BLACK_RING_PX     2.0
#define BEZEL_SEAM_PX           30.0

// AO strength on the seam ramp. The seam mask (0 inside the black
// ring, 0..1 across the ramp) is mixed with 1.0 by this strength
// before it modulates plastic shading and reflection. So:
//   0.0  -> no AO darkening; the ramp does nothing visually
//          (black ring still pure black because that part is the
//          smoothstep itself, controlled separately)
//   0.5  -> half-strength AO; ramp dips plastic to ~50% then recovers
//   1.0  -> full AO (default); ramp dips plastic to 0 then recovers
//   1.5  -> over-driven; not physical but sometimes wanted to push
//          the dark band past plain darkness toward "the bezel
//          almost vanishes near the rim".
//
// Note: this only controls the SEAM RAMP. The pure-black ring itself
// is set by BEZEL_BLACK_RING_PX (its width); to soften the ring,
// reduce its width to 0 and rely entirely on the ramp.
#define BEZEL_AO_STRENGTH       0.8

// === Bezel matte-finish noise ===
// Static frame noise added on top of the plastic shading.
//   0.000  -> off
//   0.015  -> subtle micro-texture (default for black plastic)
//   0.040  -> cool-retro-term's value (TV-static look on bright plastic)
#define BEZEL_NOISE_STRENGTH    0.015

// === Bezel screen-bias tint ===
// Faint hue shift on the plastic from the 8×8 screen colour bias.
// Multiplicative around 1.0 so it tints existing shading rather than
// replacing it; applied AFTER the seam ramp so it cannot lift the
// black ring back out of zero.
//   0.00 -> pure-geometric plastic (closest to cool-retro-term)
//   0.20 -> default (subtle ambient hue)
//   0.40 -> obvious tint
#define BEZEL_BIAS_GAIN         0.20

// === Bezel rim reflection ===
// Single-pass approximation of cool-retro-term's "reflect the bloom
// buffer onto the curved-glass-rim band". They sample a real
// pyramidally-blurred screen copy; we reuse the 8×8 screen-bias grid
// as our blurred screen surrogate – low-frequency only, no crisp text
// edges, but on a colourful terminal the rim still glows the right hue.
//
// IMPORTANT: BEZEL_REFLECTION_PX measures falloff distance FROM THE
// OUTER EDGE OF THE SEAM RAMP outward. Reflection is also masked by
// the SAME seamMask that produces the AO ramp at the rim, so the
// black ring and the seam ramp stay dark even with bright content –
// reflection only lights plastic past the AO depression.
//
// Tuning relative to BEZEL_OUTER_PX − (BLACK_RING + SEAM):
//   ≈ lit-plastic width × 1.5..2  →  smooth full-width glow
//   ≈ lit-plastic width           →  reflection halves at the edge
//   << lit-plastic width          →  glow concentrated near the seam,
//                                     outer plastic dark (use this if
//                                     you want a visible rim hotspot)
//
//   BEZEL_REFLECTION_GAIN  Peak additive lift. 0 disables.
#define BEZEL_REFLECTION_PX     30.0
#define BEZEL_REFLECTION_GAIN   8.0

// === Rim reflection depth integration ===
// The reflection colour at each plastic pixel is not read from a
// single point on the screen boundary — that would make the rim
// mirror only the outermost row/column of the terminal (visually
// stiff and high-frequency: e.g. one blue character right at the
// edge would paint a disproportionately blue spot on the plastic
// next to it). Instead we take several taps starting at the nearest
// boundary point and marching INWARD along the local surface
// normal, then weight-average them. This approximates the form-
// factor a real emitter/receiver pair would see: the plastic
// integrates light over a strip of visible screen, weighted by how
// much of that strip is "seen" from the plastic point.
//
//   BEZEL_REFLECTION_DEPTH_UV
//                          How far inward the deepest tap reaches, in
//                          UV units of the glass aperture. 0 collapses
//                          back to the old single-point sampling.
//                            0.00 -> off (edge-only, high frequency)
//                            0.08 -> subtle depth mix, colour at edge
//                                    still dominates
//                            0.15 -> default, plastic reflects ~15% of
//                                    the visible width at low weight
//                            0.30 -> broad integration, reads more like
//                                    an ambient hue than a reflection
//   BEZEL_REFLECTION_FALLOFF
//                          Exponent on the (1-t) tap weight. Controls
//                          how the influence decays with depth:
//                            1.0 -> linear (softest, deepest strips
//                                   still contribute meaningfully)
//                            2.0 -> default, quadratic; feels
//                                   physically motivated (form factor
//                                   goes ~1/r^2)
//                            4.0 -> tight, mostly the edge with a
//                                   whiff of interior depth
//                            8.0 -> almost the old single-point
//                                   behaviour
//   BEZEL_REFLECTION_TANGENT_UV
//                          How WIDE the deepest tap's tangent (along-
//                          the-boundary) sampling reaches, in UV.
//                          Physically this is what makes distant
//                          strips contribute with LOWER SPATIAL
//                          FREQUENCY: the shallowest tap is a single
//                          point (crisp), the deepest tap averages
//                          across a ±TANGENT_UV strip (blurry). Set
//                          to 0 to disable and get pure depth
//                          integration (constant frequency across
//                          depth).
//                            0.00 -> disabled (constant frequency,
//                                    old behaviour)
//                            0.05 -> subtle, deepest tap blurs across
//                                    a ~10% wide strip
//                            0.15 -> default, deepest tap becomes a
//                                    soft wash over a 30%-wide arc
//                            0.30 -> very smeared far taps, near the
//                                    "distant emitter" limit
#define BEZEL_REFLECTION_DEPTH_UV     0.3
#define BEZEL_REFLECTION_FALLOFF      1.0
#define BEZEL_REFLECTION_TANGENT_UV   0.3

// Plastic shading function. Returns the final BEZEL colour at `coords`.
// `distPixels` is the precomputed glass SDF in pixels (positive outside
// the glass). Reading both the SDF and the inScreen mask lets the
// caller compute them once for both BEZEL and GLASS.
float3 bezelShade(float2 coords, float distPixels, float inScreen)
{
  // ----- Four directional masks (N/S/E/W) via diagonal smoothsteps -----
  // Diagonals coords.x = coords.y and coords.x = 1 - coords.y partition
  // the viewport into four triangles meeting at the centre, with the
  // glass rectangle inscribed. Each triangle is one bezel strip; AA
  // softening on the diagonals is GLASS_RADIUS_PX-scaled so corners
  // don't crease.
  float seamWidth = max(GLASS_RADIUS_PX, 0.5) / min(Resolution.x, Resolution.y);

  float e = min(
    smoothstep(-seamWidth, seamWidth, coords.x - coords.y),
    smoothstep(-seamWidth, seamWidth, coords.x - (1.0 - coords.y))
  );
  float s = min(
    smoothstep(-seamWidth, seamWidth, coords.y - coords.x),
    smoothstep(-seamWidth, seamWidth, coords.x - (1.0 - coords.y))
  );
  float w = min(
    smoothstep(-seamWidth, seamWidth, coords.y - coords.x),
    smoothstep(-seamWidth, seamWidth, (1.0 - coords.x) - coords.y)
  );
  float n = min(
    smoothstep(-seamWidth, seamWidth, coords.x - coords.y),
    smoothstep(-seamWidth, seamWidth, (1.0 - coords.x) - coords.y)
  );

  // Pure-geometric seam ramp: 0 inside the black ring, 0..1 across
  // the seam ramp, 1 beyond. This is the SINGLE source of truth for
  // "how dark is this pixel because of the rim seam"; both the
  // directional shadow AND the rim reflection multiply by it, so the
  // AO-style depression at the rim never gets lit back up by the
  // reflection.
  //
  // Distance metric: L∞ (Chebyshev / square box), NOT the rounded-rect
  // Euclidean SDF used for `inScreen`. The bezel is a flat square
  // frame, so its AO contour lines should be square (parallel to the
  // viewport edges, sharp 90° corners); using the rounded-rect SDF
  // would make the AO arcs follow the glass corner radius and bow
  // inward at the four corners – which doesn't match "flat plastic
  // sitting next to a curved-corner aperture" physically. Each axis
  // independently measures distance from the glass rectangle, then
  // we take the max for the box distance.
  //
  // (`inScreen` and the AA rim mask still use the rounded-rect
  // Euclidean SDF because the GLASS itself has rounded corners; only
  // the bezel's AO geometry is square.)
  float2 distAxis = max(abs(coords - 0.5) - 0.5, float2(0.0, 0.0)) * Resolution;
  float  distBox  = max(distAxis.x, distAxis.y);
  // Raw seam mask: 0 inside the black ring, 0..1 across the ramp,
  // 1 beyond. This is the geometric AO depth.
  float seamRaw  = smoothstep(BEZEL_BLACK_RING_PX,
                              BEZEL_BLACK_RING_PX + BEZEL_SEAM_PX,
                              distBox);
  // Apply BEZEL_AO_STRENGTH: 1.0 = full AO (raw mask), 0.0 = no AO
  // (mask flat at 1). Mixing with 1.0 blends seamRaw toward "no
  // darkening" without changing the BLACK_RING extent — the black
  // ring is geometric (BEZEL_BLACK_RING_PX wide) and stays as long
  // as that width is non-zero. Strength only controls the depth of
  // the seam ramp's plastic-darkening contribution.
  float seamMask = lerp(1.0, seamRaw, BEZEL_AO_STRENGTH);

  // Asymmetric "light from above" weights: top dimmest contribution,
  // bottom full, sides mid. Multiplied by seamMask so the rim is dark
  // by geometry first, lit by direction second.
  float frameShadow = (e * 0.66 + w * 0.66 + n * 0.33 + s * 1.00) * seamMask;

  // Optional taste-tuning of the directional contribution.
  frameShadow = lerp(1.0, frameShadow, BEZEL_DIRECTIONAL_GAIN);

  // Plastic = base colour × shadow.
  float3 tint = BEZEL_COLOR * frameShadow;

  // Compute screen-bias once for the multiplicative HUE TINT. This
  // stays a single-point read: tint is a very subtle hue shift and
  // making it depth-integrated would just wash it out.
  float3 bias = screenAmbientBias(saturate(coords));

  // Multiplicative bias hue shift. Applied AFTER the seam ramp so the
  // black ring stays black: tint is already 0 there, so any multiply
  // stays 0.
  tint *= 1.0 + (bias - 0.5) * 2.0 * BEZEL_BIAS_GAIN;

  // Depth-integrated screen bias for the rim REFLECTION. See the
  // documentation on BEZEL_REFLECTION_DEPTH_UV / _FALLOFF above for
  // the physical motivation. Rather than painting the plastic with
  // the single closest boundary pixel (edge-only, high frequency,
  // reads as "the outermost row of characters is a magic mirror"),
  // we march a few taps INTO the screen along the local normal and
  // take a weighted average.
  //
  // Normal direction: point from the boundary landing point back
  // toward the screen centre. `saturate(coords)` snaps a plastic
  // pixel to its closest boundary point; `(0.5 - saturate(coords))`
  // then points inward. Normalise it so the DEPTH_UV knob is in
  // uniform UV distance regardless of which side of the frame we're
  // on. When the plastic pixel is INSIDE the glass (shouldn't happen
  // in practice, but keeps the function total) `dir` collapses to 0
  // and the tap loop just re-reads the boundary point four times.
  float3 reflectBias;
  {
    float2 boundary = saturate(coords);
    float2 dir      = float2(0.5, 0.5) - boundary;
    float  dlen     = length(dir);
    float2 normalUV = (dlen > 1e-5) ? dir / dlen : float2(0.0, 0.0);
    reflectBias = screenBiasIntegrated(boundary, normalUV,
                                       BEZEL_REFLECTION_DEPTH_UV,
                                       BEZEL_REFLECTION_FALLOFF,
                                       BEZEL_REFLECTION_TANGENT_UV);
  }

  // Additive rim reflection. Two factors:
  //   * outer falloff: smoothstep over BEZEL_REFLECTION_PX – the
  //     reflection peaks at the seam-ramp's outer edge and fades over
  //     this distance.
  //   * seamMask: the SAME geometric "depth into plastic" ramp that
  //     darkens frameShadow. Multiplying it in here ensures the
  //     reflection respects the AO at the rim instead of painting
  //     over it. Result: the deep-black ring + seam ramp stay dark
  //     no matter how bright the screen content gets, while the
  //     plastic just past the seam picks up the rim glow.
  //
  // Falloff distance also uses the L∞ box metric (distBox), same as
  // seamMask: a flat plastic frame's reflective falloff goes parallel
  // to its outer edge, with sharp 90° corners — not arcs that follow
  // the glass radius.
  float reflectFalloff = 1.0 - smoothstep(0.0, BEZEL_REFLECTION_PX,
                                          max(distBox - BEZEL_BLACK_RING_PX
                                              - BEZEL_SEAM_PX, 0.0));
  float plasticMask = 1.0 - inScreen;
  tint += reflectBias * (BEZEL_REFLECTION_GAIN * reflectFalloff
                         * seamMask * plasticMask);

  // Matte-finish noise.
  float noise = frameNoise(coords * Resolution) - 0.5;
  tint = saturate(tint + float3(noise, noise, noise) * BEZEL_NOISE_STRENGTH);

  return tint;
}
#endif


#if ENABLE_GLASS
// =========================================================================
// GLASS — the faceplate of the simulated CRT.
//
// Independent of ENABLE_BEZEL. Three terms, all driven from the same
// rounded-rect SDF the bezel uses, so the glass and the bezel
// automatically agree on where the rim is:
//
//   * DOME (glassDome)       Subtle additive parabolic lift suggesting
//                             a curved faceplate catching ambient light.
//                             Centre-bright, edge-zero, additive.
//   * HAZE (glassHaze)       Ultra-low-frequency content-aware lift
//                             from the 8×8 screen-bias grid. Reads as
//                             both wide bloom AND content-aware black-
//                             level: bright text leaks colour into the
//                             surrounding glass, blacks near coloured
//                             content take on that colour, blacks far
//                             from any content stay clean.
//   * VIGNETTE (glassVignette) Multiplicative dim of the glass interior
//                             near the rim, sharing the rounded-rect
//                             SDF with the bezel's black ring so the
//                             glass→ring→plastic transition reads as
//                             one continuous curve.
//
// All three operate in HDR working space (called BEFORE the final
// monitor tonemap in main()).

// === Glass dome lift ===
// Parabolic peak in the centre of the glass that fades to 0 at the rim.
// cool-retro-term composites the dome onto the screen at low alpha so
// its visual contribution is modest – we follow that.
//   0.00 -> off
//   0.05 -> default (subtle, only really visible on dark backgrounds)
//   0.20 -> obvious bright-centre spotlight
#define GLASS_DOME_GAIN         0.05

// === Glass haze (ultra-low-frequency screen bloom) ===
// Additive lift from the 8×8 screen-bias grid, dome-shaped so the
// haze peaks toward the centre and falls to 0 at the rim where the
// vignette and ring take over.
//
// Doubles as a content-aware blacklevel: each region's blacks get
// lifted toward that region's local average, while blacks far from
// any colour stay at the static BLACKLEVEL floor.
//
//   GLASS_HAZE_GAIN  Peak additive lift per unit of bias colour.
//                      0.00 -> off
//                      0.05 -> default (subtle low-frequency glow)
//                      0.15 -> obvious "lit from within"
//                      0.30 -> milky, hides text contrast
//   GLASS_HAZE_DOME  Power on the dome shape (haze concentration):
//                      0.0 -> uniform across the glass
//                      1.0 -> default (peak in centre, 0 at rim)
//                      2.0 -> tight central concentration only
#define GLASS_HAZE_GAIN         0.03
#define GLASS_HAZE_DOME         1.0

// === Glass inner-rim vignette ===
// Multiplicative dim of the glass interior near the rim. Shares the
// rounded-rect SDF with the bezel's black ring, so the glass-edge
// dimming, the ring, and the plastic ramp share one continuous curve.
// This is what fuses the three transitions into one smooth seam.
//
//   GLASS_VIGNETTE_PX     Width of the dimming band in pixels (inside
//                          the glass, measured from the rim).
//                            0   -> off
//                            40  -> tight band right at the rim
//                            100 -> default
//                            200 -> nearly half the glass dims
//   GLASS_VIGNETTE_FLOOR  Brightness multiplier at the rim itself.
//                            1.0 -> off
//                            0.5 -> default (rim at half brightness)
//                            0.2 -> rim almost meets the black ring
//                            0.0 -> rim fully black
//   GLASS_VIGNETTE_CURVE  Power on the smoothstep ramp.
//                            0.5 -> dims fast near rim, holds bright
//                                    deeper (sharp glass interior)
//                            1.6 -> default (gentle holding then plunge)
//                            4.0 -> very pronounced "edge only" dip
#define GLASS_VIGNETTE_PX       50.0
#define GLASS_VIGNETTE_FLOOR    0.03
#define GLASS_VIGNETTE_CURVE    0.2

// Returns the glass dome additive lift at `coords`. inScreen masks
// it to the glass interior.
float3 glassDome(float2 coords, float inScreen)
{
  float prodTerm = coords.x * coords.y * (1.0 - coords.x) * (1.0 - coords.y);
  float dome     = sqrt(saturate(prodTerm * 25.0)) * inScreen;
  return float3(dome, dome, dome) * GLASS_DOME_GAIN;
}

// Returns the glass haze additive lift at `coords`. distPixels is the
// precomputed glass SDF; the helper only adds energy inside the glass.
float3 glassHaze(float2 coords, float distPixels)
{
  if (distPixels >= 0.0) return float3(0.0, 0.0, 0.0);

  float3 bias = screenAmbientBias(saturate(coords));

  float prodTerm = coords.x * coords.y * (1.0 - coords.x) * (1.0 - coords.y);
  float dome     = sqrt(saturate(prodTerm * 25.0));
  dome = pow(saturate(dome), GLASS_HAZE_DOME);

  return bias * (GLASS_HAZE_GAIN * dome);
}

// Returns the inner-rim vignette multiplier in
// [GLASS_VIGNETTE_FLOOR, 1.0]. distPixels is the precomputed glass
// SDF. Outside the glass returns 1.0 (no-op for plastic pixels).
float glassVignette(float distPixels)
{
  if (distPixels >= 0.0) return 1.0;

  float u = saturate(-distPixels / max(GLASS_VIGNETTE_PX, 1e-5));
  float t = smoothstep(0.0, 1.0, u);
  t = pow(t, GLASS_VIGNETTE_CURVE);

  return lerp(GLASS_VIGNETTE_FLOOR, 1.0, t);
}
#endif


#if ENABLE_BEZEL || ENABLE_GLASS
// =========================================================================
// COMPOSITE — soft mix between plastic and glass at the rounded-rect rim.
//
// Pure linear-light alpha blend. inScreen is the AA mask from
// glassInScreen(); the caller passes a fully-shaded plastic colour
// (or 0 when ENABLE_BEZEL is off) and a fully-shaded glass colour
// (the post-fx terminal output, possibly with dome/haze added).
//
// This function intentionally has NO knowledge of either side's
// shading – it just lerps. All look-and-feel decisions live in
// bezelShade() and the glass* helpers.
float3 bezelGlassMix(float3 plasticColor, float3 glassColor, float inScreen)
{
  return lerp(plasticColor, glassColor, inScreen);
}
#endif



#if ENABLE_BLOOM
// Single-pass bloom. Because we only get one pass with no intermediate
// render targets, we cannot do a true separable 2D Gaussian (which is a
// function composition – H then V, not H+V averaged). Instead we sample
// 1D Gaussians along N evenly-spaced directions and average them; the
// resulting kernel is rotationally symmetric (to within the angular
// sampling error) – it is an ISOTROPIC blur, not a "+"-shaped one.
// Reference for the direction-averaging trick: Kraus, "Bloom in a
// single full-screen pass", and the Unity post-processing v2 notes on
// circular Gaussians.
//
// Along each direction we use Jimenez's linear-tap trick so each fetch
// sums two adjacent texels at the Gaussian-weighted midpoint; the tap
// offsets are expressed in PIXELS and then converted to uv via
// Resolution. Weights are recomputed at runtime from the current sigma
// so that varying sigma actually varies the Gaussian (not just rescales
// offsets under a fixed-sigma weight table, which would introduce
// ghosting at large radii).
//
// To emulate a multi-level bloom (pyramid) we sum two such blurs – a
// narrow "core" and a wide "halo". This approximates the sum of a mip
// chain's contributions without ever taking sparse samples.
#define BLOOM_THRESHOLD         0.2   // luminance below this contributes nothing. cool-retro-term uses no prefilter at all because the terminal background is black; we keep a tiny floor so pure black stays pure.
#define BLOOM_SOFT_KNEE         0.5    // 0 = hard threshold, 1 = very soft
#define BLOOM_INTENSITY         3.5    // overall bloom strength
#define BLOOM_CORE_SIGMA        2.0    // narrow Gaussian sigma, in PIXELS
#define BLOOM_HALO_SIGMA        4.0    // wide Gaussian sigma, in PIXELS
#define BLOOM_HALO_WEIGHT       0.6    // how much the wide halo contributes vs. core
#define BLOOM_DIRECTIONS        16      // 1D-Gaussian rays averaged for isotropy
                                       // (4 = cheaper but slight "X" bias;
                                       //  8 = visually circular; 16 = overkill)

// Relative luminance (Rec. 709) used to pick out bright pixels.
float bloomLuminance(float3 c)
{
  return dot(c, float3(0.2126, 0.7152, 0.0722));
}

// Soft-knee threshold (same idea as Unity/UE bloom prefilter). Returns a
// scalar in [0,1] that attenuates pixels below the threshold smoothly.
float bloomPrefilterWeight(float lum)
{
  float knee = BLOOM_THRESHOLD * BLOOM_SOFT_KNEE + 1e-5;
  float soft = lum - BLOOM_THRESHOLD + knee;
  soft = clamp(soft, 0.0, 2.0 * knee);
  soft = soft * soft / (4.0 * knee + 1e-5);
  float contribution = max(lum - BLOOM_THRESHOLD, soft);
  return contribution / max(lum, 1e-5);
}

// Sample the scene and return only its bright part (the bloom "source"),
// with a Karis-style firefly suppression applied. Without this, a single
// very-bright pixel spread through a Gaussian turns into multiple smaller
// bright dots that shimmer frame-to-frame on moving content. The
// 1/(1+L) factor compresses extreme highlights so they contribute their
// fair share rather than dominating every tap that touches them.
// Reference: Karis, "Tone Mapping" (SIGGRAPH 2013), Call of Duty AW.
float3 bloomPrefilter(float2 uv)
{
  float3 c = shaderTexture.Sample(samplerState, uv).rgb;
  float  lum = bloomLuminance(c);
  c *= bloomPrefilterWeight(lum);
  // Karis average: weight by 1/(1+L) so fireflies don't dominate.
  c *= 1.0 / (1.0 + bloomLuminance(c));
  return c;
}

// 1D Gaussian blur along a single direction, computed with Jimenez's
// linear-tap trick (each Sample() sits between two adjacent texels so
// hardware bilinear filtering returns their Gaussian-weighted sum in one
// fetch). Weights are recomputed for the given sigma so that changing
// sigma actually reshapes the Gaussian – this is what fixes the
// "offsets grow but weights don't" ghosting at large radii.
//
// `dir` is a unit vector in uv-space pixel units: multiply by the texel
// size once, outside, and this function stays oblivious to axes.
//
// 4 linear taps = 7 effective texel samples along the ray, symmetric
// around the centre. We deliberately do NOT re-fetch the centre tap
// twice (it's the single `w0` term) so each directional blur costs
// (1 + 2*3) = 7 sample ops, matching the classic Jimenez layout.
float3 bloomBlur1D(float2 uv, float2 dirTexel, float sigma)
{
  // Canonical linear-tap offsets (in texel units along `dirTexel`) for a
  // 7-tap Gaussian. These are pair midpoints, i.e. `(i*w_i + (i+1)*w_{i+1})
  // / (w_i + w_{i+1})` for the standard 1-pixel-spaced Gaussian; keeping
  // them fixed and recomputing weights per-sigma gives a well-behaved
  // blur across the sigma range we care about (2..16 px).
  const float linearOffsets[3] = { 1.38461538, 3.23076923, 5.07692308 };

  // Evaluate the continuous Gaussian at each linear-tap distance and at
  // the centre, then normalise so the blur is energy-preserving for any
  // sigma. The `2*` on the side taps accounts for the symmetric pair
  // (+offset and -offset) contributing together.
  float inv2s2 = 1.0 / (2.0 * sigma * sigma + 1e-6);
  float w0 = 1.0;
  float w1 = exp(-linearOffsets[0] * linearOffsets[0] * inv2s2);
  float w2 = exp(-linearOffsets[1] * linearOffsets[1] * inv2s2);
  float w3 = exp(-linearOffsets[2] * linearOffsets[2] * inv2s2);
  // Each linear-tap fetch sums TWO texels, so its effective weight is
  // roughly 2x the per-texel weight. The normalisation below makes the
  // exact factor irrelevant – what matters is that all four weights are
  // evaluated from the same Gaussian.
  float wSum = w0 + 2.0 * (w1 + w2 + w3);
  w0 /= wSum;
  w1 /= wSum;
  w2 /= wSum;
  w3 /= wSum;

  float3 col = bloomPrefilter(uv) * w0;

  float2 o1 = dirTexel * linearOffsets[0];
  float2 o2 = dirTexel * linearOffsets[1];
  float2 o3 = dirTexel * linearOffsets[2];

  col += bloomPrefilter(uv + o1) * w1;
  col += bloomPrefilter(uv - o1) * w1;
  col += bloomPrefilter(uv + o2) * w2;
  col += bloomPrefilter(uv - o2) * w2;
  col += bloomPrefilter(uv + o3) * w3;
  col += bloomPrefilter(uv - o3) * w3;

  return col;
}

// Isotropic single-pass Gaussian blur: average N 1D Gaussians taken
// along evenly-spaced directions. This is a genuinely rotationally
// symmetric kernel (up to the angular sampling) rather than the "+"
// cross you get from `(H + V) * 0.5`. For N=8 the angular aliasing is
// invisible for bloom purposes.
//
// Cost: N * (1 + 6) texture samples per call = 56 taps at N=8. That's
// fine for a full-screen post-fx pass on a terminal; if it ever matters
// on a low-end GPU, drop BLOOM_DIRECTIONS to 4 or 6.
float3 bloomGaussian(float2 uv, float sigma)
{
  float2 texel = 1.0 / Resolution;

  // Note: each directional 1D blur is independently normalised so its
  // weights sum to 1. Averaging N of them therefore also sums to 1 in
  // total, i.e. the result is energy-preserving. The centre tap is
  // effectively counted once per direction (it lives in every ray),
  // which makes the final 2D kernel slightly peakier at the centre
  // than a mathematically "pure" 2D Gaussian. For bloom this reads as
  // a slightly tighter core surrounded by a smooth isotropic halo,
  // which is visually desirable – so we leave it as-is rather than
  // subtracting the (N-1) duplicate centre contributions.

  float3 acc = 0.0;
  [unroll]
  for (int i = 0; i < BLOOM_DIRECTIONS; ++i)
  {
    // Angle spans [0, pi) – pairs (+offset, -offset) inside bloomBlur1D
    // already cover the opposite half, so going past pi would just
    // duplicate directions.
    float  theta = (3.14159265 / (float)BLOOM_DIRECTIONS) * (float)i;
    float2 dir   = float2(cos(theta), sin(theta)) * texel;
    acc += bloomBlur1D(uv, dir, sigma);
  }

  return acc / (float)BLOOM_DIRECTIONS;
}

float3 bloom(float3 color, float2 uv)
{
  // Emulated bloom chain: instead of summing many sparse mip levels
  // (which would ghost), we sum two dense isotropic Gaussians – a narrow
  // core and a wide halo. The halo approximates the combined
  // contribution of the higher mip levels in a real bloom pyramid.
  float3 core = bloomGaussian(uv, BLOOM_CORE_SIGMA);
  float3 halo = bloomGaussian(uv, BLOOM_HALO_SIGMA);

  float3 bloomColor = core + halo * BLOOM_HALO_WEIGHT;
  bloomColor /= (1.0 + BLOOM_HALO_WEIGHT); // keep energy roughly normalised

  // No saturate here: let the extra energy flow downstream. The final
  // tonemap stage is responsible for mapping everything back into [0,1].
  return color + bloomColor * BLOOM_INTENSITY;
}
#endif

#if ENABLE_PHOSPHOR_VEIL
// Additional ultra-wide, very low-threshold bloom layer applied on top
// of the BLOOM core+halo. Models the diffuse haze of the phosphor
// coating and the glass itself – every pixel (not just bright ones)
// leaks a little light into its neighbourhood, so the tube never looks
// perfectly crisp even on mid-grey content. Runs the same isotropic
// Gaussian as the bloom stage but with:
//   * threshold near 0 -> all pixels contribute, not only highlights
//   * sigma >> halo    -> soft full-screen haze
//   * small weight     -> tube looks hazy, not washed out
// Static spatial effect – no Time used.
#define VEIL_SIGMA              24.0   // very wide Gaussian, in PIXELS
#define VEIL_WEIGHT             0.12   // how much haze we add on top
// Number of 1D Gaussian rays averaged for the veil. Independent of
// BLOOM_DIRECTIONS so the veil can be used even when ENABLE_BLOOM=0.
// 6 is usually enough – the veil is so wide that angular sampling
// error is invisible.
#define VEIL_DIRECTIONS         6

// Unbiased phosphor haze. Unlike the highlight-only `bloom()`, the veil
// takes the FULL image (no prefilter threshold) through a very-wide
// Gaussian, so even mid-grey content contributes. The result is a soft
// full-screen glow that never looks like "bright pixels flaring" – it
// looks like "the phosphor itself isn't perfectly sharp", which is the
// physically correct behaviour for a real CRT coating.
//
// Implementation note: we deliberately do NOT reuse the bloom prefilter
// (which zeroes low-luminance pixels). A dedicated inline averager per
// direction keeps the cost to one extra Gaussian-shaped pass, but
// without the threshold.
float3 veilBlur1D(float2 uv, float2 dirTexel, float sigma)
{
  const float linearOffsets[3] = { 1.38461538, 3.23076923, 5.07692308 };
  float inv2s2 = 1.0 / (2.0 * sigma * sigma + 1e-6);
  float w0 = 1.0;
  float w1 = exp(-linearOffsets[0] * linearOffsets[0] * inv2s2);
  float w2 = exp(-linearOffsets[1] * linearOffsets[1] * inv2s2);
  float w3 = exp(-linearOffsets[2] * linearOffsets[2] * inv2s2);
  float wSum = w0 + 2.0 * (w1 + w2 + w3);
  w0 /= wSum; w1 /= wSum; w2 /= wSum; w3 /= wSum;

  float2 o1 = dirTexel * linearOffsets[0];
  float2 o2 = dirTexel * linearOffsets[1];
  float2 o3 = dirTexel * linearOffsets[2];

  float3 c = shaderTexture.Sample(samplerState, uv).rgb * w0;
  c += shaderTexture.Sample(samplerState, uv + o1).rgb * w1;
  c += shaderTexture.Sample(samplerState, uv - o1).rgb * w1;
  c += shaderTexture.Sample(samplerState, uv + o2).rgb * w2;
  c += shaderTexture.Sample(samplerState, uv - o2).rgb * w2;
  c += shaderTexture.Sample(samplerState, uv + o3).rgb * w3;
  c += shaderTexture.Sample(samplerState, uv - o3).rgb * w3;
  return c;
}

float3 phosphorVeil(float3 color, float2 uv)
{
  float2 texel = 1.0 / Resolution;
  float3 acc = 0.0;
  [unroll]
  for (int i = 0; i < VEIL_DIRECTIONS; ++i)
  {
    float  theta = (3.14159265 / (float)VEIL_DIRECTIONS) * (float)i;
    float2 dir   = float2(cos(theta), sin(theta)) * texel;
    acc += veilBlur1D(uv, dir, VEIL_SIGMA);
  }
  acc /= (float)VEIL_DIRECTIONS;

  // Additive – tonemap clamps at the end.
  return color + acc * VEIL_WEIGHT;
}
#endif

#if ENABLE_BLUR
// Cheap separable-ish soft blur, mixed back into the original. Adds a
// small smear that softens text edges without going through the full
// bloom pipeline.
//   BLUR_OFFSET     spacing between neighbouring taps, in uv units.
//   BLUR_STRENGTH   how much of the blur is mixed back in.
//   BLUR_MULTIPLIER overall gain on the blurred copy before mixing.
#define BLUR_MULTIPLIER         1.05
#define BLUR_STRENGTH           0.2
#define BLUR_OFFSET             0.003

static const float blurWeights[9]={0.0, 0.092, 0.081, 0.071, 0.061, 0.051, 0.041, 0.031, 0.021};

float3 blurH(float3 c, float2 uv)
{
  float3 screen =
    shaderTexture.Sample(samplerState, uv).rgb * 0.102;
  [unroll]
  for (int i = 1; i < 9; i++) screen +=
    shaderTexture.Sample(samplerState, uv + float2( i * BLUR_OFFSET, 0)).rgb * blurWeights[i];
  [unroll]
  for (int j = 1; j < 9; j++) screen +=
    shaderTexture.Sample(samplerState, uv + float2(-j * BLUR_OFFSET, 0)).rgb * blurWeights[j];
  return screen * BLUR_MULTIPLIER;
}

float3 blurV(float3 c, float2 uv)
{
  float3 screen =
    shaderTexture.Sample(samplerState, uv).rgb * 0.102;
  [unroll]
  for (int i = 1; i < 9; i++) screen +=
    shaderTexture.Sample(samplerState, uv + float2(0,  i * BLUR_OFFSET)).rgb * blurWeights[i];
  [unroll]
  for (int j = 1; j < 9; j++) screen +=
    shaderTexture.Sample(samplerState, uv + float2(0, -j * BLUR_OFFSET)).rgb * blurWeights[j];
  return screen * BLUR_MULTIPLIER;
}

float3 blur(float3 color, float2 uv)
{
  float3 blur = (blurH(color, uv) + blurV(color, uv)) / 2 - color;
  float3 blur_mask = blur * BLUR_STRENGTH;
  //return blur_mask;
  // No saturate: tonemap at the end is the single clamp point.
  return color + blur_mask;
}
#endif

#if ENABLE_GRAYSCALE
// Pick exactly one of the four formulations to be 1; the others 0.
//   INTENSITY  – simple (R+G+B)/3 average
//   GLEAM      – gamma-correct intensity
//   LUMINANCE  – Rec. 601-style perceptual weighting
//   LUMA       – gamma-correct luminance
#define GRAYSCALE_INTENSITY     0
#define GRAYSCALE_GLEAM         0
#define GRAYSCALE_LUMINANCE     1
#define GRAYSCALE_LUMA          0

// Bloom doesn't play well with the way Gleam and Luma calculate
// grayscale (they work in gamma space), so when both are on fall back
// to plain Luminance.
#if ENABLE_BLOOM && (GRAYSCALE_GLEAM || GRAYSCALE_LUMA)
#undef GRAYSCALE_INTENSITY
#undef GRAYSCALE_GLEAM
#undef GRAYSCALE_LUMINANCE
#undef GRAYSCALE_LUMA
#define GRAYSCALE_LUMINANCE 1
#endif

// https://journals.plos.org/plosone/article?id=10.1371/journal.pone.0029740
float3 rgb2intensity(float3 c)
{
  return (c.r + c.g + c.b) / 3.0;
}

#define GAMMA 2.2
float3 gamma(float3 c)
{
  return pow(c, GAMMA);
}

float3 invGamma(float3 c)
{
  return pow(c, 1.0 / GAMMA);
}

float3 rgb2gleam(float3 c)
{
  c = invGamma(c);
  c= rgb2intensity(c);
  return gamma(c);
}

float3 rgb2luminance(float3 c)
{
  return 0.2989 * c.r + 0.5866 * c.g + 0.1145 * c.b;
}

float3 rgb2luma(float3 c)
{
  c = invGamma(c);
  c = 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b;
  return gamma(c);
}

float3 grayscale(float3 color)
{
  // No saturate: the grayscale conversions themselves don't introduce
  // out-of-range values (they're weighted averages / gamma-space averages
  // of the input), so any >1 energy coming in from bloom etc. is preserved
  // and handed to the final tonemap.
  #if GRAYSCALE_INTENSITY
  color.rgb = rgb2intensity(color.rgb);
  #elif GRAYSCALE_GLEAM
  color.rgb = rgb2gleam(color.rgb);
  #elif GRAYSCALE_LUMINANCE
  color.rgb = rgb2luminance(color.rgb);
  #elif GRAYSCALE_LUMA
  color.rgb = rgb2luma(color.rgb);
  #else // Error, strategy not defined
  color.rgb = float3(1.0, 0.0, 1.0) - color.rgb;
  #endif

  return color;
}
#endif

#if ENABLE_TINT
// Per-channel multiplicative phosphor tint. Pick TINT_COLOR from one of
// the named presets below (or define your own float3). Defined BEFORE
// blacklevel because blacklevel's default floor can derive from
// TINT_COLOR when both are enabled.
// Colour variations from https://superuser.com/a/1206781
#define TINT_AMBER              float3(1.0, 0.7, 0.0) // P3 phosphor
#define TINT_LIGHT_AMBER        float3(1.0, 0.8, 0.0)
#define TINT_GREEN_1            float3(0.2, 1.0, 0.0)
#define TINT_APPLE_II           float3(0.2, 1.0, 0.2) // P1 phosphor
#define TINT_GREEN_2            float3(0.0, 1.0, 0.2)
#define TINT_APPLE_IIc          float3(0.4, 1.0, 0.4) // P24 phosphor
#define TINT_GREEN_3            float3(0.0, 1.0, 0.4)
#define TINT_WARM               float3(1.0, 0.9, 0.8)
#define TINT_COOL               float3(0.8, 0.9, 1.0)

#define TINT_COLOR              TINT_AMBER

float3 tint(float3 color)
{
	color.rgb *= TINT_COLOR;
	// No saturate: tint is a pure per-channel multiply, so >1 energy from
	// bloom stays >1 on the channels the phosphor keeps, and is zeroed on
	// the channels it filters out. Tonemap will compress as needed.
	return color;
}
#endif

#if ENABLE_BLACKLEVEL
// Raise each channel to at least BLACKLEVEL_FLOOR so the "black" of the
// tube glows with the phosphor's ambient hue instead of being pitch
// dark. The floor depends on whether the TINT stage is enabled:
//   * if TINT is OFF -> a neutral dim grey, just enough lift to read
//                       as "tube glow" rather than black void
//   * if TINT is ON  -> a small fraction of the chosen tint colour,
//                       so the dim glow matches the phosphor hue
// Override BLACKLEVEL_FLOOR yourself if you want a custom shadow tone.
#if ENABLE_TINT
#define BLACKLEVEL_FLOOR        (TINT_COLOR / 40)
#else
#define BLACKLEVEL_FLOOR        float3(0.02, 0.02, 0.02)
#endif

// Equivalent to the old  `saturate(c - F) + F`  formulation for c in
// [0,1], but written as a per-channel max so values >1 coming in from
// bloom/brightness are preserved untouched (only the legal range gains
// a floor). The final tonemap is the single global clamp point.
float3 blacklevel(float3 color)
{
	color.rgb = max(color.rgb, BLACKLEVEL_FLOOR);
	return color;
}
#endif

#if ENABLE_REFRESHLINE
// Settings - RefreshLine
// A moving artefact that sweeps top-to-bottom, emulating the visual cue
// left by a CRT's scanning electron beam when seen through a camera or
// an out-of-sync eye. Real CRTs don't actually show a persistent refresh
// line in normal viewing – the beam is too fast – but the following
// composite is what retro shader communities have settled on as "the CRT
// refresh look":
//
//   1. BRIGHT LINE  – a thin, over-bright band at the row the beam is
//                     currently lighting up. Modelled as a 1D Gaussian
//                     around the sweep head so its edges feather softly
//                     into the rows above/below.
//   2. DARK TRAIL   – a gentle shadow just ABOVE the bright line, in the
//                     rows the beam has JUST scanned. Reads as the
//                     phosphor's momentary dip before it settles back to
//                     its steady glow – i.e. a short trail behind the
//                     moving beam.
//
// Spatial layout along the sweep direction (top → bottom):
//
//       ...normal rows above trail...
//       ░░░░░░░░░░   <- top of trail (faintly dark)
//       ▓▓▓▓▓▓▓▓▓▓   <- trail deepens toward the beam
//       ██████████   <- BRIGHT LINE (the beam is HERE)
//       ...normal rows below, yet to be scanned...
//
// Timing: the sweep head moves linearly from y=0 to y=1 over SWEEP_TIME
// seconds, then rests off-screen for IDLE_TIME seconds before the next
// sweep. The shader-local `Time` starts at 0 when the shader is enabled,
// and we deliberately offset the phase so the very first frame already
// shows an on-screen sweep head at y=0 – there's no long pre-roll wait
// before the user sees anything happen.
//
//   REFRESHLINE_SWEEP_TIME       seconds to traverse the screen once.
//   REFRESHLINE_IDLE_TIME        seconds of calm between sweeps. 0 =
//                                continuous back-to-back sweeps.
//   REFRESHLINE_DARK_WIDTH       fraction of screen height occupied by
//                                the dark trail behind the beam.
//   REFRESHLINE_BRIGHT_WIDTH     fraction of screen height for the bright
//                                line's full-width-at-half-max. Keep
//                                small (0.003..0.01) for a crisp ridge.
//                                0 disables the bright line.
//   REFRESHLINE_BRIGHT_STRENGTH  peak additive brightness of the line in
//                                linear RGB. Values >1 are fine: tonemap
//                                will roll them into a saturated streak.
//                                Typical 0.8..2.0.
#define REFRESHLINE_SWEEP_TIME      10.0
#define REFRESHLINE_IDLE_TIME       1.0
#define REFRESHLINE_DARK_WIDTH      0.05
#define REFRESHLINE_DARK_STRENGTH   0.5
#define REFRESHLINE_BRIGHT_WIDTH    0.001
// Peak additive brightness of the beam line, in linear RGB. Added on top
// of the already-exposed colour, before tonemap. Calibration:
//   0.0  – invisible (effect off)
//   0.1  – a faint, clearly subtler-than-text glow
//   0.3  – a crisp visible streak (default)
//   0.6  – assertive, slightly blown-out ridge
//   1.0+ – tonemap clips into a saturated white hot-streak
// NOTE: the Gaussian peak is 1.0, so this value IS the peak additive
// amount you'll see on the brightest row. Start small.
#define REFRESHLINE_BRIGHT_STRENGTH 0.1

// Margin (in curve-space uv units) by which the sweep head enters from
// above the visible glass and exits below it. The curve transform pushes
// the glass corners to roughly ±0.05 outside [0,1], so a margin slightly
// larger than that guarantees:
//   * the beam is already fully faded in when it crosses the top edge,
//   * the beam reaches the actual bottom edge of the glass before the
//     idle period parks it off-screen,
//   * no hard cut at either end of the sweep (the Gaussian tail does
//     the fade-in/fade-out naturally).
#define REFRESHLINE_SWEEP_MARGIN    0.08

// The `uv` parameter is expected to be in CURVE SPACE – i.e. after
// transformCurve() but before bezel / padding remaps – so both the bright
// line and its dark trail naturally arc along the curved glass surface
// instead of cutting a dead-straight horizontal across the text area.
// In the flat centre that still looks horizontal; out near the edges it
// bows into the characteristic U.
float3 refreshLines(float3 color, float2 uv)
{
  // --- Phase computation ---
  // phase in [0, SWEEP_TIME + IDLE_TIME): seconds elapsed within the
  // current cycle. We use fmod on the shader-local Time. No lead-in
  // offset is applied, so the first cycle starts with the beam already
  // on (or just above) the screen exactly when the shader turns on.
  const float period = REFRESHLINE_SWEEP_TIME + REFRESHLINE_IDLE_TIME;
  float phase = fmod(Time, period);

  // sweep ∈ [-MARGIN, 1 + MARGIN] while the beam is on-screen; pinned
  // far off-screen during the idle period so neither the bright line
  // nor the dark trail touch any visible pixel.
  //
  // Why the margin? `uv` here is in CURVE SPACE, which pushes the glass
  // corners to roughly ±0.05 outside [0,1]. If sweep stopped at 1.0 the
  // beam would disappear while ~5% of the visible glass is still un-
  // scanned – i.e. the line would "end" noticeably above the bottom of
  // the screen. Extending sweep to 1 + MARGIN ensures the beam actually
  // reaches the physical bottom of the glass. Entering from -MARGIN on
  // the top side gives a symmetric Gaussian fade-in.
  float sweep;
  if (phase < REFRESHLINE_SWEEP_TIME) {
    float t = phase / REFRESHLINE_SWEEP_TIME;          // 0 → 1 over SWEEP_TIME
    sweep = -REFRESHLINE_SWEEP_MARGIN
          + t * (1.0 + 2.0 * REFRESHLINE_SWEEP_MARGIN);
  } else {
    // Park the head far off-screen (below the bottom) so the Gaussian's
    // tail cannot reach any visible pixel during the idle gap.
    sweep = 1.0 + 10.0;
  }

  // --- 1. Dark trail ABOVE the bright line ---
  // A pixel is in the trail when it is just above the sweep head, i.e.
  // `sweep - uv.y` is in (0, DARK_WIDTH]. Darkening grows linearly with
  // proximity to the head: deepest right behind the beam, fading to 0
  // at the top of the trail.
  float behindBeam = sweep - uv.y;     // >0 => already scanned
  if (behindBeam > 0.0 && behindBeam < REFRESHLINE_DARK_WIDTH) {
    // Normalised closeness to the beam: 1 right behind it, 0 at the
    // trail's top edge. Multiplying by DARK_WIDTH*2 keeps the previous
    // "depth of the shadow" scale so the DARK_WIDTH knob also controls
    // how dark the trail gets (wider trail <=> slightly darker peak).
    float depth = (REFRESHLINE_DARK_WIDTH - behindBeam);
    color.rgb -= depth * REFRESHLINE_DARK_STRENGTH;
  }

  // --- 2. Bright line AT the sweep head ---
  // 1D Gaussian so the line feathers into the neighbouring rows instead
  // of showing hard cuts, even if BRIGHT_WIDTH is made large. Sigma is
  // set so that BRIGHT_WIDTH corresponds roughly to the visible FWHM
  // (FWHM ≈ 2.355 · sigma).
  float sigma = REFRESHLINE_BRIGHT_WIDTH * (1.0 / 2.355);
  float d     = uv.y - sweep;          // signed distance to beam
  // Early-out: past ~4σ the Gaussian is <0.0004 and visually zero. This
  // keeps the effect essentially free for all pixels far from the beam.
  if (abs(d) < 4.0 * sigma) {
    float gaussian = exp(-(d * d) / (2.0 * sigma * sigma + 1e-8));
    color.rgb += REFRESHLINE_BRIGHT_STRENGTH * gaussian;
  }

  // No saturate: the subtractive trail may push values negative and the
  // additive bright line may push them past 1. Both are handed to the
  // final tonemap, which folds everything back into the legal display
  // range and gives the bright line its clipped-white "hot streak" feel.
  return color;
}
#endif

#if ENABLE_CRT_MASK
// A unified model of the two physical "grids" that sit on the inside of
// a real CRT's glass faceplate, producing the classic "bright rice-grain
// pixel framed by dark hairlines on all four sides" look:
//
//   * HORIZONTAL dark hairlines   = scanlines (gap between electron-beam
//                                    rows of phosphor)
//   * VERTICAL   dark hairlines   = shadow mask / aperture grille columns
//                                    (gap between phosphor stripes of a
//                                    single colour)
//
// In a close-up photo of a CRT you can count them: both families are
// evenly spaced, both are continuous (each line runs across the whole
// glass), and their intersection leaves the characteristic "bright
// grain surrounded by a black box" tile.
//
// We model the whole thing as a single cheap per-pixel function:
//
//   1. Work in CURVE-SPACE uv (the output of transformCurve) so the
//      hairlines bow along the glass curvature, just like a printed
//      phosphor pattern on a physically curved faceplate.
//   2. Turn "N physical pixels per grid line" into a curve-space
//      period by dividing by Resolution.x / Resolution.y. This gives
//      a pixel-density-stable mask: fatter "grains" at low DPI, finer
//      grid at high DPI, both with the same *proportion* of bright to
//      dark.
//   3. For each axis compute the distance-to-nearest grid line, AA it
//      with smoothstep, and combine the two axes with max() so a
//      pixel is dark if it's close to EITHER a horizontal OR a
//      vertical line (i.e. the dark region is the UNION of the two
//      line families, not their intersection).
//
// Settings – every knob does exactly one thing:
//
//   MASK_ROW_PITCH    Distance between horizontal dark hairlines, in
//                     physical PIXELS. Controls how tall each bright
//                     grain is. Typical: 2..5 pixels.
//   MASK_COL_PITCH    Distance between vertical   dark hairlines, in
//                     physical PIXELS. Controls how wide each bright
//                     grain is. Typical: 2..4 pixels. If you want the
//                     famous Trinitron look (vertical stripes, no
//                     horizontal subdivision within a row) set this
//                     to the same value as MASK_ROW_PITCH.
//   MASK_LINE_WIDTH   Thickness of every dark hairline, in physical
//                     PIXELS. 0 = no mask, 1 = classic hairline,
//                     2..3 = thick grid, clearly visible at distance.
//   MASK_DARKNESS     How dark the hairlines are. 0 = invisible,
//                     0.5 = subtle grid, 0.8 = default (obvious),
//                     1.0 = hairlines are pure black.
#define MASK_ROW_PITCH          4.0
#define MASK_COL_PITCH          4.0
#define MASK_LINE_WIDTH         2.5
#define MASK_DARKNESS           0.5

// Distance-to-grid mask. Returns a multiplier in [1 - MASK_DARKNESS, 1]:
//   1.0                    -> bright centre of a grain
//   1 - MASK_DARKNESS      -> right on a hairline
// `uv` is curve-space uv so the grid follows the glass bulge.
float crtMask(float2 uv)
{
  // Convert the pixel-count pitches into curve-space uv distances.
  // Guarded against degenerate resolutions.
  float2 res    = max(Resolution, float2(1.0, 1.0));
  float  periodY = MASK_ROW_PITCH / res.y;   // uv height per horizontal cycle
  float  periodX = MASK_COL_PITCH / res.x;   // uv width  per vertical   cycle

  // Phase inside one horizontal / vertical cycle, in [0,1).
  float fy = frac(uv.y / max(periodY, 1e-6));
  float fx = frac(uv.x / max(periodX, 1e-6));

  // Distance (in cycle units, [0, 0.5]) to the nearest line of each
  // family. Lines sit at phase 0, so min(f, 1-f) gives the wrap-around
  // distance to the closest one.
  float dy = min(fy, 1.0 - fy);
  float dx = min(fx, 1.0 - fx);

  // Half-width of a hairline, expressed as a fraction of its own cycle.
  // A line of thickness W pixels covers W / PITCH of the cycle, so its
  // half-width is W / PITCH / 2.
  float halfWy = MASK_LINE_WIDTH / max(MASK_ROW_PITCH, 1e-5) * 0.5;
  float halfWx = MASK_LINE_WIDTH / max(MASK_COL_PITCH, 1e-5) * 0.5;

  // Soft anti-aliased indicator: 1 when right on the line, 0 outside.
  float onRow = 1.0 - smoothstep(0.0, halfWy, dy);
  float onCol = 1.0 - smoothstep(0.0, halfWx, dx);

  // Union of the two line families – a pixel is "dark" if it is on
  // EITHER a horizontal or a vertical hairline. At the crossings the
  // max just caps at 1, which is what we want (a crossing is not extra
  // dark, it's the same black as a single line).
  // NOTE: don't call this `line` – that's a reserved HLSL primitive
  // keyword (geometry-shader `line` / `lineadj` input topology).
  float onLine = max(onRow, onCol);

  return 1.0 - onLine * MASK_DARKNESS;
}
#endif

#if ENABLE_CHROMA
// Lens-style radial chromatic aberration plus a constant per-channel
// convergence offset. One sample per channel; the three samples replace
// the usual single `shaderTexture.Sample(...)` at the top of the post-fx
// chain. Works in the text-sampling uv space (AFTER curve / bezel /
// padding remaps) because that's the space in which `uv` is measured
// when we hand it to the sampler.
//
// Radial part: offset grows like r^2 where r is the distance from the
// centre of the glass. Centre stays crisp, edges smear – matches both
// the lens aberration a camera adds when filming a CRT and the faceplate
// dispersion the glass itself contributes.
//
// Offset model (radial part):
//   1. Compute normalised radial distance n = |uv - 0.5| / 0.5
//      so n = 0 at the centre and n = sqrt(2) ≈ 1.414 at the corner.
//   2. Subtract a small dead-zone radius and re-normalise so the centre
//      keeps perfectly sharp text:
//         m = max(n - CHROMA_CENTER_DEAD, 0) / (1 - CHROMA_CENTER_DEAD)
//   3. Reshape with a configurable exponent so the smearing kicks in
//      late and grows hard at the edge:
//         k = pow(saturate(m), CHROMA_FALLOFF)
//   4. Multiply by the unit direction and the peak pixel offset:
//         offset = (dir / |dir|) * k * CHROMA_RADIAL * texel
//
// Net effect: with default CHROMA_FALLOFF = 4 and CHROMA_RADIAL = 8 px
// the centre 60–70% of the screen has effectively zero offset, then the
// outer rim accelerates to the full ±8 px split. This is what gives a
// sharp middle and obvious coloured fringes at the edges.
//
//   CHROMA_RADIAL : peak radial offset, in PIXELS, reached at the
//                   screen corner. Larger = more visible coloured
//                   fringes on edge text. Calibration:
//                      1.0  -> almost invisible
//                      2.0  -> very subtle
//                      8.0  -> clearly visible amber/blue fringes near corners
//                     16.0  -> aggressive, "VHS through a CRT" look
//                     32.0  -> over-the-top stylised
//   CHROMA_FALLOFF : exponent on the normalised radial distance.
//                    Controls WHERE the smearing kicks in:
//                      1.0 -> linear (offset starts at the centre and
//                             grows steadily – soft halo everywhere)
//                      2.0 -> quadratic (mild centre, moderate corners)
//                      4.0 -> centre 60% stays crisp, outer 40% smears hard
//                      8.0 -> only the very corners smear
//   CHROMA_CENTER_DEAD : radius (in [0,1] of half-screen) of a fully-
//                    sharp zone around the centre. Inside this radius
//                    offsets are forced to 0, so cursor/typing area
//                    stays pixel-perfect even with high RADIAL.
//   CHROMA_CONV_R/G/B : constant per-channel pixel offsets. G=(0,0)
//                    is the reference; R and B fringe symmetrically.
#define CHROMA_RADIAL           2.0
#define CHROMA_FALLOFF          1.0
#define CHROMA_CENTER_DEAD      0.2
#define CHROMA_CONV_R           float2( 0.4,  0.2)
#define CHROMA_CONV_G           float2( 0.0,  0.0)
#define CHROMA_CONV_B           float2(-0.4, -0.2)

float3 chromaSample(float2 uv)
{
  float2 texel = 1.0 / Resolution;
  float2 dir   = uv - 0.5;
  float  r     = length(dir);

  // Normalised radial distance, scaled so n ≈ 1.0 at edge midpoints and
  // ≈ 1.414 at the corners. (We keep the value uncapped so corners DO
  // reach a stronger offset than edge midpoints – which matches lens
  // physics: the corner is the worst place for chromatic aberration.)
  float n = r * 2.0;

  // Subtract dead-zone and renormalise.
  float m = max(n - CHROMA_CENTER_DEAD, 0.0)
          / max(1.0 - CHROMA_CENTER_DEAD, 1e-5);

  // Power-law shaping. Note: we do NOT saturate before pow – we WANT
  // corners (m > 1) to overshoot a little, which makes the very tips
  // smear extra hard. If you'd rather cap exactly at CHROMA_RADIAL,
  // wrap m in saturate() below.
  float k = pow(max(m, 0.0), CHROMA_FALLOFF);

  // Unit radial direction (centre is exactly 0,0 – guard div-by-zero).
  float2 udir   = (r > 1e-5) ? dir / r : float2(0.0, 0.0);
  float2 radial = udir * (k * CHROMA_RADIAL) * texel;

  float2 uvR = uv + radial + CHROMA_CONV_R * texel;
  float2 uvG = uv          + CHROMA_CONV_G * texel;
  float2 uvB = uv - radial + CHROMA_CONV_B * texel;

  float r_ = shaderTexture.Sample(samplerState, uvR).r;
  float g_ = shaderTexture.Sample(samplerState, uvG).g;
  float b_ = shaderTexture.Sample(samplerState, uvB).b;
  return float3(r_, g_, b_);
}
#endif

#if ENABLE_TINT
// (TINT block was relocated above ENABLE_BLACKLEVEL so blacklevel's
// default floor can derive from TINT_COLOR. The stage still runs at its
// original position in the post-fx chain – see main().)
#endif

#if ENABLE_GRAIN
// Small additive noise to mimic the speckle of a real CRT / camera-on-
// CRT. Currently uses Time so it animates frame-to-frame.
//   GRAIN_INTENSITY  amplitude of the additive noise (0..0.2 typical).
#define GRAIN_INTENSITY         0.05

// Grain Lookup Table
#define a0  0.151015505647689
#define a1 -0.5303572634357367
#define a2  1.365020122861334
#define b0  0.132089632343748
#define b1 -0.7607324991323768

float permute(float x)
{
  x *= (34 * x + 1);
  return 289 * frac(x * 1 / 289.0);
}

float rand(inout float state)
{
  state = permute(state);
  return frac(state / 41.0);
}

float3 grain(float3 color, float2 uv)
{
  float3 m = float3(uv, Time % 5 / 5) + 1.0;
  float state = permute(permute(m.x) + m.y) + m.z;
  
  float p = 0.95 * rand(state) + 0.025;
  float q = p - 0.5;
  float r2 = q * q;
  
  float grain = q * (a2 + (a1 * r2 + a0) / (r2 * r2 + b1 * r2 + b0));
  color.rgb += GRAIN_INTENSITY * grain;

  // No saturate: grain's small additive noise can legitimately nudge a
  // bright pixel above 1. The final tonemap gently rolls it back.
  return color;
}
#endif

#if ENABLE_VIGNETTE
// Settings - Vignette
// The vignette is driven by an ELLIPTIC distance from the screen centre.
// Equal-darkness contours are concentric ellipses centred on the screen,
// which means the boundary between "bright middle" and "dark corner" is
// an arc that, seen from the screen centre, bulges OUTWARD (convex) –
// equivalently, seen from a corner, the arc curves AWAY from that corner.
//
// The bright region in the middle is itself an ellipse (almost filling
// the screen), and each of the four corners is a small triangle whose
// hypotenuse is an elliptic arc bowed AWAY from the corner, i.e. the
// arc's "belly" points toward the centre and its "back" points at the
// corner.
//
// We use the normalised elliptic distance
//    e = (2 * (uv - 0.5))^2 summed  =  (x/0.5)^2 + (y/0.5)^2
// so that:
//   - screen centre          -> e = 0
//   - edge midpoints (±0.5,0),(0,±0.5) -> e = 1
//   - four corners (±0.5,±0.5)         -> e = 2
// Picking VIGNETTE_START >= 1 keeps all edge midpoints fully bright and
// only the corner regions (where e > 1) darken.
//
//   VIGNETTE_START     elliptic-distance at which darkening begins. 1.0
//                      means "starts right at the edge midpoints"; raise
//                      it (e.g. 1.3) to keep more of the screen bright.
//                      Must satisfy START <= END and END <= 2.0.
//   VIGNETTE_END       elliptic-distance at which full darkness is
//                      reached. Corners are at e = 2.0; values just
//                      below 2.0 leave a tiny bright tip at the corner,
//                      2.0 makes the exact corner fully dark.
//   VIGNETTE_INTENSITY 0 = no darkening, 1 = corners go fully black.
//   VIGNETTE_CURVE     shapes the non-linear falloff along the gradient.
//                      The normalised progression  t = (e-START)/(END-START)
//                      is raised to this power before being used:
//                        1.0 -> plain smoothstep (baseline)
//                        >1  -> slow start, sudden plunge near the corner
//                               (most of the gradient stays nearly bright,
//                                darkness is concentrated at the corner)
//                        <1  -> fast start, gentle tail (darkens quickly
//                               away from the ellipse and then holds).
//                      Typical useful range: 0.4 .. 4.0.
#define VIGNETTE_START          0.1
#define VIGNETTE_END            1.6
#define VIGNETTE_INTENSITY      0.1
#define VIGNETTE_CURVE          8

#if ENABLE_HALATION_RING
// Warm rim light painted just inside the vignette's darkening band.
// Models the soft light scattered back from the tube wall / bezel
// trim into the viewer's side of the glass – the classic CRT look
// that sits between the pure blackening of a modern LCD vignette and
// the red-orange haze of an old tube. The ring rides on the
// vignette's own smoothstep ramp so the two effects stay spatially
// registered. Application happens INSIDE vignette() below.
//   HALATION_COLOR     tint of the rim light (linear RGB). Warm amber
//                      reads "CRT"; bluish white reads "monitor".
//   HALATION_STRENGTH  peak additive intensity at the ring's centre.
#define HALATION_COLOR          float3(0.9, 0.45, 0.20)
#define HALATION_STRENGTH       0.02
#endif

// Returns the vignette'd colour (rgb) AND an updated alpha (a). Alpha is
// driven toward 1 by the same "vignette strength" that darkens the rgb –
// so pixels that the vignette leaves untouched keep their original alpha,
// while the darkened corners become fully opaque. This prevents the
// window compositor from blending the dark vignette with whatever is
// behind the terminal (which would otherwise wash the corners out).
float4 vignette(float4 color, float2 uv)
{
  // Centre-relative coords in [-0.5, 0.5]^2.
  float2 p = uv - 0.5;

  // Normalised elliptic distance squared:
  //   edge midpoints -> 1,  corners -> 2,  centre -> 0.
  float e = dot(p, p) * 4.0;

  // Darken pixels whose elliptic distance exceeds START, with a smooth
  // ramp to full darkness at END. Because equi-e contours are ELLIPSES
  // centred on the screen, the darkening boundary curves OUTWARD as seen
  // from the centre – i.e. the arcs cut out of each corner bow AWAY from
  // the corner (their bellies face the centre).
  // Normalised progression through the transition band, in [0,1]. Linear
  // in e – this is where smoothstep's built-in cubic lives.
  float t = smoothstep(VIGNETTE_START, VIGNETTE_END, e);

  // Apply a non-linear reshape on top of smoothstep so the falloff isn't
  // visually uniform. Raising to a power > 1 keeps t small for longer and
  // then slams it toward 1 near the corner; < 1 does the opposite. We
  // clamp to [0,1] first for safety (pow() on negatives would NaN).
  t = pow(saturate(t), VIGNETTE_CURVE);

  // `strength` in [0,1] is the amount this pixel is affected by the
  // vignette – 0 in the bright elliptic interior, 1 at a fully blackened
  // corner.
  float strength = t * VIGNETTE_INTENSITY;
  float factor   = 1.0 - strength;

  color.rgb *= factor;

  #if ENABLE_HALATION_RING
  // Warm rim light riding on the vignette's own gradient. `t` peaks at
  // different points across the screen; `t*(1-t)` is a bell with its
  // maximum at t=0.5 – i.e. right in the middle of the vignette's ramp,
  // which is where the tube-wall halation looks most natural (hottest
  // just inside the darkened band, fading toward the crisp centre AND
  // toward the fully black corner). The ×4 renormalises the bell so its
  // peak value is 1.0.
  float ring = t * (1.0 - t) * 4.0;
  color.rgb += HALATION_COLOR * HALATION_STRENGTH * ring;
  #endif

  // Push alpha toward 1 in step with how strongly the pixel is vignetted.
  color.a = lerp(color.a, 1.0, strength);

  // No saturate on rgb: vignette is a pure multiplicative darkening with
  // factor in [0,1], so it cannot produce out-of-range values on its own,
  // but we must preserve any >1 energy the upstream stages deposited –
  // the final tonemap is the one place that maps everything to [0,1].
  // Alpha stays in [0,1] by construction (lerp of two [0,1] values).
  return color;
}
#endif

#if ENABLE_BRIGHTNESS
// Settings - Brightness (electron-gun drive)
// Sits at the VERY FRONT of the post-processing chain, right after the
// terminal texture is sampled. Semantically this is the CRT's front-panel
// "Brightness/Contrast" knob: it controls how hard the electron gun is
// driven, and every subsequent optical / electronic effect (bloom halation,
// scanline modulation, tint filtering, vignette, grain) then acts on that
// driven signal. Crank it up and bloom naturally flares more, scanlines
// carve deeper into a brighter base, and the final tonemap has more head-
// room to compress – exactly how a real tube responds to turning it up.
//
// This stage is intentionally LINEAR and UNCLAMPED. It can legitimately
// push values above 1.0; downstream stages preserve that over-bright
// energy (none of them saturate anymore), and the final tonemap() is the
// sole point where everything is mapped back into [0,1]. Soft highlight
// roll-off lives there, not here.
//
// Two knobs:
//   EXPOSURE : pure linear gain (1.0 = no change, >1 brighter, <1 darker).
//              Predictable, acts like a camera EV / gun drive.
//   LIFT     : small additive bias. Raises near-blacks without changing
//              highlights much (they're already large). Useful when the
//              combined BLACKLEVEL floor and scanline darkening make the
//              image feel crushed. 0.0 = off.
//
// Typical EXPOSURE range: 1.0 .. 1.8. Past that you're in "overdrive"
// territory and you'll see the tonemap desaturate highlights (which is
// physically correct, but can make white text look creamy).
#define BRIGHTNESS_EXPOSURE     1.0
#define BRIGHTNESS_LIFT         0.02

float3 brightness(float3 color)
{
  // 1. Linear exposure gain – the gun drive.
  color *= BRIGHTNESS_EXPOSURE;

  // 2. Black-level lift – a small additive bias to pull shadows up.
  color += BRIGHTNESS_LIFT;

  // NO saturate and NO roll-off here. The value is allowed to exceed 1.0
  // and will be handled by tonemap() at the end of the chain.
  return color;
}
#endif

#if ENABLE_TONEMAP
// Settings - Tonemap (display-end compression)
// The single, final mapping from the unbounded linear-ish working space
// used throughout the post-processing chain back into the [0,1] display
// range. Every earlier stage is allowed to produce values >1 (and does,
// once BRIGHTNESS_EXPOSURE > 1 pushes bright pixels through bloom + the
// additive refresh line etc.). This function is where all of that over-
// bright energy is folded back in a visually pleasing way.
//
// HUE-PRESERVING REINHARD. We compress the colour's NORM (= max RGB
// channel), not each channel independently. Per-channel Reinhard
// asymptotes every channel to the same upper bound, so a saturated
// `(0, 5, 5)` cyan with EXPOSURE=2 gets pushed to `(0, ~0.83, ~0.83)`
// and then on to `(0, ~1, ~1)` – which is fine – but a still brighter
// `(0, 10, 10)` keeps creeping closer to white as both channels chase
// the asymptote, instead of staying cyan. The user-visible symptom is
// "I cranked exposure and my colours desaturated to white".
//
// Norm-based tone mapping fixes this:
//   m         = max(R, G, B)         the channel that would clip first
//   m'        = reinhard(m)          how bright the pixel "should" end up
//   colorOut  = colorIn * (m' / m)   rescale all channels by the same gain
//
// All channels share one scaling factor, so chromaticity (R:G:B) is
// untouched. Saturated colours stay saturated; doubling exposure
// doubles brightness until the knee, then approaches a stable
// peak-luminance ceiling instead of desaturating toward white.
//
//   TONEMAP_ROLLOFF  strength of the highlight knee. 0 = hard clip
//                    (max-channel saturate, sharp), 0.25 = a gentle
//                    film-ish shoulder (default), 1.0 = very obvious
//                    compression where the brightest things plateau
//                    well below white.
#define TONEMAP_ROLLOFF         0.25

float3 tonemap(float3 color)
{
  // Guard against negative values arriving from any additive stage
  // with a negative contribution (e.g. a refresh-line tint computed
  // below 0). Below the formula is monotonic on [0, ∞) but we want
  // clean behaviour on the whole input range.
  color = max(color, 0.0);

  // m = the channel that would clip first. Adding 1e-5 guards both
  // the divide and the case where every channel is exactly 0.
  float m = max(max(color.r, color.g), color.b);
  float mPrime = m * (1.0 + TONEMAP_ROLLOFF) / (1.0 + m * TONEMAP_ROLLOFF);

  // Single shared gain – preserves R:G:B ratios = preserves hue and
  // saturation. saturate() at the end is a contract clamp (the formula
  // already produces m' ∈ [0, 1+1/k] but mPrime/m can introduce ~ULP
  // overshoot for huge inputs; saturate makes the framebuffer happy).
  return saturate(color * (mPrime / max(m, 1e-5)));
}
#endif

float4 main(PSInput pin) : SV_TARGET {
  // Use pos and uv in the shader the same as we might use
  // Time, Scale, Resolution, and Background. Unlike those,
  // they are local variables in this implementation and should
  // be passed to any functions using them.
  
  float4 pos = pin.pos;
  float2 uv = pin.uv;
  
  #if SHADERed
  // Must be inlined to the shader or it breaks single-step debugging
  // Patches the pin pos and uv
  PSInput patchedPin = patchCoordinates(pin);
  pos = patchedPin.pos;
  uv = patchedPin.uv;

  // Patches in the UV Debug output
  DebugOut debugOut = debug(pos, uv);
  if (debugOut.show) { return debugOut.color; }
  #endif

//-- Shader goes here --//

  #if ENABLE_CURVE
  uv = transformCurve(uv);
  #endif

  // Curve-space uv – snapshot of the viewport coordinate AFTER the CRT
  // curvature has been applied but BEFORE the bezel and SCREEN_PADDING
  // remaps squeeze it into the text sampling range. Effects that model
  // something happening on the GLASS SURFACE (rather than inside the
  // terminal content) should drive their spatial pattern from this
  // coordinate so they inherit the curvature – e.g. the refresh-line
  // sweep, whose bright band is the electron beam's current scanning row
  // and therefore bows into a U shape as it crosses the curved glass.
  //
  // Note: outside the glass (bezel region) this uv goes outside [0,1];
  // that's fine because effects using it are called after the bezel
  // early-out, so those out-of-range values are never evaluated.
  float2 curveuv = uv;

  #if ENABLE_BEZEL || ENABLE_GLASS
  // After curve, the viewport's uv range is roughly [-C, 1+C] on each
  // axis where C = BEZEL_CURVE_COMP is the amount the CRT curvature
  // bulges corners outside [0,1]. The bezel rescale below produces:
  //   glass  = uv ∈ [0, 1]
  //   bezel  = an EQUAL-THICKNESS plastic strip on every side, of
  //            BEZEL_OUTER_PX pixels regardless of viewport aspect.
  //
  // Per-axis scaling: BEZEL_OUTER_PX is converted to uv on each axis
  // (px / Resolution.x for X, px / Resolution.y for Y). On a 16:9
  // viewport the X uv strip is THINNER than the Y strip in uv terms,
  // but post-rescale both correspond to the same number of pixels,
  // which is what the user actually sees. (The earlier
  // BEZEL_OUTER_WIDTH used isotropic uv units and so produced thicker
  // L/R bezels than T/B on widescreen windows.)
  //
  // Curve-bulge compensation C is uniform: the barrel distortion
  // pushes both axes outside [0,1] by roughly the same uv amount, so
  // both X and Y rescales subtract the same C.
  //
  // This rescale runs whenever EITHER side is enabled, because the
  // GLASS effects (vignette/dome/haze) are also driven from the SDF
  // that this rescale establishes.
  {
    float2 res = max(Resolution, float2(1.0, 1.0));
    float  C   = BEZEL_CURVE_COMP;

    // Plastic-strip thickness in uv units, per axis. Each axis converts
    // the same pixel count BEZEL_OUTER_PX to its own uv ratio, which
    // is what gives equal-thickness plastic on every side regardless
    // of the viewport's aspect.
    float2 bezelUV = float2(BEZEL_OUTER_PX, BEZEL_OUTER_PX) / res;

    // Two-step remap, both pieces APPLIED PER AXIS so the glass winds
    // up centred and pixel-equal on all four sides:
    //
    //   step 1 (curve undo):  uv = (uv + C) / (1 + 2C)
    //     post-curve viewport range [-C, 1+C] → [0, 1]. C is in uv,
    //     not pixels, because barrel distortion is a proportional
    //     transform – it pushes both axes outward by the same uv
    //     amount, not the same pixel amount.
    //
    //   step 2 (add bezel):  uv = uv * scale + (1 - scale) * 0.5
    //     scale = 1 + 2 * bezelUV (per axis). Maps [0,1] to
    //     [-bezelUV, 1+bezelUV] so each side gets exactly bezelUV uv
    //     worth of plastic, i.e. BEZEL_OUTER_PX pixels.
    //
    // Earlier versions tried to clamp / share C across axes when
    // BEZEL_OUTER_PX was smaller than the curve bulge on the wide
    // axis. That was wrong: it shifted the picture toward the upper
    // left whenever the bezel couldn't absorb the full bulge. The
    // correct behaviour is to ALWAYS undo the curve bulge first, and
    // then ALWAYS add the requested per-axis bezel. If the bezel is
    // narrower than the bulge that's a parameter choice, not a
    // geometry conflict.
    float2 scale = 1.0 + 2.0 * bezelUV;

    uv = (uv + C) / (1.0 + 2.0 * C);          // step 1, isotropic in uv
    uv = uv * scale + (1.0 - scale) * 0.5;    // step 2, per-axis bezel
  }

  // Snapshot the bezel-space coordinate. `coords` ∈ [0,1] inside the
  // glass aperture, anywhere outside is plastic. Reused at the bottom
  // of main() to compute the bezel + glass composition.
  float2 frameCoords = uv;

  // Plastic early-out. For pixels CLEARLY outside the glass (more than
  // a few pixels from the rim), there's no point running the full
  // post-fx chain – the rim mask will be zero there. Run just the
  // bezel shading and the monitor tonemap, then return.
  //
  // The "still need post-fx" band is BEZEL_SEAM_PX in viewport-uv
  // units plus a safety margin: anything inside that band can still
  // see a non-zero inScreen on the rounded corners.
  {
    float2 res = max(Resolution, float2(1.0, 1.0));
    #if ENABLE_BEZEL
    float  bandPx = BEZEL_SEAM_PX + 2.0;
    #else
    // No plastic to draw, but we still keep a small AA band around the
    // glass rim so the inScreen smoothstep doesn't get cropped.
    float  bandPx = GLASS_EDGE_SOFT_PX + 2.0;
    #endif
    float  bandUV = bandPx / min(res.x, res.y);
    if (uv.x < -bandUV || uv.y < -bandUV ||
        uv.x >  1.0 + bandUV || uv.y >  1.0 + bandUV) {
      // Pure plastic (or pure black if BEZEL is disabled).
      float3 plastic = float3(0.0, 0.0, 0.0);
      #if ENABLE_BEZEL
      float distPx   = glassSdfPixels(frameCoords);
      float inScreen = glassInScreen(distPx);  // ≈ 0 in this region
      plastic = bezelShade(frameCoords, distPx, inScreen);
      #endif
      #if ENABLE_TONEMAP
      plastic = tonemap(plastic);
      #endif
      return float4(plastic, 1.0);
    }
  }
  #else
  // Fallback when ENABLE_BEZEL is 0 – classic hard monitor silhouette.
  #if ENABLE_CURVE
  if(uv.x <  -0.025 || uv.y <  -0.025) return float4(0.00, 0.00, 0.00, 1.0);
  if(uv.x >   1.025 || uv.y >   1.025) return float4(0.00, 0.00, 0.00, 1.0);
  if(uv.x <  -0.015 || uv.y <  -0.015) return float4(0.03, 0.03, 0.03, 1.0);
  if(uv.x >   1.015 || uv.y >   1.015) return float4(0.03, 0.03, 0.03, 1.0);
  if(uv.x <  -0.001 || uv.y <  -0.001) return float4(0.00, 0.00, 0.00, 1.0);
  if(uv.x >   1.001 || uv.y >   1.001) return float4(0.00, 0.00, 0.00, 1.0);
  #endif
  #endif
  
  // Glass-space uv – in [0,1] across the CRT glass surface, BEFORE the
  // SCREEN_PADDING remap below rescales `uv` for text sampling. Used by
  // effects (like vignette) that want to darken the physical glass edges
  // rather than the terminal text frame.
  float2 glassuv = uv;

  // Compute the terminal-text sampling uv so the text is inset by
  // SCREEN_PADDING on every side. Inside the padding strip we force the
  // sampled colour to be the terminal background – but we DO NOT return
  // early, so all CRT post-fx (grain, scanlines, bloom...) still run on
  // the strip. Visually: the glass is the full region (with its usual
  // CRT texture), the text just sits in the middle of it with a blank
  // border around it.
  //
  // SCREEN_PADDING = 0 turns this into an identity transform.
  float  inPadding = 0.0;
  {
    float2 pad = abs(uv - 0.5);
    if (pad.x > 0.5 - SCREEN_PADDING ||
        pad.y > 0.5 - SCREEN_PADDING) {
      inPadding = 1.0;
    }
    // Remap the inner rectangle [P, 1-P]² back to the full [0,1] texture
    // range so the whole terminal fits into the inset area.
    uv = (uv - SCREEN_PADDING) / (1.0 - 2.0 * SCREEN_PADDING);
  }

  // Sample the terminal texture at the (possibly padding-remapped) uv.
  // With ENABLE_CHROMA on we take one sample per channel with slightly
  // different offsets to model radial chromatic aberration + electron-gun
  // convergence error. The alpha is taken from the centre sample.
  float4 color;
  #if ENABLE_CHROMA
  {
    float3 rgb = chromaSample(uv);
    float  a   = shaderTexture.Sample(samplerState, uv).a;
    color = float4(rgb, a);
  }
  #else
  color = shaderTexture.Sample(samplerState, uv);
  #endif

  // In the padding strip, override the sampled colour with the terminal
  // background so no text sneaks in (the remapped uv above can go outside
  // [0,1], where the sampler would just clamp to an edge pixel).
  if (inPadding > 0.5) {
    color = float4(Background.rgb, color.a);
  }

  #if ENABLE_BRIGHTNESS
  // Electron-gun drive: linear exposure + black-level lift, applied FIRST
  // so every subsequent optical/electronic effect (bloom halation, scan-
  // line modulation, tint, vignette, grain) sees an already-driven signal
  // and responds to it the way a real CRT would when you turn the knob up.
  // Intentionally unclamped – any over-bright values it produces propagate
  // through the chain and are folded back into [0,1] by tonemap() at the
  // end.
  color.rgb = brightness(color.rgb);
  #endif

  #if ENABLE_REFRESHLINE
  // Drive the refresh-line sweep from the curve-space uv so the bright
  // band follows the glass curvature (the beam scans the curved surface,
  // so its instantaneous row is a U-shaped arc, not a flat horizontal
  // line across the text area).
  //
  // Placed BEFORE bloom because the refresh line is the beam itself
  // hitting phosphor: its bright ridge should feed into bloom (a
  // brighter beam produces more halation) rather than be painted on
  // top of an already-bloomed image.
  color.rgb = refreshLines(color.rgb, curveuv);
  #endif

  #if ENABLE_CRT_MASK
  // Unified scanline + phosphor-stripe mask. Driven from CURVE-SPACE uv
  // so both the horizontal and vertical hairlines ride the glass bulge
  // automatically. Grid pitch is in PHYSICAL PIXELS (not terminal
  // cells), so every terminal pixel ends up framed by a few dark
  // hairlines on all four sides – the classic CRT "rice grain in a
  // black box" look. Tune MASK_ROW_PITCH / MASK_COL_PITCH for grain
  // size; MASK_LINE_WIDTH / MASK_DARKNESS for line prominence.
  //
  // Placed BEFORE bloom (and phosphor veil) because a real CRT's
  // shadow mask sits BETWEEN the electron gun and the phosphor — it
  // shapes the beam BEFORE the phosphor glows. Once the phosphor is
  // lit, its light diffuses through the faceplate glass and past the
  // mask, so bloom / haze should see the already-masked beam and
  // spread naturally around each grain rather than have their halo
  // sliced by a per-pixel grid applied afterwards.
  color.rgb *= crtMask(pin.uv);
  #endif

  #if ENABLE_BLOOM
  color.rgb = bloom(color.rgb, uv);
  #endif

  #if ENABLE_PHOSPHOR_VEIL
  // Full-image soft haze on top of the highlight-only bloom. Small weight,
  // very wide sigma -> the tube looks hazy, not blown out.
  color.rgb = phosphorVeil(color.rgb, uv);
  #endif

  #if ENABLE_BLUR
  color.rgb = blur(color.rgb, uv);
  #endif

  #if ENABLE_GRAYSCALE
  color.rgb = grayscale(color.rgb);
  #endif

  #if ENABLE_BLACKLEVEL
  color.rgb = blacklevel(color.rgb);
  #endif

  #if ENABLE_TINT
  color.rgb = tint(color.rgb);
  #endif

  #if ENABLE_GRAIN
  color.rgb = grain(color.rgb, uv);
  #endif
  
  #if ENABLE_VIGNETTE
  // Use glass-space uv (in [0,1] over the glass BEFORE the SCREEN_PADDING
  // remap) so that the vignette darkens the actual glass edges. The
  // current `uv` has been rescaled for text sampling and may fall outside
  // [0,1] inside the padding strip – feeding that to the vignette formula
  // would make almost every pixel look "near the corner" and darken the
  // whole screen. `glassuv` is the correct [0,1] glass coordinate.
  color = vignette(color, glassuv);
  #endif

  #if ENABLE_BEZEL || ENABLE_GLASS
  // ---- Final composition: plastic + glass in linear-light HDR ----
  // The whole virtual scene (glass emission, plastic reflectance,
  // deep-black seam, ambient leakage, rim reflection) is computed in
  // linear-light HDR space here, exactly once, and then handed to
  // the single monitor tonemap below. No half-pixel lives in
  // display-encoded space.
  //
  // We compute SDF and inScreen once and feed both to the GLASS
  // helpers and the BEZEL shader, so the two sides agree on the
  // location of the rim pixel-for-pixel.
  float distPixels = glassSdfPixels(frameCoords);
  float inScreen   = glassInScreen(distPixels);

  // ---- GLASS side: dome lift + low-frequency haze + inner vignette ----
  // All three operate on the post-fx terminal `color.rgb` (which is
  // the screen image so far). Order:
  //   * Add additive lifts (dome, haze) FIRST so the vignette also
  //     dims them at the rim and the seam stays clean.
  //   * Multiplicative inner-rim vignette LAST.
  float3 glassColor = color.rgb;
  #if ENABLE_GLASS
  glassColor += glassDome(frameCoords, inScreen);
  glassColor += glassHaze(frameCoords, distPixels);
  float vigFactor = glassVignette(distPixels);
  glassColor *= vigFactor;
  // Drive alpha toward fully opaque as the vignette darkens RGB. On
  // terminals with transparent backgrounds (Windows Terminal
  // `opacity < 100` or `useAcrylic: true`) the source `shaderTexture`
  // has alpha < 1 on the BG pixels and alpha = 1 on TEXT pixels. If we
  // only dim RGB, the desktop / acrylic behind the window leaks
  // through those dimmed BG pixels — looking like "vignette darkens
  // text but not background", when in fact RGB is 0 for both and only
  // alpha differs. Lerping alpha to 1 in step with the vignette dim
  // keeps the rim band uniformly black against any compositor
  // background.
  color.a = lerp(1.0, color.a, vigFactor);
  #endif

  // ---- BEZEL side: pure plastic shading driven by the same SDF ----
  // Computed only when ENABLE_BEZEL is on; otherwise plastic is black
  // and the bezelGlassMix below collapses to "show glass everywhere".
  float3 plasticColor = float3(0.0, 0.0, 0.0);
  #if ENABLE_BEZEL
  plasticColor = bezelShade(frameCoords, distPixels, inScreen);
  #endif

  // ---- Mix at the rounded-rect rim ----
  color.rgb = bezelGlassMix(plasticColor, glassColor, inScreen);

  // Alpha contract: plastic is an opaque physical surface (alpha = 1),
  // glass inherits whatever vignette() / upstream stages set on the
  // alpha channel. The same lerp factor used for rgb mixes the two so
  // the AA rim is alpha-correct as well.
  //
  // Without this fix, the slow path returned alpha < 1 across the
  // whole bezel while the fast plastic early-out returned alpha = 1.
  // Windows Terminal composites the shader output onto its window
  // background, so the slow-path bezel pixels picked up the desktop
  // colour through them and read as a slightly brighter inner ring,
  // producing a visible "two-tone bezel" with the seam at the
  // early-out band boundary.
  color.a = lerp(1.0, color.a, inScreen);
  #endif

  #if ENABLE_TONEMAP
  // The single, final display-end mapping from unbounded linear-light
  // HDR back into the [0,1] range. Applied to the composited virtual
  // scene (glass + plastic) as a whole, exactly once, last. This is
  // the MONITOR's tonemap, not part of the CRT simulation.
  color.rgb = tonemap(color.rgb);
  #endif

  return color;
//-- Shader goes here --//
}

#if SHADERed
#include "SHADERed/PS-DebugPatch.hlsl"
#include "SHADERed/PS-CoordinatesPatch.hlsl"
#endif
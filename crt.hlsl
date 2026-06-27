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
#define ENABLE_BEZEL            1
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
#define CURVE_INTENSITY         0.25

float2 transformCurve(float2 uv) {
  uv -= 0.5;				// offcenter screen
  float r = (uv.x * uv.x + uv.y * uv.y) * CURVE_INTENSITY; 	// get ratio
  uv *= 4.2 + r;				// apply ratio
  uv *= 0.25;				// zoom
  uv += 0.5;				// move back to center
  return uv;
}
#endif

#if ENABLE_BEZEL
// =========================================================================
// FRAME / GLASS edge — direct port of cool-retro-term's terminal_frame.frag.
//
// cool-retro-term renders the bezel as its own off-screen FBO using one
// fragment shader (frame.frag), then alpha-composites it on top of the
// terminal. We don't have a separate FBO, so this code runs in main() as
// a final per-pixel "wrap the screen in a bezel" stage, but the
// mathematical model is 1:1 with frame.frag:
//
//   * a single SIGNED distance to a ROUNDED-RECT glass aperture in
//     PIXEL units (`distPixels`). Positive outside the glass, negative
//     inside. EVERYTHING below is driven from this one value:
//
//   * `inScreen   = smoothstep(0, 1px, -distPixels)`   – soft glass mask
//                                                        with a 1-pixel
//                                                        antialias band
//                                                        across the rim.
//
//   * 4 DIRECTIONAL masks N/S/E/W, computed as the intersection of two
//     diagonal smoothsteps on `coords.x ± coords.y`. Each mask is 1 on
//     its own side of the rectangle, 0 on the opposite side, and
//     smoothly interpolated through the diagonal seam at the corners.
//     This is what produces the four-triangle "frame" partition you see
//     when the bezel is wide.
//
//   * `frameShadow = e*0.66 + w*0.66 + n*0.33 + s*1.00` – asymmetric
//     weighting that brightens the top and darkens the bottom, faking
//     "light from above" on a flat plastic strip. Then multiplied by
//     smoothstep(0, 5px, distPixels) so the strip darkens further the
//     closer it gets to the glass aperture (the deep-black seam between
//     plastic and glass that the user wanted).
//
//   * `glass = ambient * sqrt(prod(coords*(1-coords)) * 25) * inScreen`
//     – a parabolic vignette painted on the glass that suggests a
//     curved faceplate (bright centre, dark corners) without needing a
//     real lighting model.
//
//   * static frame noise = rand(pixelCoords) * 0.04 added to frameTint
//     to give the plastic a subtle matte-finish speckle that doesn't
//     animate. (Distinct from ENABLE_GRAIN, which animates per frame
//     and is applied across the glass.)
//
//   * final mix: `color = mix(frameTint, glass, inScreen)` – one soft
//     transition through the glass rim. No hard if-out-of-rect cliff.

// === Frame (plastic) parameters ===

// Solid plastic colour BEFORE any shading. cool-retro-term hard-codes
// near-black plastic so the directional bevel and deep-black seam read
// as "darker variations of dark", not "dark gaps in a bright frame".
// Pick:
//   0.05..0.10 -> JVC / black bezel look (default)
//   0.20       -> dark grey, still reads as black under poor lighting
//   0.55       -> 80s beige PC monitor (needs lower NOISE_STRENGTH)
//   0.85       -> Apple IIc cream
#define FRAME_COLOR             float3(0.16, 0.16, 0.16)

// Glass-aperture corner radius in PHYSICAL PIXELS. The glass becomes a
// rounded rectangle, so the dark seam between plastic and glass is also
// rounded. cool-retro-term defaults to roughly 20 px; tune for taste:
//   0   -> sharp 90° corners (purist CRT look)
//   12  -> very subtle rounding
//   24  -> noticeably round (default, "consumer monitor")
//   60  -> very round, almost porthole
#define FRAME_GLASS_RADIUS_PX   4.0

// AA softening width for the glass-rim mask (`inScreen`), in pixels.
// 1.0 = single-pixel antialias band; raise for a softer rim glow.
#define FRAME_EDGE_SOFT_PX      1.0

// === Glass-rim seam (the dark band where plastic meets glass) ===
// Decomposed into two stages so you can control them independently:
//
//   1. PURE-BLACK RING right at the glass edge. For the first
//      FRAME_BLACK_RING_PX pixels OUTSIDE the glass, the plastic is
//      forced fully black – this is the crisp "embossed seam" look
//      you see on real CRT bezels. Set to 0 for no ring (plain
//      gradient seam).
//   2. RAMP-BACK-TO-FULL after the ring, over FRAME_SEAM_PX pixels.
//      Smooth transition from black ring out to full plastic shading.
//      Wider value = the "black → not-black" gradient is softer and
//      occupies more of the bezel; tighter value = the gradient is
//      tucked right against the ring.
//
// At distPixels < BLACK_RING_PX                                 -> 0 (ring)
// At distPixels in [BLACK_RING_PX, BLACK_RING_PX + SEAM_PX]     -> 0..1 ramp
// At distPixels > BLACK_RING_PX + SEAM_PX                       -> 1 (full plastic)
//
// cool-retro-term effectively uses BLACK_RING_PX≈0, SEAM_PX=5 –
// they get the crisp ring purely from the smoothstep being narrow
// enough that the smooth start of the ramp reads as a hard line on
// most displays. We split them apart to make the look easier to
// dial in.
//
//   3 .. 6   -> default (visible ring)
//   0        -> no ring, just the legacy smoothstep gradient
//   10       -> obvious thick black border
#define FRAME_BLACK_RING_PX     10.0

// Width of the ramp from the ring out to fully-lit plastic, in PIXELS.
//   5    -> cool-retro-term's value (very tight; ring + ramp read as a
//           single hairline together)
//   30   -> default (a clearly visible dark-fade band beyond the ring)
//   80   -> half the bezel is the gradient, like a heavy vignette
#define FRAME_SEAM_PX           30.0

// Strength of the directional "light from above" bevel. 0 = flat plastic
// at FRAME_COLOR brightness, 1 = full asymmetric crush (top edge bright,
// bottom edge dark). frame.frag bakes the strength into the per-edge
// weights so it's effectively 1; expose it here for taste-tuning.
#define FRAME_DIRECTIONAL_GAIN  1.0

// Strength of the matte-finish frame noise, in [0,1] linear. Calibrated
// for FRAME_COLOR around 0.16: at 0.04 the noise reads as TV static on
// dark plastic. Lower for cleaner plastic; raise for a textured finish.
//   0.000  -> off (perfectly clean plastic)
//   0.015  -> subtle micro-texture (default for black plastic)
//   0.040  -> cool-retro-term's value (looks right on near-black plastic
//             at lower DPI; can read as snow on bright plastic)
#define FRAME_NOISE_STRENGTH    0.015

// === Screen-bias bezel ambient ===
// Adds a faint hue-shift to the plastic taken from N×N sub-regions of
// the screen content – a soft "LED-strip" reflection that makes the
// bezel feel alive when the terminal has bright colours, even though
// cool-retro-term doesn't do this exact thing (theirs reflects the
// bloom buffer instead, which we can't access in single-pass HLSL).
// The contribution is multiplicative and centred around 1, so it
// tints the existing plastic shading rather than replacing it; with
// FRAME_BIAS_GAIN = 0 the bezel is purely geometric (frame.frag
// behaviour).
//   FRAME_BIAS_GAIN  Strength of the screen-content hue shift on the
//                    plastic. 0.0 = pure geometric (default closest to
//                    cool-retro-term's frame.frag), 0.4 = obvious tint.
//   FRAME_BIAS_GRID  Sub-regions per axis (8 -> 8x8 = 64 cells).
#define FRAME_BIAS_GAIN         0.20
#define FRAME_BIAS_GRID         8

// === Screen reflection on plastic rim ===
// Single-pass approximation of cool-retro-term's "reflect the bloom
// buffer onto the curved-glass-rim band" trick. They sample a real
// pyramidally-blurred copy of the screen and additively blend it onto
// the reflection band; we don't have a separate bloom buffer, so we
// reuse the 8x8 screen-bias grid (`frameAmbientBias`) which is already
// a low-frequency average of the screen content. The result is a soft
// glow of whatever's on screen lighting up the plastic just outside the
// glass – low-frequency only (no crisp text edges) but reads correctly
// as "the screen is glowing onto its own bezel".
//
// On an empty/dark terminal this contributes ~nothing because the bias
// average is near-black; on a bright terminal (e.g. an editor with
// syntax-highlighted text, a cyan-bg file manager) it lights up the
// rim convincingly.
//
//   FRAME_REFLECTION_PX    Width of the falloff band in PIXELS. Strongest
//                          right at the glass rim, fades to zero at this
//                          distance. Should be larger than FRAME_SEAM_PX
//                          so the reflection extends past the seam.
//                          Typical: 40 .. 120 px.
//   FRAME_REFLECTION_GAIN  Peak additive lift at the rim, in linear RGB
//                          per unit of bias colour. 0.0 disables.
#define FRAME_REFLECTION_PX     80.0
#define FRAME_REFLECTION_GAIN   0.6

// === Glass-side parameters ===

// Inner vignette band INSIDE the glass that fades from full brightness
// in the centre down to FRAME_INNER_VIGNETTE_FLOOR right at the rim.
// Driven from the SAME rounded-rect SDF (distPixels) as the inScreen
// mask and the black ring on the plastic side, so the glass-edge
// dimming, the black ring, and the plastic ramp share one continuous
// curve. THIS is what makes cool-retro-term's glass→ring→plastic
// transition look like a single seam instead of three abrupt stages.
//
// IMPORTANT: applied BEFORE tonemap (in main()), in HDR working space.
// If we applied it after tonemap, a pixel already at 0.95 would drop
// to 0.95*FLOOR and could never recover by raising EXPOSURE – the
// downstream chain has nothing left to brighten. Doing it pre-tonemap
// means a pixel sitting at HDR luminance 5.0 with FLOOR=0.5 becomes
// 2.5 and STILL gets compressed to ~0.95 by the knee – so headroom is
// preserved at the rim and only normal-brightness pixels there get
// dimmed.
//
//   FRAME_INNER_VIGNETTE_PX     Width of the dimming band, in PIXELS,
//                                measured INSIDE the glass from the
//                                rim. The dimming ramps from FLOOR
//                                at distPixels=0 up to 1 at
//                                distPixels=-PX (deeper than that the
//                                glass is full-bright).
//                                  0   -> off (no inner vignette)
//                                  40  -> tight band right at rim
//                                  100 -> default (clearly visible)
//                                  200 -> nearly half the glass dims
//   FRAME_INNER_VIGNETTE_FLOOR  Brightness multiplier at the rim.
//                                  1.0 -> no dimming (off)
//                                  0.5 -> default (rim at half brightness)
//                                  0.2 -> rim almost meets the black ring
//                                  0.0 -> rim fully black, "fused" with the ring
//   FRAME_INNER_VIGNETTE_CURVE  Power applied to the smoothstep ramp.
//                                Reshapes how the dimming distributes
//                                over the band:
//                                  0.5 -> dims fast near the rim, holds
//                                          bright deeper (concave / banded
//                                          look – sharp glass interior,
//                                          quick fade-to-dark at edge)
//                                  1.0 -> plain smoothstep (default)
//                                  2.0 -> dims slowly, then plunges
//                                          (convex – most of the band is
//                                          near full bright, dark only
//                                          right next to the rim)
//                                  4.0 -> very pronounced "edge only" dip
//   FRAME_INNER_VIGNETTE_BANDS  Number of soft bands inside the dimming
//                                ramp. 0 = smooth (default), 3..6 = a
//                                visible "phosphor halo ring" pattern
//                                (the dim region is sliced into rings
//                                that sub-step in brightness like the
//                                old CRT halation cones). Bands are
//                                soft-stepped, not hard, so they read
//                                as concentric arcs rather than aliased
//                                contours.
#define FRAME_INNER_VIGNETTE_PX     100.0
#define FRAME_INNER_VIGNETTE_FLOOR  0.5
#define FRAME_INNER_VIGNETTE_CURVE  1.6
#define FRAME_INNER_VIGNETTE_BANDS  0

// Ambient light scalar for the parabolic glass dome. cool-retro-term
// composites the dome onto the terminal at a SMALL alpha (~0.3 *
// ambientLight), so its visual contribution is modest. We approximate
// that with a small additive lift; if you set it too high (>0.15) you
// get an obvious bright spot in the centre of the glass on dark
// terminals, which doesn't match what cool-retro-term actually shows.
//   0.00 -> off (no curved-faceplate hint)
//   0.05 -> default (subtle, only really visible on dark backgrounds)
//   0.20 -> obvious bright dome (use only if the terminal is mostly
//           black and you want the spotlight effect)
#define FRAME_AMBIENT           0.05

// === Layout ===

// Portion of the viewport taken up by the plastic, on each side of the
// glass. Same semantics as before. cool-retro-term controls this through
// `frameSize`; same idea here.
#define BEZEL_OUTER_WIDTH       0.1

// Curve-bulge compensation. Must mirror the constant `C` in main()'s
// rescale block that maps post-curve uv into bezel space. The frame
// stage doesn't apply curvature itself (CRT curve already happened
// upstream), but we still need this to fold post-curve uv back into a
// bezel-padded `coords` rectangle on which the SDF and direction masks
// are evaluated.
#define BEZEL_CURVE_COMP        0.06

// Signed distance from `coords` (in [0,1] glass-aperture space) to the
// rounded-rect glass boundary. Positive outside the glass, negative
// inside. Computed in PIXEL units so the smoothstep widths above are
// always resolution-independent. (Direct port of cool-retro-term's
// `roundedRectSdfPixels`.)
float frameRoundedRectSdfPixels(float2 p, float2 topLeft, float2 bottomRight,
                                float radiusPixels)
{
  float2 sizePixels   = (bottomRight - topLeft) * Resolution;
  float2 centerPixels = (topLeft + bottomRight) * 0.5 * Resolution;
  float2 localPixels  = p * Resolution - centerPixels;
  float2 halfSize     = sizePixels * 0.5 - float2(radiusPixels, radiusPixels);
  float2 d            = abs(localPixels) - halfSize;
  return length(max(d, float2(0.0, 0.0)))
       + min(max(d.x, d.y), 0.0)
       - radiusPixels;
}

// Hash for the static frame noise. Same cheap sin/dot trick as
// frame.frag. We don't reuse the GRAIN block's `permute` PRNG because
// that one is keyed on (uv, Time) for animation; frame noise must be
// frame-coherent so the plastic has a consistent micro-texture.
float frameRand2(float2 v)
{
  return frac(sin(dot(v, float2(12.9898, 78.233))) * 43758.5453);
}

// === Screen-bias ambient (FRAME_BIAS_*) ===========================
// 8×8 sampled grid of average screen sub-region colours, bilinearly
// interpolated, used to tint the plastic with a faint reflection of
// what's on the screen. Equivalent to the bezelAmbient/bezelRegion
// helpers from earlier branches – kept here scoped to ENABLE_BEZEL
// so it doesn't leak symbols when the bezel is disabled.

float3 frameRegionColour(int gx, int gy)
{
  float inv = 1.0 / (float)FRAME_BIAS_GRID;
  float2 cellMid = (float2((float)gx, (float)gy) + 0.5) * inv;

  // 5-tap average inside the cell so each region is a real spatial
  // average rather than a single texel.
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

// Bilinearly blend the four nearest sub-region colours so the bezel
// transitions smoothly between regions instead of showing hard cell
// edges. `projUV` is the bezel point projected onto the screen [0,1].
float3 frameAmbientBias(float2 projUV)
{
  float N = (float)FRAME_BIAS_GRID;
  float2 g = projUV * N - 0.5;
  float2 g0 = floor(g);
  float2 t  = saturate(g - g0);
  float2 ts = t * t * (3.0 - 2.0 * t);

  int x0 = (int)clamp(g0.x,       0.0, N - 1.0);
  int y0 = (int)clamp(g0.y,       0.0, N - 1.0);
  int x1 = (int)clamp(g0.x + 1.0, 0.0, N - 1.0);
  int y1 = (int)clamp(g0.y + 1.0, 0.0, N - 1.0);

  float3 c00 = frameRegionColour(x0, y0);
  float3 c10 = frameRegionColour(x1, y0);
  float3 c01 = frameRegionColour(x0, y1);
  float3 c11 = frameRegionColour(x1, y1);
  return lerp(lerp(c00, c10, ts.x), lerp(c01, c11, ts.x), ts.y);
}

// Compose the final on-screen pixel colour from:
//   * `screenColor`   – the post-fx terminal output (everything that
//                        already happened in main(): bloom, scanlines,
//                        chroma, vignette, etc.)
//   * `coords`        – the [0,1] glass-aperture coordinate. Anything
//                        outside [0,1] is plastic; inside is glass.
//
// Returns the final RGB. Alpha is left to the caller (we don't mess
// with it because vignette() already produced the correct alpha for
// the compositor).
float3 frameCompose(float3 screenColor, float2 coords)
{
  // ----- 1. SDF to the rounded-rect glass aperture (in pixels) -----
  // Same dimensions cool-retro-term's frame.frag uses: the [0,0]–[1,1]
  // rectangle is the glass; outside that is plastic.
  float distPixels = frameRoundedRectSdfPixels(
      coords, float2(0.0, 0.0), float2(1.0, 1.0), FRAME_GLASS_RADIUS_PX);

  // ----- 2. inScreen mask: soft glass area, 0 on plastic, 1 on glass -----
  float inScreen = smoothstep(0.0, FRAME_EDGE_SOFT_PX, -distPixels);

  // ----- 3. Four directional masks (N/S/E/W) via diagonal smoothsteps -----
  // The diagonal seams `coords.x = coords.y` and `coords.x = 1 - coords.y`
  // partition the viewport into four triangles meeting at the centre,
  // with the glass rectangle inscribed. Each triangle is one of the four
  // bezel strips. seamWidth gives the diagonals their AA softening so
  // the four-strip seams read as smooth gradients, not hard creases.
  float seamWidth = max(FRAME_GLASS_RADIUS_PX, 0.5) / min(Resolution.x, Resolution.y);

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

  // ----- 4. frameShadow: asymmetric "light from above" + deep-black seam -----
  // Per-edge weights baked into frame.frag: top is dimmest in the
  // contribution sum (0.33), bottom is full (1.00), sides are mid
  // (0.66). The combined sum, since these masks partition into 4
  // triangles, integrates to ~1 at any point – so the asymmetry shows
  // up as "the top triangle is darker than the bottom triangle on the
  // raw plastic", which under the conventional "light from above"
  // intuition reads as the bottom strip lying in shadow.
  float frameShadow = (e * 0.66 + w * 0.66 + n * 0.33 + s * 1.00);
  // Multiply by a two-piece ramp:
  //   * For distPixels in [0, FRAME_BLACK_RING_PX]    -> 0  (pure-black ring)
  //   * For distPixels in [RING, RING + SEAM]         -> smoothstep 0..1
  //   * Beyond                                        -> 1
  // This produces a crisp embossed black border at the rim, then a
  // smooth fade out to full plastic shading, instead of a single
  // smoothstep that turned into a soft gradient with no hard edge.
  frameShadow *= smoothstep(FRAME_BLACK_RING_PX,
                            FRAME_BLACK_RING_PX + FRAME_SEAM_PX,
                            distPixels);

  // Allow tuning the directional bevel strength. cool-retro-term hard-
  // codes this to 1.0; we expose a knob.
  frameShadow = lerp(1.0, frameShadow, FRAME_DIRECTIONAL_GAIN);

  // ----- 5. Plastic colour: tint * shadow + screen-bias + matte noise -----
  float3 frameTint = FRAME_COLOR * frameShadow;

  // Screen-bias is computed once and reused for both the multiplicative
  // hue tint and the additive rim reflection below.
  float3 bias = frameAmbientBias(saturate(coords));

  // Faint screen-bias hue shift on the plastic. Multiplicative around
  // 1.0 so it tints the existing shading rather than replacing it.
  // Critically: applied AFTER frameShadow's deep-black seam multiply,
  // so the bias cannot lift the seam back out of black – frameShadow
  // approaches 0 there, so frameTint is already 0 and any tint
  // multiplied into 0 stays 0. The bias only colours the lit
  // portions of the plastic where there's something to tint.
  frameTint *= 1.0 + (bias - 0.5) * 2.0 * FRAME_BIAS_GAIN;

  // ----- 5b. Rim reflection (single-pass approximation) -----
  // Additive lift on the plastic just OUTSIDE the glass that fades with
  // distance from the rim. Source colour is the same low-frequency
  // screen bias as above – so a bright/colourful terminal lights up the
  // rim with its own ambient hue, while a dark terminal contributes
  // nearly nothing. This stands in for cool-retro-term's true bloom-
  // buffer reflection, which we can't replicate in a single pass.
  //
  // The reflection starts AFTER the pure-black ring, so the embossed
  // seam stays pitch black no matter how bright the screen content
  // gets. It then ramps up over a few pixels and fades over
  // FRAME_REFLECTION_PX.
  float reflectStart  = FRAME_BLACK_RING_PX;
  float reflectEnd    = FRAME_BLACK_RING_PX + FRAME_REFLECTION_PX;
  float reflectFalloff = (1.0 - smoothstep(reflectStart, reflectEnd,
                                           max(distPixels, 0.0)))
                       * smoothstep(reflectStart, reflectStart + 2.0,
                                    max(distPixels, 0.0));
  float plasticMask = 1.0 - inScreen;
  frameTint += bias * (FRAME_REFLECTION_GAIN * reflectFalloff * plasticMask);

  float  noise     = frameRand2(coords * Resolution) - 0.5;
  frameTint = saturate(frameTint + float3(noise, noise, noise) * FRAME_NOISE_STRENGTH);

  // ----- 6. Glass parabolic vignette -----
  // sqrt(prod(coords * (1-coords)) * 25) is a normalised dome that
  // peaks at 1.0 in the centre of the glass and falls to 0 at the
  // edges. cool-retro-term multiplies by `inScreen` so the dome only
  // brightens INSIDE the glass; we do the same. The dome is added on
  // top of the screen content via an additive lift, NOT a replace,
  // because the screen content is what we actually want to read –
  // the dome just suggests a curved faceplate gently catching light.
  float prodTerm = coords.x * coords.y * (1.0 - coords.x) * (1.0 - coords.y);
  float dome     = sqrt(saturate(prodTerm * 25.0)) * inScreen;
  float3 glassLift = FRAME_AMBIENT * dome;

  // ----- 7. Final mix -----
  // mix(frameTint, screenColor + glassLift, inScreen). Outside glass
  // (inScreen=0) we get pure plastic; inside we get the screen content
  // plus the parabolic dome lift. The smoothstep that produced
  // inScreen handles the rim antialias automatically, so the seam
  // between the two materials is a soft 1-px gradient with no hard
  // line.
  //
  // The INNER VIGNETTE that dims the glass interior near the rim is
  // applied UPSTREAM of this stage, in main(), BEFORE tonemap. That
  // way the dimming happens in HDR space where bright pixels still
  // have headroom – a value of 5.0 dimmed to 2.5 still tonemaps
  // close to white, so EXPOSURE keeps working at the rim. If we
  // multiplied here (post-tonemap), bright text near the rim would
  // be permanently capped below 1.0.
  float3 glassPixel = screenColor + glassLift;
  return lerp(frameTint, glassPixel, inScreen);
}

// Inner-glass vignette helper. Returns a multiplier in
// [FRAME_INNER_VIGNETTE_FLOOR, 1.0] that should be applied to the
// terminal colour BEFORE tonemap. Outside the glass (distPixels >= 0)
// the multiplier is 1.0 so the plastic side is untouched – frameCompose
// handles plastic shading independently.
//
// Uses the SAME signed distance as frameCompose so the dimming, the
// pure-black ring, and the plastic ramp share one curve.
float frameInnerVignette(float2 coords)
{
  float distPixels = frameRoundedRectSdfPixels(
      coords, float2(0.0, 0.0), float2(1.0, 1.0), FRAME_GLASS_RADIUS_PX);

  // Inside the glass, distPixels < 0; -distPixels in [0, ∞) measures
  // how far we are FROM the rim. Outside the glass we early-out so the
  // helper stays a no-op for plastic pixels.
  if (distPixels >= 0.0) return 1.0;

  // Linear progression across the band: 0 at the rim, 1 once we're
  // PX deeper than the rim. saturate handles "deep inside the glass".
  float u = saturate(-distPixels / max(FRAME_INNER_VIGNETTE_PX, 1e-5));

  // Reshape with smoothstep first (cubic ease) and then a power so the
  // dimming is genuinely curved. CURVE > 1 -> dim only near the rim
  // (most of the glass stays bright); CURVE < 1 -> dim across most of
  // the band, only the deepest interior is full bright.
  float t = smoothstep(0.0, 1.0, u);
  t = pow(t, FRAME_INNER_VIGNETTE_CURVE);

  // Optional banded reshape: chop the [0,1] range into N+1 soft steps
  // that read as concentric arcs in the dim region. Each step is
  // ramped with smoothstep so transitions stay anti-aliased. When
  // BANDS=0 the chain compiles to identity and t passes through.
  #if FRAME_INNER_VIGNETTE_BANDS > 0
  {
    float N  = (float)FRAME_INNER_VIGNETTE_BANDS;
    float ts = t * N;                  // step index in [0, N]
    float si = floor(ts);              // base step
    float sf = ts - si;                // fractional in step
    // Ramp each step's fractional part smoothly so the seams are soft.
    // f(0)=0, f(1)=1, smooth between.
    float sfSmooth = smoothstep(0.0, 1.0, sf);
    t = (si + sfSmooth) / N;
  }
  #endif

  return lerp(FRAME_INNER_VIGNETTE_FLOOR, 1.0, t);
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
#define BLOOM_THRESHOLD         0.05   // luminance below this contributes nothing. cool-retro-term uses no prefilter at all because the terminal background is black; we keep a tiny floor so pure black stays pure.
#define BLOOM_SOFT_KNEE         0.5    // 0 = hard threshold, 1 = very soft
#define BLOOM_INTENSITY         3.5    // overall bloom strength
#define BLOOM_CORE_SIGMA        2.0    // narrow Gaussian sigma, in PIXELS
#define BLOOM_HALO_SIGMA        8.0    // wide Gaussian sigma, in PIXELS
#define BLOOM_HALO_WEIGHT       0.8    // how much the wide halo contributes vs. core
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
#define BLACKLEVEL_FLOOR        float3(0.05, 0.05, 0.05)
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
#define BRIGHTNESS_EXPOSURE     3.5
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

  #if ENABLE_BEZEL
  // After curve, the viewport's uv range is roughly [-C, 1+C] where C is
  // the amount the CRT curvature bulges the corners outward (about 0.05
  // at CURVE_INTENSITY = 0.4). We want the final mapping to be:
  //   glass  = uv ∈ [0, 1]
  //   bezel  = the outer BEZEL_OUTER_WIDTH strip of the viewport
  // so we first compensate for the curve bulge, then rescale so that
  // BEZEL_OUTER_WIDTH controls the bezel thickness directly.
  //
  // If you ask for a thinner bezel (W small), the glass grows almost to
  // the viewport edge; if you ask for a thicker one, the glass shrinks.
  // Crucially: the curve-produced outer strip is always absorbed by the
  // glass, so shrinking W never re-introduces a black ring around the
  // curved corners.
  {
    float C = BEZEL_CURVE_COMP;            // compensation for curve bulge
    float scale = 1.0 + 2.0 * (BEZEL_OUTER_WIDTH - C);
    uv = (uv + C) / (1.0 + 2.0 * C);       // undo the curve bulge range
    uv = uv * scale + (1.0 - scale) * 0.5; // rescale to add bezel of width W
  }

  // Snapshot the bezel-space coordinate. `coords` ∈ [0,1] inside the
  // glass aperture, anywhere outside is plastic. Passed to frameCompose
  // at the end of main() to do the cool-retro-term-style soft mix
  // between plastic and glass via the inScreen smoothstep.
  float2 frameCoords = uv;

  // Plastic early-out. For pixels that are CLEARLY outside the glass
  // (more than a few pixels from the rim), there's no point running the
  // full post-fx chain – frameCompose's inScreen mask will be zero
  // there anyway. We still send these pixels to frameCompose with a
  // dummy black `screenColor`; inScreen=0 makes the lerp pick pure
  // plastic regardless of that input.
  //
  // The width of the "still need post-fx" band is one FRAME_SEAM_PX in
  // viewport-uv units, plus a safety margin: that way any pixel whose
  // inScreen value can be > 0 keeps the real post-processed terminal
  // colour available at the rim.
  {
    float2 res = max(Resolution, float2(1.0, 1.0));
    float  bandUV = (FRAME_SEAM_PX + 2.0) / min(res.x, res.y);
    if (uv.x < -bandUV || uv.y < -bandUV ||
        uv.x >  1.0 + bandUV || uv.y >  1.0 + bandUV) {
      // Pure plastic; screen contribution is masked out by inScreen=0.
      // Run the same final pipeline (frameCompose -> tonemap) so this
      // path is exactly equivalent to the slow path with screenColor=0.
      float3 plastic = frameCompose(float3(0.0, 0.0, 0.0), frameCoords);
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
  
  #if ENABLE_REFRESHLINE
  // Drive the refresh-line sweep from the curve-space uv so the bright
  // band follows the glass curvature (the beam scans the curved surface,
  // so its instantaneous row is a U-shaped arc, not a flat horizontal
  // line across the text area).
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
  color.rgb *= crtMask(pin.uv);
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

  #if ENABLE_BEZEL
  // Inner-glass vignette, applied in HDR working space so bright text
  // near the rim retains headroom for the final tonemap. Multiplicative
  // dim of the glass interior driven by the rounded-rect SDF.
  color.rgb *= frameInnerVignette(frameCoords);
  #endif

  #if ENABLE_BEZEL
  // Frame composition (plastic shading + soft mix with the glass) is
  // done HERE, BEFORE tonemap. Reasoning: the whole image – glass
  // emission, plastic reflectance, deep-black seam, screen-bias rim
  // glow – is one virtual scene in linear-light HDR space. The
  // monitor tonemap that follows is the SINGLE display adaptation
  // step, applied to the composited scene as a whole. If we did
  // frameCompose post-tonemap (as before), bright text in the
  // 1-pixel AA rim would already have been squashed to [0,1] and
  // would lerp against plastic in display-encoded space – not a
  // physical alpha blend, just a perceptual one – and any HDR
  // headroom that EXPOSURE > 1 deposited into glass highlights
  // would be permanently lost at the rim.
  //
  // frameCompose lerps:
  //   plastic_LDR (FRAME_COLOR ~0.16, reflectance is physically
  //                bounded so HDR doesn't matter for it)
  //   glass_HDR   (post-fx terminal colour, may be > 1.0)
  // in linear HDR space. inScreen=1 deep inside glass returns the
  // raw HDR glass; inScreen=0 returns plastic; the 1-px rim band
  // does a real alpha blend between them.
  color.rgb = frameCompose(color.rgb, frameCoords);
  #endif

  #if ENABLE_TONEMAP
  // The single, final display-end mapping from unbounded linear-light
  // HDR back into the [0,1] range. Applied to the composited virtual
  // scene (glass + plastic) as a whole, exactly once, last. This is
  // the MONITOR's tonemap, not part of the CRT simulation – the CRT's
  // own non-linearity (phosphor response, gamma) is baked into the
  // upstream stages.
  color.rgb = tonemap(color.rgb);
  #endif

  return color;
//-- Shader goes here --//
}

#if SHADERed
#include "SHADERed/PS-DebugPatch.hlsl"
#include "SHADERed/PS-CoordinatesPatch.hlsl"
#endif
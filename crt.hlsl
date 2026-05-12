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
#define ENABLE_SCANLINES        1
#define ENABLE_SHADOWMASK       0   // aperture-grille / slot-mask RGB phosphor stripe pattern
#define ENABLE_DOTPITCH         1   // thin dark lines between terminal cells (pixel grid)
#define ENABLE_HALATION_RING    1   // warm inner glow rim around the vignette (tube-wall halation)
#define ENABLE_TINT             0
#define ENABLE_GRAIN            0
#define ENABLE_VIGNETTE         1
#define ENABLE_BRIGHTNESS       1
#define ENABLE_TONEMAP          1

// Settings - Curve
#define CURVE_INTENSITY         0.4

// Settings - Screen padding
// A margin of background colour INSIDE the glass, between the terminal
// text and the glass edge (so the last row/column of text isn't kissing
// the dark rim). This is independent of the bezel – it affects only the
// layout of the terminal content within the glass.
//   0.00 -> text fills the glass edge-to-edge
//   0.04 -> comfortable padding
//   0.10 -> chunky, very inset text
#define SCREEN_PADDING          0.003

// Settings - Bezel (plastic shell around the CRT glass)
// Pure ambient-lit plastic. Each bezel pixel takes its colour from the
// nearest of N×N sub-regions of the screen (think of a "screen bias"
// LED-strip lighting the back of a monitor). Sub-regions are sampled
// independently; the bezel pixel uses a smooth bilinear blend of the four
// nearest sub-region colours so transitions between regions are gradual.
#define BEZEL_ALBEDO            float3(0.7, 0.7, 0.7)     // plastic base colour
#define BEZEL_AMBIENT_BASE      float3(0.10, 0.10, 0.12)  // dim baseline so plastic isn't pitch black on a black screen
#define BEZEL_AMBIENT_GAIN      0.8                     // how much the screen sub-regions push the plastic colour
#define BEZEL_GRID              8                       // sub-regions per axis (4 → 4×4 = 16 cells). 1 = single average.
// Portion of the viewport taken up by the plastic (each side).
//   0.00 -> glass fills the whole window, no visible bezel
//   0.04 -> thin bezel  (4% of the viewport per side)
//   0.08 -> medium bezel
//   0.15 -> thick, old-TV style bezel
// Glass and plastic together always fill the entire viewport – no wasted
// pixels outside the bezel.
#define BEZEL_OUTER_WIDTH       0.09  

// Settings - Bloom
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
#define BLOOM_THRESHOLD         0.2    // luminance below this contributes nothing
#define BLOOM_SOFT_KNEE         0.5    // 0 = hard threshold, 1 = very soft
#define BLOOM_INTENSITY         5.0    // overall bloom strength
#define BLOOM_CORE_SIGMA        2.0    // narrow Gaussian sigma, in PIXELS
#define BLOOM_HALO_SIGMA        8.0    // wide Gaussian sigma, in PIXELS
#define BLOOM_HALO_WEIGHT       0.6    // how much the wide halo contributes vs. core
#define BLOOM_DIRECTIONS        8      // 1D-Gaussian rays averaged for isotropy
                                       // (4 = cheaper but slight "X" bias;
                                       //  8 = visually circular; 16 = overkill)

// Settings - Phosphor Veil
// Additional ultra-wide, very low-threshold bloom layer applied on top of
// the BLOOM core+halo. Models the diffuse haze of the phosphor coating
// and the glass itself – every pixel (not just bright ones) leaks a
// little light into its neighbourhood, so the tube never looks perfectly
// crisp even on mid-grey content. Runs the same isotropic Gaussian as
// the bloom stage but with:
//   * threshold near 0 -> all pixels contribute, not only highlights
//   * sigma much larger than BLOOM_HALO_SIGMA -> soft full-screen haze
//   * small weight                        -> tube looks hazy, not washed out
// This is a STATIC spatial effect – no Time used.
#define VEIL_SIGMA              24.0   // very wide Gaussian, in PIXELS
#define VEIL_WEIGHT             0.12   // how much haze we add on top

// Settings - Chromatic Aberration & Convergence
// Two small, complementary lens/tube artefacts implemented with a single
// set of 3 texture samples (one per channel):
//   * CHROMA_RADIAL      : R is pushed AWAY from the screen centre, B is
//                          pulled towards it. Strength grows with r^2 so
//                          the centre stays crisp and the edges smear –
//                          exactly how a cheap camera lens or a curved
//                          CRT faceplate behaves.
//   * CHROMA_CONVERGENCE : a constant per-channel pixel offset applied
//                          uniformly across the whole screen. Models the
//                          small mis-alignment of the three electron
//                          guns in a real CRT (you can usually see the
//                          R and B fringes on white text even in the
//                          middle of the tube).
// Both are measured in PIXELS (converted to uv via 1/Resolution). Set
// either block to 0 to disable that sub-effect.
//
// CHROMA_RADIAL : peak radial offset, in PIXELS, reached at the screen
//                 corner. Larger = more visible coloured fringes on edge
//                 text. Calibration:
//                    1.0  -> almost invisible
//                    2.0  -> very subtle (old default)
//                    8.0  -> default, clearly visible amber/blue fringes
//                            on text near the corners
//                   16.0  -> aggressive, "VHS through a CRT" look
//                   32.0  -> over-the-top stylised
// CHROMA_FALLOFF : exponent on the normalised radial distance. Controls
//                  WHERE the smearing kicks in:
//                    1.0 -> linear  (offset starts at the centre and
//                           grows steadily – soft halo everywhere)
//                    2.0 -> quadratic (the old behaviour; mild centre,
//                           moderate corners)
//                    4.0 -> default; the centre 60% of the screen stays
//                           crisp and the outer 40% smears hard
//                    8.0 -> only the very corners smear, rest is sharp
//                  Use this when you want big corner fringes WITHOUT
//                  losing crispness on text in the middle of the screen.
// CHROMA_CENTER_DEAD : radius (in [0,1] of half-screen) of a fully-sharp
//                  zone around the centre. Inside this radius offsets
//                  are forced to 0, so cursor/typing area is always
//                  pixel-perfect even with high RADIAL. Set to 0 to
//                  disable.
#define CHROMA_RADIAL           5.0
#define CHROMA_FALLOFF          1.0
#define CHROMA_CENTER_DEAD      0.1
#define CHROMA_CONV_R           float2( 0.4,  0.2)  // R gun offset, pixels
#define CHROMA_CONV_G           float2( 0.0,  0.0)  // G is the reference
#define CHROMA_CONV_B           float2(-0.4, -0.2)  // B gun offset, pixels

// Settings - Shadow Mask (aperture grille + slot mask)
// Pattern of RGB phosphor stripes that every CRT had physically laminated
// to the inside of its glass. We model it with one cheap arithmetic:
//   * the horizontal position picks which of R/G/B is "lit" in this
//     column -> pure aperture-grille (vertical stripes) look, à la
//     Trinitron
//   * the vertical position optionally shifts the column assignment every
//     other row so adjacent stripes are offset -> slot-mask look, which
//     reads as a softer grid rather than hard vertical bars
// Shape:
//   SHADOWMASK_CELL       : width of one R/G/B triad, in PIXELS. Good
//                           values follow the terminal's `Scale`; defaults
//                           to 3 * Scale so each channel gets exactly one
//                           scaled pixel column.
//   SHADOWMASK_SLOT       : 0 -> pure aperture grille (Trinitron stripes)
//                           1 -> slot mask (stripes staggered every row)
//   SHADOWMASK_BRIGHT     : multiplier for the "lit" channel    (>=1)
//   SHADOWMASK_DIM        : multiplier for the two "dim" channels (<=1)
//   SHADOWMASK_STRENGTH   : 0 = effect off, 1 = full pattern. Blends the
//                           mask against identity (1,1,1) so you can dial
//                           it down without editing the bright/dim knobs.
#define SHADOWMASK_CELL         (3.0 * Scale)
#define SHADOWMASK_SLOT         1        // 0 = aperture grille, 1 = slot mask
#define SHADOWMASK_BRIGHT       1.25
#define SHADOWMASK_DIM          0.55
#define SHADOWMASK_STRENGTH     0.5

// Settings - Dot Pitch
// A 1-pixel-thin darker line between adjacent terminal cells. Purely
// decorative – gives the image the faint "grid of dots" feel that a
// real phosphor mask produces at normal viewing distance. Driven by
// `pos.xy` (SV_POSITION space) and `Scale` so it snaps to the terminal's
// native cell size.
//   DOTPITCH_THICKNESS  fraction of a cell, in [0, 0.5], that is darkened.
//                       0.03 -> hairline grid, 0.15 -> chunky.
//   DOTPITCH_DARKEN     how much darker the gap is (0 = invisible,
//                       1 = completely black).
#define DOTPITCH_THICKNESS      0.06
#define DOTPITCH_DARKEN         0.4

// Settings - Halation Ring
// Warm inner glow painted just inside the vignette's darkening band.
// Models the soft light scattered back from the tube wall / bezel trim
// into the viewer's side of the glass – a classic CRT look that sits
// between the pure blackening of a modern LCD vignette and the red-
// orange haze of an old tube. Only used when ENABLE_VIGNETTE is on; the
// ring rides on the vignette's own smoothstep ramp so the two effects
// stay spatially registered.
//   HALATION_COLOR      tint of the rim light (linear RGB). Warm amber
//                       reads most "CRT"; bluish white reads "monitor".
//   HALATION_STRENGTH   peak additive intensity at the ring's centre.
#define HALATION_COLOR          float3(0.9, 0.45, 0.20)
#define HALATION_STRENGTH       0.02

// Settings - Blur
#define BLUR_MULTIPLIER         1.05
#define BLUR_STRENGTH           0.2
#define BLUR_OFFSET             0.003

// Settings - Grayscale
#define GRAYSCALE_INTENSITY     0
#define GRAYSCALE_GLEAM         0
#define GRAYSCALE_LUMINANCE     1
#define GRAYSCALE_LUMA          0

// Settings - Blacklevel
#define BLACKLEVEL_FLOOR        TINT_COLOR / 40

// Settings - Tint
// Colors variations from https://superuser.com/a/1206781
#define TINT_COLOR              TINT_AMBER

#define TINT_AMBER              float3(1.0, 0.7, 0.0) // P3 phosphor
#define TINT_LIGHT_AMBER        float3(1.0, 0.8, 0.0)
#define TINT_GREEN_1            float3(0.2, 1.0, 0.0)
#define TINT_APPLE_II           float3(0.2, 1.0, 0.2) // P1 phosphor
#define TINT_GREEN_2            float3(0.0, 1.0, 0.2)
#define TINT_APPLE_IIc          float3(0.4, 1.0, 0.4) // P24 phpsphor
#define TINT_GREEN_3            float3(0.0, 1.0, 0.4)
#define TINT_WARM               float3(1.0, 0.9, 0.8)
#define TINT_COOL               float3(0.8, 0.9, 1.0)


// Settings - Gain
#define GRAIN_INTENSITY         0.06

// If you have Bloom enabled, it doesn't play well
// with the way Gleam and Luma calculate grayscale
// so fall back to Luminance
#if ENABLE_BLOOM && (GRAYSCALE_GLEAM || GRAYSCALE_LUMA)
#undef GRAYSCALE_INTENSITY
#undef GRAYSCALE_GLEAM
#undef GRAYSCALE_LUMINANCE
#undef GRAYSCALE_LUMA
#define GRAYSCALE_LUMINANCE 1
#endif

// Provide a reasonable Blacklevel even if Tint isn't enabled
#if ENABLE_BLACKLEVEL && !ENABLE_TINT
#undef BLACKLEVEL_FLOOR
#define BLACKLEVEL_FLOOR float3(0.05, 0.05, 0.05)
#endif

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
// Sample the average colour of one screen sub-region. Sub-regions form an
// N×N grid where N = BEZEL_GRID. (gx, gy) are integer cell indices in
// [0, N-1]. We average a small fixed pattern of 5 taps inside the cell so
// each region's value is a real spatial average rather than a single texel.
float3 bezelRegionColour(int gx, int gy)
{
  float inv = 1.0 / (float)BEZEL_GRID;
  float2 cellMin = float2((float)gx, (float)gy) * inv;
  float2 cellMid = cellMin + 0.5 * inv;

  float3 acc = shaderTexture.Sample(samplerState, cellMid).rgb * 0.4;

  // 4 taps near the corners of the cell – inset by 25% so we stay inside.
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
  return acc;   // weights sum to 1.0
}

// Bilinearly blend the four nearest sub-region colours so the bezel
// transitions smoothly between regions instead of showing hard cell edges.
// `projUV` is the bezel point projected onto the screen (in [0,1]).
float3 bezelAmbient(float2 projUV)
{
  float N = (float)BEZEL_GRID;

  // Position in "cell-centre" space, where integer values land on cell
  // centres. Subtract 0.5 so that interpolation is around the centres.
  float2 g = projUV * N - 0.5;

  float2 g0 = floor(g);
  float2 t  = saturate(g - g0);

  // Smoothstep gives a softer transition than raw bilinear (matches the
  // user's "edges between regions have some transition" requirement).
  float2 ts = t * t * (3.0 - 2.0 * t);

  // Clamp cell indices to the valid grid range.
  int x0 = (int)clamp(g0.x,        0.0, N - 1.0);
  int y0 = (int)clamp(g0.y,        0.0, N - 1.0);
  int x1 = (int)clamp(g0.x + 1.0,  0.0, N - 1.0);
  int y1 = (int)clamp(g0.y + 1.0,  0.0, N - 1.0);

  float3 c00 = bezelRegionColour(x0, y0);
  float3 c10 = bezelRegionColour(x1, y0);
  float3 c01 = bezelRegionColour(x0, y1);
  float3 c11 = bezelRegionColour(x1, y1);

  float3 cx0 = lerp(c00, c10, ts.x);
  float3 cx1 = lerp(c01, c11, ts.x);
  return lerp(cx0, cx1, ts.y);
}

// Render the plastic shell around the CRT glass. `uv` is the post-curve
// coordinate, where [0,1] is the screen and anything outside is the bezel.
// Just plastic albedo lit by an ambient term derived from the screen –
// no edge glow, no fake reflections, no 3-D shape suggestion.
float4 bezel(float2 uv)
{
  // Bezel point projected onto the screen. Each bezel pixel inherits the
  // ambient colour of the nearest screen sub-region (with smooth bilinear
  // blending between neighbours so transitions are gradual).
  float2 projUV = clamp(uv, 0.0, 1.0);

  float3 ambient = BEZEL_AMBIENT_BASE + bezelAmbient(projUV) * BEZEL_AMBIENT_GAIN;
  float3 shell   = BEZEL_ALBEDO * ambient;

  return float4(saturate(shell), 1.0);
}
#endif



#if ENABLE_BLOOM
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

#if ENABLE_BLACKLEVEL
// Raise each channel to at least BLACKLEVEL_FLOOR so the "black" of the
// tube glows with the phosphor's ambient hue instead of being pitch dark.
// Equivalent to the old  `saturate(c - F) + F`  formulation for c in
// [0,1], but written as a per-channel max so values >1 coming in from
// bloom/brightness are preserved untouched (only the legal range gains a
// floor). The final tonemap is the single global clamp point.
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
#define REFRESHLINE_SWEEP_TIME      6.0
#define REFRESHLINE_IDLE_TIME       1.0
#define REFRESHLINE_DARK_WIDTH      0.05
#define REFRESHLINE_DARK_STRENGTH   0.8
#define REFRESHLINE_BRIGHT_WIDTH    0.002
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

#if ENABLE_SCANLINES
// retro.hlsl
//
// A real CRT shows scanlines as ∪-shaped arcs (concave-up, "smiles"):
// the glass faceplate bulges OUTWARD toward the viewer, so the centre of
// the screen is closer to you than the edges. A horizontal row of
// phosphor, projected onto the viewer's flat field of view, therefore
// has its two ends pushed away (= upward in screen y) while its centre
// stays where it is. The result, per scanline, is:
//
//      left ─╮               ╭─ right        ← ∪ (concave-up)
//             ╰─────────────╯
//              centre lowest
//
// Note: this is the OPPOSITE of what you get from naïvely re-using
// `transformCurve()`'s output as a phase coordinate – that mapping
// already pushes the corners up, so a flat horizontal line sampled in
// curve space appears as ∩ (concave-DOWN). We instead build a dedicated
// "scanline phase" that does the right ∪ correction directly.
//
// Settings:
//   SCANLINE_DARKNESS    depth of the dark trough between bright rows.
//                        0.0 -> rows blend into solid colour (effect off)
//                        0.5 -> classic 50/50 modulation (subtle)
//                        0.7 -> default, clearly visible stripes
//                        1.0 -> rows go to full black between stripes
//   SCANLINE_THICKNESS   shape of the bright row's vertical profile.
//                        Implemented as the exponent on sin^2; the
//                        identity exponent is 1.0.
//                        0.5 -> very fat rows, thin dark gap
//                        1.0 -> default sin^2 profile
//                        2.0 -> thinner bright rows on a wider dark bg
//                        Use this knob to adjust the bright/dark RATIO
//                        without changing how dark the dark part is.
//   SCANLINE_CURVATURE   strength of the ∪ bow, in uv units. Each
//                        scanline becomes a parabola
//                            y = phase + k * (x - 0.5)^2
//                        so this is exactly how high the two corners
//                        rise above the row's centre, in [0,1] uv.
//                        0.00 -> dead-flat horizontal scanlines
//                        0.04 -> default, subtle smile
//                        0.10 -> strong U like a heavily curved CRT
//                        0.00 also restores the old "flat scanlines"
//                        behaviour identically.
#define SCANLINE_DARKNESS    0.4
#define SCANLINE_THICKNESS   0.8
#define SCANLINE_CURVATURE   0.04

// Compute the modulation multiplier for a given vertical phase `y` in uv
// units, where `period` is the height of one bright+dark cycle (also in
// uv units). sin^2 gives the smooth bright-row-with-soft-edges profile;
// raising it to SCANLINE_THICKNESS reshapes how thick the bright row is
// vs. the dark gap, without changing the trough depth.
float scanlineIntensity(float y, float period)
{
  float s = sin(3.14159265 * y / max(period, 1e-5));
  s = s * s;                                    // sin^2 in [0,1]
  s = pow(saturate(s), SCANLINE_THICKNESS);     // reshape thickness
  return lerp(1.0 - SCANLINE_DARKNESS, 1.0, s);
}

// Legacy flat-screen scanlines – kept for callers that explicitly want
// dead-horizontal stripes locked to physical pixel rows. Drives the
// phase from SV_POSITION.y so the pitch is exactly `Scale` pixels.
float3 scanlines(float3 color, float2 pos)
{
  float wave = scanlineIntensity(pos.y, Scale);
  return color * wave;
}

// Curve-aware scanlines that bow into ∪ shape (concave-up), matching how
// a real outward-bulging CRT faceplate displays a horizontal phosphor row.
//
// `uv` here is glass-space uv in [0,1] over the visible glass surface
// (passed in as `glassuv` from main()). We do NOT use `curveuv` because
// the CRT curve already pushes corners outward – feeding that back in
// would double-curve and flip the bow into ∩.
//
// Phase construction:
//     phase(x, y) = y - k * (x - 0.5)^2
// so the "iso-phase" contours – i.e. where one bright stripe sits –
// satisfy   y = phase + k*(x-0.5)^2,  a parabola with the centre LOWEST
// and the two ends rising symmetrically. That's exactly the ∪ we want.
//
// Period is expressed as "one row per `Scale` physical pixels" so the
// stripes match the terminal's cell grid regardless of window size.
float3 scanlinesCurved(float3 color, float2 uv)
{
  float period = Scale / max(Resolution.y, 1.0);
  float dx     = uv.x - 0.5;
  float phase  = uv.y - SCANLINE_CURVATURE * dx * dx;
  float wave   = scanlineIntensity(phase, period);
  return color * wave;
}
// end - retro.hlsl
#endif

#if ENABLE_SHADOWMASK
// Per-pixel RGB stripe mask. `pos` is SV_POSITION (pixel space) so the
// stripes are locked to the physical display – they don't warp with the
// CRT curve or the screen padding, which is how a real phosphor mask
// behaves (it's printed on the inside of the glass, not on the image).
//
// Returns a colour-triplet multiplier in roughly [DIM, BRIGHT]^3. We
// construct it as
//     mask = DIM + (BRIGHT - DIM) * (which channel is "lit" in this column)
// and then lerp toward (1,1,1) by (1 - STRENGTH) so the mask can be
// dialled down without touching the bright/dim knobs.
float3 shadowMask(float2 pos)
{
  // Cell size can collapse to ~0 if Scale is ever tiny; keep a floor.
  float cell = max(SHADOWMASK_CELL, 1.0);

  // Horizontal phase: integer column index inside one R/G/B triad.
  int col = ((int)floor(pos.x / cell)) % 3;
  if (col < 0) col += 3;

  // Slot-mask: every other row shifts the triad by one column so stripes
  // are staggered vertically instead of running as clean verticals.
  #if SHADOWMASK_SLOT
  int row = ((int)floor(pos.y / cell)) % 2;
  if (row < 0) row += 2;
  col = (col + row) % 3;
  #endif

  float3 lit = float3(col == 0, col == 1, col == 2);
  float3 mask = SHADOWMASK_DIM + (SHADOWMASK_BRIGHT - SHADOWMASK_DIM) * lit;
  return lerp(float3(1.0, 1.0, 1.0), mask, SHADOWMASK_STRENGTH);
}
#endif

#if ENABLE_DOTPITCH
// Thin dark lines between adjacent terminal cells. Uses `frac` in cell-
// space so each cell is drawn identically and only the gap between cells
// darkens. Purely multiplicative, cannot produce out-of-range values.
float dotPitch(float2 pos)
{
  float2 f = frac(pos / max(Scale, 1e-5));
  // Distance from the nearest cell boundary, in cell units.
  float dx = min(f.x, 1.0 - f.x);
  float dy = min(f.y, 1.0 - f.y);
  float d  = min(dx, dy);
  // Smoothstep so the edge isn't a razor-sharp aliased line.
  float gap = 1.0 - smoothstep(0.0, DOTPITCH_THICKNESS, d);
  return 1.0 - gap * DOTPITCH_DARKEN;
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
float3 tint(float3 color)
{
	color.rgb *= TINT_COLOR;
	// No saturate: tint is a pure per-channel multiply, so >1 energy from
	// bloom stays >1 on the channels the phosphor keeps, and is zeroed on
	// the channels it filters out. Tonemap will compress as needed.
	return color;
}
#endif

#if ENABLE_GRAIN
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
#define VIGNETTE_START          0.2
#define VIGNETTE_END            1.6
#define VIGNETTE_INTENSITY      0.2
#define VIGNETTE_CURVE          8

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
#define BRIGHTNESS_EXPOSURE     1.5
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
// Curve: Reinhard-with-renormalisation,
//     f(x) = x * (1 + k) / (1 + x * k)
// properties:
//   * f(0)   = 0             blacks stay black
//   * f(1)   = 1             the legal range is untouched (no mid-tone dim)
//   * f'(0)  = 1 + k         slight boost near zero (effectively free extra
//                            contrast in shadows)
//   * f(∞)   = 1 + 1/k       asymptote: larger k = sharper knee, smaller k
//                            = gentler roll that saturates slowly
//
//   TONEMAP_ROLLOFF  strength of the highlight knee. 0 = hard clip (just
//                    saturate), 0.25 = a gentle film-ish shoulder, 1.0 =
//                    very obvious compression that desaturates whites.
//
// Applied per-channel. Applying per-channel rather than on luminance keeps
// the code tiny and, for mostly-saturated terminal colours, looks the
// same; it does cause slight hue shifts on very bright mixed colours,
// which for a CRT aesthetic actually reads as "phosphor saturation" and
// is usually welcome.
#define TONEMAP_ROLLOFF         0.25

float3 tonemap(float3 color)
{
  // Guard against negative values arriving from any additive stage with a
  // negative contribution (e.g. a refresh-line tint computed below 0); the
  // Reinhard formula below is monotonic on [0, ∞) but we want clean behaviour
  // on the whole input range.
  color = max(color, 0.0);

  // Reinhard knee. When TONEMAP_ROLLOFF == 0 this degenerates to the
  // identity (color * 1 / 1), so we can apply it unconditionally – the
  // compiler will fold the constant expression and, for rolloff == 0,
  // the only effective clamp left is the saturate() below. We write it
  // as a runtime expression rather than `#if TONEMAP_ROLLOFF > 0` because
  // HLSL's preprocessor only supports integer constant expressions.
  color = color * (1.0 + TONEMAP_ROLLOFF) / (1.0 + color * TONEMAP_ROLLOFF);

  // Final safety clamp – after the roll-off the values are already within
  // [0, 1 + 1/k] for k>0, but saturate() here makes the contract with the
  // framebuffer explicit and also handles the TONEMAP_ROLLOFF == 0 case.
  return saturate(color);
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
    float C = 0.06;                        // compensation for curve bulge
    float scale = 1.0 + 2.0 * (BEZEL_OUTER_WIDTH - C);
    uv = (uv + C) / (1.0 + 2.0 * C);       // undo the curve bulge range
    uv = uv * scale + (1.0 - scale) * 0.5; // rescale to add bezel of width W
  }

  // Anything outside [0,1] now is the plastic bezel.
  if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0) {
    return bezel(uv);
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
  
  #if ENABLE_SCANLINES
  // Curve-aware scanlines that bow into ∪ shape (concave-up), matching
  // how an outward-bulging CRT faceplate displays a horizontal phosphor
  // row to the viewer. Driven from glass-space uv (in [0,1] over the
  // visible glass) so each stripe is a clean parabola whose centre sits
  // LOWER than its two ends. Pitch is one row per `Scale` pixels.
  color.rgb = scanlinesCurved(color.rgb, glassuv);
  #endif

  #if ENABLE_SHADOWMASK
  // RGB phosphor stripe mask (aperture grille or slot mask). Applied AFTER
  // scanlines so the two structures combine into a full CRT "dot grid"
  // instead of overwriting each other.
  color.rgb *= shadowMask(pos.xy);
  #endif

  #if ENABLE_DOTPITCH
  // Thin dark lines between terminal cells. Purely multiplicative, keeps
  // its effect local to cell boundaries.
  color.rgb *= dotPitch(pos.xy);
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

  #if ENABLE_TONEMAP
  // The one and only place in the chain that maps back into [0,1]. Every
  // earlier stage preserves over-bright energy; here we compress it with
  // a gentle Reinhard knee so exposure > 1, bloom halation and additive
  // effects like refreshLines turn into smooth highlights rather than
  // hard-clipped plateaus.
  color.rgb = tonemap(color.rgb);
  #endif
  
  return color;
//-- Shader goes here --//
}

#if SHADERed
#include "SHADERed/PS-DebugPatch.hlsl"
#include "SHADERed/PS-CoordinatesPatch.hlsl"
#endif
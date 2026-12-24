// FeedTap — Metal pipeline.
//
// Stages:
//   1. uyvyToBGRA     (compute) UYVY input buffer -> BGRA MTLTexture (full res)
//   2. one of         (fragment)
//        peaking      Sobel edge magnitude -> colored overlay
//        zebra        diagonal stripes above IRE threshold
//        falseColor   luma binned in groups of 10 IRE -> palette
//      All sample the BGRA texture from step 1, write to a processed BGRA texture.
//   3. passthrough    (fragment) processed BGRA -> drawable, with aspect-fit scaling
//   4. bgraToUYVY     (compute) processed BGRA -> UYVY buffer for SDI output
//
// All color math uses full-range sRGB-space values (0..1). We treat the DeckLink
// 8-bit YUV stream as BT.709 limited-range on ingest.

#include <metal_stdlib>
using namespace metal;

constant float3 kLumaBT709 = float3(0.2126, 0.7152, 0.0722);

static inline float luma(float3 c) {
    return dot(c, kLumaBT709);
}

static inline float ireFromRgb(float3 c) {
    return luma(c) * 100.0;
}

//===== Vertex pass: fullscreen quad =====
struct VSOut {
    float4 position [[position]];
    float2 uv;
};

vertex VSOut fsq_vertex(uint vid [[vertex_id]]) {
    // Two triangles covering NDC. Standard trick.
    float2 pos[4] = {
        float2(-1, -1),
        float2( 1, -1),
        float2(-1,  1),
        float2( 1,  1)
    };
    float2 uv[4] = {
        float2(0, 1),
        float2(1, 1),
        float2(0, 0),
        float2(1, 0)
    };
    VSOut o;
    o.position = float4(pos[vid], 0, 1);
    o.uv = uv[vid];
    return o;
}

//===== Passthrough fragment (preview blit) =====
fragment float4 passthrough_fragment(VSOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]])
{
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    return float4(src.sample(s, in.uv).rgb, 1.0);
}

//===== Y-flipped passthrough =====
// Used when copying Syphon textures into sourceTexture. The vast majority of
// Syphon publishers are OpenGL-origin (bottom-left), so their IOSurface is
// upside-down relative to Metal's top-left convention. Flipping V on ingest
// lets the rest of the pipeline treat all inputs as top-left.
fragment float4 passthrough_flipy_fragment(VSOut in [[stage_in]],
                                           texture2d<float> src [[texture(0)]])
{
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    return float4(src.sample(s, float2(in.uv.x, 1.0 - in.uv.y)).rgb, 1.0);
}

//===== Compute: UYVY -> BGRA =====
// UYVY layout per 4 bytes: U Y0 V Y1 -> 2 pixels. Dispatch (width/2 × height) threads.
// The input buffer is treated as `device uchar4*` with one element per 2 pixels.
kernel void uyvy_to_bgra(device const uchar4 *src [[buffer(0)]],
                         texture2d<float, access::write> dst [[texture(0)]],
                         constant uint2 &dims [[buffer(1)]], // (dstWidth, dstHeight)
                         uint2 gid [[thread_position_in_grid]])
{
    uint w = dims.x;
    uint h = dims.y;
    if (gid.x * 2 >= w || gid.y >= h) return;

    uint idx = gid.y * (w / 2) + gid.x;
    uchar4 p = src[idx]; // (U, Y0, V, Y1)

    float u  = (float(p.x) - 128.0);
    float y0 = (float(p.y) -  16.0);
    float v  = (float(p.z) - 128.0);
    float y1 = (float(p.w) -  16.0);

    // BT.709 limited-range -> full-range RGB.
    float c0 = 1.1644 * y0;
    float c1 = 1.1644 * y1;
    float3 rgb0 = float3(c0 + 1.7927 * v,
                         c0 - 0.2132 * u - 0.5329 * v,
                         c0 + 2.1124 * u) / 255.0;
    float3 rgb1 = float3(c1 + 1.7927 * v,
                         c1 - 0.2132 * u - 0.5329 * v,
                         c1 + 2.1124 * u) / 255.0;

    dst.write(float4(rgb0, 1.0), uint2(gid.x * 2,     gid.y));
    dst.write(float4(rgb1, 1.0), uint2(gid.x * 2 + 1, gid.y));
}

//===== Compute: BGRA -> UYVY (for SDI output) =====
kernel void bgra_to_uyvy(texture2d<float, access::read> src [[texture(0)]],
                         device uchar4 *dst [[buffer(0)]],
                         constant uint2 &dims [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]])
{
    uint w = dims.x;
    uint h = dims.y;
    if (gid.x * 2 >= w || gid.y >= h) return;

    float3 c0 = src.read(uint2(gid.x * 2,     gid.y)).rgb;
    float3 c1 = src.read(uint2(gid.x * 2 + 1, gid.y)).rgb;

    // Full-range RGB -> BT.709 limited-range YCbCr.
    float y0 = clamp(16.0 + (0.1826 * c0.r + 0.6142 * c0.g + 0.0620 * c0.b) * 255.0, 0.0, 255.0);
    float y1 = clamp(16.0 + (0.1826 * c1.r + 0.6142 * c1.g + 0.0620 * c1.b) * 255.0, 0.0, 255.0);
    float3 avg = (c0 + c1) * 0.5;
    float u  = clamp(128.0 + (-0.1006 * avg.r - 0.3386 * avg.g + 0.4392 * avg.b) * 255.0, 0.0, 255.0);
    float v  = clamp(128.0 + ( 0.4392 * avg.r - 0.3989 * avg.g - 0.0403 * avg.b) * 255.0, 0.0, 255.0);

    uint idx = gid.y * (w / 2) + gid.x;
    dst[idx] = uchar4(uchar(u), uchar(y0), uchar(v), uchar(y1));
}

//===== Focus peaking =====
struct PeakingParams {
    float sensitivity; // 0..1000
    float bgBright;    // 0..1
    uint  blackWhite;  // 0 or 1
    uint  _pad;
    float3 peakColor;  // sRGB 0..1
};

fragment float4 peaking_fragment(VSOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 constant PeakingParams &p [[buffer(0)]])
{
    constexpr sampler s(address::clamp_to_edge, filter::nearest);
    float2 texSize = float2(src.get_width(), src.get_height());
    float2 px = 1.0 / texSize;

    float tl = luma(src.sample(s, in.uv + float2(-px.x, -px.y)).rgb);
    float t  = luma(src.sample(s, in.uv + float2( 0.0,  -px.y)).rgb);
    float tr = luma(src.sample(s, in.uv + float2( px.x, -px.y)).rgb);
    float l  = luma(src.sample(s, in.uv + float2(-px.x,  0.0)).rgb);
    float r  = luma(src.sample(s, in.uv + float2( px.x,  0.0)).rgb);
    float bl = luma(src.sample(s, in.uv + float2(-px.x,  px.y)).rgb);
    float b  = luma(src.sample(s, in.uv + float2( 0.0,   px.y)).rgb);
    float br = luma(src.sample(s, in.uv + float2( px.x,  px.y)).rgb);

    float gx = -tl - 2.0*l - bl + tr + 2.0*r + br;
    float gy = -tl - 2.0*t - tr + bl + 2.0*b + br;
    float mag = sqrt(gx*gx + gy*gy);

    float3 base = src.sample(s, in.uv).rgb;
    if (p.blackWhite == 1) {
        float g = luma(base);
        base = float3(g);
    }
    base *= p.bgBright;

    // Sensitivity is 0.0..1.0. 0 = fully off.
    if (p.sensitivity < 0.001) return float4(base, 1.0);

    // Quadratic-exponent mapping. The bottom half of the slider is used for
    // "gentle" sensitivity (threshold stays high; almost nothing peaks on
    // normal video), and the top half ramps quickly into "aggressive" land.
    // Slider 0.5 lands on "visible, hard edges only" (threshold 0.406).
    //   threshold(sens) = 3.0 * exp(-8 * sens * sens)
    //     sens 0.00 -> 3.000  (off)
    //     sens 0.03 -> 2.978  (nothing)
    //     sens 0.10 -> 2.761
    //     sens 0.20 -> 2.246
    //     sens 0.30 -> 1.564
    //     sens 0.40 -> 0.898
    //     sens 0.50 -> 0.406  (visible — hard edges only)
    //     sens 0.60 -> 0.1489
    //     sens 0.70 -> 0.0445  (aggressive)
    //     sens 0.80 -> 0.01081
    //     sens 0.90 -> 0.00213
    //     sens 1.00 -> 0.00101 (maximum)
    float sens = clamp(p.sensitivity, 0.0, 1.0);
    float threshold = 3.0 * exp(-8.0 * sens * sens);
    float peak = smoothstep(threshold, threshold * 1.4, mag);
    return float4(mix(base, p.peakColor, peak), 1.0);
}

//===== Zebra =====
struct ZebraParams {
    float threshold;  // IRE -20..120
    float bgBright;   // 0..1
    float time;       // seconds, for animated stripes
    uint  blackWhite; // 0 or 1 — desaturate the background
    uint2 resolution; // in pixels
};

fragment float4 zebra_fragment(VSOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               constant ZebraParams &p [[buffer(0)]])
{
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float3 c = src.sample(s, in.uv).rgb;
    float iVal = ireFromRgb(c);
    float3 base = c;
    if (p.blackWhite == 1) { base = float3(luma(c)); }
    base *= p.bgBright;

    if (iVal >= p.threshold) {
        float2 px = in.uv * float2(p.resolution);
        float m = fmod(px.x + px.y + p.time * 24.0, 16.0);
        float stripe = step(8.0, m);
        float3 zebra = mix(float3(0.0), float3(1.0), stripe);
        return float4(mix(base, zebra, 0.85), 1.0);
    }
    return float4(base, 1.0);
}

//===== False color =====
// 13 bins: [<=-11, -10..-1, 0..9, 10..19, ..., 80..89, 90..99, >=100]
struct FalseColorParams {
    float3 bins[13];
};

fragment float4 falsecolor_fragment(VSOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    constant FalseColorParams &p [[buffer(0)]])
{
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float3 c = src.sample(s, in.uv).rgb;
    float iVal = ireFromRgb(c);
    // Bin index: iVal in [-10,0) -> 1; iVal in [0,10) -> 2; ...; iVal in [90,100) -> 11.
    // Below -10 -> 0; at/above 100 -> 12.
    int idx = int(clamp(floor(iVal / 10.0) + 2.0, 0.0, 12.0));
    return float4(p.bins[idx], 1.0);
}

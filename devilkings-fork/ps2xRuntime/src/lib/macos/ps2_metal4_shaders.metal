// LOCAL PATCH (macOS Metal 4): Native MSL shaders for Shinobi (PS2) Recomp presentation,
// AMD FidelityFX CAS sharpening, FXAA, Scanlines, CRT curvature/phosphor triads, IMAX subtitle max-blending,
// and 4-pass optical-flow frame generation (replacing OpenGL 3.3 GLSL in ps2_runtime.cpp and ps2_framegen.cpp).
#include <metal_stdlib>
using namespace metal;

struct PresentUniforms
{
    float4 srcRectUv;     // xy = origin UV, zw = size UV
    float4 dstRectNdc;    // xy = min NDC (-1..1), zw = max NDC (-1..1)
    float2 textureSize;
    float2 pictureUv;
    float2 screenStep;
    float sharpen;
    float dimAlpha;
    int mode;             // 0 plain, 1 scanlines, 2 CRT
    int fxaa;
    int useBilinear;
    int isSubtitlePass;
    float2 movieTexSize;  // native PS2 movie grid in full-frame UV space (640 x 448)
    int isMovie;
    int pad0;
};

struct VertexOut
{
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut shinobi_present_vs(uint vid [[vertex_id]],
                                    constant PresentUniforms &u [[buffer(0)]])
{
    // Full-quad triangle strip (4 vertices: 0=BL, 1=BR, 2=TL, 3=TR)
    constexpr float2 kQuad[4] = {
        float2(0.0f, 1.0f),
        float2(1.0f, 1.0f),
        float2(0.0f, 0.0f),
        float2(1.0f, 0.0f)
    };
    const float2 q = kQuad[vid & 3u];
    VertexOut out;
    out.position = float4(mix(u.dstRectNdc.x, u.dstRectNdc.z, q.x),
                          mix(u.dstRectNdc.y, u.dstRectNdc.w, 1.0f - q.y),
                          0.0f, 1.0f);
    out.uv = u.srcRectUv.xy + q * u.srcRectUv.zw;
    return out;
}

static inline float luma(float3 c)
{
    return dot(c, float3(0.299f, 0.587f, 0.114f));
}

static inline float3 sampleTex(texture2d<float> tex, sampler s, float2 uv)
{
    return tex.sample(s, uv).rgb;
}

// Contrast Adaptive Sharpening (after AMD FidelityFX CAS, MIT)
static inline float3 casSharpen(texture2d<float> tex, sampler s, float2 uv, float3 c, float2 step, float sharpen)
{
    float3 n = sampleTex(tex, s, uv + float2(0.0f, -step.y));
    float3 b = sampleTex(tex, s, uv + float2(0.0f,  step.y));
    float3 e = sampleTex(tex, s, uv + float2( step.x, 0.0f));
    float3 w = sampleTex(tex, s, uv + float2(-step.x, 0.0f));
    float3 mn = min(c, min(min(n, b), min(e, w)));
    float3 mx = max(c, max(max(n, b), max(e, w)));
    float3 amp = sqrt(clamp(min(mn, 1.0f - mx) / max(mx, float3(1.0f / 255.0f)), 0.0f, 1.0f));
    float3 weight = amp * (-1.0f / mix(8.0f, 5.0f, sharpen));
    return clamp((c + (n + b + e + w) * weight) / (1.0f + 4.0f * weight), 0.0f, 1.0f);
}

static inline float3 fxaaSample(texture2d<float> tex, sampler s, float2 uv, float2 texSize)
{
    float2 px = 1.0f / max(texSize, float2(1.0f));
    float3 nw = sampleTex(tex, s, uv + float2(-1.0f, -1.0f) * px);
    float3 ne = sampleTex(tex, s, uv + float2( 1.0f, -1.0f) * px);
    float3 sw = sampleTex(tex, s, uv + float2(-1.0f,  1.0f) * px);
    float3 se = sampleTex(tex, s, uv + float2( 1.0f,  1.0f) * px);
    float3 m  = sampleTex(tex, s, uv);
    float lnw = luma(nw), lne = luma(ne), lsw = luma(sw), lse = luma(se), lm = luma(m);
    float lmin = min(lm, min(min(lnw, lne), min(lsw, lse)));
    float lmax = max(lm, max(max(lnw, lne), max(lsw, lse)));
    float2 dir = float2(-((lnw + lne) - (lsw + lse)), (lnw + lsw) - (lne + lse));
    float reduce = max((lnw + lne + lsw + lse) * 0.03125f, 1.0f / 128.0f);
    float scale = 1.0f / (min(abs(dir.x), abs(dir.y)) + reduce);
    dir = clamp(dir * scale, float2(-8.0f), float2(8.0f)) * px;
    float3 a = 0.5f * (sampleTex(tex, s, uv + dir * (1.0f / 3.0f - 0.5f)) +
                       sampleTex(tex, s, uv + dir * (2.0f / 3.0f - 0.5f)));
    float3 b = a * 0.5f + 0.25f * (sampleTex(tex, s, uv - dir * 0.5f) +
                                   sampleTex(tex, s, uv + dir * 0.5f));
    float lb = luma(b);
    return (lb < lmin || lb > lmax) ? a : b;
}

// Fast ringing-clamped 5-tap Catmull-Rom bicubic upscaler evaluated in native movie texel space
// (recovering clean source texel centers and avoiding black-bar edge bleed).
static inline float3 sampleMovieBicubic(texture2d<float> tex, sampler s, float2 uv, float2 movieTexSize, float4 srcRectUv)
{
    float2 invTex = 1.0f / max(movieTexSize, float2(1.0f));
    float2 uvMin = srcRectUv.xy + 0.5f * invTex;
    float2 uvMax = srcRectUv.xy + srcRectUv.zw - 0.5f * invTex;
    float2 samplePos = clamp(uv, uvMin, uvMax) * movieTexSize;
    float2 texPos1 = floor(samplePos - 0.5f) + 0.5f;
    float2 f = samplePos - texPos1;

    float2 w0 = f * (-0.5f + f * (1.0f - 0.5f * f));
    float2 w1 = 1.0f + f * f * (-2.5f + 1.5f * f);
    float2 w2 = f * (0.5f + f * (2.0f - 1.5f * f));
    float2 w3 = f * f * (-0.5f + 0.5f * f);

    float2 w12 = w1 + w2;
    float2 offset12 = w2 / max(w12, float2(1e-5f));

    float2 tc0 = clamp((texPos1 - 1.0f) * invTex, uvMin, uvMax);
    float2 tc3 = clamp((texPos1 + 2.0f) * invTex, uvMin, uvMax);
    float2 tc12 = clamp((texPos1 + offset12) * invTex, uvMin, uvMax);

    float3 s0 = sampleTex(tex, s, float2(tc12.x, tc0.y));
    float3 s1 = sampleTex(tex, s, float2(tc0.x, tc12.y));
    float3 s2 = sampleTex(tex, s, float2(tc12.x, tc12.y));
    float3 s3 = sampleTex(tex, s, float2(tc3.x, tc12.y));
    float3 s4 = sampleTex(tex, s, float2(tc12.x, tc3.y));

    float cw0 = w12.x * w0.y;
    float cw1 = w0.x * w12.y;
    float cw2 = w12.x * w12.y;
    float cw3 = w3.x * w12.y;
    float cw4 = w12.x * w3.y;
    float3 bicubic = (s0 * cw0 + s1 * cw1 + s2 * cw2 + s3 * cw3 + s4 * cw4) /
                     max(cw0 + cw1 + cw2 + cw3 + cw4, 1e-5f);

    // Clamp to the local 4-neighbor envelope to eliminate ringing halos around high-contrast edges.
    float3 mn = min(s2, min(min(s0, s4), min(s1, s3)));
    float3 mx = max(s2, max(max(s0, s4), max(s1, s3)));
    return clamp(bicubic, mn, mx);
}

static inline float3 casSharpenClamped(texture2d<float> tex, sampler s, float2 uv, float3 c,
                                       float2 step, float sharpen, float2 uvMin, float2 uvMax)
{
    float3 n = sampleTex(tex, s, clamp(uv + float2(0.0f, -step.y), uvMin, uvMax));
    float3 b = sampleTex(tex, s, clamp(uv + float2(0.0f,  step.y), uvMin, uvMax));
    float3 e = sampleTex(tex, s, clamp(uv + float2( step.x, 0.0f), uvMin, uvMax));
    float3 w = sampleTex(tex, s, clamp(uv + float2(-step.x, 0.0f), uvMin, uvMax));
    float3 mn = min(c, min(min(n, b), min(e, w)));
    float3 mx = max(c, max(max(n, b), max(e, w)));
    float3 amp = sqrt(clamp(min(mn, 1.0f - mx) / max(mx, float3(1.0f / 255.0f)), 0.0f, 1.0f));
    float3 weight = amp * (-1.0f / mix(8.0f, 4.5f, sharpen));
    return clamp((c + (n + b + e + w) * weight) / (1.0f + 4.0f * weight), mn, mx);
}

fragment float4 shinobi_present_fs(VertexOut in [[stage_in]],
                                   constant PresentUniforms &u [[buffer(0)]],
                                   texture2d<float> srcTex [[texture(0)]],
                                   sampler linSampler [[sampler(0)]],
                                   sampler ptSampler [[sampler(1)]])
{
    sampler s = u.useBilinear ? linSampler : ptSampler;
    if (u.isSubtitlePass != 0)
    {
        float3 sub = sampleTex(srcTex, linSampler, in.uv);
        return float4(sub, 1.0f);
    }

    float2 uv = in.uv;
    float shade = 1.0f;
    if (u.mode == 2)
    {
        float2 n = uv / max(u.pictureUv, float2(1e-4f)) * 2.0f - 1.0f;
        n *= 1.0f + 0.035f * dot(n.yx, n.yx);
        if (abs(n.x) > 1.0f || abs(n.y) > 1.0f)
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        uv = (n * 0.5f + 0.5f) * u.pictureUv;
        shade *= clamp(1.0f - 0.25f * dot(n * n, n * n), 0.0f, 1.0f);
    }

    float3 color;
    if (u.isMovie != 0 && u.useBilinear != 0)
    {
        float2 invMovie = 1.0f / max(u.movieTexSize, float2(1.0f));
        float2 uvMin = u.srcRectUv.xy + 0.5f * invMovie;
        float2 uvMax = u.srcRectUv.xy + u.srcRectUv.zw - 0.5f * invMovie;
        color = sampleMovieBicubic(srcTex, linSampler, uv, u.movieTexSize, u.srcRectUv);
        // Source-texel Contrast Adaptive Sharpening so 640x320 FMVs look noticeably crispier without halos.
        float movieSharp = max(u.sharpen, 0.55f);
        color = casSharpenClamped(srcTex, linSampler, uv, color, 0.75f * invMovie, movieSharp, uvMin, uvMax);
    }
    else
    {
        color = (u.fxaa != 0) ? fxaaSample(srcTex, linSampler, uv, u.textureSize)
                              : sampleTex(srcTex, s, uv);
        if (u.sharpen > 0.0f)
            color = casSharpen(srcTex, linSampler, uv, color, u.screenStep, u.sharpen);
    }

    if (u.mode >= 1)
    {
        float line = fract(uv.y * u.textureSize.y);
        shade *= mix(0.62f, 1.0f, smoothstep(0.0f, 0.35f, line) * smoothstep(1.0f, 0.65f, line));
        color *= 1.08f;
    }
    if (u.mode == 2)
    {
        int column = int(fmod(in.position.x, 3.0f));
        float3 mask = (column == 0) ? float3(1.0f, 0.82f, 0.82f)
                    : (column == 1) ? float3(0.82f, 1.0f, 0.82f)
                                    : float3(0.82f, 0.82f, 1.0f);
        color *= mask * 1.12f;
    }

    color *= shade * (1.0f - u.dimAlpha);
    return float4(color, 1.0f);
}

// Premultiplied-alpha 2D Retina HUD overlay (FPS stats, room code, hotkey toast)
fragment float4 shinobi_overlay_fs(VertexOut in [[stage_in]],
                                   texture2d<float> overlayTex [[texture(0)]],
                                   sampler linSampler [[sampler(0)]])
{
    return overlayTex.sample(linSampler, in.uv);
}

// ---- Optical-flow frame generation compute kernels (Metal 4 compute pipeline) ----

struct FlowSearchUniforms
{
    float2 outSize;
    float2 fullSize;
    int hasCoarse;
    int radius;
    float levelScale;
    float pad;
};

struct FlowInterpUniforms
{
    float2 outSize;
    float t;
    float pad;
};

kernel void shinobi_fg_downsample(texture2d<float, access::sample> src [[texture(0)]],
                                  texture2d<float, access::write> dst [[texture(1)]],
                                  uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height())
        return;
    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    dst.write(float4(src.sample(lin, uv).rgb, 1.0f), gid);
}

static inline float fgCost(texture2d<float, access::sample> lumaA,
                           texture2d<float, access::sample> lumaB,
                           float2 uv, float2 v, float2 outSize, float2 fullSize)
{
    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    float2 px = 1.0f / outSize;
    float2 off = v / fullSize;
    float s = 0.0f;
    for (int j = -1; j <= 1; ++j)
    {
        for (int i = -1; i <= 1; ++i)
        {
            float2 p = uv + float2(i, j) * px;
            float3 d = abs(lumaB.sample(lin, p).rgb - lumaA.sample(lin, p + off).rgb);
            s += (d.r + d.g + d.b) * (1.0f / 3.0f);
        }
    }
    return s;
}

kernel void shinobi_fg_search(texture2d<float, access::sample> lumaA [[texture(0)]],
                              texture2d<float, access::sample> lumaB [[texture(1)]],
                              texture2d<float, access::sample> coarse [[texture(2)]],
                              texture2d<float, access::write> flowOut [[texture(3)]],
                              constant FlowSearchUniforms &u [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= flowOut.get_width() || gid.y >= flowOut.get_height())
        return;
    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / u.outSize;
    float2 start = float2(0.0f);
    float2 cand[5];
    int n = 1;
    cand[0] = float2(0.0f);
    if (u.hasCoarse != 0)
    {
        float2 cpx = 1.0f / u.outSize;
        start = coarse.sample(lin, uv).xy;
        cand[1] = coarse.sample(lin, uv + float2(cpx.x * 2.0f, 0.0f)).xy;
        cand[2] = coarse.sample(lin, uv - float2(cpx.x * 2.0f, 0.0f)).xy;
        cand[3] = coarse.sample(lin, uv + float2(0.0f, cpx.y * 2.0f)).xy;
        cand[4] = coarse.sample(lin, uv - float2(0.0f, cpx.y * 2.0f)).xy;
        n = 5;
    }
    float2 best = start;
    float bestCost = fgCost(lumaA, lumaB, uv, start, u.outSize, u.fullSize);
    for (int k = 0; k < n; ++k)
    {
        float c = fgCost(lumaA, lumaB, uv, cand[k], u.outSize, u.fullSize) +
                  0.002f * length(cand[k] - start) / u.levelScale;
        if (c < bestCost) { bestCost = c; best = cand[k]; }
    }
    float2 centre = best;
    for (int j = -u.radius; j <= u.radius; ++j)
    {
        for (int i = -u.radius; i <= u.radius; ++i)
        {
            if (i == 0 && j == 0) continue;
            float2 v = centre + float2(i, j) * u.levelScale;
            float c = fgCost(lumaA, lumaB, uv, v, u.outSize, u.fullSize) +
                      0.002f * length(v - start) / u.levelScale;
            if (c < bestCost) { bestCost = c; best = v; }
        }
    }
    flowOut.write(float4(best, bestCost, 1.0f), gid);
}

kernel void shinobi_fg_interp(texture2d<float, access::sample> frameA [[texture(0)]],
                              texture2d<float, access::sample> frameB [[texture(1)]],
                              texture2d<float, access::sample> flow [[texture(2)]],
                              texture2d<float, access::write> outTex [[texture(3)]],
                              constant FlowInterpUniforms &u [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height())
        return;
    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    float2 q = (float2(gid) + 0.5f) / u.outSize;
    float2 px = 1.0f / u.outSize;
    // Keep stationary HUD pixels crisp without ghosting (matches ps2_framegen.cpp).
    float still = 0.0f;
    still += length(frameA.sample(lin, q).rgb - frameB.sample(lin, q).rgb);
    still += length(frameA.sample(lin, q + float2(px.x, 0.0f)).rgb - frameB.sample(lin, q + float2(px.x, 0.0f)).rgb);
    still += length(frameA.sample(lin, q - float2(px.x, 0.0f)).rgb - frameB.sample(lin, q - float2(px.x, 0.0f)).rgb);
    still += length(frameA.sample(lin, q + float2(0.0f, px.y)).rgb - frameB.sample(lin, q + float2(0.0f, px.y)).rgb);
    still += length(frameA.sample(lin, q - float2(0.0f, px.y)).rgb - frameB.sample(lin, q - float2(0.0f, px.y)).rgb);
    if (still < 0.05f)
    {
        outTex.write(float4(frameB.sample(lin, q).rgb, 1.0f), gid);
        return;
    }
    float2 v = flow.sample(lin, q).xy;
    float3 a = frameA.sample(lin, q + u.t * v * px).rgb;
    float3 b = frameB.sample(lin, q - (1.0f - u.t) * v * px).rgb;
    float diff = length(a - b);
    float3 result = (diff > 0.25f) ? ((u.t < 0.5f) ? a : b) : mix(a, b, u.t);
    outTex.write(float4(result, 1.0f), gid);
}

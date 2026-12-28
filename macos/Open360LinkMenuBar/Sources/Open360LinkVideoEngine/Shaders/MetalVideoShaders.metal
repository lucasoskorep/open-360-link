#include <metal_stdlib>
using namespace metal;

constant sampler linearClampSampler(coord::normalized, address::clamp_to_edge, filter::linear);
constant sampler linearClampPixelSampler(coord::pixel, address::clamp_to_edge, filter::linear);

struct TemporalEMAParams {
    float staticWeight;
    float motionWeight;
    float lowMotionThreshold;
    float highMotionThreshold;
    uint reset;
};

struct SpillParams {
    float strength;
    int radius;
    float lowThreshold;
    float highThreshold;
};

struct BlurParams {
    int radius;
    float sigma;
};

struct BokehParams {
    float maxRadius;
    float focusDepth;
    float focalRange;
    float specularBoost;
    int sampleCount;
    float hasDepth;
};

struct CompositeParams {
    float rimLightStrength;
    uint hasBackdrop;
};

struct DenoiseParams {
    float strength;
    float spatialSigma;
    float rangeSigma;
    float motionThreshold;
    uint reset;
};

struct SkinSmoothParams {
    float strength;
    float spatialSigma;
    float rangeSigma;
    uint hasFaceMask;
};

struct SharpenParams {
    float amount;
    float clampLimit;
};

struct LUTParams {
    float3 domainMin;
    float3 domainMax;
    float size;
    float intensity;
};

struct ScaleParams {
    uint srcWidth;
    uint srcHeight;
    uint dstWidth;
    uint dstHeight;
};

struct ABComparisonParams {
    int mode;       // 0=processed, 1=splitRawVsProcessed, 2=dualModelAB, 3=alphaMatte, 4=edgeFringeHeatmap
    float splitX;   // normalized 0..1
    float dividerWidthPx;
};

struct HybridFuseParams {
    int dilateRadiusPx;
    float gateLow;
    float gateHigh;
    float interiorRescue;
    float interiorLow;
    float interiorHigh;
};

struct TensorPackParams {
    uint width;
    uint height;
};

struct TrailUpdateParams {
    float decay;
    uint reset;
};

struct CreativeFXParams {
    int mode;          // 0=off, 1=neonFringeTrail, 2=silhouetteEcho, 3=rgbMotionSplit
    int palette;       // 0=cyberpunk, 1=cyanPink, 2=goldFire, 3=thermal, 4=matrix, 5=vaporwave
    int backdropMode;  // 0=darkVoid, 1=keepBackground, 2=transparentAlpha
    float outlineWidthPx;
    float glowStrength;
    float audioPulse;  // 0..1 live mic/music beat envelope
};

struct BehindOverlayParams {
    float opacity;     // 0..1
};

struct TransparentOutputParams {
    uint preserveAlphaFromMask; // 1 = multiply/attach maskTex alpha when FX is off
    uint premultiply;           // 1 = premultiply RGB by alpha for Syphon/OBS compositing
};

inline float bt709Luma(float3 rgb) {
    return dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
}

inline float3 videoRangeYCbCrBT709ToRGB(float yRaw, float cbRaw, float crRaw) {
    float y = (yRaw - 16.0f / 255.0f) * (255.0f / 219.0f);
    float cb = (cbRaw - 128.0f / 255.0f) * (255.0f / 224.0f);
    float cr = (crRaw - 128.0f / 255.0f) * (255.0f / 224.0f);
    float r = y + 1.5748f * cr;
    float g = y - 0.187324f * cb - 0.468124f * cr;
    float b = y + 1.8556f * cb;
    return clamp(float3(r, g, b), 0.0f, 1.0f);
}

// ---------------------------------------------------------------------------
// 1. Color Conversion Kernels
// ---------------------------------------------------------------------------

// 420v: Bi-planar video-range BT.709 (Y plane r8Unorm, UV plane rg8Unorm) -> RGBA
kernel void ycbcrBiPlanarBT709ToRGBA(
    texture2d<float, access::read> yTex [[texture(0)]],
    texture2d<float, access::sample> uvTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float y = yTex.read(gid).r;
    float2 uvCoord = (float2(gid) + 0.5f) / float2(w, h);
    float2 cbcr = uvTex.sample(linearClampSampler, uvCoord).rg;
    float3 rgb = videoRangeYCbCrBT709ToRGB(y, cbcr.x, cbcr.y);
    outTex.write(float4(rgb, 1.0f), gid);
}

// 2vuy: Packed UYVY (Cb, Y0, Cr, Y1) stored in rgba8Unorm of width (W/2) -> RGBA
kernel void ycbcr422BT709ToRGBA(
    texture2d<float, access::read> packedUYVY [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    uint pairX = min(gid.x >> 1, packedUYVY.get_width() - 1);
    float4 uyvy = packedUYVY.read(uint2(pairX, gid.y));
    float cb = uyvy.r;
    float cr = uyvy.b;
    float y = ((gid.x & 1u) == 0u) ? uyvy.g : uyvy.a;
    float3 rgb = videoRangeYCbCrBT709ToRGB(y, cb, cr);
    outTex.write(float4(rgb, 1.0f), gid);
}

// BGRA (already swizzled to RGBA by Metal when bound as bgra8Unorm) -> RGBA working texture
kernel void bgraPassthroughToRGBA(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float4 c = srcTex.read(gid);
    outTex.write(float4(c.rgb, 1.0f), gid);
}

// Bilinear resize helper (e.g. upsampling matting alpha to full frame or fitting backdrops)
kernel void bilinearResizeRGBA(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    outTex.write(srcTex.sample(linearClampSampler, uv), gid);
}

// Copy RGBA -> BGRA pixel buffer texture
kernel void rgbaToBGRAOutput(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float4 c = clamp(srcTex.read(gid), 0.0f, 1.0f);
    outTex.write(float4(c.rgb, 1.0f), gid);
}

// Pack bilinearly-sampled RGBA texture into contiguous planar NCHW Float32 [0..1]
kernel void rgbaTexToNCHWFloat32(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    device float* dstNCHW [[buffer(0)]],
    constant TensorPackParams& params [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= params.width || gid.y >= params.height) return;
    float2 uv = (float2(gid) + 0.5f) / float2(params.width, params.height);
    float3 rgb = clamp(srcTex.sample(linearClampSampler, uv).rgb, 0.0f, 1.0f);
    uint plane = params.width * params.height;
    uint idx = gid.y * params.width + gid.x;
    dstNCHW[idx] = rgb.r;
    dstNCHW[plane + idx] = rgb.g;
    dstNCHW[2u * plane + idx] = rgb.b;
}

// Pack bilinearly-sampled RGBA texture into contiguous planar NCHW Float16 [0..1]
kernel void rgbaTexToNCHWFloat16(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    device half* dstNCHW [[buffer(0)]],
    constant TensorPackParams& params [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= params.width || gid.y >= params.height) return;
    float2 uv = (float2(gid) + 0.5f) / float2(params.width, params.height);
    half3 rgb = half3(clamp(srcTex.sample(linearClampSampler, uv).rgb, 0.0f, 1.0f));
    uint plane = params.width * params.height;
    uint idx = gid.y * params.width + gid.x;
    dstNCHW[idx] = rgb.r;
    dstNCHW[plane + idx] = rgb.g;
    dstNCHW[2u * plane + idx] = rgb.b;
}

// GPU bilinear downscale into IOSurface BGRA CVPixelBuffer (e.g. 640x360 Vision-FG staging)
kernel void rgbaToBGRADownscale(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float3 rgb = clamp(srcTex.sample(linearClampSampler, uv).rgb, 0.0f, 1.0f);
    outTex.write(float4(rgb, 1.0f), gid);
}

// Background-only 2x downsample for zero-bleed half-res Gaussian blur
kernel void maskedDownsample2x(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::read> alphaTex [[texture(1)]],
    texture2d<float, access::write> outRGB [[texture(2)]],
    texture2d<float, access::write> outAlpha [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint outW = outRGB.get_width();
    uint outH = outRGB.get_height();
    if (gid.x >= outW || gid.y >= outH) return;
    uint srcW = srcTex.get_width();
    uint srcH = srcTex.get_height();
    uint2 base = gid * 2u;

    float3 bgSum = float3(0.0f);
    float bgW = 0.0f;
    float maxAlpha = 0.0f;
    float3 fallbackSum = float3(0.0f);

    for (uint dy = 0; dy < 2; ++dy) {
        uint sy = min(base.y + dy, srcH - 1u);
        for (uint dx = 0; dx < 2; ++dx) {
            uint sx = min(base.x + dx, srcW - 1u);
            float3 c = srcTex.read(uint2(sx, sy)).rgb;
            float a = clamp(alphaTex.read(uint2(sx, sy)).r, 0.0f, 1.0f);
            float wBg = 1.0f - a;
            bgSum += c * wBg;
            bgW += wBg;
            maxAlpha = max(maxAlpha, a);
            fallbackSum += c;
        }
    }

    float3 outC = (bgW > 1e-4f) ? (bgSum / bgW) : (fallbackSum * 0.25f);
    float outA = (bgW > 1e-4f) ? (1.0f - bgW * 0.25f) : maxAlpha;
    outRGB.write(float4(clamp(outC, 0.0f, 1.0f), 1.0f), gid);
    outAlpha.write(float4(clamp(outA, 0.0f, 1.0f), 0.0f, 0.0f, 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 2. Motion-Adaptive Temporal EMA (Alpha Matte Stabilization)
// ---------------------------------------------------------------------------

kernel void motionAdaptiveTemporalEMA(
    texture2d<float, access::read> alphaCur [[texture(0)]],
    texture2d<float, access::read> alphaPrev [[texture(1)]],
    texture2d<float, access::read> rgbaCur [[texture(2)]],
    texture2d<float, access::read> rgbaPrev [[texture(3)]],
    texture2d<float, access::write> alphaOut [[texture(4)]],
    constant TemporalEMAParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = alphaOut.get_width();
    uint h = alphaOut.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float aCur = clamp(alphaCur.read(gid).r, 0.0f, 1.0f);
    if (params.reset != 0u) {
        alphaOut.write(float4(aCur, 0.0f, 0.0f, 1.0f), gid);
        return;
    }

    float aPrev = clamp(alphaPrev.read(gid).r, 0.0f, 1.0f);
    float lumaCur = bt709Luma(rgbaCur.read(gid).rgb);
    float lumaPrev = bt709Luma(rgbaPrev.read(gid).rgb);
    float lumaDelta = abs(lumaCur - lumaPrev);

    float t = smoothstep(params.lowMotionThreshold, params.highMotionThreshold, lumaDelta);
    float wCur = mix(params.staticWeight, params.motionWeight, t);
    float blended = clamp(mix(aPrev, aCur, wCur), 0.0f, 1.0f);
    alphaOut.write(float4(blended, 0.0f, 0.0f, 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 3. Foreground Spill Decontamination
// ---------------------------------------------------------------------------

kernel void foregroundSpillDecontamination(
    texture2d<float, access::read> fgTex [[texture(0)]],
    texture2d<float, access::read> alphaTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant SpillParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float3 observed = fgTex.read(gid).rgb;
    float alpha = clamp(alphaTex.read(gid).r, 0.0f, 1.0f);

    if (params.strength <= 0.001f || alpha <= params.lowThreshold || alpha >= params.highThreshold) {
        outTex.write(float4(observed, 1.0f), gid);
        return;
    }

    int rad = clamp(params.radius, 1, 8);
    float3 fgSum = float3(0.0f);
    float fgWeight = 0.0f;
    float3 bestFallback = observed;
    float bestAlpha = alpha;
    float3 bgSum = float3(0.0f);
    float bgWeight = 0.0f;
    float sigma2 = max(1.0f, float(rad * rad) * 0.5f);

    for (int dy = -rad; dy <= rad; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, int(h) - 1);
        for (int dx = -rad; dx <= rad; ++dx) {
            if (dx == 0 && dy == 0) continue;
            int nx = clamp(int(gid.x) + dx, 0, int(w) - 1);
            float dist2 = float(dx * dx + dy * dy);
            if (dist2 > float(rad * rad)) continue;

            float na = clamp(alphaTex.read(uint2(nx, ny)).r, 0.0f, 1.0f);
            float3 nc = fgTex.read(uint2(nx, ny)).rgb;
            float spatialW = exp(-dist2 / sigma2);

            if (na > 0.95f) {
                float wSample = spatialW * na;
                fgSum += nc * wSample;
                fgWeight += wSample;
            } else if (na < 0.05f) {
                float wBg = spatialW * (1.0f - na);
                bgSum += nc * wBg;
                bgWeight += wBg;
            }

            if (na > bestAlpha) {
                bestAlpha = na;
                bestFallback = nc;
            }
        }
    }

    float3 cleanFG = (fgWeight > 1e-4f) ? (fgSum / fgWeight) : bestFallback;

    // If local background is also visible, unmix observed = alpha * FG + (1 - alpha) * BG
    // and softly reconcile with confident inward foreground to prevent noise amplification.
    if (bgWeight > 1e-4f && alpha > 0.12f) {
        float3 localBG = bgSum / bgWeight;
        float3 unmixed = clamp((observed - (1.0f - alpha) * localBG) / max(alpha, 0.15f), 0.0f, 1.0f);
        float trustUnmix = smoothstep(0.25f, 0.78f, alpha) * 0.5f;
        cleanFG = mix(cleanFG, unmixed, trustUnmix);
    }

    // Stronger decontamination in outer/mid fringe, tapering smoothly toward confident interior.
    float fringeFactor = 1.0f - smoothstep(0.60f, params.highThreshold, alpha);
    float blendAmount = clamp(params.strength * mix(0.35f, 1.0f, fringeFactor), 0.0f, 1.0f);
    float3 result = mix(observed, cleanFG, blendAmount);
    outTex.write(float4(clamp(result, 0.0f, 1.0f), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 4. Foreground-Masked Separable Gaussian Blur (Normalized Convolution)
//    Stores weighted premultiplied sum in .rgb and accumulated bg weight in .a
// ---------------------------------------------------------------------------

kernel void foregroundMaskedBlurH(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::read> alphaTex [[texture(1)]],
    texture2d<float, access::write> outWeighted [[texture(2)]],
    constant BlurParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outWeighted.get_width();
    uint h = outWeighted.get_height();
    if (gid.x >= w || gid.y >= h) return;

    int rad = clamp(params.radius, 0, 32);
    float sigma = max(0.5f, params.sigma);
    float invTwoSigma2 = 0.5f / (sigma * sigma);

    float3 sumRGB = float3(0.0f);
    float sumW = 0.0f;

    for (int dx = -rad; dx <= rad; ++dx) {
        int nx = clamp(int(gid.x) + dx, 0, int(w) - 1);
        float g = exp(-float(dx * dx) * invTwoSigma2);
        float bgMask = 1.0f - clamp(alphaTex.read(uint2(nx, gid.y)).r, 0.0f, 1.0f);
        float wTap = g * bgMask;
        sumRGB += srcTex.read(uint2(nx, gid.y)).rgb * wTap;
        sumW += wTap;
    }

    outWeighted.write(float4(sumRGB, sumW), gid);
}

kernel void foregroundMaskedBlurV(
    texture2d<float, access::read> weightedHTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant BlurParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    int rad = clamp(params.radius, 0, 32);
    float sigma = max(0.5f, params.sigma);
    float invTwoSigma2 = 0.5f / (sigma * sigma);

    float3 sumRGB = float3(0.0f);
    float sumW = 0.0f;

    for (int dy = -rad; dy <= rad; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, int(h) - 1);
        float g = exp(-float(dy * dy) * invTwoSigma2);
        float4 hVal = weightedHTex.read(uint2(gid.x, ny));
        sumRGB += hVal.rgb * g;
        sumW += hVal.a * g;
    }

    float3 blurred = (sumW > 1e-5f) ? (sumRGB / sumW) : float3(0.0f);
    outTex.write(float4(clamp(blurred, 0.0f, 1.0f), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 5. Depth-Aware Optical Disc Bokeh
// ---------------------------------------------------------------------------

kernel void depthAwareOpticalBokeh(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::sample> alphaTex [[texture(1)]],
    texture2d<float, access::sample> depthTex [[texture(2)]],
    texture2d<float, access::write> outTex [[texture(3)]],
    constant BokehParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float2 res = float2(w, h);
    float2 uv = (float2(gid) + 0.5f) / res;

    // Safe deep-foreground early-out: skip bokeh taps on solid interior pixels
    // without risking bilinear fringe bleed at the subject boundary.
    float2 texel = 1.0f / res;
    float aC = clamp(alphaTex.sample(linearClampSampler, uv).r, 0.0f, 1.0f);
    if (aC >= 0.99f) {
        float aL = clamp(alphaTex.sample(linearClampSampler, uv - float2(texel.x, 0.0f)).r, 0.0f, 1.0f);
        float aR = clamp(alphaTex.sample(linearClampSampler, uv + float2(texel.x, 0.0f)).r, 0.0f, 1.0f);
        float aU = clamp(alphaTex.sample(linearClampSampler, uv - float2(0.0f, texel.y)).r, 0.0f, 1.0f);
        float aD = clamp(alphaTex.sample(linearClampSampler, uv + float2(0.0f, texel.y)).r, 0.0f, 1.0f);
        if (min(min(aL, aR), min(aU, aD)) >= 0.99f) {
            outTex.write(float4(0.0f, 0.0f, 0.0f, 1.0f), gid);
            return;
        }
    }

    float depthBlurFactor = 1.0f;
    if (params.hasDepth > 0.5f) {
        float d = clamp(depthTex.sample(linearClampSampler, uv).r, 0.0f, 1.0f);
        float defocus = max(0.0f, abs(d - params.focusDepth) - params.focalRange);
        depthBlurFactor = clamp(defocus / max(0.25f, 1.0f - params.focalRange), 0.15f, 1.0f);
    }

    float discRadius = params.maxRadius * depthBlurFactor;
    if (discRadius < 0.75f) {
        outTex.write(float4(srcTex.sample(linearClampSampler, uv).rgb, 1.0f), gid);
        return;
    }

    int count = clamp(params.sampleCount, 8, 64);
    const float goldenAngle = 2.39996323f;

    float3 sumRGB = float3(0.0f);
    float sumW = 0.0f;

    for (int i = 0; i < count; ++i) {
        float fi = (float(i) + 0.5f) / float(count);
        float r = sqrt(fi) * discRadius;
        float theta = float(i) * goldenAngle;
        float cosT;
        float sinT = sincos(theta, cosT);
        float2 offset = float2(cosT, sinT) * r;
        float2 sampleUV = clamp((float2(gid) + 0.5f + offset) / res, float2(0.0f), float2(1.0f));

        float a = clamp(alphaTex.sample(linearClampSampler, sampleUV).r, 0.0f, 1.0f);
        float bgMask = 1.0f - a;
        if (bgMask <= 1e-4f) continue;

        float3 c = srcTex.sample(linearClampSampler, sampleUV).rgb;
        float l = bt709Luma(c);
        // Subtle specular highlight preservation so lights bloom into soft discs
        float specW = 1.0f + params.specularBoost * smoothstep(0.70f, 0.98f, l);
        float wTap = bgMask * specW;

        sumRGB += c * wTap;
        sumW += wTap;
    }

    float3 bokehRGB;
    if (sumW > 1e-5f) {
        bokehRGB = sumRGB / sumW;
    } else {
        bokehRGB = srcTex.sample(linearClampSampler, uv).rgb;
    }
    outTex.write(float4(clamp(bokehRGB, 0.0f, 1.0f), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 6. Backdrop Composite with Optional Ambient Edge Rim Light
// ---------------------------------------------------------------------------

kernel void compositeBackdrop(
    texture2d<float, access::read> fgTex [[texture(0)]],
    texture2d<float, access::sample> bgTex [[texture(1)]],
    texture2d<float, access::read> alphaTex [[texture(2)]],
    texture2d<float, access::write> outTex [[texture(3)]],
    constant CompositeParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float3 fg = fgTex.read(gid).rgb;
    if (params.hasBackdrop == 0u) {
        outTex.write(float4(fg, 1.0f), gid);
        return;
    }

    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float3 bg = bgTex.sample(linearClampSampler, uv).rgb;
    float alpha = clamp(alphaTex.read(gid).r, 0.0f, 1.0f);

    if (params.rimLightStrength > 0.001f && alpha > 0.1f && alpha < 0.6f) {
        float bell = sin(((alpha - 0.1f) / 0.5f) * M_PI_F);
        float bgLum = bt709Luma(bg);
        float3 rimTint = mix(float3(bgLum), bg, 0.65f) + float3(0.18f);
        fg = clamp(fg + rimTint * (params.rimLightStrength * bell * 0.35f), 0.0f, 1.0f);
    }

    float3 comp = mix(bg, fg, alpha);
    outTex.write(float4(clamp(comp, 0.0f, 1.0f), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 7. 0-Lookahead Low-Light Temporal + Bilateral Denoise
// ---------------------------------------------------------------------------

kernel void lowLightTemporalBilateralDenoise(
    texture2d<float, access::read> curTex [[texture(0)]],
    texture2d<float, access::read> prevTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant DenoiseParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float3 center = curTex.read(gid).rgb;
    if (params.strength <= 0.001f) {
        outTex.write(float4(center, 1.0f), gid);
        return;
    }

    float spatialSigma = max(0.75f, params.spatialSigma);
    float rangeSigma = max(0.02f, params.rangeSigma * mix(0.6f, 1.6f, params.strength));
    float invSpatial = 0.5f / (spatialSigma * spatialSigma);
    float invRange = 0.5f / (rangeSigma * rangeSigma);

    float3 sumRGB = float3(0.0f);
    float sumW = 0.0f;
    for (int dy = -2; dy <= 2; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, int(h) - 1);
        for (int dx = -2; dx <= 2; ++dx) {
            int nx = clamp(int(gid.x) + dx, 0, int(w) - 1);
            float3 sampleRGB = curTex.read(uint2(nx, ny)).rgb;
            float d2 = float(dx * dx + dy * dy);
            float3 diff = sampleRGB - center;
            float c2 = dot(diff, diff);
            float wTap = exp(-d2 * invSpatial - c2 * invRange);
            sumRGB += sampleRGB * wTap;
            sumW += wTap;
        }
    }
    float3 spatialDenoised = sumRGB / max(sumW, 1e-5f);
    float3 result = mix(center, spatialDenoised, clamp(params.strength, 0.0f, 1.0f));

    if (params.reset == 0u) {
        float3 prev = prevTex.read(gid).rgb;
        float motion = abs(bt709Luma(center) - bt709Luma(prev));
        float tempTrust = (1.0f - smoothstep(params.motionThreshold * 0.4f, params.motionThreshold, motion))
            * (0.65f * params.strength);
        result = mix(result, prev, clamp(tempTrust, 0.0f, 0.72f));
    }

    outTex.write(float4(clamp(result, 0.0f, 1.0f), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 8. Face-Masked Bilateral Skin Smoothing (excludes eyes, brows, lips)
// ---------------------------------------------------------------------------

inline float skinToneWeight(float3 rgb) {
    float cb = -0.168736f * rgb.r - 0.331264f * rgb.g + 0.5f * rgb.b + 0.5f;
    float cr = 0.5f * rgb.r - 0.418688f * rgb.g - 0.081312f * rgb.b + 0.5f;
    float cbDist = smoothstep(0.30f, 0.35f, cb) * (1.0f - smoothstep(0.47f, 0.52f, cb));
    float crDist = smoothstep(0.51f, 0.55f, cr) * (1.0f - smoothstep(0.66f, 0.72f, cr));
    return cbDist * crDist;
}

kernel void faceMaskedSkinSmooth(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::sample> faceMaskTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant SkinSmoothParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float3 center = srcTex.read(gid).rgb;
    if (params.strength <= 0.001f || params.hasFaceMask == 0u) {
        outTex.write(float4(center, 1.0f), gid);
        return;
    }

    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float mask = clamp(faceMaskTex.sample(linearClampSampler, uv).r, 0.0f, 1.0f);
    if (mask <= 0.01f) {
        outTex.write(float4(center, 1.0f), gid);
        return;
    }

    float skinW = skinToneWeight(center);
    float blend = clamp(mask * skinW * params.strength, 0.0f, 0.85f);
    if (blend <= 0.005f) {
        outTex.write(float4(center, 1.0f), gid);
        return;
    }

    float invSpatial = 0.5f / max(0.5f, params.spatialSigma * params.spatialSigma);
    float invRange = 0.5f / max(0.0004f, params.rangeSigma * params.rangeSigma);

    float3 sumRGB = float3(0.0f);
    float sumW = 0.0f;
    for (int dy = -3; dy <= 3; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, int(h) - 1);
        for (int dx = -3; dx <= 3; ++dx) {
            int nx = clamp(int(gid.x) + dx, 0, int(w) - 1);
            float3 s = srcTex.read(uint2(nx, ny)).rgb;
            float d2 = float(dx * dx + dy * dy);
            float3 diff = s - center;
            float c2 = dot(diff, diff);
            float wTap = exp(-d2 * invSpatial - c2 * invRange);
            sumRGB += s * wTap;
            sumW += wTap;
        }
    }

    float3 smooth = sumRGB / max(sumW, 1e-5f);
    float3 result = mix(center, smooth, blend);
    outTex.write(float4(clamp(result, 0.0f, 1.0f), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 9. Luminance Unsharp Mask
// ---------------------------------------------------------------------------

kernel void unsharpMaskLuminance(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant SharpenParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float3 center = srcTex.read(gid).rgb;
    if (params.amount <= 0.001f) {
        outTex.write(float4(center, 1.0f), gid);
        return;
    }

    const float kw[3] = { 0.25f, 0.5f, 0.25f };
    float blurLuma = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, int(h) - 1);
        for (int dx = -1; dx <= 1; ++dx) {
            int nx = clamp(int(gid.x) + dx, 0, int(w) - 1);
            float l = bt709Luma(srcTex.read(uint2(nx, ny)).rgb);
            blurLuma += l * kw[dx + 1] * kw[dy + 1];
        }
    }

    float curLuma = bt709Luma(center);
    float detail = clamp(curLuma - blurLuma, -params.clampLimit, params.clampLimit);
    float3 sharpened = clamp(center + float3(detail * params.amount), 0.0f, 1.0f);
    outTex.write(float4(sharpened, 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 10. Trilinear 3D .cube LUT Application
// ---------------------------------------------------------------------------

kernel void apply3DLUT(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture3d<float, access::sample> lutTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant LUTParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float3 rgb = srcTex.read(gid).rgb;
    if (params.intensity <= 0.001f || params.size < 2.0f) {
        outTex.write(float4(rgb, 1.0f), gid);
        return;
    }

    float3 span = max(params.domainMax - params.domainMin, float3(1e-5f));
    float3 norm = clamp((rgb - params.domainMin) / span, 0.0f, 1.0f);
    float scale = (params.size - 1.0f) / params.size;
    float offset = 0.5f / params.size;
    float3 uvw = norm * scale + offset;
    float3 graded = lutTex.sample(linearClampSampler, uvw).rgb;
    float3 result = mix(rgb, graded, clamp(params.intensity, 0.0f, 1.0f));
    outTex.write(float4(clamp(result, 0.0f, 1.0f), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 11. Lanczos-3 Downscaler (for Studio 4K -> 1080p30 Supersampling)
// ---------------------------------------------------------------------------

inline float sinc(float x) {
    if (abs(x) < 1e-5f) return 1.0f;
    float px = M_PI_F * x;
    return sin(px) / px;
}

inline float lanczos3(float x) {
    float ax = abs(x);
    if (ax >= 3.0f) return 0.0f;
    return sinc(x) * sinc(x / 3.0f);
}

kernel void lanczosDownsample(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant ScaleParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= params.dstWidth || gid.y >= params.dstHeight) return;

    float scaleX = float(params.srcWidth) / float(params.dstWidth);
    float scaleY = float(params.srcHeight) / float(params.dstHeight);
    float supportX = 3.0f * max(1.0f, scaleX);
    float supportY = 3.0f * max(1.0f, scaleY);
    float invScaleX = 1.0f / max(1.0f, scaleX);
    float invScaleY = 1.0f / max(1.0f, scaleY);

    float centerX = (float(gid.x) + 0.5f) * scaleX - 0.5f;
    float centerY = (float(gid.y) + 0.5f) * scaleY - 0.5f;

    int minX = max(0, int(floor(centerX - supportX)));
    int maxX = min(int(params.srcWidth) - 1, int(ceil(centerX + supportX)));
    int minY = max(0, int(floor(centerY - supportY)));
    int maxY = min(int(params.srcHeight) - 1, int(ceil(centerY + supportY)));

    float3 sumRGB = float3(0.0f);
    float sumW = 0.0f;

    for (int y = minY; y <= maxY; ++y) {
        float wy = lanczos3((float(y) - centerY) * invScaleY);
        if (abs(wy) < 1e-6f) continue;
        for (int x = minX; x <= maxX; ++x) {
            float wx = lanczos3((float(x) - centerX) * invScaleX);
            float w = wx * wy;
            if (abs(w) < 1e-6f) continue;
            sumRGB += srcTex.read(uint2(x, y)).rgb * w;
            sumW += w;
        }
    }

    float3 rgb = (abs(sumW) > 1e-5f) ? (sumRGB / sumW) : float3(0.0f);
    outTex.write(float4(clamp(rgb, 0.0f, 1.0f), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 12. Preview A/B Comparison & Diagnostics Compositor
// ---------------------------------------------------------------------------

kernel void abComparisonComposite(
    texture2d<float, access::read> rawTex [[texture(0)]],
    texture2d<float, access::read> processedATex [[texture(1)]],
    texture2d<float, access::read> processedBTex [[texture(2)]],
    texture2d<float, access::read> alphaATex [[texture(3)]],
    texture2d<float, access::write> outTex [[texture(4)]],
    constant ABComparisonParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float fx = float(gid.x);
    float splitPx = clamp(params.splitX, 0.0f, 1.0f) * float(w);
    float halfDiv = max(1.0f, params.dividerWidthPx * 0.5f);

    float3 outRGB = processedATex.read(gid).rgb;

    if (params.mode == 1) {
        // Split raw vs processed
        if (abs(fx - splitPx) <= halfDiv) {
            outRGB = float3(1.0f, 1.0f, 1.0f);
        } else if (fx < splitPx) {
            outRGB = rawTex.read(gid).rgb;
        } else {
            outRGB = processedATex.read(gid).rgb;
        }
    } else if (params.mode == 2) {
        // Dual-model A/B
        if (abs(fx - splitPx) <= halfDiv) {
            outRGB = float3(0.18f, 0.88f, 1.0f);
        } else if (fx < splitPx) {
            outRGB = processedATex.read(gid).rgb;
        } else {
            outRGB = processedBTex.read(gid).rgb;
        }
    } else if (params.mode == 3) {
        // Grayscale alpha matte
        float a = clamp(alphaATex.read(gid).r, 0.0f, 1.0f);
        outRGB = float3(a);
    } else if (params.mode == 4) {
        // Edge fringe heatmap (0.05 < alpha < 0.95 highlighted)
        float a = clamp(alphaATex.read(gid).r, 0.0f, 1.0f);
        float3 base = processedATex.read(gid).rgb * 0.45f;
        if (a > 0.05f && a < 0.95f) {
            float u = (a - 0.05f) / 0.90f; // 0..1
            // cyan -> yellow -> magenta peaking in mid transition
            float3 heat = (u < 0.5f)
                ? mix(float3(0.0f, 0.95f, 1.0f), float3(1.0f, 0.92f, 0.1f), u * 2.0f)
                : mix(float3(1.0f, 0.92f, 0.1f), float3(1.0f, 0.15f, 0.65f), (u - 0.5f) * 2.0f);
            float intensity = mix(0.65f, 1.0f, 1.0f - abs(u - 0.5f) * 2.0f);
            outRGB = mix(base, heat, intensity);
        } else {
            outRGB = base;
        }
    }

    outTex.write(float4(clamp(outRGB, 0.0f, 1.0f), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 13. Hybrid RVM x Vision Mask Fusion
// ---------------------------------------------------------------------------

kernel void hybridMaskFusion(
    texture2d<float, access::sample> rvmAlpha [[texture(0)]],
    texture2d<float, access::sample> visionAlpha [[texture(1)]],
    texture2d<float, access::write> outAlpha [[texture(2)]],
    constant HybridFuseParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outAlpha.get_width();
    uint h = outAlpha.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float rvm = clamp(rvmAlpha.sample(linearClampSampler, uv).r, 0.0f, 1.0f);
    float visCenter = clamp(visionAlpha.sample(linearClampSampler, uv).r, 0.0f, 1.0f);
    float visDilated = visCenter;

    float2 radiusUV = float(clamp(params.dilateRadiusPx, 1, 32)) / float2(w, h);
    constexpr int kAngles = 16;
    for (int i = 0; i < kAngles; ++i) {
        float angle = (float(i) / float(kAngles)) * (2.0f * M_PI_F);
        float2 dir = float2(cos(angle), sin(angle));
        float sInner = clamp(visionAlpha.sample(linearClampSampler, uv + dir * (0.5f * radiusUV)).r, 0.0f, 1.0f);
        float sOuter = clamp(visionAlpha.sample(linearClampSampler, uv + dir * radiusUV).r, 0.0f, 1.0f);
        visDilated = max(visDilated, max(sInner, sOuter));
    }

    float gate = smoothstep(params.gateLow, params.gateHigh, visDilated);
    float fused = rvm * gate;
    float interior = smoothstep(params.interiorLow, params.interiorHigh, visCenter) * params.interiorRescue;
    fused = max(fused, interior * visCenter);

    outAlpha.write(float4(clamp(fused, 0.0f, 1.0f), 0.0f, 0.0f, 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 14. Creative Streaming FX (Neon Fringe Trail, Silhouette Echo, RGB Split)
// ---------------------------------------------------------------------------

inline float3 creativeFXPaletteColor(int palette, float u) {
    float t = clamp(u, 0.0f, 1.0f);
    if (palette == 1) {
        // Electric Cyan / Hot Pink
        return (t < 0.5f)
            ? mix(float3(0.02f, 0.96f, 1.0f), float3(0.38f, 0.45f, 1.0f), t * 2.0f)
            : mix(float3(0.38f, 0.45f, 1.0f), float3(1.0f, 0.12f, 0.72f), (t - 0.5f) * 2.0f);
    } else if (palette == 2) {
        // Gold / Fire
        return (t < 0.5f)
            ? mix(float3(1.0f, 0.22f, 0.04f), float3(1.0f, 0.70f, 0.08f), t * 2.0f)
            : mix(float3(1.0f, 0.70f, 0.08f), float3(1.0f, 0.98f, 0.72f), (t - 0.5f) * 2.0f);
    } else if (palette == 3) {
        // Thermal Predator (deep indigo -> crimson -> orange -> white-yellow)
        if (t < 0.33f) {
            return mix(float3(0.16f, 0.06f, 0.72f), float3(0.88f, 0.12f, 0.38f), t / 0.33f);
        } else if (t < 0.66f) {
            return mix(float3(0.88f, 0.12f, 0.38f), float3(1.0f, 0.64f, 0.04f), (t - 0.33f) / 0.33f);
        } else {
            return mix(float3(1.0f, 0.64f, 0.04f), float3(1.0f, 0.98f, 0.80f), (t - 0.66f) / 0.34f);
        }
    } else if (palette == 4) {
        // Matrix Emerald
        return (t < 0.5f)
            ? mix(float3(0.0f, 0.48f, 0.22f), float3(0.0f, 0.94f, 0.48f), t * 2.0f)
            : mix(float3(0.0f, 0.94f, 0.48f), float3(0.74f, 1.0f, 0.82f), (t - 0.5f) * 2.0f);
    } else if (palette == 5) {
        // Vaporwave (teal -> violet -> pink)
        return (t < 0.5f)
            ? mix(float3(0.05f, 0.88f, 0.82f), float3(0.62f, 0.22f, 1.0f), t * 2.0f)
            : mix(float3(0.62f, 0.22f, 1.0f), float3(1.0f, 0.38f, 0.78f), (t - 0.5f) * 2.0f);
    }
    // 0: Cyberpunk Spectrum (cyan -> electric yellow -> hot magenta)
    return (t < 0.5f)
        ? mix(float3(0.0f, 0.95f, 1.0f), float3(1.0f, 0.92f, 0.12f), t * 2.0f)
        : mix(float3(1.0f, 0.92f, 0.12f), float3(1.0f, 0.12f, 0.68f), (t - 0.5f) * 2.0f);
}

// Decaying exponential alpha trail accumulator for liquid motion trails.
kernel void updateAlphaTrail(
    texture2d<float, access::read> alphaCur [[texture(0)]],
    texture2d<float, access::read> trailPrev [[texture(1)]],
    texture2d<float, access::write> trailOut [[texture(2)]],
    constant TrailUpdateParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = trailOut.get_width();
    uint h = trailOut.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float aCur = clamp(alphaCur.read(gid).r, 0.0f, 1.0f);
    if (params.reset != 0u) {
        trailOut.write(float4(aCur, 0.0f, 0.0f, 1.0f), gid);
        return;
    }
    float decayed = clamp(trailPrev.read(gid).r, 0.0f, 1.0f) * clamp(params.decay, 0.0f, 0.97f);
    float combined = max(aCur, decayed);
    trailOut.write(float4(combined, 0.0f, 0.0f, 1.0f), gid);
}

// Creative Streaming FX compositor outputting RGBA (real alpha preserved in .a for OBS Syphon).
kernel void creativeFXComposite(
    texture2d<float, access::read> baseTex [[texture(0)]],
    texture2d<float, access::read> fgTex [[texture(1)]],
    texture2d<float, access::sample> alphaCurTex [[texture(2)]],
    texture2d<float, access::sample> trailTex [[texture(3)]],
    texture2d<float, access::sample> lag1Tex [[texture(4)]],
    texture2d<float, access::sample> lag2Tex [[texture(5)]],
    texture2d<float, access::write> outTex [[texture(6)]],
    constant CreativeFXParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float2 res = float2(w, h);
    float2 uv = (float2(gid) + 0.5f) / res;
    float3 baseRGB = baseTex.read(gid).rgb;
    float3 fgRGB = fgTex.read(gid).rgb;
    float aCur = clamp(alphaCurTex.sample(linearClampSampler, uv).r, 0.0f, 1.0f);
    float aTrail = clamp(trailTex.sample(linearClampSampler, uv).r, 0.0f, 1.0f);

    float pulse = clamp(params.audioPulse, 0.0f, 1.0f);
    float radPx = clamp(params.outlineWidthPx * (1.0f + pulse * 0.85f), 1.0f, 16.0f);
    float2 radUV = radPx / res;
    float2 haloUV = (radPx * (2.4f + pulse * 0.9f)) / res;

    // 8-direction morphological edge & soft outer bloom glow
    float maxA = aCur;
    float minA = aCur;
    float glowAccum = 0.0f;
    constexpr int kDirs = 8;
    for (int i = 0; i < kDirs; ++i) {
        float ang = (float(i) / float(kDirs)) * (2.0f * M_PI_F);
        float cosA;
        float sinA = sincos(ang, cosA);
        float2 dir = float2(cosA, sinA);

        float sEdge = clamp(alphaCurTex.sample(linearClampSampler, uv + dir * radUV).r, 0.0f, 1.0f);
        maxA = max(maxA, sEdge);
        minA = min(minA, sEdge);

        float sGlow1 = clamp(trailTex.sample(linearClampSampler, uv + dir * radUV).r, 0.0f, 1.0f);
        float sGlow2 = clamp(trailTex.sample(linearClampSampler, uv + dir * haloUV).r, 0.0f, 1.0f);
        glowAccum += (sGlow1 * 0.65f + sGlow2 * 0.35f);
    }
    glowAccum /= float(kDirs);

    float edgeRing = clamp(maxA - minA, 0.0f, 1.0f);
    float motionTrail = clamp(aTrail - aCur, 0.0f, 1.0f);
    float outerHalo = clamp(glowAccum - aCur * 0.85f, 0.0f, 1.0f);
    float glow = clamp(params.glowStrength + pulse * 0.45f, 0.0f, 1.35f);

    float3 outRGB = baseRGB;
    float outAlpha = 1.0f;

    if (params.mode == 1) {
        // 1: Neon Fringe Trail (cyberpunk liquid edge + motion trail glow)
        float3 darkCanvas = float3(0.02f, 0.022f, 0.03f);
        float3 bgRGB = (params.backdropMode == 1) ? baseRGB : darkCanvas;
        float3 subjRGB = (params.backdropMode == 1) ? baseRGB : mix(bgRGB, fgRGB, aCur);

        // Map trail age + fringe transition across palette (subtly hue-modulated on audio peaks)
        float uTrail = clamp(fract(aTrail * 0.85f + edgeRing * 0.35f + pulse * 0.18f), 0.0f, 1.0f);
        float3 neonEdgeColor = creativeFXPaletteColor(params.palette, fract(0.85f - edgeRing * 0.35f + pulse * 0.22f));
        float3 neonTrailColor = creativeFXPaletteColor(params.palette, uTrail);

        float edgeIntensity = smoothstep(0.06f, 0.72f, edgeRing);
        float trailIntensity = smoothstep(0.03f, 0.85f, motionTrail);
        float bloomIntensity = smoothstep(0.02f, 0.75f, outerHalo) * glow * 0.85f;

        float3 fxLight = neonEdgeColor * (edgeIntensity * (0.95f + 0.55f * glow))
            + neonTrailColor * (trailIntensity * (0.90f + 0.45f * glow))
            + neonTrailColor * bloomIntensity;

        // Keep face/body crisp while letting edge + trail glow brightly
        float fxMask = clamp(max(edgeIntensity, max(trailIntensity, bloomIntensity * 0.85f)), 0.0f, 1.0f);
        outRGB = clamp(mix(subjRGB, fxLight, clamp(fxMask * 0.72f, 0.0f, 0.85f)) + fxLight * (0.35f + 0.35f * glow), 0.0f, 1.0f);

        if (params.backdropMode == 2) {
            // Transparent alpha for OBS Syphon overlay
            outAlpha = clamp(max(aCur, fxMask), 0.0f, 1.0f);
            outRGB = (outAlpha > 1e-4f) ? clamp(mix(fxLight, fgRGB, aCur * (1.0f - edgeIntensity * 0.65f)) + fxLight * (0.30f * glow), 0.0f, 1.0f) : float3(0.0f);
        }
    } else if (params.mode == 2) {
        // 2: Silhouette Echo / Noir (monochrome or tinted high-contrast silhouette + echo trails)
        float3 accent = (params.palette == 0) ? float3(1.0f, 1.0f, 1.0f) : creativeFXPaletteColor(params.palette, 0.72f);
        float3 trailTint = (params.palette == 0) ? float3(0.75f, 0.78f, 0.85f) : creativeFXPaletteColor(params.palette, 0.32f);
        float echoVal = clamp(aCur + motionTrail * (0.85f + 0.25f * glow) + outerHalo * (0.40f * glow), 0.0f, 1.0f);
        float3 silColor = mix(trailTint, accent, smoothstep(0.25f, 0.90f, aCur));

        if (params.backdropMode == 1) {
            outRGB = clamp(mix(baseRGB * 0.35f, silColor, echoVal), 0.0f, 1.0f);
            outAlpha = 1.0f;
        } else if (params.backdropMode == 2) {
            outRGB = silColor;
            outAlpha = echoVal;
        } else {
            outRGB = clamp(silColor * echoVal, 0.0f, 1.0f);
            outAlpha = 1.0f;
        }
    } else if (params.mode == 3) {
        // 3: RGB Chromatic Motion Split (3-frame delayed R/G/B silhouette trails)
        float aLag1 = clamp(lag1Tex.sample(linearClampSampler, uv).r, 0.0f, 1.0f);
        float aLag2 = clamp(lag2Tex.sample(linearClampSampler, uv).r, 0.0f, 1.0f);

        float rTrail = clamp(aCur - aLag1 * 0.65f, 0.0f, 1.0f);
        float gTrail = clamp(aLag1 - aCur * 0.45f, 0.0f, 1.0f);
        float bTrail = clamp(aLag2 - aLag1 * 0.45f, 0.0f, 1.0f);

        float3 splitColor = float3(
            clamp(rTrail * 1.4f + edgeRing * 0.55f, 0.0f, 1.0f),
            clamp(gTrail * 1.4f + edgeRing * 0.25f, 0.0f, 1.0f),
            clamp(bTrail * 1.5f + edgeRing * 0.75f, 0.0f, 1.0f)
        );
        // Optional palette tint shift while preserving distinct 3-channel RGB separation
        if (params.palette != 0) {
            float3 palA = creativeFXPaletteColor(params.palette, 0.15f);
            float3 palB = creativeFXPaletteColor(params.palette, 0.55f);
            float3 palC = creativeFXPaletteColor(params.palette, 0.92f);
            splitColor = clamp(palA * (rTrail * 1.35f) + palB * (gTrail * 1.35f) + palC * (bTrail * 1.45f) + palC * (edgeRing * 0.45f), 0.0f, 1.0f);
        }

        float splitMask = clamp(max(max(rTrail, gTrail), max(bTrail, edgeRing * 0.7f)), 0.0f, 1.0f);
        float3 darkCanvas = float3(0.02f, 0.022f, 0.03f);
        float3 subjRGB = (params.backdropMode == 1) ? baseRGB : mix(darkCanvas, fgRGB, aCur);

        outRGB = clamp(subjRGB + splitColor * (0.85f + 0.65f * glow), 0.0f, 1.0f);
        if (params.backdropMode == 2) {
            outAlpha = clamp(max(aCur, splitMask), 0.0f, 1.0f);
            outRGB = (outAlpha > 1e-4f) ? clamp(mix(splitColor, fgRGB, aCur) + splitColor * (0.45f + 0.45f * glow), 0.0f, 1.0f) : float3(0.0f);
        }
    }

    outTex.write(float4(clamp(outRGB, 0.0f, 1.0f), clamp(outAlpha, 0.0f, 1.0f)), gid);
}

// Convert RGBA16F -> BGRA8Unorm preserving real alpha (optionally straight or premultiplied for Syphon/OBS).
kernel void rgbaToBGRAPreserveAlpha(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::sample> maskTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant TransparentOutputParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float4 c = clamp(srcTex.read(gid), 0.0f, 1.0f);
    float alpha = c.a;
    if (params.preserveAlphaFromMask == 1u) {
        float2 uv = (float2(gid) + 0.5f) / float2(w, h);
        alpha = clamp(maskTex.sample(linearClampSampler, uv).r, 0.0f, 1.0f);
    } else if (params.preserveAlphaFromMask == 2u) {
        float2 uv = (float2(gid) + 0.5f) / float2(w, h);
        alpha = clamp(maskTex.sample(linearClampSampler, uv).a, 0.0f, 1.0f);
    }
    float3 rgb = (params.premultiply != 0u) ? (c.rgb * alpha) : c.rgb;
    outTex.write(float4(clamp(rgb, 0.0f, 1.0f), clamp(alpha, 0.0f, 1.0f)), gid);
}

// ---------------------------------------------------------------------------
// 15. Behind-Subject Depth-Occluded Overlay Compositor
//     Sandwiches a premultiplied BGRA overlay texture BEHIND the foreground matte:
//     bgWithOverlay = overlay.rgb + bg.rgb * (1 - overlay.a), then out = mix(bgWithOverlay, fg, alpha)
// ---------------------------------------------------------------------------

kernel void compositeBehindSubjectOverlay(
    texture2d<float, access::read> baseCompTex [[texture(0)]],
    texture2d<float, access::read> fgTex [[texture(1)]],
    texture2d<float, access::sample> overlayTex [[texture(2)]],
    texture2d<float, access::read> alphaTex [[texture(3)]],
    texture2d<float, access::write> outTex [[texture(4)]],
    constant BehindOverlayParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float4 baseC = baseCompTex.read(gid);
    float3 fgRGB = fgTex.read(gid).rgb;
    float alpha = clamp(alphaTex.read(gid).r, 0.0f, 1.0f);
    float4 ov = overlayTex.sample(linearClampSampler, uv);

    // Premultiplied over-compositing of overlay onto background, occluded by foreground alpha.
    float ovA = clamp(ov.a * clamp(params.opacity, 0.0f, 1.0f), 0.0f, 1.0f);
    float3 ovRGBPremul = clamp(ov.rgb * clamp(params.opacity, 0.0f, 1.0f), 0.0f, 1.0f);

    float3 bgWithOv = clamp(ovRGBPremul + baseC.rgb * (1.0f - ovA), 0.0f, 1.0f);
    float3 result = mix(bgWithOv, fgRGB, alpha);
    outTex.write(float4(clamp(result, 0.0f, 1.0f), 1.0f), gid);
}

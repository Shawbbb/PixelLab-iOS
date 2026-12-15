#include <metal_stdlib>
#include <CoreImage/CoreImage.h>
using namespace metal;

extern "C" {
namespace coreimage {

/// Highlight merge in scene-linear light. `a` is the brighter frame, `b` the darker frame
/// already scaled to `a`'s exposure. `clip` is `a`'s per-channel saturation level. Where any
/// channel of `a` approaches saturation, blend to `b`.
float4 plHighlightMerge(sample_t a, sample_t b, float3 clip, float lo, float hi) {
    float3 n = a.rgb / clip;
    float m = max(n.r, max(n.g, n.b));
    // A correctly aligned, exposure-matched short frame cannot be substantially
    // darker at a clipped reference pixel. Reject dark seams from parallax or motion.
    float3 luma = float3(0.2290, 0.6917, 0.0793);
    float agree = smoothstep(0.68, 0.94, dot(b.rgb, luma) / max(dot(a.rgb, luma), 1e-5));
    float w = smoothstep(lo, hi, m) * agree;
    float3 result = mix(a.rgb, b.rgb, w);
    return float4(result, a.a);
}

// Preserve local variation in bright reflected surfaces before RAW rendering.
float4 plHighlightDetail(sampler source, sampler guide, float protection, destination dest) {
    float2 p = dest.coord();
    float4 src = source.sample(source.transform(p));
    float3 w = float3(0.2290, 0.6917, 0.0793);
    float y = max(dot(src.rgb, w), 1e-5);
    float extra = max(0.0, y - 0.40);
    float compressed = min(y, 0.40) + extra / (1.0 + 1.55 * protection * extra);
    compressed += protection * 0.14 * extra * smoothstep(3.0, 8.0, extra);
    // Range-weighted samples exclude light sources across a hard boundary.
    float center = max(dot(guide.sample(guide.transform(p)).rgb, w), 1e-5);
    float sum = 0.0, weights = 1.0;
    for (int i = 0; i < 16; ++i) {
        float angle = float(i % 8) * 2.39996323 + float(i / 8) * 3.14159265;
        float2 offset = float2(cos(angle), sin(angle)) * sqrt(float(i % 8 + 1)) * 5.5;
        // Use unblurred taps so the guide cannot spread an emitter into a flat wall.
        float neighbor = dot(source.sample(source.transform(p + offset)).rgb, w);
        float diff = (center - neighbor) / max(center + neighbor, 1e-5);
        float weight = 1.0 - smoothstep(0.12, 0.42, abs(diff));
        sum += weight * diff;
        weights += weight;
    }
    float detail = 2.88 * sum / weights;
    float mask = smoothstep(0.66, 1.5, y) * (1.0 - smoothstep(5.0, 10.0, y));
    float gate = smoothstep(0.004, 0.026, abs(detail));
    compressed *= exp2(clamp(detail, -0.28, 0.28) * protection * mask * gate * 1.85);
    return float4(src.rgb * (compressed / y), src.a);
}

// Sample both sides of the strongest local edge. A true colored surface extends
// into a flank; a narrow magenta/green/cyan fringe deviates from both.
float4 plDefringe(sampler src, destination dest) {
    float2 p = dest.coord();
    float4 center = src.sample(src.transform(p));
    float3 w = float3(0.2290, 0.6917, 0.0793);
    float y = dot(center.rgb, w);
    float3 left = src.sample(src.transform(p - float2(5, 0))).rgb;
    float3 right = src.sample(src.transform(p + float2(5, 0))).rgb;
    float3 down = src.sample(src.transform(p - float2(0, 5))).rgb;
    float3 up = src.sample(src.transform(p + float2(0, 5))).rgb;
    bool horizontal = abs(dot(right - left, w)) > abs(dot(up - down, w));
    float3 a = horizontal ? left : down;
    float3 b = horizontal ? right : up;
    float ya = dot(a, w), yb = dot(b, w);
    float hi = max(ya, yb), lo = min(ya, yb);
    float contrast = (hi - lo) / max(hi, 0.01);
    float edge = smoothstep(0.40, 0.82, contrast) * smoothstep(0.10, 0.48, hi);
    float t = saturate((y - lo) / max(hi - lo, 1e-5));
    float3 predicted = mix(ya < yb ? a : b, ya < yb ? b : a, t);
    predicted *= y / max(dot(predicted, w), 1e-5);
    float3 diff = (center.rgb - predicted) / max(y, 0.04);
    float purpleGreen = abs(0.5 * (diff.r + diff.b) - diff.g);
    float cyan = max(0.0, min(diff.g, diff.b) - diff.r);
    float mask = smoothstep(0.035, 0.18, max(purpleGreen, cyan));
    float3 c = max(center.rgb, 0.0);
    float peak = max(c.r, max(c.g, c.b));
    float saturation = (peak - min(c.r, min(c.g, c.b))) / max(peak, 0.01);
    float protect = 1.0 - smoothstep(0.55, 0.85, saturation);
    float amount = 0.90 * mask * edge * protect * smoothstep(0.01, 0.06, y);
    // Remove only excess chroma; luminance and the original edge position stay fixed.
    float3 delta = predicted - center.rgb;
    return float4(center.rgb + (delta - dot(delta, w)) * amount, center.a);
}

// Blend EV offsets in log luminance. A shared multiplier preserves hue and HDR headroom.
float4 plToneZones(sample_t src, float blacks, float shadows, float highlights, float whites) {
    float y = max(dot(src.rgb, float3(0.2290, 0.6917, 0.0793)), 0.000001);
    float stop = log2(y / 0.18);
    float low = mix(blacks, shadows, smoothstep(-5.0, -2.5, stop));
    float high = mix(highlights, whites, smoothstep(2.0, 4.5, stop));
    float ev = low * (1.0 - smoothstep(-2.5, 0.0, stop)) + high * smoothstep(0.0, 2.0, stop);
    return float4(src.rgb * exp2(ev), src.a);
}

// Work in linear Display P3. Limit detail to coherent edges outside deep shadows.
float4 plFinish(sample_t src, sample_t low, float strength, float amount, float adaptive) {
    float3 w = float3(0.2290, 0.6917, 0.0793);
    float y = max(dot(src.rgb, w), 0.0);
    float delta = dot(src.rgb - low.rgb, w);
    float edge = smoothstep(0.004, 0.035, abs(delta));
    float light = smoothstep(0.012, 0.12, y) * (1.0 - smoothstep(0.75, 1.2, y));
    float haloGuard = 1.0 - smoothstep(0.06, 0.22, abs(delta));
    float gain = clamp(delta, -0.025, 0.025) * edge * light * strength * haloGuard;
    float3 rgb = src.rgb + gain;
    float peak = max(rgb.r, max(rgb.g, rgb.b));
    float roll = smoothstep(0.65, 1.25, peak) * adaptive;
    float chroma = amount - max(amount - 1.0, 0.0) * roll;
    float3 adjusted = (y + gain) + (rgb - (y + gain)) * chroma;
    // Reduce out-of-gamut excursions without clipping individual channels.
    float floorC = min(adjusted.r, min(adjusted.g, adjusted.b));
    float neutral = max(y + gain, 0.0);
    float keep = neutral / max(neutral - min(floorC, 0.0), 1e-6);
    return float4(mix(float3(neutral), adjusted, mix(1.0, keep, adaptive)), src.a);
}

// Suppress shadow chroma independently from fine luminance structure.
float4 plShadowClean(sample_t src, sample_t low, sample_t broad, float luma, float chroma) {
    float3 w = float3(0.2290, 0.6917, 0.0793);
    float y = dot(src.rgb, w), avg = dot(low.rgb, w);
    float wide = dot(broad.rgb, w);
    float mask = (1.0 - smoothstep(0.08, 0.36, avg)) * smoothstep(0.0, 0.008, avg);
    // Compare two low-pass scales. Isolated noisy pixels should not veto filtering.
    float structure = abs(avg - wide) / (0.015 + max(avg, wide));
    float flat = 1.0 - smoothstep(0.08, 0.32, structure);
    float3 neutral = mix(low.rgb / max(avg, 1e-5), broad.rgb / max(wide, 1e-5), flat);
    float3 c = mix(src.rgb, neutral * y, mask * chroma * (0.65 + 0.35 * flat));
    float clean = mix(y, avg, mask * luma * flat);
    return float4(c + clean - y, src.a);
}

// Soft face-centered fill only in shadow. Keep black, specular and background values.
float4 plPortraitFill(sample_t src, float4 ellipse, float ev, destination dest) {
    float radius = length((dest.coord() - ellipse.xy) / ellipse.zw);
    float y = max(dot(src.rgb, float3(0.2290, 0.6917, 0.0793)), 0.0);
    float mask = (1.0 - smoothstep(0.76, 1.75, radius)) * smoothstep(0.001, 0.022, y);
    float gain = exp2(ev * mask);
    float lifted = y * gain / (1.0 + (gain - 1.0) * min(1.0, y / 0.85));
    float3 rgb = mix(src.rgb, float3(y), 0.09 * ev * mask * (1.0 - smoothstep(0.2, 0.65, y)));
    return float4(rgb * (lifted / max(y, 1e-7)), src.a);
}

// Log2 luminance map for multi-scale edge-preserving local tone mapping.
float4 plLogLuma(sample_t source) {
    float3 rgb = max(source.rgb, 0.0);
    float y = dot(rgb, float3(0.2290, 0.6917, 0.0793));
    float l = log2(y + 0.002);
    return float4(l, l, l, 1.0);
}

// SDR and HDR share the same scene-linear development with multi-scale edge-preserving
// local tone mapping (Google HDR+ inspired): compresses regional highlights and lifts
// shadows in high-contrast scenes while preserving local micro-contrast and clean blacks.
// daylight describes the exposure of the scene, not the brightness of a single hot pixel.
float4 plNaturalTone(sample_t source, sample_t envMid, sample_t envBroad,
                     float daylight, float limit, float outputHDR, float protection) {
    float3 rgb = max(source.rgb, 0.0);
    float y = dot(rgb, float3(0.2290, 0.6917, 0.0793));

    // Edge-aware local luminance envelope in stops (log2) to avoid halos across strong edges.
    float logY = log2(y + 0.002);
    float eMid = envMid.r;
    float eBroad = envBroad.r;
    float dMid = (logY - eMid) / 1.25;
    float dBroad = (logY - eBroad) / 1.85;
    float wMid = exp(-0.5 * dMid * dMid);
    float wBroad = exp(-0.5 * dBroad * dBroad);
    float eLocal = (eBroad * wBroad + eMid * wMid + logY * 0.25) / (wBroad + wMid + 0.25);

    // Local shadow lift: strictly targets deep shadows (< -3.4 EV) so mid-grey & skin
    // stay anchored to true-to-life exposure; gated off near true black.
    float shadowNeed = smoothstep(-3.4, -6.2, eLocal);
    float blackGuard = smoothstep(0.0015, 0.016, y);
    float sceneBright = smoothstep(-2.4, -0.3, eBroad);
    float shadowEV = (0.15 + 0.48 * sceneBright) * shadowNeed * blackGuard;

    // Local highlight compression (SDR only): starts above diffuse white (-0.40 EV ≈ 0.76)
    // so white walls/desks/snow reach clean SDR white (0.80-0.86), while over-bright skies,
    // sunlit panels, and windows (> 0.85) are smoothly compressed with full local detail.
    float hlExcess = max(0.0, eLocal - (-0.40));
    float hlComp = (0.42 + 0.36 * protection) * hlExcess / (1.0 + 0.16 * hlExcess);

    // Calibrated global exposure baseline + photographic S-curve mid-tone density:
    // grounds 18% mid-grey & skin while opening full SDR white headroom.
    float key = smoothstep(0.002, 0.077, y);
    float mid = 1.0 - smoothstep(0.15, 0.72, y);
    float density = pow(clamp(y, 0.08, 1.0), 0.18); // ~0.73x at 0.18 mid-grey, 1.0x at white
    float roomBase = (0.72 + 0.14 * smoothstep(0.25, 1.15, y)) * density;
    float outdoorBase = (0.86 + 0.12 * smoothstep(0.015, 0.09, y) * mid) * density;
    float s = y * mix(roomBase, outdoorBase, daylight) * exp2(shadowEV - hlComp);

    // Fixed diffuse-white shoulder: high enough (0.54 linear ≈ 0.76 sRGB) that diffuse white
    // stays crisp & punchy in SDR (WeChat/etc.), rolling speculars smoothly toward 0.92-0.96.
    float bright = max(0.0, s - 0.92);
    s = min(s, 0.92) + bright / (1.0 + 0.40 * protection * bright);
    float shoulder = 0.54;
    float span = 1.0 - shoulder;
    float base = min(s, shoulder) + span * (1.0 - exp(-max(0.0, s - shoulder) / span));
    // Leave separation between pastel sky and the brightest sunlit clouds.
    float sky = smoothstep(0.4, 0.92, y) * (1.0 - smoothstep(1.0, 1.52, y));
    base -= 0.04 * sky * daylight;

    // HDR branch: shares gentle shadow lift with SDR, preserves full physical headroom.
    float yHDR = y * exp2(shadowEV * 0.85);
    float indoor = 0.88 * smoothstep(0.15, 1.2, yHDR);
    float window = (1.06 + 0.68 * mid) * key;
    float strength = log2(limit) / log2(4.8);
    float luminous = yHDR * (1.0 + strength * mix(indoor, window, daylight));
    float start = min(1.85 + 0.48 * daylight, 0.55 * limit);
    float excess = max(0.0, luminous - start);
    luminous = min(luminous, start) + excess / (1.0 + 0.60 * protection * excess / limit * 4.8);
    float knee = 0.5 * limit;
    float extended = min(luminous, knee) + knee * (1.0 - exp(-max(0.0, luminous - knee) / knee));
    float mapped = mix(base, max(base, extended), outputHDR);
    float3 scaled = rgb * (mapped / max(y, 1e-7));
    float color = 1.0 + 0.16 * daylight * smoothstep(0.48, 1.15, y);
    scaled = max(0.0, mapped + (scaled - mapped) * color);

    // Gentle luminance-preserving skin-sector calibration in linear Display P3
    // (removes Bayer RAW green-pale cast under indoor LED/fluorescent lighting;
    // zero effect on neutral greys, skies, foliage, or pure yellows).
    float rg = max(0.0, scaled.r - scaled.g);
    float gb = max(0.0, scaled.g - scaled.b);
    float cSpan = max(scaled.r - min(scaled.g, scaled.b), 1e-5);
    float cRatio = cSpan / max(mapped, 0.03);
    float skinHue = smoothstep(0.12, 0.35, rg / cSpan) * smoothstep(0.10, 0.35, gb / cSpan);
    float skinChroma = smoothstep(0.15, 0.42, cRatio) * (1.0 - smoothstep(1.25, 1.85, cRatio));
    float skinLuma = smoothstep(0.02, 0.10, mapped) * (1.0 - smoothstep(0.60, 0.92, mapped));
    float skinW = skinHue * skinChroma * skinLuma;
    float3 skinFixed = scaled * float3(1.0 + 0.095 * skinW, 1.0 - 0.022 * skinW, 1.0 - 0.055 * skinW);
    float yFix = dot(skinFixed, float3(0.2290, 0.6917, 0.0793));
    scaled = skinFixed * (mapped / max(yFix, 1e-7));

    // Compress chroma towards neutral only when a channel would exceed the output gamut.
    float maxChannel = max(scaled.r, max(scaled.g, scaled.b));
    float room = max(0.0, mix(1.0, limit, outputHDR) - mapped);
    float chroma = min(1.0, room / max(maxChannel - mapped, 1e-6));
    return float4(mix(float3(mapped), scaled, chroma), source.a);
}

/// HDR version of an SDR look: scale the look by the HDR/SDR luminance ratio of the
/// un-styled developments (ratio >= 1, so the look only gains highlight headroom).
float4 plCarryHeadroom(sample_t look, sample_t sdr, sample_t hdr, float limit) {
    float3 w = float3(0.2290, 0.6917, 0.0793);
    float ls = max(dot(max(sdr.rgb, 0.0), w), 1e-4);
    float lh = max(dot(max(hdr.rgb, 0.0), w), 0.0);
    float r = clamp(lh / ls, 1.0, 16.0);
    float peak = max(look.r, max(look.g, look.b));
    return float4(look.rgb * min(r, limit / max(peak, 1e-5)), look.a);
}

/// Apple legacy HDRGainMap (sRGB-encoded linear gain in [0, 1]).
/// Reconstructs HDR as: hdr = sdr * (1 + (headroom - 1) * linearGain).
float4 plAppleGainMap(sample_t sdr, sample_t hdr, float headroom) {
    float3 w = float3(0.2290, 0.6917, 0.0793);
    float ys = max(dot(max(sdr.rgb, 0.0), w), 0.0);
    float yh = max(dot(max(hdr.rgb, 0.0), w), 0.0);
    float ratio = ys > 1e-4 ? yh / ys : 1.0;
    float g = clamp((ratio - 1.0) / max(headroom - 1.0, 1e-4), 0.0, 1.0);
    float enc = g <= 0.0031308 ? 12.92 * g : 1.055 * pow(g, 1.0 / 2.4) - 0.055;
    return float4(enc, enc, enc, 1.0);
}

/// Real-time Focus Peaking overlay for live viewfinder (Sobel edge magnitude on luma).
float4 plFocusPeaking(sampler source, float threshold, float4 peakColor, destination dest) {
    float2 p = dest.coord();
    float3 w = float3(0.2290, 0.6917, 0.0793);
    float4 center = source.sample(source.transform(p));
    float tl = dot(max(source.sample(source.transform(p + float2(-1.5, -1.5))).rgb, 0.0), w);
    float tc = dot(max(source.sample(source.transform(p + float2( 0.0, -1.5))).rgb, 0.0), w);
    float tr = dot(max(source.sample(source.transform(p + float2( 1.5, -1.5))).rgb, 0.0), w);
    float ml = dot(max(source.sample(source.transform(p + float2(-1.5,  0.0))).rgb, 0.0), w);
    float mr = dot(max(source.sample(source.transform(p + float2( 1.5,  0.0))).rgb, 0.0), w);
    float bl = dot(max(source.sample(source.transform(p + float2(-1.5,  1.5))).rgb, 0.0), w);
    float bc = dot(max(source.sample(source.transform(p + float2( 0.0,  1.5))).rgb, 0.0), w);
    float br = dot(max(source.sample(source.transform(p + float2( 1.5,  1.5))).rgb, 0.0), w);
    float gx = -tl - 2.0 * ml - bl + tr + 2.0 * mr + br;
    float gy = -tl - 2.0 * tc - tr + bl + 2.0 * bc + br;
    float edge = sqrt(gx * gx + gy * gy);
    float mask = smoothstep(threshold, threshold * 2.2, edge);
    return float4(mix(center.rgb, peakColor.rgb, mask * 0.90), center.a);
}

/// Real-time Highlight Clipping Zebra overlay for live viewfinder (45-degree diagonal stripes).
float4 plHighlightZebra(sample_t source, float threshold, float phase, destination dest) {
    float peak = max(source.r, max(source.g, source.b));
    if (peak < threshold) { return source; }
    float2 p = dest.coord();
    float stripe = fmod(p.x + p.y + phase, 14.0);
    float3 zebraColor = stripe < 6.0 ? float3(1.0, 0.18, 0.24) : float3(1.0, 0.96, 0.96);
    float strength = smoothstep(threshold, threshold + 0.04, peak);
    return float4(mix(source.rgb, zebraColor, strength * 0.78), source.a);
}

}
}

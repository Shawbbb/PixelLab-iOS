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
    float w = smoothstep(lo, hi, m);
    return float4(mix(a.rgb, b.rgb, w), a.a);
}

/// HDR version of an SDR look: scale the look by the HDR/SDR luminance ratio of the
/// un-styled developments (ratio >= 1, so the look only gains highlight headroom).
float4 plCarryHeadroom(sample_t look, sample_t sdr, sample_t hdr) {
    float3 w = float3(0.2126, 0.7152, 0.0722);
    float ls = max(dot(max(sdr.rgb, 0.0), w), 1e-4);
    float lh = max(dot(max(hdr.rgb, 0.0), w), 0.0);
    float r = clamp(lh / ls, 1.0, 16.0);
    return float4(look.rgb * r, look.a);
}

}
}

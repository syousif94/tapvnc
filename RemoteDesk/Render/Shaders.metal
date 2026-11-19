#include <metal_stdlib>
using namespace metal;

struct TileUniforms {
    float4 dstRect;     // x0, y0, x1, y1 in NDC
    float2 uvMax;       // portion of the texture to sample (crops CTU padding)
    int    mode;        // 0 = biplanar YCbCr full range, 1 = biplanar video range, 2 = BGRA
    int    pad;
};

struct VOut {
    float4 position [[position]];
    float2 uv;
};

vertex VOut tileVertex(uint vid [[vertex_id]], constant TileUniforms &u [[buffer(0)]]) {
    // Triangle strip: (0,0) (1,0) (0,1) (1,1) in quad space; v grows downward.
    float2 q = float2(vid & 1, vid >> 1);
    VOut o;
    o.position = float4(mix(u.dstRect.x, u.dstRect.z, q.x), mix(u.dstRect.y, u.dstRect.w, q.y), 0, 1);
    o.uv = q * u.uvMax;
    return o;
}

fragment float4 tileFragment(VOut in [[stage_in]],
                             constant TileUniforms &u [[buffer(0)]],
                             texture2d<float> luma [[texture(0)]],
                             texture2d<float> chroma [[texture(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    if (u.mode == 2) {
        return float4(luma.sample(s, in.uv).rgb, 1.0);
    }
    float y = luma.sample(s, in.uv).r;
    float2 cbcr = chroma.sample(s, in.uv).rg;
    if (u.mode == 1) {
        y = (y - 16.0 / 255.0) * (255.0 / 219.0);
        cbcr = (cbcr - 16.0 / 255.0) * (255.0 / 224.0);
    }
    float cb = cbcr.x - 0.5;
    float cr = cbcr.y - 0.5;
    // BT.709
    float r = y + 1.5748 * cr;
    float g = y - 0.1873 * cb - 0.4681 * cr;
    float b = y + 1.8556 * cb;
    return float4(saturate(float3(r, g, b)), 1.0);
}

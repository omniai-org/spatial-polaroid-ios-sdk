#include <metal_stdlib>
using namespace metal;

struct Splat {
    float4 position [[position]];
    float2 center [[flat]];
    float3 conic [[flat]];
    float4 rgbOpacity [[flat]];
    float z [[flat]];
};

static Splat splatVertex(uint vertexID, uint id, device const float4 *data, float2 size) {
    float4 a = data[3 * id], b = data[3 * id + 1], c = data[3 * id + 2];
    float2 lo = max(float2(0), trunc(a.xy - b.yz));
    float2 hi = min(size, trunc(a.xy + b.yz) + 1);
    const float2 corners[6] = {{0,0}, {1,0}, {0,1}, {0,1}, {1,0}, {1,1}};
    float2 p = mix(lo, hi, corners[vertexID]);
    return {float4(2 * p.x / size.x - 1, 1 - 2 * p.y / size.y, 0, 1),
            a.xy, float3(a.zw, b.x), float4(c.xyz, b.w), c.w};
}

vertex Splat vertexSplat(uint vertexID [[vertex_id]], uint id [[instance_id]],
                        device const float4 *data [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
    return splatVertex(vertexID, id, data, size);
}

float opacity(Splat in) {
    float2 d = in.position.xy - in.center;
    float power = in.conic.x * d.x * d.x + 2 * in.conic.y * d.x * d.y + in.conic.z * d.y * d.y;
    if (power > 18) discard_fragment();
    float alpha = min(.99f, in.rgbOpacity.w * exp(-.5f * power));
    if (alpha < 1.f / 255.f) discard_fragment();
    return alpha;
}

struct Layers {
    float4 rgba [[color(0)]];
    float4 moment [[color(1)]];
};
fragment Layers jointPass(Splat in [[stage_in]]) {
    float alpha = opacity(in);
    return {float4(in.rgbOpacity.xyz, alpha), float4(in.z, 0, 0, alpha)};
}


// Record the nearest visible support before the reference photo changes the colors.
kernel void visibleDisparity(texture2d_array<float, access::read> moment [[texture(0)]],
                            texture2d<float, access::write> output [[texture(1)]],
                            uint2 p [[thread_position_in_grid]]) {
    float visible = 0;
    for (int layer = 15; layer >= 0; --layer) {
        float2 m = moment.read(p, uint(layer)).ra;
        if (m.x <= 0 || m.y <= 0) continue;
        visible += m.y * (1 - visible);
        if (visible > .02f) {
            output.write(float4(m.y / m.x), p);
            return;
        }
    }
    output.write(float4(0), p);
}

// Two separable max filters create a 6px guard and a 2px color-only feather.
kernel void expandOccluder(texture2d<float, access::read> input [[texture(0)]],
                           texture2d<float, access::write> output [[texture(1)]],
                           constant int2 &axis [[buffer(0)]],
                           uint2 p [[thread_position_in_grid]]) {
    int2 limit = int2(input.get_width(), input.get_height()) - 1;
    float2 nearest = 0;
    for (int d = -8; d <= 8; ++d) {
        float2 sample = input.read(uint2(clamp(int2(p) + axis * d, int2(0), limit))).rg;
        if (abs(d) <= 6) nearest.x = max(nearest.x, sample.x);
        nearest.y = max(nearest.y, sample.y);
    }
    output.write(float4(nearest, 0, 0), p);
}

// Correct supported surfaces inside the source crop. Keep the original
// alpha footprint and the Gaussian colors in the overscan region.
kernel void attachPhoto(texture2d_array<float, access::read> color [[texture(0)]],
                        texture2d<float, access::read> photo [[texture(1)]],
                        texture2d_array<float, access::write> output [[texture(2)]],
                        texture2d_array<float, access::read> moments [[texture(3)]],
                        texture2d<float, access::read> guardBand [[texture(4)]],
                        texture2d<float, access::write> detailMask [[texture(5)]],
                        constant uint &pad [[buffer(0)]],
                        constant float &sameSurface [[buffer(1)]],
                        uint2 p [[thread_position_in_grid]]) {
    int front = -1;
    float bestWeight = 0, selectedTransmission = 1;
    float4 composite = 0;
    bool inside = all(p >= pad) && all(p < uint2(photo.get_width(), photo.get_height()) + pad);
    if (inside) {
        float transmission = 1;
        for (int layer = 15; layer >= 0; --layer) {
            float4 value = color.read(p, uint(layer));
            float visibleWeight = value.a * transmission;
            if (value.a > .5f && visibleWeight > bestWeight) {
                front = layer;
                bestWeight = visibleWeight;
                selectedTransmission = transmission;
            }
            composite += value * transmission;
            transmission *= 1 - value.a;
        }
    }
    float3 correction = 0;
    if (inside) detailMask.write(float4(0), p - pad);
    if (front >= 0) {
        float2 m = moments.read(p, uint(front)).ra;
        float inverseDepth = m.x > 0 ? m.y / m.x : 0;
        float2 nearer = guardBand.read(p).rg - inverseDepth;
        float occlusion = nearer.x > sameSurface ? 0.f
            : 1 - smoothstep(sameSurface, 2 * sameSurface, nearer.y);
        float alpha = color.read(p, uint(front)).a;
        float edgeAlpha = alpha;
        const int2 directions[8] = {{-1,0},{1,0},{0,-1},{0,1},{-1,-1},{-1,1},{1,-1},{1,1}};
        int2 cropEdge = int2(photo.get_width(), photo.get_height()) - 1;
        int2 sourcePoint = int2(p - pad);
        for (uint i = 0; i < 8; ++i) {
            int2 tap = clamp(sourcePoint + directions[i] * 4, int2(0), cropEdge);
            edgeAlpha = min(edgeAlpha, color.read(uint2(tap) + pad, uint(front)).a);
        }
        int2 border = min(sourcePoint, cropEdge - sourcePoint);
        float crop = smoothstep(4.f, 10.f, float(min(border.x, border.y)));
        float strength = clamp((alpha - .5f) / .35f, 0.f, 1.f) *
                         smoothstep(.5f, .85f, edgeAlpha) * occlusion * crop;
        float3 source = photo.read(p - pad).rgb;
        float transfer = strength * composite.a / max(selectedTransmission, .2f);
        correction = (source * composite.a - composite.rgb) * strength / max(selectedTransmission, .2f);
        detailMask.write(float4(float(front) / 255, min(transfer, 1.f), 0, 0), p - pad);
    }
    for (uint layer = 0; layer < 16; ++layer) {
        float4 value = color.read(p, layer);
        if (int(layer) == front) value.rgb = clamp(value.rgb + correction, 0.f, value.a);
        output.write(value, p, layer);
    }
}

struct Picture {
    float4 position [[position]];
    float2 uv;
    float depth;
};

vertex Picture pictureVertex(uint id [[vertex_id]]) {
    const float2 corners[3] = {{0,0}, {2,0}, {0,2}};
    float2 uv = corners[id];
    return {float4(2*uv.x-1, 1-2*uv.y, 0, 1), uv, 0};
}

// Fill unresolved disocclusions from far, high-confidence model colors.
kernel void seedBackdrop(texture2d_array<float, access::read> color [[texture(0)]],
                         texture2d_array<float, access::read> moments [[texture(1)]],
                         texture2d<float, access::write> output [[texture(2)]],
                         constant float &reference [[buffer(0)]],
                         uint2 p [[thread_position_in_grid]]) {
    float4 result = 0;
    for (uint layer = 0; layer < 16; ++layer) {
        float2 m = moments.read(p, layer).ra;
        if (m.x > 0 && m.y / m.x <= reference * .97f) {
            float4 value = color.read(p, layer);
            result = value + result * (1 - value.a);
        }
    }
    output.write(result.a > .35f ? result : float4(0), p);
}

fragment float4 backdropFragment(Picture in [[stage_in]], texture2d<float> backdrop [[texture(0)]],
                                 constant float2 &crop [[buffer(0)]]) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge, mip_filter::nearest);
    float2 uv = (in.uv - .5f) * crop + .5f;
    for (uint mip = 0; mip < backdrop.get_num_mip_levels(); ++mip) {
        float4 sample = backdrop.sample(linear, uv, level(float(mip)));
        if (sample.a > .015f) return float4(sample.rgb / sample.a, 1);
    }
    return float4(0.16f, 0.16f, 0.16f, 1);
}

// Same shared-vertex perspective projection as the Rolulo layer player.
vertex Picture layerVertex(uint id [[vertex_id]], device const float *vertices [[buffer(0)]],
                           constant float4 *camera [[buffer(1)]]) {
    device const float *v = vertices + 5 * id;
    float3 p = float3(v[0], v[1], v[2]) - camera[3].xyz;
    float3 q = float3(dot(p, camera[0].xyz), dot(p, camera[1].xyz), dot(p, camera[2].xyz));
    return {float4(camera[0].w * q.x, -camera[1].w * q.y, .5f * q.z, q.z), float2(v[3], v[4]), p.z + camera[3].z};
}

fragment float4 layerFragment(Picture in [[stage_in]], texture2d_array<float> color [[texture(0)]],
                              constant uint &slice [[buffer(0)]],
                              constant float4 &scan [[buffer(1)]]) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    float4 surface = color.sample(linear, in.uv, slice);
    if (scan.y <= 0 || surface.a <= 0) return surface;
    float disparity = 1 / max(in.depth * scan.z, .0001f);
    float delta = disparity - scan.x;
    float glow = exp(-delta * delta / .020f) * scan.y;
    float3 prism = .55f + .45f * cos(6.2831853f * (in.uv.x + delta * 1.5f + float3(0, .67f, .33f)));
    surface.rgb = mix(surface.rgb, prism * surface.a, glow * .48f);
    return surface;
}


// Rasterize the existing mesh at the encoder size. Layer ownership and edge
// protection are baked once. Only the original's high-frequency detail is added.
fragment float4 exportLayerFragment(Picture in [[stage_in]],
                                    texture2d_array<float> color [[texture(0)]],
                                    texture2d<float> mask [[texture(1)]],
                                    texture2d<float> original [[texture(2)]],
                                    texture2d<float> reference [[texture(3)]],
                                    constant uint &slice [[buffer(0)]],
                                    constant float2 &crop [[buffer(2)]]) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    float4 surface = color.sample(linear, in.uv, slice);
    float2 uv = (in.uv - .5f) / crop + .5f;
    if (surface.a <= 0 || any(uv < 0) || any(uv > 1)) return surface;

    float2 position = uv * float2(mask.get_width(), mask.get_height()) - .5f;
    int2 base = int2(floor(position));
    float2 frac = fract(position);
    int2 limit = int2(mask.get_width(), mask.get_height()) - 1;
    float weight = 0;
    for (int y = 0; y < 2; ++y) for (int x = 0; x < 2; ++x) {
        float2 sample = mask.read(uint2(clamp(base + int2(x, y), int2(0), limit))).rg;
        if (uint(round(sample.x * 255)) == slice)
            weight += sample.y * (x ? frac.x : 1 - frac.x) * (y ? frac.y : 1 - frac.y);
    }
    float3 detail = original.sample(linear, uv).rgb - reference.sample(linear, uv).rgb;
    surface.rgb = clamp(surface.rgb + detail * weight, 0.f, surface.a);
    return surface;
}

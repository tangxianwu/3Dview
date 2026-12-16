#include <metal_stdlib>
using namespace metal;

struct BackgroundUniforms {
    float4 topColor;
    float4 bottomColor;
    float4 glowColor;
    float4 params; // x: 柔光强度, y: 暗角强度
};

struct BackgroundOut {
    float4 position [[position]];
    float2 uv;
};

vertex BackgroundOut backgroundVertex(uint index [[vertex_id]]) {
    constexpr float2 positions[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    const float2 pos = positions[index];
    return {
        float4(pos, 1.0, 1.0),
        pos * 0.5 + 0.5
    };
}

fragment half4 backgroundFragment(BackgroundOut input [[stage_in]],
                                  constant BackgroundUniforms &bg [[buffer(0)]]) {
    const float t = clamp(input.uv.y, 0.0, 1.0);
    float3 base = mix(bg.bottomColor.rgb, bg.topColor.rgb, smoothstep(0.0, 1.0, t));

    const float2 delta = (input.uv - float2(0.52, 0.56)) * float2(1.0, 0.85);
    const float glow = exp(-dot(delta, delta) * 3.6) * bg.params.x;
    base += bg.glowColor.rgb * glow;

    const float2 centerOffset = input.uv - float2(0.5, 0.5);
    const float vignette = 1.0 - dot(centerOffset, centerOffset) * bg.params.y;
    return half4(half3(max(base * vignette, float3(0.0))), 1.0);
}

struct Vertex {
    packed_float3 position;
    packed_float3 normal;
    packed_float3 color;
};

struct Camera {
    float4 right;
    float4 up;
    float4 back;
    float4 projection;
};

struct Surface {
    float4 position [[position]];
    float3 normal;
    float3 color;
};

float4 project(float3 p, constant Camera &c) {
    return float4(
        (dot(p, c.right.xyz) + c.right.w) * c.projection.x,
        (dot(p, c.up.xyz) + c.up.w) * c.projection.y,
        0.5 - dot(p, c.back.xyz) * 0.48,
        1
    );
}

vertex Surface surfaceVertex(uint index [[vertex_id]],
                             const device Vertex *vertices [[buffer(0)]],
                             constant Camera &camera [[buffer(1)]]) {
    const Vertex input = vertices[index];
    const float3 n = input.normal;
    return {
        project(input.position, camera),
        float3(dot(n, camera.right.xyz), dot(n, camera.up.xyz), dot(n, camera.back.xyz)),
        input.color
    };
}

fragment half4 surfaceFragment(Surface input [[stage_in]], bool front [[front_facing]]) {
    const float nLen = length(input.normal);
    const float3 baseNormal = nLen > 1e-5 ? (input.normal / nLen) : float3(0.0, 0.0, 1.0);
    const float3 normal = baseNormal * (front ? 1.0 : -1.0);
    const float key = max(dot(normal, normalize(float3(-0.48, 0.66, 0.96))), 0.0);
    const float fill = max(dot(normal, normalize(float3(0.68, -0.34, 0.70))), 0.0);
    const float hemi = 0.5 + 0.5 * normal.y;
    const float3 ambient = mix(float3(0.32, 0.34, 0.38), float3(0.42, 0.44, 0.48), hemi);
    const float specular = pow(max(dot(normal, normalize(float3(-0.22, 0.36, 1.0))), 0.0), 36.0);
    const float fresnel = pow(1.0 - clamp(abs(normal.z), 0.0, 1.0), 3.0);
    const float3 lit = input.color * (ambient + 0.50 * key + 0.16 * fill)
        + float3(0.11) * specular
        + float3(0.055, 0.065, 0.08) * fresnel;
    return half4(half3(lit), 1.0);
}

struct PointSample {
    float4 position [[position]];
    float size [[point_size]];
    float3 color;
};

vertex PointSample pointVertex(uint index [[vertex_id]],
                               const device Vertex *vertices [[buffer(0)]],
                               constant Camera &camera [[buffer(1)]]) {
    const Vertex input = vertices[index];
    return {project(input.position, camera), 3.0, input.color};
}

fragment half4 pointFragment(PointSample input [[stage_in]]) {
    return half4(half3(input.color), 1.0);
}

vertex float4 edgeVertex(uint index [[vertex_id]],
                         const device packed_float3 *vertices [[buffer(0)]],
                         constant Camera &camera [[buffer(1)]]) {
    float4 position = project(vertices[index], camera);
    position.z -= 0.000035;
    return position;
}

fragment half4 edgeFragment(constant float4 &color [[buffer(0)]]) {
    return half4(color);
}

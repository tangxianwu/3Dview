#include <metal_stdlib>
using namespace metal;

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
    const float3 normal = normalize(input.normal) * (front ? 1.0 : -1.0);
    const float key = max(dot(normal, normalize(float3(-0.48, 0.65, 1.0))), 0.0);
    const float fill = max(dot(normal, normalize(float3(0.65, -0.36, 0.72))), 0.0);
    const float specular = pow(max(dot(normal, normalize(float3(-0.23, 0.35, 1.0))), 0.0), 32.0);
    return half4(half3(input.color * (0.40 + 0.52 * key + 0.14 * fill) + 0.10 * specular), 1);
}

vertex float4 edgeVertex(uint index [[vertex_id]],
                         const device packed_float3 *vertices [[buffer(0)]],
                         constant Camera &camera [[buffer(1)]]) {
    float4 position = project(vertices[index], camera);
    position.z -= 0.000035;
    return position;
}

fragment half4 edgeFragment(constant float4 & color [[buffer(0)]]) {
    return half4(color);
}

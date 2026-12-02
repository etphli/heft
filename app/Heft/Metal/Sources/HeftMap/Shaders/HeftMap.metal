// HeftMap — instanced treemap boxes.
//
// One draw call renders every box straight from the core's flat layout buffers
// (5 floats of geometry, 1 category, 1 node id per box) plus one extra instance for the
// plinth underneath. Edges are drawn analytically in the fragment shader (distance to the
// face border measured in pixels), so no separate outline pass is needed.
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4x4 viewProjection;
    float4 cameraPosition;
    float4 lightDirection;
    float4 sceneTransform;   // normalized footprint: n' = n * xy + zw
    float4 edgeColor;
    float4 rimColor;
    float4 selectionColor;
    float4 plinthColor;
    float4 backgroundColor;
    float layoutAspect;
    float heightScale;
    float heightAnimation;
    float minimumHeight;
    float inset;
    float patternPeriod;
    float edgeWidth;
    float patternBoost;
    uint boxCount;
    uint hoveredIndex;
    uint selectedIndex;
    uint flags;              // bit 0: flat mode, bit 1: emphasis active
};

struct CategoryStyle {
    float4 color;
    float4 params;           // x: pattern id, y: pattern strength
};

struct VertexOut {
    float4 position [[position]];
    float3 world;
    float2 faceUV;
    float2 faceSize [[flat]];
    float3 normal [[flat]];
    uint instance [[flat]];
    uint face [[flat]];
};

// Five faces (no bottom), two triangles each, in unit-cube coordinates.
constant float3 kCube[30] = {
    // top (+y)
    {0,1,0}, {0,1,1}, {1,1,1},  {0,1,0}, {1,1,1}, {1,1,0},
    // +x
    {1,0,0}, {1,1,0}, {1,1,1},  {1,0,0}, {1,1,1}, {1,0,1},
    // -x
    {0,0,0}, {0,0,1}, {0,1,1},  {0,0,0}, {0,1,1}, {0,1,0},
    // +z
    {0,0,1}, {1,0,1}, {1,1,1},  {0,0,1}, {1,1,1}, {0,1,1},
    // -z
    {0,0,0}, {0,1,0}, {1,1,0},  {0,0,0}, {1,1,0}, {1,0,0},
};
constant float3 kNormals[5] = { {0,1,0}, {1,0,0}, {-1,0,0}, {0,0,1}, {0,0,-1} };

constant uint kNone = 0xFFFFFFFF;

vertex VertexOut map_vertex(uint vid [[vertex_id]],
                            uint iid [[instance_id]],
                            constant Uniforms &u [[buffer(0)]],
                            const device float *geometry [[buffer(1)]])
{
    float4 r;      // normalized x, y, w, d
    float h;
    float yBase = 0;
    bool plinth = iid >= u.boxCount;
    if (plinth) {
        float pad = 0.018;
        r = float4(-pad, -pad, 1 + 2 * pad, 1 + 2 * pad);
        h = 0.03;
        yBase = -0.03;
    } else {
        const device float *g = geometry + iid * 5;
        r = float4(g[0], g[1], g[2], g[3]);
        float metric = (u.flags & 1u) ? 0.0 : clamp(g[4], 0.0, 1.0);
        h = (u.minimumHeight + metric * u.heightScale) * u.heightAnimation;
    }
    r.xy = r.xy * u.sceneTransform.xy + u.sceneTransform.zw;
    r.zw = r.zw * u.sceneTransform.xy;

    float3 origin = float3((r.x - 0.5) * u.layoutAspect, yBase, r.y - 0.5);
    float3 size = float3(r.z * u.layoutAspect, h, r.w);
    if (!plinth) {
        float ins = min(u.inset, 0.18 * min(size.x, size.z));
        origin.xz += ins;
        size.xz = max(size.xz - 2 * ins, float2(0));
    }

    uint face = vid / 6;
    float3 c = kCube[vid];
    float3 world = origin + c * size;

    VertexOut out;
    out.position = u.viewProjection * float4(world, 1);
    out.world = world;
    out.normal = kNormals[face];
    out.face = face;
    out.instance = iid;
    if (face == 0)      { out.faceUV = c.xz; out.faceSize = size.xz; }
    else if (face <= 2) { out.faceUV = c.zy; out.faceSize = size.zy; }
    else                { out.faceUV = c.xy; out.faceSize = size.xy; }
    return out;
}

// Distance in pixels from this fragment to the nearest edge of its face.
static float edgeDistancePixels(VertexOut in) {
    float2 d2 = min(in.faceUV, 1 - in.faceUV) * in.faceSize;
    float d = min(d2.x, d2.y);
    return d / max(fwidth(d), 1e-6);
}

static float patternMask(uint pattern, float2 p) {
    float2 w = fwidth(p);
    switch (pattern) {
        case 1: { // diagonal stripes
            float s = fract(p.x + p.y);
            float aa = (w.x + w.y);
            return smoothstep(0.5 - aa, 0.5 + aa, s) * (1 - smoothstep(1 - aa, 1.0, s));
        }
        case 2: { // dots
            float2 cell = fract(p) - 0.5;
            float r = length(cell);
            float aa = max(w.x, w.y);
            return 1 - smoothstep(0.2 - aa, 0.2 + aa, r);
        }
        case 3: { // crosshatch
            float aa = (w.x + w.y);
            float a = abs(fract(p.x + p.y) - 0.5);
            float b = abs(fract(p.x - p.y) - 0.5);
            return max(1 - smoothstep(0.1 - aa, 0.1 + aa, a), 1 - smoothstep(0.1 - aa, 0.1 + aa, b));
        }
        case 4: { // fine lines
            float aa = w.y * 2;
            float a = abs(fract(p.y * 2) - 0.5);
            return 1 - smoothstep(0.12 - aa, 0.12 + aa, a);
        }
        default: return 0;
    }
}

fragment float4 map_fragment(VertexOut in [[stage_in]],
                             constant Uniforms &u [[buffer(0)]],
                             constant CategoryStyle *styles [[buffer(1)]],
                             const device uint *categories [[buffer(2)]],
                             const device uchar *emphasis [[buffer(3)]])
{
    bool plinth = in.instance >= u.boxCount;
    bool selected = in.instance == u.selectedIndex && u.selectedIndex != kNone;
    bool hovered = in.instance == u.hoveredIndex && u.hoveredIndex != kNone;
    bool dimmed = !plinth && !selected && (u.flags & 2u) && emphasis[in.instance] == 0;

    float3 base;
    uint pattern = 0;
    float strength = 0;
    if (plinth) {
        base = u.plinthColor.rgb;
    } else {
        uint cat = categories[in.instance];
        cat = cat < 7 ? cat : 2;
        base = styles[cat].color.rgb;
        pattern = uint(styles[cat].params.x);
        strength = styles[cat].params.y * u.patternBoost;
    }

    // Matte light: key light plus soft ambient; side faces get a gentle ground occlusion.
    float3 n = in.normal;
    float diffuse = max(dot(n, u.lightDirection.xyz), 0.0);
    float light = 0.58 + 0.42 * diffuse;
    if (in.face != 0) {
        light *= mix(0.72, 1.0, saturate(in.faceUV.y));
    }
    float3 color = base * light;

    if (in.face == 0 && pattern != 0) {
        float m = patternMask(pattern, in.world.xz / u.patternPeriod);
        color = mix(color, color * 0.55, m * strength * 2.0);
    }

    if (hovered && !plinth) color = mix(color, float3(1), 0.16);
    if (dimmed) color = mix(color, u.backgroundColor.rgb, 0.72);

    // Analytic edges: dark seams on sides, a faint rim on top, a ring for the selection.
    float px = edgeDistancePixels(in);
    float edgeW = u.edgeWidth;
    float edge = 1 - smoothstep(edgeW - 0.5, edgeW + 0.5, px);
    if (in.face == 0) {
        color = mix(color, u.rimColor.rgb, edge * u.rimColor.a * (dimmed ? 0.3 : 1.0));
    } else {
        color = mix(color, u.edgeColor.rgb, edge * u.edgeColor.a);
    }
    if (selected) {
        float ring = 1 - smoothstep(2.0, 3.0, px);
        color = mix(color, u.selectionColor.rgb, ring);
    }
    return float4(color, 1);
}

// Picking pass: writes instance + 1 (0 = nothing) into an R32Uint target.
fragment uint map_pick_fragment(VertexOut in [[stage_in]],
                                constant Uniforms &u [[buffer(0)]])
{
    return in.instance >= u.boxCount ? 0u : in.instance + 1u;
}

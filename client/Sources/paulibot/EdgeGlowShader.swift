// Screen-edge glow shader (Metal Shading Language source, compiled at runtime so the app stays a single binary without extra shader assets).
// Renders a fullscreen triangle and computes glow intensity and color analytically from each pixel's distance to the screen edges (no blur or textures):
//   - Crisp inner rim (`core`), fast-decaying inner glow (`halo`), and softer wider falloff (`mist`);
//   - Color flows around the perimeter (`flow`) with moving luminous bands and gentle breathing (`breath`);
//   - While active (operating the computer), two tailed highlights orbit in opposite directions (`comet`);
//   - Pulses briefly on each action (`pulse`); fades in/out and expands inward from a thin line (`envelope`).
// Outputs premultiplied RGBA so unlit regions are completely transparent.
//
// Design references (all MIT-licensed; reimplemented from scratch with attribution preserved):
//   - ADsurfb0ard/aurora-siri (Copyright (c) 2026 adsurfb0ard): layered core + halo + mist shader on a rounded-box SDF;
//   - yu-day/EdgeGlowView (Copyright (c) 2025 WANG YU): twin counter-orbiting edge comets;
//   - servitola/ScreenGlow.spoon (Copyright (c) 2026 servitola): distinct thinking / acting / waiting states and action pulse (in EdgeGlow.swift).
// All referenced licenses have been verified.

let edgeGlowShaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct GlowUniforms {
    float2 size;       // Screen dimensions (points)
    float envelope;    // 0...1 overall visibility envelope
    float energy;      // 0...1 calm (thinking) -> active (acting)
    float pulse;       // 0...1 transient flash on action
    float flow;        // Perimeter color-flow phase (cycles)
    float breath;      // Breathing phase (radians)
    float comet;       // Twin-comet orbit phase (cycles)
    float gain;        // Intensity brightness multiplier
    float spread;      // Intensity halo-width multiplier
    float corner;      // Screen corner radius (points)
    float still;       // 1 = Reduce Motion: disable spread/flow/breath animation, fade only
};

struct GlowVertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex GlowVertexOut glowVertex(uint id [[vertex_id]]) {
    // Oversized triangle covering the full viewport
    const float2 points[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    GlowVertexOut out;
    out.position = float4(points[id], 0.0, 1.0);
    out.uv = float2(points[id].x * 0.5 + 0.5, 0.5 - points[id].y * 0.5);
    return out;
}

// Neon palette: cyan -> blue -> violet -> magenta -> coral -> amber, ping-ponging back to cyan to avoid muddy green wraparound.
constant float3 kNeon[6] = {
    float3(0.07, 0.86, 1.00),
    float3(0.25, 0.52, 1.00),
    float3(0.60, 0.33, 1.00),
    float3(1.00, 0.27, 0.84),
    float3(1.00, 0.42, 0.50),
    float3(1.00, 0.64, 0.30)
};

static float3 neonColor(float x) {
    float t = abs(fract(x) * 2.0 - 1.0) * 5.0;
    int i = min(int(t), 4);
    float f = t - float(i);
    f = f * f * (3.0 - 2.0 * f);
    return mix(kNeon[i], kNeon[i + 1], f);
}

// Signed distance to a rounded rectangle: positive outside, negative inside
static float roundedBoxDistance(float2 p, float2 halfSize, float radius) {
    float2 q = abs(p) - halfSize + radius;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

// Comet brightness profile along perimeter: s > 0 trails behind into a fading tail; s < 0 falls off sharply for a rounded head
static float cometProfile(float s) {
    return s > 0.0 ? exp(-s / 0.075) : exp(-(s * s) / 0.00018);
}

fragment float4 glowFragment(GlowVertexOut in [[stage_in]], constant GlowUniforms &u [[buffer(0)]]) {
    const float twoPi = 6.2831853;
    float2 halfSize = max(u.size * 0.5, float2(1.0));
    float2 p = (in.uv - 0.5) * u.size;
    float d = -roundedBoxDistance(p, halfSize, u.corner);        // Distance inward from screen edge (points; positive inside)
    if (d < -1.0 || d > 240.0 * u.spread || u.envelope <= 0.002) { return float4(0.0); }
    float inside = smoothstep(-0.5, 0.25, d);
    float dist = max(d, 0.0);

    float env = u.envelope * u.envelope * (3.0 - 2.0 * u.envelope);
    float grow = mix(mix(0.4, 1.0, env), 1.0, u.still);          // Appear as a thin edge line first, then bloom inward
    float w = u.spread * grow * (1.0 + 0.3 * u.pulse);

    // Normalized perimeter position 0...1 (aspect-normalized so travel speed is even across all four edges)
    float ph = atan2(p.y / halfSize.y, p.x / halfSize.x) * (1.0 / twoPi) + 0.5;

    // Flowing hue with gentle organic modulation rather than a uniform spinning rainbow
    float hue = 2.0 * ph + 2.0 * u.flow + 0.05 * sin(twoPi * (3.0 * ph - 2.0 * u.flow));
    float3 color = neonColor(hue);

    // Slowly drifting brightness waves around the border
    float mass = 0.74 + 0.16 * sin(twoPi * (2.0 * ph - 1.3 * u.flow) + 1.1)
                      + 0.10 * sin(twoPi * (3.0 * ph + 0.9 * u.flow) + 2.3);

    // Two tailed comets orbiting in opposite directions (strongest while acting)
    float sA = fract(u.comet - ph + 0.5) - 0.5;
    float sB = fract(ph - (0.5 - u.comet) + 0.5) - 0.5;
    float comets = (cometProfile(sA) + cometProfile(sB)) * mix(0.4, 1.0, u.energy);
    // Combine horizontal and vertical edge falloffs probabilistically so corners stay soft instead of showing a 45° crease
    float dx = max(halfSize.x - abs(p.x), 0.0);
    float dy = max(halfSize.y - abs(p.y), 0.0);
    float haloX = exp(-dx / (13.0 * w)), haloY = exp(-dy / (13.0 * w));
    float mistX = exp(-dx / (46.0 * w)), mistY = exp(-dy / (46.0 * w));
    float rimX = exp(-dx / (11.0 * w)), rimY = exp(-dy / (11.0 * w));
    float halo = haloX + haloY - haloX * haloY;                  // Near-edge halo
    float mist = mistX + mistY - mistX * mistY;                  // Wide atmospheric mist
    float rim = comets * (rimX + rimY - rimX * rimY);            // Comet edge highlight
    float core = exp(-pow(dist / (2.3 * w), 1.7));               // Crisp edge line following screen corners
    float breathing = 1.0 + (1.0 - u.still) * 0.10 * sin(u.breath);
    float level = mix(0.8, 1.0, u.energy);                       // Subtler while thinking

    float power = (core * 0.80 + halo * 0.50 + mist * 0.17) * mass + rim * 0.70;
    power *= breathing * level * env * (1.0 + 0.35 * u.pulse) * u.gain;
    power = (1.0 - exp(-1.9 * power)) * 0.97 * inside;           // Soft saturation so the core line does not clip flat

    float3 light = mix(color, float3(1.0), clamp(core * 0.28 + rim * 0.45, 0.0, 0.55));
    float4 result = float4(light * power, power);

    // Subtle dithering to prevent 8-bit banding in smooth halo gradients
    float noise = (fract(sin(dot(in.position.xy, float2(12.9898, 78.233))) * 43758.5453) - 0.5) / 255.0;
    result += float4(light * noise, noise) * step(0.004, power);
    return result;
}
"""#

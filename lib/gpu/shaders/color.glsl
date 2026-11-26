// Shared color math (see lib/gpu/color.zig; Transfer ids must match).
#define TF_LINEAR 0u
#define TF_GAMMA22 1u
#define TF_PQ 3u
#define TF_HLG 4u

// ST 2084 EOTF: code value → cd/m².
vec3 pq_eotf(vec3 e) {
    const float m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
    vec3 p = pow(max(e, 0.0), vec3(1.0 / m2));
    return 10000.0 * pow(max(p - c1, 0.0) / (c2 - c3 * p), vec3(1.0 / m1));
}

// BT.2100 HLG: inverse OETF then the OOTF for a `peak` cd/m² display (γ = 1.2 at 1000).
vec3 hlg_eotf(vec3 e, float peak) {
    const float a = 0.17883277, b = 0.28466892, c = 0.55991073;
    vec3 s = mix(e * e / 3.0, (exp((e - c) / a) + b) / 12.0, greaterThan(e, vec3(0.5)));
    float gamma = 1.2 + 0.42 * log(peak / 1000.0) / log(10.0);
    float y = dot(s, vec3(0.2627, 0.6780, 0.0593)); // BT.2020 luma of scene light
    return peak * pow(max(y, 1e-6), gamma - 1.0) * s;
}

// Linear light normalized to [lmin, lmax] → encoded sample (the inverse of to_linear).
vec3 pq_inverse_eotf(vec3 nits) {
    const float m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
    vec3 y = pow(clamp(nits / 10000.0, 0.0, 1.0), vec3(m1));
    return pow((c1 + c2 * y) / (1.0 + c3 * y), vec3(m2));
}

// BT.2100 HLG: inverse OOTF for a `peak` cd/m² display, then the OETF.
vec3 hlg_inverse_eotf(vec3 nits, float peak) {
    const float a = 0.17883277, b = 0.28466892, c = 0.55991073;
    float gamma = 1.2 + 0.42 * log(peak / 1000.0) / log(10.0);
    float yd = max(dot(nits / peak, vec3(0.2627, 0.6780, 0.0593)), 1e-6);
    vec3 s = (nits / peak) * pow(yd, (1.0 - gamma) / gamma);
    return mix(sqrt(3.0 * s), a * log(max(12.0 * s - b, 1e-6)) + c, greaterThan(s, vec3(1.0 / 12.0)));
}

vec3 from_linear(vec3 l, uint tf, float lmin, float lmax) {
    if (tf == TF_GAMMA22) return pow(clamp(l, 0.0, 1.0), vec3(1.0 / 2.2));
    if (tf == TF_PQ) return pq_inverse_eotf(l * (lmax - lmin) + lmin);
    if (tf == TF_HLG) return hlg_inverse_eotf(l * (lmax - lmin) + lmin, lmax);
    return l;
}

// Encoded sample → linear light normalized to the [lmin, lmax] cd/m² range the
// surface declares (SDR transfers are already relative: 1 = reference white).
vec3 to_linear(vec3 e, uint tf, float lmin, float lmax) {
    if (tf == TF_GAMMA22) return pow(max(e, 0.0), vec3(2.2));
    if (tf == TF_PQ) return (pq_eotf(e) - lmin) / (lmax - lmin);
    if (tf == TF_HLG) return (hlg_eotf(e, lmax) - lmin) / (lmax - lmin);
    return e;
}

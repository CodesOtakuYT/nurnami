// Signed distances (negative inside) shared by every shader that shapes pixels.

// A box of half-size `half` centred at the origin, corners rounded by `r`
// (clamped to fit).
float sdRoundBox(vec2 p, vec2 half_size, float r) {
    r = min(r, min(half_size.x, half_size.y));
    vec2 d = abs(p) - (half_size - r);
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
}

// A segment from (0,0) to (len,0) thickened by `r` (a capsule).
float sdSegmentX(vec2 p, float len, float r) {
    return length(p - vec2(clamp(p.x, 0.0, len), 0.0)) - r;
}

// Antialiased coverage of a shape from its distance (1 px ramp).
float coverage(float dist) {
    return clamp(0.5 - dist, 0.0, 1.0);
}

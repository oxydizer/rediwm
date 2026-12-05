vec3 knee(vec3 c) {
    float m = max(c.r, max(c.g, c.b));
    if (m <= .75)
        return c;
    return c * ((1. - .0625 / (m - .5)) / m);
}

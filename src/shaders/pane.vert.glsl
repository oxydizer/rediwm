attribute vec2 position;
varying highp vec2 uv;
varying highp vec3 steps;
void main() {
    uv = mix(uvRect.xy, uvRect.zw, position);
    // UV gradients at the left edge, in pixels across and down the pane.
    // Its edges stay vertical in pane space, including on rotated outputs.
    float width = length(.5 * ((corners[1] - corners[0]) + (corners[3] - corners[2])));
    float ratio = weights.x / weights.y;
    steps = vec3((uvRect.z - uvRect.x) * ratio / width, (ratio - 1.) / width,
                 (uvRect.w - uvRect.y) / length(corners[2] - corners[0]));
    vec2 pt =
        mix(mix(corners[0], corners[1], position.x), mix(corners[2], corners[3], position.x), position.y);
    float w = mix(weights.x, weights.y, position.x);
    gl_Position = vec4((2. * pt / target - 1.) * w, 0., w);
}

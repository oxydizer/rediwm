attribute vec2 position;
varying vec2 uv;
varying vec2 local;
void main() {
    vec4 row = position.y < .5 ? coords[0] : coords[1];
    uv = position.x < .5 ? row.xy : row.zw;
    vec2 p = dst.xy + position * dst.zw;
    local = p - origin;
    gl_Position = vec4(p / target * 2. - 1., 0., 1.);
}

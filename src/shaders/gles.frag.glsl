#ifdef EXTERNAL
#extension GL_OES_EGL_image_external : require
#endif
#if defined(RIBBON) && defined(GL_OES_standard_derivatives)
#extension GL_OES_standard_derivatives : enable
#endif
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
#define pass_color gl_FragColor

#ifdef EXTERNAL
// GLES-only two-plane views for drivers that ignore EGL YUV import hints.
// The luma and chroma values are expressed in 8-bit video code units.
uniform highp samplerExternalOES chroma_sampler;
uniform vec4 yuv_coefficients;
vec4 decode_planes(float luma, vec2 at) {
    float kr = yuv_coefficients.x, kb = yuv_coefficients.y;
    float scale = yuv_coefficients.w;
    bool full = yuv_coefficients.z > .5;
    float extent = scale == 255. ? 255. : 255.75;
    float y = (luma * scale - (full ? 0. : 16.)) / (full ? extent : 219.);
    vec2 uv = (texture2D(chroma_sampler, at).rg * scale - 128.) / (full ? extent : 224.);
    float red = y + 2. * (1. - kr) * uv.y;
    float blue = y + 2. * (1. - kb) * uv.x;
    float green = (y - kr * red - kb * blue) / (1. - kr - kb);
    return vec4(clamp(vec3(red, green, blue), 0., 1.), 1.);
}
#endif

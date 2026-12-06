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

// SPDX-License-Identifier: GPL-2.0-or-later
#define GL_SILENCE_DEPRECATION
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#include <OpenGL/gl3.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int check_pixel(const char *tag, const uint8_t got[4],
                       const uint8_t want[4], int tol) {
  for (int i = 0; i < 4; i++) {
    int diff = (int)got[i] - (int)want[i];
    if (diff < 0) diff = -diff;
    if (diff > tol) {
      fprintf(stderr,
              "[%s] FAIL pixel=(%u,%u,%u,%u) expected=(%u,%u,%u,%u) tol=%d\n",
              tag, got[0], got[1], got[2], got[3],
              want[0], want[1], want[2], want[3], tol);
      return 1;
    }
  }
  return 0;
}

static GLuint compile_shader(GLenum stage, const char *src) {
  GLuint s = glCreateShader(stage);
  glShaderSource(s, 1, &src, NULL);
  glCompileShader(s);
  GLint ok = 0;
  glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
  if (!ok) {
    char log[1024] = {};
    glGetShaderInfoLog(s, sizeof(log), NULL, log);
    fprintf(stderr, "shader compile error (stage=0x%x): %s\n", stage, log);
    glDeleteShader(s);
    return 0;
  }
  return s;
}

static int test_core_profile(const char *label, CGLOpenGLProfile profile) {
  const CGLPixelFormatAttribute attrs[] = {
      kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)profile,
      kCGLPFAAccelerated,
      kCGLPFAAllowOfflineRenderers,
      (CGLPixelFormatAttribute)0};
  CGLPixelFormatObj pix = NULL;
  GLint npix = 0;
  CGLError err = CGLChoosePixelFormat(attrs, &pix, &npix);
  if (err != kCGLNoError || !pix) {
    fprintf(stderr, "[%s] CGLChoosePixelFormat failed: err=%d (%s)\n",
            label, err, CGLErrorString(err));
    return 1;
  }
  CGLContextObj ctx = NULL;
  err = CGLCreateContext(pix, NULL, &ctx);
  CGLDestroyPixelFormat(pix);
  if (err != kCGLNoError || !ctx) {
    fprintf(stderr, "[%s] CGLCreateContext failed: err=%d (%s)\n",
            label, err, CGLErrorString(err));
    return 1;
  }
  CGLSetCurrentContext(ctx);

  const char *vendor = (const char *)glGetString(GL_VENDOR);
  const char *renderer = (const char *)glGetString(GL_RENDERER);
  const char *version = (const char *)glGetString(GL_VERSION);
  printf("[%s] VENDOR=\"%s\" RENDERER=\"%s\" VERSION=\"%s\"\n",
         label, vendor ? vendor : "?", renderer ? renderer : "?",
         version ? version : "?");
  if (!renderer || strstr(renderer, "Apple Software Renderer")) {
    fprintf(stderr, "[%s] unexpected software renderer\n", label);
    CGLSetCurrentContext(NULL);
    CGLDestroyContext(ctx);
    return 1;
  }

  GLuint fbo = 0, rbo = 0, ds_rbo = 0;
  glGenFramebuffers(1, &fbo);
  glBindFramebuffer(GL_FRAMEBUFFER, fbo);
  glGenRenderbuffers(1, &rbo);
  glBindRenderbuffer(GL_RENDERBUFFER, rbo);
  glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, 64, 64);
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                            GL_RENDERBUFFER, rbo);
  glGenRenderbuffers(1, &ds_rbo);
  glBindRenderbuffer(GL_RENDERBUFFER, ds_rbo);
  glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH24_STENCIL8, 64, 64);
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT,
                            GL_RENDERBUFFER, ds_rbo);
  if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
    fprintf(stderr, "[%s] incomplete FBO\n", label);
    CGLSetCurrentContext(NULL);
    CGLDestroyContext(ctx);
    return 1;
  }
  glViewport(0, 0, 64, 64);
  glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
  glClearDepth(1.0);
  glClearStencil(0);
  glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
  glEnable(GL_DEPTH_TEST);
  glDepthFunc(GL_LEQUAL);
  glDepthMask(GL_TRUE);
  glEnable(GL_STENCIL_TEST);
  glStencilFunc(GL_ALWAYS, 1, 0xFF);
  glStencilOp(GL_KEEP, GL_KEEP, GL_REPLACE);
  glStencilMask(0xFF);

  const char *vs_src =
      "#version 330 core\n"
      "layout(location=0) in vec2 pos;\n"
      "layout(std140) uniform ScaleBlock { vec4 scale_off; };\n"
      "uniform vec2 u_bias;\n"
      "out vec2 v_uv;\n"
      "void main() {\n"
      "  v_uv = vec2(0.5, 0.5);\n"
      "  gl_Position = vec4(pos * scale_off.xy + u_bias, 0.0, 1.0);\n"
      "}\n";
  const char *fs_src =
      "#version 330 core\n"
      "layout(std140) uniform TintBlock { vec4 tint; };\n"
      "uniform vec4 u_gain;\n"
      "uniform sampler2D u_tex;\n"
      "in vec2 v_uv;\n"
      "out vec4 o;\n"
      "void main() {\n"
      "  o = texture(u_tex, v_uv) * tint * u_gain;\n"
      "}\n";
  GLuint vs = compile_shader(GL_VERTEX_SHADER, vs_src);
  GLuint fs = compile_shader(GL_FRAGMENT_SHADER, fs_src);
  if (!vs || !fs) {
    CGLSetCurrentContext(NULL);
    CGLDestroyContext(ctx);
    return 1;
  }
  GLuint prog = glCreateProgram();
  glAttachShader(prog, vs);
  glAttachShader(prog, fs);
  glLinkProgram(prog);
  GLint linked = 0;
  glGetProgramiv(prog, GL_LINK_STATUS, &linked);
  if (!linked) {
    fprintf(stderr, "[%s] program link failed\n", label);
    CGLSetCurrentContext(NULL);
    CGLDestroyContext(ctx);
    return 1;
  }

  float verts[6] = {-1.0f, -1.0f, 3.0f, -1.0f, -1.0f, 3.0f};
  GLuint vao = 0, vbo = 0;
  glGenVertexArrays(1, &vao);
  glBindVertexArray(vao);
  glGenBuffers(1, &vbo);
  glBindBuffer(GL_ARRAY_BUFFER, vbo);
  glBufferData(GL_ARRAY_BUFFER, sizeof(verts), verts, GL_STATIC_DRAW);
  glEnableVertexAttribArray(0);
  glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, NULL);

  float ubo_scale[4] = {1.0f, 1.0f, 0.0f, 0.0f};
  float ubo_tint[4] = {0.5f, 1.0f, 1.0f, 1.0f};
  GLuint ubo0 = 0, ubo1 = 0;
  glGenBuffers(1, &ubo0);
  glBindBuffer(GL_UNIFORM_BUFFER, ubo0);
  glBufferData(GL_UNIFORM_BUFFER, sizeof(ubo_scale), ubo_scale, GL_STATIC_DRAW);
  glGenBuffers(1, &ubo1);
  glBindBuffer(GL_UNIFORM_BUFFER, ubo1);
  glBufferData(GL_UNIFORM_BUFFER, sizeof(ubo_tint), ubo_tint, GL_STATIC_DRAW);

  glUniformBlockBinding(prog, glGetUniformBlockIndex(prog, "ScaleBlock"), 0);
  glUniformBlockBinding(prog, glGetUniformBlockIndex(prog, "TintBlock"), 1);
  glBindBufferBase(GL_UNIFORM_BUFFER, 0, ubo0);
  glBindBufferBase(GL_UNIFORM_BUFFER, 1, ubo1);

  uint8_t texels[16 * 16 * 4];
  for (size_t i = 0; i < sizeof(texels); i += 4) {
    texels[i + 0] = 200;
    texels[i + 1] = 100;
    texels[i + 2] = 50;
    texels[i + 3] = 255;
  }
  GLuint tex = 0;
  glGenTextures(1, &tex);
  glActiveTexture(GL_TEXTURE0);
  glBindTexture(GL_TEXTURE_2D, tex);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 16, 16, 0, GL_RGBA, GL_UNSIGNED_BYTE,
               texels);
  glGenerateMipmap(GL_TEXTURE_2D);

  glUseProgram(prog);
  glUniform2f(glGetUniformLocation(prog, "u_bias"), 0.0f, 0.0f);
  glUniform4f(glGetUniformLocation(prog, "u_gain"), 1.0f, 2.0f, 0.5f, 1.0f);
  glUniform1i(glGetUniformLocation(prog, "u_tex"), 0);
  glDrawArrays(GL_TRIANGLES, 0, 3);
  glFinish();

  uint8_t px[4] = {};
  glReadPixels(32, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
  GLenum gerr = glGetError();
  printf("[%s] glErr=0x%x center_rgba=(%u,%u,%u,%u)\n",
         label, gerr, px[0], px[1], px[2], px[3]);

  // Expected: tex(200,100,50,255) * tint(0.5,1,1,1) * gain(1,2,0.5,1) = (100,200,25,255)
  const uint8_t want[4] = {100, 200, 25, 255};
  int fail = (gerr != GL_NO_ERROR) || check_pixel(label, px, want, 4);

  glDisable(GL_STENCIL_TEST);
  glDisable(GL_DEPTH_TEST);
  glDeleteTextures(1, &tex);
  glDeleteBuffers(1, &ubo0);
  glDeleteBuffers(1, &ubo1);
  glDeleteBuffers(1, &vbo);
  glDeleteVertexArrays(1, &vao);
  glDeleteProgram(prog);
  glDeleteShader(vs);
  glDeleteShader(fs);
  glDeleteRenderbuffers(1, &ds_rbo);
  glDeleteRenderbuffers(1, &rbo);
  glDeleteFramebuffers(1, &fbo);
  CGLSetCurrentContext(NULL);
  CGLDestroyContext(ctx);
  return fail;
}

static int test_legacy_profile(void) {
  const char *label = "LEGACY_HW";
  const CGLPixelFormatAttribute attrs[] = {
      kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_Legacy,
      kCGLPFAAccelerated,
      kCGLPFAAllowOfflineRenderers,
      (CGLPixelFormatAttribute)0};
  CGLPixelFormatObj pix = NULL;
  GLint npix = 0;
  CGLError err = CGLChoosePixelFormat(attrs, &pix, &npix);
  if (err != kCGLNoError || !pix) {
    fprintf(stderr, "[%s] CGLChoosePixelFormat failed: err=%d (%s)\n",
            label, err, CGLErrorString(err));
    return 1;
  }
  CGLContextObj ctx = NULL;
  err = CGLCreateContext(pix, NULL, &ctx);
  CGLDestroyPixelFormat(pix);
  if (err != kCGLNoError || !ctx) {
    fprintf(stderr, "[%s] CGLCreateContext failed: err=%d (%s)\n",
            label, err, CGLErrorString(err));
    return 1;
  }
  CGLSetCurrentContext(ctx);
  const char *renderer = (const char *)glGetString(GL_RENDERER);
  const char *version = (const char *)glGetString(GL_VERSION);
  printf("[%s] RENDERER=\"%s\" VERSION=\"%s\"\n",
         label, renderer ? renderer : "?", version ? version : "?");
  if (!renderer || strstr(renderer, "Apple Software Renderer")) {
    fprintf(stderr, "[%s] unexpected software renderer\n", label);
    CGLSetCurrentContext(NULL);
    CGLDestroyContext(ctx);
    return 1;
  }

  GLuint fbo = 0, rbo = 0;
  glGenFramebuffers(1, &fbo);
  glBindFramebuffer(GL_FRAMEBUFFER, fbo);
  glGenRenderbuffers(1, &rbo);
  glBindRenderbuffer(GL_RENDERBUFFER, rbo);
  glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, 64, 64);
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                            GL_RENDERBUFFER, rbo);
  glViewport(0, 0, 64, 64);
  glClearColor(0.2f, 0.4f, 0.8f, 1.0f);
  glClear(GL_COLOR_BUFFER_BIT);
  glFinish();

  uint8_t px[4] = {};
  glReadPixels(32, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
  GLenum gerr = glGetError();
  printf("[%s] glErr=0x%x clear_rgba=(%u,%u,%u,%u)\n",
         label, gerr, px[0], px[1], px[2], px[3]);
  const uint8_t want[4] = {51, 102, 204, 255};
  int fail = (gerr != GL_NO_ERROR) || check_pixel(label, px, want, 4);

  glDeleteRenderbuffers(1, &rbo);
  glDeleteFramebuffers(1, &fbo);
  CGLSetCurrentContext(NULL);
  CGLDestroyContext(ctx);
  return fail;
}

int main(void) {
  CGLRendererInfoObj rend = NULL;
  GLint nrend = 0;
  CGLError err = CGLQueryRendererInfo(0xffffffffu, &rend, &nrend);
  printf("CGLQueryRendererInfo err=%d (%s) nrend=%d\n",
         err, CGLErrorString(err), nrend);
  if (err != kCGLNoError || nrend <= 0) return 1;

  int accel_count = 0;
  for (GLint i = 0; i < nrend; i++) {
    GLint rid = 0, accel = 0, online = 0, vram = 0;
    CGLDescribeRenderer(rend, i, kCGLRPRendererID, &rid);
    CGLDescribeRenderer(rend, i, kCGLRPAccelerated, &accel);
    CGLDescribeRenderer(rend, i, kCGLRPOnline, &online);
    CGLDescribeRenderer(rend, i, kCGLRPVideoMemoryMegabytes, &vram);
    printf("  Renderer[%d]: id=0x%x accel=%d online=%d vram=%dMB\n",
           i, rid, accel, online, vram);
    if (accel) accel_count++;
  }
  CGLDestroyRendererInfo(rend);
  if (accel_count == 0) {
    fprintf(stderr, "no accelerated OpenGL renderer found\n");
    return 1;
  }

  int fail = 0;
  fail |= test_core_profile("GL41_HW", kCGLOGLPVersion_GL4_Core);
  fail |= test_core_profile("GL32_HW", kCGLOGLPVersion_3_2_Core);
  fail |= test_legacy_profile();
  if (fail) return 1;
  printf("GL_HW_PROBE_PASS\n");
  return 0;
}

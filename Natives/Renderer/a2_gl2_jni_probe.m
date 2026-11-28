// ============================================================================
//  Natives/Renderer/a2_gl2_jni_probe.m
//  Air2 —— 只读取证：固定管线入口的 JNI 实现 / flat namespace 命中的镜像
//  对外契约见 a2_gl2_jni_probe.h（唯二函数 + 一个 JNI 面）。本文件只实现，不做绑定。
// ============================================================================
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <jni.h>

#import "a2_log.h"
#import "a2_gl2_jni_probe.h"

// ============================================================================
//  ① 本轮接管的 68 个入口（★唯一登记表★：加名字先加这里，再加 a2_gl2_jni_bind.m 的转发）
// ----------------------------------------------------------------------------
//  第三列 = Java 侧声明 native 的类；第四列 = JNI 实现符号名，规则是 javac/JNI 的 mangling：
//    Java_<包名点换下划线>_<类名>_<方法名>
//  它必须与 `liblwjgl_opengl.dylib` 导出的符号逐字相同（已用导出表实测：
//  274 个 `Java_org_lwjgl_opengl_GL11_*`）。
//  ★指针入口的 native 叫 nglXxx★（glVertex2fv / glVertexPointer / glDrawElements …在 jar 里
//  是 Java 包装，真正的 native 是 `nglXxx(long ptr)`）⇒ 第二节的 jniName 与 GL 名不同名。
//  ★同一个 GL 名字的 native 不一定在同一个类★（glEnable / glDrawArrays 的 native 在 GL11C），
//  所以每条都带 declaringClass，安装时按它（以及另一类的兜底）登记。
// ============================================================================
typedef struct {
    const char *glName;           ///< GL 入口名（a2_gl2_shim_lookup 的名字）
    const char *jniName;          ///< Java 侧 native 方法名（指针入口是 nglXxx）
    const char *declaringClass;   ///< Java 侧声明 native 的类（内部名）
    const char *jniSymbol;        ///< 该 native 的 JNI 实现符号名
} A2GL2ProbeEntry;

static const A2GL2ProbeEntry kA2GL2ProbeEntries[] = {
    // ---- 立即模式（glBegin/glEnd/glVertex*/glColor*/glTexCoord*/glNormal*）
    { "glBegin", "glBegin", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glBegin" },
    { "glEnd", "glEnd", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glEnd" },
    { "glVertex2f", "glVertex2f", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glVertex2f" },
    { "glVertex3f", "glVertex3f", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glVertex3f" },
    { "glVertex2d", "glVertex2d", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glVertex2d" },
    { "glVertex3d", "glVertex3d", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glVertex3d" },
    { "glVertex2i", "glVertex2i", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glVertex2i" },
    { "glVertex3i", "glVertex3i", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glVertex3i" },
    { "glVertex2fv", "nglVertex2fv", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglVertex2fv" },
    { "glVertex3fv", "nglVertex3fv", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglVertex3fv" },
    { "glColor3f", "glColor3f", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glColor3f" },
    { "glColor4f", "glColor4f", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glColor4f" },
    { "glColor3ub", "glColor3ub", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glColor3ub" },
    { "glColor4ub", "glColor4ub", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glColor4ub" },
    { "glColor4fv", "nglColor4fv", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglColor4fv" },
    { "glTexCoord2f", "glTexCoord2f", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glTexCoord2f" },
    { "glTexCoord2d", "glTexCoord2d", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glTexCoord2d" },
    { "glTexCoord2fv", "nglTexCoord2fv", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglTexCoord2fv" },
    { "glNormal3f", "glNormal3f", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glNormal3f" },
    { "glNormal3fv", "nglNormal3fv", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglNormal3fv" },

    // ---- 矩阵栈
    { "glMatrixMode", "glMatrixMode", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glMatrixMode" },
    { "glLoadIdentity", "glLoadIdentity", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glLoadIdentity" },
    { "glLoadMatrixf", "nglLoadMatrixf", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglLoadMatrixf" },
    { "glMultMatrixf", "nglMultMatrixf", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglMultMatrixf" },
    { "glPushMatrix", "glPushMatrix", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glPushMatrix" },
    { "glPopMatrix", "glPopMatrix", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glPopMatrix" },
    { "glTranslatef", "glTranslatef", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glTranslatef" },
    { "glScalef", "glScalef", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glScalef" },
    { "glRotatef", "glRotatef", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glRotatef" },
    { "glOrtho", "glOrtho", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glOrtho" },
    { "glFrustum", "glFrustum", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glFrustum" },

    // ---- 开关 / 状态（glEnable/glDisable 的 native 在 GL11C，见文件头）
    { "glEnable", "glEnable", "org/lwjgl/opengl/GL11C", "Java_org_lwjgl_opengl_GL11C_glEnable" },
    { "glDisable", "glDisable", "org/lwjgl/opengl/GL11C", "Java_org_lwjgl_opengl_GL11C_glDisable" },
    { "glEnableClientState", "glEnableClientState", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glEnableClientState" },
    { "glDisableClientState", "glDisableClientState", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glDisableClientState" },
    { "glPushAttrib", "glPushAttrib", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glPushAttrib" },
    { "glPopAttrib", "glPopAttrib", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glPopAttrib" },
    { "glPushClientAttrib", "glPushClientAttrib", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glPushClientAttrib" },
    { "glPopClientAttrib", "glPopClientAttrib", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glPopClientAttrib" },
    { "glShadeModel", "glShadeModel", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glShadeModel" },
    { "glAlphaFunc", "glAlphaFunc", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glAlphaFunc" },

    // ---- 客户端数组 + 绘制
    { "glVertexPointer", "nglVertexPointer", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglVertexPointer" },
    { "glColorPointer", "nglColorPointer", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglColorPointer" },
    { "glTexCoordPointer", "nglTexCoordPointer", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglTexCoordPointer" },
    { "glNormalPointer", "nglNormalPointer", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglNormalPointer" },
    { "glDrawArrays", "glDrawArrays", "org/lwjgl/opengl/GL11C", "Java_org_lwjgl_opengl_GL11C_glDrawArrays" },
    { "glDrawElements", "nglDrawElements", "org/lwjgl/opengl/GL11C", "Java_org_lwjgl_opengl_GL11C_nglDrawElements" },

    // ---- 纹理状态改写
    { "glTexEnvi", "glTexEnvi", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glTexEnvi" },
    { "glTexEnvf", "glTexEnvf", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glTexEnvf" },
    { "glTexParameteri", "glTexParameteri", "org/lwjgl/opengl/GL11C", "Java_org_lwjgl_opengl_GL11C_glTexParameteri" },
    { "glTexParameterf", "glTexParameterf", "org/lwjgl/opengl/GL11C", "Java_org_lwjgl_opengl_GL11C_glTexParameterf" },

    // ---- 明确忽略（shim 里共用 gl2_ignored：固定管线专属、本层不模拟）
    { "glLightf", "glLightf", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glLightf" },
    { "glLighti", "glLighti", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glLighti" },
    { "glLightfv", "nglLightfv", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglLightfv" },
    { "glLightiv", "nglLightiv", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglLightiv" },
    { "glLightModelf", "glLightModelf", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glLightModelf" },
    { "glLightModelfv", "nglLightModelfv", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglLightModelfv" },
    { "glMaterialf", "glMaterialf", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glMaterialf" },
    { "glMaterialfv", "nglMaterialfv", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglMaterialfv" },
    { "glColorMaterial", "glColorMaterial", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glColorMaterial" },
    { "glFogf", "glFogf", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glFogf" },
    { "glFogi", "glFogi", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_glFogi" },
    { "glFogfv", "nglFogfv", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglFogfv" },
    { "glClipPlane", "nglClipPlane", "org/lwjgl/opengl/GL11", "Java_org_lwjgl_opengl_GL11_nglClipPlane" },
    { "glPolygonMode", "glPolygonMode", "org/lwjgl/opengl/GL11C", "Java_org_lwjgl_opengl_GL11C_glPolygonMode" },
    { "glHint", "glHint", "org/lwjgl/opengl/GL11C", "Java_org_lwjgl_opengl_GL11C_glHint" },
    { "glLogicOp", "glLogicOp", "org/lwjgl/opengl/GL11C", "Java_org_lwjgl_opengl_GL11C_glLogicOp" },
    { "glPointSize", "glPointSize", "org/lwjgl/opengl/GL11C", "Java_org_lwjgl_opengl_GL11C_glPointSize" },
};

#define A2GL2_PROBE_COUNT ((int)(sizeof(kA2GL2ProbeEntries) / sizeof(kA2GL2ProbeEntries[0])))

int a2_gl2_probe_entry_count(void) { return A2GL2_PROBE_COUNT; }

const char *a2_gl2_probe_gl_name(int index) {
    if (index < 0 || index >= A2GL2_PROBE_COUNT) return NULL;
    return kA2GL2ProbeEntries[index].glName;
}

const char *a2_gl2_probe_jni_symbol(int index) {
    if (index < 0 || index >= A2GL2_PROBE_COUNT) return NULL;
    return kA2GL2ProbeEntries[index].jniSymbol;
}

const char *a2_gl2_probe_declaring_class(int index) {
    if (index < 0 || index >= A2GL2_PROBE_COUNT) return NULL;
    return kA2GL2ProbeEntries[index].declaringClass;
}

// ============================================================================
//  ② dladdr → 镜像名（唯一产地：所有「哪张镜像」的结论都从这里出）
// ============================================================================
static const char *a2gl2_probe_image_of(void *addr) {
    if (addr == NULL) return "(无)";
    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr(addr, &info) == 0 || info.dli_fname == NULL) return "(未知)";
    const char *base = strrchr(info.dli_fname, '/');   // 只留文件名，日志别太长
    return (base != NULL) ? (base + 1) : info.dli_fname;
}

// ============================================================================
//  ③ 采样（唯一产地）
// ============================================================================
int a2_gl2_probe_sample(A2GL2ProbeFact *out, int cap) {
    if (out == NULL || cap <= 0) return 0;
    const int n = (cap < A2GL2_PROBE_COUNT) ? cap : A2GL2_PROBE_COUNT;
    for (int i = 0; i < n; i++) {
        A2GL2ProbeFact *f = &out[i];
        memset(f, 0, sizeof(*f));
        f->glName         = kA2GL2ProbeEntries[i].glName;
        f->jniName        = kA2GL2ProbeEntries[i].jniName;
        f->jniSymbol      = kA2GL2ProbeEntries[i].jniSymbol;
        f->declaringClass = kA2GL2ProbeEntries[i].declaringClass;
        // ① 谁实现了这条 JNI native（LWJGL 侧）
        f->jniAddress = dlsym(RTLD_DEFAULT, kA2GL2ProbeEntries[i].jniSymbol);
        f->jniImage   = a2gl2_probe_image_of(f->jniAddress);
        // ② 同一个 GL 名字在进程 flat namespace 里会命中谁（这是「直取 ANGLE 入口」那条路的判据）
        f->flatImage  = a2gl2_probe_image_of(dlsym(RTLD_DEFAULT, kA2GL2ProbeEntries[i].glName));
    }
    return n;
}

// ============================================================================
//  ④ 判据行（调用点：a2_gl2_jni_install）
// ============================================================================
void a2_gl2_probe_log(void) {
    A2GL2ProbeFact facts[A2GL2_PROBE_COUNT];
    const int n = a2_gl2_probe_sample(facts, A2GL2_PROBE_COUNT);
    for (int i = 0; i < n; i++) {
        const A2GL2ProbeFact *f = &facts[i];
        a2_log_criterion(@"[A2-GL2-PROBE] %s ← %s.%s（JNI 实现镜像=%s，地址=%p；"
                         @"进程 dlsym(\"%s\") 命中镜像=%s）",
                         f->glName, f->declaringClass, f->jniName,
                         f->jniImage, f->jniAddress, f->glName, f->flatImage);
    }
    // 一行结论：不猜，只把两张镜像名摆出来 —— 判据是「JNI 实现镜像」这一列。
    A2GL2ProbeFact first[A2GL2_PROBE_COUNT];
    if (a2_gl2_probe_sample(first, A2GL2_PROBE_COUNT) > 0) {
        a2_log_criterion(@"[A2-GL2-PROBE] 结论：固定管线入口的实现镜像=%s ⇒ 绑定发生在 JNI native 层"
                         @"（Java 侧 native 声明 + JNI 符号解析），既不经过 eglGetProcAddress，"
                         @"也不经过 a2_gl_bridge_gles_getprocaddress ⇒ 两个解析器钩子对这批入口无效",
                         first[0].jniImage);
    }
}

// ============================================================================
//  ⑤ JNI 面（唯一调用点：JavaApp/src/a2ios_agent/a2/A2Gl2Probe.java:report()）
// ----------------------------------------------------------------------------
//  为什么走 JNI 而不是让 Java 自己 dlsym：Java 侧没有 dladdr；镜像名只能在这里得到。
//  宿主约定：主可执行文件即 JNI 符号宿主（A2Entry → A2NativeLibrary.load）。
// ============================================================================
JNIEXPORT jstring JNICALL Java_a2_A2Gl2Probe_report(JNIEnv *env, jclass clazz) {
    (void)clazz;
    if (env == NULL) return NULL;
    char buf[16384];   // 68 行判据 ≈ 10 KB；截断也只会少最后几行，不会越界
    size_t used = 0;
    A2GL2ProbeFact facts[A2GL2_PROBE_COUNT];
    const int n = a2_gl2_probe_sample(facts, A2GL2_PROBE_COUNT);
    for (int i = 0; i < n && used < sizeof(buf); i++) {
        const A2GL2ProbeFact *f = &facts[i];
        int written = snprintf(buf + used, sizeof(buf) - used,
                               "[A2-GL2-PROBE] %s ← %s.%s：JNI 实现镜像=%s 地址=%p；"
                               "进程 dlsym(\"%s\")=%s\n",
                               f->glName, f->declaringClass, f->jniName,
                               f->jniImage, f->jniAddress, f->glName, f->flatImage);
        if (written < 0) break;
        used += (size_t)written;
    }
    if (used == 0) {
        snprintf(buf, sizeof(buf), "[A2-GL2-PROBE] 采样为空（入口表为空）\n");
    }
    return (*env)->NewStringUTF(env, buf);
}

// ============================================================================
//  ⑥ [A2-FBO] 1.16.5 专用上屏
// ----------------------------------------------------------------------------
//  为什么单独做：1.16.5 的 Framebuffer.blitToScreen 走 Tesselator 客户端数组
//  （glVertexPointer/glTexCoordPointer/glColorPointer + glDrawArrays(GL_QUADS)），
//  MobileGlues 把这些固定管线入口实现成空桩 ⇒ 主 FBO 已经画好，默认 FBO 仍恒黑。
//  本函数不碰固定管线：直接把主 FBO 的颜色纹理用 GLSL 150 + VBO 画到默认 FBO。
//
//  调用链：
//    Java agent 把 deg.c(IIZ)V（Framebuffer.blitToScreen）替换成
//    a2.A2FboBlit.blit(fbo, colorTex, w, h, disableBlend)
//      → Java_a2_A2FboBlit_blit（本函数）
//      → 用 MG 前端导出的 GL 入口绘制（对象名只有 MG 认，不能走 RTLD_DEFAULT）。
// ============================================================================
#define A2FBO_GL_FRAMEBUFFER       0x8D40
#define A2FBO_GL_TEXTURE_2D        0x0DE1
#define A2FBO_GL_TEXTURE0          0x84C0
#define A2FBO_GL_TRIANGLES         0x0004
#define A2FBO_GL_FLOAT             0x1406
#define A2FBO_GL_FALSE             0
#define A2FBO_GL_ARRAY_BUFFER      0x8892
#define A2FBO_GL_STATIC_DRAW       0x88E4
#define A2FBO_GL_VERTEX_SHADER     0x8B31
#define A2FBO_GL_FRAGMENT_SHADER   0x8B30
#define A2FBO_GL_COMPILE_STATUS    0x8B81
#define A2FBO_GL_LINK_STATUS       0x8B82
#define A2FBO_GL_INFO_LOG_LENGTH   0x8B84
#define A2FBO_GL_DEPTH_TEST        0x0B71
#define A2FBO_GL_BLEND             0x0BE2
#define A2FBO_GL_VERTEX_ARRAY_BINDING 0x85B5
#define A2FBO_GL_CURRENT_PROGRAM   0x8B8D
#define A2FBO_GL_READ_FRAMEBUFFER  0x8CA8
#define A2FBO_GL_DRAW_FRAMEBUFFER  0x8CA9
#define A2FBO_GL_COLOR_BUFFER_BIT  0x4000
#define A2FBO_GL_NEAREST           0x2600
#define A2FBO_GL_SCISSOR_TEST      0x0C11
#define A2FBO_GL_READ_FRAMEBUFFER_BINDING 0x8CAA
#define A2FBO_GL_DRAW_FRAMEBUFFER_BINDING 0x8CA6
#define A2FBO_GL_COLOR_ATTACHMENT0 0x8CE0
#define A2FBO_GL_BACK              0x0405
#define A2FBO_GL_RGBA              0x1908
#define A2FBO_GL_UNSIGNED_BYTE     0x1401
#define A2FBO_GL_PACK_ALIGNMENT    0x0D05
#define A2FBO_GL_NO_ERROR          0
#define A2FBO_GL_TEXTURE_MIN_FILTER 0x2801
#define A2FBO_GL_TEXTURE_MAG_FILTER 0x2800
#define A2FBO_GL_TEXTURE_WRAP_S    0x2802
#define A2FBO_GL_TEXTURE_WRAP_T    0x2803
#define A2FBO_GL_LINEAR            0x2601
#define A2FBO_GL_CLAMP_TO_EDGE     0x812F
#define A2FBO_GL_COLOR_CLEAR_VALUE 0x0C22
#define A2FBO_GL_ELEMENT_ARRAY_BUFFER 0x8893
#define A2FBO_GL_UNSIGNED_SHORT 0x1403
#define A2FBO_GL_UNSIGNED_INT 0x1405
#define A2FBO_GL_TRIANGLE_STRIP 0x0005
#define A2FBO_GL_SCISSOR_BOX 0x0C10
#define A2FBO_GL_COLOR_WRITEMASK 0x0C23
#define A2FBO_GL_VIEWPORT 0x0BA2

typedef unsigned int  A2FboGLenum;
typedef unsigned int  A2FboGLuint;
typedef int           A2FboGLint;
typedef int           A2FboGLsizei;
typedef unsigned char A2FboGLboolean;
typedef long          A2FboGLsizeiptr;
typedef char          A2FboGLchar;

typedef void (*A2FboPFN_BindFramebuffer)(A2FboGLenum, A2FboGLuint);
typedef void (*A2FboPFN_Viewport)(A2FboGLint, A2FboGLint, A2FboGLsizei, A2FboGLsizei);
typedef void (*A2FboPFN_Enable)(A2FboGLenum);
typedef void (*A2FboPFN_Disable)(A2FboGLenum);
typedef void (*A2FboPFN_DepthMask)(A2FboGLboolean);
typedef void (*A2FboPFN_ColorMask)(A2FboGLboolean, A2FboGLboolean, A2FboGLboolean, A2FboGLboolean);
typedef void (*A2FboPFN_ActiveTexture)(A2FboGLenum);
typedef void (*A2FboPFN_BindTexture)(A2FboGLenum, A2FboGLuint);
typedef void (*A2FboPFN_TexParameteri)(A2FboGLenum, A2FboGLenum, A2FboGLint);
typedef A2FboGLuint (*A2FboPFN_CreateShader)(A2FboGLenum);
typedef void (*A2FboPFN_ShaderSource)(A2FboGLuint, A2FboGLsizei, const A2FboGLchar *const *, const A2FboGLint *);
typedef void (*A2FboPFN_CompileShader)(A2FboGLuint);
typedef void (*A2FboPFN_GetShaderiv)(A2FboGLuint, A2FboGLenum, A2FboGLint *);
typedef void (*A2FboPFN_GetShaderInfoLog)(A2FboGLuint, A2FboGLsizei, A2FboGLsizei *, A2FboGLchar *);
typedef void (*A2FboPFN_DeleteShader)(A2FboGLuint);
typedef A2FboGLuint (*A2FboPFN_CreateProgram)(void);
typedef void (*A2FboPFN_AttachShader)(A2FboGLuint, A2FboGLuint);
typedef void (*A2FboPFN_LinkProgram)(A2FboGLuint);
typedef void (*A2FboPFN_GetProgramiv)(A2FboGLuint, A2FboGLenum, A2FboGLint *);
typedef void (*A2FboPFN_GetProgramInfoLog)(A2FboGLuint, A2FboGLsizei, A2FboGLsizei *, A2FboGLchar *);
typedef void (*A2FboPFN_DeleteProgram)(A2FboGLuint);
typedef void (*A2FboPFN_UseProgram)(A2FboGLuint);
typedef A2FboGLint (*A2FboPFN_GetAttribLocation)(A2FboGLuint, const A2FboGLchar *);
typedef A2FboGLint (*A2FboPFN_GetUniformLocation)(A2FboGLuint, const A2FboGLchar *);
typedef void (*A2FboPFN_Uniform1i)(A2FboGLint, A2FboGLint);
typedef void (*A2FboPFN_Uniform4f)(A2FboGLint, float, float, float, float);
typedef void (*A2FboPFN_Uniform2f)(A2FboGLint, float, float);
typedef void (*A2FboPFN_DrawElements)(A2FboGLenum, A2FboGLsizei, A2FboGLenum, const void *);
typedef void (*A2FboPFN_GenVertexArrays)(A2FboGLsizei, A2FboGLuint *);
typedef void (*A2FboPFN_BindVertexArray)(A2FboGLuint);
typedef void (*A2FboPFN_GenBuffers)(A2FboGLsizei, A2FboGLuint *);
typedef void (*A2FboPFN_BindBuffer)(A2FboGLenum, A2FboGLuint);
typedef void (*A2FboPFN_BufferData)(A2FboGLenum, A2FboGLsizeiptr, const void *, A2FboGLenum);
typedef void (*A2FboPFN_EnableVertexAttribArray)(A2FboGLuint);
typedef void (*A2FboPFN_VertexAttribPointer)(A2FboGLuint, A2FboGLint, A2FboGLenum, A2FboGLboolean,
                                             A2FboGLsizei, const void *);
typedef void (*A2FboPFN_DrawArrays)(A2FboGLenum, A2FboGLint, A2FboGLsizei);
typedef void (*A2FboPFN_GetIntegerv)(A2FboGLenum, A2FboGLint *);
typedef void (*A2FboPFN_BlitFramebuffer)(A2FboGLint, A2FboGLint, A2FboGLint, A2FboGLint,
                                         A2FboGLint, A2FboGLint, A2FboGLint, A2FboGLint,
                                         unsigned int, A2FboGLenum);
typedef A2FboGLboolean (*A2FboPFN_IsEnabled)(A2FboGLenum);
typedef A2FboGLenum (*A2FboPFN_CheckFramebufferStatus)(A2FboGLenum);
typedef A2FboGLenum (*A2FboPFN_GetError)(void);
typedef void (*A2FboPFN_ReadPixels)(A2FboGLint, A2FboGLint, A2FboGLsizei, A2FboGLsizei,
                                    A2FboGLenum, A2FboGLenum, void *);
typedef void (*A2FboPFN_Finish)(void);
typedef void (*A2FboPFN_ReadBuffer)(A2FboGLenum);
typedef void (*A2FboPFN_Scissor)(A2FboGLint, A2FboGLint, A2FboGLsizei, A2FboGLsizei);
typedef void (*A2FboPFN_Clear)(A2FboGLenum);
typedef void (*A2FboPFN_ClearColor)(float, float, float, float);
typedef void (*A2FboPFN_GetFloatv)(A2FboGLenum, float *);

typedef struct {
    A2FboPFN_BindFramebuffer bindFramebuffer;
    A2FboPFN_Viewport viewport;
    A2FboPFN_Enable enable;
    A2FboPFN_Disable disable;
    A2FboPFN_DepthMask depthMask;
    A2FboPFN_ColorMask colorMask;
    A2FboPFN_ActiveTexture activeTexture;
    A2FboPFN_BindTexture bindTexture;
    A2FboPFN_TexParameteri texParameteri;
    A2FboPFN_CreateShader createShader;
    A2FboPFN_ShaderSource shaderSource;
    A2FboPFN_CompileShader compileShader;
    A2FboPFN_GetShaderiv getShaderiv;
    A2FboPFN_GetShaderInfoLog getShaderInfoLog;
    A2FboPFN_DeleteShader deleteShader;
    A2FboPFN_CreateProgram createProgram;
    A2FboPFN_AttachShader attachShader;
    A2FboPFN_LinkProgram linkProgram;
    A2FboPFN_GetProgramiv getProgramiv;
    A2FboPFN_GetProgramInfoLog getProgramInfoLog;
    A2FboPFN_DeleteProgram deleteProgram;
    A2FboPFN_UseProgram useProgram;
    A2FboPFN_GetAttribLocation getAttribLocation;
    A2FboPFN_GetUniformLocation getUniformLocation;
    A2FboPFN_Uniform1i uniform1i;
    A2FboPFN_Uniform4f uniform4f;
    A2FboPFN_Uniform2f uniform2f;
    A2FboPFN_DrawElements drawElements;
    A2FboPFN_GenVertexArrays genVertexArrays;
    A2FboPFN_BindVertexArray bindVertexArray;
    A2FboPFN_GenBuffers genBuffers;
    A2FboPFN_BindBuffer bindBuffer;
    A2FboPFN_BufferData bufferData;
    A2FboPFN_EnableVertexAttribArray enableVertexAttribArray;
    A2FboPFN_VertexAttribPointer vertexAttribPointer;
    A2FboPFN_DrawArrays drawArrays;
    A2FboPFN_GetIntegerv getIntegerv;
    A2FboPFN_BlitFramebuffer blitFramebuffer;   // 可选：存在则优先走 FBO→默认 FBO 直拷
    A2FboPFN_IsEnabled isEnabled;               // 可选：保存/恢复 scissor
    A2FboPFN_CheckFramebufferStatus checkFramebufferStatus;
    A2FboPFN_GetError getError;
    A2FboPFN_ReadPixels readPixels;
    A2FboPFN_Finish finish;
    A2FboPFN_ReadBuffer readBuffer;
    A2FboPFN_Scissor scissor;
    A2FboPFN_Clear clear;
    A2FboPFN_ClearColor clearColor;
    A2FboPFN_GetFloatv getFloatv;
} A2FboGL;

static A2FboGL gA2FboGL;
static int gA2FboState = 0;       // 0=未加载 1=可用 -1=失败
static A2FboGLuint gA2FboProg = 0;
static A2FboGLuint gA2FboVao = 0;
static A2FboGLuint gA2FboVbo = 0;
static A2FboGLint gA2FboPos = -1;
static A2FboGLint gA2FboTex = -1;
static A2FboGLuint gA2FboTestProg = 0;
static A2FboGLuint gA2FboTestVao = 0;
static A2FboGLuint gA2FboTestVbo = 0;
static A2FboGLuint gA2FboTestEboUS = 0;
static A2FboGLuint gA2FboTestEboUI = 0;
static A2FboGLint gA2FboTestPos = -1;
static A2FboGLint gA2FboTestColor = -1;
static A2FboGLint gA2FboTestOffset = -1;
static int gA2FboUseShader = 0;      // 1 = blitFramebuffer 已被证明不搬运 ⇒ 改走 GLSL/VBO
static int gA2FboBadBlits = 0;       // 连续「源有内容、默认 FBO 仍空」的探针次数
static int gA2FboPassthrough = 0;    // g24：回到 blit 直拷，但不再改 scissor/画红框/绿测

extern void *a2_gl_bridge_frontend_symbol(const char *name);

static void *a2_fbo_sym(const char *name) {
    return a2_gl_bridge_frontend_symbol(name);
}

static void a2_fbo_log_image(const char *label, void *sym) {
    Dl_info info;
    if (sym != NULL && dladdr(sym, &info) && info.dli_fname != NULL) {
        const char *base = strrchr(info.dli_fname, '/');
        a2_log_f(@"[A2-FBO] 入口归属 %s = %s", label, base ? base + 1 : info.dli_fname);
    } else {
        a2_log_f(@"[A2-FBO] 入口归属 %s = (未知)", label);
    }
}

static int a2_fbo_load(void) {
    if (gA2FboState != 0) return gA2FboState == 1;
    gA2FboState = -1;
#define A2FBO_REQ(field, name) \
    gA2FboGL.field = (void *)a2_fbo_sym(name); \
    if (gA2FboGL.field == NULL) { a2_log_f(@"[A2-FBO] 缺入口 %s（前端渲染器未导出）", name); return 0; }
    A2FBO_REQ(bindFramebuffer, "glBindFramebuffer")
    A2FBO_REQ(viewport, "glViewport")
    A2FBO_REQ(enable, "glEnable")
    A2FBO_REQ(disable, "glDisable")
    A2FBO_REQ(depthMask, "glDepthMask")
    A2FBO_REQ(colorMask, "glColorMask")
    A2FBO_REQ(activeTexture, "glActiveTexture")
    A2FBO_REQ(bindTexture, "glBindTexture")
    A2FBO_REQ(texParameteri, "glTexParameteri")
    A2FBO_REQ(createShader, "glCreateShader")
    A2FBO_REQ(shaderSource, "glShaderSource")
    A2FBO_REQ(compileShader, "glCompileShader")
    A2FBO_REQ(getShaderiv, "glGetShaderiv")
    A2FBO_REQ(getShaderInfoLog, "glGetShaderInfoLog")
    A2FBO_REQ(deleteShader, "glDeleteShader")
    A2FBO_REQ(createProgram, "glCreateProgram")
    A2FBO_REQ(attachShader, "glAttachShader")
    A2FBO_REQ(linkProgram, "glLinkProgram")
    A2FBO_REQ(getProgramiv, "glGetProgramiv")
    A2FBO_REQ(getProgramInfoLog, "glGetProgramInfoLog")
    A2FBO_REQ(deleteProgram, "glDeleteProgram")
    A2FBO_REQ(useProgram, "glUseProgram")
    A2FBO_REQ(getAttribLocation, "glGetAttribLocation")
    A2FBO_REQ(getUniformLocation, "glGetUniformLocation")
    A2FBO_REQ(uniform1i, "glUniform1i")
    A2FBO_REQ(uniform4f, "glUniform4f")
    A2FBO_REQ(uniform2f, "glUniform2f")
    A2FBO_REQ(drawElements, "glDrawElements")
    A2FBO_REQ(genVertexArrays, "glGenVertexArrays")
    A2FBO_REQ(bindVertexArray, "glBindVertexArray")
    A2FBO_REQ(genBuffers, "glGenBuffers")
    A2FBO_REQ(bindBuffer, "glBindBuffer")
    A2FBO_REQ(bufferData, "glBufferData")
    A2FBO_REQ(enableVertexAttribArray, "glEnableVertexAttribArray")
    A2FBO_REQ(vertexAttribPointer, "glVertexAttribPointer")
    A2FBO_REQ(drawArrays, "glDrawArrays")
    A2FBO_REQ(getIntegerv, "glGetIntegerv")
#undef A2FBO_REQ
    // 可选：FBO→默认 FBO 直拷。MG/ANGLE 有 glBlitFramebuffer 时优先用它，
    // 不依赖采样/输出 location；没有时退回上面的 GLSL/VBO 路径。
    gA2FboGL.blitFramebuffer = (void *)a2_fbo_sym("glBlitFramebuffer");
    gA2FboGL.isEnabled = (void *)a2_fbo_sym("glIsEnabled");
    gA2FboGL.checkFramebufferStatus = (void *)a2_fbo_sym("glCheckFramebufferStatus");
    gA2FboGL.getError = (void *)a2_fbo_sym("glGetError");
    gA2FboGL.readPixels = (void *)a2_fbo_sym("glReadPixels");
    gA2FboGL.finish = (void *)a2_fbo_sym("glFinish");
    gA2FboGL.readBuffer = (void *)a2_fbo_sym("glReadBuffer");
    gA2FboGL.scissor = (void *)a2_fbo_sym("glScissor");
    gA2FboGL.clear = (void *)a2_fbo_sym("glClear");
    gA2FboGL.clearColor = (void *)a2_fbo_sym("glClearColor");
    gA2FboGL.getFloatv = (void *)a2_fbo_sym("glGetFloatv");
    a2_fbo_log_image("glBindFramebuffer", (void *)gA2FboGL.bindFramebuffer);
    a2_fbo_log_image("glBlitFramebuffer", (void *)gA2FboGL.blitFramebuffer);
    a2_fbo_log_image("glReadPixels", (void *)gA2FboGL.readPixels);
    a2_fbo_log_image("glGetIntegerv", (void *)gA2FboGL.getIntegerv);
    gA2FboState = 1;
    a2_log_criterion(@"[A2-FBO] 专用上屏入口已就绪（blitFramebuffer=%s；不碰固定管线）",
                     gA2FboGL.blitFramebuffer ? "有" : "无");
    return 1;
}

static A2FboGLuint a2_fbo_compile(A2FboGLenum type, const char *src, const char *label) {
    A2FboGLuint s = gA2FboGL.createShader(type);
    if (s == 0) return 0;
    gA2FboGL.shaderSource(s, 1, (const A2FboGLchar *const *)&src, NULL);
    gA2FboGL.compileShader(s);
    A2FboGLint ok = 0;
    gA2FboGL.getShaderiv(s, A2FBO_GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[2048] = {0};
        A2FboGLsizei len = 0;
        gA2FboGL.getShaderInfoLog(s, (A2FboGLsizei)sizeof(log) - 1, &len, log);
        a2_log_f(@"[A2-FBO] %s 编译失败：%s", label, log);
        gA2FboGL.deleteShader(s);
        return 0;
    }
    return s;
}

static int a2_fbo_init(void) {
    if (gA2FboProg != 0) return 1;
    static const char *kVS =
        "#version 110\n"
        "attribute vec2 aPos;\n"
        "varying vec2 vUV;\n"
        "void main() {\n"
        "    vUV = vec2(aPos.x * 0.5 + 0.5, 0.5 - aPos.y * 0.5);\n"
        "    gl_Position = vec4(aPos, 0.0, 1.0);\n"
        "}\n";
    static const char *kFS =
        "#version 110\n"
        "uniform sampler2D uTex;\n"
        "varying vec2 vUV;\n"
        "void main() { gl_FragColor = texture2D(uTex, vUV); }\n";
    A2FboGLuint vs = a2_fbo_compile(A2FBO_GL_VERTEX_SHADER, kVS, "vertex");
    A2FboGLuint fs = a2_fbo_compile(A2FBO_GL_FRAGMENT_SHADER, kFS, "fragment");
    if (vs == 0 || fs == 0) {
        if (vs) gA2FboGL.deleteShader(vs);
        if (fs) gA2FboGL.deleteShader(fs);
        return 0;
    }
    A2FboGLuint p = gA2FboGL.createProgram();
    gA2FboGL.attachShader(p, vs);
    gA2FboGL.attachShader(p, fs);
    gA2FboGL.linkProgram(p);
    gA2FboGL.deleteShader(vs);
    gA2FboGL.deleteShader(fs);
    A2FboGLint ok = 0;
    gA2FboGL.getProgramiv(p, A2FBO_GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[2048] = {0};
        A2FboGLsizei len = 0;
        gA2FboGL.getProgramInfoLog(p, (A2FboGLsizei)sizeof(log) - 1, &len, log);
        a2_log_f(@"[A2-FBO] program 链接失败：%s", log);
        gA2FboGL.deleteProgram(p);
        return 0;
    }
    gA2FboProg = p;
    gA2FboPos = gA2FboGL.getAttribLocation(p, "aPos");
    gA2FboTex = gA2FboGL.getUniformLocation(p, "uTex");
    if (gA2FboPos < 0 || gA2FboTex < 0) {
        a2_log_f(@"[A2-FBO] 属性/采样器位置缺失 pos=%d tex=%d", gA2FboPos, gA2FboTex);
        gA2FboGL.deleteProgram(p);
        gA2FboProg = 0;
        return 0;
    }
    static const float kVerts[] = {
        -1.0f, -1.0f,
         3.0f, -1.0f,
        -1.0f,  3.0f,
    };
    gA2FboGL.genVertexArrays(1, &gA2FboVao);
    gA2FboGL.bindVertexArray(gA2FboVao);
    gA2FboGL.genBuffers(1, &gA2FboVbo);
    gA2FboGL.bindBuffer(A2FBO_GL_ARRAY_BUFFER, gA2FboVbo);
    gA2FboGL.bufferData(A2FBO_GL_ARRAY_BUFFER, (A2FboGLsizeiptr)sizeof(kVerts), kVerts,
                        A2FBO_GL_STATIC_DRAW);
    gA2FboGL.enableVertexAttribArray((A2FboGLuint)gA2FboPos);
    gA2FboGL.vertexAttribPointer((A2FboGLuint)gA2FboPos, 2, A2FBO_GL_FLOAT, A2FBO_GL_FALSE,
                                 2 * (A2FboGLsizei)sizeof(float), NULL);
    gA2FboGL.bindVertexArray(0);
    a2_log_criterion(@"[A2-FBO] 专用 shader/VBO 已建立（GLSL 110 → MG legacy 转换；不碰 Tesselator）");
    return 1;
}

static unsigned char a2_fbo_read_px(int x, int y, unsigned char out[4]);

static int a2_fbo_test_init(void) {
    if (gA2FboTestProg != 0) return 1;
    static const char *vs =
        "#version 110\n"
        "attribute vec2 aPos;\n"
        "uniform vec2 uOffset;\n"
        "void main() { gl_Position = vec4(aPos + uOffset, 0.0, 1.0); }\n";
    static const char *fs =
        "#version 110\n"
        "uniform vec4 uColor;\n"
        "void main() { gl_FragColor = uColor; }\n";
    A2FboGLuint v = a2_fbo_compile(A2FBO_GL_VERTEX_SHADER, vs, "test-vertex");
    A2FboGLuint f = a2_fbo_compile(A2FBO_GL_FRAGMENT_SHADER, fs, "test-fragment");
    if (v == 0 || f == 0) {
        if (v) gA2FboGL.deleteShader(v);
        if (f) gA2FboGL.deleteShader(f);
        return 0;
    }
    A2FboGLuint p = gA2FboGL.createProgram();
    gA2FboGL.attachShader(p, v);
    gA2FboGL.attachShader(p, f);
    gA2FboGL.linkProgram(p);
    gA2FboGL.deleteShader(v);
    gA2FboGL.deleteShader(f);
    A2FboGLint ok = 0;
    gA2FboGL.getProgramiv(p, A2FBO_GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[2048] = {0};
        A2FboGLsizei len = 0;
        gA2FboGL.getProgramInfoLog(p, (A2FboGLsizei)sizeof(log) - 1, &len, log);
        a2_log_f(@"[A2-FBO] 绿测 program 链接失败：%s", log);
        gA2FboGL.deleteProgram(p);
        return 0;
    }
    gA2FboTestProg = p;
    gA2FboTestPos = gA2FboGL.getAttribLocation(p, "aPos");
    gA2FboTestColor = gA2FboGL.getUniformLocation(p, "uColor");
    gA2FboTestOffset = gA2FboGL.getUniformLocation(p, "uOffset");
    if (gA2FboTestPos < 0 || gA2FboTestColor < 0 || gA2FboTestOffset < 0) {
        a2_log_f(@"[A2-FBO] 绿测位置缺失 pos=%d color=%d offset=%d",
                 gA2FboTestPos, gA2FboTestColor, gA2FboTestOffset);
        gA2FboGL.deleteProgram(p);
        gA2FboTestProg = 0;
        return 0;
    }
    static const float verts[] = {
        -0.12f, -0.12f,  0.12f, -0.12f,
        -0.12f,  0.12f,  0.12f,  0.12f,
    };
    static const unsigned short idxS[] = { 0, 1, 2, 2, 1, 3 };
    static const unsigned int idxI[] = { 0, 1, 2, 2, 1, 3 };
    gA2FboGL.genVertexArrays(1, &gA2FboTestVao);
    gA2FboGL.bindVertexArray(gA2FboTestVao);
    gA2FboGL.genBuffers(1, &gA2FboTestVbo);
    gA2FboGL.bindBuffer(A2FBO_GL_ARRAY_BUFFER, gA2FboTestVbo);
    gA2FboGL.bufferData(A2FBO_GL_ARRAY_BUFFER, (A2FboGLsizeiptr)sizeof(verts), verts,
                        A2FBO_GL_STATIC_DRAW);
    gA2FboGL.genBuffers(1, &gA2FboTestEboUS);
    gA2FboGL.bindBuffer(A2FBO_GL_ELEMENT_ARRAY_BUFFER, gA2FboTestEboUS);
    gA2FboGL.bufferData(A2FBO_GL_ELEMENT_ARRAY_BUFFER, (A2FboGLsizeiptr)sizeof(idxS), idxS,
                        A2FBO_GL_STATIC_DRAW);
    gA2FboGL.genBuffers(1, &gA2FboTestEboUI);
    gA2FboGL.bindBuffer(A2FBO_GL_ELEMENT_ARRAY_BUFFER, gA2FboTestEboUI);
    gA2FboGL.bufferData(A2FBO_GL_ELEMENT_ARRAY_BUFFER, (A2FboGLsizeiptr)sizeof(idxI), idxI,
                        A2FBO_GL_STATIC_DRAW);
    gA2FboGL.enableVertexAttribArray((A2FboGLuint)gA2FboTestPos);
    gA2FboGL.vertexAttribPointer((A2FboGLuint)gA2FboTestPos, 2, A2FBO_GL_FLOAT, A2FBO_GL_FALSE,
                                 2 * (A2FboGLsizei)sizeof(float), NULL);
    gA2FboGL.bindVertexArray(0);
    a2_log_criterion(@"[A2-FBO] 绿/蓝/黄测 shader+VBO+EBO 已建立（GLSL 110，独立于游戏）");
    return 1;
}

static void a2_fbo_test_draw(int w, int h, unsigned long frame, int probe) {
    if (frame > 600) return;
    if (!a2_fbo_test_init()) return;
    A2FboGLint prevVao = 0, prevProg = 0;
    gA2FboGL.getIntegerv(A2FBO_GL_VERTEX_ARRAY_BINDING, &prevVao);
    gA2FboGL.getIntegerv(A2FBO_GL_CURRENT_PROGRAM, &prevProg);
    A2FboGLboolean scissorWas = 0, depthWas = 0, blendWas = 0;
    if (gA2FboGL.isEnabled != NULL) {
        scissorWas = gA2FboGL.isEnabled(A2FBO_GL_SCISSOR_TEST);
        depthWas = gA2FboGL.isEnabled(A2FBO_GL_DEPTH_TEST);
        blendWas = gA2FboGL.isEnabled(A2FBO_GL_BLEND);
    }
    gA2FboGL.bindFramebuffer(A2FBO_GL_FRAMEBUFFER, 0);
    if (scissorWas) gA2FboGL.disable(A2FBO_GL_SCISSOR_TEST);
    gA2FboGL.disable(A2FBO_GL_DEPTH_TEST);
    gA2FboGL.disable(A2FBO_GL_BLEND);
    gA2FboGL.depthMask(A2FBO_GL_FALSE);
    gA2FboGL.colorMask(1, 1, 1, 1);
    gA2FboGL.useProgram(gA2FboTestProg);
    gA2FboGL.bindVertexArray(gA2FboTestVao);
    gA2FboGL.enableVertexAttribArray((A2FboGLuint)gA2FboTestPos);
    gA2FboGL.vertexAttribPointer((A2FboGLuint)gA2FboTestPos, 2, A2FBO_GL_FLOAT, A2FBO_GL_FALSE,
                                 2 * (A2FboGLsizei)sizeof(float), NULL);

    // 绿：glDrawArrays（无索引）
    gA2FboGL.uniform2f(gA2FboTestOffset, 0.0f, 0.0f);
    gA2FboGL.uniform4f(gA2FboTestColor, 0.0f, 1.0f, 0.0f, 1.0f);
    gA2FboGL.drawArrays(A2FBO_GL_TRIANGLE_STRIP, 0, 4);

    // 蓝：glDrawElements + GL_UNSIGNED_SHORT
    gA2FboGL.bindBuffer(A2FBO_GL_ELEMENT_ARRAY_BUFFER, gA2FboTestEboUS);
    gA2FboGL.uniform2f(gA2FboTestOffset, -0.35f, 0.0f);
    gA2FboGL.uniform4f(gA2FboTestColor, 0.0f, 0.0f, 1.0f, 1.0f);
    gA2FboGL.drawElements(A2FBO_GL_TRIANGLES, 6, A2FBO_GL_UNSIGNED_SHORT, NULL);

    // 黄：glDrawElements + GL_UNSIGNED_INT
    gA2FboGL.bindBuffer(A2FBO_GL_ELEMENT_ARRAY_BUFFER, gA2FboTestEboUI);
    gA2FboGL.uniform2f(gA2FboTestOffset, 0.35f, 0.0f);
    gA2FboGL.uniform4f(gA2FboTestColor, 1.0f, 1.0f, 0.0f, 1.0f);
    gA2FboGL.drawElements(A2FBO_GL_TRIANGLES, 6, A2FBO_GL_UNSIGNED_INT, NULL);

    if (gA2FboGL.finish != NULL) gA2FboGL.finish();
    if (probe) {
        unsigned char g[4] = {0, 0, 0, 0}, b[4] = {0, 0, 0, 0}, y[4] = {0, 0, 0, 0};
        gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, 0);
        if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_BACK);
        a2_fbo_read_px(w / 2, h / 2, g);
        a2_fbo_read_px((w * 325) / 1000, h / 2, b);
        a2_fbo_read_px((w * 675) / 1000, h / 2, y);
        a2_log_f(@"[A2-FBO] 绿蓝黄测 #%lu 绿=%u,%u,%u,%u 蓝=%u,%u,%u,%u 黄=%u,%u,%u,%u",
                 frame, g[0], g[1], g[2], g[3], b[0], b[1], b[2], b[3],
                 y[0], y[1], y[2], y[3]);
    }
    gA2FboGL.bindVertexArray((A2FboGLuint)prevVao);
    gA2FboGL.useProgram((A2FboGLuint)prevProg);
    gA2FboGL.depthMask(1);
    if (depthWas) gA2FboGL.enable(A2FBO_GL_DEPTH_TEST);
    if (blendWas) gA2FboGL.enable(A2FBO_GL_BLEND);
    if (scissorWas) gA2FboGL.enable(A2FBO_GL_SCISSOR_TEST);
}

static unsigned char a2_fbo_read_px(int x, int y, unsigned char out[4]) {
    out[0] = out[1] = out[2] = out[3] = 0;
    if (gA2FboGL.readPixels == NULL) return 0;
    gA2FboGL.readPixels(x, y, 1, 1, A2FBO_GL_RGBA, A2FBO_GL_UNSIGNED_BYTE, out);
    return (unsigned char)((out[0] | out[1] | out[2] | out[3]) != 0);
}

static int a2_fbo_is_blue(const unsigned char px[4]) {
    return px[2] > 200 && px[0] < 40 && px[1] < 40;
}

static int a2_fbo_any(const unsigned char px[4]) {
    return (px[0] | px[1] | px[2] | px[3]) != 0;
}

/// GLSL/VBO 兜底：把 tex 直接画到默认 FBO。
/// 用 GLSL 110：MG 对 110 的 legacy 兜底最稳（日志里 shader 2/4/8 已证明能转 ESSL300）。
static int a2_fbo_draw_shader(int tex, int w, int h, unsigned long frame, int probe) {
    if (tex <= 0 || !a2_fbo_init()) return 0;
    A2FboGLint prevVao = 0, prevProg = 0;
    if (gA2FboGL.getIntegerv != NULL) {
        gA2FboGL.getIntegerv(A2FBO_GL_VERTEX_ARRAY_BINDING, &prevVao);
        gA2FboGL.getIntegerv(A2FBO_GL_CURRENT_PROGRAM, &prevProg);
    }
    A2FboGLboolean scissorWas = 0, depthWas = 0, blendWas = 0;
    if (gA2FboGL.isEnabled != NULL) {
        scissorWas = gA2FboGL.isEnabled(A2FBO_GL_SCISSOR_TEST);
        depthWas = gA2FboGL.isEnabled(A2FBO_GL_DEPTH_TEST);
        blendWas = gA2FboGL.isEnabled(A2FBO_GL_BLEND);
    }
    gA2FboGL.bindFramebuffer(A2FBO_GL_FRAMEBUFFER, 0);
    gA2FboGL.viewport(0, 0, w, h);
    if (scissorWas) gA2FboGL.disable(A2FBO_GL_SCISSOR_TEST);
    gA2FboGL.disable(A2FBO_GL_DEPTH_TEST);
    gA2FboGL.disable(A2FBO_GL_BLEND);
    gA2FboGL.depthMask(A2FBO_GL_FALSE);
    gA2FboGL.colorMask(1, 1, 1, 1);
    gA2FboGL.useProgram(gA2FboProg);
    gA2FboGL.activeTexture(A2FBO_GL_TEXTURE0);
    gA2FboGL.bindTexture(A2FBO_GL_TEXTURE_2D, (A2FboGLuint)tex);
    gA2FboGL.texParameteri(A2FBO_GL_TEXTURE_2D, A2FBO_GL_TEXTURE_MIN_FILTER, A2FBO_GL_LINEAR);
    gA2FboGL.texParameteri(A2FBO_GL_TEXTURE_2D, A2FBO_GL_TEXTURE_MAG_FILTER, A2FBO_GL_LINEAR);
    gA2FboGL.texParameteri(A2FBO_GL_TEXTURE_2D, A2FBO_GL_TEXTURE_WRAP_S, A2FBO_GL_CLAMP_TO_EDGE);
    gA2FboGL.texParameteri(A2FBO_GL_TEXTURE_2D, A2FBO_GL_TEXTURE_WRAP_T, A2FBO_GL_CLAMP_TO_EDGE);
    gA2FboGL.uniform1i(gA2FboTex, 0);
    gA2FboGL.bindVertexArray(gA2FboVao);
    gA2FboGL.enableVertexAttribArray((A2FboGLuint)gA2FboPos);
    gA2FboGL.vertexAttribPointer((A2FboGLuint)gA2FboPos, 2, A2FBO_GL_FLOAT, A2FBO_GL_FALSE,
                                 2 * (A2FboGLsizei)sizeof(float), NULL);
    gA2FboGL.drawArrays(A2FBO_GL_TRIANGLES, 0, 3);
    if (gA2FboGL.finish != NULL) gA2FboGL.finish();

    unsigned char dst[4] = {0, 0, 0, 0};
    int dstHas = 0;
    if (gA2FboGL.readPixels != NULL) {
        gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, 0);
        if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_BACK);
        dstHas = a2_fbo_read_px(w / 2, h / 2, dst);
    }
    gA2FboGL.bindFramebuffer(A2FBO_GL_FRAMEBUFFER, 0);
    gA2FboGL.bindVertexArray((A2FboGLuint)prevVao);
    gA2FboGL.useProgram((A2FboGLuint)prevProg);
    gA2FboGL.depthMask(1);
    if (depthWas) gA2FboGL.enable(A2FBO_GL_DEPTH_TEST);
    if (blendWas) gA2FboGL.enable(A2FBO_GL_BLEND);
    if (scissorWas) gA2FboGL.enable(A2FBO_GL_SCISSOR_TEST);
    if (probe) {
        a2_log_f(@"[A2-FBO] shader 上屏 #%lu dst=%u,%u,%u,%u has=%d",
                 frame, dst[0], dst[1], dst[2], dst[3], dstHas);
    }
    return 1;
}

static void a2_fbo_clear_source_blue(int fbo, int w, int h, unsigned char out[4]) {
    if (gA2FboGL.clear == NULL || gA2FboGL.clearColor == NULL) return;
    float prev[4] = {0, 0, 0, 0};
    int havePrev = 0;
    if (gA2FboGL.getFloatv != NULL) {
        gA2FboGL.getFloatv(A2FBO_GL_COLOR_CLEAR_VALUE, prev);
        havePrev = 1;
    }
    gA2FboGL.bindFramebuffer(A2FBO_GL_DRAW_FRAMEBUFFER, (A2FboGLuint)fbo);
    gA2FboGL.colorMask(1, 1, 1, 1);
    gA2FboGL.clearColor(0.0f, 0.0f, 1.0f, 1.0f);
    gA2FboGL.clear(A2FBO_GL_COLOR_BUFFER_BIT);
    if (havePrev) gA2FboGL.clearColor(prev[0], prev[1], prev[2], prev[3]);
    gA2FboGL.bindFramebuffer(A2FBO_GL_DRAW_FRAMEBUFFER, 0);
    gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, (A2FboGLuint)fbo);
    if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_COLOR_ATTACHMENT0);
    if (gA2FboGL.finish != NULL) gA2FboGL.finish();
    a2_fbo_read_px(w / 2, h / 2, out);
}

static void a2_fbo_red_marker(unsigned long frame, int probe) {
    return;   // g24：不再画任何诊断标记，也不改 scissor box
    if (frame > 300) return;
    if (gA2FboGL.scissor == NULL || gA2FboGL.clear == NULL || gA2FboGL.clearColor == NULL) return;
    A2FboGLboolean scissorWas = 0;
    if (gA2FboGL.isEnabled != NULL) scissorWas = gA2FboGL.isEnabled(A2FBO_GL_SCISSOR_TEST);
    float prev[4] = {0, 0, 0, 0};
    int havePrev = 0;
    if (gA2FboGL.getFloatv != NULL) {
        gA2FboGL.getFloatv(A2FBO_GL_COLOR_CLEAR_VALUE, prev);
        havePrev = 1;
    }
    if (scissorWas) gA2FboGL.disable(A2FBO_GL_SCISSOR_TEST);
    gA2FboGL.enable(A2FBO_GL_SCISSOR_TEST);
    gA2FboGL.scissor(0, 0, 32, 32);
    gA2FboGL.colorMask(1, 1, 1, 1);
    gA2FboGL.clearColor(1.0f, 0.0f, 0.0f, 1.0f);
    gA2FboGL.clear(A2FBO_GL_COLOR_BUFFER_BIT);
    gA2FboGL.disable(A2FBO_GL_SCISSOR_TEST);
    if (scissorWas) gA2FboGL.enable(A2FBO_GL_SCISSOR_TEST);
    if (havePrev) gA2FboGL.clearColor(prev[0], prev[1], prev[2], prev[3]);
    if (probe) {
        unsigned char px[4] = {0, 0, 0, 0};
        gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, 0);
        if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_BACK);
        a2_fbo_read_px(16, 16, px);
        a2_log_f(@"[A2-FBO] 红标 #%lu px=%u,%u,%u,%u（默认 FBO 写入/回读自检）",
                 frame, px[0], px[1], px[2], px[3]);
    }
}

static void a2_fbo_border(int w, int h, unsigned long frame, int probe) {
    if (frame > 600) return;
    if (gA2FboGL.scissor == NULL || gA2FboGL.clear == NULL || gA2FboGL.clearColor == NULL) return;
    A2FboGLboolean scissorWas = 0;
    if (gA2FboGL.isEnabled != NULL) scissorWas = gA2FboGL.isEnabled(A2FBO_GL_SCISSOR_TEST);
    float prev[4] = {0, 0, 0, 0};
    int havePrev = 0;
    if (gA2FboGL.getFloatv != NULL) {
        gA2FboGL.getFloatv(A2FBO_GL_COLOR_CLEAR_VALUE, prev);
        havePrev = 1;
    }
    if (scissorWas) gA2FboGL.disable(A2FBO_GL_SCISSOR_TEST);
    gA2FboGL.enable(A2FBO_GL_SCISSOR_TEST);
    gA2FboGL.colorMask(1, 1, 1, 1);
    gA2FboGL.clearColor(1.0f, 0.0f, 0.0f, 1.0f);
    gA2FboGL.scissor(0, 0, w, 64);
    gA2FboGL.clear(A2FBO_GL_COLOR_BUFFER_BIT);
    gA2FboGL.scissor(0, h - 64, w, 64);
    gA2FboGL.clear(A2FBO_GL_COLOR_BUFFER_BIT);
    gA2FboGL.scissor(0, 0, 64, h);
    gA2FboGL.clear(A2FBO_GL_COLOR_BUFFER_BIT);
    gA2FboGL.scissor(w - 64, 0, 64, h);
    gA2FboGL.clear(A2FBO_GL_COLOR_BUFFER_BIT);
    gA2FboGL.disable(A2FBO_GL_SCISSOR_TEST);
    if (scissorWas) gA2FboGL.enable(A2FBO_GL_SCISSOR_TEST);
    if (havePrev) gA2FboGL.clearColor(prev[0], prev[1], prev[2], prev[3]);
    if (probe) {
        unsigned char px[4] = {0, 0, 0, 0};
        gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, 0);
        if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_BACK);
        a2_fbo_read_px(w / 2, 32, px);
        a2_log_f(@"[A2-FBO] 红框 #%lu 底边px=%u,%u,%u,%u（默认 FBO 直写自检）",
                 frame, px[0], px[1], px[2], px[3]);
    }
}

static void a2_fbo_draw(int fbo, int tex, int w, int h) {
    if (fbo <= 0 || w <= 0 || h <= 0) return;
    if (!a2_fbo_load()) return;

    static unsigned long frame = 0;
    frame++;
    const int probe = (frame <= 3 || (frame % 60) == 0);
    const int forceBlue = 0;   // g24：不再灌蓝色，避免污染主 FBO

    if (gA2FboPassthrough) {
        A2FboGLenum srcStatus = 0;
        unsigned char srcC[4] = {0, 0, 0, 0}, srcQ1[4] = {0, 0, 0, 0};
        unsigned char srcQ2[4] = {0, 0, 0, 0}, dst[4] = {0, 0, 0, 0};
        if (probe) {
            gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, (A2FboGLuint)fbo);
            if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_COLOR_ATTACHMENT0);
            if (gA2FboGL.checkFramebufferStatus != NULL) {
                srcStatus = gA2FboGL.checkFramebufferStatus(A2FBO_GL_READ_FRAMEBUFFER);
            }
            if (gA2FboGL.finish != NULL) gA2FboGL.finish();
            a2_fbo_read_px(w / 2, h / 2, srcC);
            a2_fbo_read_px(w / 3, h / 3, srcQ1);
            a2_fbo_read_px((w * 2) / 3, (h * 2) / 3, srcQ2);
            gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, 0);
            if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_BACK);
            a2_fbo_read_px(w / 2, h / 2, dst);
            gA2FboGL.bindFramebuffer(A2FBO_GL_FRAMEBUFFER, 0);
            a2_log_f(@"[A2-FBO] 直通探针 #%lu fbo=%d %dx%d srcC=%u,%u,%u,%u srcQ=%u,%u,%u,%u "
                     @"dst=%u,%u,%u,%u srcStatus=0x%x",
                     frame, fbo, w, h, srcC[0], srcC[1], srcC[2], srcC[3],
                     srcQ1[0], srcQ1[1], srcQ1[2], srcQ1[3],
                     dst[0], dst[1], dst[2], dst[3], (unsigned)srcStatus);

            A2FboGLint prog = 0, box[4] = {0, 0, 0, 0}, mask[4] = {0, 0, 0, 0}, vp[4] = {0, 0, 0, 0};
            if (gA2FboGL.getIntegerv != NULL) {
                gA2FboGL.getIntegerv(A2FBO_GL_CURRENT_PROGRAM, &prog);
                gA2FboGL.getIntegerv(A2FBO_GL_SCISSOR_BOX, box);
                gA2FboGL.getIntegerv(A2FBO_GL_COLOR_WRITEMASK, mask);
                gA2FboGL.getIntegerv(A2FBO_GL_VIEWPORT, vp);
            }
            int scissorOn = 0, depthOn = 0, blendOn = 0;
            if (gA2FboGL.isEnabled != NULL) {
                scissorOn = gA2FboGL.isEnabled(A2FBO_GL_SCISSOR_TEST);
                depthOn = gA2FboGL.isEnabled(A2FBO_GL_DEPTH_TEST);
                blendOn = gA2FboGL.isEnabled(A2FBO_GL_BLEND);
            }
            int link = 0, pos = -1, col = -1, uv = -1;
            if (prog > 0 && gA2FboGL.getProgramiv != NULL) {
                gA2FboGL.getProgramiv(prog, A2FBO_GL_LINK_STATUS, &link);
                pos = gA2FboGL.getAttribLocation(prog, "Position");
                col = gA2FboGL.getAttribLocation(prog, "Color");
                uv = gA2FboGL.getAttribLocation(prog, "UV0");
            }
            a2_log_f(@"[A2-FBO] 状态 #%lu scissor=%d box=%d,%d,%d,%d mask=%d%d%d%d depth=%d "
                     @"blend=%d prog=%d link=%d pos=%d col=%d uv=%d vp=%d,%d,%d,%d",
                     frame, scissorOn, box[0], box[1], box[2], box[3],
                     mask[0], mask[1], mask[2], mask[3], depthOn, blendOn,
                     prog, link, pos, col, uv, vp[0], vp[1], vp[2], vp[3]);
        }
        a2_fbo_border(w, h, frame, probe);
        a2_fbo_test_draw(w, h, frame, probe);
        return;
    }

    if (gA2FboUseShader) {
        if (a2_fbo_draw_shader(tex, w, h, frame, probe)) {
            a2_fbo_red_marker(frame, probe);
            return;
        }
        gA2FboUseShader = 0;   // shader 初始化失败 ⇒ 回到 blit 路径
    }

    // ★首选：FBO(源) → 默认 FBO(屏幕) 直拷★
    //   MG 的 GL 对象名由 MG 认；入口已从 MG 句柄取，不能用 RTLD_DEFAULT。
    if (gA2FboGL.blitFramebuffer != NULL) {
        if (probe && gA2FboGL.getError != NULL) {
            while (gA2FboGL.getError() != A2FBO_GL_NO_ERROR) { }
        }

        A2FboGLint priorRead = -1, priorDraw = -1;
        if (probe && gA2FboGL.getIntegerv != NULL) {
            gA2FboGL.getIntegerv(A2FBO_GL_READ_FRAMEBUFFER_BINDING, &priorRead);
            gA2FboGL.getIntegerv(A2FBO_GL_DRAW_FRAMEBUFFER_BINDING, &priorDraw);
        }
        gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, (A2FboGLuint)fbo);
        gA2FboGL.bindFramebuffer(A2FBO_GL_DRAW_FRAMEBUFFER, 0);

        unsigned char srcC[4] = {0, 0, 0, 0}, srcQ1[4] = {0, 0, 0, 0}, srcQ2[4] = {0, 0, 0, 0};
        unsigned char dstB[4] = {0, 0, 0, 0}, dstA[4] = {0, 0, 0, 0};
        unsigned char srcAfterClear[4] = {0, 0, 0, 0};
        A2FboGLenum srcStatus = 0, dstStatus = 0, errBefore = 0, errAfter = 0;
        int srcHas = 0;

        if (probe) {
            if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_COLOR_ATTACHMENT0);
            if (gA2FboGL.checkFramebufferStatus != NULL) {
                srcStatus = gA2FboGL.checkFramebufferStatus(A2FBO_GL_READ_FRAMEBUFFER);
                dstStatus = gA2FboGL.checkFramebufferStatus(A2FBO_GL_DRAW_FRAMEBUFFER);
            }
            if (gA2FboGL.finish != NULL) gA2FboGL.finish();
            a2_fbo_read_px(w / 2, h / 2, srcC);
            a2_fbo_read_px(w / 3, h / 3, srcQ1);
            a2_fbo_read_px((w * 2) / 3, (h * 2) / 3, srcQ2);
            srcHas = a2_fbo_any(srcC) || a2_fbo_any(srcQ1) || a2_fbo_any(srcQ2);

            // 默认 FBO 在 blit 之前的内容（用 GL_BACK 读，不能沿用 COLOR_ATTACHMENT0）
            gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, 0);
            if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_BACK);
            a2_fbo_read_px(w / 2, h / 2, dstB);
            gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, (A2FboGLuint)fbo);
            if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_COLOR_ATTACHMENT0);
            if (gA2FboGL.getError != NULL) errBefore = gA2FboGL.getError();
        }

        if (forceBlue) {
            a2_fbo_clear_source_blue(fbo, w, h, srcAfterClear);
            srcHas = 1;
        }

        gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, (A2FboGLuint)fbo);
        gA2FboGL.bindFramebuffer(A2FBO_GL_DRAW_FRAMEBUFFER, 0);
        gA2FboGL.blitFramebuffer(0, 0, w, h, 0, 0, w, h,
                                 A2FBO_GL_COLOR_BUFFER_BIT, A2FBO_GL_NEAREST);
        int dstHas = 0;
        if (probe) {
            if (gA2FboGL.finish != NULL) gA2FboGL.finish();
            gA2FboGL.bindFramebuffer(A2FBO_GL_READ_FRAMEBUFFER, 0);
            if (gA2FboGL.readBuffer != NULL) gA2FboGL.readBuffer(A2FBO_GL_BACK);
            dstHas = a2_fbo_read_px(w / 2, h / 2, dstA);
            if (gA2FboGL.getError != NULL) errAfter = gA2FboGL.getError();
        }
        gA2FboGL.bindFramebuffer(A2FBO_GL_FRAMEBUFFER, 0);

        if (probe) {
            a2_log_f(@"[A2-FBO] 探针 #%lu fbo=%d %dx%d srcC=%u,%u,%u,%u srcQ=%u,%u,%u,%u "
                     @"srcStatus=0x%x dstB=%u,%u,%u,%u dstA=%u,%u,%u,%u dstStatus=0x%x "
                     @"err=0x%x/0x%x prior(R/D)=%d/%d",
                     frame, fbo, w, h, srcC[0], srcC[1], srcC[2], srcC[3],
                     srcQ1[0], srcQ1[1], srcQ1[2], srcQ1[3],
                     (unsigned)srcStatus, dstB[0], dstB[1], dstB[2], dstB[3],
                     dstA[0], dstA[1], dstA[2], dstA[3], (unsigned)dstStatus,
                     (unsigned)errBefore, (unsigned)errAfter, priorRead, priorDraw);
            if (forceBlue) {
                a2_log_f(@"[A2-FBO] 蓝测 #%lu 清蓝后src=%u,%u,%u,%u blit后dst=%u,%u,%u,%u ⇒ %s",
                         frame, srcAfterClear[0], srcAfterClear[1], srcAfterClear[2], srcAfterClear[3],
                         dstA[0], dstA[1], dstA[2], dstA[3],
                         a2_fbo_is_blue(dstA) ? "blit 搬运成功" : "blit 未搬运");
            }
        }

        int switched = 0;
        if (forceBlue && !a2_fbo_is_blue(dstA)) {
            gA2FboUseShader = 1;
            switched = 1;
            a2_log_f(@"[A2-FBO] ★蓝测失败 ⇒ glBlitFramebuffer 在 MG 上不搬像素，切 GLSL/VBO★");
        } else if (probe && !forceBlue) {
            if (srcHas && !dstHas) gA2FboBadBlits++;
            else if (dstHas) gA2FboBadBlits = 0;
            if (gA2FboBadBlits >= 3) {
                gA2FboUseShader = 1;
                switched = 1;
                a2_log_f(@"[A2-FBO] ★连续 %d 次源有内容/默认 FBO 仍空 ⇒ 切 GLSL/VBO★", gA2FboBadBlits);
            }
        }
        if (switched) {
            if (a2_fbo_draw_shader(tex, w, h, frame, probe)) {
                a2_fbo_red_marker(frame, probe);
                return;
            }
        }
        a2_fbo_red_marker(frame, probe);
        return;
    }

    // 没有 glBlitFramebuffer：直接走 GLSL/VBO。
    a2_fbo_draw_shader(tex, w, h, frame, probe);
    a2_fbo_red_marker(frame, probe);
}

static void a2_fbo_jni_class_name(JNIEnv *env, jobject obj, char *out, size_t cap) {
    if (cap == 0) return;
    out[0] = '\0';
    if (obj == NULL) { snprintf(out, cap, "<null>"); return; }
    jclass cls = (*env)->GetObjectClass(env, obj);
    if (cls == NULL) { (*env)->ExceptionClear(env); snprintf(out, cap, "<err>"); return; }
    jclass classClass = (*env)->FindClass(env, "java/lang/Class");
    jmethodID getName = classClass ? (*env)->GetMethodID(env, classClass, "getName", "()Ljava/lang/String;") : NULL;
    jstring js = getName ? (jstring)(*env)->CallObjectMethod(env, cls, getName) : NULL;
    if (js != NULL) {
        const char *s = (*env)->GetStringUTFChars(env, js, NULL);
        snprintf(out, cap, "%s", s ? s : "?");
        if (s) (*env)->ReleaseStringUTFChars(env, js, s);
        (*env)->DeleteLocalRef(env, js);
    } else {
        (*env)->ExceptionClear(env);
        snprintf(out, cap, "<err>");
    }
    if (classClass) (*env)->DeleteLocalRef(env, classClass);
    (*env)->DeleteLocalRef(env, cls);
}

/// 1.16.5：从 native 反射读 Minecraft.screen / overlay / level / noRender / mainFbo。
/// 说明：A2FboBlit 由启动器类加载器加载，FindClass("djz") 在 g18 真机上失败；
/// 这里依次尝试 native 声明类加载器 → 当前线程 context loader → 系统 loader。
static jclass a2_fbo_find_game_class(JNIEnv *env, char *loaderName, size_t cap) {
    if (loaderName && cap) loaderName[0] = '\0';
    jclass c = (*env)->FindClass(env, "djz");
    if (c != NULL) {
        if (loaderName && cap) snprintf(loaderName, cap, "native-declaring");
        return c;
    }
    (*env)->ExceptionClear(env);

    jclass threadClass = (*env)->FindClass(env, "java/lang/Thread");
    jclass clClass = (*env)->FindClass(env, "java/lang/ClassLoader");
    jmethodID loadClass = clClass ? (*env)->GetMethodID(env, clClass, "loadClass",
                                                        "(Ljava/lang/String;)Ljava/lang/Class;") : NULL;
    jstring name = (*env)->NewStringUTF(env, "djz");

    if (threadClass != NULL && clClass != NULL && loadClass != NULL) {
        jmethodID cur = (*env)->GetStaticMethodID(env, threadClass, "currentThread",
                                                  "()Ljava/lang/Thread;");
        jmethodID getCcl = (*env)->GetMethodID(env, threadClass, "getContextClassLoader",
                                               "()Ljava/lang/ClassLoader;");
        jobject th = cur ? (*env)->CallStaticObjectMethod(env, threadClass, cur) : NULL;
        jobject cl = (th && getCcl) ? (*env)->CallObjectMethod(env, th, getCcl) : NULL;
        if (cl != NULL) {
            if (loaderName && cap) a2_fbo_jni_class_name(env, cl, loaderName, cap);
            c = (jclass)(*env)->CallObjectMethod(env, cl, loadClass, name);
            if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); c = NULL; }
            if (c != NULL) {
                (*env)->DeleteLocalRef(env, cl);
                if (th) (*env)->DeleteLocalRef(env, th);
                (*env)->DeleteLocalRef(env, name);
                (*env)->DeleteLocalRef(env, clClass);
                (*env)->DeleteLocalRef(env, threadClass);
                return c;
            }
            (*env)->DeleteLocalRef(env, cl);
        }
        if (th) (*env)->DeleteLocalRef(env, th);
    }

    if (clClass != NULL && loadClass != NULL) {
        jmethodID getSys = (*env)->GetStaticMethodID(env, clClass, "getSystemClassLoader",
                                                     "()Ljava/lang/ClassLoader;");
        jobject sys = getSys ? (*env)->CallStaticObjectMethod(env, clClass, getSys) : NULL;
        if (sys != NULL) {
            if (loaderName && cap) a2_fbo_jni_class_name(env, sys, loaderName, cap);
            c = (jclass)(*env)->CallObjectMethod(env, sys, loadClass, name);
            if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); c = NULL; }
            (*env)->DeleteLocalRef(env, sys);
            if (c != NULL) {
                (*env)->DeleteLocalRef(env, name);
                (*env)->DeleteLocalRef(env, clClass);
                if (threadClass) (*env)->DeleteLocalRef(env, threadClass);
                return c;
            }
        }
    }

    if (name) (*env)->DeleteLocalRef(env, name);
    if (clClass) (*env)->DeleteLocalRef(env, clClass);
    if (threadClass) (*env)->DeleteLocalRef(env, threadClass);
    return NULL;
}

static void a2_fbo_log_game_state(JNIEnv *env, unsigned long n) {
    static int failed = 0;
    if (failed || env == NULL) return;
    char loaderName[128] = {0};
    jclass mcClass = a2_fbo_find_game_class(env, loaderName, sizeof(loaderName));
    if (mcClass == NULL) {
        (*env)->ExceptionClear(env);
        failed = 1;
        a2_log_f(@"[A2-FBO] 游戏状态：找不到 djz（loader=%s；后续不再试）",
                 loaderName[0] ? loaderName : "?");
        return;
    }
    jfieldID instF = (*env)->GetStaticFieldID(env, mcClass, "F", "Ldjz;");
    if (instF == NULL) {
        (*env)->ExceptionClear(env);
        failed = 1;
        a2_log_f(@"[A2-FBO] 游戏状态：Minecraft.F 字段失败（后续不再试）");
        (*env)->DeleteLocalRef(env, mcClass);
        return;
    }
    jobject mc = (*env)->GetStaticObjectField(env, mcClass, instF);
    if (mc == NULL) {
        (*env)->ExceptionClear(env);
        failed = 1;
        a2_log_f(@"[A2-FBO] 游戏状态：Minecraft 实例为空（后续不再试）");
        (*env)->DeleteLocalRef(env, mcClass);
        return;
    }
    jfieldID screenF = (*env)->GetFieldID(env, mcClass, "y", "Ldot;");
    jfieldID overlayF = (*env)->GetFieldID(env, mcClass, "z", "Ldon;");
    jfieldID noRenderF = (*env)->GetFieldID(env, mcClass, "x", "Z");
    if (screenF == NULL || overlayF == NULL || noRenderF == NULL) {
        (*env)->ExceptionClear(env);
        failed = 1;
        a2_log_f(@"[A2-FBO] 游戏状态：screen/overlay/noRender 字段失败（后续不再试）");
        (*env)->DeleteLocalRef(env, mc);
        (*env)->DeleteLocalRef(env, mcClass);
        return;
    }
    jobject screen = (*env)->GetObjectField(env, mc, screenF);
    jobject overlay = (*env)->GetObjectField(env, mc, overlayF);
    jboolean noRender = (*env)->GetBooleanField(env, mc, noRenderF);

    char sScreen[128] = {0}, sOverlay[128] = {0}, sLevel[128] = {0};
    a2_fbo_jni_class_name(env, screen, sScreen, sizeof(sScreen));
    a2_fbo_jni_class_name(env, overlay, sOverlay, sizeof(sOverlay));

    jobject level = NULL;
    jfieldID levelF = (*env)->GetFieldID(env, mcClass, "r", "Ldwt;");
    if (levelF != NULL) {
        level = (*env)->GetObjectField(env, mc, levelF);
    } else {
        (*env)->ExceptionClear(env);
    }
    a2_fbo_jni_class_name(env, level, sLevel, sizeof(sLevel));

    int mainFbo = -1;
    jfieldID anF = (*env)->GetFieldID(env, mcClass, "an", "Ldeg;");
    if (anF != NULL) {
        jobject target = (*env)->GetObjectField(env, mc, anF);
        if (target != NULL) {
            jclass degClass = (*env)->GetObjectClass(env, target);
            jfieldID fF = degClass ? (*env)->GetFieldID(env, degClass, "f", "I") : NULL;
            if (fF != NULL) mainFbo = (*env)->GetIntField(env, target, fF);
            if (degClass) (*env)->DeleteLocalRef(env, degClass);
            (*env)->DeleteLocalRef(env, target);
        }
    } else {
        (*env)->ExceptionClear(env);
    }

    a2_log_f(@"[A2-FBO] 游戏状态 #%lu screen=%s overlay=%s level=%s noRender=%d mainFbo=%d",
             n, sScreen, sOverlay, sLevel, (int)noRender, mainFbo);

    if (level) (*env)->DeleteLocalRef(env, level);
    if (screen) (*env)->DeleteLocalRef(env, screen);
    if (overlay) (*env)->DeleteLocalRef(env, overlay);
    (*env)->DeleteLocalRef(env, mc);
    (*env)->DeleteLocalRef(env, mcClass);
}

JNIEXPORT void JNICALL Java_a2_A2FboBlit_blitNative(JNIEnv *env, jclass clazz,
                                                    jint fbo, jint tex, jint width, jint height,
                                                    jboolean disableBlend) {
    (void)clazz;
    (void)disableBlend;   // 最终上屏始终按不透明处理；原版 blitToScreen 也是 disableBlend=true
    static unsigned long n = 0;
    n++;
    if (n <= 3 || (n % 60) == 0) {
        a2_fbo_log_game_state(env, n);
    }
    if (n <= 3 || (n % 600) == 0) {
        a2_log_f(@"[A2-FBO] blit #%lu fbo=%d tex=%d %dx%d（专用上屏入口）",
                 n, (int)fbo, (int)tex, (int)width, (int)height);
    }
    a2_fbo_draw((int)fbo, (int)tex, (int)width, (int)height);
}

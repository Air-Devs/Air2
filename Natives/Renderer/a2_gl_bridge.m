// ============================================================================
//  Natives/Renderer/a2_gl_bridge.m
//  Air2 —— ★GL 桥★实现（职责/边界见同名头文件）
// ----------------------------------------------------------------------------
//  实现要点：
//    · 只用 dlopen/dlsym 取库与符号 —— 不把 EGL/GLES/GL4ES **链接**进主二进制
//      （它们随包在 Frameworks/，运行期按 `-Djava.library.path` 同一目录解析）；
//      因此本文件不 import 任何 EGL/GL 头，只按 Khronos 公开 ABI 自声明最小类型
//      （EGLDisplay=void* 等 + 常量数值，属事实性接口约定，非任何实现搬运）。
//    · 兼容底（EGL/GLES + GL4ES）的 rpath 已指向 `@executable_path/Frameworks`
//      （见随仓件 LC_LOAD_DYLIB：libgl4es → @rpath/libEGL.framework/libEGL、
//      @rpath/libGLESv2.framework/libGLESv2）⇒ 只要三者同目录即可解析。
//    · 归一化「可渲染句柄」：宿主给的是承载视图（UIView）时取其 `layer`
//      （★通用 CALayer，非 Metal 专有★）；已是 CALayer 的对象原样使用。
//      ★本层不 import UIKit/QuartzCore/Metal★ —— 只经 ObjC 运行时取 `layer`。
//    · 一切失败只**记日志 + 返回码**，绝不 abort/抛异常；上层据此如实阻断。
//
//  净室：本文件按 EGL/Khronos 公开行为约定与 Apple 公开文档独立编写，
//        只**读**老线（runtime_native）的既有约定（EGLNativeWindowType 取 layer 的
//        行为事实），未复制其任何代码。
// ============================================================================
#include <pthread.h>
#include <sys/mman.h>          // ★[A2-MG-SHIM] mprotect（改写 MG 的 glGetError）
#include <libkern/OSCacheControl.h>   // sys_icache_invalidate
#include <errno.h>
#import "a2_gl_bridge.h"
#import "a2_gl2_shim.h"   // ★[A2-GL2] 自研固定管线（默认关；见 a2_gl2_shim.m 文件头）★
#import "a2_log.h"
#import "a2_frame_perf.h"   // ★[FRAME-PERF] 与渲染器无关的帧性能判据（本文件的帧动作每帧记一次）
#import "A2JITEnvironment.h"   // ★[A2PROBE]★ a2_jit_probe_arm（把 KW/ANGLE 的 glLoadIdentity 交给脚本布断点）
#import "a2_gl_egl_types.h"     // ★EAGL 已移除★：只保留 EGL 类型/常量（实现属 MG/ANGLE）
#import "a2_sfpew_host.h"      // ★[A2-SFPEW] 固定管线档位★：只在本档位命中时被调用（见 ①c / ④ / ⑤b）

#if TARGET_OS_IPHONE || TARGET_OS_SIMULATOR
#import <UIKit/UIKit.h>      // ★图层补救用：UIWindow / UIScene / UIView（1.20.1 同款修法）
#endif
#import <objc/message.h>   // objc_msgSend（动态取 layer 用；不 import UIKit）
#import <dlfcn.h>
#include <unistd.h>       // usleep（首次 make_current 等宿主视图就绪的有界等待）
#include <time.h>         // clock_gettime(CLOCK_MONOTONIC)（MG 引导的耗时判据）
#include <string.h>
#include <stdio.h>
#include <stdint.h>
#include <mach-o/dyld.h>  // _dyld_image_count / _dyld_get_image_header（④a2 interpose 的目标镜像）
#include <mach-o/loader.h>   // struct mach_header（dyld_dynamic_interpose 的第一个实参）

// ---------------------------------------------------------------------------
// 常量（判据锚点 / 库相对路径）
// ---------------------------------------------------------------------------
const char *const A2GlBridgeJudgementTag        = "[A2-GLBRIDGE]";
const char *const A2GlBridgeEglLibraryRelPath   = "libEGL.framework/libEGL";
const char *const A2GlBridgeGlesLibraryRelPath  = "libGLESv2.framework/libGLESv2";

/// ★NG-GL4ES / KW★ 的 dylib 文件名（= 渲染器清单里的标识，见 `A2RendererCatalog`）。
/// Natives 不认识 Core、Core 也反向依赖不了本层（分层）⇒ 这里是字面量，
/// 与 `a2_renderer.h` 的 `A2RendererMetalDylibName` / `A2RendererCompatDylibName` 同一做法。
static const char *const A2GlBridgeKryptonDylibName = "libnggl4es_kw.dylib";

/// ★A2KWUseES1 的编译期默认值★（A/B 出包时只改这一处，或用命令行 `-DA2_KW_USE_ES1_DEFAULT=1`）
///   0 = 请求 ES3（现状默认）  1 = 请求 ES1  2 = 请求 ES2
///   运行期仍由偏好键 `A2KWContextMode`（String: es1/es2/es3）覆盖；兼容旧键 A2KWUseES1（Boolean）。
#ifndef A2_KW_CONTEXT_MODE_DEFAULT
#define A2_KW_CONTEXT_MODE_DEFAULT 0
#endif
/// D 包用：1 ⇒ 在 initialize_gl4es 之前注入 LIBGL_ES=3 / LIBGL_GL=21（gl4es 血统的 shader 模拟开关）
#ifndef A2_KW_ENV_HINT_DEFAULT
#define A2_KW_ENV_HINT_DEFAULT 0
#endif

/// 偏好键名（运行期覆盖用；只影响 NG-GL4ES / KW 的上下文版本）
static NSString *const A2GlBridgeKWUseES1Key = @"A2KWUseES1";
static NSString *const A2GlBridgeKWContextModeKey = @"A2KWContextMode";

/// ★2026-12-05 lastlog-145★ 读 KW 上下文模式（0=ES3 1=ES1 2=ES2）。
/// 上一版只改了 context 的 client version，eglChooseConfig 仍是 ES3_BIT，
/// 实际拿到的还是 ES3 上下文（KW 日志 `GL_EXT_draw_buffers is in core ES3`）。
/// config 和 context 必须用同一档位；这个 helper 是唯一读取点。
static NSInteger a2_gl_bridge_kw_context_mode(void) {
    NSInteger kwMode = A2_KW_CONTEXT_MODE_DEFAULT;
    id m = [NSUserDefaults.standardUserDefaults objectForKey:A2GlBridgeKWContextModeKey];
    if ([m isKindOfClass:NSString.class]) {
        NSString *s = [(NSString *)m lowercaseString];
        if ([s isEqualToString:@"es1"]) kwMode = 1;
        else if ([s isEqualToString:@"es2"]) kwMode = 2;
        else if ([s isEqualToString:@"es3"]) kwMode = 0;
    } else if (m != nil) {
        kwMode = [NSUserDefaults.standardUserDefaults boolForKey:A2GlBridgeKWUseES1Key] ? 1 : 0;
    }
    return kwMode;
}

// ---------------------------------------------------------------------------
// EGL/GL 最小类型与常量（Khronos 公开 ABI 的事实性数值；本层不 import 其头文件）
// ---------------------------------------------------------------------------
typedef void     *A2EGLDisplay;
typedef void     *A2EGLConfig;
typedef void     *A2EGLContext;
typedef void     *A2EGLSurface;
typedef void     *A2EGLNativeWindowType;
typedef int32_t   A2EGLint;
typedef uint32_t  A2EGLBoolean;
typedef uint32_t  A2EGLenum;

typedef A2EGLDisplay  (*A2PFN_eglGetDisplay)(void *displayId);
typedef A2EGLBoolean  (*A2PFN_eglInitialize)(A2EGLDisplay, A2EGLint *, A2EGLint *);
typedef A2EGLBoolean  (*A2PFN_eglBindAPI)(A2EGLenum);
typedef A2EGLBoolean  (*A2PFN_eglChooseConfig)(A2EGLDisplay, const A2EGLint *, A2EGLConfig *, A2EGLint, A2EGLint *);
typedef A2EGLContext  (*A2PFN_eglCreateContext)(A2EGLDisplay, A2EGLConfig, A2EGLContext, const A2EGLint *);
typedef A2EGLSurface  (*A2PFN_eglCreateWindowSurface)(A2EGLDisplay, A2EGLConfig, A2EGLNativeWindowType, const A2EGLint *);
/// ★[A2-MG-EGL] 引导专用★：raw ANGLE 的 16x16 pbuffer（老 Air Task 36 的临时上下文载体）
typedef A2EGLSurface  (*A2PFN_eglCreatePbufferSurface)(A2EGLDisplay, A2EGLConfig, const A2EGLint *);
/// ★[A2-MG-EGL] 生命周期之一★（eglSwapInterval；前端有就从前端取）
typedef A2EGLBoolean  (*A2PFN_eglSwapInterval)(A2EGLDisplay, A2EGLint);
typedef A2EGLBoolean  (*A2PFN_eglMakeCurrent)(A2EGLDisplay, A2EGLSurface, A2EGLSurface, A2EGLContext);
typedef A2EGLBoolean  (*A2PFN_eglSwapBuffers)(A2EGLDisplay, A2EGLSurface);
typedef A2EGLint      (*A2PFN_eglGetError)(void);
typedef void         *(*A2PFN_eglGetProcAddress)(const char *);
typedef A2EGLBoolean  (*A2PFN_eglDestroySurface)(A2EGLDisplay, A2EGLSurface);
typedef A2EGLBoolean  (*A2PFN_eglDestroyContext)(A2EGLDisplay, A2EGLContext);
typedef A2EGLBoolean  (*A2PFN_eglTerminate)(A2EGLDisplay);
typedef A2EGLBoolean  (*A2PFN_eglQuerySurface)(A2EGLDisplay, A2EGLSurface, A2EGLint, A2EGLint *);
typedef A2EGLBoolean  (*A2PFN_eglGetConfigAttrib)(A2EGLDisplay, A2EGLConfig, A2EGLint, A2EGLint *);

typedef void      (*A2PFN_glClear)(uint32_t);
typedef void      (*A2PFN_glClearColor)(float, float, float, float);
typedef uint32_t  (*A2PFN_glGetError)(void);
typedef void      (*A2PFN_glViewport)(int, int, int, int);
typedef void      (*A2PFN_glScissor)(int, int, int, int);
typedef void      (*A2PFN_glEnable)(uint32_t);
typedef void      (*A2PFN_glDisable)(uint32_t);
typedef void      (*A2PFN_glGetIntegerv)(uint32_t, int *);

// ---- ★gl4es 家族（NG-GL4ES / KW）的宿主契约★（上游原型都是 `void f(void)`）----
//  · `set_getprocaddress(void *(*)(const char *))`：把 GLES 入口解析器交给 gl4es。
//    该变体是 `-DNOEGL` 编的 —— 它不建自己的 EGL、也不 dlopen GLESv2 去摸入口，
//    不注册就只能退到 `dlsym(RTLD_NEXT)`，而 ANGLE 比它先加载 ⇒ 一个入口都找不到。
//  · `initialize_gl4es(void)`：`-DNO_INIT_CONSTRUCTOR` 把构造器关掉之后，初始化是宿主的责任。
//    漏掉的表现是「不崩但黑屏 / GL 调用全空」，所以本桥在 context current 之后立刻调它。
typedef void      (*A2PFN_initialize_gl4es)(void);
typedef void      (*A2PFN_set_getprocaddress)(void *(*)(const char *));

#define A2_EGL_DEFAULT_DISPLAY       ((void *)0)
#define A2_EGL_NO_DISPLAY            ((A2EGLDisplay)0)
#define A2_EGL_NO_CONTEXT            ((A2EGLContext)0)
#define A2_EGL_NO_SURFACE            ((A2EGLSurface)0)
#define A2_EGL_SUCCESS               0x3000
#define A2_EGL_OPENGL_ES_API         0x30A0
// ★对齐老 Air `Natives/ctxbridges/gl_bridge.m:1697`（926629869）★：KW 走 `EGL_OPENGL_ES3_BIT`（0x40），
//   不是 ES2_BIT（0x4）。老 Air 给 1.7.10 与 1.20 建的是同一个 ES3 config + ES3 上下文，不做版本分档。
#define A2_EGL_OPENGL_ES3_BIT        0x40
#define A2_EGL_OPENGL_ES2_BIT        0x0004
#define A2_EGL_SURFACE_TYPE          0x3033
#define A2_EGL_WINDOW_BIT            0x0004
#define A2_EGL_PBUFFER_BIT           0x0001
#define A2_EGL_RENDERABLE_TYPE       0x3040
#define A2_EGL_RED_SIZE              0x3024
#define A2_EGL_GREEN_SIZE            0x3023
#define A2_EGL_BLUE_SIZE             0x3022
#define A2_EGL_ALPHA_SIZE            0x3021
#define A2_EGL_DEPTH_SIZE            0x3025
#define A2_EGL_STENCIL_SIZE          0x3026
#define A2_EGL_NONE                  0x3038
#define A2_EGL_CONTEXT_CLIENT_VERSION 0x3098
#define A2_EGL_CONTEXT_MINOR_VERSION  0x30FB
// ★2026-12-05 lastlog-146 / ANGLE 官方扩展★ EGL_ANGLE_create_context_client_arrays
//   默认 EGL_FALSE ⇒ ANGLE 拒绝客户端顶点/索引数组（glVertexAttribPointer buf=0、
//   glDrawElements 客户端索引都会 1282）。KW 正好走客户端数组 ⇒ 建上下文时必须显式开。
#define A2_EGL_CONTEXT_CLIENT_ARRAYS_ENABLED_ANGLE 0x3452
#define A2_EGL_TRUE                  1
#define A2_GL_CLIENT_ARRAYS_ANGLE    0x93AA
#define A2_EGL_WIDTH                 0x3057
#define A2_EGL_HEIGHT                0x3056
#define A2_GL_COLOR_BUFFER_BIT       0x00004000
#define A2_GL_SCISSOR_BOX            0x0C10
#define A2_GL_SCISSOR_TEST           0x0C11

// ---------------------------------------------------------------------------
// 桥状态（一次性：attach 成功后驻留到进程结束/再次 attach）
// ---------------------------------------------------------------------------
/// 当前后端的 dylib 名（attach 时记录；帧回调据此跳过危险调用）。
static char gBackendName[96] = {0};

/// ★宿主 EGL 后端★（`libeagl.dylib`）：EGL 由本二进制提供（假 EGL → EAGL），GL 层是 MobileGlues。
/// 建面/上下文版本/库来源都据此分叉；attach 时置位，teardown 清零。
static int   gHostEgl = 0;

/// ★[A2-SFPEW] 本轮 GL 解析是否先问 SFPEW★：1 = 独立档位（①c）**或** 兼容层（①d）已就绪。
/// 写点只有两个：`a2_gl_bridge_attach` 的 ①c/①d（置 1）与 `a2_gl_bridge_teardown`（清 0）。
/// ★只被 ⑦ 的两个解析出口读★（`a2_gl_bridge_gl_symbol` / `a2_gl_bridge_gles_getprocaddress`）——
/// 这两个出口不改变任何后端的建面/换页/上下文口径，因此兼容层能叠在 MG 等后端上而**不动它们**。
/// 独立档位 / 兼容层都不成立时它恒为 0，现有各版本的路径与全局状态（环境变量 / 句柄）一字不动。
static int   gSfpewTier = 0;

/// ★2026-11-01 符号隔离开关★ 默认把 ANGLE / 渲染器 dylib 以 RTLD_LOCAL 加载，
///   不让 egl*/gl* 进入进程的 flat namespace —— 这是「账号页闪退」的根治方向：
///   系统框架（CoreImage/CoreUI）建 EAGL 上下文时不会再解析到我们的实现。
///   回退开关：环境变量 A2_GL_RTLD=global（或 1）恢复旧的 RTLD_GLOBAL 行为。
static int a2_gl_bridge_use_global_rtld(void) {
    const char *v = getenv("A2_GL_RTLD");
    if (v == NULL) return 0;                       // 默认 LOCAL
    return (strcmp(v, "global") == 0 || strcmp(v, "GLOBAL") == 0 || strcmp(v, "1") == 0);
}

static int a2_gl_bridge_rtld_flags(void) {
    return RTLD_LAZY | (a2_gl_bridge_use_global_rtld() ? RTLD_GLOBAL : RTLD_LOCAL);
}

/// ★[A2-SFPEW] 独立档位标记★：1 = 渲染器**就是** SFPEW（①c）。
/// 与 `gSfpewTier` 分开的原因：兼容层（①d）**不接管建面/换页** —— 那三处（④ 不重复 dlopen /
/// ⑤b makeCurrent+swapBuffers / ⑥ ES3 config）只认本标记 ⇒ 兼容层叠加时后端仍走它自己的原路径。
static int   gSfpewStandalone = 0;

/// ★建面用的 EGL 入口从哪来★（★全项目只有两个值、一个产地★：attach 的 MG 探测；teardown 复位）。
typedef enum {
    A2GlBridgeEglSourceAngle = 0,   ///< 非 MG 自带 —— ANGLE 兼容底（`Frameworks/libEGL.framework/libEGL`）或宿主假 EGL（主镜像）
    A2GlBridgeEglSourceMG    = 1,   ///< 渲染器自带 —— `libmobileglues.dylib` 自己导出整套 `egl*`
} A2GlBridgeEglSource;

/// 当前 EGL 源（见 `A2GlBridgeEglSource`）。★只经 `a2_gl_bridge_egl_source()` 读，不在别处判★。
static A2GlBridgeEglSource gEglSource = A2GlBridgeEglSourceAngle;

/// ★MG 自带 EGL 的探测结果★（`a2_gl_bridge_use_own_egl()` 是唯一写点，teardown 复位）。
/// 只服务于「两层判据行」（EGL 门面 / 宿主），不参与任何控制流判断（控制流只读 `gEglSource`）。
static int         gMgEglEntriesGot   = 0;    // MG 真身里 dlsym 到的 egl* 入口数（应 = 清单总数）
static int         gMgEglEntriesTotal = 0;    // 清单总数（`kMgEglEntryNames`，13）
static const char *gMgEglFirstMissing = NULL; // MG 缺的第一个入口名（门面回退 ANGLE 时点名用；指向静态字面量）

/// ★MG 引导 `mg_init_gles`★（老 Air 同款；见 `tree510/Natives/ctxbridges/gl_bridge.m:1215/1381/1534`）。
///   · 上游原型 `void mg_init_gles(void)`：内部做 **caps 检测**（glGetString / glGetIntegerv …）
///     ⇒ ★必须在真实上下文生效之后调用★（老 Air 是在 `gl_make_current` 里、`eglMakeCurrent`
///     成功之后调，同文件 :1203-1206 的注释就是这个约束）；
///   · 真机 lastlog-108（1.20.1 + MG，包 96e8e14）：本桥附着 rc=0、帧回调在跑，游戏日志却停在
///     `Backend library: LWJGL version 3.4.1-snapshot` 之后 ⇒ LWJGL 的 `GL.createCapabilities`
///     卡死 —— 我们从未调它 ⇒ MG 内部那套状态（当门面用的函数表 / caps）一直是空的；
///   · 符号在 MG 加载后 dlsym（`a2_gl_bridge_load_mg_init_symbol`，唯一产地），
///     调用在「上下文成为 current」的两处（attach ⑥ / `a2_gl_bridge_make_current` 成功之后）。
typedef void (*A2PFN_mg_init_gles)(void);
static A2PFN_mg_init_gles gMgInitGles     = NULL;   // MG 本体里的 `mg_init_gles`
static int                gMgInitGlesDone = 0;      // 0 = 未调过；1 = 已调过（★幂等：整个进程只引导一次★）

/// ★[A2-MG-EGL] MobileGlues 前端 EGL 生命周期接管状态★（老 Air Task 36；唯一写点是
/// `a2_gl_bridge_mg_egl_bootstrap()` 与 `a2_gl_bridge_teardown()`）。
///   · `gMgLifecycleActive`：1 = 六个生命周期入口（bindAPI/createContext/destroyContext/
///     makeCurrent/swapBuffers/swapInterval）已从 `libmobileglues.dylib` 的前端解析；
///     0 = 全部保持原来源（= 本单之前的行为，任何失败都落回这里）。
///   · `gMgLifecycleTried`：引导只尝试一次（每轮 attach 一次；teardown 复位）。
///   · `gEglSwapInterval`：生命周期之一（本层原先没有这个入口，故单独一枚；调用点见 attach ⑥c1）。
static int gMgLifecycleActive = 0;
static int gMgLifecycleTried  = 0;
static A2PFN_eglSwapInterval gEglSwapInterval = NULL;

static void *gEglHandle  = NULL;
static void *gGlesHandle = NULL;
static void *gRendererHandle = NULL;   // 后端本体（compat 底 = libgl4es_114.dylib）

/// ★[A2-FBO] 取「前端渲染器本体」导出的 GL 入口★
/// 为什么不能 dlsym(RTLD_DEFAULT)：MG 的 GL 对象名（texture/FBO）只有 MG 自己认；
/// flat namespace 可能先命中 ANGLE，用 ANGLE 调 MG 的 ID ⇒ 采不到主 FBO。
/// 调用点唯一：a2_gl2_jni_probe.m 的 A2FboBlit（1.16.5 专用上屏）。
void *a2_gl_bridge_frontend_symbol(const char *name) {
    if (gRendererHandle == NULL || name == NULL || name[0] == '\0') return NULL;
    return dlsym(gRendererHandle, name);
}

// 定义在下方「桥状态」段；这里先声明，供 a2_gl_bridge_gles_symbol / drawable 查询使用。
static A2PFN_eglGetProcAddress gEglGetProcAddress;
static int gWidthPixels;
static int gHeightPixels;

/// ★取「当前 EGL 上下文的真实 GLES 实现」导出的入口★
/// 为什么不能 `dlsym(RTLD_DEFAULT)`：KW 后端下 ANGLE/GLESv2 以 RTLD_LOCAL 加载，
/// flat namespace 可能命中系统 OpenGLES（无当前上下文）⇒ glCreateShader 返回 0、
/// 整层静默失效（lastlog-69：600 次绘制 599 次「后端未就绪」）。
/// 顺序与 `a2_gl_bridge_gles_getprocaddress` 的 KW 分支一致：
///   ① ANGLE 自己的 eglGetProcAddress（对 RTLD_LOCAL 也有效）
///   ② 兼容底句柄 dlsym
///   ③ 后端本体 dlsym（宿主假 EGL / 非 ANGLE 链路）
/// 不做 KW 白名单/空桩 —— 调用方是 GL2 语义层，要的是真 ES3 入口。
void *a2_gl_bridge_gles_symbol(const char *name) {
    if (name == NULL || name[0] == '\0') return NULL;
    void *sym = NULL;
    if (gEglGetProcAddress != NULL) sym = gEglGetProcAddress(name);
    if (sym == NULL && gGlesHandle != NULL) sym = dlsym(gGlesHandle, name);
    if (sym == NULL && gRendererHandle != NULL) sym = dlsym(gRendererHandle, name);
    return sym;
}

/// 当前 drawable 的像素尺寸（见头文件：1.12 的 viewport 是窗口点尺寸，需乘回 scale）。
void a2_gl_bridge_get_drawable_size(int *widthPixels, int *heightPixels) {
    if (widthPixels != NULL) *widthPixels = gWidthPixels;
    if (heightPixels != NULL) *heightPixels = gHeightPixels;
}



static A2EGLDisplay gDpy = A2_EGL_NO_DISPLAY;
static A2EGLConfig  gCfg = NULL;
static A2EGLContext gCtx = A2_EGL_NO_CONTEXT;
static A2EGLSurface gSurf = A2_EGL_NO_SURFACE;
/// ★当前表面绑定的那层 CAMetalLayer★（★唯一写点★：attach ⑥1 与改绑成功处）。
/// 只给逐帧探针／drawable 兜底用 —— swap 时没有别的途径知道「实现真正在往哪层画」。
static void *gSurfaceLayer = NULL;

static A2PFN_eglGetDisplay        gEglGetDisplay = NULL;
static A2PFN_eglInitialize        gEglInitialize = NULL;
static A2PFN_eglBindAPI           gEglBindAPI = NULL;
static A2PFN_eglChooseConfig      gEglChooseConfig = NULL;
static A2PFN_eglCreateContext     gEglCreateContext = NULL;
static A2PFN_eglCreateWindowSurface gEglCreateWindowSurface = NULL;
static A2PFN_eglMakeCurrent       gEglMakeCurrent = NULL;
static A2PFN_eglSwapBuffers       gEglSwapBuffers = NULL;
/// ★[A2-SFPEW] 宿主 EGL 分发★：SFPEW 的 dylib 延迟到建 VM 之后才加载（避免 rc=-12），
///   所以不能在 attach 时把 gEglMakeCurrent/gEglSwapBuffers 直接钉成 SFPEW 的入口
///   （attach 的预览帧还要用原后端）。这里保存原后端入口；SFPEW handle 出现后自动切换。
static A2PFN_eglMakeCurrent       gEglMakeCurrentBackend = NULL;
static A2PFN_eglSwapBuffers       gEglSwapBuffersBackend = NULL;

static A2EGLBoolean a2_gl_bridge_sfpew_make_current_dispatch(A2EGLDisplay dpy, A2EGLSurface draw,
                                                              A2EGLSurface read, A2EGLContext ctx) {
    if (a2_sfpew_host_handle() != NULL) {
        return (A2EGLBoolean)a2_sfpew_host_egl_make_current(dpy, draw, read, ctx);
    }
    return (gEglMakeCurrentBackend != NULL) ? gEglMakeCurrentBackend(dpy, draw, read, ctx) : 0;
}

static A2EGLBoolean a2_gl_bridge_sfpew_swap_buffers_dispatch(A2EGLDisplay dpy, A2EGLSurface surf) {
    if (a2_sfpew_host_handle() != NULL) {
        return (A2EGLBoolean)a2_sfpew_host_egl_swap_buffers(dpy, surf);
    }
    return (gEglSwapBuffersBackend != NULL) ? gEglSwapBuffersBackend(dpy, surf) : 0;
}
/// ★MG 自己的 eglSwapBuffers★（翻译层的队列在这里刷；只调 ANGLE 的 swap 时 MG 缓冲不会出队）
static A2PFN_eglSwapBuffers       gMgEglSwapBuffers = NULL;
static A2PFN_eglGetError          gEglGetError = NULL;
static A2PFN_eglGetProcAddress    gEglGetProcAddress = NULL;
static A2PFN_eglDestroySurface    gEglDestroySurface = NULL;
static A2PFN_eglDestroyContext    gEglDestroyContext = NULL;
static A2PFN_eglTerminate         gEglTerminate = NULL;
static A2PFN_eglQuerySurface      gEglQuerySurface = NULL;
static A2PFN_eglGetConfigAttrib   gEglGetConfigAttrib = NULL;   // 只用于把「选定配置的位深」打进判据行

static A2PFN_glClear      gGLClear = NULL;
static A2PFN_glClearColor gGLClearColor = NULL;
static A2PFN_glGetError   gGLGetError = NULL;

static A2PFN_glViewport    gGLViewport = NULL;
static A2PFN_glScissor     gGLScissor = NULL;
static A2PFN_glEnable      gGLEnable = NULL;
static A2PFN_glDisable     gGLDisable = NULL;
static A2PFN_glGetIntegerv gGLGetIntegerv = NULL;

static int   gAttached = 0;
static int   gFrameCount = 0;
static int   gWidthPixels = 0;
static int   gHeightPixels = 0;
static int   gWidthPoints = 0;    // 宿主窗口点尺寸（老 Air Task55 的对照量）
static int   gHeightPoints = 0;
static int   gSurfaceWidthPixels  = 0;   // eglQuerySurface 回报的实际 drawable 宽（0 = 实现未回报）
static int   gSurfaceHeightPixels = 0;   // 同上（高）
static A2GlFrameCallback gFrameCb = NULL;
static void *gFrameUser = NULL;

/// 已经显式 `initialize_gl4es()` 过的镜像（gl4es 内部只认第一次初始化 ⇒ 重入 attach 时不重复调）。
static void *gKryptonInitedHandle = NULL;

// ---- ★首次 make_current 的表面改绑状态★（见 a2_gl_bridge_ensure_game_view_surface）----
/// 0 = 还没做过（每次 make_current 都会尝试）；1 = 已完成（含「本来就绑在同一图层」）；
/// 2 = 已放弃（改绑失败 ⇒ 只打警告，后续 make_current 不再动）。
static int   gRebindState = 0;
/// 「宿主视图还没就绪」这条提示只打一次（视图在主队列异步建出，make_current 会反复进来）。
static int   gRebindWaitLogged = 0;
/// 当前 EGL 表面绑着的**可渲染句柄**（图层）—— 改绑前用它判「是不是已经绑在 GLFW 宿主视图上」。
static void *gBoundRenderable = NULL;

// ============================================================================
//  内部：清理 / 归一化句柄 / 取符号 / 帧动作
// ============================================================================

/// 释放本层持有的 EGL/GL 资源与 dylib 句柄（幂等）。
/// 调用点：attach 的「已附着」重入路径 + 各失败路径（不留半成品）。
static void a2_gl_bridge_teardown(void) {
    if (gEglMakeCurrent != NULL && gDpy != A2_EGL_NO_DISPLAY) {
        gEglMakeCurrent(gDpy, A2_EGL_NO_SURFACE, A2_EGL_NO_SURFACE, A2_EGL_NO_CONTEXT);
    }
    if (gEglDestroySurface != NULL && gDpy != A2_EGL_NO_DISPLAY && gSurf != A2_EGL_NO_SURFACE) {
        gEglDestroySurface(gDpy, gSurf);
    }
    if (gEglDestroyContext != NULL && gDpy != A2_EGL_NO_DISPLAY && gCtx != A2_EGL_NO_CONTEXT) {
        gEglDestroyContext(gDpy, gCtx);
    }
    if (gEglTerminate != NULL && gDpy != A2_EGL_NO_DISPLAY) {
        gEglTerminate(gDpy);
    }
    // ★句柄各自独立★（MG 门面下也不再有别名）：gEglHandle/gGlesHandle = ANGLE 的两份，
    //   gRendererHandle = 后端本体。仍保留「与本体同一镜像就不重复 dlclose」的比较 ——
    //   那是对同一镜像 dlopen 两次时引用计数的保险（别多减一次）。
    // ★2026-11-01 真机崩溃证据★ 不再 dlclose 后端/ANGLE 镜像。
    //   崩溃：进程连续运行 10.5 小时，在账号页渲染 SF Symbol 时
    //   EXC_BAD_ACCESS at 0x0 in CoreImage CI::GLContext，且崩溃时进程内已无任何 GL/EGL 镜像。
    //   机理：ANGLE 的 libEGL/libGLESv2 以 RTLD_GLOBAL 进 flat namespace，退出时 dlclose
    //   会把符号从全局命名空间撤走；此前已绑定过它们的代码再走 GL 路径就跳进已卸载地址。
    //   处理：镜像只增不卸（保留在静态里复用），只清空本轮状态。
    if (gRendererHandle != NULL) {
        gKryptonInitedHandle = NULL;   // 本轮结束 ⇒ 下次 attach 重新初始化，镜像保持加载
    }
    gHostEgl = 0;
    gSfpewTier = 0;                          // ★[A2-SFPEW] 本轮结束 ⇒ 下次 attach 必须重新判（不继承上一轮的档位/兼容层）★
    gSfpewStandalone = 0;                    // 同上：独立档位标记随本轮一起清（兼容层不动建面/换页，见其声明处）
    gEglSource = A2GlBridgeEglSourceAngle;   // ★EGL 源随句柄一起释放★：下次 attach 必须重新判（不留上一轮的结论）
    gMgEglEntriesGot = 0;                    // ★探测结果同理★：不留上一轮的数字（否则判据行会报别的后端/上一轮的入口数）
    gMgEglEntriesTotal = 0;
    gMgEglFirstMissing = NULL;
    // ★MG 引导状态随镜像一起复位★：teardown 已 dlclose MG 本体 ⇒ 下次 attach 是新镜像，必须重新
    //   dlsym 并重新引导（与 `gKryptonInitedHandle` 同一口径：不留上一轮的「已初始化」结论）。
    gMgInitGles = NULL;
    gMgInitGlesDone = 0;
    // ★[A2-MG-EGL] 生命周期接管状态随本轮一起清★：下一轮 attach 必须重新引导、重新判来源
    //   （否则新镜像会沿用上一轮的「已切前端」结论，指针却已被下面清空 ⇒ 空指针）。
    gMgLifecycleActive = 0;
    gMgLifecycleTried  = 0;

    gDpy = A2_EGL_NO_DISPLAY; gCfg = NULL;
    gCtx = A2_EGL_NO_CONTEXT; gSurf = A2_EGL_NO_SURFACE;
    gEglGetDisplay = NULL; gEglInitialize = NULL; gEglBindAPI = NULL;
    gEglChooseConfig = NULL; gEglCreateContext = NULL; gEglCreateWindowSurface = NULL;
    gEglMakeCurrent = NULL; gEglSwapBuffers = NULL; gEglGetError = NULL;
    gEglMakeCurrentBackend = NULL; gEglSwapBuffersBackend = NULL;   // ★[A2-SFPEW] 分发器状态随本轮清空
    gEglGetProcAddress = NULL; gEglDestroySurface = NULL; gEglDestroyContext = NULL;
    gEglTerminate = NULL; gEglQuerySurface = NULL;
    gEglGetConfigAttrib = NULL;
    gEglSwapInterval = NULL;   // ★[A2-MG-EGL] 生命周期入口随表一起清（见上「生命周期接管状态」）
    gGLClear = NULL; gGLClearColor = NULL; gGLGetError = NULL;
    gGLViewport = NULL; gGLScissor = NULL; gGLEnable = NULL; gGLDisable = NULL; gGLGetIntegerv = NULL;
    gAttached = 0; gFrameCount = 0;
    gFrameCb = NULL; gFrameUser = NULL;
    gWidthPixels = 0; gHeightPixels = 0;
    gWidthPoints = 0; gHeightPoints = 0;
    gSurfaceWidthPixels = 0; gSurfaceHeightPixels = 0;
    gBoundRenderable = NULL;          // 表面已销毁 ⇒ 不再有「绑着的图层」
    gSurfaceLayer = NULL;             // 同理：呈现目标随表面一起失效
    gRebindState = 0;                 // 下次 attach 后允许再改绑一次
    gRebindWaitLogged = 0;
}

/// 把宿主的「承载视图」归一化成 EGL 期望的可渲染句柄（layer）。
/// 为什么经 ObjC 运行时而不是 import UIKit/QuartzCore：本层要保持中立
/// （不认识 UIKit，也不认识任何图形后端）；`layer` 是通用 Core Animation 概念。
static void *a2_gl_bridge_renderable_handle(void *nativeView) {
    if (nativeView == NULL) return NULL;
    id obj = (__bridge id)nativeView;
    SEL layerSel = NSSelectorFromString(@"layer");
    if (obj != nil && [obj respondsToSelector:layerSel]) {
        id (*sendLayer)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
        id layer = sendLayer(obj, layerSel);
        if (layer != nil) return (__bridge void *)layer;
    }
    return nativeView;   // 本来就是 layer（或别的可渲染对象）⇒ 原样使用
}

/// CGSize 的内存布局（宽/高两个 CGFloat；arm64 上 CGFloat = double）。
/// ★为什么自己声明★：本层不 import UIKit/QuartzCore（见文件头），而 `setDrawableSize:`
/// 收的正是 CGSize —— 用同布局的结构体经 objc_msgSend 传过去，不引入框架头。
typedef struct { double width; double height; } A2GlBridgeLayerSize;

/// 宿主窗口层级（`windowLevel`）——★只用于判据行★：取不到回报 -1，不猜、不补默认值。
static double a2_gl_bridge_window_level(void *nativeWindow) {
    if (nativeWindow == NULL) return -1.0;
    id win = (__bridge id)nativeWindow;
    SEL levelSel = NSSelectorFromString(@"windowLevel");
    if (win != nil && [win respondsToSelector:levelSel]) {
        double (*getLevel)(id, SEL) = (double (*)(id, SEL))objc_msgSend;
        return getLevel(win, levelSel);
    }
    return -1.0;
}

/// ★把 drawable 的尺寸口径统一到「像素」★ —— 初始化宿主图层的 contentsScale / drawableSize。
/// 调用点：`a2_gl_bridge_attach` 的 ⑥0b（在两条建面路径之前，只此一处）。
///
/// ★为什么必须有★ 真机（1.20.1 + MobileGlues）：本层请求 2622x1206 像素（点 874x402 × scale 3.0），
///   实现只回报 874x402 —— 正好是点尺寸。原因在宿主图层：实现按 `bounds × contentsScale`
///   决定 drawable，而 UIWindow 根视图的 contentsScale 仍是 1.0 ⇒ 请求与实得差 3 倍。
///   这里把 contentsScale（= 像素/点，含渲染倍率）与 drawableSize（= 像素）都设进去，
///   让「请求值 / 图层口径 / 实现回报」三者同源。
///
/// 返回 1 = 图层接受了像素口径（两个入口至少设进去一个）；0 = 宿主只能给点尺寸。
static int a2_gl_bridge_align_drawable(void *renderable, int wPx, int hPx,
                                       int wPoints, float contentScale) {
    if (renderable == NULL || wPx <= 0 || hPx <= 0) return 0;
    id layer = (__bridge id)renderable;

    // 目标倍率 = 像素 / 点（= 屏幕 scale × 渲染倍率）；点宽缺失时退回宿主给的 contentScale。
    double targetScale = (wPoints > 0) ? ((double)wPx / (double)wPoints) : (double)contentScale;
    if (targetScale <= 0.0) targetScale = 1.0;

    BOOL scaleApplied = NO;
    SEL setScaleSel = NSSelectorFromString(@"setContentsScale:");
    if ([layer respondsToSelector:setScaleSel]) {
        void (*sendScale)(id, SEL, double) = (void (*)(id, SEL, double))objc_msgSend;
        sendScale(layer, setScaleSel, targetScale);
        scaleApplied = YES;
    }

    BOOL drawableApplied = NO;
    SEL setDrawableSel = NSSelectorFromString(@"setDrawableSize:");
    if ([layer respondsToSelector:setDrawableSel]) {           // CAEAGLLayer 才有；普通 CALayer 没有
        void (*sendDrawable)(id, SEL, A2GlBridgeLayerSize) =
            (void (*)(id, SEL, A2GlBridgeLayerSize))objc_msgSend;
        A2GlBridgeLayerSize want = { (double)wPx, (double)hPx };
        sendDrawable(layer, setDrawableSel, want);
        drawableApplied = YES;
    }

    // ★读回实际值★（不假装设成功）：判据行同时给出「设了什么」与「图层现在是什么」。
    double backScale = -1.0;
    SEL scaleSel = NSSelectorFromString(@"contentsScale");
    if ([layer respondsToSelector:scaleSel]) {
        double (*getScale)(id, SEL) = (double (*)(id, SEL))objc_msgSend;
        backScale = getScale(layer, scaleSel);
    }
    A2GlBridgeLayerSize backDrawable = { -1.0, -1.0 };
    SEL drawableSel = NSSelectorFromString(@"drawableSize");
    if ([layer respondsToSelector:drawableSel]) {
        A2GlBridgeLayerSize (*getDrawable)(id, SEL) =
            (A2GlBridgeLayerSize (*)(id, SEL))objc_msgSend;
        backDrawable = getDrawable(layer, drawableSel);
    }

    // ★格式约定★：a2_log_f 走 vsnprintf ⇒ 只认 %s，类名必须 .UTF8String（%@ 是 A2Log 的格式）。
    a2_log_f(@"%s drawable 口径：请求=%dx%d 像素（点宽=%d；目标倍率=%.2f）；图层=%s "
             @"setContentsScale=%s（读回 %.2f）；setDrawableSize=%s（读回 %.0fx%.0f）",
             A2GlBridgeJudgementTag, wPx, hPx, wPoints, targetScale,
             NSStringFromClass([layer class]).UTF8String,
             scaleApplied ? "已设" : "无此入口", backScale,
             drawableApplied ? "已设" : "无此入口", backDrawable.width, backDrawable.height);

    return (scaleApplied || drawableApplied) ? 1 : 0;
}

/// 从 EGL 库取一个**必需**符号；缺则记名并返回 NULL。
static void *a2_gl_bridge_egl_symbol(void *handle, const char *name, int *missing) {
    void *sym = dlsym(handle, name);
    if (sym == NULL && missing != NULL) {
        a2_log_f(@"%s ★阻断★：EGL 兼容底缺符号 %s（dlopen 成功但取不到 ⇒ 该库不是可用实现）",
                 A2GlBridgeJudgementTag, name);
        *missing = 1;
    }
    return sym;
}

// ---- ★EGL 源：MG 自带 / ANGLE 兼容底★（见 `A2GlBridgeEglSource`）----

/// ★EGL 源唯一判据★ —— 所有取 `egl*` 函数指针的地方都先问它，**不另写第二套判断**。
static A2GlBridgeEglSource a2_gl_bridge_egl_source(void) {
    return gEglSource;
}

/// ★EGL 入口句柄的唯一产地★：按 `a2_gl_bridge_egl_source()` 决定从哪个镜像解析 `egl*`。
///   · MG 源 ⇒ 渲染器自己的句柄（MG 导出的 `egl*`，与它内部那套 GL 状态同源）；
///   · 其余   ⇒ `gEglHandle`（ANGLE 兼容底，或宿主 EGL 后端的主镜像假 EGL）。
static void *a2_gl_bridge_egl_entry_handle(void) {
    return (a2_gl_bridge_egl_source() == A2GlBridgeEglSourceMG) ? gRendererHandle : gEglHandle;
}

/// ★EGL 入口表的完整性判据★（返回**第一个**空入口名；全有 ⇒ NULL）—— 唯一产地。
/// 为什么必须单列：入口表只有两态（⑤ 一次填齐 / teardown 一次清空），半张表 = 上一轮中途失败；
/// 此时任何 `egl*` 解引用都可能崩在空指针上（真机 iOS 16.7：键鼠窗触发相位改绑后再跑 attach
/// ⇒ SIGSEGV in `a2_gl_bridge_attach`）。★判据只此一处★，两处调用点都不另写比较：
///   ① attach 开头（重入 teardown 之前 —— 缺入口就**不 teardown**，旧表面保持可用）；
///   ② attach ⑤ 的必需符号装配处（`missing` 成立时用它点名「缺谁、因此中止」）。
static const char *a2_gl_bridge_egl_entry_missing(void) {
    if (gEglGetDisplay          == NULL) return "eglGetDisplay";
    if (gEglInitialize          == NULL) return "eglInitialize";
    if (gEglChooseConfig        == NULL) return "eglChooseConfig";
    if (gEglCreateContext       == NULL) return "eglCreateContext";
    if (gEglMakeCurrent         == NULL) return "eglMakeCurrent";
    if (gEglCreateWindowSurface == NULL) return "eglCreateWindowSurface";
    if (gEglSwapBuffers         == NULL) return "eglSwapBuffers";
    return NULL;
}

/// ★GL 入口的唯一取法★（调用点：attach ⑦ / ⑦b 的 8 个帧动作入口）。
///   顺序：① 门面的 `eglGetProcAddress`（句柄同 `a2_gl_bridge_egl_entry_handle()`）；
///        ② 同一个门面句柄上 `dlsym`；③ 最后才退到宿主 GLESv2（ANGLE / 系统 OpenGLES）。
/// ★为什么必须先从门面取★：MG 当门面时，`gl*` 必须来自 MG（与它内部那套 GL 状态同源）；
///   直接拿宿主 ANGLE 的 `gl*` 会让「MC 的调用」与「MG 的状态」分离 —— 真机 SYMBOL THEFT
///   （`the application is calling someone else`）与随后 SIGBUS 就是这件事。
/// ★不另写判定★：门面是谁完全由 `a2_gl_bridge_egl_entry_handle()` 决定，这里不判后端名。
/// ★[A2-SFPEW] 全量 EGL 表：所有入口都从 SFPEW 的 `eglGetProcAddress` 解析★。
///   老 Air `AMETHYST_SFPEW_EGL_ROUTE=1` 的模型：lifecycle（create/destroy/
///   makeCurrent/swap）拿到的是 SFPEW 包装版；display/initialize/config/window
///   surface 等 SFPEW 不导出的名字，由 SFPEW 的 lookup 转发给 SFPEW_EGL（MG）。
///   这样 context 从创建到换页都在同一条 SFPEW→MG 链上，不会出现「infra 在 MG、
///   lifecycle 在 SFPEW」的劈裂。
static int a2_gl_bridge_apply_sfpew_egl_table(void) {
    int missing = 0;
    // hybrid 的 infra 入口仍从宿主 EGL 句柄解析（display/config/surface）。
    void *eglEntryHandle = a2_gl_bridge_egl_entry_handle();
#define A2_SFPEW_EGL_REQ(field, name)                                                  \
    do {                                                                               \
        void *p = a2_sfpew_host_getprocaddress(name);                                  \
        field = (__typeof__(field))p;                                                   \
        if (p == NULL) {                                                                \
            missing++;                                                                  \
            a2_log_criterion(@"[A2-SFPEW] 全量路由缺 egl 入口：%s", name);               \
        }                                                                               \
    } while (0)
#define A2_SFPEW_EGL_OPT(field, name)                                                  \
    do {                                                                               \
        void *p = a2_sfpew_host_getprocaddress(name);                                  \
        field = (__typeof__(field))p;                                                   \
    } while (0)
    // ★2026-12-12 lastlog-215★ SFPEW 的 eglGetDisplay 在 iOS+MG 上会返 NO_DISPLAY
    //   （SFPEW_EGL=libmobileglues，MG 的 EGL 是透传门面，不能独立建 display）。
    //   ⇒ 改成 hybrid：infra（display/initialize/config/window surface/query/error）
    //     仍从宿主 EGL（ANGLE/MG 门面）解析；只有 lifecycle（create/destroy context、
    //     makeCurrent、swap）从 SFPEW 取，保证它的 registry/pending batch 仍被驱动。
    //   这样 display 不是 SFPEW 的职责，但 context 创建/换页仍经 SFPEW→SFPEW_EGL(MG)。
    gEglGetDisplay          = (A2PFN_eglGetDisplay)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglGetDisplay", &missing);
    gEglInitialize          = (A2PFN_eglInitialize)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglInitialize", &missing);
    gEglChooseConfig        = (A2PFN_eglChooseConfig)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglChooseConfig", &missing);
    gEglCreateWindowSurface = (A2PFN_eglCreateWindowSurface)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglCreateWindowSurface", &missing);
    gEglGetError            = (A2PFN_eglGetError)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglGetError", &missing);
    gEglGetConfigAttrib     = (A2PFN_eglGetConfigAttrib)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglGetConfigAttrib", NULL);
    gEglBindAPI             = (A2PFN_eglBindAPI)dlsym(eglEntryHandle, "eglBindAPI");
    gEglGetProcAddress      = (A2PFN_eglGetProcAddress)dlsym(eglEntryHandle, "eglGetProcAddress");
    gEglDestroySurface      = (A2PFN_eglDestroySurface)dlsym(eglEntryHandle, "eglDestroySurface");
    gEglTerminate           = (A2PFN_eglTerminate)dlsym(eglEntryHandle, "eglTerminate");
    gEglQuerySurface        = (A2PFN_eglQuerySurface)dlsym(eglEntryHandle, "eglQuerySurface");
    gEglSwapInterval        = (A2PFN_eglSwapInterval)dlsym(eglEntryHandle, "eglSwapInterval");
    // ★2026-12-12 lastlog-217★ SFPEW 的 eglMakeCurrent 在 MG 后端上返回 false
    //   （eglError=0x3000=EGL_SUCCESS，包装层自己放弃）。⇒ makeCurrent 也留给 MG 前端，
    //   SFPEW 只接 swapBuffers：pending batch 在 present 前仍有机会 drain。
    //   display/config/surface/context/makeCurrent 全部保持 MG/ANGLE 宿主的原生口径。
    //   ★不要在这里覆盖 gEglCreateContext/gEglDestroyContext/gEglMakeCurrent★。
    A2_SFPEW_EGL_REQ(gEglSwapBuffers,         "eglSwapBuffers");
#undef A2_SFPEW_EGL_REQ
#undef A2_SFPEW_EGL_OPT
    if (gMgEglSwapBuffers == NULL && gRendererHandle != NULL) {
        gMgEglSwapBuffers = (A2PFN_eglSwapBuffers)dlsym(gRendererHandle, "eglSwapBuffers");
    }
    return missing;
}

static void *a2_gl_bridge_gl_symbol(const char *name) {
    if (name == NULL) return NULL;
    // ★[A2-SFPEW] 契约③★：本档位下 GL 入口一律先问 SFPEW 的 `eglGetProcAddress`
    //   （否则我们的 glClear/glViewport 会落到宿主实现，与 SFPEW 的固定管线状态两套口径）。
    //   SFPEW 未命中 ⇒ 继续走原来的「门面 → 宿主」顺序，不改变其它后端的行为。
    if (gSfpewTier) {
        void *sfpew = a2_sfpew_host_getprocaddress(name);
        if (sfpew != NULL) return sfpew;
    }
    void *facade = a2_gl_bridge_egl_entry_handle();
    void *sym = (gEglGetProcAddress != NULL) ? gEglGetProcAddress(name) : NULL;
    if (sym == NULL && facade != NULL) sym = dlsym(facade, name);
    if (sym == NULL && gGlesHandle != NULL && gGlesHandle != facade) sym = dlsym(gGlesHandle, name);
    return sym;
}

/// ★MG 自带 EGL 的入口清单★（13 个；缺任何一个都不认「MG 自带」）。
/// 为什么要求整表而不是只要建面那 7 个：半套 EGL（能建上下文、不能换页/销毁/取 proc）
/// 会把崩点从「建不出面（有清晰日志）」挪到「跑起来之后（真机 SIGBUS）」，比直接回退更难定位。
static const char *const kMgEglEntryNames[] = {
    "eglGetDisplay", "eglInitialize", "eglChooseConfig", "eglGetConfigAttrib",
    "eglCreateContext", "eglCreateWindowSurface", "eglMakeCurrent", "eglSwapBuffers",
    "eglDestroySurface", "eglDestroyContext", "eglTerminate", "eglGetError",
    "eglGetProcAddress",
    NULL
};

/// ★MG 自带 EGL 探测★（`gEglSource` 的唯一判定写点；返回值 = 是否采用 MG 自带 EGL 当**门面**）。
///
/// ★两层栈的口径★：MG 导出的整套 `egl*` 只是**门面**（façade），它自己不建宿主 ——
///   真机 lastlog-104：只把 MG 当 EGL 源、并把 ANGLE 跳过之后，MG 自己报
///   `EGL entry point eglGetDisplay is not available in the backend library`，随后 SIGSEGV 循环。
///   ⇒ 本层同时加载 ANGLE（`libEGL`/`libGLESv2`，RTLD_GLOBAL）当**宿主**，MG 的门面才有落地实现；
///   而我们自己的 `egl*` 调用仍优先走门面（本函数的结论），见 `a2_gl_bridge_egl_entry_handle()`。
///   ⇒ 本函数只回答「门面是谁」，宿主恒为 ANGLE（`gHostEgl` 那条宿主假 EGL 分支除外）。
///
/// 依据①（做法对齐）：老 Air `Natives/ctxbridges/egl_bridge.m:260-285` 的 `dlsym_EGL()` 就是先到
///   **渲染器自己的句柄**里 dlsym 整套 `egl*`，取不到才回退兼容底。
/// 依据②（真机症状同向）：MG 2.0.16 自己导出 eglGetDisplay/eglInitialize/eglCreateContext/
///   eglMakeCurrent/eglGetProcAddress，而本桥用 ANGLE 的 libEGL 建上下文、只把 MG 当 GL 库
///   ⇒ 两套运行时不同源：MG 崩在 `[libmobileglues.dylib+0x3e4e4] glGetError`（SIGBUS），
///   它自己还报 `SYMBOL THEFT …`（flat namespace 里的 gl* 归 ANGLE 不归它）。
static int a2_gl_bridge_use_own_egl(void) {
    // ★宿主 EGL 后端（libeagl.dylib）**不得**采用 MG 自带 EGL★：那一条链的 EGL 层就是本二进制里的
    //   假 EGL（CAEAGLLayer 上屏的唯一实现）。若让 `egl*` 归 MG，`eglCreateWindowSurface` 就不再
    //   走本层的假 EGL ⇒ 上屏链断（画面出不来，且日志只看到 MG 自己的 EGL）。
    //   ⇒ 这条判据优先级最高，与 gHostEgl 绑定（attach ①b 置位）。
    if (gRendererHandle == NULL) return 0;
    int got = 0, total = 0;
    const char *firstMissing = NULL;
    for (int i = 0; kMgEglEntryNames[i] != NULL; i++) {
        total++;
        if (dlsym(gRendererHandle, kMgEglEntryNames[i]) != NULL) got++;
        else if (firstMissing == NULL) firstMissing = kMgEglEntryNames[i];
    }
    // ★探测结果存档★（只给两层判据行用；控制流仍然只读 `gEglSource`）
    gMgEglEntriesGot   = got;
    gMgEglEntriesTotal = total;
    gMgEglFirstMissing = firstMissing;
    if (firstMissing != NULL) {
        gEglSource = A2GlBridgeEglSourceAngle;
        a2_log_criterion(@"[A2-GLBRIDGE] MG 自带 EGL 不全：缺入口 %s（%d/%d）⇒ 门面回退 ANGLE",
                         firstMissing, got, total);
        return 0;
    }
    gEglSource = A2GlBridgeEglSourceMG;
    a2_log_criterion(@"[A2-GLBRIDGE] MG 自带 EGL 齐备：%d/%d 入口 ⇒ 采用 MG 当门面（宿主 ANGLE 由 ④ 加载，两层都在）",
                     got, total);
    return 1;
}

/// ★两层判据行（EGL 门面 / 宿主）★ —— 真机 grep 这一行即可判读「egl* 是谁的、宿主是谁」。
/// 调用点：`a2_gl_bridge_attach` 的 ④ 之后**一次**（此时门面句柄与 ANGLE 宿主句柄都已落地，
/// 也只有这时才能同时报出「门面入口数」与「宿主已 RTLD_GLOBAL」）。
/// ★只报事实★：门面=MG 时点明入口数与自己那份句柄；门面=ANGLE 时点名 MG 缺的那一个入口。
static void a2_gl_bridge_log_egl_layers(void) {
    if (a2_gl_bridge_egl_source() == A2GlBridgeEglSourceMG) {
        a2_log_criterion(@"[A2-GLBRIDGE] EGL 门面=MG（%d/%d 入口，句柄=%p）；"
                         @"宿主=ANGLE（libEGL/libGLESv2 已 RTLD_GLOBAL）",
                         gMgEglEntriesGot, gMgEglEntriesTotal, gRendererHandle);
    } else if (gMgEglFirstMissing == NULL && gMgEglEntriesGot > 0) {
        // ★MG 入口是齐的、却没被采用★：只可能是 ④a4 的归属核对把它退回去了（见该处日志）。
        a2_log_criterion(@"[A2-GLBRIDGE] EGL 门面=ANGLE（MG 自带 EGL %d/%d 齐备，但归属不对 ⇒ 已退回 ANGLE 建面）；"
                         @"宿主=ANGLE 同镜像",
                         gMgEglEntriesGot, gMgEglEntriesTotal);
    } else {
        a2_log_criterion(@"[A2-GLBRIDGE] EGL 门面=ANGLE（MG 缺 %s）；"
                         @"宿主=ANGLE（libEGL/libGLESv2 已 RTLD_GLOBAL）",
                         (gMgEglFirstMissing != NULL) ? gMgEglFirstMissing : "(no entry probed)");
    }
}

/// 加载后端本体（EGL/GL 层的镜像）：RTLD_GLOBAL 让 MC 后续能直接解析到它的 GL 符号。
/// ★两处调用，同一个动作★：① MG 先加载 —— 要问它要 EGL 门面入口（③0，顺序是契约）；
/// ② ④ 里再补一次（其余后端在这里才真正加载；MG 已加载 ⇒ 幂等直接成功）。
/// 已加载则直接成功（不会重复 dlopen）。
static int a2_gl_bridge_open_renderer(const char *rendererPath, int forceGlobal) {
    if (gRendererHandle != NULL) return 1;
    const int flags = forceGlobal ? (RTLD_LAZY | RTLD_GLOBAL) : a2_gl_bridge_rtld_flags();
    gRendererHandle = dlopen(rendererPath, flags);
    a2_log_criterion(@"[A2-GLBRIDGE] 加载模式=%s（A2_GL_RTLD=%s%s）⇒ %s",
                     forceGlobal ? "RTLD_GLOBAL" :
                         (a2_gl_bridge_use_global_rtld() ? "RTLD_GLOBAL" : "RTLD_LOCAL(隔离)"),
                     getenv("A2_GL_RTLD") ?: "(默认)",
                     forceGlobal ? "；gl4es 强制全局（让 LWJGL 的 gl* 命中它）" : "",
                     forceGlobal ? "渲染器镜像进入 flat namespace（gl4es 自己提供 GL）"
                                 : "渲染器镜像不进入 flat namespace");
    // ★2026-11-01 真机证据（lastlog-160）★ MobileGlues 的 glGetError 在它的跳转表
    //   初始化前被调用会直接 SIGSEGV（栈：libmobileglues.dylib glGetError+24 →
    //   JVM_handle_bsd_signal → os::abort）。glGetError 只用于诊断，恒返回 0 不影响画面
    //   正确性 ⇒ 把这个函数的前两条指令改成 `mov w0,#0; ret`。
    //   ★只在后端名含 mobileglues 时安装★，其它渲染器一个字节都不动。

    if (gRendererHandle == NULL) {
        const char *err = dlerror();
        a2_log_f(@"%s ★阻断★：后端本体 dlopen 失败 %s（%s）",
                 A2GlBridgeJudgementTag, rendererPath, err ? err : "(dlerror 无输出)");
        return 0;
    }
    return 1;
}

// ---------------------------------------------------------------------------
//  ★加载顺序（ANGLE → MG → 其它）与符号归属核对★
// ---------------------------------------------------------------------------
//  真机 lastlog-105（1.20.1 + MG + java-21，包 0ff9416）：
//    `[A2-GLBRIDGE] 符号归属核对：glTexImage2D 后端导出=0x12bcd9a84 / flat=0x26a9eacf4 ⇒ ★被别的库抢走★`
//    `EGL entry point eglGetDisplay is not available in the backend library`   ← MG 自报
//  ⇒ flat 那枚地址落在 **dyld 共享缓存**（系统 OpenGLES），不是 ANGLE。MG 把「抢到 glTexImage2D 的
//    那个镜像」当成 backend library，而系统 GLES 没有 EGL ⇒ MG 初始化失败；本桥随后继续用空指针
//    ⇒ SIGSEGV（`a2_gl_bridge_attach + 2860`）。
//  ⇒ 修法三条：① ANGLE 的 libEGL/libGLESv2 ★必须在 MG 本体之前★ 以 RTLD_GLOBAL 进 flat namespace；
//              ② MG 后端 ★不 dlopen 系统 OpenGLES★（系统 GLES 只留给宿主 EGL / EAGL 后端）；
//              ③ 已解析的 `gl*` 抢不回来（lastlog-11：系统 GLES 在 dyld 共享缓存里，任何 dlopen 顺序
//                 都改不动它）⇒ 用 **dyld 动态 interpose** 把 `gl*` 改指 MG 自己的导出（见 ④a2）。
//  ⇒ 加载完再用 `dladdr()` 逐符号核对归属 —— 不走「指针相等」那套：它只能回答「同不同源」，
//    答不了「归哪个镜像」（lastlog-105 正是这两者分家）。

/// ★符号归属分类★（判据只有一条：`dladdr()` 给出的镜像路径子串 —— 不比地址高低、不看加载先后）。
typedef enum {
    A2GlBridgeSymbolOwnerNone = 0,    ///< flat namespace 里取不到这个符号
    A2GlBridgeSymbolOwnerAngle,       ///< ANGLE：`…/libEGL.framework/libEGL` 或 `…/libGLESv2.framework/libGLESv2`
    A2GlBridgeSymbolOwnerMG,          ///< MobileGlues：`…/libmobileglues.dylib`
    A2GlBridgeSymbolOwnerSystemGles,  ///< 系统 GLES：`…/OpenGLES.framework/OpenGLES`（dyld 共享缓存）
    A2GlBridgeSymbolOwnerOther,       ///< 其它镜像 / `dladdr` 取不到路径（不猜）
} A2GlBridgeSymbolOwner;

/// ★加载顺序：ANGLE 先行★（MG 后端专有；调用点：`a2_gl_bridge_attach` 的 ③0，MG 本体之前**一次**）。
/// 句柄落在 `gEglHandle` / `gGlesHandle`（与 ④ 同一个产地 ⇒ teardown 的释放口径不变，不新增第三对句柄）。
/// 幂等：已加载直接成功（`dlopen` 返回同一句柄，不重复计数）。
/// 返回 1 = 两份都已在 flat namespace（RTLD_GLOBAL）；0 = 缺任意一份（已打阻断行，调用方据此中止）。
static int a2_gl_bridge_load_angle_first(NSString *eglPath, NSString *glesPath) {
    if (eglPath == nil || glesPath == nil) {
        a2_log_f(@"[A2-GLBRIDGE] ★阻断★：MG 后端要求 ANGLE 先行，但 EGL/GLESv2 路径缺失（frameworksPath 未解析）");
        return 0;
    }
    if (gEglHandle == NULL) {
        gEglHandle = dlopen(eglPath.UTF8String, a2_gl_bridge_rtld_flags());
        if (gEglHandle == NULL) {
            const char *err = dlerror();
            a2_log_f(@"[A2-GLBRIDGE] ★阻断★：ANGLE libEGL 先行加载失败 %s（%s）",
                     eglPath.UTF8String, err ? err : "(dlerror 无输出)");
            return 0;
        }
    }
    if (gGlesHandle == NULL) {
        gGlesHandle = dlopen(glesPath.UTF8String, a2_gl_bridge_rtld_flags());
        if (gGlesHandle == NULL) {
            const char *err = dlerror();
            a2_log_f(@"[A2-GLBRIDGE] ★阻断★：ANGLE libGLESv2 先行加载失败 %s（%s）",
                     glesPath.UTF8String, err ? err : "(dlerror 无输出)");
            return 0;
        }
    }
    a2_log_f(@"[A2-GLBRIDGE] 加载顺序=ANGLE→MG→其它：ANGLE 先入 flat namespace（RTLD_GLOBAL）"
             @"libEGL handle=%p；libGLESv2 handle=%p",
             gEglHandle, gGlesHandle);
    return 1;
}

/// ★符号归属取法★（唯一产地：`dlsym(RTLD_DEFAULT)` + `dladdr`）。
/// `addrOut` 回填 flat namespace 里那枚地址（取不到 = NULL）；返回值只按镜像路径分类。
static A2GlBridgeSymbolOwner a2_gl_bridge_symbol_owner(const char *name, void **addrOut) {
    void *addr = (name != NULL) ? dlsym(RTLD_DEFAULT, name) : NULL;
    if (addrOut != NULL) *addrOut = addr;
    if (addr == NULL) return A2GlBridgeSymbolOwnerNone;
    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr(addr, &info) == 0 || info.dli_fname == NULL || info.dli_fname[0] == '\0') {
        return A2GlBridgeSymbolOwnerOther;   // 地址不属于任何镜像路径（汇编桩等）⇒ 归「其它」，不猜
    }
    if (strstr(info.dli_fname, "libEGL.framework") != NULL ||
        strstr(info.dli_fname, "libGLESv2.framework") != NULL) {
        return A2GlBridgeSymbolOwnerAngle;
    }
    if (strstr(info.dli_fname, "libmobileglues") != NULL) return A2GlBridgeSymbolOwnerMG;
    if (strstr(info.dli_fname, "OpenGLES.framework") != NULL) return A2GlBridgeSymbolOwnerSystemGles;
    return A2GlBridgeSymbolOwnerOther;
}

/// 归属标签（★日志锚点 `归属=`★；取值 ANGLE / 系统GLES / MG / 其它 / 无符号）。
static const char *a2_gl_bridge_owner_label(A2GlBridgeSymbolOwner owner) {
    switch (owner) {
        case A2GlBridgeSymbolOwnerAngle:      return "ANGLE";
        case A2GlBridgeSymbolOwnerSystemGles: return "系统GLES";
        case A2GlBridgeSymbolOwnerMG:         return "MG";
        case A2GlBridgeSymbolOwnerOther:      return "其它";
        case A2GlBridgeSymbolOwnerNone:       break;
    }
    return "无符号";
}

/// 该归属是否「可用」（★判据只有一条：不是系统 GLES★）。
///   · MG 后端下 flat 的 `egl*` 归 MG 是常态（MG 自带那套 `egl*` 就是门面）；
///   · `gl*` 归 MG 是 ④a2 interpose 的**目标态**（MG 自己的导出，没有符号被抢的问题）；
///   · 归 ANGLE 同样可用（ANGLE 是宿主，`gl*` 走它也能建面）。
/// ★唯一不可用的是系统 OpenGLES★：它没有 EGL ⇒ MG 会自报
///   `EGL entry point eglGetDisplay is not available in the backend library`（真机 lastlog-105 / 11）。
static int a2_gl_bridge_owner_usable(A2GlBridgeSymbolOwner owner) {
    return (owner == A2GlBridgeSymbolOwnerAngle || owner == A2GlBridgeSymbolOwnerMG);
}

/// 核对**一行**（调用点：`a2_gl_bridge_verify_angle_ownership` 的两行）。格式固定、便于 grep：
///   `[A2-GLBRIDGE] 归属核对 <符号> flat=0x… 归属=ANGLE|系统GLES|其它`
///   `[A2-GLBRIDGE] 归属核对 <符号> flat=0x… 归属=…（MG=0x…）`   ← 传了 MG 自带导出时才带括号
static A2GlBridgeSymbolOwner a2_gl_bridge_log_owner(const char *name, void *mgOwnExport) {
    void *addr = NULL;
    A2GlBridgeSymbolOwner owner = a2_gl_bridge_symbol_owner(name, &addr);
    if (mgOwnExport != NULL) {
        a2_log_f(@"[A2-GLBRIDGE] 归属核对 %s flat=%p 归属=%s（MG=%p）",
                 name, addr, a2_gl_bridge_owner_label(owner), mgOwnExport);
    } else {
        a2_log_f(@"[A2-GLBRIDGE] 归属核对 %s flat=%p 归属=%s",
                 name, addr, a2_gl_bridge_owner_label(owner));
    }
    return owner;
}

/// ★归属纠正（重试一次；调用点：`a2_gl_bridge_verify_angle_ownership` 发现归属不对时）★。
///  ① 「若可控」放掉一份系统 OpenGLES 的句柄：`RTLD_NOLOAD` 只取**已加载**镜像的句柄
///     （不触发新加载），紧随的 `dlclose` 把引用计数配平 —— 共享缓存镜像真卸得掉就卸，
///     卸不掉也无害（不改变本进程已解析的绑定）。
///  ② 再以 **RTLD_GLOBAL** dlopen ANGLE 两份（幂等）：`dlopen` 的 +1 由紧跟的 `dlclose` 配平，
///     镜像本身仍由 `gEglHandle`/`gGlesHandle` 持有 ⇒ 不会真卸载，只是把 GLOBAL 归属再确认一次。
static void a2_gl_bridge_reassert_angle_global(NSString *eglPath, NSString *glesPath) {
    const char *systemGlesPath = "/System/Library/Frameworks/OpenGLES.framework/OpenGLES";
    void *sysHandle = dlopen(systemGlesPath, RTLD_LAZY | RTLD_NOLOAD);
    if (sysHandle != NULL) {
        dlclose(sysHandle);
        a2_log_f(@"[A2-GLBRIDGE] 归属纠正①：系统 OpenGLES 句柄=%p 已释放一份（RTLD_NOLOAD 配对 dlclose）",
                 sysHandle);
    } else {
        a2_log_f(@"[A2-GLBRIDGE] 归属纠正①：系统 OpenGLES 当前未加载（无抢占句柄可放）");
    }
    NSString *anglePaths[2] = { eglPath, glesPath };
    for (int i = 0; i < 2; i++) {
        if (anglePaths[i] == nil) continue;
        void *h = dlopen(anglePaths[i].UTF8String, RTLD_LAZY | RTLD_GLOBAL);
        if (h != NULL) dlclose(h);   // ★配平引用计数★（镜像仍由 gEglHandle/gGlesHandle 持有）
        a2_log_f(@"[A2-GLBRIDGE] 归属纠正②：%s 再次 RTLD_GLOBAL dlopen ⇒ %s",
                 anglePaths[i].UTF8String, (h != NULL) ? "OK（句柄已配平）" : "FAILED");
    }
}

/// ★两行归属核对 + 一次重试★（调用点：`a2_gl_bridge_attach` 的 ④a3，MG 后端**一次**）。
/// 判据：flat namespace 的 `eglGetDisplay` 与 `glTexImage2D` **都不落在系统 GLES** 上
///   （见 `a2_gl_bridge_owner_usable`：ANGLE / MG 都可用）。历史口径「必须归 ANGLE」已废：
///   真机 lastlog-11 里 `eglGetDisplay` 归 MG 是常态（MG 自带 egl* 就是门面），
///   而 `gl*` 归 MG 正是 ④a2 interpose 想要的结果 —— 用「必须 ANGLE」会把刚抢回来的状态再否掉。
/// 归属不可用 ⇒ 重试一次（`a2_gl_bridge_reassert_angle_global`）；仍不可用 ⇒ 打 `★归属仍不对★`。
///
/// @return 1 = 归属可用（MG 门面可以拿来建面）；0 = 仍不可用（调用方据此**退回 ANGLE 建面**，见 attach ④a4）。
///   ★返回值只回答「MG 门面能不能用」★：`glTexImage2D` 落在系统 GLES 时 MG 的 `egl*` 必然拿不到
///   backend library（真机 iOS 16.7：`归属=系统GLES` ⇒ MG 自报 `EGL entry point eglGetDisplay is not
///   available in the backend library`），继续在它上面建面只会拿到空指针 ⇒ 崩。
static int a2_gl_bridge_verify_angle_ownership(NSString *eglPath, NSString *glesPath) {
    // MG 自己的 `glTexImage2D` 导出（对照项，不参与判定）：flat 与它相同 ⇒ 说明 ④a2 的 interpose 生效了。
    void *mgGlTexImage2D = (gRendererHandle != NULL) ? dlsym(gRendererHandle, "glTexImage2D") : NULL;
    A2GlBridgeSymbolOwner eglOwner = a2_gl_bridge_log_owner("eglGetDisplay", NULL);
    A2GlBridgeSymbolOwner glOwner  = a2_gl_bridge_log_owner("glTexImage2D", mgGlTexImage2D);
    if (a2_gl_bridge_owner_usable(eglOwner) && a2_gl_bridge_owner_usable(glOwner)) {
        a2_log_criterion(@"[A2-GLBRIDGE] 归属核对结论：EGL=%s / GL=%s（★都不是系统 GLES★）⇒ 门面=MG 可用（宿主=ANGLE）",
                         a2_gl_bridge_owner_label(eglOwner), a2_gl_bridge_owner_label(glOwner));
        return 1;
    }
    a2_log_f(@"[A2-GLBRIDGE] 归属不对（eglGetDisplay=%s / glTexImage2D=%s）⇒ 重试一次",
             a2_gl_bridge_owner_label(eglOwner), a2_gl_bridge_owner_label(glOwner));
    a2_gl_bridge_reassert_angle_global(eglPath, glesPath);
    A2GlBridgeSymbolOwner eglOwnerRetry = a2_gl_bridge_log_owner("eglGetDisplay", NULL);
    A2GlBridgeSymbolOwner glOwnerRetry  = a2_gl_bridge_log_owner("glTexImage2D", mgGlTexImage2D);
    if (a2_gl_bridge_owner_usable(eglOwnerRetry) && a2_gl_bridge_owner_usable(glOwnerRetry)) {
        a2_log_criterion(@"[A2-GLBRIDGE] 归属核对结论（重试后）：EGL=%s / GL=%s（★都不是系统 GLES★）",
                         a2_gl_bridge_owner_label(eglOwnerRetry), a2_gl_bridge_owner_label(glOwnerRetry));
        return 1;
    }
    a2_log_f(@"[A2-GLBRIDGE] ★归属仍不对★ eglGetDisplay=%s / glTexImage2D=%s ⇒ 不阻断启动，"
             @"但 MG 门面不再用来建面（见下一行「退回 ANGLE 建面」）",
             a2_gl_bridge_owner_label(eglOwnerRetry), a2_gl_bridge_owner_label(glOwnerRetry));
    return 0;
}

// ---------------------------------------------------------------------------
//  ★dyld 动态 interpose：把 flat namespace 里的 `gl*` 抢回 MG★（attach ④a2）
// ---------------------------------------------------------------------------
//  真机 lastlog-11（1.20.1 + MG + java-21，包 cd148e2）：
//    `归属核对 eglGetDisplay flat=0x12a50decc 归属=MG`
//    `归属核对 glTexImage2D flat=0x26a9eacf4 归属=系统GLES（MG=0x12a4d9a84）`
//    `★归属仍不对★ ⇒ ★退回 ANGLE 建面★`（存活 96s 不崩，但屏上无画面）
//  ⇒ `0x26a9eacf4` 落在 **dyld 共享缓存**里的 `OpenGLES.framework`：共享缓存早于任何 dylib 映射，
//    flat namespace 里它永远排在前面 ⇒「先加载 ANGLE」（③0）与「dlclose 系统 GLES」
//    （`a2_gl_bridge_reassert_angle_global` ①）都改不动已解析的绑定 —— 两次实测无效。
//  ⇒ 还剩一条能改绑定的手段：dyld 的动态 interpose（libdyld 导出、私有头 `dyld_priv.h` 口径：
//    `{replacement, replacee}` 元组表 + 目标镜像的 mach_header ⇒「Update all bindings on specified image」）。
//    本层用它把 `gl*` 的解析结果/绑定点改指 MG **自己的导出**。
//  ★符号只在私有头里、公开 SDK 不声明★ ⇒ 一律 `dlsym` 取函数指针；取不到就如实打日志、保持原回退。

/// 一条 interpose 元组（= `dyld_priv.h` 的 `struct dyld_interpose_tuple`；本层不 import 私有头，
/// 只按它公开的字段顺序自声明，属事实性 ABI 约定）。
typedef struct {
    const void *replacement;   ///< 新实现：MG 自己的导出（`dlsym(gRendererHandle, …)`）
    const void *replacee;      ///< 被替换的旧实现：当前 flat namespace 里那枚（= 系统 GLES）
} A2GlBridgeInterposeTuple;

/// `dyld_dynamic_interpose` 的函数原型（★私有符号★，见 https://…/dyld_priv.h，不链接、只 dlsym）。
typedef void (*A2PFN_dyld_dynamic_interpose)(const struct mach_header *mh,
                                             const A2GlBridgeInterposeTuple *array,
                                             size_t count);

/// ★参与 interpose 的 GL 入口清单★：MG 后端建面/绘制主路径上的 `gl*`（顺序即日志顺序）。
/// 只放**MG 自己导出**的入口：`replacement` 取不到就跳过（见 `a2_gl_bridge_interpose_gl_to_mg` 的计数）。
/// ★不加 `egl*`★：MG 的 `egl*` 只是门面，宿主是 ANGLE，把 `egl*` 也改指 MG 会绕开宿主。
static const char *const kMgInterposeEntryNames[] = {
    "glTexImage2D", "glDrawArrays", "glDrawElements",
    "glGenTextures", "glBindTexture", "glTexParameteri",
    "glGenBuffers", "glBindBuffer", "glBufferData",
    "glCreateShader", "glShaderSource", "glCompileShader",
    "glCreateProgram", "glAttachShader", "glLinkProgram", "glUseProgram",
    "glGetUniformLocation", "glGetAttribLocation", "glUniformMatrix4fv",
    "glVertexAttribPointer", "glEnableVertexAttribArray",
    "glGenFramebuffers", "glBindFramebuffer", "glFramebufferTexture2D",
    "glGenRenderbuffers", "glBindRenderbuffer", "glRenderbufferStorage",
    "glViewport", "glScissor", "glEnable", "glDisable",
    "glClear", "glClearColor", "glReadPixels", "glGetError",
    "glGetIntegerv", "glGetString", "glPixelStorei",
    "glBlendFunc", "glDepthFunc", "glCullFace",
    "glDeleteTextures", "glDeleteBuffers", "glDeleteShader", "glDeleteProgram",
    NULL
};

/// ★元组表存活期★：dyld 只保存指向这张表的**指针**（`dyld_priv.h` 未承诺拷贝）⇒ 必须静态存储，
/// 不能放栈上。表长 = 清单长度（含 NULL 结尾项，多出的那格不用）。
static A2GlBridgeInterposeTuple gMgInterposeTuples[
    sizeof(kMgInterposeEntryNames) / sizeof(kMgInterposeEntryNames[0])];

/// interpose 的安装状态（★幂等★：attach 重试时不重复装第二遍）。
/// 0 = 未尝试；1 = 已装且归属已翻转；2 = 不可用 / 装上了但归属没翻转（两种情况都走 ④a4 的原回退）。
static int gMgInterposeState = 0;

/// 取 `dyld_dynamic_interpose` 函数指针（★私有符号：公开 SDK 不声明、也不能链接★）。
/// 两路：① `dlsym(RTLD_DEFAULT)`（libdyld 常驻，flat 查找就能命中）；
///       ② 已加载的 libdyld 句柄（`RTLD_NOLOAD` 只取句柄、不触发加载），句柄由紧跟的 `dlclose` 配平。
/// @return NULL = 该系统的 libdyld 没导出这个符号（调用方据此走原回退）。
static A2PFN_dyld_dynamic_interpose a2_gl_bridge_resolve_dyld_interpose(void) {
    void *sym = dlsym(RTLD_DEFAULT, "dyld_dynamic_interpose");
    if (sym == NULL) {
        void *dyldHandle = dlopen("/usr/lib/libdyld.dylib", RTLD_LAZY | RTLD_NOLOAD);
        if (dyldHandle != NULL) {
            sym = dlsym(dyldHandle, "dyld_dynamic_interpose");
            dlclose(dyldHandle);   // ★配平 NOLOAD 的引用★（libdyld 常驻，不会真被卸）
        }
    }
    return (A2PFN_dyld_dynamic_interpose)sym;
}

/// MG 镜像的 `mach_header`（★唯一取法：任一 MG 导出的地址 → `dladdr` 的 `dli_fbase`★；
/// 与 Chromium / 老 Air 在 `dyld_dynamic_interpose` 上的取法一致，不去扫 `_dyld_get_image_header` 猜名字）。
/// @return NULL = MG 未加载或没有可用导出（调用方据此放弃 interpose）。
static const struct mach_header *a2_gl_bridge_mg_image_header(void) {
    if (gRendererHandle == NULL) return NULL;
    void *anyExport = dlsym(gRendererHandle, "glTexImage2D");
    if (anyExport == NULL) return NULL;
    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr(anyExport, &info) == 0 || info.dli_fbase == NULL) return NULL;
    return (const struct mach_header *)info.dli_fbase;
}

/// 该镜像是否参与 interpose（★只改「本进程自己加载的镜像」★）：
///   · 跳过 dyld 共享缓存（`/System/`、`/usr/lib/`）：那里的页是**跨进程共享**的，改绑定点不安全，
///     而且系统 OpenGLES 正是我们要顶掉的那一份；
///   · 跳过 ANGLE 两份（宿主）：它们内部必须调自己的实现，改指 MG 才是真错乱。
static int a2_gl_bridge_image_interposable(const char *path) {
    if (path == NULL || path[0] == '\0') return 0;
    if (strncmp(path, "/System/", 8) == 0) return 0;
    if (strncmp(path, "/usr/lib/", 9) == 0) return 0;
    if (strstr(path, "libEGL.framework") != NULL || strstr(path, "libGLESv2.framework") != NULL) return 0;
    return 1;
}

/// ★安装 `gl*` → MG 的动态 interpose★（调用点：`a2_gl_bridge_attach` 的 ④a2，MG 后端**一次**）。
/// 做两件事（对齐 dyld 的两种生效路径，哪条能通都算成功）：
///   ① 建元组表 `{replacement=MG 导出, replacee=当前 flat 那枚}` ⇒ 之后 flat 查找（dlsym）能命中 MG；
///   ② 逐个「本进程自己加载的镜像」调 `dyld_dynamic_interpose` ⇒ 已解析的绑定点改指 MG
///      （dyld 口径是逐镜像改，不是全局；共享缓存/ANGLE 见 `a2_gl_bridge_image_interposable`）。
/// ★失败即回退，不阻断、不崩★：取不到函数指针 / 取不到 MG 的 mach_header / 元组表为空 ⇒ 打
///   `★interpose 不可用★`；装上了但 flat 归属没翻转 ⇒ 打「已装但归属未翻转」。两种都保持
///   attach ④a4 的「退回 ANGLE 建面」。★幂等★：装过就不再装。
static void a2_gl_bridge_interpose_gl_to_mg(void) {
    if (gMgInterposeState != 0) return;
    gMgInterposeState = 2;   // ★先按「没成」记账★：下面任何一步失败都落在这条，成功才改 1

    A2PFN_dyld_dynamic_interpose interpose = a2_gl_bridge_resolve_dyld_interpose();
    if (interpose == NULL) {
        a2_log_criterion(@"[A2-GLBRIDGE] ★interpose 不可用★ 取不到 dyld_dynamic_interpose"
                         @"（RTLD_DEFAULT 与 libdyld 句柄都试过）⇒ 保持「退回 ANGLE 建面」，不崩");
        return;
    }
    const struct mach_header *mgHeader = a2_gl_bridge_mg_image_header();
    if (mgHeader == NULL) {
        a2_log_criterion(@"[A2-GLBRIDGE] ★interpose 不可用★ 取不到 MG 的 mach_header"
                         @"（dlsym/dladdr 都拿不到 MG 导出）⇒ 保持「退回 ANGLE 建面」，不崩");
        return;
    }

    // ---- 元组表：MG 有该导出、且与 flat 那枚不同源才收（同源 = 已经指向 MG，收了也是空转）----
    size_t count = 0, skipped = 0;
    const int namesTotal = (int)(sizeof(kMgInterposeEntryNames) / sizeof(kMgInterposeEntryNames[0])) - 1;
    for (int i = 0; i < namesTotal; i++) {
        void *replacement = dlsym(gRendererHandle, kMgInterposeEntryNames[i]);
        void *replacee    = dlsym(RTLD_DEFAULT,    kMgInterposeEntryNames[i]);
        if (replacement == NULL || replacee == NULL || replacement == replacee) { skipped++; continue; }
        gMgInterposeTuples[count].replacement = replacement;
        gMgInterposeTuples[count].replacee    = replacee;
        count++;
    }
    if (count == 0) {
        a2_log_criterion(@"[A2-GLBRIDGE] ★interpose 不可用★ 元组表为空（清单 %d 条全被跳过："
                         @"MG 无该导出或已与 flat 同源）⇒ 保持「退回 ANGLE 建面」，不崩", namesTotal);
        return;
    }
    a2_log_f(@"[A2-GLBRIDGE] interpose 表：%d 条（清单 %d 条 / 跳过 %d 条）；MG mach_header=%p",
             (int)count, namesTotal, (int)skipped, (const void *)mgHeader);

    // ---- 逐镜像安装（★快照式遍历★：attach 在启动链单线程段内，遍历期间不会有新镜像加载）----
    int images = 0;
    const uint32_t total = _dyld_image_count();
    for (uint32_t i = 0; i < total; i++) {
        const struct mach_header *hdr = _dyld_get_image_header(i);
        if (hdr == NULL) continue;
        if (!a2_gl_bridge_image_interposable(_dyld_get_image_name(i))) continue;
        interpose(hdr, gMgInterposeTuples, count);
        images++;
    }
    a2_log_f(@"[A2-GLBRIDGE] interpose 已安装：%d 条元组 × %d 个镜像（共 %u 个镜像，其余因共享缓存/ANGLE 跳过）",
             (int)count, images, (unsigned)total);

    // ---- 生效判据：flat 里 `glTexImage2D` 是否已归 MG（唯一可判据的事实；不猜）----
    void *flat = NULL;
    A2GlBridgeSymbolOwner owner = a2_gl_bridge_symbol_owner("glTexImage2D", &flat);
    if (owner == A2GlBridgeSymbolOwnerMG) {
        gMgInterposeState = 1;
        a2_log_criterion(@"[A2-GLBRIDGE] interpose 生效：glTexImage2D flat=%p 归属=MG（%d 个入口）",
                         flat, (int)count);
        return;
    }
    a2_log_criterion(@"[A2-GLBRIDGE] interpose 已装但归属未翻转：glTexImage2D flat=%p 归属=%s（%d 个入口）"
                     @"⇒ 保持「退回 ANGLE 建面」，不崩",
                     flat, a2_gl_bridge_owner_label(owner), (int)count);
}

/// 当前后端是否 = ★NG-GL4ES / KW★（那一支需要宿主「注册解析器 + 显式初始化」）。
/// ★精确比较，不做模糊匹配★：`libnggl4es.dylib`（老的那支，自带 constructor）不能命中。
static int a2_gl_bridge_is_krypton(void) {
    return (gBackendName[0] != '\0' && strcmp(gBackendName, A2GlBridgeKryptonDylibName) == 0);
}

/// ★2026-12-05 lastlog-137 / 老 Air gl4es_family_boot.m★
///   `libnggl4es.dylib` 与 `libnggl4es_kw.dylib` 同属 gl4es 家族：
///   都必须走「ES3 config/surface=NULL → makeCurrent → set_getprocaddress →
///   initialize_gl4es」这条老 Air 契约。之前只给 `_kw` 走了 ⑥a，
///   `libnggl4es` 没调 initialize_gl4es ⇒ 第一次 glGetError 就崩
///   （lastlog-137：gl4es_glGetError+0xb8）。
///   ★注意★：GLES1 拒绝仍只对 `_kw` 生效（见 a2_gl_bridge_is_krypton 的调用点），
///   `libnggl4es` 用非拒绝 resolver（直接给 ANGLE 的 gl*），与老 Air 一致。
static int a2_gl_bridge_is_gl4es_family(void) {
    if (gBackendName[0] == '\0') return 0;
    return (strcmp(gBackendName, A2GlBridgeKryptonDylibName) == 0 ||
            strcmp(gBackendName, "libnggl4es.dylib") == 0);
}

/// 当前后端是否 = ★MobileGlues★（唯一判据来源：dylib 名子串 `mobileglues`）。
/// ★两处共用，不许各自写字面量★：① 依赖库的加载旗标（④）；② MG 的归属核对（④a3）。
static int a2_gl_bridge_is_mobileglues(void) {
    return (gBackendName[0] != '\0' && strstr(gBackendName, "mobileglues") != NULL);
}

/// 已选后端是否 = ★宿主 EGL 后端★（`libeagl.dylib`：EGL 由本二进制提供，GL 层 = MobileGlues）。
/// ★精确比较★：其它后端名里不会出现这个标识，模糊匹配只会误伤。
static int a2_gl_bridge_backend_is_host_egl(const char *rendererName) {
    return (rendererName != NULL && rendererName[0] != '\0' &&
            strcmp(rendererName, A2RendererHostEAGLDylibName) == 0);
}

/// ★「MG 当门面 + ANGLE 当宿主」路线判据★（★唯一产地★，不许在别处另写条件）。
/// 命中面 = 选中的渲染器是 `libmobileglues.dylib` 且 EGL/GL 宿主不是本二进制的假 EGL
///   ⇒ 现实里只有 1.13–1.16 这条（1.17–1.21 走 `libeagl.dylib`，26.x 走 metallum，≤1.12.2 走 KW）。
/// ★为什么单列★：drawable 兜底、交换归属、逐帧探针三处都只对这条路线生效；
///   其余后端（metallum / KW / 假 EGL）命不中 ⇒ 行为与改动前逐位一致（可回退的守卫条件）。
static int a2_gl_bridge_mg_angle_route(void) {
    return (a2_gl_bridge_is_mobileglues() && !gHostEgl) ? 1 : 0;
}

/// ★图层口径读数★（★唯一产地★）：bounds（点）/ contentsScale / drawableSize（像素）。
/// 返回 1 = 该图层认 `drawableSize`（= CAMetalLayer，ANGLE 的 Metal 后端要的就是它）；
///      0 = 普通 CALayer（ANGLE 认不出 ⇒ 交换链没有呈现目标，屏幕黑）。
/// 取不到的字段一律留 -1（不猜、不补默认值）。
static int a2_gl_bridge_layer_metrics(void *layerPtr, double *outW, double *outH,
                                      double *outScale, double *outDW, double *outDH) {
    if (outW != NULL) *outW = -1.0;
    if (outH != NULL) *outH = -1.0;
    if (outScale != NULL) *outScale = -1.0;
    if (outDW != NULL) *outDW = -1.0;
    if (outDH != NULL) *outDH = -1.0;
    if (layerPtr == NULL) return 0;
    id layer = (__bridge id)layerPtr;
    if (layer == nil) return 0;
    @try {
        NSValue *b = [layer valueForKey:@"bounds"];
        if ([b isKindOfClass:[NSValue class]]) {
            CGRect r = b.CGRectValue;
            if (outW != NULL) *outW = r.size.width;
            if (outH != NULL) *outH = r.size.height;
        }
        NSNumber *s = [layer valueForKey:@"contentsScale"];
        if (outScale != NULL && [s isKindOfClass:[NSNumber class]]) *outScale = s.doubleValue;
    } @catch (__unused NSException *e) {}
    if (![layer respondsToSelector:NSSelectorFromString(@"drawableSize")]) return 0;
    @try {
        NSValue *d = [layer valueForKey:@"drawableSize"];
        if ([d isKindOfClass:[NSValue class]]) {
            CGSize sz = d.CGSizeValue;
            if (outDW != NULL) *outDW = sz.width;
            if (outDH != NULL) *outDH = sz.height;
        }
    } @catch (__unused NSException *e) {}
    return 1;
}

// ============================================================================
//  ★[A2-MG-PRESENT] 判据（只读计数；默认可见）★
//  唯一目的：26.x + MG 黑屏时，区分下面两种情况 —— 不再靠猜。
//    ① 我们的 swap 根本没被调用（26.x 自己呈现：GpuDevice / RenderPearl 那条 Java 侧链路）
//    ② swap 次数正常但内容是黑的（画进了自己的离屏，或 drawable 绑错了层）
//  三条判据各自独立成行：
//    判据1 swap 调用计数            （= 0 ⇒ 情况 ①；> 0 且画面黑 ⇒ 继续看判据 2/3）
//    判据2 drawable 绑定口径        （bounds/scale/drawableSize 与请求值不一致 ⇒ 情况 ②）
//    判据3 26.x presentFrame 拦截数 （恒 0 = 本文件没有那层拦截面，用作对照，不当“没发生”的证据）
//  ★本段只累加静态计数 + 打日志：不改任何分支、不改任何返回值、不参与任何判定★
// ============================================================================
// ★2026-12-06★ 调试探针总开关：默认关，只有显式设置 A2_GL_DIAG 才启用
//   （品红方块 / swap 前像素读回 / draw 计数 / 纹理上传 checksum）。
//   主线不能因为诊断代码在每台设备上闪 10 秒品红。
static int a2_gl_diag_enabled(void) {
    static int v = -1;
    if (v < 0) v = (getenv("A2_GL_DIAG") != NULL) ? 1 : 0;
    return v;
}

static unsigned long gA2PresentSwapCalls     = 0;   // 判据1：本层 swap 被调用次数（本窗口）
static void         *gA2PresentLastSurf      = NULL;
static void         *gA2PresentLastLayer     = NULL;
static unsigned long gA2PresentDrawableBinds = 0;   // 判据2：「把层当呈现目标」的次数
static double        gA2PresentBW = -1.0, gA2PresentBH = -1.0, gA2PresentScale = -1.0;
static double        gA2PresentDW = -1.0, gA2PresentDH = -1.0;
static unsigned long gA2PresentFrameHits     = 0;   // 判据3：拦到的 26.x presentFrame 次数（本文件无拦截面 ⇒ 恒 0）
static unsigned long gA2PresentEntryHits     = 0;   // 本层「呈现入口」命中次数（= swap 内调到的 present 入口）

/// 只探测某个 dylib 是否**已在进程内**（RTLD_NOLOAD：不加载、不改变引用计数状态）。
static int a2_gl_bridge_probe_dylib_loaded(const char *name) {
    if (name == NULL) return 0;
    void *h = dlopen(name, RTLD_LAZY | RTLD_LOCAL | RTLD_NOLOAD);
    if (h == NULL) return 0;
    dlclose(h);   // RTLD_NOLOAD 命中时只加一次引用 ⇒ 成对关掉，不影响进程状态
    return 1;
}

/// 判据1：swap 调用计数 + 最后一次 surface/layer（每 60 次一行；第 1 次即刻打，保证默认可见）
static void a2_gl_bridge_present_log_swap(void) {
    a2_log_criterion(@"[A2-MG-PRESENT] swap 调用计数=%lu（本窗口）最后一次 surface=%p layer=%p",
                     gA2PresentSwapCalls, gA2PresentLastSurf, gA2PresentLastLayer);
}

/// 判据2：drawable 绑定口径（layer / bounds 点 / scale / drawableSize 像素）
/// 这四处是「画了却上不了屏」的唯一起点；与 [A2-FRAME-PROBE] 的请求值是否同源，一眼可判。
static void a2_gl_bridge_present_log_drawable(void *layerPtr, const char *where) {
    gA2PresentDrawableBinds++;
    double w = -1.0, h = -1.0, s = -1.0, dw = -1.0, dh = -1.0;
    int hasDrawable = a2_gl_bridge_layer_metrics(layerPtr, &w, &h, &s, &dw, &dh);
    if (layerPtr != NULL) {
        gA2PresentLastLayer = layerPtr;
        gA2PresentBW = w; gA2PresentBH = h; gA2PresentScale = s;
        gA2PresentDW = dw; gA2PresentDH = dh;
    }
    // 取层/建面本来就只发生几次（attach、改绑、metallum 取呈现目标）⇒ 前 8 次全打，之后每 60 次一行
    if (gA2PresentDrawableBinds <= 8 || (gA2PresentDrawableBinds % 60) == 1) {
        a2_log_criterion(@"[A2-MG-PRESENT] drawable 绑定：layer=%p bounds=%.0fx%.0f scale=%.2f drawableSize=%.0fx%.0f"
                         @"（第 %lu 次·%s%s）",
                         layerPtr, w, h, s, dw, dh, gA2PresentDrawableBinds,
                         (where != NULL) ? where : "?",
                         hasDrawable ? "" : "·★该层不认 drawableSize（不是 CAMetalLayer）★");
    }
}

/// 判据3：26.x 的呈现钩子 —— 我们到底有没有拦到 `GpuDevice.presentFrame`。
/// ★口径★ 本文件的拦截面只到 EGL/GL（swap）这一层；Java 侧 `GpuDevice.presentFrame` 直连 Metal 时
///   我们拦不到 ⇒ 这一栏**结构上恒 0**。它与判据1并列才有意义：
///   swap=0 且本栏=0 且进程内有 metallum ⇒ 26.x 自己呈现（情况 ①）。
static void a2_gl_bridge_present_log_framehook(void) {
    int metLoaded = a2_gl_bridge_probe_dylib_loaded("libmetallum.dylib");
    int mgLoaded  = a2_gl_bridge_probe_dylib_loaded("libmobileglues.dylib");
    a2_log_criterion(@"[A2-MG-PRESENT] 26.x 呈现钩子：拦截到 presentFrame=%lu 次（本窗口）｜本层 swap=%lu 次｜"
                     @"本层 present 入口命中=%lu 次｜MG swap 入口=%s｜进程内 metallum=%d mobileglues=%d%s",
                     gA2PresentFrameHits, gA2PresentSwapCalls, gA2PresentEntryHits,
                     (gMgEglSwapBuffers != NULL) ? "有" : "无", metLoaded, mgLoaded,
                     (gA2PresentFrameHits == 0)
                        ? "（本文件没有 26.x presentFrame 的拦截面 ⇒ 此栏结构上恒 0，只作对照）" : "");
}

/// 三条判据的整体快照：给「swap 一次都没被调用 / 预览循环在跑但游戏没出帧」的场景用。
/// 没有这条，情况 ① 会表现为「一条 [A2-MG-PRESENT] 都没有」——那是沉默，不是证据。
static void a2_gl_bridge_present_snapshot(const char *why) {
    a2_log_criterion(@"[A2-MG-PRESENT] ── 快照（%s）──", (why != NULL) ? why : "?");
    a2_gl_bridge_present_log_swap();
    a2_log_criterion(@"[A2-MG-PRESENT] drawable 绑定：layer=%p bounds=%.0fx%.0f scale=%.2f drawableSize=%.0fx%.0f"
                     @"（绑定次数=%lu）",
                     gA2PresentLastLayer, gA2PresentBW, gA2PresentBH, gA2PresentScale,
                     gA2PresentDW, gA2PresentDH, gA2PresentDrawableBinds);
    a2_gl_bridge_present_log_framehook();
}

/// ★把「像素口径」强写进真正要给 ANGLE 的那层 CAMetalLayer★（★唯一产地★）。
///
/// ★为什么必须有★（结构缺陷，静态可证）：交给 ANGLE 的图层若是 `a2_gl_bridge_metal_layer_for()`
///   现挂的子层，它的 `drawableSize` 默认是 0×0，而 UIKit/CoreAnimation **不会**替手挂的子层
///   算 drawable（只有视图的 backing layer 会）；原代码只在 `gWidthPixels > 0` 时才设，
///   而 `gWidthPixels` 要到 attach ⑧ 才赋值 ⇒ 建面那一刻它是 0 ⇒ drawableSize 一直 0×0
///   ⇒ 交换链没有呈现目标 ⇒ viewport/像素全 0（真机 lastlog-324 的「0,0 0x0」）。
///   ⇒ 这里改成「调用方直接把宿主表面像素数传进来」，与 `gWidthPixels` 的赋值时机解耦。
///
/// 返回 1 = 已写进去；0 = 句柄不认 drawableSize（普通 CALayer）或参数非法（调用方据此判据）。
static int a2_gl_bridge_force_drawable_px(void *layerPtr, int wPx, int hPx, const char *where) {
    if (layerPtr == NULL || wPx <= 0 || hPx <= 0) return 0;
    id layer = (__bridge id)layerPtr;
    if (layer == nil) return 0;
    if (![layer respondsToSelector:NSSelectorFromString(@"setDrawableSize:")]) return 0;

    double w0 = -1.0, h0 = -1.0, s0 = -1.0, dw0 = -1.0, dh0 = -1.0;
    a2_gl_bridge_layer_metrics(layerPtr, &w0, &h0, &s0, &dw0, &dh0);
    (void)dw0; (void)dh0;   // 旧值只用于判断「有没有设过」，不参与计算
    // 目标倍率 = 像素 / 点（图层 bounds 已知时）；bounds 还取不到 ⇒ 沿用图层现有 contentsScale。
    double scale = (w0 > 0.5) ? ((double)wPx / w0) : ((s0 > 0.0) ? s0 : 1.0);
    if (scale <= 0.0) scale = 1.0;

    BOOL boundsRepaired = NO;
    @try {
        [layer setValue:@(scale) forKey:@"contentsScale"];
        // ★bounds 还是 0×0 的层（视图尚未布局）★：只写 drawableSize 也会被 CA 归零 ⇒ 一并补 bounds。
        if (w0 <= 0.5 || h0 <= 0.5) {
            CGRect r = CGRectMake(0.0, 0.0, (CGFloat)wPx / (CGFloat)scale,
                                  (CGFloat)hPx / (CGFloat)scale);
            [layer setValue:[NSValue valueWithCGRect:r] forKey:@"bounds"];
            boundsRepaired = YES;
        }
        [layer setValue:[NSValue valueWithCGSize:CGSizeMake((CGFloat)wPx, (CGFloat)hPx)]
                 forKey:@"drawableSize"];
    } @catch (__unused NSException *e) {
        a2_log_f(@"[A2-EGL-PROBE] %s ★写 drawableSize 失败★：%@", where, e.reason);
        return 0;
    }

    double w1 = -1.0, h1 = -1.0, s1 = -1.0, dw1 = -1.0, dh1 = -1.0;
    a2_gl_bridge_layer_metrics(layerPtr, &w1, &h1, &s1, &dw1, &dh1);
    a2_log_criterion(@"[A2-EGL-PROBE] %s 写 drawableSize：请求=%dx%d px ⇒ 读回=%.0fx%.0f px"
                     @"（bounds=%.0fx%.0f scale=%.2f 图层=%s%s）",
                     where, wPx, hPx, dw1, dh1, w1, h1, s1,
                     NSStringFromClass([layer class]).UTF8String,
                     boundsRepaired ? "；bounds 原为 0×0 已补" : "");
    return 1;
}

/// ★建面前/建面后的语义探针★（默认开；attach 与改绑各一次，逐帧探针另见 swap）。
/// 一次把「实现回报 / 宿主图层 / 承载视图 / 所属窗口」四层口径并排列出，任何一层为 0×0
/// 都能立刻指出是哪一层（不再靠猜）。
static void a2_gl_bridge_log_surface_probe(void *nativeView, void *layerPtr,
                                           A2EGLSurface surf, const char *where) {
    int qw = -1, qh = -1;
    int queried = 0;
    if (gEglQuerySurface != NULL && gDpy != A2_EGL_NO_DISPLAY && surf != A2_EGL_NO_SURFACE) {
        A2EGLint w = 0, h = 0;
        if (gEglQuerySurface(gDpy, surf, A2_EGL_WIDTH, &w)) { qw = (int)w; queried++; }
        if (gEglQuerySurface(gDpy, surf, A2_EGL_HEIGHT, &h)) { qh = (int)h; queried++; }
    }
    double lw = -1.0, lh = -1.0, ls = -1.0, ldw = -1.0, ldh = -1.0;
    int hasDrawable = a2_gl_bridge_layer_metrics(layerPtr, &lw, &lh, &ls, &ldw, &ldh);
    NSString *s1 = [NSString stringWithFormat:
        @"[A2-EGL-PROBE] %s surface=%p eglQuerySurface=%dx%d%s ｜ 图层=%s bounds=%.0fx%.0f scale=%.2f drawable=%.0fx%.0f（%s）",
        where, (void *)surf, qw, qh, (queried == 2) ? "" : "（实现未回报）",
        (layerPtr != NULL) ? NSStringFromClass([(__bridge id)layerPtr class]).UTF8String : "(nil)",
        lw, lh, ls, ldw, ldh, hasDrawable ? "认 drawableSize" : "★不认 drawableSize（ANGLE 认不出）★"];
    a2_log_criterion(@"%s", s1.UTF8String);

    id view = (nativeView != NULL) ? (__bridge id)nativeView : nil;
    id win = nil;
    NSValue *vb = nil;
    NSNumber *vscale = nil;
    @try {
        if (view != nil) {
            win = [view valueForKey:@"window"];
            vb = [view valueForKey:@"bounds"];
            vscale = [view valueForKey:@"contentScaleFactor"];
        }
    } @catch (__unused NSException *e) {}
    CGRect vr = [vb isKindOfClass:[NSValue class]] ? vb.CGRectValue : CGRectZero;
    NSValue *wb = nil;
    NSNumber *wscale = nil, *wlevel = nil, *whidden = nil, *wkey = nil;
    @try {
        if (win != nil) {
            wb = [win valueForKey:@"bounds"];
            wscale = [win valueForKey:@"contentsScale"];
            wlevel = [win valueForKey:@"windowLevel"];
            whidden = [win valueForKey:@"hidden"];
            wkey = [win valueForKey:@"isKeyWindow"];
        }
    } @catch (__unused NSException *e) {}
    CGRect wr = [wb isKindOfClass:[NSValue class]] ? wb.CGRectValue : CGRectZero;
    NSString *s2 = [NSString stringWithFormat:
        @"[A2-EGL-PROBE] %s view=%s bounds=%.0fx%.0f contentScale=%.2f window=%s ｜ UIWindow=%s bounds=%.0fx%.0f scale=%.2f level=%.0f hidden=%d key=%d",
        where,
        (view != nil) ? NSStringFromClass([view class]).UTF8String : "(nil)",
        vr.size.width, vr.size.height,
        (vscale != nil) ? vscale.doubleValue : -1.0,
        (win != nil) ? NSStringFromClass([win class]).UTF8String : "(nil)",
        (win != nil) ? NSStringFromClass([win class]).UTF8String : "(nil)",
        wr.size.width, wr.size.height,
        (wscale != nil) ? wscale.doubleValue : -1.0,
        (wlevel != nil) ? wlevel.doubleValue : 0.0,
        (whidden != nil) ? (int)whidden.boolValue : -1,
        (wkey != nil) ? (int)wkey.boolValue : -1];
    a2_log_criterion(@"%s", s2.UTF8String);
}

/// ★建面用的 native window 实参★（★唯一产地★，attach 与改绑两处共用）。
///   · 普通后端：EGL 实现自己认识图层，直接把图层指针当 native window；
///   · 宿主 EGL 后端：包成 `A2FakeEglWindowSize{宽, 高, 图层}` —— 假 EGL 据此走
///     CAEAGLLayer + `-presentRenderbuffer:`（上屏），而不再是离屏 FBO。
/// `box == NULL` ⇒ 普通后端。★box 必须活到 eglCreateWindowSurface 返回之后★（调用方栈变量即可）。
/// ★给真 EGL（ANGLE/Metal）准备它认的图层★
///   真机证据（0eead9a）：交给 ANGLE 的是 CALayer ⇒ eglCreateWindowSurface 带属性报
///   EGL_BAD_ATTRIBUTE(0x3004)、退回无属性返回 surface=0x1（假表面），
///   随后每帧采样中心像素恒为 R0 G0 B0 A0 —— 游戏根本没往这块表面画。
///   ANGLE 的 Metal 后端只认 CAMetalLayer，所以宿主图层不是它时，现挂一层子层并返回。
///
/// ★实现约束（踩过）★：这里**不能**用裸 objc_msgSend 传结构体（CGRect）——
///   clang 对那写法会直接崩且不给诊断，整个 target 编译失败。改用 KVC/NSValue 与
///   performSelector:，全程只传对象。
/// ★图层可见性核对 + 强制可见★（真机 8d9f052：class=CAMetalLayer、像素逐帧变化，但屏幕全黑）
/// 到这一步渲染已无嫌疑，只剩「这个层没被合成」。这里把决定性状态打出来并强制修正：
///   view 是否在窗口里 / view.hidden / view.alpha / layer.hidden / layer.opacity /
///   layer.frame / zPosition / 父层类名
/// 修正：hidden=NO、opacity=1、zPosition=1000，并把 view 提到窗口子视图最前。
static void a2_gl_bridge_force_layer_visible(void *viewPtr, void *layerPtr) {
    if (layerPtr == NULL) return;
    // 同上：addSubview/setFrame/bringSubviewToFront 全是主线程 API。
    if (![NSThread isMainThread]) {
        void *keepView = (void *)CFBridgingRetain((__bridge id)viewPtr);
        void *keepLayer = (void *)CFBridgingRetain((__bridge id)layerPtr);
        dispatch_async(dispatch_get_main_queue(), ^{
            a2_gl_bridge_force_layer_visible(keepView, keepLayer);
            CFBridgingRelease(keepView);
            CFBridgingRelease(keepLayer);
        });
        return;
    }
    id layer = (__bridge id)layerPtr;
    id view  = (__bridge id)viewPtr;
    @try {
        id win = nil;
        if (view != nil && [view respondsToSelector:NSSelectorFromString(@"window")]) {
            win = [view performSelector:NSSelectorFromString(@"window")];
        }
        NSValue *vframe = [view valueForKey:@"frame"];
        NSNumber *vhidden = [view valueForKey:@"hidden"];
        NSNumber *valpha  = [view valueForKey:@"alpha"];
        NSValue *lframe = [layer valueForKey:@"frame"];
        NSNumber *lhidden = [layer valueForKey:@"hidden"];
        NSNumber *lopacity = [layer valueForKey:@"opacity"];
        NSNumber *lopaque = [layer valueForKey:@"opaque"];
        // ★窗口链判据★（a2_log_f 不支持 %@，全部用 %s）
        NSNumber *winHidden = nil, *winLevel = nil, *winKey = nil, *winAlpha = nil;
        NSValue *winBounds = nil;
        @try { winHidden = [win valueForKey:@"hidden"]; } @catch (__unused NSException *e) {}
        @try { winLevel  = [win valueForKey:@"windowLevel"]; } @catch (__unused NSException *e) {}
        @try { winKey    = [win valueForKey:@"isKeyWindow"]; } @catch (__unused NSException *e) {}
        @try { winAlpha  = [win valueForKey:@"alpha"]; } @catch (__unused NSException *e) {}
        @try { winBounds = [win valueForKey:@"bounds"]; } @catch (__unused NSException *e) {}
        id superview = nil;
        @try { superview = [view valueForKey:@"superview"]; } @catch (__unused NSException *e) {}
        a2_log_f(@"[A2-GLBRIDGE] 图层可见性核对：view=%s inWindow=%d frame=%s hidden=%s alpha=%s ｜ "
                 @"layer=%s frame=%s hidden=%s opacity=%s opaque=%s z=%s",
                 view ? [NSStringFromClass([view class]) UTF8String] : "(nil)", (win != nil),
                 vframe ? [[vframe description] UTF8String] : "(nil)",
                 vhidden ? [[vhidden description] UTF8String] : "(nil)",
                 valpha ? [[valpha description] UTF8String] : "(nil)",
                 NSStringFromClass([layer class]).UTF8String,
                 lframe ? [[lframe description] UTF8String] : "(nil)",
                 lhidden ? [[lhidden description] UTF8String] : "(nil)",
                 lopacity ? [[lopacity description] UTF8String] : "(nil)",
                 lopaque ? [[lopaque description] UTF8String] : "(nil)",
                 [[[layer valueForKey:@"zPosition"] description] UTF8String]);
        a2_log_f(@"[A2-GLBRIDGE] ★窗口状态★ window=%s hidden=%s level=%s isKey=%s alpha=%s bounds=%s ｜ superview=%s",
                 win ? [NSStringFromClass([win class]) UTF8String] : "(nil)",
                 winHidden ? [[winHidden description] UTF8String] : "(nil)",
                 winLevel ? [[winLevel description] UTF8String] : "(nil)",
                 winKey ? [[winKey description] UTF8String] : "(nil)",
                 winAlpha ? [[winAlpha description] UTF8String] : "(nil)",
                 winBounds ? [[winBounds description] UTF8String] : "(nil)",
                 superview ? [NSStringFromClass([superview class]) UTF8String] : "(nil)");
        // ★2026-11-08 复刻 1.20.1 修法★ 图层不在窗口里 ⇒ 主动挂到 key window 根视图。
        //   1.20.1 当年就是「呈现目标必须真的在窗口里」才出画面；这里补同样的补救。
        if (win == nil && view != nil) {
            UIWindow *keyWin2 = nil;
            for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
                if (![sc isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                    if (w.isKeyWindow) { keyWin2 = w; break; }
                }
                if (keyWin2 != nil) break;
            }
            if (keyWin2 == nil) keyWin2 = UIApplication.sharedApplication.windows.firstObject;
            UIView *rootView = keyWin2.rootViewController.view;
            if (rootView != nil) {
                [(UIView *)view setFrame:rootView.bounds];
                [rootView addSubview:view];
                [rootView bringSubviewToFront:view];
                NSValue *rb = [NSValue valueWithCGRect:rootView.bounds];
                [layer setValue:rb forKey:@"frame"];
                a2_log_f(@"[A2-GLBRIDGE] ★补救★ 图层原先不在窗口里 ⇒ 已挂到 key window 根视图（rootView=%p）",
                         rootView);
            } else {
                a2_log_f(@"[A2-GLBRIDGE] ★补救失败★ 找不到 key window 的根视图");
            }
        }
        // ★2026-11-08★ 每次核对都把 layer.frame / drawableSize 对齐到视图的真实像素尺寸
        //   （5d6e7df 的结论：drawableSize 不显式设 ⇒ ANGLE 用“点”，viewport 只有 874x402）
        if (view != nil) {
            @try {
                NSValue *vb = [view valueForKey:@"bounds"];
                NSNumber *cs = [view valueForKey:@"contentScaleFactor"];
                if ([vb isKindOfClass:[NSValue class]]) {
                    CGRect vr = vb.CGRectValue;
                    CGFloat sc = (cs != nil) ? cs.doubleValue : 3.0;
                    [layer setValue:vb forKey:@"frame"];
                    // ★视图被重新挂载后 UIKit 会把 contentsScale 重置成 1★
                    //   ⇒ GLFW 报的 framebuffer 尺寸退回“点”（真机：第二次 fb=874x402）。
                    //   每次对齐都重新写回，保证 fb 尺寸恒为像素。
                    [layer setValue:@(sc) forKey:@"contentsScale"];
                    [view setValue:@(sc) forKey:@"contentScaleFactor"];
                    NSValue *ds = [NSValue valueWithCGSize:CGSizeMake(vr.size.width * sc, vr.size.height * sc)];
                    [layer setValue:ds forKey:@"drawableSize"];
                    a2_log_f(@"[A2-GLBRIDGE] drawableSize 对齐 %.0fx%.0f（点 %.0fx%.0f × %.2f）",
                             vr.size.width * sc, vr.size.height * sc, vr.size.width, vr.size.height, sc);
                }
            } @catch (__unused NSException *e) {
                a2_log_f(@"[A2-GLBRIDGE] drawableSize 对齐失败：%@", e.reason);
            }
        }
        [layer setValue:@NO forKey:@"hidden"];
        [layer setValue:@1 forKey:@"opacity"];
        // ★2026-12-05 lastlog-162★ 老 Air 的 CAMetalLayer 是 opaque=1。
        //   若游戏帧的 alpha 为 0（1.12 的某些清屏/混合路径），非不透明层会被
        //   合成成透明黑；这里强制不透明，先让 RGB 内容有机会上屏。
        [layer setValue:@YES forKey:@"opaque"];
        [layer setValue:@1000 forKey:@"zPosition"];
        if (win != nil && [win respondsToSelector:NSSelectorFromString(@"bringSubviewToFront:")]) {
            [win performSelector:NSSelectorFromString(@"bringSubviewToFront:") withObject:view];
        }
        a2_log_f(@"[A2-GLBRIDGE] 已强制图层可见（hidden=NO opacity=1 z=1000，view 提到最前）");
    } @catch (__unused NSException *e) {
        a2_log_f(@"[A2-GLBRIDGE] 图层可见性核对失败：%@", e.reason);
    }
}

static void *a2_gl_bridge_metal_layer_for(void *renderable) {
    if (renderable == NULL) return NULL;
    id host = (__bridge id)renderable;
    if (host == nil) return renderable;
    Class metalLayerCls = NSClassFromString(@"CAMetalLayer");
    if (metalLayerCls == Nil) return renderable;                 // 无 Metal ⇒ 原样返回
    if ([host isKindOfClass:metalLayerCls]) return renderable;    // 已是 ⇒ 直接用

    // 已有 CAMetalLayer 子层就复用，避免每次 attach 叠层
    id sublayers = [host valueForKey:@"sublayers"];
    if ([sublayers isKindOfClass:[NSArray class]]) {
        for (id sub in (NSArray *)sublayers) {
            if ([sub isKindOfClass:metalLayerCls]) return (__bridge void *)sub;
        }
    }

    id layer = [metalLayerCls new];
    if (layer == nil) return renderable;

    NSValue *boundsVal = [host valueForKey:@"bounds"];
    NSNumber *scaleVal = [host valueForKey:@"contentsScale"];
    if ([boundsVal isKindOfClass:[NSValue class]]) {
        [layer setValue:boundsVal forKey:@"frame"];
    }
    double scale = (scaleVal != nil) ? scaleVal.doubleValue : 1.0;
    if (scale <= 0.0) scale = 1.0;
    [layer setValue:@(scale) forKey:@"contentsScale"];

    // ★2026-11-01 黑屏根因（对齐老 Air Task52）★ 新建的 CAMetalLayer 只设 frame 不够：
    //   老 Air 明确维护「drawableSize == surface 像素尺寸」这一不变量
    //   （tree510/Natives/ctxbridges/gl_bridge.m:572-576/863）。
    //   我们此前没设 ⇒ drawableSize 恒 0 ⇒ ANGLE 的交换链没有可呈现目标，
    //   于是 eglSwapBuffers 返回 EGL_SUCCESS 却什么都上不了屏。
    if (gWidthPixels > 0 && gHeightPixels > 0) {
        a2_gl_bridge_align_drawable((__bridge void *)layer, gWidthPixels, gHeightPixels,
                                    0, (float)scale);
    }

    SEL addSel = sel_registerName("addSublayer:");
    if ([host respondsToSelector:addSel]) {
        [host performSelector:addSel withObject:layer];
    } else {
        return renderable;
    }
    // ★宿主视图所在窗口的状态 + 必要时搬到 keyWindow★
    //   真机 481d8ce：delegate=A2GlfwView 且 window=UIWindow，但画面全黑 ⇒
    //   说明视图在某个窗口里却不是"正在显示的那个窗口"（隐藏/非 key/层级被压）。
    {
        id dv = [host valueForKey:@"delegate"];          // CALayer.delegate 就是拥有它的 view
        id dw = nil;
        @try { dw = [dv valueForKey:@"window"]; } @catch (__unused NSException *e) { dw = nil; }
        if (dv != nil && dw != nil) {
            NSNumber *wh = [dw valueForKey:@"hidden"];
            NSNumber *wl = [dw valueForKey:@"windowLevel"];
            NSNumber *wk = [dw valueForKey:@"isKeyWindow"];
            NSValue  *wb = [dw valueForKey:@"bounds"];
            a2_log_f(@"[A2-GLBRIDGE] ★游戏窗口状态★ window=%s hidden=%s level=%s isKey=%s bounds=%s",
                     [NSStringFromClass([dw class]) UTF8String],
                     wh ? [[wh description] UTF8String] : "(nil)",
                     wl ? [[wl description] UTF8String] : "(nil)",
                     wk ? [[wk description] UTF8String] : "(nil)",
                     wb ? [[wb description] UTF8String] : "(nil)");
            // ★层序判据（2026-11-01）★ swap 已 rc=1/err=0x3000（提交成功）但屏幕仍黑，
            //   而窗口正常 ⇒ 只剩"被同窗口其它视图盖住"。这里把子视图序打出来并提到最前。
            NSArray *subs = nil;
            @try { subs = [dw valueForKey:@"subviews"]; } @catch (__unused NSException *e) {}
            NSUInteger idx = (subs != nil) ? [subs indexOfObject:dv] : NSNotFound;
            a2_log_f(@"[A2-GLBRIDGE] ★层序★ 子视图数=%lu 游戏视图位置=%ld（0=最底，末尾=最顶）",
                     (unsigned long)(subs ? subs.count : 0),
                     (long)((idx == NSNotFound) ? -1 : (long)idx));
            // ★2026-11-01 控件失效★ 直接把游戏视图提到最前会压住控件层（真机：触摸有反应但控件没用）。
            //   正确顺序：游戏视图插到 A2GameControlsView 之下，控件始终在最上层。
            SEL toFront = sel_registerName("bringSubviewToFront:");
            id ctlView = nil;
            if (subs != nil) {
                for (id sib in subs) {
                    if ([NSStringFromClass([sib class]) isEqualToString:@"A2GameControlsView"]) { ctlView = sib; break; }
                }
            }
            if (ctlView != nil && [dw respondsToSelector:sel_registerName("insertSubview:belowSubview:")]) {
                typedef void (*A2InsertFn)(id, SEL, id, id);
                ((A2InsertFn)objc_msgSend)(dw, sel_registerName("insertSubview:belowSubview:"), dv, ctlView);
                a2_log_f(@"[A2-GLBRIDGE] ★游戏视图已插到控件层之下★（控件保持最上层）");
            } else if ([dw respondsToSelector:toFront]) {
                [dw performSelector:toFront withObject:dv];
                NSArray *subs2 = [dw valueForKey:@"subviews"];
                NSUInteger idx2 = (subs2 != nil) ? [subs2 indexOfObject:dv] : NSNotFound;
                a2_log_f(@"[A2-GLBRIDGE] ★游戏视图已提到最前★ 新位置=%ld / 共%lu",
                         (long)((idx2 == NSNotFound) ? -1 : (long)idx2),
                         (unsigned long)(subs2 ? subs2.count : 0));
            }

            // 不是 key 或隐藏 ⇒ 搬到 keyWindow（真正在屏上的那个窗口）
            Class appCls = NSClassFromString(@"UIApplication");
            id app = nil;
            if (appCls != Nil) {
                SEL sh = sel_registerName("sharedApplication");
                if ([appCls respondsToSelector:sh]) app = [appCls performSelector:sh];
            }
            id keyWin = nil;
            @try { keyWin = [app valueForKey:@"keyWindow"]; } @catch (__unused NSException *e) {}
            BOOL needMove = (keyWin != nil) && (keyWin != dw) &&
                            (wk == nil || wk.boolValue == NO || (wh != nil && wh.boolValue));
            if (needMove) {
                NSValue *kb = [keyWin valueForKey:@"bounds"];
                if (kb != nil) [dv setValue:kb forKey:@"frame"];
                SEL addSub = sel_registerName("addSubview:");
                if ([keyWin respondsToSelector:addSub]) {
                    [keyWin performSelector:addSub withObject:dv];
                    a2_log_f(@"[A2-GLBRIDGE] ★游戏视图已搬入 keyWindow★ key=%s bounds=%s",
                             [NSStringFromClass([keyWin class]) UTF8String],
                             kb ? [[kb description] UTF8String] : "(nil)");
                }
            }
        }
    }

    // ★宿主层是否真在窗口里（2026-10-31 真机）★
    //   CALayer 的 delegate 就是拥有它的 view；若那个 view 的 window 为 nil，
    //   说明这层根本不在任何窗口上 ⇒ 画得再对也不会被合成（现象：hidden=0 opacity=1 却全黑）。
    //   此时把 Metal 层改挂到 keyWindow 的根层，保证它进入合成树。
    id lyDelegate = [host valueForKey:@"delegate"];
    id lyWindow = nil;
    @try { lyWindow = [lyDelegate valueForKey:@"window"]; } @catch (__unused NSException *e) { lyWindow = nil; }
    NSLog(@"[A2-GLBRIDGE] 宿主归属：layer 的 delegate=%@ window=%@",
          lyDelegate ? NSStringFromClass([lyDelegate class]) : @"(nil)",
          lyWindow ? NSStringFromClass([lyWindow class]) : @"(nil)");
    if (lyWindow == nil && lyDelegate != nil) {
        Class appCls = NSClassFromString(@"UIApplication");
        id app = nil;
        if (appCls != Nil) {
            SEL sharedSel = sel_registerName("sharedApplication");
            if ([appCls respondsToSelector:sharedSel]) app = [appCls performSelector:sharedSel];
        }
        id keyWin = nil;
        @try { keyWin = [app valueForKey:@"keyWindow"]; } @catch (__unused NSException *e) { keyWin = nil; }
        id winLayer = nil;
        @try { winLayer = [keyWin valueForKey:@"layer"]; } @catch (__unused NSException *e) { winLayer = nil; }
        if (winLayer != nil) {
            SEL removeSel = sel_registerName("removeFromSuperlayer");
            if ([layer respondsToSelector:removeSel]) [layer performSelector:removeSel];
            NSValue *winBounds = nil;
            @try { winBounds = [keyWin valueForKey:@"bounds"]; } @catch (__unused NSException *e) { winBounds = nil; }
            if (winBounds != nil) [layer setValue:winBounds forKey:@"frame"];
            if ([winLayer respondsToSelector:addSel]) {
                [winLayer performSelector:addSel withObject:layer];
                NSLog(@"[A2-GLBRIDGE] ★宿主层不在窗口内 ⇒ 改挂 keyWindow 根层★ window=%@ layer=%@ frame=%@",
                      keyWin ? NSStringFromClass([keyWin class]) : @"(nil)",
                      winLayer ? NSStringFromClass([winLayer class]) : @"(nil)",
                      winBounds ? [[winBounds description] UTF8String] : "(nil)");
            }
        }
    }

    // ★可见性核对（2026-10-31 真机）★ 内容在 Metal 层上逐帧更新但屏幕全黑，
    //   所以这里把「这一层能不能被看见」的几个量一次打全：frame/hidden/opacity/父层/宿主窗口。
    NSValue *frameVal = [layer valueForKey:@"frame"];
    NSValue *hostFrameVal = [host valueForKey:@"frame"];
    NSNumber *hiddenVal = [layer valueForKey:@"hidden"];
    NSNumber *opacityVal = [layer valueForKey:@"opacity"];
    id superlayer = [layer valueForKey:@"superlayer"];
    id hostWindow = [host valueForKey:@"window"];
    NSNumber *viewHidden = [host valueForKey:@"hidden"];
    NSNumber *viewAlpha = [host valueForKey:@"alpha"];
    NSLog(@"[A2-GLBRIDGE] Metal 层可见性：frame=%s hidden=%d opacity=%d 父层=%@ ｜ 宿主 frame=%s hidden=%d alpha=%.2f window=%@",
          frameVal ? [[frameVal description] UTF8String] : "(nil)",
          hiddenVal ? hiddenVal.intValue : -1,
          opacityVal ? opacityVal.intValue : -1,
          superlayer ? NSStringFromClass([superlayer class]) : @"(nil)",
          hostFrameVal ? [[hostFrameVal description] UTF8String] : "(nil)",
          viewHidden ? viewHidden.intValue : -1,
          viewAlpha ? viewAlpha.doubleValue : -1.0,
          hostWindow ? NSStringFromClass([hostWindow class]) : @"(nil)");
    NSLog(@"[A2-GLBRIDGE] 为真 EGL 现挂 CAMetalLayer 子层（宿主=%@）", NSStringFromClass([host class]));
    return (__bridge void *)layer;
}

/// ★带像素口径的取层入口★（★唯一产地★，attach ⑥1 与改绑两处共用；见
/// `a2_gl_bridge_force_drawable_px` 的根因说明）。
/// 与 `a2_gl_bridge_metal_layer_for()` 的差别只有一条：拿到层之后**立刻**把宿主表面的像素数
/// 写进它的 drawableSize —— 不依赖 `gWidthPixels`（那个值在建面时还是 0）。
/// ★必须是本层唯一「建面用」的取层入口★：否则 ANGLE 会拿到一个 0×0 的呈现目标。
static void *a2_gl_bridge_metal_layer_for_sized(void *renderable, int wPx, int hPx, const char *where) {
    void *layerPtr = a2_gl_bridge_metal_layer_for(renderable);
    // ★[A2-MG-PRESENT] 判据2★（只读）：「把哪一层当呈现目标」的唯一产地就在这里 ⇒ 计数与口径都在此打。
    a2_gl_bridge_present_log_drawable(layerPtr, where);
    if (layerPtr != NULL && wPx > 0 && hPx > 0) {
        if (!a2_gl_bridge_force_drawable_px(layerPtr, wPx, hPx, where)) {
            a2_log_f(@"[A2-EGL-PROBE] %s ★图层不认 drawableSize★（class=%s）⇒ 该层不能当 ANGLE 的呈现目标",
                     where, NSStringFromClass([(__bridge id)layerPtr class]).UTF8String);
        }
    }
    return layerPtr;
}

static A2EGLNativeWindowType a2_gl_bridge_window_arg(A2FakeEglWindowSize *box, void *renderable) {
    if (box != NULL) return (A2EGLNativeWindowType)box;
    return (A2EGLNativeWindowType)renderable;
}

/// 宿主 EGL 后端的 GL 层 dylib 名（★MG 当 GL 层，见 [A2-RENDERER] 的选型说明★）。
static const char *const A2GlBridgeHostEglLayerDylib = "libmobileglues.dylib";

/// 交给 gl4es 的 GLES 入口解析器 —— 它在 `-DNOEGL` 下**唯一**的入口来源。
/// 顺序固定：已 RTLD_GLOBAL 的 GLESv2（ANGLE）→ EGL → eglGetProcAddress。
/// ★只解析 GLES/EGL 入口，不碰 `gl*` 包装层★：包装层符号由 LWJGL 从后端本体取（名字解析面 1328 个 gl*）。
// ★GL 入口 trace（诊断）★：给 KW 解析到的 4 个查询函数套壳，打 enter/exit + 线程 id。
//   目的：1.7.10 在 `GL caps init` 之后卡死，靠“有 enter 没 exit”精确定位到具体调用。
typedef const unsigned char *(*A2PFN_glGetString)(unsigned int);
typedef const unsigned char *(*A2PFN_glGetStringi)(unsigned int, unsigned int);
typedef void               (*A2PFN_glGetIntegerv)(unsigned int, int *);
typedef unsigned int       (*A2PFN_glGetError)(void);
typedef void               (*A2PFN_glDrawElements)(unsigned int, int, unsigned int, const void *);
typedef void               (*A2PFN_glDrawArrays)(unsigned int, int, int);
static A2PFN_glGetString  gRealGLGetString  = NULL;
static A2PFN_glGetStringi gRealGLGetStringi = NULL;
static A2PFN_glGetIntegerv gRealGLGetIntegerv = NULL;
static A2PFN_glGetError   gRealGLGetError   = NULL;
static A2PFN_glDrawElements gRealGLDrawElements = NULL;
static A2PFN_glDrawArrays   gRealGLDrawArrays   = NULL;

// ★2026-12-05 lastlog-139★ KW 的 FPE 把 glDrawArrays 拆成 glDrawElements(mode=GL_TRIANGLES,
//   count=6, type=GL_UNSIGNED_SHORT, indices=<客户端堆指针>)。ANGLE ES3 在
//   GL_ELEMENT_ARRAY_BUFFER 已绑定时会把该指针当偏移量 ⇒ GL_INVALID_OPERATION(0x502)，
//   每帧 draw 全部失败 ⇒ 黑屏。这里在客户端索引指针明显是堆地址时，先把索引上传到
//   一个内部 EBO，再用 offset=0 调真正的 ANGLE glDrawElements；画完恢复原 EBO 绑定。
typedef void (*A2PFN_glGenBuffers)(int, unsigned *);
typedef void (*A2PFN_glBindBuffer)(unsigned, unsigned);
typedef void (*A2PFN_glBufferData)(unsigned, long, const void *, unsigned);
typedef void (*A2PFN_glVertexAttribPointer)(unsigned, int, unsigned, unsigned char, int, const void *);
typedef void (*A2PFN_glVertexAttribIPointer)(unsigned, int, unsigned, int, const void *);
static A2PFN_glGenBuffers   gA2EboGen  = NULL;
static A2PFN_glBindBuffer   gA2EboBind = NULL;
static A2PFN_glBufferData   gA2EboData = NULL;
static A2PFN_glGetIntegerv  gA2EboQuery = NULL;
static A2PFN_glDrawElements gA2AngleDrawElements = NULL;
static A2PFN_glVertexAttribPointer  gA2VAPointer  = NULL;
static A2PFN_glVertexAttribIPointer gA2VAIPointer = NULL;
static unsigned             gA2EboName  = 0;
static int                  gA2EboLogCount = 0;
static int                  gA2VALogCount = 0;

/// ★2026-12-05 lastlog-136★ 1282 来源追踪：记录最近一次 draw 的描述，
/// glGetError 返回非零时把「err + last call」一起打出来（只打前 8 次）。
static char                 gA2LastGLDesc[160] = "(none)";
static volatile int32_t     gA2GLErrLogBudget  = 8;
static volatile int32_t   gGLTraceCalls     = 0;
static volatile int32_t   gKryptonGLES1Rejected = 0;
static volatile int32_t   gKryptonResolveLogCount = 0;

#define A2_GL_TRACE_MAX_CALLS 400   // 只在开头疯狂阶段打日志，避免刷爆

// ★2026-12-05 lastlog-149★ ANGLE KHR_debug：直接拿驱动对 1282 的具体原因。
//   只打印 GL_DEBUG_TYPE_ERROR（0x824C）；上限 1,000,000 条，不截断（用户要求全量）。
typedef void (*A2PFN_glDebugMessageCallbackKHR)(
    void (*)(unsigned, unsigned, unsigned, unsigned, int, const char *, const void *),
    const void *);
static volatile int32_t gA2GLDebugCount = 0;
static void a2_gl_debug_message_cb(unsigned source, unsigned type, unsigned id,
                                   unsigned severity, int length,
                                   const char *message, const void *userParam) {
    (void)userParam;
    if (type != 0x824C) return;                 // GL_DEBUG_TYPE_ERROR
    char buf[512];
    int len = (length > 0 && length < (int)sizeof(buf)) ? length : (int)sizeof(buf) - 1;
    if (message != NULL) {
        memcpy(buf, message, (size_t)len);
        buf[len] = '\0';
    } else {
        buf[0] = '\0';
    }
    // ★2026-12-05 lastlog-154★ 不截断、不过滤：上限 1,000,000，所有错误原样落日志。
    int n = __sync_fetch_and_add(&gA2GLDebugCount, 1);
    if (n >= 1000000) return;
    a2_log_f(@"[A2-GL-DEBUG] source=0x%x type=0x%x id=%u severity=0x%x msg=%s",
             source, type, id, severity, buf);
}

// ★2026-12-05 lastlog-150★ 纹理参数过滤（桌面 GL → ES 的差异层）。
//   ANGLE 实测：
//     · GL_TEXTURE_LOD_BIAS(0x8501) / MIN_LOD / MAX_LOD ⇒ 1280/1282
//     · GL_CLAMP(0x2900) / CLAMP_TO_BORDER / MIRROR_CLAMP_TO_EDGE ⇒ 1280
//   这些是 gl4es 从桌面 GL 带过来的状态，ES 没有对应项；直接丢弃/翻译，
//   否则每次 glGetError 都会把它们当成“draw 失败”，并把 1282 一路带到 Post render。
typedef void (*A2PFN_glTexParameterf)(unsigned, unsigned, float);
typedef void (*A2PFN_glTexParameteri)(unsigned, unsigned, int);
typedef void (*A2PFN_glTexParameterfv)(unsigned, unsigned, const float *);
typedef void (*A2PFN_glTexParameteriv)(unsigned, unsigned, const int *);
static A2PFN_glTexParameterf  gRealTexParameterf  = NULL;
static A2PFN_glTexParameteri  gRealTexParameteri  = NULL;
static A2PFN_glTexParameterfv gRealTexParameterfv = NULL;
static A2PFN_glTexParameteriv gRealTexParameteriv = NULL;
static volatile int32_t gA2TexParamFilterCount = 0;

static BOOL a2_tex_pname_ignored(unsigned pname) {
    return pname == 0x8501 ||   // GL_TEXTURE_LOD_BIAS
           pname == 0x813A ||   // GL_TEXTURE_MIN_LOD
           pname == 0x813B ||   // GL_TEXTURE_MAX_LOD
           pname == 0x1004 ||   // GL_TEXTURE_BORDER_COLOR
           pname == 0x8066 ||   // GL_TEXTURE_PRIORITY
           pname == 0x8191;     // GL_GENERATE_MIPMAP
}
static BOOL a2_tex_wrap_pname(unsigned pname) {
    return pname == 0x2802 || pname == 0x2803 || pname == 0x8072; // WRAP_S/T/R
}
static unsigned a2_tex_wrap_fix(unsigned p) {
    if (p == 0x2900 || p == 0x812D || p == 0x8743) return 0x812F; // ⇒ CLAMP_TO_EDGE
    return p;
}
static void a2_tex_param_log(const char *fn, unsigned pname, unsigned param) {
    int n = __sync_fetch_and_add(&gA2TexParamFilterCount, 1);
    if (n < 8) {
        a2_log_criterion(@"[A2-GL-TEXP] %s pname=0x%x param=0x%x ⇒ 丢弃/翻译", fn, pname, param);
    }
}
static void a2_trace_glTexParameterf(unsigned target, unsigned pname, float param) {
    if (a2_tex_pname_ignored(pname)) { a2_tex_param_log("glTexParameterf", pname, (unsigned)param); return; }
    float out = param;
    if (a2_tex_wrap_pname(pname)) {
        unsigned fixed = a2_tex_wrap_fix((unsigned)param);
        if (fixed != (unsigned)param) { out = (float)fixed; a2_tex_param_log("glTexParameterf", pname, fixed); }
    }
    if (gRealTexParameterf != NULL) gRealTexParameterf(target, pname, out);
}
static void a2_trace_glTexParameteri(unsigned target, unsigned pname, int param) {
    if (a2_tex_pname_ignored(pname)) { a2_tex_param_log("glTexParameteri", pname, (unsigned)param); return; }
    int out = param;
    if (a2_tex_wrap_pname(pname)) {
        unsigned fixed = a2_tex_wrap_fix((unsigned)param);
        if (fixed != (unsigned)param) { out = (int)fixed; a2_tex_param_log("glTexParameteri", pname, fixed); }
    }
    if (gRealTexParameteri != NULL) gRealTexParameteri(target, pname, out);
}
static void a2_trace_glTexParameterfv(unsigned target, unsigned pname, const float *params) {
    if (a2_tex_pname_ignored(pname)) { a2_tex_param_log("glTexParameterfv", pname, 0); return; }
    if (a2_tex_wrap_pname(pname)) {
        float v = (params != NULL) ? params[0] : 0.0f;
        unsigned fixed = a2_tex_wrap_fix((unsigned)v);
        if (fixed != (unsigned)v) { v = (float)fixed; a2_tex_param_log("glTexParameterfv", pname, fixed); }
        if (gRealTexParameterfv != NULL) gRealTexParameterfv(target, pname, &v);
        return;
    }
    if (gRealTexParameterfv != NULL) gRealTexParameterfv(target, pname, params);
}
static void a2_trace_glTexParameteriv(unsigned target, unsigned pname, const int *params) {
    if (a2_tex_pname_ignored(pname)) { a2_tex_param_log("glTexParameteriv", pname, 0); return; }
    if (a2_tex_wrap_pname(pname)) {
        int v = (params != NULL) ? params[0] : 0;
        unsigned fixed = a2_tex_wrap_fix((unsigned)v);
        if (fixed != (unsigned)v) { v = (int)fixed; a2_tex_param_log("glTexParameteriv", pname, fixed); }
        if (gRealTexParameteriv != NULL) gRealTexParameteriv(target, pname, &v);
        return;
    }
    if (gRealTexParameteriv != NULL) gRealTexParameteriv(target, pname, params);
}

// ★2026-12-05 lastlog-151★ glTexImage2D 的 mip level 守卫。
//   ANGLE 的 kInvalidMipLevel = "Level of detail outside of range."：
//     level <= log2(max(baseWidth, baseHeight))
//   KW/gl4es 在处理 NPOT/自动 mipmap 时会多发一级（例如 1024x512 发到 level 11），
//   ANGLE 直接 1282。这里按纹理对象记录 level 0 的 base 尺寸，超界的 level 丢弃。
#define A2_TEX_TRACK_N 1024
static unsigned gA2TexTrackId[A2_TEX_TRACK_N];
static int      gA2TexTrackW[A2_TEX_TRACK_N];
static int      gA2TexTrackH[A2_TEX_TRACK_N];
static int      gA2TexTrackValid[A2_TEX_TRACK_N];
static volatile int32_t gA2TexImageSkipLog = 0;
typedef void (*A2PFN_glTexImage2D)(unsigned, int, int, int, int, int, unsigned, unsigned, const void *);
static A2PFN_glTexImage2D gRealTexImage2D = NULL;

static int a2_tex_max_level(int w, int h) {
    int lvl = 0;
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    while (w > 1 || h > 1) {
        w >>= 1; h >>= 1;
        if (w < 1) w = 1;
        if (h < 1) h = 1;
        lvl++;
    }
    return lvl;
}
static void a2_trace_glTexImage2D(unsigned target, int level, int internalformat,
                                  int width, int height, int border, unsigned format,
                                  unsigned type, const void *pixels) {
    int tex = 0;
    const unsigned bindPname = (target == 0x8513 || (target >= 0x8515 && target <= 0x851A))
        ? 0x8514u   // GL_TEXTURE_BINDING_CUBE_MAP
        : 0x8069u;  // GL_TEXTURE_BINDING_2D
    if (gGLGetIntegerv != NULL) gGLGetIntegerv(bindPname, &tex);
    const unsigned idx = (unsigned)tex & (A2_TEX_TRACK_N - 1);
    if (tex != 0 && gGLGetIntegerv != NULL) {
        if (level == 0) {
            gA2TexTrackId[idx] = (unsigned)tex;
            gA2TexTrackW[idx] = width;
            gA2TexTrackH[idx] = height;
            gA2TexTrackValid[idx] = 1;
        } else if (gA2TexTrackId[idx] == (unsigned)tex && gA2TexTrackValid[idx]) {
            const int maxLvl = a2_tex_max_level(gA2TexTrackW[idx], gA2TexTrackH[idx]);
            if (level > maxLvl) {
                int n = __sync_fetch_and_add(&gA2TexImageSkipLog, 1);
                if (n < 8) {
                    a2_log_criterion(@"[A2-GL-TEXIMG] 丢弃越界 mip：tex=%d level=%d base=%dx%d max=%d target=0x%x",
                                     tex, level, gA2TexTrackW[idx], gA2TexTrackH[idx], maxLvl, target);
                }
                return;
            }
        }
    }
    if (gRealTexImage2D != NULL) {
        gRealTexImage2D(target, level, internalformat, width, height, border, format, type, pixels);
    }
}

// ★2026-12-05 lastlog-153★ glTexSubImage2D 的 mip level 守卫（同一份 base 记录）。
typedef void (*A2PFN_glTexSubImage2D)(unsigned, int, int, int, int, int, unsigned, unsigned, const void *);
static A2PFN_glTexSubImage2D gRealTexSubImage2D = NULL;
static void a2_trace_glTexSubImage2D(unsigned target, int level, int xoffset, int yoffset,
                                     int width, int height, unsigned format, unsigned type,
                                     const void *pixels) {
    int tex = 0;
    const unsigned bindPname = (target == 0x8513 || (target >= 0x8515 && target <= 0x851A))
        ? 0x8514u : 0x8069u;
    if (gGLGetIntegerv != NULL) gGLGetIntegerv(bindPname, &tex);
    if (tex != 0 && gGLGetIntegerv != NULL) {
        const unsigned idx = (unsigned)tex & (A2_TEX_TRACK_N - 1);
        if (gA2TexTrackId[idx] == (unsigned)tex && gA2TexTrackValid[idx]) {
            const int maxLvl = a2_tex_max_level(gA2TexTrackW[idx], gA2TexTrackH[idx]);
            if (level > maxLvl) {
                int n = __sync_fetch_and_add(&gA2TexImageSkipLog, 1);
                if (n < 8) {
                    a2_log_criterion(@"[A2-GL-TEXIMG] 丢弃越界 sub-mip：tex=%d level=%d base=%dx%d max=%d target=0x%x",
                                     tex, level, gA2TexTrackW[idx], gA2TexTrackH[idx], maxLvl, target);
                }
                return;
            }
        }
    }
    if (gRealTexSubImage2D != NULL) {
        gRealTexSubImage2D(target, level, xoffset, yoffset, width, height, format, type, pixels);
    }
}

// ★2026-12-05 lastlog-152★ 点→像素 viewport/scissor 修正（老 Air Task55 的等价层）。
//   真机：drawable=2622x1206，但游戏 glViewport=0,0 874x402（点尺寸）⇒ 只画左下 1/3。
//   当请求尺寸正好等于宿主窗口点尺寸时，按 contentsScale 放大到像素尺寸。
static A2PFN_glViewport gRealGLViewport = NULL;
static A2PFN_glScissor  gRealGLScissor  = NULL;
static volatile int32_t gA2VPScaleLog = 0;
static volatile int32_t gA2VPStretchLog = 0;
static volatile int32_t gA2VPScaleScissorLog = 0;
static int gA2VPStretch = -1;
static int gA2VPReqW = 0, gA2VPReqH = 0;
static int a2_vp_stretch_enabled(void) {
    if (gA2VPStretch < 0) {
        const char *v = getenv("A2_GL_VP_STRETCH");
        gA2VPStretch = (v != NULL && v[0] != '\0' && strcmp(v, "0") != 0) ? 1 : 0;
    }
    return gA2VPStretch;
}
static void a2_gl_vp_fix(int *x, int *y, int *w, int *h, const char *fn, int isScissor) {
    if (*w <= 0 || *h <= 0) return;
    if (gWidthPixels <= 0 || gHeightPixels <= 0 || gWidthPoints <= 0 || gHeightPoints <= 0) return;

    // 记录游戏最后一次整屏 viewport 的坐标系（1.6.4 是 854x480）。
    if (!isScissor && a2_vp_stretch_enabled()) {
        gA2VPReqW = *w;
        gA2VPReqH = *h;
    }

    // ★1.6.4★ 它按 DisplayMode(854x480) 设 viewport/scissor，而 drawable 是 2622x1206。
    //   854/2622 与 480/1206 不是同一比例，原“整数倍”分支不会命中。
    if (a2_vp_stretch_enabled() && *x == 0 && *y == 0 &&
        *w <= gWidthPixels && *h <= gHeightPixels &&
        (*w < gWidthPixels || *h < gHeightPixels)) {
        if (!isScissor) {
            int n = __sync_fetch_and_add(&gA2VPStretchLog, 1);
            if (n < 8) {
                a2_log_f(@"[A2-GL-VP] %s %d,%d %dx%d ⇒ 0,0 %dx%d（1.6.4 整屏拉伸）",
                         fn, *x, *y, *w, *h, gWidthPixels, gHeightPixels);
            }
            *x = 0; *y = 0; *w = gWidthPixels; *h = gHeightPixels;
            return;
        }
        // scissor：按最后一次 viewport 请求的比例缩放；只处理“旧坐标系内”的矩形，
        // 已经是像素坐标的大矩形不碰。
        if (gA2VPReqW > 0 && gA2VPReqH > 0 &&
            *x <= gA2VPReqW && *y <= gA2VPReqH &&
            *w <= gA2VPReqW && *h <= gA2VPReqH) {
            double sx = (double) gWidthPixels / (double) gA2VPReqW;
            double sy = (double) gHeightPixels / (double) gA2VPReqH;
            int nx = (int) (*x * sx + 0.5), ny = (int) (*y * sy + 0.5);
            int nw = (int) (*w * sx + 0.5), nh = (int) (*h * sy + 0.5);
            int n = __sync_fetch_and_add(&gA2VPScaleScissorLog, 1);
            if (n < 8) {
                a2_log_f(@"[A2-GL-VP] %s %d,%d %dx%d ⇒ %d,%d %dx%d（scissor 随 viewport 缩放 %.2fx%.2f）",
                         fn, *x, *y, *w, *h, nx, ny, nw, nh, sx, sy);
            }
            *x = nx; *y = ny; *w = nw; *h = nh;
            return;
        }
    }

    if (*w != gWidthPoints || *h != gHeightPoints) return;
    const int sx = gWidthPixels / gWidthPoints;
    const int sy = gHeightPixels / gHeightPoints;
    const int nx = *x * sx, ny = *y * sy;
    const int nw = gWidthPixels, nh = gHeightPixels;
    int n = __sync_fetch_and_add(&gA2VPScaleLog, 1);
    if (n < 8) {
        a2_log_f(@"[A2-GL-VP] %s %d,%d %dx%d ⇒ %d,%d %dx%d（点→像素，scale=%dx%d）",
                 fn, *x, *y, *w, *h, nx, ny, nw, nh, sx, sy);
    }
    *x = nx; *y = ny; *w = nw; *h = nh;
}
static void a2_trace_glViewport(int x, int y, int w, int h) {
    a2_gl_vp_fix(&x, &y, &w, &h, "glViewport", 0);
    if (gRealGLViewport != NULL) gRealGLViewport(x, y, w, h);
}
static void a2_trace_glScissor(int x, int y, int w, int h) {
    a2_gl_vp_fix(&x, &y, &w, &h, "glScissor", 1);
    if (gRealGLScissor != NULL) gRealGLScissor(x, y, w, h);
}

// ★1.6.4 viewport-only（JNI 入口）★
//   只被 a2_gl2_jni_bind.m 的 A2_GL_VP_BIND 调用；用桥已解析好的 gRealGL* 指针，
//   避免首帧前重新解析到系统 GLES（无当前上下文）⇒ 全黑。
void a2_gl_bridge_apply_viewport(int x, int y, int w, int h) {
    a2_gl_vp_fix(&x, &y, &w, &h, "glViewport(JNI)", 0);
    if (gRealGLViewport != NULL) gRealGLViewport(x, y, w, h);
}
void a2_gl_bridge_apply_scissor(int x, int y, int w, int h) {
    a2_gl_vp_fix(&x, &y, &w, &h, "glScissor(JNI)", 1);
    if (gRealGLScissor != NULL) gRealGLScissor(x, y, w, h);
}

// ★2026-12-05 lastlog-156★ ES3.1 上下文被 ANGLE 拒绝（eglError=0x3004）⇒ 只能降级。
//   ANGLE 的 kES31Required 只对应 glGetProgramResourceLocationIndex：
//   该函数在 ES3.0 上下文里必然 1282。按规范返回 -1（未找到），调用方自行回退。
static int a2_stub_program_resource_location_index(unsigned program, unsigned interface,
                                                   const char *name) {
    (void)program; (void)interface; (void)name;
    static int logged = 0;
    if (!logged) {
        logged = 1;
        a2_log_criterion(@"[A2-GL-31] glGetProgramResourceLocationIndex -> -1"
                         @"（ES3.0 上下文不支持 ES3.1 program resource，按未找到降级）");
    }
    return -1;
}

// ★2026-12-05 lastlog-157★ ES3.1-only 入口统一降级（ES3.0 上下文必然 1282）。
//   这些在 1.12.2/KW 里要么是同步提示（memoryBarrier），要么是 compute/image
//   路径（1.12.2 不用）；no-op + 首次名字日志，下一份日志即可确认是谁在调。
static void a2_gl31_log_once(const char *name) {
    static char seen[8][40];
    static int n = 0;
    for (int i = 0; i < n; i++) if (strcmp(seen[i], name) == 0) return;
    if (n >= 8) return;
    strncpy(seen[n], name, 39); seen[n][39] = '\0'; n++;
    a2_log_criterion(@"[A2-GL-31] %s -> no-op（ES3.0 上下文不支持 ES3.1）", name);
}
static void a2_stub_memory_barrier(unsigned barriers) {
    a2_gl31_log_once("glMemoryBarrier"); (void)barriers;
}
static void a2_stub_memory_barrier_by_region(unsigned barriers) {
    a2_gl31_log_once("glMemoryBarrierByRegion"); (void)barriers;
}
static void a2_stub_bind_image_texture(unsigned unit, unsigned texture, int level,
                                       unsigned char layered, int layer,
                                       unsigned access, unsigned format) {
    a2_gl31_log_once("glBindImageTexture");
    (void)unit; (void)texture; (void)level; (void)layered; (void)layer;
    (void)access; (void)format;
}
static void a2_stub_dispatch_compute(unsigned x, unsigned y, unsigned z) {
    a2_gl31_log_once("glDispatchCompute"); (void)x; (void)y; (void)z;
}
static void a2_stub_dispatch_compute_indirect(long indirect) {
    a2_gl31_log_once("glDispatchComputeIndirect"); (void)indirect;
}
static void a2_stub_shader_storage_block_binding(unsigned program, unsigned storageBlock,
                                                 unsigned binding) {
    a2_gl31_log_once("glShaderStorageBlockBinding");
    (void)program; (void)storageBlock; (void)binding;
}
static void *a2_gl31_stub_lookup(const char *name) {
    if (strcmp(name, "glMemoryBarrier") == 0) return (void *)a2_stub_memory_barrier;
    if (strcmp(name, "glMemoryBarrierByRegion") == 0) return (void *)a2_stub_memory_barrier_by_region;
    if (strcmp(name, "glBindImageTexture") == 0) return (void *)a2_stub_bind_image_texture;
    if (strcmp(name, "glDispatchCompute") == 0) return (void *)a2_stub_dispatch_compute;
    if (strcmp(name, "glDispatchComputeIndirect") == 0) return (void *)a2_stub_dispatch_compute_indirect;
    if (strcmp(name, "glShaderStorageBlockBinding") == 0) return (void *)a2_stub_shader_storage_block_binding;
    if (strcmp(name, "glGetProgramResourceLocationIndex") == 0 ||
        strcmp(name, "glGetProgramResourceLocationIndexEXT") == 0) {
        return (void *)a2_stub_program_resource_location_index;
    }
    return NULL;
}

static const unsigned char *a2_trace_glGetString(unsigned int name) {
    int n = __sync_fetch_and_add(&gGLTraceCalls, 1);
    if (n < A2_GL_TRACE_MAX_CALLS)
        a2_log_f(@"[A2-GL-TRACE] -> enter glGetString(0x%x) tid=%p", name, (void *)pthread_self());
    const unsigned char *r = (gRealGLGetString != NULL) ? gRealGLGetString(name) : NULL;
    if (n < A2_GL_TRACE_MAX_CALLS)
        a2_log_f(@"[A2-GL-TRACE] <- exit  glGetString(0x%x) = %s", name, r ? (const char *)r : "(null)");
    return r;
}

static const unsigned char *a2_trace_glGetStringi(unsigned int name, unsigned int index) {
    int n = __sync_fetch_and_add(&gGLTraceCalls, 1);
    if (n < A2_GL_TRACE_MAX_CALLS)
        a2_log_f(@"[A2-GL-TRACE] -> enter glGetStringi(0x%x, %u) tid=%p", name, index, (void *)pthread_self());
    const unsigned char *r = (gRealGLGetStringi != NULL) ? gRealGLGetStringi(name, index) : NULL;
    if (n < A2_GL_TRACE_MAX_CALLS)
        a2_log_f(@"[A2-GL-TRACE] <- exit  glGetStringi(0x%x, %u) = %s", name, index, r ? (const char *)r : "(null)");
    return r;
}

static void a2_trace_glGetIntegerv(unsigned int pname, int *data) {
    int n = __sync_fetch_and_add(&gGLTraceCalls, 1);
    if (n < A2_GL_TRACE_MAX_CALLS)
        a2_log_f(@"[A2-GL-TRACE] -> enter glGetIntegerv(0x%x) tid=%p", pname, (void *)pthread_self());
    if (gRealGLGetIntegerv != NULL) gRealGLGetIntegerv(pname, data);
    if (n < A2_GL_TRACE_MAX_CALLS)
        a2_log_f(@"[A2-GL-TRACE] <- exit  glGetIntegerv(0x%x) = %d", pname, (data != NULL) ? *data : -1);
}

// ★2026-12-05 lastlog-161★ 黑屏判据：KW 到底有没有把 draw 发下来。
//   只计数，不改参数/不做 EBO 转换（保持 raw 路径逐字节不变）。
static volatile unsigned long gA2CountDrawElements = 0;
static volatile unsigned long gA2CountDrawArrays   = 0;
static volatile unsigned long gA2CountClear        = 0;
static A2PFN_glDrawElements gA2CountDrawElementsReal = NULL;
static A2PFN_glDrawArrays   gA2CountDrawArraysReal   = NULL;
static A2PFN_glClear        gA2CountClearReal        = NULL;

static void a2_count_glDrawElements(unsigned int mode, int count,
                                    unsigned int type, const void *indices) {
    __sync_fetch_and_add(&gA2CountDrawElements, 1);
    if (gA2CountDrawElementsReal != NULL)
        gA2CountDrawElementsReal(mode, count, type, indices);
}
static void a2_count_glDrawArrays(unsigned int mode, int first, int count) {
    __sync_fetch_and_add(&gA2CountDrawArrays, 1);
    if (gA2CountDrawArraysReal != NULL)
        gA2CountDrawArraysReal(mode, first, count);
}
static void a2_count_glClear(unsigned int mask) {
    __sync_fetch_and_add(&gA2CountClear, 1);
    if (gA2CountClearReal != NULL) gA2CountClearReal(mask);
}

// ★2026-12-05 lastlog-163★ 纹理上传取证：只读 pixels，不改参数。
//   读回全黑但 alpha 有值 ⇒ 先确认游戏传上来的纹理数据本身是不是全 0，
//   以及 internalformat/format/type 是否被 KW 转成了 alpha-only。
static A2PFN_glTexImage2D gA2TexProbeReal = NULL;
static volatile int gA2TexProbeCount = 0;
static void a2_probe_glTexImage2D(unsigned target, int level, int internalformat,
                                  int width, int height, int border, unsigned format,
                                  unsigned type, const void *pixels) {
    if (level == 0 && gA2TexProbeCount < 12) {
        int n = __sync_fetch_and_add(&gA2TexProbeCount, 1);
        unsigned long long sum = 0;
        int nonzero = 0, sampled = 0;
        if (pixels != NULL) {
            const unsigned char *p = (const unsigned char *)pixels;
            const int cap = 1024;
            for (int i = 0; i < cap; i++) {
                unsigned char b = p[i];
                sum += b;
                if (b != 0) nonzero++;
                sampled++;
            }
        }
        a2_log_criterion(@"[A2-GL-TEX] #%d tgt=0x%x lvl=%d ifmt=0x%x %dx%d fmt=0x%x type=0x%x "
                         @"pixels=%p sum=%llu nz=%d/%d",
                         n, target, level, internalformat, width, height, format, type,
                         pixels, sum, nonzero, sampled);
    }
    if (gA2TexProbeReal != NULL) {
        gA2TexProbeReal(target, level, internalformat, width, height, border,
                        format, type, pixels);
    }
}

// ★2026-12-05 lastlog-164★ 真正的像素数据走 glTexSubImage2D：
//   glTexImage2D(..., pixels=NULL) 只是分配；这里才是游戏传上来的内容。
static A2PFN_glTexSubImage2D gA2SubTexProbeReal = NULL;
static volatile int gA2SubTexProbeCount = 0;
static void a2_probe_glTexSubImage2D(unsigned target, int level, int xoffset, int yoffset,
                                     int width, int height, unsigned format, unsigned type,
                                     const void *pixels) {
    if (level == 0 && gA2SubTexProbeCount < 16) {
        int n = __sync_fetch_and_add(&gA2SubTexProbeCount, 1);
        unsigned long long sum = 0;
        int nonzero = 0, sampled = 0;
        if (pixels != NULL) {
            const unsigned char *p = (const unsigned char *)pixels;
            const int cap = 1024;
            for (int i = 0; i < cap; i++) {
                unsigned char b = p[i];
                sum += b;
                if (b != 0) nonzero++;
                sampled++;
            }
        }
        a2_log_criterion(@"[A2-GL-TEXSUB] #%d tgt=0x%x lvl=%d %dx%d @%d,%d fmt=0x%x type=0x%x "
                         @"pixels=%p sum=%llu nz=%d/%d",
                         n, target, level, width, height, xoffset, yoffset, format, type,
                         pixels, sum, nonzero, sampled);
    }
    if (gA2SubTexProbeReal != NULL) {
        gA2SubTexProbeReal(target, level, xoffset, yoffset, width, height,
                           format, type, pixels);
    }
}

/// ★2026-12-05 lastlog-136★ draw trace：不消费错误，只记录最近一次调用的
/// 参数；真正的 `glGetError` 在下面统一打印 err+last。用于定位每帧 1282。
static void a2_trace_glDrawElements(unsigned int mode, int count,
                                    unsigned int type, const void *indices) {
    snprintf(gA2LastGLDesc, sizeof(gA2LastGLDesc),
             "glDrawElements(mode=0x%x count=%d type=0x%x indices=%p)",
             mode, count, type, indices);
    if (gA2AngleDrawElements == NULL && gGlesHandle != NULL)
        gA2AngleDrawElements = (A2PFN_glDrawElements)dlsym(gGlesHandle, "glDrawElements");
    A2PFN_glDrawElements draw = (gA2AngleDrawElements != NULL)
        ? gA2AngleDrawElements : gRealGLDrawElements;
    if (draw == NULL) return;

    // 客户端索引（堆地址）⇒ 先上传到内部 EBO，再以 offset=0 绘制。
    // VBO 偏移通常很小；这里用 >256MB 作为「明显是客户端指针」的判据。
    const uintptr_t ip = (uintptr_t)indices;
    const BOOL clientIndices = (ip > 0x10000000u) && (count > 0) &&
        (type == 0x1401 || type == 0x1403 || type == 0x1405);
    if (clientIndices && gGlesHandle != NULL) {
        if (gA2EboGen == NULL) {
            gA2EboGen   = (A2PFN_glGenBuffers)dlsym(gGlesHandle, "glGenBuffers");
            gA2EboBind  = (A2PFN_glBindBuffer)dlsym(gGlesHandle, "glBindBuffer");
            gA2EboData  = (A2PFN_glBufferData)dlsym(gGlesHandle, "glBufferData");
            gA2EboQuery = (A2PFN_glGetIntegerv)dlsym(gGlesHandle, "glGetIntegerv");
        }
        if (gA2EboGen != NULL && gA2EboBind != NULL && gA2EboData != NULL) {
            if (gA2EboName == 0) gA2EboGen(1, &gA2EboName);
            if (gA2EboName != 0) {
                int prev = 0;
                if (gA2EboQuery != NULL) gA2EboQuery(0x8895, &prev); // ELEMENT_ARRAY_BUFFER_BINDING
                const size_t isz = (type == 0x1401) ? 1 : ((type == 0x1403) ? 2 : 4);
                if (gA2EboLogCount < 4) {
                    gA2EboLogCount++;
                    a2_log_criterion(@"[A2-GL-EBO] 客户端索引转 EBO：ptr=%p count=%d type=0x%x "
                                     @"real=%p angle=%p ebo=%u prev=%d",
                                     indices, count, type, (void *)gRealGLDrawElements,
                                     (void *)gA2AngleDrawElements, gA2EboName, prev);
                }
                gA2EboBind(0x8893, gA2EboName); // GL_ELEMENT_ARRAY_BUFFER
                gA2EboData(0x8893, (long)((size_t)count * isz), indices, 0x88E0); // STREAM_DRAW
                draw(mode, count, type, (const void *)0);
                gA2EboBind(0x8893, (unsigned)prev);
                return;
            }
        }
    }
    draw(mode, count, type, indices);
}

static void a2_trace_glDrawArrays(unsigned int mode, int first, int count) {
    snprintf(gA2LastGLDesc, sizeof(gA2LastGLDesc),
             "glDrawArrays(mode=0x%x first=%d count=%d)", mode, first, count);
    if (gRealGLDrawArrays != NULL) gRealGLDrawArrays(mode, first, count);
}

/// ★2026-12-05 lastlog-141★ 客户端顶点属性：
///   KW 的 FPE 用 glVertexAttribPointer 传客户端堆指针；若此时 ARRAY_BUFFER
///   仍有绑定，ANGLE ES3 会把指针当偏移量 ⇒ draw 校验 0x500/0x502（即使索引
///   已经转成 EBO 也救不回来）。这里在指针明显是堆地址时临时 bind 0，
///   让 ANGLE 记录为客户端数组，调用完恢复原 ARRAY_BUFFER。
static void a2_resolve_va_buffer_funcs(void) {
    if (gGlesHandle == NULL) return;
    if (gA2EboBind == NULL)  gA2EboBind  = (A2PFN_glBindBuffer)dlsym(gGlesHandle, "glBindBuffer");
    if (gA2EboQuery == NULL) gA2EboQuery = (A2PFN_glGetIntegerv)dlsym(gGlesHandle, "glGetIntegerv");
}

static void a2_trace_glVertexAttribPointer(unsigned index, int size, unsigned type,
                                           unsigned char normalized, int stride,
                                           const void *pointer) {
    if (gA2VAPointer == NULL) return;
    a2_resolve_va_buffer_funcs();
    int prev = 0;
    if (gA2EboQuery != NULL) gA2EboQuery(0x8894, &prev); // GL_ARRAY_BUFFER_BINDING
    if (gA2VALogCount < 8) {
        gA2VALogCount++;
        a2_log_criterion(@"[A2-GL-VA] call index=%u size=%d type=0x%x norm=%u stride=%d "
                         @"ptr=%p buf=%d", index, size, type, (unsigned)normalized,
                         stride, pointer, prev);
    }
    const BOOL client = ((uintptr_t)pointer > 0x10000000u) && (prev != 0);
    if (client && gA2EboBind != NULL) {
        gA2EboBind(0x8892, 0); // GL_ARRAY_BUFFER
        gA2VAPointer(index, size, type, normalized, stride, pointer);
        gA2EboBind(0x8892, (unsigned)prev);
        return;
    }
    gA2VAPointer(index, size, type, normalized, stride, pointer);
}

static void a2_trace_glVertexAttribIPointer(unsigned index, int size, unsigned type,
                                            int stride, const void *pointer) {
    if (gA2VAIPointer == NULL) return;
    a2_resolve_va_buffer_funcs();
    int prev = 0;
    if (gA2EboQuery != NULL) gA2EboQuery(0x8894, &prev);
    if (gA2VALogCount < 8) {
        gA2VALogCount++;
        a2_log_criterion(@"[A2-GL-VA] int call index=%u size=%d type=0x%x stride=%d "
                         @"ptr=%p buf=%d", index, size, type, stride, pointer, prev);
    }
    const BOOL client = ((uintptr_t)pointer > 0x10000000u) && (prev != 0);
    if (client && gA2EboBind != NULL) {
        gA2EboBind(0x8892, 0);
        gA2VAIPointer(index, size, type, stride, pointer);
        gA2EboBind(0x8892, (unsigned)prev);
        return;
    }
    gA2VAIPointer(index, size, type, stride, pointer);
}

static unsigned int a2_trace_glGetError(void) {
    int n = __sync_fetch_and_add(&gGLTraceCalls, 1);
    if (n < A2_GL_TRACE_MAX_CALLS)
        a2_log_f(@"[A2-GL-TRACE] -> enter glGetError tid=%p", (void *)pthread_self());
    unsigned int e = (gRealGLGetError != NULL) ? gRealGLGetError() : 0u;
    if (e != 0) {
        int32_t budget = __sync_fetch_and_add(&gA2GLErrLogBudget, -1);
        if (budget > 0)
            a2_log_criterion(@"[A2-GL-ERR] err=0x%x last=%s", e, gA2LastGLDesc);
    }
    if (n < A2_GL_TRACE_MAX_CALLS)
        a2_log_f(@"[A2-GL-TRACE] <- exit  glGetError = 0x%x", e);
    return e;
}

// ---------------------------------------------------------------------------
// ★GLES1 固定管线「空实现桩」★ —— KW 拒绝分支的返回物（真机 lastlog-87 的修因）
// ---------------------------------------------------------------------------
//  证据链：`[A2-GL-PTR] glLoadMatrixf: KW=0x127622e08 ANGLE=0x1281b2a28 resolver=0x0`
//    ⇒ ① KW 与 ANGLE 的地址不同（不是全局符号抢先命中）；
//      ② 我们的解析器确实拒绝了（返回 NULL）；
//      ③ 崩溃却仍落在 ANGLE 的 `gl::GLES1State::loadMatrix`。
//    ⇒ MC 拿到的既不是 KW 也不是我们 ⇒ KW 在拿到 NULL 后**回落到宿主 eglGetProcAddress**
//      （= ANGLE 的 libEGL），把 ANGLE 的 GLES1 入口又拿了回去。
//  修法：拒绝时不再给 NULL，改给**我们自己的空实现**（非空指针 ⇒ KW 不再去问 EGL）。
//        KW 的固定管线本来就由它自带的 FPE 负责（老 Air 的行为），宿主侧这些入口纯属冗余。
//  签名：逐条按 Khronos GLES1 公开原型声明 —— **不能**用统一的无参转调顶替
//        （调用方按真实原型摆参数寄存器/栈，签名对不上即 UB）。这些入口**没有一个是变参**。
// ---------------------------------------------------------------------------

/// 桩调用记账（★去重：每个名字只在首次被调用时打一行★，避免逐帧刷屏）
#define A2_GL_STUB_MAX_NAMES 128
static char             gGLStubSeen[A2_GL_STUB_MAX_NAMES][40];
static int              gGLStubSeenCount = 0;
static volatile int32_t gGLStubCalls     = 0;   // 累计调用次数（判据可核对「桩确实被用上了」）
static pthread_mutex_t  gGLStubLock      = PTHREAD_MUTEX_INITIALIZER;

/// 记录一次桩调用。首见才输出判据行：`[A2-GL-STUB] <name> 被调用（KW 固定管线回落）`
/// 走 a2_log_criterion（判据行统一出口）⇒ 同时进控制台与「运行日志」页读的那份 lastlog.txt。
static void a2_gl_stub_note(const char *name) {
    __sync_fetch_and_add(&gGLStubCalls, 1);
    int firstTime = 0;
    pthread_mutex_lock(&gGLStubLock);
    int seen = 0;
    for (int i = 0; i < gGLStubSeenCount; i++) {
        if (strncmp(gGLStubSeen[i], name, 39) == 0) { seen = 1; break; }
    }
    if (!seen && gGLStubSeenCount < A2_GL_STUB_MAX_NAMES) {
        strncpy(gGLStubSeen[gGLStubSeenCount], name, 39);
        gGLStubSeen[gGLStubSeenCount][39] = '\0';
        gGLStubSeenCount++;
        firstTime = 1;
    }
    pthread_mutex_unlock(&gGLStubLock);
    if (firstTime) a2_log_criterion(@"[A2-GL-STUB] %s 被调用（KW 固定管线回落）", name);
}

// —— 桩体生成宏：每个桩只做「记账 + return」，参数只为对齐 ABI，故逐个 (void) 掉 ——
#define A2_STUB0(n) static void a2_glstub_##n(void) \
    { a2_gl_stub_note(#n); }
#define A2_STUB1(n, T1) static void a2_glstub_##n(T1 a1) \
    { (void)a1; a2_gl_stub_note(#n); }
#define A2_STUB2(n, T1, T2) static void a2_glstub_##n(T1 a1, T2 a2) \
    { (void)a1; (void)a2; a2_gl_stub_note(#n); }
#define A2_STUB3(n, T1, T2, T3) static void a2_glstub_##n(T1 a1, T2 a2, T3 a3) \
    { (void)a1; (void)a2; (void)a3; a2_gl_stub_note(#n); }
#define A2_STUB4(n, T1, T2, T3, T4) static void a2_glstub_##n(T1 a1, T2 a2, T3 a3, T4 a4) \
    { (void)a1; (void)a2; (void)a3; (void)a4; a2_gl_stub_note(#n); }
#define A2_STUB6(n, T) static void a2_glstub_##n(T a1, T a2, T a3, T a4, T a5, T a6) \
    { (void)a1; (void)a2; (void)a3; (void)a4; (void)a5; (void)a6; a2_gl_stub_note(#n); }

// —— 分量族：生成 <p>2<s>/<p>3<s>/<p>4<s> 与向量版 <p>2<s>v… （const T *）——
#define A2_STUB_FAMILY_234(p, s, T) \
    A2_STUB2(p##2##s, T, T) A2_STUB3(p##3##s, T, T, T) A2_STUB4(p##4##s, T, T, T, T) \
    A2_STUB1(p##2##s##v, const T *) A2_STUB1(p##3##s##v, const T *) A2_STUB1(p##4##s##v, const T *)
#define A2_STUB_FAMILY_34(p, s, T) \
    A2_STUB3(p##3##s, T, T, T) A2_STUB4(p##4##s, T, T, T, T) \
    A2_STUB1(p##3##s##v, const T *) A2_STUB1(p##4##s##v, const T *)

// 顶点：float/double/int/short（GLES1 允许 float 以外用「x/s/i」入口，名字不变）
A2_STUB_FAMILY_234(glVertex, f, float)
A2_STUB_FAMILY_234(glVertex, d, double)
A2_STUB_FAMILY_234(glVertex, i, int)
A2_STUB_FAMILY_234(glVertex, s, short)
// 纹理坐标：2/3/4 分量 + 1 分量
A2_STUB_FAMILY_234(glTexCoord, f, float)
A2_STUB_FAMILY_234(glTexCoord, d, double)
A2_STUB1(glTexCoord1f, float) A2_STUB1(glTexCoord1fv, const float *)
A2_STUB1(glTexCoord1d, double) A2_STUB1(glTexCoord1dv, const double *)
// 颜色：GLES1 只有 3/4 分量
A2_STUB_FAMILY_34(glColor, f, float)
A2_STUB_FAMILY_34(glColor, d, double)
A2_STUB_FAMILY_34(glColor, i, int)
A2_STUB_FAMILY_34(glColor, ub, unsigned char)
// 法线：只有 3 分量
A2_STUB3(glNormal3f, float, float, float) A2_STUB1(glNormal3fv, const float *)
A2_STUB3(glNormal3d, double, double, double) A2_STUB1(glNormal3dv, const double *)
A2_STUB3(glNormal3i, int, int, int) A2_STUB1(glNormal3iv, const int *)
A2_STUB3(glNormal3s, short, short, short) A2_STUB1(glNormal3sv, const short *)
// 光栅位置
A2_STUB_FAMILY_234(glRasterPos, f, float)
A2_STUB_FAMILY_234(glRasterPos, d, double)
// 索引（颜色表；ES1 已弃用但仍可能被索要）
A2_STUB1(glIndexf, float) A2_STUB1(glIndexfv, const float *)
A2_STUB1(glIndexd, double) A2_STUB1(glIndexdv, const double *)
A2_STUB1(glIndexi, int) A2_STUB1(glIndexiv, const int *)
A2_STUB1(glIndexs, short) A2_STUB1(glIndexsv, const short *)
A2_STUB1(glIndexub, unsigned char) A2_STUB1(glIndexubv, const unsigned char *)
// 矩阵栈 / 投影（glOrtho/glFrustum 的 GLdouble 版与 GLES1 的 f 版都在）
A2_STUB1(glMatrixMode, unsigned int)
A2_STUB0(glLoadIdentity)
A2_STUB1(glLoadMatrixf, const float *) A2_STUB1(glLoadMatrixd, const double *)
A2_STUB1(glMultMatrixf, const float *) A2_STUB1(glMultMatrixd, const double *)
A2_STUB0(glPushMatrix) A2_STUB0(glPopMatrix)
A2_STUB6(glOrtho, double) A2_STUB6(glOrthof, float)
A2_STUB6(glFrustum, double) A2_STUB6(glFrustumf, float)
// 立即模式 / 客户端状态 / 光照状态
A2_STUB1(glBegin, unsigned int) A2_STUB0(glEnd)
A2_STUB1(glEnableClientState, unsigned int) A2_STUB1(glDisableClientState, unsigned int)
A2_STUB1(glShadeModel, unsigned int)
A2_STUB2(glAlphaFunc, unsigned int, float)
A2_STUB2(glClipPlane, unsigned int, const double *)

/// ★兜底桩★：前缀命中但未逐个登记的名字（如 glVertex4sv 之外的冷门变体）。
/// GLES1 这批入口**全部**是 void 返回、只收标量/指针参数、**无变参** ⇒ `void(void)` 原型
/// 在 arm64/x86_64 上忽略参数是安全的。正常路径不应落到这里（落到了=该补登记）。
static void a2_glstub_unlisted(void) { a2_gl_stub_note("(未登记的 GLES1 入口)"); }

// —— 名字 → 桩 的表（精确匹配；前缀命中但表里没有 ⇒ 兜底桩）——
typedef struct { const char *name; void *fn; } A2GLStubEntry;
#define A2_STUB_ENTRY(n) { #n, (void *)a2_glstub_##n },
#define A2_STUB_ENTRIES_234(p, s) \
    A2_STUB_ENTRY(p##2##s) A2_STUB_ENTRY(p##3##s) A2_STUB_ENTRY(p##4##s) \
    A2_STUB_ENTRY(p##2##s##v) A2_STUB_ENTRY(p##3##s##v) A2_STUB_ENTRY(p##4##s##v)
#define A2_STUB_ENTRIES_34(p, s) \
    A2_STUB_ENTRY(p##3##s) A2_STUB_ENTRY(p##4##s) \
    A2_STUB_ENTRY(p##3##s##v) A2_STUB_ENTRY(p##4##s##v)

static const A2GLStubEntry kGLStubs[] = {
    A2_STUB_ENTRIES_234(glVertex, f) A2_STUB_ENTRIES_234(glVertex, d)
    A2_STUB_ENTRIES_234(glVertex, i) A2_STUB_ENTRIES_234(glVertex, s)
    A2_STUB_ENTRIES_234(glTexCoord, f) A2_STUB_ENTRIES_234(glTexCoord, d)
    A2_STUB_ENTRY(glTexCoord1f) A2_STUB_ENTRY(glTexCoord1fv)
    A2_STUB_ENTRY(glTexCoord1d) A2_STUB_ENTRY(glTexCoord1dv)
    A2_STUB_ENTRIES_34(glColor, f) A2_STUB_ENTRIES_34(glColor, d)
    A2_STUB_ENTRIES_34(glColor, i) A2_STUB_ENTRIES_34(glColor, ub)
    A2_STUB_ENTRY(glNormal3f) A2_STUB_ENTRY(glNormal3fv)
    A2_STUB_ENTRY(glNormal3d) A2_STUB_ENTRY(glNormal3dv)
    A2_STUB_ENTRY(glNormal3i) A2_STUB_ENTRY(glNormal3iv)
    A2_STUB_ENTRY(glNormal3s) A2_STUB_ENTRY(glNormal3sv)
    A2_STUB_ENTRIES_234(glRasterPos, f) A2_STUB_ENTRIES_234(glRasterPos, d)
    A2_STUB_ENTRY(glIndexf) A2_STUB_ENTRY(glIndexfv)
    A2_STUB_ENTRY(glIndexd) A2_STUB_ENTRY(glIndexdv)
    A2_STUB_ENTRY(glIndexi) A2_STUB_ENTRY(glIndexiv)
    A2_STUB_ENTRY(glIndexs) A2_STUB_ENTRY(glIndexsv)
    A2_STUB_ENTRY(glIndexub) A2_STUB_ENTRY(glIndexubv)
    A2_STUB_ENTRY(glMatrixMode) A2_STUB_ENTRY(glLoadIdentity)
    A2_STUB_ENTRY(glLoadMatrixf) A2_STUB_ENTRY(glLoadMatrixd)
    A2_STUB_ENTRY(glMultMatrixf) A2_STUB_ENTRY(glMultMatrixd)
    A2_STUB_ENTRY(glPushMatrix) A2_STUB_ENTRY(glPopMatrix)
    A2_STUB_ENTRY(glOrtho) A2_STUB_ENTRY(glOrthof)
    A2_STUB_ENTRY(glFrustum) A2_STUB_ENTRY(glFrustumf)
    A2_STUB_ENTRY(glBegin) A2_STUB_ENTRY(glEnd)
    A2_STUB_ENTRY(glEnableClientState) A2_STUB_ENTRY(glDisableClientState)
    A2_STUB_ENTRY(glShadeModel) A2_STUB_ENTRY(glAlphaFunc) A2_STUB_ENTRY(glClipPlane)
    { NULL, NULL }
};

/// 查桩：命中返回非空函数指针；未登记返回 NULL（调用方退到兜底桩）。
static void *a2_gl_stub_lookup(const char *name) {
    for (int i = 0; kGLStubs[i].name != NULL; i++) {
        if (strcmp(kGLStubs[i].name, name) == 0) return kGLStubs[i].fn;
    }
    return NULL;
}

static void *a2_gl_bridge_gles_getprocaddress(const char *name) {
    if (name == NULL) return NULL;
    // ★[A2-SFPEW] 契约③★：本档位下解析口也先问 SFPEW —— 谁能拿到 `gl*` 谁就是唯一口径，
    //   不允许「一部分入口来自 SFPEW、一部分来自宿主」（混用就是两条状态机）。
    //   其它档位 gSfpewTier==0 ⇒ 下面原样执行。
    if (gSfpewTier) {
        void *sfpew = a2_sfpew_host_getprocaddress(name);
        if (sfpew != NULL) return sfpew;
    }
    void *sym = NULL;
    // ★对齐老 Air `gl4es_family_boot.m:36-53`（926629869）★：
    //   KW 的解析顺序是 **eglGetProcAddress 优先**，再 dlsym(libGLESv2)，最后 dlsym(libEGL)。
    //   其它后端保持原顺序（不改变 MG/metallum 的既定链路）。
    // ★2026-12-05 lastlog-163★ 老 Air 的 gl4es 家族解析器对**所有** gl* 都是
    //   `eglGetProcAddress` 优先，再 dlsym(GLESv2)。Air2 之前只让 `_kw` 走这个顺序，
    //   `libnggl4es` 先 dlsym ⇒ 拿到的是 libGLESv2 的导出跳板而不是 EGL 的
    //   dispatch 入口。像素读回全黑、alpha 有值时，优先怀疑这一层。
    //   GLES1 拒绝仍然只对 `_kw` 生效（下面单独的 a2_gl_bridge_is_krypton 分支）。
    const BOOL a2KryptonResolver = a2_gl_bridge_is_gl4es_family();
    if (a2KryptonResolver && gEglGetProcAddress != NULL) {
        sym = gEglGetProcAddress(name);
    }
    if (sym == NULL && gGlesHandle != NULL) sym = dlsym(gGlesHandle, name);
    if (sym == NULL && gEglHandle != NULL) sym = dlsym(gEglHandle, name);
    if (sym == NULL && !a2KryptonResolver && gEglGetProcAddress != NULL) {
        sym = gEglGetProcAddress(name);
    }
    if (sym == NULL) return NULL;

    // ★2026-12-05 lastlog-161★ 只计数、不改行为的三个入口。
    //   必须在 raw 名单之前：否则 glDrawElements/glDrawArrays 直接返回 ANGLE，
    //   这里就永远看不到游戏到底有没有 draw。
    if (a2_gl_bridge_is_gl4es_family() && a2_gl_diag_enabled()) {
        if (strcmp(name, "glDrawElements") == 0) {
            gA2CountDrawElementsReal = (A2PFN_glDrawElements)sym;
            return (void *)a2_count_glDrawElements;
        }
        if (strcmp(name, "glDrawArrays") == 0) {
            gA2CountDrawArraysReal = (A2PFN_glDrawArrays)sym;
            return (void *)a2_count_glDrawArrays;
        }
        if (strcmp(name, "glClear") == 0) {
            gA2CountClearReal = (A2PFN_glClear)sym;
            return (void *)a2_count_glClear;
        }
        if (strcmp(name, "glTexImage2D") == 0) {
            gA2TexProbeReal = (A2PFN_glTexImage2D)sym;
            return (void *)a2_probe_glTexImage2D;
        }
        if (strcmp(name, "glTexSubImage2D") == 0) {
            gA2SubTexProbeReal = (A2PFN_glTexSubImage2D)sym;
            return (void *)a2_probe_glTexSubImage2D;
        }
    }

    // ★2026-12-05 lastlog-158 / 老 Air raw 对照★
    //   老 Air 的 KW 直接拿宿主 ANGLE 入口，没有 Air2 的 EBO/VA/纹理/3.1 包装。
    //   现在客户端数组、viewport、图层可见性都已修好，重新做一次 raw 对照：
    //   这些名字直接返回 sym（ANGLE），让 KW 按老 Air 的方式画。
    if (a2_gl_bridge_is_gl4es_family()) {
        static const char *const kRawNames[] = {
            "glDrawElements", "glDrawArrays",
            "glVertexAttribPointer", "glVertexAttribIPointer",
            "glTexParameterf", "glTexParameteri", "glTexParameterfv", "glTexParameteriv",
            "glTexImage2D", "glTexSubImage2D",
            "glMemoryBarrier", "glMemoryBarrierByRegion",
            "glBindImageTexture", "glDispatchCompute", "glDispatchComputeIndirect",
            "glShaderStorageBlockBinding",
            "glGetProgramResourceLocationIndex", "glGetProgramResourceLocationIndexEXT",
            NULL
        };
        for (int i = 0; kRawNames[i] != NULL; i++) {
            if (strcmp(name, kRawNames[i]) == 0) return sym;
        }
    }

    // ★2026-12-05 lastlog-157★ ES3.1-only 入口在 ES3.0 上下文统一降级。
    //   放在 KW 白名单之前：glMemoryBarrier 等名字不含白名单关键字，否则会被空桩提前吃掉。
    void *g31Stub = a2_gl31_stub_lookup(name);
    if (g31Stub != NULL) return g31Stub;

    // ★KW 后端：把解析器命中的每个名字都打出来（限前 200 条）★
    //   目的：1.7.10 崩在 ANGLE 的 ContextPrivateLoadIdentity，而我们的 21 条 GLES1 前缀表没命中
    //   （桩计数 0）⇒ 说明 KW 要的是表外的变体名字，落到了兜底 dlsym(GLESv2)。先看清名字再补表。
    if (a2_gl_bridge_is_krypton() && gKryptonResolveLogCount < 200) {
        gKryptonResolveLogCount++;
        a2_log_f(@"[A2-GL-RESOLVE] KW 请求 %s -> %p（宿主=%s）", name, sym,
                 (gGlesHandle != NULL && sym == dlsym(gGlesHandle, name)) ? "ANGLE" : "其它");
    }

    // ★KW 白名单★（真机 lastlog-94）：黑名单挡不住 KW 使用的变体（它拿到 ANGLE 的 glLoadMatrixf
    //   后就崩在 gl::ContextPrivateLoadIdentity）。改为「只放行真 ES3 入口，其余一律空桩」。
    if (a2_gl_bridge_is_krypton()) {
        static const char *const kWL[] = {
            "Shader","Program","Buffer","Texture","Framebuffer","Renderbuffer",
            "Vertex","Uniform","Draw","String","Error","Integerv","Floatv","Booleanv",
            "Clear","Viewport","Scissor","Enable","Disable","Blend","Depth","Stencil",
            "Cull","PixelStore","ReadPixels","Finish","Flush","Hint","LineWidth",
            "ColorMask","PolygonOffset","FrontFace","ActiveTexture","Get","TexImage",
            "TexSubImage","TexParameter","GenerateMipmap","Delete","Create","Gen","Bind",
            "Link","Validate","Attach","Detach","IsEnabled","GetShader","GetProgram", NULL
        };
        BOOL allowed = NO;
        for (int i = 0; kWL[i] != NULL && !allowed; i++) {
            if (strstr(name, kWL[i]) != NULL) allowed = YES;
        }
        if (!allowed) {
            static char logged[64][48]; static int n = 0; BOOL seen = NO;
            for (int k = 0; k < n; k++) if (strncmp(logged[k], name, 47) == 0) { seen = YES; break; }
            if (!seen && n < 64) { strncpy(logged[n], name, 47); logged[n][47]=0; n++; }
            a2_log_f(@"[A2-GL-WL] KW 非 ES3 入口 ⇒ 空桩：%s", name);
            return (void *)a2_glstub_unlisted;
        }
    }

    // ★拒绝把宿主 ANGLE 的 GLES1 固定管线入口交给 KW★
    //   真机证据（lastlog-83，1.7.10）：KW 初始化正常、桥附着正常，到加载画面时崩在
    //   `gl::GLES1State::loadMatrix(angle::Mat4 const&)+0x58`（ANGLE 的 libGLESv2）。
    //   成因：KW 向宿主解析器索取 GL 1.x 固定管线入口，我们把它指向了 ANGLE 的 GLES1 实现，
    //   而 ANGLE 的 GLES1 状态只在 ES1 上下文里才初始化 ⇒ 空指针 ⇒ SIGBUS。
    //   KW 自带 FPE（fpe.c）能实现这些入口，拿不到宿主实现就会回落到自己那套 —— 这正是老 Air 的行为。
    //   ⇒ 这里对这些名字一律返回 NULL，让 KW 走自己的 FPE。
    static const char *const kGLES1OnlyPrefixes[] = {
        "glMatrixMode", "glLoadIdentity", "glLoadMatrix", "glMultMatrix",
        "glPushMatrix", "glPopMatrix", "glOrtho", "glFrustum",
        // ★2026-12-05 lastlog-135★ 不能用 "glVertex" 这种宽前缀：
        //   它会把 GLES2 的 glVertexAttribPointer / glVertexAttribIPointer /
        //   glVertexAttrib4fv 一起拒掉。KW 的 FPE 着色器正是靠宿主 ANGLE 的
        //   glVertexAttribPointer 建立客户端顶点属性；拒掉后 ANGLE 在
        //   VertexArrayMtl::updateClientAttribs / StreamVertexData 里读非法
        //   指针 ⇒ SIGSEGV（lastlog-135 的 KW fpe_glDrawElements 栈）。
        //   只拦真正的 GLES1 立即模式顶点入口和 glVertexPointer。
        "glBegin", "glEnd", "glVertex2", "glVertex3", "glVertex4",
        "glVertexPointer", "glTexCoord",
        // ★2026-12-05 lastlog-136★ 不能用 "glColor" 宽前缀：
        //   glColorMask 是 GLES2 入口，KW/ANGLE 需要它；被误拒后颜色掩码
        //   状态不对（lastlog-136 的 `KW 拒绝宿主 GLES1 入口：glColorMask`）。
        //   只拦 GLES1 的 glColor3/4/glColorPointer/glColorMaterial。
        "glColor3", "glColor4", "glColorPointer", "glColorMaterial",
        "glNormal",
        "glRasterPos", "glEnableClientState", "glDisableClientState",
        "glShadeModel", "glAlphaFunc", "glClipPlane", "glIndex",
        NULL
    };
    for (int i = 0; kGLES1OnlyPrefixes[i] != NULL; i++) {
        size_t n = strlen(kGLES1OnlyPrefixes[i]);
        if (strncmp(name, kGLES1OnlyPrefixes[i], n) == 0) {
            if (a2_gl_bridge_is_krypton()) {
                // ★拒绝 = 不给宿主实现，但**也不能给 NULL**★（lastlog-87：给 NULL 时 KW 会回落到
                //   宿主 eglGetProcAddress 拿回 ANGLE 的同类入口，崩点原样复现）
                //   ⇒ 改喂我们自己的空实现桩：非空指针 ⇒ KW 不再问 EGL；固定管线由它的 FPE 负责。
                // ★[A2-GL2] 自研固定管线（默认关）★：先问本层；未启用/未实现 ⇒ NULL，
                //   落到下面的空桩 —— 与接入前完全一致。调用点：`a2_gl2_shim_lookup`
                //   （a2_gl2_shim.m 的唯一对外查询口）。
                void *gl2 = a2_gl2_shim_lookup(name);
                if (gl2 != NULL) return gl2;
                void *stub = a2_gl_stub_lookup(name);
                static char logged[64][40]; static int loggedCount = 0;
                int seen = 0;
                for (int k = 0; k < loggedCount; k++) if (strncmp(logged[k], name, 39) == 0) { seen = 1; break; }
                if (!seen && loggedCount < 64) {
                    strncpy(logged[loggedCount], name, 39); logged[loggedCount][39] = '\0'; loggedCount++;
                    ++gKryptonGLES1Rejected;
                    if (stub != NULL) {
                        a2_log_f(@"[A2-GL-BRIDGE] KW 拒绝宿主 GLES1 入口：%s ⇒ 返回空实现桩（阻断 eglGetProcAddress 回落）", name);
                    } else {
                        a2_log_f(@"[A2-GL-BRIDGE] KW 拒绝宿主 GLES1 入口：%s ⇒ 返回兜底空实现桩（未逐个登记；同 ABI：void 返回、无变参）", name);
                    }
                }
                return (stub != NULL) ? stub : (void *)a2_glstub_unlisted;
            }
            return NULL;
        }
    }

    // ★GL 入口 trace（诊断用）★：1.7.10 + KW 真机表现是「过了 GL caps init 之后卡死」，
    //   而那一串调用正是 glGetString/glGetStringi/glGetIntegerv/glGetError。
    //   在这里把宿主 GLES 的这 4 个入口换成带进出日志的壳 —— 只影响 KW（走本解析器）。
    //   判据：出现 `-> enter` 但没有对应 `exit` 的那一行就是卡点。
    // ★2026-12-05 lastlog-148★ raw 对照结论：客户端数组开（GL_CLIENT_ARRAYS_ANGLE=1）
    //   仍会在 Post render 每帧 1282。KW 源码已确认：fpe_glDrawElements 的
    //   realize_bufferIndex() 会把旧 EBO 重新绑上，然后仍可能把客户端索引指针
    //   直接传给 gles_glDrawElements ⇒ ANGLE 把指针当偏移量。
    //   ⇒ 恢复 EBO/VA 状态守卫（它们本来就是为这个写的），与客户端数组一起生效：
    //     · glDrawElements：客户端索引先上传内部 EBO，再以 offset=0 画，画完还原；
    //     · glVertexAttrib*Pointer：客户端堆指针 + ARRAY_BUFFER 绑定时临时 bind 0，
    //       调用完还原，确保 ANGLE 记录成客户端数组。
    // ★2026-12-05 lastlog-156★ ES3.1-only program resource 查询在 ES3.0 上降级为 -1。
    if (strcmp(name, "glGetProgramResourceLocationIndex") == 0 ||
        strcmp(name, "glGetProgramResourceLocationIndexEXT") == 0) {
        return (void *)a2_stub_program_resource_location_index;
    }
    // ★2026-12-05 lastlog-152★ 点→像素 viewport/scissor 修正（老 Air Task55 等价）。
    if (strcmp(name, "glViewport") == 0) {
        if (gRealGLViewport == NULL) gRealGLViewport = (A2PFN_glViewport)sym;
        return (void *)a2_trace_glViewport;
    }
    if (strcmp(name, "glScissor") == 0) {
        if (gRealGLScissor == NULL) gRealGLScissor = (A2PFN_glScissor)sym;
        return (void *)a2_trace_glScissor;
    }
    // ★2026-12-05 lastlog-153★ glTexSubImage2D 的 mip level 守卫。
    if (strcmp(name, "glTexSubImage2D") == 0) {
        if (gRealTexSubImage2D == NULL) gRealTexSubImage2D = (A2PFN_glTexSubImage2D)sym;
        return (void *)a2_trace_glTexSubImage2D;
    }
    // ★2026-12-05 lastlog-151★ glTexImage2D 的 mip level 守卫（详见函数注释）。
    if (strcmp(name, "glTexImage2D") == 0) {
        if (gRealTexImage2D == NULL) gRealTexImage2D = (A2PFN_glTexImage2D)sym;
        return (void *)a2_trace_glTexImage2D;
    }
    // ★2026-12-05 lastlog-150★ 纹理参数过滤：LOD_BIAS/MIN_LOD/MAX_LOD 丢弃，
    //   GL_CLAMP 系列翻译成 CLAMP_TO_EDGE。必须放在 KW 的 getprocaddress 路径上，
    //   因为 KW/gl4es 是把桌面 GL 的纹理参数直接转给宿主的。
    if (strcmp(name, "glTexParameterf") == 0) {
        if (gRealTexParameterf == NULL) gRealTexParameterf = (A2PFN_glTexParameterf)sym;
        return (void *)a2_trace_glTexParameterf;
    }
    if (strcmp(name, "glTexParameteri") == 0) {
        if (gRealTexParameteri == NULL) gRealTexParameteri = (A2PFN_glTexParameteri)sym;
        return (void *)a2_trace_glTexParameteri;
    }
    if (strcmp(name, "glTexParameterfv") == 0) {
        if (gRealTexParameterfv == NULL) gRealTexParameterfv = (A2PFN_glTexParameterfv)sym;
        return (void *)a2_trace_glTexParameterfv;
    }
    if (strcmp(name, "glTexParameteriv") == 0) {
        if (gRealTexParameteriv == NULL) gRealTexParameteriv = (A2PFN_glTexParameteriv)sym;
        return (void *)a2_trace_glTexParameteriv;
    }
    if (strcmp(name, "glVertexAttribPointer") == 0) {
        if (gA2VAPointer == NULL) gA2VAPointer = (A2PFN_glVertexAttribPointer)sym;
        return (void *)a2_trace_glVertexAttribPointer;
    }
    if (strcmp(name, "glVertexAttribIPointer") == 0) {
        if (gA2VAIPointer == NULL) gA2VAIPointer = (A2PFN_glVertexAttribIPointer)sym;
        return (void *)a2_trace_glVertexAttribIPointer;
    }
    if (strcmp(name, "glDrawElements") == 0) {
        if (gRealGLDrawElements == NULL) gRealGLDrawElements = (A2PFN_glDrawElements)sym;
        return (void *)a2_trace_glDrawElements;
    }
    if (strcmp(name, "glDrawArrays") == 0) {
        if (gRealGLDrawArrays == NULL) gRealGLDrawArrays = (A2PFN_glDrawArrays)sym;
        return (void *)a2_trace_glDrawArrays;
    }
    if (strcmp(name, "glGetString") == 0)      { if (gRealGLGetString == NULL) gRealGLGetString = (A2PFN_glGetString)sym; return (void *)a2_trace_glGetString; }
    if (strcmp(name, "glGetStringi") == 0)     { if (gRealGLGetStringi == NULL) gRealGLGetStringi = (A2PFN_glGetStringi)sym; return (void *)a2_trace_glGetStringi; }
    if (strcmp(name, "glGetIntegerv") == 0)    { if (gRealGLGetIntegerv == NULL) gRealGLGetIntegerv = (A2PFN_glGetIntegerv)sym; return (void *)a2_trace_glGetIntegerv; }
    if (strcmp(name, "glGetError") == 0)       { if (gRealGLGetError == NULL) gRealGLGetError = (A2PFN_glGetError)sym; return (void *)a2_trace_glGetError; }
    return sym;
}

// ============================================================================
//  ★MG 引导：`mg_init_gles`（老 Air 同款）★
// ============================================================================
// 老 Air `Natives/ctxbridges/gl_bridge.m`：`ame_mg_init_gles` 在 :1215 声明、:1381 dlsym、
//   :1534/1559 在 **gl_make_current 里、真实上下文生效之后** 调用；:1203-1206 的注释点明原因：
//   `mg_init_gles()` 内部做 caps 检测 ⇒ 必须「有当前上下文」才有正确结果。
// 本层补上同一步（方案 A 下 MG 只是门面，但它那套状态仍要初始化，否则 LWJGL 的
//   `GL.createCapabilities` 拿不到 caps ⇒ 卡死）。★缺符号 / 调用异常一律只记日志、不阻断启动★。

/// ★取 MG 的 `mg_init_gles`（唯一产地）★ 调用点：`a2_gl_bridge_attach` 的 ④（后端本体加载之后，一次）。
/// 幂等：已取到或句柄为空 ⇒ 直接返回（不重复 dlsym）。
static void a2_gl_bridge_load_mg_init_symbol(void) {
    if (gMgInitGles != NULL || gRendererHandle == NULL) return;
    gMgInitGles = (A2PFN_mg_init_gles)dlsym(gRendererHandle, "mg_init_gles");
    a2_log_f(@"[A2-GLBRIDGE] MG 引导符号 mg_init_gles=%p（%s）", (void *)gMgInitGles,
             (gMgInitGles != NULL) ? "已取得 ⇒ 上下文生效后调用"
                                   : "★缺符号★ ⇒ 不能引导（不阻断启动）");
}

/// ★在真实上下文生效之后调一次 `mg_init_gles`★
/// 调用点（两处，都是「上下文刚成为 current」的那一点）：
///   ① `a2_gl_bridge_attach` 的 ⑥（`eglMakeCurrent` 成功、`EGL 就绪` 之后）；
///   ② `a2_gl_bridge_make_current`（首次 `glfwMakeContextCurrent`，含其中那次表面重绑成功之后）。
/// @param why 调用点说明（进日志，真机据此区分是哪一处先到的）。
/// ★幂等★：`gMgInitGlesDone` 先置位再调用 ⇒ 之后每次 makeCurrent 都是空操作，绝不重入。
/// ★不阻断★：非 MG 后端 / 缺符号 / 已调用过 ⇒ 直接返回；`mg_init_gles` 无返回值，
///   失败只能靠后续日志（`Backend library:` 之后是否有输出）判读。
static void a2_gl_bridge_mg_init_gles_if_needed(const char *why) {
    if (!a2_gl_bridge_is_mobileglues()) return;   // 只有 MG 有这一步（其它后端的初始化见 ⑥a）
    if (gMgInitGlesDone) return;
    if (gMgInitGles == NULL) {
        gMgInitGlesDone = 1;   // 缺符号 ⇒ 只报一次（否则每次 makeCurrent 都刷屏）
        a2_log_f(@"[A2-GLBRIDGE] MG 缺 mg_init_gles 符号 ⇒ 不能引导（%s）",
                 (why != NULL) ? why : "未注明调用点");
        return;
    }

    // ★调用前后对照归属★：`glTexImage2D` 在 flat namespace 的归属若被 MG 引导改变，额外打一行（下面）。
    void *mgGlTexImage2D = (gRendererHandle != NULL) ? dlsym(gRendererHandle, "glTexImage2D") : NULL;
    void *addrBefore = NULL;
    A2GlBridgeSymbolOwner ownerBefore = a2_gl_bridge_symbol_owner("glTexImage2D", &addrBefore);

    gMgInitGlesDone = 1;       // ★先置位★：即便 init 内部抛异常也不重入（幂等由本标志承担）
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    gMgInitGles();
    clock_gettime(CLOCK_MONOTONIC, &t1);
    const double ms = (double)(t1.tv_sec - t0.tv_sec) * 1000.0 +
                      (double)(t1.tv_nsec - t0.tv_nsec) / 1e6;

    a2_log_criterion(@"[A2-GLBRIDGE] MG mg_init_gles 已调用（真实上下文已在场）— %s",
                     (why != NULL) ? why : "未注明调用点");
    a2_log_f(@"[A2-GLBRIDGE] mg_init_gles 耗时 %.2f ms", ms);

    void *addrAfter = NULL;
    A2GlBridgeSymbolOwner ownerAfter = a2_gl_bridge_symbol_owner("glTexImage2D", &addrAfter);
    if (ownerAfter != ownerBefore) {
        a2_log_f(@"[A2-GLBRIDGE] MG 引导后 glTexImage2D 归属变化：%s ⇒ %s（before=%p after=%p）",
                 a2_gl_bridge_owner_label(ownerBefore), a2_gl_bridge_owner_label(ownerAfter),
                 addrBefore, addrAfter);
        (void)a2_gl_bridge_log_owner("glTexImage2D", mgGlTexImage2D);   // 复用归属核对行（flat=… 归属=…（MG=…））
    }
}

// ============================================================================
//  ★[A2-MG-EGL] MobileGlues 前端 EGL 生命周期接管（老 Air Task 36 同款）★
// ============================================================================
// 参考：老 Air `Natives/ctxbridges/gl_bridge.m:1175-1422`（Task 36 大段注释 + `ame_mgBootstrap`）。
// 那边用真机证据定下的结论，逐条搬到本层：
//   · MG 的 `egl/context.cpp` 里 MGContext 记录只能由**前端** `eglCreateContext` 创建、
//     由**前端** `eglMakeCurrent` 绑定（`g_current_ctx` + `mg_framebuffer_bind_context(id)`
//     + gl_state 重指向）。一旦生命周期入口落在 raw ANGLE，`mg_context_make_current` 走
//     「handle is not tracked」分支 ⇒ `g_current_ctx` 恒 NULL ⇒ FBO 转译/状态机退化为
//     进程级单例 ⇒ MC 合成的画面从未进入默认帧缓冲 ⇒ `eglSwapBuffers` 成功但呈现黑帧。
//     症状与本单一致：有声音、帧在跑、swap 成功、画面全黑。
//   · 时序约束：前端函数内部的 `LOAD_EGL` 静态指针是**首次调用时一次性初始化**，而后端句柄
//     `egl` 只在 `mg_init_gles()` 里绑定；`mg_init_gles()` 又要「有当前上下文」才能做正确的
//     caps 检测 ⇒ 必须在首个前端调用之前，用 raw ANGLE 建 16x16 pbuffer + 临时 ES 上下文 →
//     makeCurrent → `mg_init_gles()`（真实上下文在场，caps 有效）→ 销毁临时资源 → 再切前端。
// 命中面：只有渲染器 = MobileGlues（`a2_gl_bridge_is_mobileglues()` 唯一判据）。
//   其余后端（metallum / ANGLE / KW / gl4es / SFPEW）在函数第一行就返回，
//   函数指针与调用顺序**一个字节都不变**。
// ★失败口径★：任何一个前端入口缺失、或临时上下文建不起来 / 引导没跑成 ⇒ 整组不切，
//   保持原来的来源（= 本单之前的行为），不引入新风险。

/// ★MG 前端 EGL 生命周期接管 + `mg_init_gles` 引导★（老 Air `ame_mgBootstrap` 的对位实现）。
/// 调用点：`a2_gl_bridge_attach` 的 ⑤b 之后、⑥ 建面之前（一轮一次；`gMgLifecycleTried` 保证幂等）。
///   ★为什么必须在这一刻★：此时 MG 本体与 `mg_init_gles` 符号都已落地（③0 / ④ / ④b），
///   而 `eglBindAPI` / `eglCreateContext` / `eglMakeCurrent` 尚未发生（⑥ 才发生）
///   ⇒ 切完指针后的第一个生命周期调用就走前端，前端内部的一次性 `LOAD_EGL` 不会先用错来源。
/// ★返回★ 1 = 生命周期已切前端；0 = 未命中 / 引导失败（保持原来源）。
static int a2_gl_bridge_mg_egl_bootstrap(void) {
    // ★命中面唯一判据★：不是 MG 就直接返回 —— 其它后端的指针与顺序零影响。
    if (!a2_gl_bridge_is_mobileglues()) return 0;
    if (gMgLifecycleTried) return gMgLifecycleActive;
    gMgLifecycleTried = 1;

    if (gRendererHandle == NULL || gEglHandle == NULL) {
        a2_log_criterion(@"[A2-MG-EGL] 引导失败，保持 raw ANGLE（MG 本体=%p ANGLE 宿主=%p）",
                         gRendererHandle, gEglHandle);
        return 0;
    }
    if (gMgInitGles == NULL) {
        // ④b 已取过；这里再取一次只为「取不到」这条判据能落到本单的锚点上（幂等）。
        a2_gl_bridge_load_mg_init_symbol();
    }

    // ---- ① 前端（libmobileglues.dylib）里的六个生命周期入口 ----
    A2PFN_eglBindAPI        mgBindAPI        = (A2PFN_eglBindAPI)dlsym(gRendererHandle, "eglBindAPI");
    A2PFN_eglCreateContext  mgCreateContext  = (A2PFN_eglCreateContext)dlsym(gRendererHandle, "eglCreateContext");
    A2PFN_eglDestroyContext mgDestroyContext = (A2PFN_eglDestroyContext)dlsym(gRendererHandle, "eglDestroyContext");
    A2PFN_eglMakeCurrent    mgMakeCurrent    = (A2PFN_eglMakeCurrent)dlsym(gRendererHandle, "eglMakeCurrent");
    A2PFN_eglSwapBuffers    mgSwapBuffers    = (A2PFN_eglSwapBuffers)dlsym(gRendererHandle, "eglSwapBuffers");
    A2PFN_eglSwapInterval   mgSwapInterval   = (A2PFN_eglSwapInterval)dlsym(gRendererHandle, "eglSwapInterval");
    a2_log_criterion(@"[A2-MG-EGL] 前端 EGL 解析：bindAPI=%p createContext=%p makeCurrent=%p swap=%p",
                     (void *)mgBindAPI, (void *)mgCreateContext,
                     (void *)mgMakeCurrent, (void *)mgSwapBuffers);
    if (mgBindAPI == NULL || mgCreateContext == NULL || mgDestroyContext == NULL ||
        mgMakeCurrent == NULL || mgSwapBuffers == NULL) {
        // ★半套前端比不切更难定位★：能建上下文却不能销毁/换页会把崩点挪到运行期 ⇒ 整组不切。
        a2_log_criterion(@"[A2-MG-EGL] 引导失败，保持 raw ANGLE（前端缺生命周期入口："
                         @"bindAPI=%d createContext=%d destroyContext=%d makeCurrent=%d swapBuffers=%d）",
                         mgBindAPI != NULL, mgCreateContext != NULL, mgDestroyContext != NULL,
                         mgMakeCurrent != NULL, mgSwapBuffers != NULL);
        return 0;
    }

    // ---- ② raw ANGLE（宿主）上的引导入口★不进函数指针表★：只服务本函数 ----
    A2PFN_eglGetDisplay           rawGetDisplay      = (A2PFN_eglGetDisplay)dlsym(gEglHandle, "eglGetDisplay");
    A2PFN_eglInitialize           rawInitialize      = (A2PFN_eglInitialize)dlsym(gEglHandle, "eglInitialize");
    A2PFN_eglBindAPI              rawBindAPI         = (A2PFN_eglBindAPI)dlsym(gEglHandle, "eglBindAPI");
    A2PFN_eglChooseConfig         rawChooseConfig    = (A2PFN_eglChooseConfig)dlsym(gEglHandle, "eglChooseConfig");
    A2PFN_eglCreatePbufferSurface rawCreatePbuffer   = (A2PFN_eglCreatePbufferSurface)dlsym(gEglHandle, "eglCreatePbufferSurface");
    A2PFN_eglCreateContext        rawCreateContext   = (A2PFN_eglCreateContext)dlsym(gEglHandle, "eglCreateContext");
    A2PFN_eglMakeCurrent          rawMakeCurrent     = (A2PFN_eglMakeCurrent)dlsym(gEglHandle, "eglMakeCurrent");
    A2PFN_eglDestroyContext       rawDestroyContext  = (A2PFN_eglDestroyContext)dlsym(gEglHandle, "eglDestroyContext");
    A2PFN_eglDestroySurface       rawDestroySurface  = (A2PFN_eglDestroySurface)dlsym(gEglHandle, "eglDestroySurface");
    if (rawGetDisplay == NULL || rawInitialize == NULL || rawBindAPI == NULL ||
        rawChooseConfig == NULL || rawCreatePbuffer == NULL || rawCreateContext == NULL ||
        rawMakeCurrent == NULL || rawDestroyContext == NULL || rawDestroySurface == NULL) {
        a2_log_criterion(@"[A2-MG-EGL] 引导失败，保持 raw ANGLE（ANGLE 宿主缺引导入口："
                         @"getDisplay=%d initialize=%d bindAPI=%d chooseConfig=%d pbuffer=%d "
                         @"createContext=%d makeCurrent=%d destroyContext=%d destroySurface=%d）",
                         rawGetDisplay != NULL, rawInitialize != NULL, rawBindAPI != NULL,
                         rawChooseConfig != NULL, rawCreatePbuffer != NULL, rawCreateContext != NULL,
                         rawMakeCurrent != NULL, rawDestroyContext != NULL, rawDestroySurface != NULL);
        return 0;
    }

    // ---- ③ 引导用 display / config：★全部取 ANGLE 自己的那一份★ ----
    //   为什么不用 `gDpy`：门面=MG 时 `gDpy` 可能是 MG 的 display 句柄，把 ANGLE 的 pbuffer
    //   建到它上面会 EGL_BAD_DISPLAY。ANGLE 的 `EGL_DEFAULT_DISPLAY` 是进程级单例，
    //   这里取到的就是同一个 display（幂等；★不 eglTerminate★，主路径还要用它）。
    A2EGLDisplay bootDpy = rawGetDisplay(A2_EGL_DEFAULT_DISPLAY);
    if (bootDpy == A2_EGL_NO_DISPLAY || !rawInitialize(bootDpy, NULL, NULL)) {
        a2_log_criterion(@"[A2-MG-EGL] 引导失败，保持 raw ANGLE（ANGLE display 不可用：display=%p）",
                         bootDpy);
        return 0;
    }
    // config 必须带 PBUFFER 能力（主路径那份 config 只要 WINDOW_BIT）⇒ 这里单独选一份；
    // ES3 拿不到就退 ES2（临时上下文只为 caps 检测，版本不参与任何结论）。
    const A2EGLint bootCfgEs3[] = {
        A2_EGL_SURFACE_TYPE,    A2_EGL_WINDOW_BIT | A2_EGL_PBUFFER_BIT,
        A2_EGL_RENDERABLE_TYPE, A2_EGL_OPENGL_ES3_BIT,
        A2_EGL_RED_SIZE,        8, A2_EGL_GREEN_SIZE, 8,
        A2_EGL_BLUE_SIZE,       8, A2_EGL_ALPHA_SIZE, 8,
        A2_EGL_DEPTH_SIZE,      24, A2_EGL_NONE
    };
    const A2EGLint bootCfgEs2[] = {
        A2_EGL_SURFACE_TYPE,    A2_EGL_WINDOW_BIT | A2_EGL_PBUFFER_BIT,
        A2_EGL_RENDERABLE_TYPE, A2_EGL_OPENGL_ES2_BIT,
        A2_EGL_RED_SIZE,        8, A2_EGL_GREEN_SIZE, 8,
        A2_EGL_BLUE_SIZE,       8, A2_EGL_ALPHA_SIZE, 8,
        A2_EGL_DEPTH_SIZE,      24, A2_EGL_NONE
    };
    A2EGLConfig bootCfg = NULL;
    A2EGLint bootCfgCount = 0;
    A2EGLint bootVersion = 3;
    if (!rawChooseConfig(bootDpy, bootCfgEs3, &bootCfg, 1, &bootCfgCount) ||
        bootCfgCount < 1 || bootCfg == NULL) {
        bootCfg = NULL; bootCfgCount = 0; bootVersion = 2;
        if (!rawChooseConfig(bootDpy, bootCfgEs2, &bootCfg, 1, &bootCfgCount) ||
            bootCfgCount < 1 || bootCfg == NULL) {
            a2_log_criterion(@"[A2-MG-EGL] 引导失败，保持 raw ANGLE（ANGLE 无 PBUFFER 可用 config）");
            return 0;
        }
    }

    // ---- ④ 临时 pbuffer + 临时上下文（raw ANGLE）：唯一目的是让 `mg_init_gles()` 的
    //    caps 查询（glGetString / glGetIntegerv …）发生在「有当前上下文」的正确环境里 ----
    const A2EGLint pbAttribs[] = { A2_EGL_WIDTH, 16, A2_EGL_HEIGHT, 16, A2_EGL_NONE };
    A2EGLSurface tmpSurf = rawCreatePbuffer(bootDpy, bootCfg, pbAttribs);
    A2EGLContext tmpCtx = A2_EGL_NO_CONTEXT;
    if (tmpSurf != A2_EGL_NO_SURFACE) {
        rawBindAPI(A2_EGL_OPENGL_ES_API);
        const A2EGLint tmpCtxAttribs[] = { A2_EGL_CONTEXT_CLIENT_VERSION, bootVersion, A2_EGL_NONE };
        tmpCtx = rawCreateContext(bootDpy, bootCfg, A2_EGL_NO_CONTEXT, tmpCtxAttribs);
    }
    const int bootInPlace = (tmpSurf != A2_EGL_NO_SURFACE && tmpCtx != A2_EGL_NO_CONTEXT &&
                             rawMakeCurrent(bootDpy, tmpSurf, tmpSurf, tmpCtx)) ? 1 : 0;

    // ---- ⑤ 在临时上下文里引导 MG（★复用 ⑥c 同一个生产入口★，不另写一份 mg_init_gles 调用）----
    int bootRC = -1;
    if (bootInPlace) {
        const int doneBefore = gMgInitGlesDone;
        a2_gl_bridge_mg_init_gles_if_needed("MG 前端引导（临时 ANGLE 上下文）");
        // rc=0 只代表「本轮真的在这一刻初始化成功」；-1 = 缺符号 / 之前已初始化（都不能算引导成功）
        bootRC = (!doneBefore && gMgInitGlesDone) ? 0 : -1;
    }

    // ---- ⑥ ★无论成败都释放临时资源★（MG 从未见过它们，无残留状态）----
    if (bootInPlace || tmpCtx != A2_EGL_NO_CONTEXT || tmpSurf != A2_EGL_NO_SURFACE) {
        rawMakeCurrent(bootDpy, A2_EGL_NO_SURFACE, A2_EGL_NO_SURFACE, A2_EGL_NO_CONTEXT);
        if (tmpCtx != A2_EGL_NO_CONTEXT) rawDestroyContext(bootDpy, tmpCtx);
        if (tmpSurf != A2_EGL_NO_SURFACE) rawDestroySurface(bootDpy, tmpSurf);
    }
    a2_log_criterion(@"[A2-MG-EGL] 引导 mg_init_gles rc=%d（临时上下文已销毁）", bootRC);
    if (bootRC != 0) {
        a2_log_criterion(@"[A2-MG-EGL] 引导失败，保持 raw ANGLE（pbuffer=%p ctx=%p 临时上下文就位=%d；"
                         @"mg_init_gles=%p）",
                         tmpSurf, tmpCtx, bootInPlace, (void *)gMgInitGles);
        return 0;
    }

    // ---- ⑦ 把生命周期入口切到前端 ----
    //   此后 `eglCreateContext` 会建立 MGContext 记录、`eglMakeCurrent` 会绑定 g_current_ctx
    //   与每上下文子系统、`eglSwapBuffers` 走 MG 的 presentSurface。
    //   ★基础设施函数（display/config/surface/getProcAddress/terminate）一个都不动★：
    //   它们仍按 `a2_gl_bridge_egl_source()` 的来源（ANGLE，或 MG 门面时的 MG 透传），
    //   与老 Air「基础设施=raw ANGLE、生命周期=前端」同一口径。
    gEglBindAPI        = mgBindAPI;
    gEglCreateContext  = mgCreateContext;
    gEglDestroyContext = mgDestroyContext;
    gEglMakeCurrent    = mgMakeCurrent;
    gEglSwapBuffers    = mgSwapBuffers;
    if (mgSwapInterval != NULL) gEglSwapInterval = mgSwapInterval;
    gMgLifecycleActive = 1;
    a2_log_criterion(@"[A2-MG-EGL] 生命周期已切前端（bindAPI/createContext/destroyContext/makeCurrent/"
                     @"swapBuffers%s）⇒ MG 跟踪 MGContext，FBO 转译不再退化为进程级单例",
                     (mgSwapInterval != NULL) ? "/swapInterval" : "；前端无 eglSwapInterval");
    return 1;
}

/// ★显式初始化 NG-GL4ES / KW★ —— 必须在**游戏 context 成为 current 之后**调用（见 attach ⑥a）。
/// 上游原型是 `void initialize_gl4es(void)`（无返回值），所以这里的 rc 只回答「调用成没成」：
///   0  = 已调用（本轮；或同一镜像此前已初始化过）
///  -1  = 库没导出 `initialize_gl4es`（装了别的构建 ⇒ 不能假装初始化过）
static int a2_gl_bridge_krypton_initialize(void) {
    if (gRendererHandle == NULL) return -1;
    A2PFN_initialize_gl4es init =
        (A2PFN_initialize_gl4es)dlsym(gRendererHandle, "initialize_gl4es");
    if (init == NULL) return -1;
    if (gKryptonInitedHandle == gRendererHandle) return 0;   // 同一镜像已初始化（gl4es 只认第一次）
    init();
    gKryptonInitedHandle = gRendererHandle;
    return 0;
}

// ============================================================================
//  ★首次 make_current：把桥表面改绑到 GLFW 游戏宿主视图★
// ============================================================================
// 真因（真机实证，上一单）：本桥在 JVM 启动前附着到**启动器根视图**的图层；而游戏页是
//   `Natives/Input/a2_glfw_window.m` 用「全屏 modal + 黑底 gameRoot」盖上去的 `A2GlfwView`
//   ⇒ 桥照常出帧，画面却被那层黑底整块盖住（有上下文、有帧、屏幕上仍是黑的）。
// 修法：游戏真的开始用这份上下文时（Java 侧 `glfwMakeContextCurrent` → `a2_gl_bridge_make_current`），
//   若当前绑定图层**不是** GLFW 宿主视图的图层，就把 EGL 的 window surface 改挂到该视图的图层上。
//
// ★不另写渲染路径★：改挂只用 attach 里同一批 EGL 入口（eglCreateWindowSurface / eglMakeCurrent /
//   eglDestroySurface）；context、config、drawable 像素口径全不动。
// ★幂等★：`gRebindState` 为 1/2 时直接返回 ⇒ 后续 make_current 不再碰表面。
// ★不阻断★：任何一步失败只打警告，并**保留原表面**继续跑（旧绑定仍在，最多还是被黑底盖住）。
//
// 调用点（两处，都是「把上下文设为当前」的那一点）：
//   ① `a2_gl_bridge_make_current`（GLFW 的 MakeContextCurrent）；
//   ② `a2_gl_bridge_frame_work`（帧回调借上下文之前）—— 视图由主队列异步建出，首次 make_current
//      可能早于视图就绪；两个入口共用同一份状态，先到先改绑、之后就再也不动。
// ★视图时序★：MC 建窗后**只调一次** MakeContextCurrent，而视图是异步建的 ⇒ 非主线程上第一次进来
//   时会做一次**有界等待**（≤500ms）等视图就绪；主线程上不等（视图就在主队列上建）。

/// CGRect 的内存布局（4 个 CGFloat；arm64 上 CGFloat = double）。
/// ★为什么自己声明★：同 `A2GlBridgeLayerSize` —— 本层不 import UIKit/QuartzCore。
typedef struct { double x, y, width, height; } A2GlBridgeRect;

/// 取视图的 bounds（取不到回全 0，不猜）。
static A2GlBridgeRect a2_gl_bridge_view_bounds(void *view) {
    A2GlBridgeRect r = { 0.0, 0.0, 0.0, 0.0 };
    if (view == NULL) return r;
    id obj = (__bridge id)view;
    SEL sel = NSSelectorFromString(@"bounds");
    if (obj != nil && [obj respondsToSelector:sel]) {
        A2GlBridgeRect (*getBounds)(id, SEL) = (A2GlBridgeRect (*)(id, SEL))objc_msgSend;
        r = getBounds(obj, sel);
    }
    return r;
}

/// ★把宿主视图所在的窗口抬到可见层级★（不改任何渲染状态）。
/// 真机证据（5c16780）：改绑成功、CAMetalLayer 上有内容且逐帧变化，但屏幕全黑；
/// 同时日志显示「重绑到 GLFW 宿主视图 view=A2GlfwView level=-1」——
/// 窗口层级为 -1 意味着它在所有普通窗口【下面】⇒ 画了也看不见。
/// 这里把 windowLevel 抬到 UIWindowLevelStatusBar+1（1001），并在抬前后各记一行。
static void a2_gl_bridge_raise_host_window(void *view) {
    if (view == NULL) return;
    // ★2026-12-06 lastlog-212★ UIKit 的 windowLevel 只能在主线程改。
    //   真机 1.20.1：渲染线程 glfwMakeContextCurrent → 这里直接 setWindowLevel:
    //   ⇒ FrontBoard/UIKit 抛异常 → _Unwind_Resume SIGSEGV。
    if (![NSThread isMainThread]) {
        void *keep = (void *)CFBridgingRetain((__bridge id)view);
        dispatch_async(dispatch_get_main_queue(), ^{
            a2_gl_bridge_raise_host_window(keep);
            CFBridgingRelease(keep);
        });
        return;
    }
    SEL winSel = NSSelectorFromString(@"window");
    SEL levelSel = NSSelectorFromString(@"windowLevel");
    SEL setLevelSel = NSSelectorFromString(@"setWindowLevel:");
    id v = (__bridge id)view;
    if (![v respondsToSelector:winSel]) return;
    id win = [v performSelector:winSel];
    if (win == nil || ![win respondsToSelector:levelSel] || ![win respondsToSelector:setLevelSel]) return;
    double before = ((double (*)(id, SEL))objc_msgSend)(win, levelSel);
    if (before >= 1000.0) return;                       // 已经在状态栏之上 ⇒ 不动
    ((void (*)(id, SEL, double))objc_msgSend)(win, setLevelSel, 1001.0);
    double after = ((double (*)(id, SEL))objc_msgSend)(win, levelSel);
    a2_log_f(@"[A2-GLBRIDGE] ★宿主窗口抬层★ windowLevel %.0f ⇒ %.0f（原层级在普通窗口之下 ⇒ 画面不可见）",
             before, after);
}

/// 视图所在的窗口（只用于判据行的 windowLevel；取不到回 NULL）。
static void *a2_gl_bridge_view_window(void *view) {
    if (view == NULL) return NULL;
    id obj = (__bridge id)view;
    SEL sel = NSSelectorFromString(@"window");
    if (obj == nil || ![obj respondsToSelector:sel]) return NULL;
    id (*sendWindow)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id win = sendWindow(obj, sel);
    return (__bridge void *)win;
}

/// 见上：首次 make_current 时把表面改挂到 GLFW 宿主视图（只做一次）。
static void a2_gl_bridge_ensure_game_view_surface(void) {
    if (gRebindState != 0) return;                        // 已成 / 已放弃 ⇒ 不再动表面
    if (!gAttached || gEglCreateWindowSurface == NULL || gEglMakeCurrent == NULL ||
        gDpy == A2_EGL_NO_DISPLAY || gCfg == NULL || gCtx == A2_EGL_NO_CONTEXT) {
        return;                                           // 未附着 / 入口不全：不参与（attach 自会报）
    }

    void *gameView = a2_glfw_window_game_view();
    if (gameView == NULL && ![NSThread isMainThread]) {
        // ★有界等待（只在非主线程做）★
        //   宿主视图由主队列**异步**建出（a2_glfw_window.m 的建窗 UIKit 段），而 MC 在建窗后
        //   只调一次 `glfwMakeContextCurrent` ⇒ 这一次如果视图还没好，可能就再没有第二次机会。
        //   这里最多等 500ms（100 × 5ms）只等「视图就绪」这一刻；到点仍没有 ⇒ 照常先返回、
        //   继续用原表面（不阻断启动），并留给后续 make_current 再试。
        //   ★主线程上不等★：视图正是在主队列上建的，主线程等自己只会白等（还会拖慢启动）。
        // ★2026-11-07 lastlog-237★ 只等一次，不要每帧等。
        //   实测：视图长期取不到 ⇒ 原来这套 100×5ms 每帧都跑满 500ms，
        //   于是每帧固定 605ms（1.6fps）。改成进程内只尝试一次。
        static int a2_rebindWaitTried = 0;
        if (!a2_rebindWaitTried) {
            a2_rebindWaitTried = 1;
            for (int i = 0; i < 100 && gameView == NULL; i++) {
                usleep(5 * 1000);
                gameView = a2_glfw_window_game_view();
            }
        }
    }
    if (gameView == NULL) {
        // ★不置 gRebindState★：留给下一次 make_current 再试；提示只打一次，避免每帧刷日志。
        if (!gRebindWaitLogged) {
            gRebindWaitLogged = 1;
            a2_log_f(@"[A2-GLBRIDGE] 首次 makeCurrent：GLFW 宿主视图尚未就绪（视图在主队列异步创建）"
                     @"⇒ 本次仍用现有表面，下次 makeCurrent 再改绑");
        }
        return;
    }
    gRebindWaitLogged = 1;

    void *want = a2_gl_bridge_renderable_handle(gameView);
    if (want == NULL) {
        a2_log_f(@"[A2-GLBRIDGE] ★警告★：改绑跳过 —— GLFW 宿主视图取不到可渲染图层（view=%p）；继续用原表面",
                 gameView);
        gRebindState = 2;
        return;
    }
    if (want == gBoundRenderable) {                       // 已经绑在同一图层上
        gRebindState = 1;
        a2_log_f(@"[A2-GLBRIDGE] 首次 makeCurrent：当前绑定图层就是 GLFW 宿主视图（renderable=%p）⇒ 不改绑",
                 want);
        return;
    }

    // ★2026-12-05 lastlog-151 / 老 Air 单表面路径★
    //   Air2 的初始 EGL surface=0x1 与游戏宿主视图解析出的 CAMetalLayer 是同一层
    //   （真机日志两侧都是 0x114e18fc0）。此时再 eglCreateWindowSurface 只会造出
    //   第二个 surface=0x2；ANGLE/Metal 在第二个 surface 上 swap 返回 rc=1，
    //   但画面不上屏（老 Air 全程只有 surface=0x1）。
    //   ⇒ KW 家族只要「解析后的层 == 当前 gSurfaceLayer」就沿用原 surface，
    //     与老 Air 的建面顺序逐位一致；其它后端保持原改绑逻辑。
    if (a2_gl_bridge_is_krypton() && gSurfaceLayer != NULL) {
        void *resolved = a2_gl_bridge_metal_layer_for(want);
        if (resolved != NULL && resolved == gSurfaceLayer) {
            gBoundRenderable = want;
            gRebindState = 1;
            a2_log_f(@"[A2-GLBRIDGE] 首次 makeCurrent：宿主视图层=当前 EGL 层（%p）"
                     @"⇒ 沿用原 surface=%p，不重建（老 Air 单表面路径）",
                     resolved, (void *)gSurf);
            return;
        }
    }

    // ---- ① 图层口径对齐（与 attach ⑥0b 同一套口径；只对**新**图层做）----
    A2GlBridgeRect b = a2_gl_bridge_view_bounds(gameView);
    int ptsW = (int) (b.width + 0.5);
    gWidthPoints = ptsW;
    gHeightPoints = (int) (b.height + 0.5);
    if (gWidthPixels > 0 && gHeightPixels > 0) {
        a2_gl_bridge_align_drawable(want, gWidthPixels, gHeightPixels, ptsW,
                                    (ptsW > 0) ? ((double) gWidthPixels / (double) ptsW) : 1.0);
    }

    // ---- ② 先建新面、再切、最后销毁旧面（任何一步失败都保留旧面）----
    // ★宿主 EGL 后端：同样要包成 A2FakeEglWindowSize（上屏）★ —— 与 attach ⑥1 共用同一个实参产地。
    A2FakeEglWindowSize hostWinBox = { 0, 0, NULL };
    A2FakeEglWindowSize *hostWinBoxPtr = NULL;
    if (0) {
        hostWinBox.width  = (A2EGLint)gWidthPixels;
        hostWinBox.height = (A2EGLint)gHeightPixels;
        hostWinBox.layer  = want;
        hostWinBoxPtr = &hostWinBox;
    }
    void *eglWant = a2_gl_bridge_metal_layer_for_sized(want, gWidthPixels, gHeightPixels, "改绑建面前");
    A2EGLSurface newSurf = A2_EGL_NO_SURFACE;
    if (a2_gl_bridge_is_krypton()) {
        // KW 家族在 attach 里就是「NULL 属性」（对齐老 Air 建面顺序）⇒ 这里保持一致。
        newSurf = gEglCreateWindowSurface(gDpy, gCfg, a2_gl_bridge_window_arg(hostWinBoxPtr, eglWant), NULL);
    } else {
        const A2EGLint surfAttribs[] = {
            A2_EGL_WIDTH,  (A2EGLint)gWidthPixels,
            A2_EGL_HEIGHT, (A2EGLint)gHeightPixels,
            A2_EGL_NONE
        };
        if (gWidthPixels > 0 && gHeightPixels > 0) {
            newSurf = gEglCreateWindowSurface(gDpy, gCfg,
                                              a2_gl_bridge_window_arg(hostWinBoxPtr, eglWant), surfAttribs);
        }
        if (newSurf == A2_EGL_NO_SURFACE) {               // 实现不认 EGL_WIDTH/HEIGHT ⇒ 退到无属性
            // ★实参必须与上面那次同一个（eglWant）★：退回 `want` 会把普通 CALayer 交给 ANGLE，
            //   它会建出一块「假表面」（返回 0x1、每帧采样恒 0）—— 真机 0eead9a 就是这条。
            newSurf = gEglCreateWindowSurface(gDpy, gCfg,
                                              a2_gl_bridge_window_arg(hostWinBoxPtr, eglWant), NULL);
        }
    }
    if (newSurf == A2_EGL_NO_SURFACE) {
        a2_log_f(@"[A2-GLBRIDGE] ★警告★：改绑失败 —— eglCreateWindowSurface(GLFW 宿主视图) 返回 NO_SURFACE"
                 @"（eglError=0x%x；句柄=%p）⇒ 继续用原表面，不阻断启动",
                 (unsigned) (gEglGetError ? gEglGetError() : 0), want);
        gRebindState = 2;
        return;
    }
    if (!gEglMakeCurrent(gDpy, newSurf, newSurf, gCtx)) {
        a2_log_f(@"[A2-GLBRIDGE] ★警告★：改绑失败 —— 新表面 eglMakeCurrent 返回 false（eglError=0x%x；"
                 @"surface=%p）⇒ 销毁新面，继续用原表面，不阻断启动",
                 (unsigned) (gEglGetError ? gEglGetError() : 0), (void *)newSurf);
        if (gEglDestroySurface != NULL) gEglDestroySurface(gDpy, newSurf);
        gRebindState = 2;
        return;
    }

    A2EGLSurface oldSurf = gSurf;
    gSurf = newSurf;                                      // ★此后的 make_current / 帧动作都用新面★
    // ★2026-10-31 判据★ 改绑成功：把新旧表面与宿主都打出来。
    //   真机（5070717）：像素采样 R239 G50 B61 说明游戏在画，但屏幕黑 ⇒
    //   必须确认这一行给出的 newSurf 是否已经从「启动器图层」换到了「CAMetalLayer」。
    // ★2026-12-05 lastlog-147★ 这里必须传 **gameView（UIView）**，不能传 want（layer）：
    //   force_layer_visible 走的是 UIView 的 window/alpha/superview/bringSubviewToFront；
    //   传 CAMetalLayer 会在 KVC 取 alpha 时抛异常，hidden/opacity/zPosition 与“提到最前”
    //   全部被跳过（真机日志：`图层可见性核对失败：@`）。
    //   eglWant 仍是真正的 CAMetalLayer，第二个参数不变。
    a2_gl_bridge_raise_host_window(gameView);   // ★层级核对★ level<0 时抬到可见层（否则画了也黑）
    a2_gl_bridge_force_layer_visible(gameView, eglWant);   // ★可见性核对 + 强制可见★
    // ★可见性补丁会按「视图 bounds × contentScale」重写 drawableSize★（见 force_layer_visible），
    //   而本层可能带着渲染倍率（gWidthPixels = 表面像素 × 倍率）⇒ 在这条路线上把口径再校回一次，
    //   保证「请求 / 图层 / 实现回报」三者同源。
    gSurfaceLayer = eglWant;
    if (a2_gl_bridge_mg_angle_route()) {
        a2_gl_bridge_force_drawable_px(gSurfaceLayer, gWidthPixels, gHeightPixels, "改绑后口径校正");
        a2_gl_bridge_log_surface_probe(gameView, gSurfaceLayer, newSurf, "改绑建面后");
    }
    a2_log_f(@"[A2-GLBRIDGE] ★改绑成功★ 旧 surface=%p ⇒ 新 surface=%p（宿主=%p class=%s）",
             (void *)oldSurf, (void *)newSurf, (void *)eglWant,
             (eglWant != NULL) ? NSStringFromClass([(__bridge id)eglWant class]).UTF8String : "(null)");
    {
        // ★改绑成功必须留痕★：黑屏排查时要能确认「surface 换没换、换成谁」。
        const char *cls = "?";
        if (eglWant != NULL) {
            @try { cls = NSStringFromClass([(__bridge id)eglWant class]).UTF8String; }
            @catch (__unused NSException *e) { cls = "(not-objc)"; }
        }
        a2_log_f(@"[A2-GLBRIDGE] 改绑成功：新 surface=%p（旧=%p）renderable=%p class=%s drawable=%dx%d 像素",
                 (void *)newSurf, (void *)oldSurf, eglWant, cls, gWidthPixels, gHeightPixels);
    }
    gBoundRenderable = want;
    if (gEglDestroySurface != NULL && oldSurf != A2_EGL_NO_SURFACE) {
        gEglDestroySurface(gDpy, oldSurf);                // 旧的（启动器图层）面此时已不是当前面
    }
    gRebindState = 1;

    // ★判据行（真机 grep 这一行即可确认改绑生效）★
    a2_log_f(@"[A2-GLBRIDGE] ★重绑到 GLFW 宿主视图★ view=%s level=%.0f bounds=%.0fx%.0f（首次 make_current）",
             NSStringFromClass([(__bridge id) gameView class]).UTF8String,
             a2_gl_bridge_window_level(a2_gl_bridge_view_window(gameView)),
             b.width, b.height);
}

/// ★帧回调体★：本层每帧做一次可判据的可用性动作，并按**当前渲染倍率的 drawable 像素尺寸**
/// 清屏/呈现（[FRAME-PERF]）。调用点：`a2_gl_bridge_attach`（附着后立即渲染一帧）与
/// `a2_gl_bridge_present_frame`（启动链的基线帧循环）。
///
/// ★缩小的是这里的像素数，不是逻辑尺寸★：宿主表面里点尺寸（widthPoints/heightPoints）没动，
/// drawable 像素（gWidthPixels/gHeightPixels）已是「表面像素 × 渲染倍率」——
/// 本函数把这些像素设进 viewport/scissor、再清屏，就是「分辨率缩放真的落到帧上」的那一处。
///
/// ★为什么清成透明 (0,0,0,0) 而不是实色★：宿主表面当前是承载游戏的宿主窗口，
/// 实色清屏会让 UI 整块变黑（可见破坏）；透明清屏同样能证明「上下文可用」，
/// 且视觉上通常无变化 —— 证据由 scissor 读回 + 判据行 + glGetError 承担。
/// ★游戏是否已开始自己提交帧★（a2_gl_bridge_swap_buffers 被调用过）。
/// 一旦为真，预览用的「清屏+swap」循环必须让路，否则会把游戏画好的帧擦成纯黑。
static int gGamePresented = 0;

static void a2_gl_bridge_frame_work(void) {
    if (!gAttached) return;
    if (gGamePresented) return;   // 游戏在画 ⇒ 本层不再清屏/呈现

    // ★首次 make_current 的表面改绑★（游戏页盖在黑底上 ⇒ 必须改挂到 GLFW 宿主视图）
    const double t_start = CFAbsoluteTimeGetCurrent();
    a2_gl_bridge_ensure_game_view_surface();
    const double t_surf = CFAbsoluteTimeGetCurrent();

    // ★2026-10-18 真机证据★ EGL 上下文同一时刻只能绑在【一个】线程上。
    //   我们过去在附着时 eglMakeCurrent 后一直占着它 ⇒ MC 渲染线程调
    //   glfwMakeContextCurrent 得到 FAILED ⇒ MC 侧 GL.createCapabilities 抛
    //   "There is no OpenGL context current in the current thread"。
    //   ⇒ 本层每帧【借用】上下文：进来绑定，画完立刻归还（NO_SURFACE/NO_CONTEXT）。
    if (gEglMakeCurrent != NULL) gEglMakeCurrent(gDpy, gSurf, gSurf, gCtx);
    const double t_makec = CFAbsoluteTimeGetCurrent();

    gFrameCount++;
    // ★[A2-MG-PRESENT] 判据快照（每 60 帧一行，只读）★
    //   本函数就是「游戏还没开始 swap 时的预览出帧路径」⇒ 它还在跑而 swap 计数为 0，
    //   是情况 ① 的直接证据（26.x 自己呈现，我们这条链没被调用）。
    if ((gFrameCount % 60) == 0) a2_gl_bridge_present_snapshot("预览帧每 60 帧");
    uint32_t glErr = 0;

    const int w = gWidthPixels;    // = 缩放后的 drawable 宽（像素）
    const int h = gHeightPixels;   // = 缩放后的 drawable 高（像素）

    // ---- ① 按缩放后的像素尺寸设 viewport / scissor（清屏与后续绘制都落在这个区域里）----
    // ★尺寸为空时绝不写 viewport★：`glViewport(0,0,0,0)` 会把上下文锁在零面积上，
    //   之后游戏再怎么画都不可见（真机 lastlog-324 的「viewport=0,0 0x0」就是这个后果）。
    if (w > 0 && h > 0) {
        if (gGLViewport != NULL) gGLViewport(0, 0, w, h);
        if (gGLEnable != NULL)   gGLEnable(A2_GL_SCISSOR_TEST);
        if (gGLScissor != NULL)  gGLScissor(0, 0, w, h);
    } else if (a2_gl_bridge_mg_angle_route()) {
        static int a2ZeroDrawableLogged = 0;
        if (!a2ZeroDrawableLogged) {
            a2ZeroDrawableLogged = 1;
            a2_log_criterion(@"[A2-EGL-PROBE] ★本层 drawable 为空★（%dx%d）⇒ 本帧不写 viewport/scissor"
                             @"（判据见 [A2-EGL-PROBE] 的建面探针）", w, h);
        }
    }

    if (gGLClearColor != NULL) gGLClearColor(0.0f, 0.0f, 0.0f, 0.0f);
    if (gGLClear != NULL)      gGLClear(A2_GL_COLOR_BUFFER_BIT);
    const double t_clear = CFAbsoluteTimeGetCurrent();

    // ---- ② ★可核对证据★：读回 scissor box（= 本帧真正被清屏/绘制的像素区域）----
    //   与 gWidthPixels/gHeightPixels 一致 ⇒ 「本帧确实按缩放尺寸清屏」有据可查；
    //   实现不提供 glGetIntegerv/glScissor 时退回报请求值，并在判据行点明「无读回」。
    int clearW = w, clearH = h;
    BOOL boxReadBack = NO;
    if (gGLGetIntegerv != NULL && gGLScissor != NULL) {
        int scissorBox[4] = { 0, 0, 0, 0 };
        gGLGetIntegerv(A2_GL_SCISSOR_BOX, scissorBox);
        clearW = scissorBox[2];
        clearH = scissorBox[3];
        boxReadBack = YES;
    }
    if (gGLDisable != NULL) gGLDisable(A2_GL_SCISSOR_TEST);   // ★还原状态★：不把 scissor 留给后续使用者

    if (gEglSwapBuffers != NULL) gEglSwapBuffers(gDpy, gSurf);
    // ★2026-10-18 真机证据★ 渲染器 = MobileGlues 时 glGetError 会打进它尚未初始化的
    //   跳转表 ⇒ pc=0x0 SIGSEGV（libmobileglues.dylib+0x3e4f8 glGetError+0x14）。
    //   这句只为打判据行，不值得为它崩，所以该后端下跳过（其余后端照旧）。
    //   ★判据来源只有一处★（a2_gl_bridge_is_mobileglues），不各写一份字面量。
    BOOL backendIsMG = (a2_gl_bridge_is_mobileglues() != 0);
    if (gGLGetError != NULL && !backendIsMG) glErr = gGLGetError();

    // ---- ③ 记进帧性能判据（中立数值；draw=1 = 本帧一次清屏；shaderNew=0 = 本层不建着色器/管线）----
    a2_frame_perf_record_frame(1, 0, (gEglSwapBuffers != NULL) ? 1 : 0, clearW, clearH);

    // ★首帧通知★ 第 60 帧（约 1 秒）时通知 UI 撤启动遮罩：此时游戏确实在画了。
    if (gFrameCount == 60) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"A2GameFirstFrame" object:nil];
        });
    }
    a2_log_f(@"%s 帧回调 #%d 已按缩放尺寸清屏/呈现（drawable=%dx%d 像素；scissor 读回=%dx%d %s）"
             "glGetError=0x%x ⇒ %s（surface=%p）",
             A2GlBridgeJudgementTag, gFrameCount, w, h, clearW, clearH,
             boxReadBack ? "[已读回]" : "[实现无读回，报请求值]",
             (unsigned)glErr,
             (glErr == 0) ? "GL 上下文可用" : "★GL 上下文报错★",
             (void *)gSurf);

    if (gFrameCb != NULL) gFrameCb(gFrameUser);
    // ★2026-11-07 lastlog-236★ 单帧固定 605ms ⇒ 分段计时，指出钱花在哪一段
    {
        const double t_cb = CFAbsoluteTimeGetCurrent();
        const double total = (t_cb - t_start) * 1000.0;
        if (total > 50.0 || gFrameCount <= 3) {
            a2_log_f(@"[A2-FRAME-TIME] 帧 #%d 共 %.1fms（surface=%.1f makec=%.1f clear=%.1f cb=%.1f）",
                     gFrameCount, total,
                     (t_surf - t_start) * 1000.0,
                     (t_makec - t_surf) * 1000.0,
                     (t_clear - t_makec) * 1000.0,
                     (t_cb - t_clear) * 1000.0);
        }
    }

    // ★归还上下文★：把本线程的 current 解绑，MC 的渲染线程才绑得上。
    if (gEglMakeCurrent != NULL) gEglMakeCurrent(gDpy, NULL, NULL, NULL);
}

// ============================================================================
//  公开 API
// ============================================================================

// ★2026-10-18 真机证据★ MC 报 "There is no OpenGL context current in the current thread"
//   （GL.createCapabilities ← GlDevice.<init> ← Minecraft.<init>）。
//   原因：EGL 上下文只在建窗口的线程里创建过，Java 渲染线程从未 eglMakeCurrent。
//   本函数把已有上下文设为【调用线程】的当前上下文 —— 由 GLFW 桥的 MakeContextCurrent 调用。
int a2_gl_bridge_make_current(void) {
    if (gEglMakeCurrent == NULL || gDpy == A2_EGL_NO_DISPLAY || gCtx == A2_EGL_NO_CONTEXT) {
        a2_log_f(@"[A2-GLBRIDGE] makeCurrent 跳过：display/context 未就绪");
        return -1;
    }
    // ★首次 make_current：若还绑在启动器图层上，先把表面改挂到 GLFW 宿主视图★（只做一次）
    a2_gl_bridge_ensure_game_view_surface();
    A2EGLBoolean ok = gEglMakeCurrent(gDpy, gSurf, gSurf, gCtx);
    a2_log_f(@"[A2-GLBRIDGE] makeCurrent -> %s", ok ? "OK" : "FAILED");
    // ★2026-12-12 lastlog-218★ SFPEW 的 eglMakeCurrent 返回 false，但 MG 的 makeCurrent
    //   成功后必须把同一个 context 登记给 SFPEW；否则它的 registry 恒空，
    //   LWJGL 的 GL.createCapabilities 仍报 No context。
    if (ok && gSfpewTier && !gSfpewStandalone) {
        a2_sfpew_host_note_context((void *)gCtx);
    }
    // ★2026-12-06 lastlog-166★ 老 Air 的 init 时点：最终游戏表面 makeCurrent 成功之后。
    //   这里才注册解析器并 initialize_gl4es；attach 阶段的临时表面不初始化。
    if (ok && a2_gl_bridge_is_gl4es_family()) {
        A2PFN_set_getprocaddress setResolver =
            (A2PFN_set_getprocaddress)dlsym(gRendererHandle, "set_getprocaddress");
        if (setResolver != NULL) setResolver(a2_gl_bridge_gles_getprocaddress);
        int initRC = a2_gl_bridge_krypton_initialize();
        static int sLogged = 0;
        if (!sLogged) {
            sLogged = 1;
            a2_log_criterion(@"[A2-RENDERER] NG-GL4ES 初始化 rc=%d（最终 surface=%p；context=%p 已 current）%s",
                             initRC, (void *)gSurf, (void *)gCtx,
                             (initRC == 0) ? " ⇒ 已在最终游戏表面上初始化"
                                           : " ⇒ ★缺 initialize_gl4es 入口★");
        }
    }
    // ★MG 引导★：上下文刚在**本线程**成为 current（上面那一步若做过首次重绑，此时绑的就是游戏视图）
    //   ⇒ 与老 Air 同一时点调一次 `mg_init_gles`（内部 caps 检测必须有当前上下文）。
    //   幂等：`gMgInitGlesDone` 置位后这里就是空操作；★失败只记日志，不影响返回值★。
    if (ok) a2_gl_bridge_mg_init_gles_if_needed("首次 make_current（glfwMakeContextCurrent）成功");
    // ★[A2-MG-PRESENT] 一次性快照（只读）★：保证每次启动都至少有一组三行判据落地。
    //   没有它的话，情况 ①（swap 从未被调用 + 预览循环也没跑）在日志里会是**完全沉默**，
    //   沉默无法区分「探针没编进去」和「swap 真的一次没被调用」。
    if (ok) {
        static int a2PresentBootSnapshotDone = 0;
        if (!a2PresentBootSnapshotDone) {
            a2PresentBootSnapshotDone = 1;
            a2_gl_bridge_present_snapshot("首次 make_current");
        }
    }
    return ok ? 0 : -2;
}

/// ★供 glfwSwapBuffers 调用★：只做「把当前表面 swap 上屏」，不碰 viewport/scissor、
/// 不清屏、不改上下文绑定 —— 内容由游戏自己画，我们只负责提交。
/// 见 a2_gl_bridge.h 的说明。★唯一调用点★：metallum 后端安装时取呈现目标。
void *a2_gl_bridge_renderable_for_game_view(void) {
    void *view = a2_glfw_window_game_view();
    if (view == NULL) return NULL;
    return a2_gl_bridge_metal_layer_for(a2_gl_bridge_renderable_handle(view));
}

/// metallum 后端「立刻收帧并呈现」（实现见 a2_gl2_backend_metallum.m）
extern void a2gl2_metallum_present_now(void);

/// ★2026-12-05 lastlog-162★ 一次性像素取证（只读 swap#120）。
///   目的：draw 数量已经证明 KW 在发 DrawElements；这里回答“画出来的像素是不是全黑”。
///   FBO 0 的 readback 在 ANGLE/Metal 上曾有过低频 SIGBUS（老 Air 第 46 次读才踩中），
///   这里只在第 120 次 swap 读 6 个点，读完即止，不做逐帧回读。
static void a2_gl_debug_readback(unsigned long swapIndex) {
    (void)swapIndex;
    if (gGlesHandle == NULL) return;
    typedef void (*A2PFN_glFinish)(void);
    typedef void (*A2PFN_glReadPixels)(int, int, int, int, unsigned, unsigned, void *);
    A2PFN_glFinish fin = (A2PFN_glFinish)dlsym(gGlesHandle, "glFinish");
    A2PFN_glReadPixels rp = (A2PFN_glReadPixels)dlsym(gGlesHandle, "glReadPixels");
    if (rp == NULL) return;
    const int w = gWidthPixels, h = gHeightPixels;
    if (w < 8 || h < 8) return;
    if (fin != NULL) fin();
    const int pts[6][2] = {
        { w / 2,     h / 2     },
        { w / 4,     h / 2     },
        { w * 3 / 4, h / 2     },
        { w / 2,     h / 4     },
        { w / 2,     h * 3 / 4 },
        { w / 8,     h / 8     },
    };
    for (int i = 0; i < 6; i++) {
        unsigned char px[4] = {0, 0, 0, 0};
        rp(pts[i][0], pts[i][1], 1, 1, 0x1908 /*RGBA*/, 0x1401 /*UNSIGNED_BYTE*/, px);
        a2_log_criterion(@"[A2-GL-READ] #%d (%d,%d) = %u,%u,%u,%u",
                         i, pts[i][0], pts[i][1], px[0], px[1], px[2], px[3]);
    }
}

/// ★2026-12-05 lastlog-161★ 呈现/内容二分测试。
///   在 swap 前把默认帧缓冲的左上角清成 200x200 左右的品红方块，只做
///   swap#90..210。判读：
///     · 屏幕出现品红方块 ⇒ 默认帧缓冲确实上屏，黑的是游戏内容；
///     · 一点品红都没有 ⇒ 画到的 surface/图层不是屏幕上这一块。
///   保存并恢复 scissor / clearColor，不把状态留给游戏。
static void a2_gl_debug_marker(unsigned long swapIndex) {
    (void)swapIndex;
    if (gGLClear == NULL || gGLClearColor == NULL || gGLEnable == NULL ||
        gGLDisable == NULL || gGLScissor == NULL || gGLGetIntegerv == NULL) return;
    int fbo = -1;
    gGLGetIntegerv(0x8CA6 /*GL_FRAMEBUFFER_BINDING*/, &fbo);
    if (fbo != 0) return;   // 游戏在离屏 FBO 时不抢
    const int w = gWidthPixels, h = gHeightPixels;
    if (w < 16 || h < 16) return;

    int scissor[4] = {0, 0, 0, 0};
    int scissorOn = 0;
    gGLGetIntegerv(0x0C10 /*GL_SCISSOR_BOX*/, scissor);
    gGLGetIntegerv(0x0C11 /*GL_SCISSOR_TEST*/, &scissorOn);

    float oldClear[4] = {0.0f, 0.0f, 0.0f, 1.0f};
    typedef void (*A2PFN_glGetFloatv)(unsigned, float *);
    A2PFN_glGetFloatv getfv = gGlesHandle
        ? (A2PFN_glGetFloatv)dlsym(gGlesHandle, "glGetFloatv") : NULL;
    if (getfv != NULL) getfv(0x0C22 /*GL_COLOR_CLEAR_VALUE*/, oldClear);

    int mw = w / 8; if (mw < 80) mw = 80; if (mw > w) mw = w;
    int mh = h / 8; if (mh < 80) mh = 80; if (mh > h) mh = h;
    gGLEnable(0x0C11);
    gGLScissor(0, h - mh, mw, mh);      // GL 原点在左下 ⇒ 视觉左上角
    gGLClearColor(1.0f, 0.0f, 1.0f, 1.0f);
    gGLClear(0x4000 /*GL_COLOR_BUFFER_BIT*/);
    gGLClearColor(oldClear[0], oldClear[1], oldClear[2], oldClear[3]);
    gGLScissor(scissor[0], scissor[1], scissor[2], scissor[3]);
    if (!scissorOn) gGLDisable(0x0C11);

    static int logged = 0;
    if (!logged) {
        logged = 1;
        a2_log_criterion(@"[A2-GL-MARK] swap#%lu 左上角品红方块已画：%dx%d @ (0,%d) drawable=%dx%d",
                         swapIndex, mw, mh, h - mh, w, h);
    }
}

void a2_gl_bridge_swap_buffers(void) {
    if (!gAttached) return;

    // ★[A2-MG-PRESENT] 判据1/3★（只读计数，不改任何分支）
    //   判据1：本函数被调用了几次 —— 26.x 黑屏时先看这个数：
    //          0 ⇒ 我们的 swap 根本没被调用（26.x 自己呈现，情况 ①）；
    //          >0 ⇒ 呈现链路是通的，问题在内容/drawable（情况 ②）。
    //   每 60 次一行；第 1 次即刻打（默认可见，不需要设任何开关）。
    gA2PresentSwapCalls++;
    gA2PresentEntryHits++;
    gA2PresentLastSurf  = (void *)gSurf;
    gA2PresentLastLayer = gSurfaceLayer;
    if ((gA2PresentSwapCalls % 60) == 1) {
        a2_gl_bridge_present_log_swap();
        a2_gl_bridge_present_log_framehook();
    }

    // ★2026-11-07 真机 lastlog-235★ 一进 swap 就让预览循环让路。
    //   原来 gGamePresented 是在 swap **成功之后**才置位；MC 第一次 swap 若卡住，
    //   预览线程会继续清屏+呈现（日志里 600ms 一帧），两个线程抢同一个 drawable ⇒ 互相等死。
    //   现在改为「开始 swap 就置位」：预览立刻停，只留 MC 一个呈现者。
    if (!gGamePresented) {
        gGamePresented = 1;
        a2_log_f(@"[A2-GLBRIDGE] 游戏开始 swap ⇒ 预览循环立即让路（不再等 swap 成功）");
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"A2GameFirstFrame" object:nil];
        });
    }

    // ★2026-12-05 lastlog-151★ 黑屏判据：swap 前 FBO / viewport / program / VAO。
    //   只在第 1 与第 120 次 swap 各打一发（只读，不改状态）。
    //   若 FBO != 0 ⇒ 游戏在画离屏 FBO，默认帧缓冲没人呈现 ⇒ 黑；
    //   若 viewport 为 0x0 ⇒ 画了也不可见。
    if ((gA2PresentSwapCalls == 1 || gA2PresentSwapCalls == 120) && gGLGetIntegerv != NULL) {
        int fbo = 0, rbo = 0, dbo = 0, prog = 0, vao = 0;
        int vp[4] = {0, 0, 0, 0};
        gGLGetIntegerv(0x8CA6, &fbo);   // GL_FRAMEBUFFER_BINDING
        gGLGetIntegerv(0x8CAA, &rbo);   // GL_READ_FRAMEBUFFER_BINDING
        gGLGetIntegerv(0x8CA8, &dbo);   // GL_DRAW_FRAMEBUFFER_BINDING
        gGLGetIntegerv(0x0BA2, vp);     // GL_VIEWPORT
        gGLGetIntegerv(0x8B8D, &prog);  // GL_CURRENT_PROGRAM
        gGLGetIntegerv(0x85B5, &vao);   // GL_VERTEX_ARRAY_BINDING
        a2_log_f(@"[A2-GL-FBO] swap#%lu 前：FBO=%d read=%d draw=%d viewport=%d,%d %dx%d program=%d vao=%d",
                 gA2PresentSwapCalls, fbo, rbo, dbo, vp[0], vp[1], vp[2], vp[3], prog, vao);
    }
    if (a2_gl_diag_enabled() &&
        (gA2PresentSwapCalls == 1 || gA2PresentSwapCalls == 120 || gA2PresentSwapCalls == 180)) {
        a2_log_f(@"[A2-GL-DRAW] swap#%lu：DrawElements=%lu DrawArrays=%lu Clear=%lu",
                 gA2PresentSwapCalls, gA2CountDrawElements, gA2CountDrawArrays, gA2CountClear);
    }

    // ★2026-11-07 真机 lastlog-216★ MC 每帧 swap 时把 metallum 的帧收掉并呈现到 layer。
    //   不收帧 ⇒ 只在 offscreen colorTex 上画 ⇒ 屏幕全黑。
    a2gl2_metallum_present_now();
    // ★2026-12-06 lastlog-165★ 读回 RGB=0、alpha 有值：先怀疑颜色写掩码。
    //   glColorMask 曾在 KW 的 GLES1 拒绝表里被误伤（lastlog-136），若 RGB 三位
    //   一直是 0，所有绘制都只写 alpha ⇒ 屏幕纯黑但读回 alpha 有梯度。
    //   每帧读回 GL_COLOR_WRITEMASK；只有 RGB 全 0 时才强制恢复，并只记一次。
    if (gGLGetIntegerv != NULL && gGlesHandle != NULL) {
        typedef void (*A2PFN_glColorMask)(unsigned char, unsigned char,
                                          unsigned char, unsigned char);
        static A2PFN_glColorMask sColorMask = NULL;
        static int sLastMask[4] = {-1, -1, -1, -1};
        static int sForced = 0;
        if (sColorMask == NULL) {
            sColorMask = (A2PFN_glColorMask)dlsym(gGlesHandle, "glColorMask");
        }
        int mask[4] = {1, 1, 1, 1};
        gGLGetIntegerv(0x0C23 /*GL_COLOR_WRITEMASK*/, mask);
        if (mask[0] != sLastMask[0] || mask[1] != sLastMask[1] ||
            mask[2] != sLastMask[2] || mask[3] != sLastMask[3]) {
            sLastMask[0] = mask[0]; sLastMask[1] = mask[1];
            sLastMask[2] = mask[2]; sLastMask[3] = mask[3];
            a2_log_f(@"[A2-GL-MASK] swap#%lu 颜色写掩码 R=%d G=%d B=%d A=%d",
                     gA2PresentSwapCalls, mask[0], mask[1], mask[2], mask[3]);
        }
        if (sColorMask != NULL && !mask[0] && !mask[1] && !mask[2]) {
            sColorMask(1, 1, 1, 1);
            if (!sForced) {
                sForced = 1;
                a2_log_criterion(@"[A2-GL-MASK] ★RGB 写掩码全 0 ⇒ 已强制恢复 1,1,1,1（原 A=%d）★",
                                 mask[3]);
            }
        }
    }
    // ★2026-12-05 lastlog-164★ 改成「首帧后 20~30 秒」触发，不再依赖 swap#120：
    //   这份日志只跑到 20 次 swap，按帧号永远等不到读回/品红方块。
    if (a2_gl_diag_enabled()) {
        static double sFirstSwapTime = 0.0;
        static int    sReadbackDone   = 0;
        const double now = CFAbsoluteTimeGetCurrent();
        if (sFirstSwapTime == 0.0) sFirstSwapTime = now;
        const double age = now - sFirstSwapTime;
        if (age >= 20.0 && age <= 30.0) a2_gl_debug_marker(gA2PresentSwapCalls);
        if (age >= 30.0 && !sReadbackDone) {
            sReadbackDone = 1;
            a2_gl_debug_readback(gA2PresentSwapCalls);
        }
    }
    if (gEglSwapBuffers != NULL && gDpy != NULL && gSurf != NULL) {
        // ★2026-10-31 黑屏判定★ 提交前读中心 1 个像素（每 60 次打一行）：
        //   非 0/0/0 ⇒ 画面确实在画，问题在「呈现到图层」；
        //   恒 0/0/0 ⇒ 根本没画，问题在「渲染/上下文」。
        //   只用 GLES2 就有的 glReadPixels，不需要 FBO/扩展。
        // ★上下文归属判据（每 60 次一行）★：MC 是否真的在【我们的】上下文/表面上画。
        //   真机 ede2f52：surface=0x1（假）且像素恒 0 ⇒ 有可能 MC 用的是另一个 context。
        static unsigned long a2_ctxProbeN = 0;
        if ((++a2_ctxProbeN % 60) == 1) {
            typedef void *(*A2PFN_eglGetCurrentContext)(void);
            typedef void *(*A2PFN_eglGetCurrentSurface)(int);
            A2PFN_eglGetCurrentContext curCtxFn =
                (A2PFN_eglGetCurrentContext)dlsym(RTLD_DEFAULT, "eglGetCurrentContext");
            A2PFN_eglGetCurrentSurface curSurfFn =
                (A2PFN_eglGetCurrentSurface)dlsym(RTLD_DEFAULT, "eglGetCurrentSurface");
            void *curCtx = curCtxFn ? curCtxFn() : NULL;
            void *curSurf = curSurfFn ? curSurfFn(0x305A /*EGL_READ*/) : NULL;
            a2_log_f(@"[A2-GLBRIDGE] 上下文归属 #%lu：当前 ctx=%p surf=%p ｜ 本层 gCtx=%p gSurf=%p %s",
                     a2_ctxProbeN, curCtx, curSurf, (void *)gCtx, (void *)gSurf,
                     (curCtx == (void *)gCtx) ? "（同一上下文 ⇒ 画在本层表面）"
                                              : "（★不同上下文 ⇒ MC 画在别处★）");
        }
        // ★2026-11-07 hs_err_pid1575 + lastlog-236★ 像素采样默认关闭。
        //   两个实证后果：
        //     ① glReadPixels 在 ANGLE/Metal 上强制 GPU 同步 ⇒ 每帧固定 605ms（1.7fps）
        //     ② 真机 SIGBUS：libGLESv2 → rx::FramebufferMtl::getImplementationColorReadFormat
        //   ⇒ 只在显式设了 A2_PX_PROBE=1 时才采样（排查用），正常启动不再读像素。
        static unsigned long a2_pxProbeN = 0;
        if (getenv("A2_PX_PROBE") != NULL && (++a2_pxProbeN % 60) == 1) {
            typedef void (*A2PFN_glReadPixels)(int, int, int, int, unsigned, unsigned, void *);
            // ★从 GL 层句柄取★：flat namespace 可能解析到系统 GLES（MG 报过 SYMBOL THEFT），
            //   那样读的就不是 MC 实际绘制用的那条链路 ⇒ 恒 0 是假象。
            void *glLayerHandle = gRendererHandle;
            A2PFN_glReadPixels rp = glLayerHandle
                ? (A2PFN_glReadPixels)dlsym(glLayerHandle, "glReadPixels") : NULL;
            const char *rpSrc = "GL层句柄";
            if (rp == NULL) {
                rp = (A2PFN_glReadPixels)dlsym(RTLD_DEFAULT, "glReadPixels");
                rpSrc = "RTLD_DEFAULT";
            }
            if (rp != NULL && gWidthPixels > 2 && gHeightPixels > 2) {
                unsigned char px[4] = { 0, 0, 0, 0 };
                rp(gWidthPixels / 2, gHeightPixels / 2, 1, 1, 0x1908 /*GL_RGBA*/, 0x1401 /*GL_UNSIGNED_BYTE*/, px);

                a2_log_f(@"[A2-GLBRIDGE] 采样中心像素 #%lu = R%u G%u B%u A%u（全 0 ⇒ 没画；非 0 ⇒ 画了没上屏）",
                         a2_pxProbeN, px[0], px[1], px[2], px[3]);
                a2_log_f(@"[A2-GLBRIDGE] 像素采样来源=%s handle=%p", rpSrc, glLayerHandle);
            }
        }
        if (!gGamePresented) {
            gGamePresented = 1;   // 第一次由游戏提交 ⇒ 停掉预览清屏循环
            a2_log_f(@"[A2-GLBRIDGE] 游戏已开始提交帧 ⇒ 预览清屏循环让路（首次 glfwSwapBuffers）");
            // ★2026-11-01 真机反馈★ 启动遮罩原来只等「预览帧回调第 60 帧」的通知；
            //   而一旦游戏开始自己提交帧，预览循环立刻停 ⇒ 计数到不了 60 ⇒ 遮罩永不撤。
            //   真正该通知的时刻是「游戏第一次提交帧」——就在这里补发（只发一次）。
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSNotificationCenter.defaultCenter postNotificationName:@"A2GameFirstFrame" object:nil];
            });
        }
        // ★2026-11-01 黑屏根因★ swap 时线程上没有 EGL 上下文（真机：eglGetCurrentContext()=0x0），
        //   于是 eglSwapBuffers 提交不到宿主层 ⇒ 画面永远上不了屏。
        //   这里先确保绑定，再提交，并把返回值/错误一起打出来（每 60 次一行）。
        typedef void *(*A2PFN_eglGetCurrentContextS)(void);
        typedef int (*A2PFN_eglGetErrorS)(void);
        typedef void *(*A2PFN_eglGetCurrentSurfaceS)(int);
        // ★2026-11-08 改用自家 EGL 句柄解析★ RTLD_LOCAL 下 RTLD_DEFAULT 拿不到 egl*，
        //   之前读到 ctx=0x0 是误判；顺带取「当前真正绑定的 surface」用于交换。
        void *eglSymHandle = (gEglHandle != NULL) ? gEglHandle : gGlesHandle;
        void *glSymH = (gGlesHandle != NULL) ? gGlesHandle : gRendererHandle;
        void *curCtxS = NULL;
        void *curSurfS = NULL;
        A2PFN_eglGetCurrentContextS getCurS =
            eglSymHandle ? (A2PFN_eglGetCurrentContextS)dlsym(eglSymHandle, "eglGetCurrentContext") : NULL;
        if (getCurS != NULL) curCtxS = getCurS();
        A2PFN_eglGetCurrentSurfaceS getSurfS =
            eglSymHandle ? (A2PFN_eglGetCurrentSurfaceS)dlsym(eglSymHandle, "eglGetCurrentSurface") : NULL;
        if (getSurfS != NULL) curSurfS = getSurfS(0x305A /*EGL_DRAW*/);
        // ★黑屏定位诊断（2026-11-08）★ 每 60 次 swap 读 framebuffer 绑定 / viewport / 采样一个像素
        {
            static int a2SwapDiagN = 0;
            // ★2026-12-05 lastlog-68★ 这条 glReadPixels 在 ANGLE/Metal 上会 SIGBUS
            //   (rx::FramebufferMtl::getImplementationColorReadFormat)。必须只在
            //   显式 A2_PX_PROBE=1 时采样；默认绝不读像素。
            if (getenv("A2_PX_PROBE") != NULL && (a2SwapDiagN++ % 60) == 0) {
                typedef void (*A2PFN_glGetIntegerv)(unsigned int, int *);
                typedef void (*A2PFN_glReadPixels)(int, int, int, int, unsigned int, unsigned int, void *);
                void *glDiagHandle = (gGlesHandle != NULL) ? gGlesHandle : gRendererHandle;
                A2PFN_glGetIntegerv gi = glDiagHandle ? (A2PFN_glGetIntegerv)dlsym(glDiagHandle, "glGetIntegerv") : NULL;
                A2PFN_glReadPixels rp = glDiagHandle ? (A2PFN_glReadPixels)dlsym(glDiagHandle, "glReadPixels") : NULL;
                int vp[4] = {0, 0, 0, 0};
                int fb = -1;
                unsigned char px[4] = {0, 0, 0, 0};
                if (gi != NULL) { gi(0x0BA2, vp); gi(0x8CA6, &fb); }
                if (rp != NULL) { rp(1, 1, 1, 1, 0x1908, 0x1401, px); }
                a2_log_f(@"[A2-GLBRIDGE] swap 诊断 fb=%d viewport=%d,%d,%d,%d px=%02x%02x%02x",
                         fb, vp[0], vp[1], vp[2], vp[3], px[0], px[1], px[2]);
                typedef const unsigned char *(*A2PFN_glGetString2)(unsigned int);
                A2PFN_glGetString2 gs2 = glDiagHandle ? (A2PFN_glGetString2)dlsym(glDiagHandle, "glGetString") : NULL;
                const char *rndr2 = (gs2 != NULL) ? (const char *)gs2(0x1F01) : NULL;
                const char *vers2 = (gs2 != NULL) ? (const char *)gs2(0x1F02) : NULL;
                a2_log_f(@"[A2-GLBRIDGE] GL 实现 renderer=%s version=%s", rndr2 ? rndr2 : "(null)", vers2 ? vers2 : "(null)");
            }
        }

        if (curCtxS != (void *)gCtx) {
            int brc = a2_gl_bridge_make_current();
            a2_log_f(@"[A2-GLBRIDGE] ★swap 前补绑定★ 原 ctx=%p ⇒ make_current rc=%d（本层 gCtx=%p gSurf=%p）",
                     curCtxS, brc, (void *)gCtx, (void *)gSurf);
        }
        // ★2026-11-08 帧内容探针★（黑屏定位，唯一目的：回答"MC 到底画没画进这块 surface"）
        //   每 60 帧读一次：当前 FBO 绑定 / viewport / 中心像素。
        //   中心像素非黑 ⇒ 画进来了，问题在呈现；一直是 0 ⇒ 绘制没落在我们的 surface 上。
        {
            typedef void (*A2PFN_gi)(unsigned int, int *);
            typedef void (*A2PFN_rp)(int, int, int, int, unsigned int, unsigned int, void *);
            void *pxHandle = (gGlesHandle != NULL) ? gGlesHandle : gRendererHandle;
            A2PFN_gi pgi = pxHandle ? (A2PFN_gi)dlsym(pxHandle, "glGetIntegerv") : NULL;
            A2PFN_rp prp = pxHandle ? (A2PFN_rp)dlsym(pxHandle, "glReadPixels") : NULL;
            static unsigned long a2_pxN = 0;
            if (getenv("A2_PX_PROBE") != NULL && pgi && prp && ((a2_pxN++ % 60) == 1)) {
                int fbo = -1, vp[4] = {0, 0, 0, 0};
                pgi(0x8CA6, &fbo);            // GL_FRAMEBUFFER_BINDING
                pgi(0x0BA2, vp);              // GL_VIEWPORT
                unsigned char px[4] = {0, 0, 0, 0};
                // ★MG 是命令缓冲模型：不 glFinish 读到的是空（会误判黑屏）
                if (gGlesHandle) { typedef void (*A2PFN_FIN)(void); A2PFN_FIN fin = (A2PFN_FIN)dlsym(gGlesHandle, "glFinish"); if (fin) fin(); }
                prp(vp[0] + vp[2] / 2, vp[1] + vp[3] / 2, 1, 1, 0x1908, 0x1401, px);
                a2_log_f(@"[A2-GL-DIAG] 帧采样 #%lu fbo=%d viewport=%d,%d %dx%d 中心像素=%d,%d,%d,%d",
                         a2_pxN, fbo, vp[0], vp[1], vp[2], vp[3], px[0], px[1], px[2], px[3]);
            }
        }

        // ★2026-11-08★ 优先交换「线程上真正绑定的 surface」；没有才回退 gSurf。
        void *swapSurf = (curSurfS != NULL && curSurfS != (void *)0) ? curSurfS : gSurf;

        // ---- ★逐帧探针（默认开；只打前 60 帧）★ ----
        //   把「谁把尺寸弄成 0」一次分清：viewport（游戏/GL 状态）× 本层请求 × 实现回报 × 图层 drawable。
        //   判读规则就在这一行里，不再需要人工交叉比对别的日志。
        {
            static int a2DrawableProbeN = 0;
            if (a2_gl_bridge_mg_angle_route() && a2DrawableProbeN < 60) {
                a2DrawableProbeN++;
                typedef void (*A2PFN_GIVP)(unsigned int, int *);
                void *dh = (gGlesHandle != NULL) ? gGlesHandle : gRendererHandle;
                A2PFN_GIVP gi = dh ? (A2PFN_GIVP)dlsym(dh, "glGetIntegerv") : NULL;
                int vp[4] = {0, 0, 0, 0};
                if (gi != NULL) gi(0x0BA2, vp);
                int qw = -1, qh = -1;
                if (gEglQuerySurface != NULL && gDpy != A2_EGL_NO_DISPLAY && gSurf != A2_EGL_NO_SURFACE) {
                    A2EGLint w = 0, h = 0;
                    if (gEglQuerySurface(gDpy, gSurf, A2_EGL_WIDTH, &w)) qw = (int)w;
                    if (gEglQuerySurface(gDpy, gSurf, A2_EGL_HEIGHT, &h)) qh = (int)h;
                }
                double lw = -1, lh = -1, ls = -1, ldw = -1, ldh = -1;
                int hasDrawable = a2_gl_bridge_layer_metrics(gSurfaceLayer, &lw, &lh, &ls, &ldw, &ldh);
                const char *verdict = "正常（viewport 与 drawable 一致）";
                if ((vp[2] <= 0 || vp[3] <= 0) && (qw > 0 || gWidthPixels > 0)) {
                    verdict = "★viewport 为 0 而 drawable 非 0 ⇒ 是「谁把 viewport 设成 0」（游戏侧 GLFW 尺寸/MG 队列），不是面尺寸★";
                } else if (qw == 0 || (gSurfaceWidthPixels == 0 && ldw == 0)) {
                    verdict = "★面/图层也是 0 ⇒ 建面尺寸问题（看 [A2-EGL-PROBE]）★";
                }
                a2_log_criterion(@"[A2-FRAME-PROBE] #%d viewport(绘制句柄)=%d,%d %dx%d ｜ 本层请求=%dx%d px ｜ "
                                 @"eglQuerySurface=%dx%d ｜ 图层 drawable=%.0fx%.0f bounds=%.0fx%.0f scale=%.2f%s ｜ "
                                 @"本层 ctx=%p/%p 匹配=%d ｜ 判读=%s",
                                 a2DrawableProbeN, vp[0], vp[1], vp[2], vp[3],
                                 gWidthPixels, gHeightPixels, qw, qh,
                                 ldw, ldh, lw, lh, ls, hasDrawable ? "" : "（不认 drawableSize）",
                                 curCtxS, (void *)gCtx,
                                 (curCtxS == (void *)gCtx) ? 1 : 0, verdict);
            }
        }
        // ★2026-11-08 真机结论★ DirectGLES 下 fb0 恒黑而音频正常 ⇒ MG 的命令队列没被刷。
        //   MG 是翻译层，它自己的 eglSwapBuffers 才负责出队/呈现；ANGLE 的 swap 只呈现 ANGLE 自己的目标。
        //   有 MG 的 swap 就先调它，失败再回退 ANGLE。
        int swrc;
        static int a2_swapSrcLogged = 0;
        // ★2026-11-14 定案：交换归属必须跟随「谁建的面」★
        //   · gEglSource == MG（门面就是 MG 自己的整套 egl*）⇒ 面/上下文/MG 同源，交给 MG 的 swap；
        //   · 其它（= ④a4「★退回 ANGLE 建面★」，1.13–1.16 真机现状）⇒ 面与上下文都由 ANGLE 建，
        //     只能用 ANGLE 的 eglSwapBuffers。MG 的 eglSwapBuffers 拿别人的 dpy/surf 只能空转，
        //     而它一旦返回 EGL_TRUE 就会把真正的交换短路掉（老条件 `!a2swapANGLE` 会让这条死循环
        //     一直成立 ⇒ 每帧「交换成功但屏上什么都没变」）。
        //   ★对照开关★ A2SwapViaMG=YES 强制 MG 优先（只用于 A/B）；A2SwapViaANGLE=YES 仍强制 ANGLE。
        BOOL eglOwnedByMG = (a2_gl_bridge_egl_source() == A2GlBridgeEglSourceMG);
        BOOL mgSwapUsable = (gMgEglSwapBuffers != NULL && gMgEglSwapBuffers != gEglSwapBuffers);
        BOOL a2swapANGLE = [NSUserDefaults.standardUserDefaults boolForKey:@"A2SwapViaANGLE"];
        BOOL a2swapMG    = [NSUserDefaults.standardUserDefaults boolForKey:@"A2SwapViaMG"];
        // ★守卫★：只有「MG 当门面 + ANGLE 当宿主」这条路线（1.13–1.16）才改变默认口径；
        //   其余后端（metallum / KW / 假 EGL）仍然是原来的「MG 优先、A2SwapViaANGLE 可强制 ANGLE」，
        //   逐位不变。
        BOOL routeWantsAngleSwap = (a2_gl_bridge_mg_angle_route() && !eglOwnedByMG && !a2swapMG);
        BOOL swapViaMG = (mgSwapUsable && !routeWantsAngleSwap && !a2swapANGLE);
        if (!a2_swapSrcLogged) {
            a2_swapSrcLogged = 1;
            // ★[A2-MG-EGL] 判据行的第一栏必须报**实际被调用的那份指针**★：生命周期切到
            //   MG 前端之后 `gEglSwapBuffers` 就是 MG 自己的 swap（与 `gMgEglSwapBuffers`
            //   同一个地址），此时再写「ANGLE 的 eglSwapBuffers」就是假标签。
            //   ★只影响这一行的措辞，不动上面任何判定★（两者相等时调哪个都一样）。
            const BOOL swapIsMG = swapViaMG ||
                (gMgEglSwapBuffers != NULL && gEglSwapBuffers == gMgEglSwapBuffers);
            a2_log_criterion(@"[A2-GLBRIDGE] swap 归属：%s（EGL 源=%s ⇒ 面/上下文由它建；"
                             @"MG swap=%p ANGLE swap=%p；A2SwapViaMG=%d A2SwapViaANGLE=%d）",
                             swapIsMG ? "MG 自己的 eglSwapBuffers（任务队列在此出队）"
                                      : "ANGLE 的 eglSwapBuffers（面与上下文都是 ANGLE 建的）",
                             eglOwnedByMG ? "MG 门面"
                                          : (gMgLifecycleActive ? "ANGLE 建面 + MG 前端生命周期" : "ANGLE 门面"),
                             (void *)gMgEglSwapBuffers, (void *)gEglSwapBuffers,
                             a2swapMG ? 1 : 0, a2swapANGLE ? 1 : 0);
        }
        if (swapViaMG) {
            swrc = gMgEglSwapBuffers(gDpy, swapSurf);
            if (swrc == 0) swrc = gEglSwapBuffers(gDpy, swapSurf);
            // ★swap 之后补采★：MG 是缓冲式翻译层，命令在它自己的 swap 里才出队，
            //   所以「swap 前」的中心像素恒 0 是必然的（之前一直误解这条）。
            {
                typedef void (*A2PFNGI)(unsigned int, int *);
                typedef void (*A2PFNRP)(int, int, int, int, unsigned int, unsigned int, void *);
                void *h = (gGlesHandle != NULL) ? gGlesHandle : gRendererHandle;
                A2PFNGI gi = h ? (A2PFNGI)dlsym(h, "glGetIntegerv") : NULL;
                A2PFNRP rp = h ? (A2PFNRP)dlsym(h, "glReadPixels") : NULL;
                static unsigned long n2 = 0;
                if (getenv("A2_PX_PROBE") != NULL && gi && rp && ((n2++ % 60) == 1)) {
                    int vp[4] = {0,0,0,0};
                    gi(0x0BA2, vp);
                    unsigned char px[4] = {0,0,0,0};
                    // ★MG 是命令缓冲模型：不 glFinish 读到的是空（会误判黑屏）
                    if (gGlesHandle) { typedef void (*A2PFN_FIN)(void); A2PFN_FIN fin = (A2PFN_FIN)dlsym(gGlesHandle, "glFinish"); if (fin) fin(); }
                    rp(vp[0] + vp[2]/2, vp[1] + vp[3]/2, 1, 1, 0x1908, 0x1401, px);
                    a2_log_criterion(@"[A2-GL-DIAG] swap 后采样 #%lu 中心像素=%d,%d,%d,%d",
                                     n2, px[0], px[1], px[2], px[3]);
                    // ★关键分歧★：上面的采样走的是 MG 的 glReadPixels（gGlesHandle）。
                    //   若 MC 的调用其实是直奔 ANGLE（flat namespace 里的 libGLESv2），
                    //   那 MG 视角必然"空"——用 RTLD_DEFAULT 再读一次，两个来源并列输出：
                    //     MG=0  ANGLE≠0 ⇒ 绘制走 ANGLE，问题在呈现/交换
                    //     MG=0  ANGLE=0 ⇒ 两边都没内容，绘制根本没发生或落在别的上下文
                    // ★口径订正（本单根因之一）★ 第二个来源必须取 **ANGLE 自己的句柄**。
                    //   原来用 `dlsym(RTLD_DEFAULT, "glGetIntegerv")`：本工程默认 RTLD_LOCAL（见
                    //   a2_gl_bridge_rtld_flags），flat namespace 里解析到的是 dyld 共享缓存里的
                    //   **系统 GLES** —— 本进程从没给它建过上下文 ⇒ glGetIntegerv 是空调用，
                    //   读出来永远是「viewport=0,0 0x0、像素 0,0,0,0」。旧的「ANGLE viewport=0,0 0x0」
                    //   就是这条假读数（真机 lastlog-324）。
                    //   ⇒ 现在：主来源 = gGlesHandle（ANGLE MTL 后端，与绘制同一实现）；
                    //            另列 flat 口径（旧读法）只为留痕 —— 它恒 0 不代表没画。
                    void *angleH = (gGlesHandle != NULL) ? gGlesHandle : gRendererHandle;
                    A2PFNRP gi2 = angleH ? (A2PFNRP)dlsym(angleH, "glReadPixels") : NULL;
                    typedef int (*A2PFN_GIV)(unsigned int, int *);
                    A2PFN_GIV gi3 = angleH ? (A2PFN_GIV)dlsym(angleH, "glGetIntegerv") : NULL;
                    A2PFN_GIV giFlatI = (A2PFN_GIV)dlsym(RTLD_DEFAULT, "glGetIntegerv");
                    if (gi2 != NULL && gi3 != NULL) {
                        int vp2[4] = {0,0,0,0};
                        gi3(0x0BA2, vp2);
                        unsigned char px2[4] = {0,0,0,0};
                        // ★MG 是命令缓冲模型：不 glFinish 读到的是空（会误判黑屏）
                        if (gGlesHandle) { typedef void (*A2PFN_FIN)(void); A2PFN_FIN fin = (A2PFN_FIN)dlsym(gGlesHandle, "glFinish"); if (fin) fin(); }
                        gi2(vp2[0] + vp2[2]/2, vp2[1] + vp2[3]/2, 1, 1, 0x1908, 0x1401, px2);
                        int vpFlat[4] = {0,0,0,0};
                        if (giFlatI != NULL) giFlatI(0x0BA2, vpFlat);
                        a2_log_criterion(@"[A2-GL-DIAG] 双源对照 #%lu MG=%d,%d,%d,%d ANGLE=%d,%d,%d,%d"
                                         @"（ANGLE viewport=%d,%d %dx%d ｜ flat 口径 viewport=%d,%d %dx%d%s）",
                                         n2, px[0], px[1], px[2], px[3],
                                         px2[0], px2[1], px2[2], px2[3],
                                         vp2[0], vp2[1], vp2[2], vp2[3],
                                         vpFlat[0], vpFlat[1], vpFlat[2], vpFlat[3],
                                         (gGlesHandle != NULL) ? "" : "（gGlesHandle 空 ⇒ 读的是渲染器句柄）");
                    } else {
                        a2_log_criterion(@"[A2-GL-DIAG] 双源对照 #%lu 取不到 ANGLE 的 glReadPixels（句柄=%p 未导出）",
                                         n2, angleH);
                    }
                }
            }
        } else {
            // ★MG + ANGLE 路线（1.13–1.16）：先给 MG 一次出队机会，再由 ANGLE 真正呈现★
            //   顺序不能反：老代码先调 MG 的 swap，它返回 EGL_TRUE（对它自己那份空状态而言"成功"）
            //   就把 `if (swrc == 0)` 的兜底挡掉了 ⇒ ANGLE 的 eglSwapBuffers 一帧都没执行过
            //   ⇒ 每帧"交换成功"，屏上永远不变（真机 lastlog-324）。
            //   现在：MG 的返回值**不采信**（它拿别人的 dpy/surf 只能空转），只借它把命令队列出队；
            //   呈现一律交给 ANGLE（面与上下文都是它建的）。
            //   三档（同一行日志回显）：默认 = 预刷 + ANGLE 呈现；A2SwapViaANGLE=YES = 纯 ANGLE
            //   （只验 ANGLE 一侧）；A2SwapViaMG=YES = 回到老的纯 MG 交换（A/B 对照）。
            if (routeWantsAngleSwap && !a2swapANGLE && mgSwapUsable) {
                int mgrc = gMgEglSwapBuffers(gDpy, swapSurf);
                static int a2_mgFlushLogged = 0;
                if (!a2_mgFlushLogged) {
                    a2_mgFlushLogged = 1;
                    a2_log_criterion(@"[A2-GLBRIDGE] MG 队列预刷 rc=%d（不采信返回值；呈现由 ANGLE 的 eglSwapBuffers 完成）",
                                     mgrc);
                }
            }
            swrc = gEglSwapBuffers(gDpy, swapSurf);
        }
        static unsigned long a2_swN = 0;
        a2_swN++;
        if (a2_swN == 1) {
            a2_log_criterion(@"[A2-TIME] 首个 swap 提交 ⇒ 游戏已开始出帧");
        }
        if ((a2_swN % 60) == 1) {
            A2PFN_eglGetErrorS getErrS =
                eglSymHandle ? (A2PFN_eglGetErrorS)dlsym(eglSymHandle, "eglGetError") : NULL;
            a2_log_f(@"[A2-GLBRIDGE] swap 提交 #%lu rc=%d err=0x%x ctx=%p surface=%p（本层 gSurf=%p）",
                     a2_swN, swrc, getErrS ? getErrS() : 0, curCtxS, swapSurf, (void *)gSurf);
        }
    }
}

void a2_gl_bridge_present_frame(void) {
    // 未附着（例如所选后端不是 EGL/GL 系 ⇒ attach 返回 Skipped）⇒ 无操作：
    // 不产帧、不记数（帧性能判据会如实报 frames=0）。
    a2_gl_bridge_frame_work();
}

int a2_gl_bridge_backend_is_egl(const char *rendererName) {
    if (rendererName == NULL || rendererName[0] == '\0') return 0;
    // ★后端词汇表唯一来源是 a2_renderer.h 的常量★（不重复字面量）。
    // 将来多一个 EGL/GL 系后端 ⇒ 只在这里加一行比较。
    //
    // ★2026-10-18 真机证据★ 只要后端最终把 GL 调用落到 ANGLE/GLES，就必须先有 EGL 上下文：
    //   MC 的 `Minecraft.<init> → new GlDevice() → GL.createCapabilities()` 无条件执行，
    //   而 LWJGL 会向 GLFW 要"当前上下文"，拿不到就抛
    //   `IllegalStateException: There is no OpenGL context current in the current thread`。
    //   metallum 是 GL→Metal 翻译器，同样需要这个上下文对象（它接管的是 GL 入口，不是 GLFW）。
    //   只把 Vulkan 直通类（MoltenVK）排除在外。
    // 注：A2RendererCompatDylibName 是 NSString 常量，不是编译期字面量 ⇒ 这里用字面量（值相同）。
    const char *kEglBackends[] = {
        "libgl4es_114.dylib",
        "libmetallum.dylib",         // Metal（自研）
        "libmobileglues.dylib",
        "libnggl4es.dylib",
        "libnggl4es_kw.dylib",       // NG-GL4ES / KW（≤1.12.2 默认；宿主必须显式 initialize_gl4es）
        "libtinygl4angle.dylib",
        "libeagl.dylib",             // 宿主 EGL（系统 GLES 3.0 / EAGL；1.17+ 临时默认）
        A2SFPEWHostDylibName,        // ★[A2-SFPEW] 固定管线模拟层（≤1.16；默认关，见 a2_sfpew_host.h）★
    };
    for (size_t i = 0; i < sizeof(kEglBackends) / sizeof(kEglBackends[0]); i++) {
        if (kEglBackends[i] != NULL && strcmp(rendererName, kEglBackends[i]) == 0) return 1;
    }
    return 0;
}

int a2_gl_bridge_attach(const A2GlHostSurface *host, NSString *frameworksPath) {
    if (host == NULL) {
        a2_log_f(@"%s ★阻断★：宿主表面为空（调用方未传 host）", A2GlBridgeJudgementTag);
        return A2GlBridgeErrNoSurface;
    }


    const char *rendererName = host->rendererName;
    if (rendererName != NULL) {
        snprintf(gBackendName, sizeof(gBackendName), "%s", rendererName);
    }
    // ★2026-12-05 lastlog-73★ gl4es_114 是「自己提供 GL」的后端：
    //   必须让 libgl4es_114 进入 flat namespace，同时只把 ANGLE 的 libEGL 放全局；
    //   ANGLE libGLESv2 必须保持 LOCAL，否则 LWJGL 的 glLoadIdentity 仍会命中
    //   ANGLE 的 GLES1State::loadMatrix（lastlog-73 的 SIGBUS）。
    const BOOL a2RendererIsGL4ES = (rendererName != NULL && strstr(rendererName, "gl4es_114") != NULL);

    // ---- ① 后端判定：不是 EGL/GL 系 ⇒ 本层不负责（★不阻断、也不替换成别的后端★）----
    if (!a2_gl_bridge_backend_is_egl(rendererName)) {
        a2_log_f(@"%s 后端判定：selected=%s ⇒ 非 EGL/GL 系，本桥不负责其建面（跳过；其建面归该后端自身）",
                 A2GlBridgeJudgementTag,
                 (rendererName != NULL && rendererName[0] != '\0') ? rendererName : "(未选/空)");
        return A2GlBridgeSkipped;
    }
    a2_log_f(@"[A2-GLBRIDGE] 后端判定：selected=%s ⇒ EGL/GL 系，本桥负责建面", rendererName);

    // ---- ①b ★宿主 EGL 后端（libeagl.dylib）★：EGL 层是本二进制的假 EGL，GL 层是 MobileGlues ----
    //   · EGL 句柄 = `dlopen(NULL)`（主镜像；`egl*` 已在主二进制里，flat namespace 第一位）
    //     ⇒ 建面用的 EGL 就是「假 EGL → EAGLContext/CAEAGLLayer」，不是 ANGLE；
    //   · GL 层 = MobileGlues（下方 `glLayerName`）⇒ `gBackendName` 记的是 **GL 层**，
    //     MG 的 RTLD_GLOBAL / 归属核对等判据全都照旧命中（不另写一套 MG 判据）。
    const int hostEglBackend = 0;   // ★EAGL 已移除★：宿主 EGL 后端不再存在
    const char *glLayerName = rendererName;
    if (hostEglBackend) {
        gHostEgl = 1;
        snprintf(gBackendName, sizeof(gBackendName), "%s", glLayerName);
        a2_log_f(@"[A2-GLBRIDGE] ★宿主 EGL 后端★ chosen=%s ⇒ EGL=本二进制（假 EGL → CAEAGLLayer 上屏，"
                 @"不 dlopen ANGLE 的 libEGL）；GL 层=%s",
                 rendererName, glLayerName);
    }

    // ★「后端是不是 MG」的唯一判据★（`a2_gl_bridge_is_mobileglues()` 判 `gBackendName`）。
    //   在这里取的原因：①b 可能把 gBackendName 改写成 GL 层名（宿主 EGL 后端的 GL 层也是 MG），
    //   判据必须读**定稿后**的名字；③0（问 MG 要 EGL）与 ④（依赖旗标）共用这一份，不各写一遍。
    const BOOL a2BackendIsMG = (a2_gl_bridge_is_mobileglues() != 0);

    // ---- 重入：先彻底清掉上一次（不留半成品）----
    // ★保命前置判据（真机 iOS 16.7：键盘/文本效果窗触发相位改绑后再跑 attach ⇒ SIGSEGV）★：
    //   旧表面还在（gAttached）或入口表非空 ⇒ 先核入口表完整性。缺一个就**中止且不 teardown**
    //   —— 旧表面继续出帧，绝不把 GL 表面释放空、也绝不带着空指针往下走。
    if (gAttached || gEglGetDisplay != NULL) {
        const char *lostEntry = a2_gl_bridge_egl_entry_missing();
        if (lostEntry != NULL) {
            a2_log_f(@"[A2-GLBRIDGE] ★attach 中止★ 缺 egl 入口：%s（入口表不完整 ⇒ 不 teardown，"
                     @"旧表面保持不动、继续用）", lostEntry);
            return A2GlBridgeErrEgl;
        }
    }
    if (gAttached) {
        a2_log_f(@"[A2-GLBRIDGE] 已附着 ⇒ 先释放上一次的 EGL/GL 资源再重建");
        a2_gl_bridge_teardown();
    }
    // ★teardown 会把 gHostEgl 清零★（它本身也要靠这个标志决定「主镜像句柄不能 dlclose」）
    //   ⇒ 清完之后按本次判定重新置位，后续建房/改绑/帧动作才认得出宿主 EGL 后端。
    if (hostEglBackend) {
        gHostEgl = 1;
    }

    // ---- ①c ★[A2-SFPEW] 完全隔离的固定管线档位（★默认关；只有显式选它才进来★）----
    //   判据只有一条：`a2_sfpew_host_is_identifier(rendererName)`（= 选了 libSimpleFPEWrapper.dylib）。
    //   本段只做两件事：加载（RTLD_LOCAL + 设 SFPEW_EGL）与置位；建面/取表/帧动作的接续在
    //   ④ / ⑤b / ⑦ 各自的 `gSfpewStandalone` / `gSfpewTier` 分支里，★其余后端的路径一字不动★。
    //   上游契约：① 建面归宿主（⑥ 照旧用 ANGLE 的 libEGL）；② RTLD_LOCAL、不靠构造函数初始化；
    //            ③ GL 入口一律从它的 eglGetProcAddress 取；④ makeCurrent/swapBuffers 用它。
    if (a2_sfpew_host_is_identifier(rendererName)) {
        if (a2_sfpew_host_load(frameworksPath) != 0) {
            a2_log_f(@"[A2-SFPEW] ★阻断★：档位已选中但 SFPEW 未就绪（原因见上一行）"
                     @"⇒ 不回落其它渲染器，也不建面（附着 rc=%d）", A2GlBridgeErrLoadFailed);
            return A2GlBridgeErrLoadFailed;
        }
        gSfpewTier = 1;
        gSfpewStandalone = 1;
    }

    // ---- ①d ★[A2-SFPEW] 兼容层（★叠加在已选渲染器之上；默认关★）----
    //   与 ①c 互斥：已选独立档位时不再叠加（那会把同一份 SFPEW 装两层，状态机没法同步）。
    //   本段做两件事：以 `SFPEW_EGL=已选渲染器自己的 dylib` 加载（RTLD_LOCAL）与置 `gSfpewTier`；
    //   ★建面/上下文版本一律不动★（⑥ 那几处只认 gSfpewStandalone）⇒ 后面的 ③/④/⑥ 与
    //   「没开这个开关」时**逐行相同**（MG 的 EGL/GL 宿主、MG 的 ES2 上下文、MG 的 env 都不变）。
    //   ★换页/切上下文按契约④交给 SFPEW★（⑤b，判据 `gSfpewTier`）：它是透明转发，
    //   叠的只是固定管线状态同步，不改任何后端自己的入口实现。
    //   失败口径：★不阻断启动★（兼容层是可选增强）；只记一行原因，然后按该渲染器的原路径继续。
    else if (a2_sfpew_host_compat_layer_enabled()) {
        // 后端 EGL = **已选渲染器自己的 dylib**（MG 的 libmobileglues.dylib 等）：
        //   SFPEW 只翻译固定管线调用，翻完仍要落回用户选的那个后端 —— 否则渲染链就换人了。
        //   ★只有该 dylib 真的在包内才这么传★；不在（或没有 Frameworks 路径）⇒ 传 nil，
        //   由 `a2_sfpew_host_load_compat` 退到包内 ANGLE（与独立档位同一个后端，仍不落空）。
        // ★2026-11-01 真机证据（lastlog.old-13）★ 兼容层的 SFPEW_EGL 必须指向
        //   「建 display/config/context 的那个 EGL」，也就是包内 ANGLE 的 libEGL；
        //   之前指向渲染器自己的 dylib（libmobileglues）⇒ SFPEW 的 eglMakeCurrent
        //   把 ANGLE 的 display/context 交给另一套 EGL ⇒ 返回 false（eglError=0x3000）
        //   ⇒ GL 桥 rc=-4 ⇒ 启动链误报 -12。
        // ★2026-11-01 真机证据（lastlog-143）★ GL 入口由 SFPEW 当门面（libname=SFPEW），
        //   SFPEW 再把 GL 调用转发给它的后端 ⇒ 后端必须是**渲染器自己的 GL 库**（MG 等），
        //   而不是 ANGLE 的 libEGL（ANGLE 只提供 GLES，不经 MG 就没有 GL 3.x 翻译）。
        NSString *sfpewBackendPath = nil;
        if (frameworksPath.length > 0 && glLayerName != NULL) {
            NSString *candidate = [frameworksPath stringByAppendingPathComponent:
                                   [NSString stringWithUTF8String:glLayerName]];
            if ([NSFileManager.defaultManager fileExistsAtPath:candidate]) sfpewBackendPath = candidate;
        }
        if (sfpewBackendPath == nil && frameworksPath.length > 0) {
            NSString *angleEgl = [frameworksPath stringByAppendingPathComponent:
                                  [NSString stringWithUTF8String:A2GlBridgeEglLibraryRelPath]];
            if ([NSFileManager.defaultManager fileExistsAtPath:angleEgl]) sfpewBackendPath = angleEgl;
        }
        int sfpewCompatRC = a2_sfpew_host_load_compat(frameworksPath, sfpewBackendPath);
        if (sfpewCompatRC == 0) {
            gSfpewTier = 1;
            a2_log_criterion(@"[A2-SFPEW] 兼容层已生效：GL 解析先问 SFPEW（后端=%s；建面/换页由 SFPEW 转交它）",
                             sfpewBackendPath.length ? glLayerName : A2SFPEWHostBackendEglRelPath);
        } else {
            a2_log_criterion(@"[A2-SFPEW] 兼容层未就绪（rc=%d）⇒ 本次启动按该渲染器原路径继续（不阻断）",
                             sfpewCompatRC);
        }
    }

    // ---- ② 原生窗口句柄 ----
    void *renderable = a2_gl_bridge_renderable_handle(host->surface.nativeView);
    if (renderable == NULL) {
        a2_log_f(@"%s ★阻断★：宿主未给出原生窗口句柄（nativeView=NULL；表面=%dx%d 点/%dx%d 像素）⇒ 无法建面",
                 A2GlBridgeJudgementTag,
                 host->surface.widthPoints, host->surface.heightPoints,
                 host->surface.widthPixels, host->surface.heightPixels);
        return A2GlBridgeErrNoSurface;
    }
    gBoundRenderable = renderable;   // ★本面绑着的图层★（首次 make_current 据此判要不要改挂到游戏宿主视图）

    // ---- ③ 库路径（三段：EGL 兼容底 / GLES 兼容底 / 后端本体），逐个查存在 ----
    if (frameworksPath.length == 0) {
        a2_log_f(@"%s ★阻断★：frameworksPath 为空（上层未解析出 <App>/Frameworks）⇒ 无法定位兼容底",
                 A2GlBridgeJudgementTag);
        return A2GlBridgeErrMissingLib;
    }
    NSString *eglPath      = hostEglBackend
        ? nil   // 宿主 EGL 后端没有包内 EGL：`egl*` 就在主二进制里（见 ①b）
        : [frameworksPath stringByAppendingPathComponent:
           [NSString stringWithUTF8String:A2GlBridgeEglLibraryRelPath]];
    // ★GLES 兼容底的两种形态（★MG 后端禁用系统 GLES★）★：
    //   · 宿主 EGL 后端（libeagl.dylib）= **系统 OpenGLES**（假 EGL 的 EAGL 上下文建在它上面，
    //     `glClear`/`glViewport` 等帧动作必须打同一份实现）；
    //   · 其余（含 MG）= ANGLE 的 libGLESv2（随包在 Frameworks/libGLESv2.framework/）。
    //   ★为什么 MG 绝不加载系统 GLES★ 真机 lastlog-105：系统 GLES 在 dyld 共享缓存里，一旦被
    //   MG 认成 backend library，flat namespace 的 `glTexImage2D` 就落到它，而它**没有 EGL**
    //   ⇒ MG 报 `EGL entry point eglGetDisplay is not available in the backend library` 并失败。
    //   ★唯一判据是 hostEglBackend★（= EAGL 后端），不在这里另写「后端名是不是 MG」的判断。
    //   ★2026-10-31 最终口径（用户拍板选 A：全 ANGLE）★
    //   曾经试过「MG 的 GL 宿主=系统 OpenGLES」，真机证明是混搭：EGL 上下文由 ANGLE 创建，
    //   而 GL 调用送到系统 GLES ⇒ 两套实现状态不通，MG 宿主函数表为空 ⇒ `glGetError+0x14 pc=0x0`。
    //   自洽组合只有两种：
    //     A 全 ANGLE：EGL=ANGLE libEGL，GL=ANGLE libGLESv2，MG 当门面   ← 当前采用
    //     B 假 EGL：EGL=我们的 a2_eagl_egl，GL=系统 OpenGLES，MG 当门面（保留为可选后端）
    //   ⇒ 只有宿主 EGL 后端（EAGL 那条）才用系统 OpenGLES。
    const BOOL glesFromSystemGles = (hostEglBackend != 0);
    NSString *glesPath     = glesFromSystemGles
        ? @"/System/Library/Frameworks/OpenGLES.framework/OpenGLES"
        : [frameworksPath stringByAppendingPathComponent:
           [NSString stringWithUTF8String:A2GlBridgeGlesLibraryRelPath]];
    NSString *rendererPath = [frameworksPath stringByAppendingPathComponent:
                              [NSString stringWithUTF8String:glLayerName]];
    a2_log_f(@"[A2-GLBRIDGE] GLES 兼容底=%s（%s）",
             glesFromSystemGles ? "系统 OpenGLES" : "ANGLE libGLESv2",
             glesFromSystemGles ? "EAGL 后端上屏链（假 EGL）" : "ANGLE 宿主（MG 与其它后端的 GL 层）");
    if (a2BackendIsMG && !hostEglBackend) {
        a2_log_criterion(@"[A2-GLBRIDGE] MG 后端：EGL/GL 双宿主均为 ANGLE（方案 A：全 ANGLE，MG 仅作门面）");
    }
    // ★判据行（真机 grep 这一行即可确认「假 EGL 层没有提前把系统 OpenGLES 带进进程」）★：
    //   MG 后端下系统的 OpenGLES.framework 一旦被任何一路 dlopen 进来，MG 就会把它当 backend
    //   library（而它没有 EGL）⇒ 报 `EGL entry point eglGetDisplay is not available…`。
    //   本层两条保证：① 本文件只在宿主 EGL 后端（libeagl.dylib）里加载系统 GLES；
    //                ② 假 EGL 层（a2_eagl_egl.m）在 engage 之前不 dlopen OpenGLES、不查 EAGLContext。
    // （原「MG 后端：未加载系统 OpenGLES」判据行已删除 —— 见上面的订正：MG 需要系统 GLES 当宿主）

    // ---- ③0 ★MG：ANGLE 先行、MG 后行★ ----
    //   ★顺序（lastlog-105 的修因，★不许再反转★）★：
    //     ① 先把 ANGLE 的 libEGL/libGLESv2 以 RTLD_GLOBAL 放进 flat namespace（a2_gl_bridge_load_angle_first）；
    //     ② 再加载 MG 本体（RTLD_GLOBAL）；③ 其它后端仍按 ④ 的常规顺序最后加载。
    //   为什么不能再「MG 先、ANGLE 后」（上一版 lastlog-104 的写法）：那样 flat namespace 里排第一的
    //   `gl*` 会落到**系统 OpenGLES**（共享缓存里、早于我们的 dlopen 就在全局表），MG 把它当
    //   backend library ⇒ 找不到 `eglGetDisplay` ⇒ 初始化失败 ⇒ 本桥拿到空指针 ⇒ SIGSEGV。
    //   ★MG 的 egl* 仍是门面★（判据在 `a2_gl_bridge_use_own_egl()` 内部，与 gHostEgl 绑定，不在这里另判）；
    //   ★与宿主 EGL 后端（libeagl.dylib）互斥★：那条链的 EGL 是主二进制的假 EGL（①b），
    //   系统 GLES 才是它的 GL 层 ⇒ 不预加载 ANGLE，也不改顺序。
    BOOL anglePreloaded = NO;
    if (a2BackendIsMG && !hostEglBackend) {
        anglePreloaded = (a2_gl_bridge_load_angle_first(eglPath, glesPath) != 0);
        if (!anglePreloaded) {
            a2_log_f(@"[A2-GLBRIDGE] ★阻断★：MG 后端要求 ANGLE 先入 flat namespace，但 ANGLE 兼容底未就绪");
            a2_gl_bridge_teardown();
            return A2GlBridgeErrLoadFailed;
        }
        if (!a2_gl_bridge_open_renderer(rendererPath.UTF8String, 0)) {
            a2_gl_bridge_teardown();
            return A2GlBridgeErrLoadFailed;
        }
        a2_gl_bridge_use_own_egl();
    }
    // ★门面来源★：④a3 的归属核对可能把它改回 ANGLE（MG 门面不可用时）⇒ 这里不能是 const，
    //   否则下面的判据行会报「门面=MG」而实际建面用的是 ANGLE（两种事实必须一致）。
    BOOL eglFromMG = (a2_gl_bridge_egl_source() == A2GlBridgeEglSourceMG);

    // ★三层都要求存在★：门面（MG 或 ANGLE 自带）恒需要后端本体；ANGLE 的 libEGL/libGLESv2
    //   在 MG 门面下**仍是必需**（它们是宿主，缺了 MG 的门面无处落地）。
    NSMutableArray<NSString *> *needed = [NSMutableArray array];
    if (eglPath != nil) [needed addObject:eglPath];   // 宿主 EGL 后端没有包内 EGL（`egl*` 在主镜像里）
    [needed addObject:glesPath];
    [needed addObject:rendererPath];
    for (NSString *p in needed) {
        BOOL isDir = NO;
        // ★系统框架绝对路径不走「包内内置」校验★（2026-10-31 回归修复）
        //   真机 lastlog：GL 宿主改成系统 OpenGLES 后，这里把
        //   `/System/Library/Frameworks/OpenGLES.framework/OpenGLES` 当成「包里没有的库」直接阻断
        //   ⇒ 附着 rc=-1 ⇒ ★阻断启动★ ⇒ 建 VM rc=-12。
        //   绝对路径（/System 或 /usr/lib）由系统提供，不属于包内资源，只校验存在性。
        const BOOL isSystemPath = [p hasPrefix:@"/System/"] || [p hasPrefix:@"/usr/lib/"];
        if (![NSFileManager.defaultManager fileExistsAtPath:p isDirectory:&isDir] || isDir) {
            a2_log_f(@"%s ★阻断★：%s 不可用（%s）⇒ 不静默回退到默认渲染器",
                     A2GlBridgeJudgementTag, p.UTF8String,
                     isSystemPath ? "系统框架缺失" : "包内缺该后端所需的库（未内置）");
            return A2GlBridgeErrMissingLib;
        }
        if (isSystemPath) {
            a2_log_f(@"[A2-GLBRIDGE] 系统库校验通过：%s（不参与包内内置检查）", p.UTF8String);
        }
    }

    // ---- ④ dlopen（★两层栈：门面 + 宿主★；EGL/GLES 兼容底的旗标按后端定：见下；后端本体恒 RTLD_GLOBAL）----
    // ★KW 时用 RTLD_LOCAL★（真机 lastlog-84）：ANGLE 的 libGLESv2 若以 GLOBAL 加载，
    //   它导出的 GLES1 入口（glLoadMatrixf 等）会被 MC/LWJGL 的 dlsym(RTLD_DEFAULT) 抢先命中，
    //   从而绕过 KW 自带 FPE，直接崩在 ANGLE 的 GLES1State（未初始化）。⇒ 只让 KW 自己全局可见。
    // ★MG 时恒 RTLD_GLOBAL★：MG 那套 `egl*` 只是**门面**，它要落到 **宿主 EGL**（backend library）
    //   才真正工作；宿主 = ANGLE 的 libEGL/libGLESv2 ⇒ 两者都必须进 flat namespace，
    //   MG 才解析得到 `eglGetDisplay`/`eglGetProcAddress`。
    //   ★ANGLE 已由 ③0 先行加载★（`a2_gl_bridge_load_angle_first`）：这里复用句柄、不重复 dlopen
    //   （重复只多一份引用计数，teardown 还要多配平一次）。
    //   ★SYMBOL THEFT 不复发的条件★：ANGLE 必须**早于** MG 进全局表 ⇒ flat 里的 `gl*` 命中 ANGLE，
    //   而不是系统 GLES。反转回「MG 先」即复发 lastlog-105（本单的根因），③0 的顺序就是这条契约。
    // ★KW 沿用原来的模糊判定★（`strstr`）：`libnggl4es.dylib`（老的那支）与
    //   `libnggl4es_kw.dylib` 都按 KW 处理 —— 这是 lastlog-84 起的行为，不在本单里改口径。
    const BOOL a2BackendIsKW = (strstr(rendererName, "krypton") != NULL) || (strstr(rendererName, "nggl4es") != NULL);
    // ★2026-12-05 lastlog-73★ EGL 与 GLESv2 的旗标不能再共用一个值：
    //   · KW：ANGLE 两份都 LOCAL（shim 在 JNI 层接管，不靠 flat）
    //   · gl4es_114：ANGLE libEGL 必须 GLOBAL（gl4es 要 eglGetProcAddress）；
    //     ANGLE libGLESv2 必须 LOCAL，否则 flat 的 glLoadIdentity 仍命中 ANGLE GLES1
    //     （lastlog-73 SIGBUS：gl::GLES1State::loadMatrix / ContextPrivateLoadIdentity）
    //   · MG / 其它：ANGLE 两份都 GLOBAL（MG 门面要落到 ANGLE 宿主）
    const BOOL a2DepFlagsLocal = a2BackendIsKW;
    const int a2EglFlags  = RTLD_LAZY | (a2BackendIsKW ? RTLD_LOCAL : RTLD_GLOBAL);
    const int a2GlesFlags = RTLD_LAZY | ((a2BackendIsKW || a2RendererIsGL4ES) ? RTLD_LOCAL : RTLD_GLOBAL);
    a2_log_f(@"[A2-GLBRIDGE] 依赖加载旗标：EGL=%s GLESv2=%s（后端=%s）",
             (a2EglFlags & RTLD_GLOBAL) ? "RTLD_GLOBAL" : "RTLD_LOCAL",
             (a2GlesFlags & RTLD_GLOBAL) ? "RTLD_GLOBAL" : "RTLD_LOCAL",
             gBackendName);
    if (a2BackendIsKW) {
        a2_log_f(@"[A2-GLBRIDGE] 旗标理由：KW 要自己的 GLES1 入口生效 ⇒ 不让兼容底的 gl* 进 flat namespace（防符号被抢）");
    } else if (a2RendererIsGL4ES) {
        a2_log_f(@"[A2-GLBRIDGE] 旗标理由：gl4es_114 自己提供 GL；ANGLE 只做 EGL 宿主 ⇒ "
                 @"libGLESv2 保持 LOCAL，libgl4es_114 以 GLOBAL 加载");
    }

    if (anglePreloaded) {
        // ③0 已把 ANGLE 两份放进 flat namespace（同一对句柄、同一个产地）⇒ ④ 只确认、不再加载。
        a2_log_f(@"[A2-GLBRIDGE] ANGLE 宿主句柄复用 ③0 的加载（④ 不重复 dlopen）：libEGL=%p；libGLESv2=%p",
                 gEglHandle, gGlesHandle);
    } else {
        // ★EGL 那一份★：宿主 EGL 后端 = 主镜像（`dlopen(NULL)`，不能 dlclose）；
        //   其余（含 MG 门面）= ANGLE 的 libEGL。★MG 门面下这个句柄是「宿主」，不是门面★ ——
        //   门面句柄由 `a2_gl_bridge_egl_entry_handle()` 给（= MG 本体），两者不混用。
        gEglHandle      = hostEglBackend ? dlopen(NULL, RTLD_LAZY)
                                         : dlopen(eglPath.UTF8String, a2EglFlags);
        if (gEglHandle == NULL) {
            const char *err = dlerror();
            a2_log_f(@"[A2-GLBRIDGE] ★阻断★：EGL 兼容底 dlopen 失败 %s（%s）",
                     hostEglBackend ? "(main image)" : eglPath.UTF8String, err ? err : "(dlerror 无输出)");
            a2_gl_bridge_teardown();
            return A2GlBridgeErrLoadFailed;
        }
        gGlesHandle     = dlopen(glesPath.UTF8String,     a2GlesFlags);
        if (gGlesHandle == NULL) {
            const char *err = dlerror();
            a2_log_f(@"%s ★阻断★：GLESv2 兼容底 dlopen 失败 %s（%s）",
                     A2GlBridgeJudgementTag, glesPath.UTF8String, err ? err : "(dlerror 无输出)");
            a2_gl_bridge_teardown();
            return A2GlBridgeErrLoadFailed;
        }
    }
    // 后端本体（GL 层 = MG / compat 底 / KW …）：RTLD_GLOBAL 让 MC 后续能直接解析到它的 GL 符号。
    // ★MG 已在 ③0 加载过★（顺序必须是 ANGLE 之后），这里由 a2_gl_bridge_open_renderer 幂等返回成功。
    // ★[A2-SFPEW] 独立档位例外★：SFPEW 已在 ①c 由 `a2_sfpew_host_load` 以 **RTLD_LOCAL** 载入
    //   （契约②：它的 `gl*` 不许进 flat namespace）⇒ 这里只承接句柄，**不再 dlopen**
    //   （`a2_gl_bridge_open_renderer` 恒用 RTLD_GLOBAL，对它就是错的加载旗标）。
    //   ★兼容层不走这里★（只认 gSfpewStandalone）：叠加时后端本体仍按原样 RTLD_GLOBAL 打开。
    if (gSfpewStandalone) {
        gRendererHandle = a2_sfpew_host_handle();
        a2_log_f(@"[A2-GLBRIDGE] SFPEW 后端本体：复用 ①c 的 RTLD_LOCAL 句柄=%p（④ 不重复 dlopen）",
                 gRendererHandle);
    } else if (!a2_gl_bridge_open_renderer(rendererPath.UTF8String, a2RendererIsGL4ES)) {
        a2_gl_bridge_teardown();
        return A2GlBridgeErrLoadFailed;
    }
    // ---- ④b ★MG 引导符号 `mg_init_gles`★（MG 加载之后一次；真正调用在上下文生效之后）----
    //   两处 dlopen 都走完了才取：③0 先加载 MG（非宿主 EGL 后端），④ 再幂等补一次（宿主 EGL 后端）。
    //   ★只取符号，不在这里调★ —— 它内部做 caps 检测，必须等 `eglMakeCurrent` 成功（见 ⑥ / make_current）。
    if (a2BackendIsMG) {
        a2_gl_bridge_load_mg_init_symbol();
    }
    // ★两层判据行 / 兼容底判据行 都放在 ④a3·④a4 之后★：归属核对可能把门面从 MG 退回 ANGLE，
    //   这两行必须报**定稿后**的事实（否则会印「门面=MG」而实际建面用的是 ANGLE）。
    if (a2BackendIsMG && !hostEglBackend) {
        // ---- ④a2 ★dyld 动态 interpose：把 gl* 抢回 MG★（MG 后端专有）----
        //   真机 lastlog-11：flat 的 `glTexImage2D` 落在 **dyld 共享缓存**里的系统 OpenGLES 上，
        //   而共享缓存永远排在 dylib 之前 ⇒「ANGLE 先行」（③0）与「dlclose 系统 GLES」
        //   （① 的 reassert）都改不动它（两次实测无效）。这里换成 dyld 的 interpose 改绑定：
        //   `gl*` 改指 MG 自己的导出 ⇒ MG 不再是「符号被偷」的那一方。
        //   ★装不上 / 装了没翻转都不阻断★：④a3 仍是唯一否决点，④a4 照旧「退回 ANGLE 建面」。
        a2_gl_bridge_interpose_gl_to_mg();

        // ---- ④a3 ★归属核对（dladdr）★（MG 后端专有）----
        //   取代旧的「后端导出指针 == flat 指针」比法：那个比法只能回答「同不同源」，
        //   而且在 ANGLE 先加载后必然报「被抢走」（false alarm）—— 它答不了「归哪个镜像」。
        //   两行固定格式（真机 grep `归属核对` 即可判读），不通过则重试一次（见函数内注释）。
        // ★2026-11-08 假 EGL 模式★ 本层自己就是 EGL 实现，不存在「归属给谁」的问题；
        //   核对照样会判"其它/系统GLES"然后触发下面的退回 ANGLE（句柄 0x0 ⇒ 必挂）。
        int angleOwnershipOK = a2_gl_bridge_verify_angle_ownership(eglPath, glesPath);

        // ---- ④a4 ★MG 门面不可用 ⇒ 退回 ANGLE 建面★（判据：④a3 的归属结论）----
        //   真机 iOS 16.7：`glTexImage2D flat=… 归属=系统GLES（MG=…）` ⇒ MG 自报
        //   `EGL entry point eglGetDisplay is not available in the backend library`，
        //   而本桥若继续在 MG 门面上建面 ⇒ 空指针 ⇒ SIGSEGV（`a2_gl_bridge_attach`）。
        //   归属不对时 MG 的 `egl*` 必然失败 ⇒ ★不再走 MG 门面★，EGL 入口改从 ANGLE 解析
        //   （ANGLE 本就在 ③0 以 RTLD_GLOBAL 加载、且是宿主）—— 至少能出预览帧、不崩。
        //   ★只换门面来源★：后端名 / 加载顺序 / 依赖旗标一律不动（不假装换了渲染器）。
        if (!angleOwnershipOK) {
            gEglSource = A2GlBridgeEglSourceAngle;
            eglFromMG = NO;
            a2_log_criterion(@"[A2-GLBRIDGE] ★退回 ANGLE 建面★ MG 门面归属不对 ⇒ EGL 入口改从 %s 解析"
                             @"（MG 本体仍已 RTLD_GLOBAL 加载；后端名不变=%s）",
                             eglPath.UTF8String, gBackendName);
        }
        // ★两层判据行★（MG 后端专有）：门面句柄与 ANGLE 宿主句柄都已落地、归属结论已定稿，
        //   一行答完「谁当门面、谁当宿主」。
        a2_gl_bridge_log_egl_layers();
    }
    a2_log_f(@"[A2-GLBRIDGE] 已加载兼容底：EGL 门面=%s handle=%p；EGL 宿主=%s handle=%p；"
             @"GLESv2=%s handle=%p；后端(GL 层)=%s handle=%p",
             eglFromMG ? "MG 自带 egl*" : (hostEglBackend ? "主镜像假 EGL" : "ANGLE"),
             a2_gl_bridge_egl_entry_handle(),
             hostEglBackend ? "本二进制（假 EGL 自带宿主）" : "ANGLE libEGL",
             gEglHandle,
             glesPath.UTF8String, gGlesHandle,
             glLayerName, gRendererHandle);

    // ---- ④b ★NG-GL4ES / KW：gl4es 血统的运行时开关（无条件，对齐老 Air）★ ----
    //   老 Air 在 JavaLauncher 里**无条件全局**设这两个（`Natives/JavaLauncher.m:469` / `:472`）：
    //   ① `LIBGL_NOINTOVLHACK=1`：关掉 gl4es 的「重载函数 hack」包装层（`src/gl/init.c:504` 读它）；
    //   ② `LIBGL_NORMALIZE=1`：修 GL4ES 1.1.5+ 的 banner/羊白色偏差（`src/gl/init.c:696` 读它）。
    //   两者都由 `initialize_gl4es()` 读环境变量 ⇒ 必须在下游 ⑥a 的 init 之前设好。
    //   ★不设 LIBGL_ES / LIBGL_GL★：老 Air 从不设，KW 的档位来自编译期 `-DDEFAULT_ES=3`
    //   （`src/gl/init.c:214-224`：未设/非法 ⇒ 落回 DEFAULT_ES=3）。
    //   ★解析器（set_getprocaddress）不在这里注册★：老 Air 在 makeCurrent **之后**才注册
    //   （`gl4es_family_boot.m:79-83`），见下游 ⑥a 之前那段。
    // ★老 Air 是无条件全局设★：这两个键只被 gl4es 血统读取，对 metallum/MG 无副作用。
    setenv("LIBGL_NOINTOVLHACK", "1", 1);
    setenv("LIBGL_NORMALIZE", "1", 1);
    if (a2_gl_bridge_is_krypton()) {
        // ★对齐老 Air `JavaLauncher.m:1538-1547`★：NGG_DIR_PATH 指到可写目录。
        //   缺它时上游兜底是 Android 的 /sdcard/NGG，iOS 必然 fopen 失败
        //   （`config_refresh()` 对缺失文件静默返回 ⇒ 不崩，但 config.json 永远读不到）。
        NSString *nggDocs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                                 NSUserDomainMask, YES) firstObject];
        if (nggDocs.length == 0) nggDocs = NSTemporaryDirectory();
        NSString *nggDir = [nggDocs stringByAppendingPathComponent:@"ngg"];
        [[NSFileManager defaultManager] createDirectoryAtPath:nggDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:NULL];
        setenv("NGG_DIR_PATH", nggDir.UTF8String, 1);
        a2_log_f(@"[A2-GL-BRIDGE] KW NGG_DIR_PATH=%s（可写目录，老 Air 同口径）", nggDir.UTF8String);
    }

    // ---- ⑤ 取 EGL 函数指针表（必需符号缺一即判加载失败）----
    // ★来源由 `a2_gl_bridge_egl_source()` 唯一决定★（MG 自带 ⇒ MG 句柄；否则 ⇒ ANGLE / 假 EGL 句柄）：
    //   句柄只从 `a2_gl_bridge_egl_entry_handle()` 取一份，下面所有 `egl*` 都从它解析，不各写判断。
    void *eglEntryHandle = a2_gl_bridge_egl_entry_handle();
    int missing = 0;
    BOOL sfpewEglRoute = NO;

    // ★[A2-SFPEW] 老 Air `AMETHYST_SFPEW_EGL_ROUTE=1` 模型（默认）：全量 EGL 经 SFPEW。
    //   attach 阶段先加载 SFPEW（SFPEW_EGL 已在 load 时指向 MG/ANGLE），再用它的
    //   `eglGetProcAddress` 解析整张 EGL 表；这样 context/surface/swap 不分叉。
    // ★顺序修正（lastlog-200）★：SFPEW 的 `eglGetProcAddress` 会向 MG 查
    //   `eglGetCurrentContext`/`eglGetDisplay`；MG 2.0.16 在前端 EGL 未 bootstrap
    //   （mg_init_gles 未跑）时这些入口不可用，真机会卡在 attach。老 Air 的 MG
    //   没有这个时序依赖，但本版有 ⇒ 必须先完成 MG bootstrap，再走 SFPEW 全量路由。
    // ★2026-12-12 老 Air Task179 默认模型（full EGL route）★
    //   (b) split（EGL 全从真后端 dlsym）：SFPEW 的 lifecycle 一次都不被调用，
    //       sfpewRegisterContextDispatch / NoteDispatchCurrentContext 从不登记 ⇒
    //       registry 恒空 ⇒ "No context is current"（lastlog-214 实锤）。
    //   (c) full route：EGL 全部从 SFPEW 的 eglGetProcAddress 解析，lifecycle 经
    //       SFPEW → SFPEW_EGL（MG）转发；这是 Android/FCL 实测模型，老 Air 默认 YES。
    //   本包另把 SFPEW 兼容层的上下文改成 ES3（它的 shader 是 #version 300 es）。
    //   opt-out：A2_SFPEW_EGL_ROUTE=0 回到 split（只用于 A/B 对照）。
    const char *sfpewRouteEnv = getenv("A2_SFPEW_EGL_ROUTE");
    BOOL sfpewEglRouteWanted = YES;
    if (sfpewRouteEnv != NULL && sfpewRouteEnv[0] == '0') sfpewEglRouteWanted = NO;
    if (sfpewEglRouteWanted && gSfpewTier && a2_gl_bridge_is_mobileglues()) {
        a2_log_criterion(@"[A2-SFPEW] EGL 全量路由 A/B 开启：先完成 MG bootstrap（mg_init_gles）");
        a2_gl_bridge_mg_egl_bootstrap();
    }
    if (sfpewEglRouteWanted && gSfpewTier) {
        int sfpewRC = a2_sfpew_host_load_for_egl();
        if (sfpewRC == 0) {
            missing = a2_gl_bridge_apply_sfpew_egl_table();
            if (missing == 0) {
                sfpewEglRoute = YES;
                a2_log_criterion(@"[A2-SFPEW] EGL 全量路由生效（A/B）：display/config/context/surface/"
                                 @"makeCurrent/swap 全部经 SFPEW（后端=%s）",
                                 gSfpewStandalone ? "包内 ANGLE" : "libmobileglues.dylib");
            } else {
                a2_log_criterion(@"[A2-SFPEW] EGL 全量路由缺入口=%d ⇒ 回退原 EGL 表（不阻断）", missing);
            }
        } else {
            a2_log_criterion(@"[A2-SFPEW] EGL 全量路由前置加载失败 rc=%d ⇒ 回退原 EGL 表", sfpewRC);
        }
    }

    if (!sfpewEglRoute) {
        // ★2026-12-12★ SFPEW 全量表缺入口只代表“回退到原 EGL 表”，不能把 missing
        //   带进原表判定：原表全齐时末尾 `if (missing)` 仍会把这次 attach 误判成 -4
        //   （真机现象：直接提示“没建出上下文”）。回退前必须清零。
        missing = 0;
        gEglGetDisplay          = (A2PFN_eglGetDisplay)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglGetDisplay", &missing);
        gEglInitialize          = (A2PFN_eglInitialize)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglInitialize", &missing);
        gEglChooseConfig        = (A2PFN_eglChooseConfig)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglChooseConfig", &missing);
        gEglCreateContext       = (A2PFN_eglCreateContext)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglCreateContext", &missing);
        gEglCreateWindowSurface = (A2PFN_eglCreateWindowSurface)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglCreateWindowSurface", &missing);
        gEglMakeCurrent         = (A2PFN_eglMakeCurrent)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglMakeCurrent", &missing);
        gEglGetError            = (A2PFN_eglGetError)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglGetError", &missing);
        gEglSwapBuffers         = (A2PFN_eglSwapBuffers)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglSwapBuffers", &missing);
        // ★MG 自己的 eglSwapBuffers★：翻译层的命令队列在这里出队；没有就保持 NULL。
        if (gMgEglSwapBuffers == NULL && gRendererHandle != NULL) {
            gMgEglSwapBuffers = (A2PFN_eglSwapBuffers)dlsym(gRendererHandle, "eglSwapBuffers");
        }
        gEglGetConfigAttrib   = (A2PFN_eglGetConfigAttrib)a2_gl_bridge_egl_symbol(eglEntryHandle, "eglGetConfigAttrib", NULL);
        gEglBindAPI           = (A2PFN_eglBindAPI)dlsym(eglEntryHandle, "eglBindAPI");
        gEglGetProcAddress    = (A2PFN_eglGetProcAddress)dlsym(eglEntryHandle, "eglGetProcAddress");
        gEglDestroySurface    = (A2PFN_eglDestroySurface)dlsym(eglEntryHandle, "eglDestroySurface");
        gEglDestroyContext    = (A2PFN_eglDestroyContext)dlsym(eglEntryHandle, "eglDestroyContext");
        gEglTerminate         = (A2PFN_eglTerminate)dlsym(eglEntryHandle, "eglTerminate");
        gEglQuerySurface      = (A2PFN_eglQuerySurface)dlsym(eglEntryHandle, "eglQuerySurface");
    }
    a2_log_criterion(@"[A2-GLBRIDGE] swap 符号：MG=%p EGL=%p（sfpewRoute=%d）",
                     (void *)gMgEglSwapBuffers, (void *)gEglSwapBuffers, sfpewEglRoute ? 1 : 0);
    if (missing) {
        const char *lostEntry = a2_gl_bridge_egl_entry_missing();
        a2_log_f(@"[A2-GLBRIDGE] ★attach 中止★ 缺 egl 入口：%s（函数指针表不全 ⇒ 不继续解引用）",
                 (lostEntry != NULL) ? lostEntry : "未知");
        a2_gl_bridge_teardown();
        return A2GlBridgeErrLoadFailed;
    }

    // ---- ⑤b ★[A2-SFPEW] 契约④：makeCurrent / swapBuffers 交给 SFPEW★ ----
    //   为什么在建面表取完之后换：display/config/context/surface 仍由**宿主 / 已选后端**用自己的 EGL 建
    //   （契约①，上面 ⑤ 从 `eglEntryHandle` 解析 —— 一处不改）；只把这两个「每次切上下文 / 每次换页
    //   都要走一遍」的入口换成 SFPEW 的实现，它的固定管线状态才有机会在这两个时点同步。
    //   ★判据是 `gSfpewTier`（档位与兼容层共用）★：SFPEW 的 makeCurrent/swap 会转交给它自己的后端
    //   （档位 = 包内 ANGLE；兼容层 = 已选渲染器的 dylib），因此两种入口的语义一致 ——
    //   兼容层叠加时 MG 的 makeCurrent/swap 仍是同一份实现，只是外面多了一层状态同步。
    //   ★gSfpewTier 为 0（没开开关 / 兼容层未就绪）⇒ 这两枚入口仍是原函数，逐位不变。★
    // ★2026-11-01 真机证据（lastlog-141）★ 兼容层下把 makeCurrent/swap 交给 SFPEW 会返回 false
    //   （eglError=0x3000，即 EGL 本身没报错，是 SFPEW 的包装层没转成功）⇒ GL 桥 rc=-4 ⇒ 启动链误报 -12。
    //   因此：**只有独立档位**（整条链都由 SFPEW 当 EGL 提供者）才换这两个入口；
    //   兼容层只接管 GL 符号解析（⑦），EGL 生命周期仍归宿主，行为与未开兼容层时逐位一致。
    if (gSfpewStandalone) {
        // ★延迟加载配套★：SFPEW 在 attach 时还只是「已登记待载」，handle=NULL；
        //   先把原后端入口存起来，装一个分发器。预览帧走原后端；建 VM 后
        //   `a2_sfpew_host_arm_load` 真正 dlopen，handle 出现，后续 makeCurrent/swap 自动走 SFPEW。
        gEglMakeCurrentBackend = gEglMakeCurrent;
        gEglSwapBuffersBackend = gEglSwapBuffers;
        gEglMakeCurrent = a2_gl_bridge_sfpew_make_current_dispatch;
        gEglSwapBuffers = a2_gl_bridge_sfpew_swap_buffers_dispatch;
        a2_log_criterion(@"[A2-SFPEW] 契约④：eglMakeCurrent/eglSwapBuffers 已装分发器"
                         @"（SFPEW 延迟到建 VM 后加载；handle 未出现前回退原后端；档位=%d 兼容层=%d）",
                         gSfpewStandalone, (gSfpewTier && !gSfpewStandalone) ? 1 : 0);
    }

    // ---- ⑤c ★[A2-MG-EGL] MobileGlues 前端 EGL 生命周期接管 + mg_init_gles 引导★ ----
    //   位置是契约：① 在 ⑤ 取表**之后**（否则下面这些入口会被重新覆盖回原来源）；
    //                ② 在 ⑥ 的 `eglBindAPI` / `eglCreateContext` / `eglMakeCurrent` **之前**
    //                   （前端内部的一次性 `LOAD_EGL` 必须第一次就用对来源）。
    //   命中面只有 MG：非 MG 后端在第一行就返回，函数指针与调用顺序一个字节不动。
    //   失败 ⇔ 保持原来源（本单之前的行为），不做任何降级以外的动作。
    a2_gl_bridge_mg_egl_bootstrap();

    // ★[A2-SFPEW] bootstrap 只负责 mg_init_gles；它末尾会把 gEgl* 切到 MG 前端。
    //   全量路由模式下必须把整张 EGL 表重新盖回 SFPEW，否则又变成「infra MG、
    //   lifecycle MG、SFPEW 被摘出 EGL 链」的模型 (b)。
    if (sfpewEglRoute) {
        int remissing = a2_gl_bridge_apply_sfpew_egl_table();
        a2_log_criterion(@"[A2-SFPEW] MG bootstrap 后恢复全量 EGL 路由：缺入口=%d"
                         @"（context/surface/makeCurrent/swap 仍经 SFPEW→MG）", remissing);
    }

    // ---- ⑤d ★[A2-SFPEW] 兼容层：EGL 生命周期保持 MG，SFPEW 只做 GL 转发★ ----
    //   ★对齐老 Air 的 [fix/sfpew-split-egl] 模型★：
    //     · SFPEW 叠加在 MobileGlues 上时，CreateContext/DestroyContext/MakeCurrent/
    //       SwapBuffers 全部留在 MG 前端；SFPEW 的 EGL 导出一次都不调用；
    //     · Java 侧 LWJGL 仍加载 SFPEW（GL 前端），SFPEW 内部通过 SFPEW_EGL 把 GL
    //       转发给 MG；MG 的 per-context 状态由 MG 自己的 EGL 生命周期建立。
    //   ★为什么不能把 makeCurrent/swap 包给 SFPEW★：那会把 EGL 劈成两半（infra 来自
    //   MG、lifecycle 先进 SFPEW 再转发 MG），老 Air 实测这正是 SFPEW+MG 在
    //   1.7.10/1.12.2 崩溃的成因；本机 lastlog-198 的 updateClientAttribs 崩溃也吻合。
    //   独立 SFPEW 档位（gSfpewStandalone）仍按 ⑤b 让 SFPEW 接 EGL —— 那一档后端就是
    //   ANGLE，SFPEW 是唯一的 EGL 提供者，不存在拆分。
    if (gSfpewTier && !gSfpewStandalone) {
        a2_log_criterion(@"[A2-SFPEW] 兼容层 EGL 路由=%s（老 Air full-egl 默认；MG 前端=%d）",
                         sfpewEglRoute ? "全量经 SFPEW→MG" : "split（A2_SFPEW_EGL_ROUTE=0）",
                         gMgLifecycleActive ? 1 : 0);
    }

    // ---- ⑥ 建 EGL display / config / context / surface ----
    gDpy = gEglGetDisplay(A2_EGL_DEFAULT_DISPLAY);
    if (gDpy == A2_EGL_NO_DISPLAY) {
        a2_log_f(@"%s ★阻断★：EGL 建面失败：eglGetDisplay 返回 NO_DISPLAY（eglError=0x%x）",
                 A2GlBridgeJudgementTag, (unsigned)(gEglGetError ? gEglGetError() : 0));
        a2_gl_bridge_teardown();
        return A2GlBridgeErrEgl;
    }
    {
        A2EGLint major = 0, minor = 0;
        if (!gEglInitialize(gDpy, &major, &minor)) {
            a2_log_f(@"%s ★阻断★：EGL 建面失败：eglInitialize 返回 false（eglError=0x%x）",
                     A2GlBridgeJudgementTag, (unsigned)(gEglGetError ? gEglGetError() : 0));
            a2_gl_bridge_teardown();
            return A2GlBridgeErrEgl;
        }
        a2_log_f(@"%s EGL 显示已初始化：version=%d.%d display=%p", A2GlBridgeJudgementTag,
                 (int)major, (int)minor, (void *)gDpy);
    }
    if (gEglBindAPI != NULL) gEglBindAPI(A2_EGL_OPENGL_ES_API);

    // ★本段起 isKrypton 是「gl4es 家族」的开关（变量名沿用）★：
    //   `libnggl4es_kw.dylib` 与 `libnggl4es.dylib` 都按老 Air 的 ES3 config /
    //   surface=NULL / context / initialize_gl4es 口径走；其它后端（metallum /
    //   MG / MobileGlues …）的 config、surface、顺序一字不动。
    //   ★GLES1 拒绝仍只对 `_kw` 生效★：resolver 里单独调 a2_gl_bridge_is_krypton()。
    const BOOL isKrypton = a2_gl_bridge_is_gl4es_family();

    {
        // ★NG-GL4ES / KW 的 config：逐条对齐老 Air `Natives/ctxbridges/gl_bridge.m:1690-1698`（926629869）★
        //   · `EGL_SURFACE_TYPE = WINDOW|PBUFFER`（老 Air :1696 两项都给）
        //   · `EGL_RENDERABLE_TYPE = EGL_OPENGL_ES3_BIT (0x40)`（老 Air :1697 —— ★P0★：曾经误用 ES2_BIT）
        //   · RGBA=8/8/8/8、`EGL_DEPTH_SIZE = 24`（老 Air :1690-1695）
        //   · **不加** `EGL_STENCIL_SIZE`（老 Air 的 attribs 里没有这一项）
        const A2EGLint cfgAttribsKrypton[] = {
            A2_EGL_SURFACE_TYPE,    A2_EGL_WINDOW_BIT | A2_EGL_PBUFFER_BIT,
            A2_EGL_RENDERABLE_TYPE, A2_EGL_OPENGL_ES3_BIT,
            A2_EGL_RED_SIZE,        8,
            A2_EGL_GREEN_SIZE,      8,
            A2_EGL_BLUE_SIZE,       8,
            A2_EGL_ALPHA_SIZE,      8,
            A2_EGL_DEPTH_SIZE,      24,
            A2_EGL_NONE
        };
        const A2EGLint cfgAttribs[] = {
            A2_EGL_SURFACE_TYPE,    A2_EGL_WINDOW_BIT,
            A2_EGL_RENDERABLE_TYPE, A2_EGL_OPENGL_ES2_BIT,
            A2_EGL_RED_SIZE,        8,
            A2_EGL_GREEN_SIZE,      8,
            A2_EGL_BLUE_SIZE,       8,
            A2_EGL_ALPHA_SIZE,      8,
            A2_EGL_DEPTH_SIZE,      24,
            A2_EGL_STENCIL_SIZE,    8,
            A2_EGL_NONE
        };
        // ★[A2-SFPEW] 本档位的 config★：与上面逐项相同（RGBA8 / D24S8），只把 RENDERABLE_TYPE
        //   从 ES2_BIT 换成 **ES3_BIT** —— 它生成的着色器是 `#version 300 es`，上下文必须是 ES3
        //   （见 ⑥ 里 wantVersion 的同一理由；config 与 context 两边口径必须一致，否则 EGL_BAD_MATCH）。
        //   ★只在本档位生效★：其它后端仍用上面的 cfgAttribs / KW 的 cfgAttribsKrypton。
        const A2EGLint cfgAttribsSfpew[] = {
            A2_EGL_SURFACE_TYPE,    A2_EGL_WINDOW_BIT,
            A2_EGL_RENDERABLE_TYPE, A2_EGL_OPENGL_ES3_BIT,
            A2_EGL_RED_SIZE,        8,
            A2_EGL_GREEN_SIZE,      8,
            A2_EGL_BLUE_SIZE,       8,
            A2_EGL_ALPHA_SIZE,      8,
            A2_EGL_DEPTH_SIZE,      24,
            A2_EGL_STENCIL_SIZE,    8,
            A2_EGL_NONE
        };
        A2EGLint numCfg = 0;
        // ★2026-12-05 lastlog-145★ ES2 档位必须用 ES2_BIT 的 config，
        //   不能继续用 cfgAttribsKrypton（它写死 EGL_OPENGL_ES3_BIT）。
        //   否则 eglCreateContext 请求 version=2 仍会拿到 ES3 上下文。
        const BOOL kwWantES2 = (a2_gl_bridge_kw_context_mode() == 2);
        const A2EGLint *chosenAttribs = isKrypton
            ? (kwWantES2 ? cfgAttribs : cfgAttribsKrypton)
            : (gSfpewStandalone ? cfgAttribsSfpew : cfgAttribs);
        if (!gEglChooseConfig(gDpy, chosenAttribs, &gCfg, 1, &numCfg)
            || numCfg < 1 || gCfg == NULL) {
            a2_log_f(@"%s ★阻断★：EGL 建面失败：eglChooseConfig 无可用配置（eglError=0x%x）",
                     A2GlBridgeJudgementTag, (unsigned)(gEglGetError ? gEglGetError() : 0));
            a2_gl_bridge_teardown();
            return A2GlBridgeErrEgl;
        }
        // ★判据：选定配置的 Alpha/Depth 位深★ —— 证明建面用的确实是「请求的那份配置」，
        //   也是「EGL 表到底从哪个镜像取的」这条结论的旁证（MG 自带 EGL 时同样出这一行）。
        if (gEglGetConfigAttrib != NULL) {
            A2EGLint alphaBits = -1, depthBits = -1;
            gEglGetConfigAttrib(gDpy, gCfg, A2_EGL_ALPHA_SIZE, &alphaBits);
            gEglGetConfigAttrib(gDpy, gCfg, A2_EGL_DEPTH_SIZE, &depthBits);
            a2_log_criterion(@"[A2-GLBRIDGE] 选定 EGL config：alpha=%d depth=%d（请求 8/24）",
                             (int)alphaBits, (int)depthBits);
        }
    }

    // ---- ⑥0b ★drawable 尺寸口径统一★（真机 1.20.1+MobileGlues：请求 2622x1206 / 实现 874x402）----
    // 口径：drawable 像素 = 宿主窗口 bounds（点）× screen.scale（渲染倍率已在上层乘进 widthPixels）。
    // ★三处必须是同一份值★：① 向实现请求的 EGL_WIDTH/EGL_HEIGHT；② 宿主图层的
    //   contentsScale / drawableSize；③ 本层 viewport/清屏区域（⑧ 的 gWidthPixels/gHeightPixels）。
    // 若宿主只能给点尺寸（图层不接受像素口径），请求值也一律改用点 —— 绝不「请求 3 倍、实得 1 倍」。
    int drawableW = host->surface.widthPixels;
    int drawableH = host->surface.heightPixels;
    if (drawableW <= 0 || drawableH <= 0) {
        drawableW = host->surface.widthPoints;
        drawableH = host->surface.heightPoints;
        a2_log_f(@"%s 宿主未给像素尺寸 ⇒ 请求值与 drawable 一律改用点尺寸（%dx%d）",
                 A2GlBridgeJudgementTag, drawableW, drawableH);
    }
    // ★最后一层兜底★（1.13–1.16 + MG/ANGLE 路线）：宿主既没给像素也没给点（窗口尚未布局 /
    //   取到了另一扇窗）时，直接从承载视图自己的 bounds × contentScaleFactor 算像素 ——
    //   否则下面会带着 0×0 去建面，viewport 随之被设成 0×0（真机 lastlog-324 的那条症状）。
    if ((drawableW <= 0 || drawableH <= 0) && a2_gl_bridge_mg_angle_route()) {
        A2GlBridgeRect vb = a2_gl_bridge_view_bounds(host->surface.nativeView);
        double vscale = 0.0;
        @try {
            NSNumber *cs = [(__bridge id)host->surface.nativeView valueForKey:@"contentScaleFactor"];
            if ([cs isKindOfClass:[NSNumber class]]) vscale = cs.doubleValue;
        } @catch (__unused NSException *e) { vscale = 0.0; }
        if (vscale <= 0.0) vscale = (double)host->surface.contentScaleX;
        if (vscale <= 0.0) vscale = 1.0;
        int fw = (int)(vb.width * vscale + 0.5);
        int fh = (int)(vb.height * vscale + 0.5);
        a2_log_f(@"%s ★宿主尺寸为空★（px=%dx%d pt=%dx%d）⇒ 改用承载视图 bounds=%.0fx%.0f × %.2f = %dx%d px",
                 A2GlBridgeJudgementTag, host->surface.widthPixels, host->surface.heightPixels,
                 host->surface.widthPoints, host->surface.heightPoints,
                 vb.width, vb.height, vscale, fw, fh);
        if (fw > 0 && fh > 0) { drawableW = fw; drawableH = fh; }
    }
    if (!a2_gl_bridge_align_drawable(renderable, drawableW, drawableH,
                                     host->surface.widthPoints, host->surface.contentScaleX)) {
        // 句柄既不认 contentsScale 也不认 drawableSize（或它根本不是图层）
        // ⇒ 实现只能按点尺寸建 drawable，请求值跟着改用点，两边保持一致。
        if (drawableW != host->surface.widthPoints || drawableH != host->surface.heightPoints) {
            a2_log_f(@"%s ★宿主只能给点尺寸★：请求值由 %dx%d 像素改用 %dx%d 点（两边必须一致）",
                     A2GlBridgeJudgementTag, drawableW, drawableH,
                     host->surface.widthPoints, host->surface.heightPoints);
            drawableW = host->surface.widthPoints;
            drawableH = host->surface.heightPoints;
        }
    }
    a2_log_f(@"%s drawable 目标=%dx%d 像素；点=%dx%d；scale=%.2f；宿主窗口 level=%.0f",
             A2GlBridgeJudgementTag, drawableW, drawableH,
             host->surface.widthPoints, host->surface.heightPoints,
             (double)host->surface.contentScaleX,
             a2_gl_bridge_window_level(host->surface.nativeWindow));

    // ---- ⑥0 ★NG-GL4ES / KW：surface 先于 context（对齐老 Air 建面顺序）★ ----
    //   老 Air `gl_bridge.m:1838`（eglCreateWindowSurface）在建 context 的 `:1875` **之前**，
    //   且 gl4es 家族传的是 **NULL** 属性（只有 MobileGL 才显式给 EGL_WIDTH/HEIGHT）⇒
    //   KW 这里也直接 NULL，不做「先带尺寸、失败再退」的多余尝试。
    if (isKrypton) {
        gSurf = gEglCreateWindowSurface(gDpy, gCfg, (A2EGLNativeWindowType)renderable, NULL);
        if (gSurf == A2_EGL_NO_SURFACE) {
            a2_log_f(@"%s ★阻断★：EGL 建面失败：eglCreateWindowSurface(NULL 属性) 返回 NO_SURFACE"
                     @"（eglError=0x%x；句柄=%p 像素格式=%d）",
                     A2GlBridgeJudgementTag, (unsigned)(gEglGetError ? gEglGetError() : 0),
                     renderable, host->surface.pixelFormat);
            a2_gl_bridge_teardown();
            return A2GlBridgeErrEgl;
        }
    }

    {
        // ★NG-GL4ES / KW 是 `-DDEFAULT_ES=3` 编的★（上游口径：只在 GLES3 上转译，绕开 ANGLE 的
        //   GLES1 路径）⇒ 它要 ES3 上下文；其它后端仍然只要 ES2（行为一字不改）。
        //   实现上先按需版本建、被拒再退 ES2 —— 退回去时**如实记一行**，不假装拿到了 ES3。
        //
        // ★A/B 探针：偏好键 `A2KWUseES1`（Boolean，默认 NO）★
        //   NO  ⇒ 请求 ES3（现状）
        //   YES ⇒ 请求 ES1（EGL_OPENGL_ES_API + client version 1；验证「谁在用 GLES1 入口、
        //         而 ANGLE 的 GLES1 状态未初始化」这条假设）
        //   只作用于 NG-GL4ES / KW；键不存在时用编译期默认 A2_KW_CONTEXT_MODE_DEFAULT（A/B 两包靠它分叉）。
        // ★KW 上下文模式（三档）★：A2KWContextMode = "es1" | "es2" | "es3"（缺省看编译期宏）。
        //   真机历史：ES3 ⇒ KW 调 GLES1 撞 ANGLE GLES1State 崩；ES1 ⇒ 只有 GL ES1.1 能力、MC 拒启；
        //   ES2 与「ES3+shader 模拟」两条路待验。
        const NSInteger kwMode = a2_gl_bridge_kw_context_mode();   // 0=ES3 1=ES1 2=ES2
        if (isKrypton) {
            a2_log_f(@"[A2-GL-BRIDGE] KW 上下文模式=%s（键 A2KWContextMode；0=ES3 1=ES1 2=ES2）",
                     (kwMode == 1) ? "ES1" : ((kwMode == 2) ? "ES2" : "ES3"));
        }
        // ★宿主 EGL 后端只认 ES3★：假 EGL 的 `eglCreateContext` 明确拒绝 version≠3
        //   （不做 ES2 降级，见 a2_eagl_egl.m）；它的 EAGLContext 也只按 ES3 建。
        const A2EGLint wantVersion = isKrypton ? (kwMode == 1 ? 1 : (kwMode == 2 ? 2 : 3))
                                               : (hostEglBackend ? 3 : ((gSfpewStandalone || gSfpewTier) ? 3 : 2));
        A2EGLint gotVersion = wantVersion;   // ★实际拿到的版本★（回退时为 fbVersion，日志按它记，不假装）
        A2EGLint gotMinor = 0;               // ★ES3.1 的 minor★：KW/gl4es 的 program resource / memoryBarrierBuffer 需要
        A2EGLint gotClientArrays = 0;        // 1 = 本次成功建上下文时带了客户端数组属性
        // ★2026-12-05 lastlog-155★ KW 在 ES3.0 上调用 glGetProgramResourceLocationIndex（ES3.1）
        //   以及插入 memoryBarrierBuffer()（GLSL ES3.1）⇒ 每帧 "OpenGL ES 3.1 Required"。
        //   ANGLE 的 EGL_CONTEXT_CLIENT_VERSION=3 只给 3.0；必须显式带 MINOR_VERSION=1。
        //   先试 3.1，失败再退回 3.0；客户端数组属性仍按 146 的方案兼容重试。
        const A2EGLint kwFallbackVersion = (wantVersion == 1) ? 3 : 2;
        for (int vi = 0; vi < 2 && gCtx == A2_EGL_NO_CONTEXT; vi++) {
            const A2EGLint tryVersion = (vi == 0) ? wantVersion : kwFallbackVersion;
            if (vi == 1 && (!isKrypton || wantVersion == 2)) break;
            const int minorStart = (isKrypton && tryVersion == 3) ? 1 : 0;
            for (int minor = minorStart; minor >= 0 && gCtx == A2_EGL_NO_CONTEXT; minor--) {
                const int caStart = isKrypton ? 1 : 0;   // 非 KW 后端不加这个属性，行为不变
                for (int ca = caStart; ca >= 0 && gCtx == A2_EGL_NO_CONTEXT; ca--) {
                    A2EGLint attrs[10];
                    int n = 0;
                    if (ca) {
                        attrs[n++] = A2_EGL_CONTEXT_CLIENT_ARRAYS_ENABLED_ANGLE;
                        attrs[n++] = A2_EGL_TRUE;
                    }
                    attrs[n++] = A2_EGL_CONTEXT_CLIENT_VERSION;
                    attrs[n++] = tryVersion;
                    if (minor > 0) {
                        attrs[n++] = A2_EGL_CONTEXT_MINOR_VERSION;
                        attrs[n++] = minor;
                    }
                    attrs[n++] = A2_EGL_NONE;
                    gCtx = gEglCreateContext(gDpy, gCfg, A2_EGL_NO_CONTEXT, attrs);
                    if (gCtx != A2_EGL_NO_CONTEXT) {
                        gotVersion = tryVersion;
                        gotMinor = minor;
                        gotClientArrays = ca;
                        break;
                    }
                    const A2EGLint e = (gEglGetError != NULL) ? gEglGetError() : 0;
                    a2_log_f(@"[A2-RENDERER] NG-GL4ES 上下文：ES%ld.%d + 客户端数组=%s 被拒"
                             @"（eglError=0x%x）", (long)tryVersion, minor, ca ? "开" : "关",
                             (unsigned)e);
                }
            }
        }
        if (gCtx == A2_EGL_NO_CONTEXT) {
            a2_log_f(@"%s ★阻断★：EGL 建面失败：eglCreateContext 返回 NO_CONTEXT（eglError=0x%x）",
                     A2GlBridgeJudgementTag, (unsigned)(gEglGetError ? gEglGetError() : 0));
            a2_gl_bridge_teardown();
            return A2GlBridgeErrEgl;
        }
        // ★`&& !gSfpewStandalone`★ 与接入前逐位等价：这一行的判据本来只是「不想用 ES2 的后端」，
        //   接入前命中的是 KW 与宿主 EGL 后端（libeagl，wantVersion=3）——两处照旧命中；
        //   新增的 SFPEW 也只是 ES3，但它不是 NG-GL4ES，本行文案对它就是假标签 ⇒ 只把它排除。
        //   ★兼容层不参与★：它不改 wantVersion（上面那一行只认 gSfpewStandalone）。
        if (!gSfpewStandalone) {
            a2_log_f(@"[A2-RENDERER] NG-GL4ES 上下文就绪：请求 client version=ES%ld 实得=ES%ld.%ld"
                     @" 客户端数组=%s context=%p",
                     (long)wantVersion, (long)gotVersion, (long)gotMinor,
                     gotClientArrays ? "开" : "关", (void *)gCtx);
        }
    }

    // ---- ⑥1 其余后端：surface（KW 已在 ⑥0 建过，属性为 NULL）----
    if (!isKrypton) {
        // ★宿主 EGL 后端★：native window 必须是 `A2FakeEglWindowSize{宽, 高, 图层}` ——
        //   假 EGL 据此把 CAEAGLLayer 当 drawable（上屏）；普通后端仍就传图层指针。
        //   ★box 是栈变量★，eglCreateWindowSurface 内部会同步读走（不存指针）。
        A2FakeEglWindowSize hostWinBox = { 0, 0, NULL };
        A2FakeEglWindowSize *hostWinBoxPtr = NULL;
        if (hostEglBackend) {
            hostWinBox.width  = (A2EGLint)drawableW;
            hostWinBox.height = (A2EGLint)drawableH;
            hostWinBox.layer  = renderable;
            hostWinBoxPtr = &hostWinBox;
        }
        // 先带尺寸建；若实现不接受 EGL_WIDTH/HEIGHT（非核心 EGL 属性）再退到无属性。
        const A2EGLint surfAttribs[] = {
            A2_EGL_WIDTH,  (A2EGLint)drawableW,
            A2_EGL_HEIGHT, (A2EGLint)drawableH,
            A2_EGL_NONE
        };
        // 真 EGL（ANGLE）只认 CAMetalLayer；假 EGL 走自己的 A2FakeEglWindowSize 契约，不改。
        // ★必须用 sized 入口★：它把宿主像素数直接写进该层的 drawableSize（此时 gWidthPixels 还是 0，
        //   老路径因此把 0×0 的层交给 ANGLE ⇒ 交换链无呈现目标）。
        void *eglRenderable = hostEglBackend ? renderable
                                             : a2_gl_bridge_metal_layer_for_sized(renderable, drawableW, drawableH,
                                                                                  "attach 建面前");
        gSurfaceLayer = eglRenderable;
        gSurf = gEglCreateWindowSurface(gDpy, gCfg,
                                        a2_gl_bridge_window_arg(hostWinBoxPtr, eglRenderable), surfAttribs);
        if (gSurf == A2_EGL_NO_SURFACE) {
            A2EGLint e1 = gEglGetError ? gEglGetError() : 0;
            a2_log_f(@"[A2-GLBRIDGE] EGL 建面：带尺寸(%dx%d 像素)失败 eglError=0x%x ⇒ 退到无属性重试",
                     drawableW, drawableH, (unsigned)e1);
            gSurf = gEglCreateWindowSurface(gDpy, gCfg,
                                            a2_gl_bridge_window_arg(hostWinBoxPtr, eglRenderable), NULL);
        }
        if (gSurf == A2_EGL_NO_SURFACE) {
            a2_log_f(@"%s ★阻断★：EGL 建面失败：eglCreateWindowSurface 返回 NO_SURFACE（eglError=0x%x；句柄=%p 像素格式=%d）",
                     A2GlBridgeJudgementTag, (unsigned)(gEglGetError ? gEglGetError() : 0),
                     renderable, host->surface.pixelFormat);
            a2_gl_bridge_teardown();
            return A2GlBridgeErrEgl;
        }
        // ★2026-10-31 黑屏诊断（6616cae 真机：swap 已提交但屏幕全黑）★
        //   记录「交给 eglCreateWindowSurface 的到底是什么」：
        //   hostEglBackend=1 ⇒ A2FakeEglWindowSize{宽,高,图层}（假 EGL 契约）；
        //   hostEglBackend=0 ⇒ 图层/视图指针本身（真 EGL，如 ANGLE 方案 A）。
        {
            const char *cls = "(null)";
            if (renderable != NULL) {
                @try {
                    id obj = (__bridge id)renderable;
                    cls = NSStringFromClass([obj class]).UTF8String;
                } @catch (__unused NSException *e) {
                    cls = "(not-an-objc-object)";
                }
            }
            a2_log_f(@"[A2-GLBRIDGE] EGL 建面成功：surface=%p hostEglBackend=%d renderable=%p class=%s drawable=%dx%d 像素",
                     (void *)gSurf, hostEglBackend ? 1 : 0, eglRenderable, cls, drawableW, drawableH);
        }
    }

    // ---- ⑥1b ★建面后的尺寸校验与修复★（只在「MG 当门面 + ANGLE 当宿主」路线生效）----
    //   ① 默认打一行四层口径探针（surface / 图层 / 视图 / 窗口），任何一层 0×0 一眼可见；
    //   ② 实现回报 0×0 的 surface 一律「重写 drawableSize + 重建一次」，并把重建后的回报再打一行。
    //   ★为什么必须校验★：ANGLE 对 0×0 的 window surface 不报错（建面 rc=成功），
    //   失败要等到每帧 viewport=0,0 0x0、中心像素恒 0 才显形 —— 那时已经很难回溯是哪一层为 0。
    if (!isKrypton && a2_gl_bridge_mg_angle_route()) {
        a2_gl_bridge_log_surface_probe(host->surface.nativeView, gSurfaceLayer, gSurf, "attach 建面后");
        if (gEglQuerySurface != NULL) {
            A2EGLint qw = 0, qh = 0;
            int okW = gEglQuerySurface(gDpy, gSurf, A2_EGL_WIDTH, &qw);
            int okH = gEglQuerySurface(gDpy, gSurf, A2_EGL_HEIGHT, &qh);
            if (okW && okH && (qw <= 0 || qh <= 0)) {
                a2_log_criterion(@"[A2-EGL-PROBE] ★surface 回报 0×0★ 实测=%dx%d（请求=%dx%d）"
                                 @"⇒ 重写图层 drawableSize 后重建表面一次",
                                 (int)qw, (int)qh, drawableW, drawableH);
                a2_gl_bridge_force_drawable_px(gSurfaceLayer, drawableW, drawableH, "0×0 重建前");
                const A2EGLint retryAttribs[] = {
                    A2_EGL_WIDTH,  (A2EGLint)drawableW,
                    A2_EGL_HEIGHT, (A2EGLint)drawableH,
                    A2_EGL_NONE
                };
                A2EGLSurface retry = gEglCreateWindowSurface(gDpy, gCfg, gSurfaceLayer, retryAttribs);
                if (retry == A2_EGL_NO_SURFACE) {
                    retry = gEglCreateWindowSurface(gDpy, gCfg, gSurfaceLayer, NULL);
                }
                if (retry == A2_EGL_NO_SURFACE) {
                    a2_log_f(@"[A2-EGL-PROBE] ★重建失败★ eglError=0x%x；沿用原表面（viewport 按请求值 %dx%d 设）",
                             (unsigned)(gEglGetError ? gEglGetError() : 0), drawableW, drawableH);
                } else {
                    A2EGLSurface oldSurf = gSurf;
                    gSurf = retry;
                    if (gEglDestroySurface != NULL && oldSurf != A2_EGL_NO_SURFACE) {
                        gEglDestroySurface(gDpy, oldSurf);
                    }
                    A2EGLint rw = 0, rh = 0;
                    if (gEglQuerySurface(gDpy, gSurf, A2_EGL_WIDTH, &rw) &&
                        gEglQuerySurface(gDpy, gSurf, A2_EGL_HEIGHT, &rh)) {
                        a2_log_criterion(@"[A2-EGL-PROBE] 重建后 surface=%p 实现回报=%dx%d",
                                         (void *)gSurf, (int)rw, (int)rh);
                    }
                }
            }
        }
    }

    if (!gEglMakeCurrent(gDpy, gSurf, gSurf, gCtx)) {
        a2_log_f(@"%s ★阻断★：EGL 建面失败：eglMakeCurrent 返回 false（eglError=0x%x）",
                 A2GlBridgeJudgementTag, (unsigned)(gEglGetError ? gEglGetError() : 0));
        a2_gl_bridge_teardown();
        return A2GlBridgeErrEgl;
    }

    a2_log_f(@"%s EGL 就绪：display=%p config=%p context=%p surface=%p（%dx%d 像素；像素格式=%d）",
             A2GlBridgeJudgementTag, (void *)gDpy, (void *)gCfg, (void *)gCtx, (void *)gSurf,
             host->surface.widthPixels, host->surface.heightPixels, host->surface.pixelFormat);

    // ★2026-12-05 lastlog-145★ 实际上下文版本判据：上一版只改了请求值，
    //   config 仍是 ES3_BIT，KW 日志里 `GL_EXT_draw_buffers is in core ES3`
    //   证明拿到的还是 ES3。这里直接问当前上下文 GL_VERSION，确认 ES2 测试
    //   到底有没有生效。
    {
        typedef const unsigned char *(*A2PFN_glGetStringProbe)(unsigned int);
        A2PFN_glGetStringProbe probe =
            (A2PFN_glGetStringProbe)dlsym(gGlesHandle, "glGetString");
        if (probe != NULL) {
            const unsigned char *ver = probe(0x1F02);   // GL_VERSION
            a2_log_criterion(@"[A2-GL-BRIDGE] 实际 GL_VERSION=%s",
                             (ver != NULL) ? (const char *)ver : "(null)");
        } else {
            a2_log_criterion(@"[A2-GL-BRIDGE] ★GL_VERSION 探测失败★ 取不到 glGetString");
        }
    }

    // ---- ⑥c ★MG 引导★：`eglMakeCurrent` 成功 ⇒ 真实上下文已在场 ⇒ 调一次 `mg_init_gles` ----
    //   老 Air 同款（`gl_bridge.m:1534`：在 gl_make_current 里、makeCurrent 之后）；幂等、不阻断。
    //   ★为什么必须在这里★：`mg_init_gles` 内部做 caps 检测，没有当前上下文时拿到的 caps 是空的
    //   ⇒ 真机 lastlog-108 的表现就是 LWJGL `GL.createCapabilities` 卡死（日志停在 `Backend library:`）。
    a2_gl_bridge_mg_init_gles_if_needed("attach ⑥ eglMakeCurrent 成功");

    // ---- ⑥c1 ★[A2-MG-EGL] 前端 eglSwapInterval★ ----
    //   生命周期切到前端之后，换页周期口径也必须由前端设：MG 的 swap 是把它自己的命令队列
    //   转交给 presentSurface，raw ANGLE 那份 interval 对这条队列无效（老 Air Task 76 同一结论）。
    //   ★只在「已切前端」且前端真的导出该入口时调一次★；interval=1 就是 EGL 的默认值，
    //   语义上是幂等设定 —— 不改任何后端的帧率策略（其它后端既不会走到这里，也没有这个指针）。
    if (gMgLifecycleActive && gEglSwapInterval != NULL) {
        const A2EGLBoolean siOK = gEglSwapInterval(gDpy, 1);
        a2_log_f(@"[A2-MG-EGL] 前端 eglSwapInterval(%p, 1) rc=%d（MG 前端换页口径）",
                 (void *)gEglSwapInterval, (int)siOK);
    }

    // ---- ⑥a ★NG-GL4ES / KW：makeCurrent 之后注册解析器 → 再显式初始化（NO_INIT_CONSTRUCTOR）★ ----
    //   顺序就是老 Air 的契约：`gl4es_family_boot.m:79-83` 先 `set_getprocaddress(resolver)`、
    //   再 `initialize_gl4es()`，而它的调用点 `egl_bridge.m:973` 严格在 `br_make_current` 成功**之后**。
    //   本桥此前在建 context 之前注册（语义等价但顺序不同）⇒ 现按老 Air 收拢到 makeCurrent 之后，
    //   与「库已 dlopen → context 已 current → 注册解析器 → init」这条验证过的链路一致。
    //   `initialize_gl4es()` 是 `-DNO_INIT_CONSTRUCTOR` 后唯一的初始化入口：漏了「不崩但黑屏」（GL 入口全空）。
    if (isKrypton) {
        A2PFN_set_getprocaddress setResolver =
            (A2PFN_set_getprocaddress)dlsym(gRendererHandle, "set_getprocaddress");
        if (setResolver == NULL) {
            a2_log_f(@"[A2-RENDERER] NG-GL4ES 初始化 rc=-1：缺 set_getprocaddress 入口"
                     @"（%s 不是预期的构建）⇒ 阻断", rendererName);
            a2_gl_bridge_teardown();
            return A2GlBridgeErrLoadFailed;
        }
        setResolver(a2_gl_bridge_gles_getprocaddress);

        // ★一处汇总判据行★（真机 grep 这一串即可确认四处对齐都生效）
        a2_log_f(@"[A2-GL-BRIDGE] KW 对齐老Air：NOINTOVLHACK/NORMALIZE 已设；config=%s；"
                 @"surface=NULL；init 顺序=after-makeCurrent",
                 (a2_gl_bridge_kw_context_mode() == 2) ? "ES2_BIT" : "ES3_BIT");

        // ★D 包用★：在初始化之前注入 gl4es 血统的运行时开关，让它用 shader 模拟 GL2.1
        //   而不是把固定管线调用直通给 ANGLE 的 GLES1 实现（真机：ES3 下直通会 SIGBUS）。
        //   ★默认关闭★：老 Air 从不设 LIBGL_ES/LIBGL_GL，档位来自编译期 -DDEFAULT_ES=3。
        if (A2_KW_ENV_HINT_DEFAULT != 0) {
            setenv("LIBGL_ES", "3", 1);
            setenv("LIBGL_GL", "21", 1);
            a2_log_f(@"[A2-GL-BRIDGE] KW env LIBGL_ES=3 LIBGL_GL=21（编译期 A2_KW_ENV_HINT_DEFAULT=1）");
        }
        // ★2026-12-06 lastlog-166★ 老 Air 的 initialize_gl4es 是在**最终游戏表面**
        //   makeCurrent 之后才调；Air2 attach 这里还绑着临时表面 0x1，初始化完才
        //   改绑到游戏表面 0x2。gl4es 的 FPE/纹理状态可能因此落在临时表面上。
        //   ⇒ 这里只校验符号，真正 init 延后到 a2_gl_bridge_make_current 成功之后。
        if (dlsym(gRendererHandle, "initialize_gl4es") == NULL) {
            a2_log_f(@"[A2-RENDERER] NG-GL4ES 初始化 rc=-1：缺 initialize_gl4es 入口 ⇒ 阻断");
            a2_gl_bridge_teardown();
            return A2GlBridgeErrLoadFailed;
        }
        a2_log_f(@"[A2-RENDERER] NG-GL4ES 初始化延后：等首次 makeCurrent 绑到最终游戏表面（backend=%s）",
                 rendererName);

        // ★函数指针取证★（真机 lastlog-83/84/86 同一个崩点：ANGLE 的 gl::GLES1State::loadMatrix）
        //   已知：不是 KW 二进制、不是全局符号、不是 KW 通过解析器索取。
        //   ⇒ 打印同一名字在「KW 本体 / ANGLE / 我们的解析器」三处的地址，判断 MC 实际拿到的是谁。
        {
            void *kwLM  = dlsym(gRendererHandle, "glLoadMatrixf");
            void *angLM = (gGlesHandle != NULL) ? dlsym(gGlesHandle, "glLoadMatrixf") : NULL;
            void *resLM = a2_gl_bridge_gles_getprocaddress("glLoadMatrixf");
            a2_log_f(@"[A2-GL-PTR] glLoadMatrixf: KW=%p ANGLE=%p resolver=%p"
                     @"（本轮期望：resolver = 我们的空实现桩，既不是 0 也不是 ANGLE）",
                     kwLM, angLM, resLM);
            a2_log_f(@"[A2-GL-PTR] 空桩表 %d 条；KW 已拒绝 %d 个宿主 GLES1 入口；桩累计被调用 %d 次",
                     (int)(sizeof(kGLStubs) / sizeof(kGLStubs[0]) - 1), (int)gKryptonGLES1Rejected,
                     (int)gGLStubCalls);
            void *kwI = dlsym(gRendererHandle, "initialize_gl4es");
            void *kwS = dlsym(gRendererHandle, "set_getprocaddress");
            a2_log_f(@"[A2-GL-PTR] KW 本体 initialize_gl4es=%p set_getprocaddress=%p handle=%p",
                     kwI, kwS, gRendererHandle);
            // ★同一手法查 glLoadIdentity★：hs_err 栈显示 MC 的 GL11.glLoadIdentity 落到了 ANGLE。
            //   若 KW 侧为 NULL ⇒ KW 没导出它，LWJGL 才会回落到别的镜像（修法明确）。
            void *kwLI  = dlsym(gRendererHandle, "glLoadIdentity");
            void *angLI = (gGlesHandle != NULL) ? dlsym(gGlesHandle, "glLoadIdentity") : NULL;
            a2_log_f(@"[A2-GL-PTR] glLoadIdentity: KW=%p ANGLE=%p（KW 为 NULL ⇒ LWJGL 必须回落）",
                     kwLI, angLI);
            // ★[A2PROBE]★ 把这两个地址交给 StikDebug 脚本布 Z0（开关 a2jit.probeGL，默认关）。
            //   用途：上面这行只说「各自在哪」，探针回答「到底被调到了谁」——脚本在 pc 命中时
            //   打 `[A2PROBE] HIT pc=… lr=… x0=… x1=…`（不下 lldb、不抢调试器）。
            //   ★无条件调用一次★：开关 / JIT 就绪 / 只布一次全在 a2_jit_probe_arm 里判，
            //   开关关着 ⇒ 立刻返回，本层行为与改动前逐字一致。
            a2_jit_probe_arm((uintptr_t)kwLI, (uintptr_t)angLI);
        }
    }

    // ---- ⑥b [FRAME-PERF] 回报实际 drawable 尺寸（可核对：与「请求的缩放后尺寸」是否一致）----
    // 为什么单独查一次：部分实现在 iOS 上按图层的点尺寸 × 缩放决定 drawable，会**忽略**请求尺寸。
    // ★量不到就不声称量到了★：回报为 0 就说明「实现没回报」，不假装等于请求值。
    // ★两边必须一致★：实现回报的就是 drawable 的真实像素 ⇒ 一旦与请求不同，以它为准
    //   （⑧ 的 gWidthPixels/gHeightPixels 改用实际值），否则 viewport/清屏会盖不住或溢出。
    gSurfaceWidthPixels = 0;
    gSurfaceHeightPixels = 0;
    if (gEglQuerySurface != NULL) {
        A2EGLint qw = 0, qh = 0;
        if (gEglQuerySurface(gDpy, gSurf, A2_EGL_WIDTH, &qw))  gSurfaceWidthPixels  = (int)qw;
        if (gEglQuerySurface(gDpy, gSurf, A2_EGL_HEIGHT, &qh)) gSurfaceHeightPixels = (int)qh;
    }
    a2_log_f(@"%s drawable 尺寸核对：请求=%dx%d 像素（点=%dx%d；scale=%.2f；宿主窗口 level=%.0f）；"
             @"实现回报=%dx%d 像素%s",
             A2GlBridgeJudgementTag,
             drawableW, drawableH,
             host->surface.widthPoints, host->surface.heightPoints,
             (double)host->surface.contentScaleX,
             a2_gl_bridge_window_level(host->surface.nativeWindow),
             gSurfaceWidthPixels, gSurfaceHeightPixels,
             (gEglQuerySurface == NULL) ? "（实现未提供查询入口）" : "");
    if (gSurfaceWidthPixels > 0 && gSurfaceHeightPixels > 0 &&
        (gSurfaceWidthPixels != drawableW || gSurfaceHeightPixels != drawableH)) {
        a2_log_f(@"%s ★尺寸不一致★：请求=%dx%d 实际 drawable=%dx%d ⇒ viewport/清屏改用实际像素"
                 @"（两边必须一致；差 %.2f 倍，宿主图层口径见上面「drawable 口径」那行）",
                 A2GlBridgeJudgementTag, drawableW, drawableH,
                 gSurfaceWidthPixels, gSurfaceHeightPixels,
                 (double)drawableW / (double)gSurfaceWidthPixels);
        drawableW = gSurfaceWidthPixels;
        drawableH = gSurfaceHeightPixels;
    }

    // ---- ⑦ 取 GL 函数指针（glClear 必需；★先门面、后宿主★，见 a2_gl_bridge_gl_symbol）----
    void *pClear      = a2_gl_bridge_gl_symbol("glClear");
    void *pClearColor = a2_gl_bridge_gl_symbol("glClearColor");
    void *pGetError   = a2_gl_bridge_gl_symbol("glGetError");

    if (pClear == NULL) {
        a2_log_f(@"%s ★阻断★：取不到 GL 入口 glClear（eglGetProcAddress 与 dlsym(GLESv2) 都失败）⇒ 上下文不可判据",
                 A2GlBridgeJudgementTag);
        a2_gl_bridge_teardown();
        return A2GlBridgeErrEgl;
    }
    gGLClear      = (A2PFN_glClear)pClear;
    gGLClearColor = (A2PFN_glClearColor)pClearColor;   // 可空（缺则只清默认色）
    gGLGetError   = (A2PFN_glGetError)pGetError;       // 可空（缺则判据行只报 0 未知）

    // ---- ⑦b [FRAME-PERF] 取「按缩放尺寸清屏」所需的可选入口 ----
    // 缺了不影响建面/清屏主路径：viewport/scissor 退化为「清整个 drawable」，
    // scissor 读回缺失时判据行如实点明「实现无读回，报请求值」。
    void *pViewport  = a2_gl_bridge_gl_symbol("glViewport");
    void *pScissor   = a2_gl_bridge_gl_symbol("glScissor");
    void *pEnable    = a2_gl_bridge_gl_symbol("glEnable");
    void *pDisable   = a2_gl_bridge_gl_symbol("glDisable");
    void *pGetInt    = a2_gl_bridge_gl_symbol("glGetIntegerv");
    gGLViewport    = (A2PFN_glViewport)pViewport;
    gGLScissor     = (A2PFN_glScissor)pScissor;
    gGLEnable      = (A2PFN_glEnable)pEnable;
    gGLDisable     = (A2PFN_glDisable)pDisable;
    gGLGetIntegerv = (A2PFN_glGetIntegerv)pGetInt;

    // ★2026-12-05 lastlog-146★ 读数验证：EGL 属性是否真的把客户端数组打开了。
    //   1 = 开（KW 的 buf=0 顶点 / 堆指针索引合法）；0 = 关（仍会 1282）；-1 = 查询失败。
    if (isKrypton && gGLGetIntegerv != NULL) {
        int caState = -1;
        gGLGetIntegerv(A2_GL_CLIENT_ARRAYS_ANGLE, &caState);
        const A2EGLint caErr = (gGLGetError != NULL) ? gGLGetError() : 0;
        a2_log_f(@"[A2-GL-BRIDGE] GL_CLIENT_ARRAYS_ANGLE=%d（1=开 0=关 -1=查询失败）"
                 @" 查询后 err=0x%x", caState, (unsigned)caErr);
    }

    // ★2026-12-05 lastlog-149★ 打开 KHR_debug，让 ANGLE 直接说 1282 拒了什么。
    if (isKrypton) {
        void *pDebugCb = a2_gl_bridge_gl_symbol("glDebugMessageCallbackKHR");
        if (pDebugCb != NULL && gGLEnable != NULL) {
            ((A2PFN_glDebugMessageCallbackKHR)pDebugCb)(a2_gl_debug_message_cb, NULL);
            gGLEnable(0x92E0);   // GL_DEBUG_OUTPUT_KHR（ANGLE 不支持 0x92E2 同步位）
            a2_log_criterion(@"[A2-GL-DEBUG] KHR_debug 已开启（只打印 ERROR 类型，上限 1,000,000 条，不截断）");
        } else {
            a2_log_f(@"[A2-GL-DEBUG] KHR_debug 入口缺失：cb=%p enable=%p",
                     pDebugCb, (void *)gGLEnable);
        }
    }

    // ---- ⑧ 附着并渲染一帧（帧内 glClear 作可用性判据）----
    gAttached = 1;
    gFrameCount = 0;
    gWidthPixels = drawableW;      // ★与请求/图层/实现回报同一份值★（见 ⑥0b / ⑥b）
    gHeightPixels = drawableH;
    gWidthPoints = host->surface.widthPoints;
    gHeightPoints = host->surface.heightPoints;
    gFrameCb = host->frameCallback;
    gFrameUser = host->frameUser;

    // ★2026-11-08 层级自检★（黑屏 + 控件点不动）：一次打全 window/layer 的实际归属。
    //   ★a2_log_criterion 不支持 %@★ ⇒ 统一先用 ObjC 格式化，再以 %s 输出。
    {
        void *layerPtr = a2_gl_bridge_metal_layer_for(renderable);
        CALayer *rl = (layerPtr != NULL) ? (__bridge CALayer *)layerPtr : nil;
        UIWindow *win = UIApplication.sharedApplication.keyWindow;
        if (win == nil) {
            for (UIWindow *w in UIApplication.sharedApplication.windows) { win = w; break; }
        }
        NSString *line1 = [NSString stringWithFormat:@"[A2-LAYER] window=%p key=%d level=%.0f rootVC=%@",
                           win, (int)win.isKeyWindow, win.windowLevel,
                           win.rootViewController ? NSStringFromClass(win.rootViewController.class) : @"(nil)"];
        a2_log_criterion(@"%s", line1.UTF8String);
        if (rl != nil) {
            BOOL inTree = NO;
            CALayer *root = win.layer;
            for (CALayer *p = rl; p != nil && root != nil; p = p.superlayer) {
                if (p == root) { inTree = YES; break; }
            }
            NSString *line2 = [NSString stringWithFormat:
                @"[A2-LAYER] layer=%p class=%@ frame=%@ hidden=%d opacity=%.2f superlayer=%p inWindowTree=%d",
                rl, NSStringFromClass(rl.class), NSStringFromCGRect(rl.frame),
                (int)rl.hidden, rl.opacity, rl.superlayer, (int)inTree];
            a2_log_criterion(@"%s", line2.UTF8String);
            if (root != nil) {
                NSString *line3 = [NSString stringWithFormat:@"[A2-LAYER] window.layer.sublayers=%lu 顶层=%@",
                                   (unsigned long)root.sublayers.count,
                                   root.sublayers.lastObject ? NSStringFromClass(root.sublayers.lastObject.class) : @"(nil)"];
                a2_log_criterion(@"%s", line3.UTF8String);
            }
        } else {
            a2_log_criterion(@"[A2-LAYER] renderable 不是 CALayer（%p）", layerPtr);
        }
    }
    a2_log_f(@"%s 附着完成：后端=%s 已接上宿主表面（drawable=%dx%d 像素；帧回调=%s）",
             A2GlBridgeJudgementTag, rendererName, gWidthPixels, gHeightPixels,
             (gFrameCb != NULL) ? "宿主已提供" : "宿主未提供");
    a2_gl_bridge_frame_work();

    return A2GlBridgeOK;
}

# 老版本 / 渲染路线 现状记录（2026-10-25）

> 用途：跨会话交接。所有结论都来自真机 lastlog 或真跑证据，不是推测。新结论请追加，不要覆盖。

---

## 1. MC 1.7.10 + KW（NG-GL4ES）逐轮结论

| 轮次 | 包 | 配置 | 结果 |
|---|---|---|---|
| 1 | 4b671c3 | ES3 上下文（默认） | SIGBUS `gl::GLES1State::loadMatrix(angle::Mat4 const&)+0x58`（ANGLE） |
| 2 | 22acc4d.es1 | ES1 上下文 | 不崩，但 GL 只报 `OpenGL ES 1.1.0`，无 FBO/无 shader ⇒ MC `Game crashed` |
| 3 | 22acc4d.es2 | ES2 上下文 | 不崩、上下文建成、过 `GL caps init`，之后卡住（无首帧） |
| 4 | 22acc4d.env | ES3 + `LIBGL_ES=3/LIBGL_GL=21` | 无效，仍 SIGBUS 同一处 |
| 5 | 216baa3 | 对齐老 Air：`LIBGL_NOINTOVLHACK=1`/`NORMALIZE=1`、config=ES3_BIT(0x40)、surface=NULL、顺序 surface→context→makeCurrent→setGetProcAddress→initialize_gl4es | **不崩了**，但停在 `LWJGLX: GL caps init` 之后（卡住） |
| 6 | 77a8db0 | 加 GL 入口 trace（glGetString/glGetStringi/glGetIntegerv/glGetError） | trace 正常：KW 初始化成功（`Target OpenGL 3.1 / Krypton Wrapper Release 0.4.5`），桥附着成功；到 `Reloading ResourceManager: Default` 时又崩在同一处 `GLES1State::loadMatrix` |
| 7 | 08dcfe7 | 解析器对 GLES1 入口返回 NULL（让 KW 走自带 FPE） | 真机日志**没有出现任何“拒绝”行** ⇒ KW 从未向宿主讨过这些入口；崩溃照旧 |

**当前判断（第 7 轮后）**：崩的那次 `glLoadMatrix` 调用不是从 KW 走的，而是**全局符号解析**直接命中了 ANGLE：
- `libGLESv2`（ANGLE）以 `RTLD_GLOBAL` 加载（`a2_gl_bridge.m:578`），其 GLES1 导出对全进程可见
- MC/LWJGL 侧 `dlsym(RTLD_DEFAULT, "glLoadMatrixf")` 于是拿到 ANGLE 的实现（未初始化 GLES1 状态）⇒ SIGBUS

**第 8 轮（进行中）**：`4844eca` —— KW 后端时把 ANGLE 的 EGL/GLESv2 改为 `RTLD_LOCAL`，只让 KW 全局可见。判据行：`[A2-GL-BRIDGE] 依赖加载旗标：RTLD_LOCAL（…）`。

### 已确认的旁证
- KW 二进制：`libnggl4es_kw.dylib`，md5 `3b3df2b2200ab26b9b6c1eda23a866ec`（3,915,776 B，arm64，1328 个 gl* 导出）
- 老 Air 的 KW 二进制 md5 不同（`4258a341…`），编译宏一致
- 老 Air 的关键配置差异见 `docs/OLDAIR-LEGACY-GL.md`（P0：config 位、P1：两个 LIBGL_*、P2：surface/顺序）
- 老 Air 从不设 `LIBGL_ES`（靠编译期 `-DDEFAULT_ES=3`）；LTW 在老 Air 里**未启用**

---

## 2. ≤1.12 的另一条路：SWFPE（SimpleFPEWrapper）

详见 `docs/SWFPE-EVAL.md`。要点：
- 它是「GLES3 之上模拟固定管线」的纯 FPE 层，**不自带、不接管 EGL**（只透传+观测）
- iOS 硬坑：`backend/loader.cpp` 在 `__APPLE__` 下 `return nullptr` ⇒ 整库 no-op；需约 60 行 shim 替换（上游零改动）
- 覆盖度：MC 1.7.10 引用 166 处、1.12.2 引用 170 处；固定管线专属入口 100% 实现；仅 2 类别名缺口（降级不崩）
- 工程量：G0（产物+loader shim+能加载）≈10 人时即可判定成立与否；全量 ≈34 人时；体积 strip 后 8–11MB
- 构建硬性：`-DBUILD_TESTING=OFF`（否则 CMake 会去执行 arm64 测试二进制）

---

## 3. 渲染宿主：EAGL（设计稿）

详见 `docs/EAGL-FRAMEWORK-DESIGN.md`。要点：
- EAGL 定位为**通用 GL 宿主**：只给上下文/可绘制面/入口解析，不含渲染器语义
- iOS 系统 GLES **停在 ES 3.0**，deprecated 但**仍可用、未宣布移除**
- 后端可行性：SWFPE ✅；MG ⚠️（ES3.0 可跑，但 compute/SSBO 缺失，1.18+ 特性会降级）；KW ⚠️（要让它只当语义层）；metallum ❌
- P0 顺序：P0-1 验 EAGLContext(api=3) 可用 → P0-2 假 EGL 十函数 → P0-3 接 SWFPE → P1 进主菜单

---

## 4. MC 1.20.1 原生 Metal（P0 spike 已完成）

报告：`D:\CTF\_510src\m1201-spike\P0-REPORT.md`。结论：**机制成立，真机一帧未取得（设备未连接 + JIT 需人工）**。

- 注入面极小：只替换 `com.mojang.blaze3d.systems.RenderSystem` 两个静态方法
  - `clear(int mask, boolean)`：`0x4100` 接管为 Metal 清屏+三角形+present；`0x4000`（离屏 FBO）放行
  - `flipFrame(long)`：直接 return（GL 不再上屏）
- 已证：ASM 注入在真实 client.jar 生效（`clear(0x4100)` 被接管、`clear(0x4000)` 仍抛原异常、`flipFrame` 被拦）；Metal 侧同一段 MSL 在 macOS 无头探针出图（清屏像素 + 三角形 37,626 px）
- 产物：`Air2-m1201-649d5ed.ipa`（198MB，md5 `e358e3798f6e235b104222f30e8ba39c`）
- 顺手修了真 bug：`A2LaunchSession.m:676-698` 现在会读 `version.isolation.jvmArgs`（此前 UI 可写、启动链从不读）
- P1 估算（单人）：标题页+GUI **3–5 周**；能玩 **12–16 周**（最大不确定项 GLSL→SPIR-V→MSL，2–3 周）
- 已固化为技能 `minecraft-jar-render-hook-agent`

---

## 5. 待办顺序（建议）

1. 验证 `4844eca`（RTLD_LOCAL）：1.7.10 是否不再崩、能否过 `GL caps init`
2. 若仍崩：抓 `hs_err` 里的调用栈上层（谁在调用 `glLoadMatrix`），或临时把 KW 的 `glLoadMatrixf` 做成"有调用就打印并 abort" 的探针
3. 若 1.7.10 通了：把 KW 定为 ≤1.12 默认，继续 1.12.2 / 1.13.2
4. 并行：SWFPE G0（10 人时）作为备选/替代；EAGL P0-1 探针
5. 1.20.1 原生 Metal 属长期项，等真机与 JIT 条件具备再排

---

## 6. 2026-12-05 1.12.2 + 自研 GL2（lastlog-68/69）

- **lastlog-68**：SIGBUS 在 A2 自己的 swap 诊断 `glReadPixels`（ANGLE `FramebufferMtl::getImplementationColorReadFormat`）。
  修复：三段像素采样全部只在 `A2_PX_PROBE=1` 时执行；默认一次 `glReadPixels` 都不读。
- **lastlog-69**：无 JVM fatal / 无信号崩溃；游戏在 12:18:02 到首帧后的第二次 swap，随后
  `[A2-GLFW] 焦点变化 focused=0` 进后台（日志正常结束，不是 SIGBUS）。
  但同一段日志暴露真正问题：`[A2-GL2] 绘制入口 调用=600 顶点不足=0 后端未就绪=599`
  ⇒ GL2 语义层一次都没画出去。
- **根因**：`a2gl2_sym` 用 `dlsym(RTLD_DEFAULT)`；KW 后端下 ANGLE 自 RTLD_LOCAL 起不再进 flat
  namespace ⇒ 命中系统 OpenGLES（无当前上下文）⇒ `glCreateShader` 返回 0 ⇒ 着色器/程序建不起来，
  且首版 `a2gl2_ready` 一次失败就永久置 broken（静默）。
- **修复**：`a2_gl_bridge_gles_symbol()`（ANGLE eglGetProcAddress → GLESv2 句柄 → 后端本体）
  作为唯一解析口；`a2gl2_sym` 改走它；`a2gl2_ready` 允许重试 8 次并单独打
  `★着色器对象创建失败★` 判据。
- **同时补齐 GLES 纹理/状态**：lastlog-69 里 JNI 纹理接缝只走 metallum（`gM.device=nil` ⇒
  `纹理创建失败 854x480`），而绘制走 GLES，两条链不互通。现在 `A2_GL2_BACKEND!=metallum` 时
  `glGenTextures/glBindTexture/nglTexImage2D/nglTexSubImage2D/nglDeleteTextures` 直通 ANGLE；
  `GL_BGRA + GL_UNSIGNED_INT_8_8_8_8_REV` 在 CPU 侧改写为 RGBA8。
- **同时补齐 ES2 状态直通**：`glClear/glClearColor/glClearDepth/glViewport/glScissor/glBlendFunc/
  glDepthFunc/glDepthMask/glDepthRange/glCullFace/glFrontFace/glColorMask/glPolygonOffset/
  glPixelStorei/glLineWidth/glStencil*/glFinish/glFlush` 直通 ANGLE（metallum 模式保持原 no-op）。
- 产物：`Air2-gles2pass-corretto8-java8-java25.ipa`（149.46MB，md5 `d5f9668e73e4cbdb5503ba36161ab64e`）。

### 6.1 lastlog-70 验证（同日晚）

- 新判据全部出现：
  - `[A2-GL2] GLES3 入口解析=真上下文（eglGetProcAddress/GLESv2 句柄…）`
  - `[A2-GL2] GLES3 资源就绪：program=3 vao=1 vbo=1`
  - `[A2-GL2] ES2 直通入口=26/26`
  - `[A2-GL2] 绘制 #1/#2/#3：mode=0x7 顶点=4 纹理=开`
- 没有 `后端未就绪=599`，没有 SIGBUS / hs_err / 信号崩溃。
- 但这次只跑到 3 次绘制（启动画面），12:32:35 就 `focused=0` 进后台；同一时刻
  `Created: 1024x512 textures-atlas` 还没出现（lastlog-69 是启动后 ~20s 才出现）。
  ⇒ 仍是 1.12 资源加载慢，不是新的崩溃；用户/测试者需要等 30~40s 过完加载。
- 追加修复：1.12 及以下 JVM 增加 `-Duser.dir=<gameDir>`（修 `logs/latest.log` 相对路径；
  期望缩短 `File.getCanonicalPath → canonicalize0` 的启动期开销）。判据行 `[A2-LEGACY] JVM user.dir=…`。
- 产物：`Air2-gles2pass-userdir-corretto8-java8-java25.ipa`（149.46MB，md5 `d816ca01a234318a3fd0170362443b58`）。

### 6.2 lastlog-71：白屏 + 左下角小块 ⇒ viewport 只用了窗口点尺寸

- `user.dir` 已生效：`[A2-LEGACY] JVM user.dir=…/versions/1.12.2`；canonicalize 仍在，但图集
  12:41:52 创建，12:41:59 已 600 次绘制（`后端未就绪=0`），说明 GL2 绘制链路完全打通。
- 画面症状：整屏白（游戏 splash 的 clear 色），左下角一小块非白；之后白屏消失→黑屏。
- 根因：1.12 的 `glViewport/glScissor` 传的是**窗口点尺寸**（874x402），而 drawable 是
  **2622x1206**（scale=3）。不缩放 ⇒ 整个场景只画在屏幕左下角 874x402 区域，其余是 clear 色。
- 修复：`a2_gl_bridge_get_drawable_size()` + `glViewport` 直通里的整数倍 Retina 缩放
  （只对 `(0,0,w,h)` 且宽高比一致、drawable 恰为整数倍时生效）；`glScissor` 用同一 scale。
  判据行 `[A2-GL2] glViewport 请求=(…) drawable=… ⇒ 采纳=(…)`。
- 产物：`Air2-vpscale-corretto8-java8-java25.ipa`（149.46MB，md5 `6f0836a7b98c13ed2d2a991eff502140`）。

### 6.3 lastlog-72：splash 白屏正常，splash 后主循环卡在 Snooper 内存统计

- viewport 修复后：白色 splash 铺满全屏（截图里的黑块是 A2 控件面板，不是游戏视口），
  600 次绘制 `后端未就绪=0`，第二次 swap 正常。
- 之后主循环不再 swap；`A2-StallWatchdog` 连续 9 次都停在：
  `Runtime.totalMemory/freeMemory ← ul.b(SourceFile:106/108) ← bib.az(SourceFile:1087)`。
  `ul` = 1.12.2 的 `Snooper`，`b()` = `addMemoryStats`。不刷屏、不崩溃，但主菜单黑屏。
- 处理：`patchios_agent.jar` 新增 1.12.2 专用规则 N —— 把 `ul.b*` 置空（Snooper 只是遥测）。
  判据行 `[A2IOS-AGENT] 1.12.2 Snooper.b* 已置空（避开 Runtime.*Memory 卡死）`。
- 产物：`Air2-snooperfix-corretto8-java8-java25.ipa`（149.45MB，md5 `64fb4ddf672ee33ebc1f90194b429600`）。

### 6.4 2026-12-05 选型：1.12.2 先走 gl4es_114（不继续 KW+shim）

- 外部证据：Zalith 渲染器页「Minecraft 1.21.4 and older → Try first GL4ES」；NG-GL4ES README 说明
  Krypton Wrapper 本身就是 gl4es / gl4es-114-extra 的 fork；Pojav release 也把 NG-GL4ES 作为
  GL4ES backend 接入。老 Air `auto → libgl4es_114.dylib`，KW 是可选支路且工作树后来整支删除。
- lastlog-73 的 GL4ES A/B：gl4es 初始化成功（v1.1.5 / GLES 2.0 / Target OpenGL 2.1），
  但 `glLoadIdentity` 仍崩在 ANGLE `gl::GLES1State::loadMatrix`。原因不是 gl4es，而是 bridge
  把 ANGLE libGLESv2 以 RTLD_GLOBAL 加载，gl4es 以 RTLD_LOCAL 加载 ⇒ gl* 被 ANGLE 抢走。
- 修复（本包）：gl4es_114 专用符号所有权：
  - ANGLE libEGL：RTLD_GLOBAL（gl4es 要 eglGetProcAddress）
  - ANGLE libGLESv2：RTLD_LOCAL（不让 GLES1 进 flat namespace）
  - libgl4es_114.dylib：RTLD_GLOBAL（LWJGL 的 gl* 命中 gl4es）
  - 其它后端（KW/MG）旗标保持原样。
- 同时把 Snooper 补丁的 gate 从 `A2_GL2_ON` 拆开：只认 `a2.mc.version=1.12.2`，GL2 关也生效。
- 产物：`Air2-gl4es-rtld-corretto8-java8-java25.ipa`（149.45MB，md5 `8d9280effcd8feec58fdb70a6d1bd5b9`）。

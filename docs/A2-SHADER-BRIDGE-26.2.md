# A2-SHADER-BRIDGE · MC 26.2 的矩阵来源改成「反射 getter」

> 一句话：26.2 上钩子挂不上的**真因不是方法改名**，而是内置 ASM 读不了 Java 25 的 class 文件
> （major 69 > ASM 9.7 上限 67，`ClassReader` 在类文件头就抛 `IllegalArgumentException`）。
> 改名是第二层原因。本次两件都修了：① agent jar 换 ASM 9.11.1；② 矩阵来源改成按**返回类型**
> 反射找 getter，不再依赖写死的方法名。

## 1. 实测证据（真 client.jar，不是推测）

| 项 | 值 | 怎么得到的 |
|---|---|---|
| MC 26.2 的 class 文件版本 | **major 69（Java 25）** | `26.2.json` 的 `javaVersion.majorVersion=25`；`client.jar` 里 `RenderSystem.class` 头 `00 45` |
| 旧 agent 的 ASM 上限 | **major 67（Java 23）** | 用旧 jar 里的 ASM 逐版本试读：68/69/70 抛 `IllegalArgumentException: Unsupported class file major version NN` |
| 报错对得上 | `钩子注入失败…：java.lang.IllegalArgumentException` | 与真机日志一致（旧代码把 `t` 直接拼进日志，所以只看到类名） |

26.2 `com/mojang/blaze3d/systems/RenderSystem` 的**全部静态成员**里，与矩阵有关的只有：

```
getModelViewMatrixCopy()Lorg/joml/Matrix4f;     ← view（唯一的 0 参 Matrix4f getter）
getModelViewStack()Lorg/joml/Matrix4fStack;     ← view 栈
private static final Matrix4fStack modelViewStack;
```

旧表要的名字一个都没有：没有 `getModelViewMatrix()`、没有 `flipFrame(J)V`、
没有 `setupLevelDiffuseLighting(Vector3f,Vector3f)`；`setProjectionMatrix` 的形参也从
`Matrix4f` 变成了 `(GpuBufferSlice, ProjectionType)`（收到的是**已上传的 GPU 缓冲**，不是矩阵）。

投影矩阵与相机坐标搬到了渲染状态对象上：

```
net/minecraft/client/renderer/state/level/CameraRenderState
  public Matrix4f projectionMatrix;   ← proj
  public Vec3     pos;                ← 相机世界坐标（public double x,y,z）
```

## 2. 改了什么

### `JavaApp/src/a2ios_agent/a2/A2ShaderBridge.java`

新增（全部有真实调用者，见 §5）：

| 符号 | 作用 |
|---|---|
| `bindRenderSystem(Class)` | 字节码把宿主 `Class` 交进来（`LDC 宿主.class`），避免跨类加载器再定义一份 RenderSystem |
| `publishFromRenderSystem()` | 任务要求的无参入口：反射读 view/proj/相机 → 走既有 256B mmap+seqlock 发布 |
| `onCameraState(Object)` | `Camera.extractRenderState(<CameraRenderState>,F)V` 返回处注入，**按字段类型**取 proj / 相机位置 |
| `scanRenderSystemGetters()` | premain 启动期探测（只打日志；premain 时看不到类就明说「等首次帧钩子」） |
| `a2ResolveGetters` / `a2MatrixGetters` / `a2LogMatrixSources` / `a2RoleOf` / `a2RoleName` | 发现与日志：0 参 + public static + 返回 `Matrix4f/Matrix4fc`，名字只用来分 view/proj |
| `a2InvokeGetter` / `a2MakeAccessible` | 缓存 `Method` 并调用（用反射不用 MethodHandle：一帧 1–2 次，且 iOS JVM 上 indy 路径历史上出过事） |
| `M4fFieldShape` / `a2M4fShapeOf` / `a2BuildM4fShape` / `a2NumberField` / `a2ReadM4f` / `a2ReadVec3` / `a2Number` | 渲染状态对象按字段类型取值 |
| `a2CameraFresh` / `a2LoaderName` / `a2GetterText` / `MIN_PUBLISH_GAP_NANOS` / `CAMERA_STALE_FRAMES` / `JOML_M4F_NAMES` | 节流、陈旧判定、日志、JOML 列主序读字段名 |

关键行为：
* **view** ← `RenderSystem` 上唯一的 0 参 `Matrix4f` getter（26.2 = `getModelViewMatrixCopy`）。
* **proj / 相机** ← `CameraRenderState` 的 `projectionMatrix` / `pos`（26.2 的 RenderSystem 已不提供 CPU 侧 proj）。
* 相机有显式来源时清 `flags.bit4`（不再标「由 view 反解」）；超过 120 帧没更新就回退到反解并打日志。
* `Matrix4f` 的 16 个 float **优先按 JOML 的 `m00..m33` 字段名读**（列主序；反射字段顺序没有规范保证）。
* 一个 getter 都找不到时**不猜**：降级回旧逐帧钩子，并打明降级原因。

### `JavaApp/src/a2ios_agent/a2/A2IosCompatAgent.java`

* `patchFrameExport` 重写：钩子按**位掩码**存（一个方法可同时吃老表 + 新路径）。
  * 新路径：按 `FRAME_HOOK_NAMES` 优先级（`clear` → `flipFrame` → `pollEvents` → `executePendingTasks` →
    `setupDefaultState`）挑一个 **public static void** 方法，注入
    `LDC 宿主.class → bindRenderSystem(Class) → publishFromRenderSystem()`。
    26.2 命中 `pollEvents()V`；1.16.5 命中 `clear(IZ)V`（`flipFrame` 继续吃老表钩子）。
  * 一个名字都不认识时：兜底挂最多 4 个「最便宜」的 public static void（形参少 → 描述符短），
    日志明说「无法保证在每帧路径上」，靠桥侧 2 ms 节流限开销。
* `a2HookKindFor` 收紧：`setProjectionMatrix` / `setupCamera` 之类的第一形参必须是**矩阵容器**
  （名字以 `Matrix4f` 结尾，或默认包 = 1.16.x 混淆后的 `com.mojang.math.Matrix4f`）。
  26.2 的 `(GpuBufferSlice, ProjectionType)` 因此被拒 —— 免得把 GPU 缓冲当矩阵读出垃圾。
* 规则 M `patchCameraRenderState`：按**参数类型**（`(L…CameraRenderState;F)V`）认方法，在每条 `RETURN`
  前插 `ALOAD 1 → onCameraState(Object)`。类/方法不存在时安静跳过。
* class 文件版本闸门：`transformImpl` 开头先读 major，超过 `A2_ASM_MAX_MAJOR=70` 就只报一次
  「major NN 超出内置 ASM 上限」，不再伪装成「某条规则失败」。
* `premain` 里调 `A2ShaderBridge.scanRenderSystemGetters()`（启动期探测）。
* 旧钩子一个都没删（`onProjectionMatrix` / `onViewModelMatrix` / `onModelViewMatrixReturned` /
  `onLevelDiffuseLighting` / `onFrameFlip` 及其注入点全部保留）。

### `Libraries/Agent/patchios_agent.jar`（重打）

ASM 9.7.x → **9.11.1**（支持 class major 70），a2 类同步更新。
旧包留在 `patchios_agent.jar.bak-asm97`。同步到 Mac：`~/air2_jit/Libraries/Agent/patchios_agent.jar`。
sha256 `a60eb849d7c645ee5630444fd584381aa0acee090e77b348a9dcac3ef54e6e5a`。

## 3. 注入的确切字节码（真 26.2 class 过一遍改写器后 `javap -c`）

`com/mojang/blaze3d/systems/RenderSystem.pollEvents()`：

```
 0: ldc           #8    // class com/mojang/blaze3d/systems/RenderSystem
 2: invokestatic  #504  // Method a2/A2ShaderBridge.bindRenderSystem:(Ljava/lang/Class;)V
 5: invokestatic  #507  // Method a2/A2ShaderBridge.publishFromRenderSystem:()V
 8: getstatic     #40   // Field pollEventsWaitStart:…AtomicLong      ← 原方法体原样保留
 …
34: return
```

`net/minecraft/client/Camera.extractRenderState(L…CameraRenderState;F)V` 末尾：

```
400: aload_1
401: invokestatic  #992  // Method a2/A2ShaderBridge.onCameraState:(Ljava/lang/Object;)V
404: return
```

`a2/A2ShaderBridge.class` 新增的公开入口：

```
public static void bindRenderSystem(java.lang.Class<?>);
public static void publishFromRenderSystem();
public static void onCameraState(java.lang.Object);
public static void scanRenderSystemGetters();
```

## 4. 验证（都在这台 Mac `192.168.3.172` 上跑过）

| 项 | 命令 | 结果 |
|---|---|---|
| 仓库构建 | `cd ~/air2_jit/JavaApp && make BOOTJDK=/Users/zhou/jdk8/Contents/Home`（先 `make clean`） | **RC=0**，出 `build/air2-launch.jar` + `build/air2-lwjgl-patch.jar` |
| agent 编译 | `javac -source 8 -target 8 -cp asm-9.11.1.jar:asm-tree-9.11.1.jar -d … src/a2ios_agent/a2/*.java` | 0 警告 0 错误 |
| agent 冒烟 | `java -javaagent:patchios_agent.jar -version` | premain 打印「premain 阶段看不到 RenderSystem ⇒ 首次帧钩子再扫」后正常退出 |
| 真 26.2 类改写 | 用出厂 jar 跑 `patchFrameExport(RenderSystem.class)` / `patchCameraRenderState(Camera.class)` | 12474→12593 B / 22140→22217 B，**复解析 OK**，钩子日志见 §3 |
| 1.16.5 回归 | 同上，喂 `client-1.16.5.jar` 的 `RenderSystem` | `flipFrame(J)V=frame、setupLevelDiffuseLighting=sun、clear(IZ)V=frame(反射 getter)` 全在，复解析 OK |
| 桥的端到端 | 桩 `RenderSystem`（含 `getModelViewMatrixCopy`）+ 桩 `CameraRenderState` + `Vec3`，跑真 `A2ShaderBridge` | magic/version/flags=`0xb`、view 列主序、proj 指纹 100..115、camera=(10,64,-20)、checksum 命中、第二帧 view 变/proj 保持 |

## 5. 石山自检（每个新符号 → 谁调用 → 哪一行）

`A2ShaderBridge.java`（↔ = 字节码注入的调用者）

| 符号 | 定义 | 调用者 |
|---|---|---|
| `bindRenderSystem(Class)` | :283 | ↔ `FrameHookInjector.visitCode`（A2IosCompatAgent:934-938，`LDC host.class` 后 INVOKESTATIC） |
| `publishFromRenderSystem()` | :302 | ↔ `FrameHookInjector.visitCode`（:940）；`premain` 不调它（只绑定时才扫） |
| `onCameraState(Object)` | :349 | ↔ `FrameHookInjector.visitInsn`（:968-972，`HOOK_CAMERA_STATE` + `RETURN`） |
| `scanRenderSystemGetters()` | :394 | `A2IosCompatAgent.premain`:170 |
| `a2ResolveGetters` | :427 | `bindRenderSystem`:293；`publishFromRenderSystem`:313 |
| `a2LogMatrixSources` | :468 | `scanRenderSystemGetters`:408；`a2ResolveGetters`:444 |
| `a2MatrixGetters` | :512 | `a2ResolveGetters`:432；`a2LogMatrixSources`:469 |
| `a2RoleOf` / `a2RoleName` | :538 / :550 | `a2ResolveGetters`:437 / `a2LogMatrixSources`:476 |
| `a2InvokeGetter` | :561 | `publishFromRenderSystem`:317、:320 |
| `a2MakeAccessible` | :590 | `a2ResolveGetters`:445、:449 |
| `a2CameraFresh` | :601 | `publishFromRenderSystem`:324 |
| `a2LoaderName` / `a2GetterText` | :617 / :621 | `bindRenderSystem`:292 / `publishFromRenderSystem`:333 |
| `M4fFieldShape` | :935 | 由 `a2M4fShapeOf` 构造 |
| `a2M4fShapeOf` | :1009 | `onCameraState`:353 |
| `a2BuildM4fShape` | :1031 | `a2M4fShapeOf`:1018 |
| `a2NumberField` | :1088 | `a2BuildM4fShape`:1051-1053、:1073-1075 |
| `a2ReadM4f` | :1107 | `onCameraState`:363（proj）、:368（view 兜底） |
| `a2ReadVec3` / `a2Number` | :1121 / :1137 | `onCameraState`:373 / `a2ReadVec3`:1128-1130 |
| `JOML_M4F_NAMES` | :149 | `a2BuildShape`:953 |
| `MIN_PUBLISH_GAP_NANOS` | :143 | `publishFromRenderSystem`:308 |
| `CAMERA_STALE_FRAMES` | :146 | `a2CameraFresh`:605；`a2Publish`:753 |
| `a2Camera/a2CameraValid/a2CameraFrame` | :167-169 | 写：`onCameraState`:375-379、`a2CameraFresh`:611；读：`a2CameraFresh`:602/605、`a2Publish`:753 |

`A2IosCompatAgent.java`

| 符号 | 定义 | 调用者 |
|---|---|---|
| `HOOK_RS_FRAME` | :82 | `patchFrameExport`:661/670（置位）、`FrameHookInjector`:934、`a2MaskNames`:824、`a2HookKindName`:815 |
| `HOOK_CAMERA_STATE` | :84 | `patchCameraRenderState`:1022（置位）、`FrameHookInjector`:968、`a2MaskNames`:825、`a2HookKindName`:816 |
| `FRAME_HOOK_NAMES` | :91 | `a2FrameRank`:729、`patchFrameExport`:649 |
| `FRAME_FALLBACK_MAX` | :100 | `a2PickFallbackFrames`:856-857 |
| `A2_ASM_MAX_MAJOR` | :109 | `transformImpl`:212、:216 |
| `CAMERA_CLASS` | :112 | `transformImpl`:289、`patchCameraRenderState`:1022 |
| `CAMERA_STATE_ARG` | :114 | `a2IsCameraStateSink`:1042 |
| `a2MajorWarned` | :147 | `transformImpl`:213-214 |
| `a2FrameRank` | :722 | `patchFrameExport`:630 |
| `a2FrameFallbackEligible` | :738 | `patchFrameExport`:636 |
| `a2PickFallbackFrames` | :843 | `patchFrameExport`:652 |
| `a2ParamCount` | :861 | `a2PickFallbackFrames`:848-849（比较器） |
| `a2FirstArgLooksLikeMatrix4f` | :791 | `a2HookKindFor`:766、:770 |
| `a2MaskNames` | :822 | `patchFrameExport`:701（日志） |
| `patchCameraRenderState` | :992 | `transformImpl`:290 |
| `a2IsCameraStateSink` | :1036 | `patchCameraRenderState`:1000、:1019 |
| `a2ClassMajor` | :1046 | `transformImpl`:211 |

没有任何一个是「定义了没人调」或「调到不存在的东西」；`onProjectionMatrix` 等 5 个旧入口保持原样被注入。

## 6. 重新打 agent jar（可复现）

```bash
cd ~/air2_jit/JavaApp
J=~/jdk8/Contents/Home
$J/bin/javac -source 8 -target 8 -encoding UTF-8 -Xlint:-options \
    -cp ~/asm-9.11.1.jar:~/asm-tree-9.11.1.jar -d /tmp/agentpkg/classes src/a2ios_agent/a2/*.java
# ASM 打进去（去掉 module-info.class，保持与旧包同样的「扁平 class」形态）
cd /tmp/agentpkg/asm && unzip -oq ~/asm-9.11.1.jar && unzip -oq ~/asm-tree-9.11.1.jar && rm -rf META-INF module-info.class
cd .. && $J/bin/jar cfm patchios_agent.jar meta/MANIFEST.MF -C classes . -C asm .
```

MANIFEST 必须是：`Premain-Class: a2.A2IosCompatAgent`、`Can-Redefine-Classes: false`、
`Can-Retransform-Classes: false`（启动器只加 `-javaagent:`，不做 retransform）。

## 7. 已知边界（下一步真机要看的三行日志）

1. `[A2-SHADER-BRIDGE] 候选矩阵 getter: getModelViewMatrixCopy() → org.joml.Matrix4f（判定=view）`
   —— 有这行说明反射路径通了。
2. `[A2-SHADER-BRIDGE] 矩阵来源就绪：view=getModelViewMatrixCopy()，proj=RenderSystem 层没有（…）`
   —— ★这一行**只描述 RenderSystem**★。26.2 的 RenderSystem 本来就没有 CPU 侧 proj，
   所以这行永远这么写，**不能用它判断 proj 有没有到位**（2026-11-14 误判过一次，见 §8.1）。
   要看 §8.5 的 `proj 来源就位` / `proj 已发布进共享区` / `proj 仍不可用` 三行。
3. `[A2-SHADER-BRIDGE] 相机渲染状态钩子已注入：extractRenderState(…)`
   —— 有这行说明规则 M 挂上了；**proj 是否真进来**看 §8.5 那三行与 `flags.bit1`。
   若没有这行：`Camera.extractRenderState` 的签名又变了，按日志里的实际描述符改
   `CAMERA_STATE_ARG` 一处即可（不涉及任何矩阵逻辑）。

---

# 8. 2026-11-14 · proj / 相机位置真正接入（规则 M 的取证 + 规则 M2）

> 上一轮真机（`lastlog-10`，MC 26.2 / Java 25）确认：帧钩子挂在 `pollEvents()V`、view 拿到了，
> 但日志里只有「proj=无」。本节先用真 jar 把「proj 到底在哪、有没有填」查清，再补一条
> **消费者侧**的钩子与三档日志，让 proj / 相机位置在真机日志里可证。

## 8.1 先纠正一个误判

`lastlog-10` 里这三行其实同时存在：

```
[A2IOS-AGENT] [A2-SHADER-BRIDGE] 相机渲染状态钩子已注入：extractRenderState(Lnet/minecraft/client/renderer/state/level/CameraRenderState;F)V   ← 规则 M 挂上了
[A2-SHADER-BRIDGE] 矩阵来源就绪：view=getModelViewMatrixCopy()，proj=无（该版本 RenderSystem 不提供 CPU 侧投影矩阵…）
[A2-SHADER-BRIDGE] 帧钩子已走 publishFromRenderSystem：每帧反射读 view=getModelViewMatrixCopy() proj=无
```

后两行的「proj=无」说的是 **RenderSystem 上找不到 proj getter**（26.2 确实没有），
**不是**「proj 没拿到」。旧文案把这两件事混在一行里，导致被读成「proj 缺失」。
本次把这两行改成明确写「proj=RenderSystem 层没有（CPU 侧 proj 在 CameraRenderState 上）」
并加了一行自证说明，避免再误判。

## 8.2 javap 取证（真 `client-26.2.jar`，不是推测）

`~/agent_build/client-26.2.jar`（39 MB / 31709 项，class major 69）+ jdk25 的 javap。

**① `net/minecraft/client/Camera` 里唯一以 CameraRenderState 为形参的方法**（也是规则 M 的锚点）：

```
public void extractRenderState(net.minecraft.client.renderer.state.level.CameraRenderState, float);
```

**② `CameraRenderState` 的字段**（public，非 record、无 getter）：

```
public net.minecraft.core.BlockPos blockPos;
public net.minecraft.world.phys.Vec3 pos;                   ← 相机世界坐标（public final double x,y,z）
public float xRot; public float yRot;
public boolean initialized; public boolean isPanoramicMode; public boolean isFrustumCaptured; public boolean smartCull;
public org.joml.Quaternionf orientation;
public net.minecraft.client.renderer.culling.Frustum cullFrustum;
public net.minecraft.world.level.material.FogType fogType;
public net.minecraft.client.renderer.fog.FogData fogData;
public float hudFov; public float depthFar;
public org.joml.Matrix4f projectionMatrix;                  ← proj
public org.joml.Matrix4f viewRotationMatrix;                ← 只有旋转的 view
public net.minecraft.client.renderer.state.level.CameraEntityRenderState entityRenderState;
```

**③ `extractRenderState` 在 RETURN 之前就把 proj / viewRotation 就地填好了**（`javap -c` 原文）：

```
     133: aload_1
     134: aload_0
     135: getfield      #176   // Field depthFar:F
     138: putfield      #329   // Field CameraRenderState.depthFar:F
     141: aload_0
     142: getfield      #63    // Field projection:Lnet/minecraft/client/renderer/Projection;
     145: aload_1
     146: getfield      #330   // Field CameraRenderState.projectionMatrix:Lorg/joml/Matrix4f;
     149: invokevirtual #333   // Method Projection.getMatrix:(Lorg/joml/Matrix4f;)Lorg/joml/Matrix4f;
     152: pop
     153: aload_0
     154: aload_1
     155: getfield      #336   // Field CameraRenderState.viewRotationMatrix:Lorg/joml/Matrix4f;
     158: invokevirtual #208   // Method getViewRotationMatrix:(Lorg/joml/Matrix4f;)Lorg/joml/Matrix4f;
     161: pop
     ...
     400: return
```

⇒ 规则 M 挂在**每条 RETURN 前**，拿到的对象里 proj 一定是这一帧刚填好的（这一点过去只是推断，
现在有字节码）。

**④ ASM 全 jar 扫描：谁读 / 写这两个字段**（`FieldScan`，扫 `GETFIELD/PUTFIELD CameraRenderState.*`）：

| 字段 | 写入方 | 读取方 |
|---|---|---|
| `projectionMatrix` | `CameraRenderState.<init>`（`new Matrix4f()`）、`Camera.extractRenderState`（`Projection.getMatrix` 就地填） | `GameRenderer.renderLevel`（**唯一**消费者） |
| `pos` | `Camera.extractRenderState` | GameRenderer / LevelRenderer / SectionOcclusionGraph / GizmoFeatureRenderer … |

`GameRenderer.renderLevel` 的读取点（`javap -c` 原文，注意它**每帧复制一份**投影矩阵）：

```
      75: new           #646   // class org/joml/Matrix4f
      78: dup
      79: aload         8      // 局部变量 = CameraRenderState
      81: getfield      #1055  // Field CameraRenderState.projectionMatrix:Lorg/joml/Matrix4f;
      84: invokespecial #1058  // Method org/joml/Matrix4f."<init>":(Lorg/joml/Matrix4fc;)V
```

⇒ 规则 M 的签名**本来就是对的**（这就是任务里要求的「按实际签名核对」结论）：
`CAMERA_CLASS = net/minecraft/client/Camera`、描述符
`(Lnet/minecraft/client/renderer/state/level/CameraRenderState;F)V` 一字不差。

## 8.3 那么改动的是什么

规则 M 解决「生产者」。本次补的是**消费者侧**的第二个锚点 + 让 proj 可证：

| 改动 | 位置 | 为什么 |
|---|---|---|
| **规则 M2**：`GETFIELD CameraRenderState.projectionMatrix` 之前插 `DUP + onCameraStateUse(Object)` | `A2IosCompatAgent.patchCameraStateUseSite`，宿主 `GameRenderer` | GETFIELD 前栈顶就是状态对象，`DUP` 后原栈不变 ⇒ 零语义副作用；而这个点**不依赖 extractRenderState 的方法签名**（26.x 换填法也命中），且正好是「马上就要上传给 GPU」的那一刻 |
| `onCameraStateUse(Object)` 新入口 | `A2ShaderBridge` | 与 `onCameraState` 共用同一套字段解析（`a2TakeCameraState`），只是日志里能分辨是**哪条钩子**在供货 |
| 「proj 来源就位」一行 | `a2TakeCameraState` | 第一次读到 proj 立刻打**指纹**：`[m00 m11 m22 m23 m32 m33]` |
| 「proj 已发布进共享区」一行 | `a2ReportInputs` | 第一次带 proj 发布时打指纹 + 相机坐标 + 来源 |
| 「光影输入快照」每 600 帧一行 | `a2ReportInputs` | `flags / view / proj / camera / sun / frame` 一行给全，真机看这一行就知道四通道缺什么 |
| 「proj 仍不可用 ⇒ 降级报告」 | `a2ReportInputs` + `a2ProjScanReport` | 跑满 120 帧还没 proj 才打：① RenderSystem getter 数 ② 相机钩子有没有被执行 ③ 状态对象字段解析结论 ④ 结论句。**不许静默** |
| `M4fFieldShape.toString()` | `A2ShaderBridge` | 日志里直接写出「proj=projectionMatrix view=viewRotationMatrix pos=pos」 |
| `a2ProjFromState` / `a2ProjFrame` | `A2ShaderBridge` | 区分「从没取到」与「第 0 帧取到」；降级报告据此给结论 |

字段布局**没有改**：仍是 256 B、view/proj 各 16 float（+16 / +80）、相机 3 float（+144）。

## 8.4 注入的确切字节码（真 26.2 类过一遍改写器后 `javap -c`）

规则 M（`Camera.extractRenderState` 末尾）：

```
     394: getfield      #205   // Field hudFov:F
     397: putfield      #419   // Field CameraRenderState.hudFov:F
     400: aload_1
     401: invokestatic  #992   // Method a2/A2ShaderBridge.onCameraState:(Ljava/lang/Object;)V
     404: return
```

规则 M2（`GameRenderer.renderLevel`）：

```
      75: new           #646   // class org/joml/Matrix4f
      78: dup
      79: aload         8      // CameraRenderState
      81: dup                  // ← 新增
      82: invokestatic  #1773  // ← 新增 Method a2/A2ShaderBridge.onCameraStateUse:(Ljava/lang/Object;)V
      85: getfield      #1055  // Field CameraRenderState.projectionMatrix:Lorg/joml/Matrix4f;
      88: invokespecial #1058  // Method org/joml/Matrix4f."<init>":(Lorg/joml/Matrix4fc;)V
```

规则 M2 的注入保持**栈平衡**（`DUP` 后 `INVOKESTATIC` 吃掉副本），且不新增跳转目标 ⇒
既有 StackMapTable 仍然有效（`ClassWriter.COMPUTE_MAXS` 足够，不需要 COMPUTE_FRAMES）。

规模：`RenderSystem 12474→12593 B`、`Camera 22140→22217 B`、`GameRenderer 41760→41816 B`，三者复解析全部 OK。

## 8.5 真机该看到什么（4 行，判读方法写在括号里）

```
[A2IOS-AGENT] [A2-SHADER-BRIDGE] 投影矩阵使用点钩子已注入：renderLevel(Lnet/minecraft/client/DeltaTracker;)V×1（类型=camera-state(使用点)…）
[A2-SHADER-BRIDGE] 相机渲染状态钩子命中（来源=Camera.extractRenderState）：…CameraRenderState
[A2-SHADER-BRIDGE] 相机渲染状态钩子命中（来源=GameRenderer.renderLevel 读投影矩阵处）：…CameraRenderState
[A2-SHADER-BRIDGE] proj 来源就位：…CameraRenderState.projectionMatrix（来源=…）：[m00=… m11=… m22=… m23=-1.0000 m32=… m33=0.0000]
[A2-SHADER-BRIDGE] proj 已发布进共享区（来源=CameraRenderState.projectionMatrix（相机渲染状态字段））：[same] ；camera=(x, y, z)
[A2-SHADER-BRIDGE] 光影输入快照 flags=0x3 frame=600 view=[…] proj=[…] camera=(…) sun=(…)
```

判读要点：

* **`m23 ≈ -1.0000`、`m33 ≈ 0`、`m22 < 0`** ⇒ 拿到的是真透视投影（单位矩阵是 `m23=0/m33=1`）。
* `flags` 的 bit1 必须是 1（`0x3` = view+proj；若 sun 也来了是 `0x7`）。
* `camera=(x,y,z)` 应该跟着玩家移动；若一直不动，说明 **pos 是旧的**（`CAMERA_STALE_FRAMES=120` 帧后会自动回退到 view 反解并打一行）。
* 只有 `proj 仍不可用（已跑 120 帧）⇒ 降级报告：…` ⇒ 按报告里 ①②③ 定位：②空 = 两条钩子都没执行，
  ③「已解析」但没有 proj = 字段名变了，③「字段解析失败」= 状态对象不是 26.x 那个类。

## 8.6 验证记录（都在这台 Mac `192.168.3.172` 上跑）

| 项 | 命令 | 结果 |
|---|---|---|
| 仓库构建 | `cd ~/air2_jit/JavaApp && make clean && make BOOTJDK=/Users/zhou/jdk8/Contents/Home` | **RC=0**，`build/air2-launch.jar` 30031 B、`build/air2-lwjgl-patch.jar` 34294 B |
| agent 编译 | `javac -source 8 -target 8 -Xlint:all -cp asm-9.11.1.jar:asm-tree-9.11.1.jar` | **RC=0，0 警告** |
| agent 冒烟 | `java -javaagent:patchios_agent.jar -version` | premain 三行正常，退出码 0 |
| 真 26.2 改写 | `PatchProbe2` 喂真 `RenderSystem` / `Camera` / `GameRenderer` | 12474→12593 / 22140→22217 / 41760→41816 B，**复解析 OK** |
| **端到端（真类）** | `TestReal`：从 `client-26.2.jar` 载入**真 `CameraRenderState`**（`Unsafe.allocateInstance` 绕构造），真字段名写 proj/pos，跑真 `A2ShaderBridge` | `flags=0xb`；proj 16 个 float 精确落在 **+80..+143**（`m23` 在 +124 = −1.0）；相机在 **+144..+155** = `(123.5, 71.25, -45.75)`；`magic/version/checksum` 全对；两条钩子来源各打一行 |
| 降级路径 | `TestNoProj`：130 帧不喂状态对象 | 打出 `proj 仍不可用（已跑 120 帧）⇒ 降级报告：①…②一次都没被调用…③…④…` |
| jar 一致性 | `md5 patchios_agent.jar`（Mac 仓库 vs 本仓库） | 都是 **`aca6d82796b5f406ac877f3d90714ca1`** |

> 端到端测试里 `org.joml.Matrix4f` 用的是字段名相同的桩（26.2 的 joml 不在 `client.jar` 里，
> 单独分发）：`public float m00..m33`。桥读字段**按名字**（`JOML_M4F_NAMES`），
> 与 JOML 1.10.x 的公开字段一一对应。

## 8.7 石山自检（本次新增/改动的每个符号 → 谁调用 → 在哪用）

`A2IosCompatAgent.java`

| 符号 | 定义 | 调用者 |
|---|---|---|
| `HOOK_CAMERA_STATE_USE` | :90 | `patchCameraStateUseSite`:1189（`a2HookKindName`）、`FrameHookInjector.visitFieldInsn`:1024（`has()`）；索引进 `a2MaskNames`:861 |
| `CAMERA_STATE_OWNER` | :93 | `FrameHookInjector.visitFieldInsn`:1025；`patchCameraStateUseSite`:1141/1166 |
| `CAMERA_STATE_CONSUMERS` | :104 | `a2IsCameraStateConsumer`:1105 |
| `a2IsCameraStateConsumer` | :1104 | `transformImpl`:324 |
| `patchCameraStateUseSite` | :1127 | `transformImpl`:325 |
| `FrameHookInjector.useSites` | :952 | 写：`visitFieldInsn`:1030；读：`patchCameraStateUseSite`:1183 |
| `FrameHookInjector.visitFieldInsn` | :1023 | ASM 回调（`visitMethod` 返回该 visitor：`patchCameraStateUseSite`:1165、`patchFrameExport`:705） |
| `a2HookKindName(HOOK_CAMERA_STATE_USE)` | :852 | `patchCameraStateUseSite`:1189 |
| `a2MaskNames` 新增项 | :861 | `patchFrameExport`:736（日志） |

`A2ShaderBridge.java`

| 符号 | 定义 | 调用者 |
|---|---|---|
| `onCameraStateUse(Object)` | :476 | ↔ `FrameHookInjector.visitFieldInsn`（INVOKESTATIC，`A2IosCompatAgent`:1029） |
| `a2TakeCameraState(Object,String)` | :491 | `onCameraState`:464、`onCameraStateUse`:477 |
| `a2ProjFieldValue` | :557 | `a2TakeCameraState`:526（只在「读不出 16 个 float」那行日志里用） |
| `a2ReportInputs(int)` | :379 | `publishFromRenderSystem`:363 |
| `a2ProjSourceText` | :404 | `a2ReportInputs`:383 |
| `a2ProjScanReport` | :422 | `a2ReportInputs`:390 |
| `a2OwnerName` | :448 | `a2ProjSourceText`:405、`a2ProjScanReport`:423 |
| `a2M4Fingerprint` | :1348 | `a2TakeCameraState`:518、`a2ReportInputs`:384/397 |
| `a2VecFingerprint` | :1356 | `a2TakeCameraState`:546、`a2ReportInputs`:385/398 |
| `M4fFieldShape.toString` | :1187 | `a2TakeCameraState`:511（`"已解析 " + shape`）→ 进 `a2CameraShapeNote` → `a2ProjScanReport`:436 |
| `a2CameraSrcSeen` | :182 | 写/读：`a2TakeCameraState`:496、`a2ProjScanReport`:430 |
| `a2CameraShapeNote` | :185 | 写：`a2TakeCameraState`:502/511；读：`a2ProjScanReport`:436 |
| `a2ProjFrame` / `a2ProjFromState` | :187 / :189 | 写：`a2TakeCameraState`:521/522；读：`a2ProjSourceText`:408、`a2ProjScanReport`:439/441 |
| `a2ProjPubWarned` / `a2ProjMissingWarned` | :191 / :192 | `a2ReportInputs`:381/387 |
| `a2NextDiagFrame` | :194 | `a2ReportInputs`:392/393 |
| `a2RsGetterCount` | :196 | 写：`a2ResolveGetters`:611；读：`a2ProjScanReport`:426/428 |
| `DIAG_EVERY_FRAMES` / `DIAG_NO_PROJ_FRAMES` | :150 / :152 | `a2ReportInputs`:393 / :388 |

没有「定义了没人调」的符号；`onCameraState` / 5 个旧入口 / 旧逐帧钩子全部保持原样，
1.16.5 的回归面未动（`a2IsCameraStateSink`、`a2HookKindFor`、`patchFrameExport` 的旧分支都没改）。

## 8.8 仍未做

* **真机**：本轮只到「真类字节改写 + 真类端到端 + javap」，手机（192.168.3.126）当次不在线，
  没拉 `lastlog` 与 `a2_shader_inputs.bin` 实测。§8.5 的四行是判据，跑一次就能定性。
* native 侧四个通道（SSAO / 阴影 / 体积光 / 水面）的观感验收不在本仓：
  它们读的是 `mtnative/A2ShaderInputs.swift` + `MetallumNative.swift` 的
  `a2FeedShaderFrameInputs()`（`a2_pack_set_camera(invVP, sun)` / `a2_shadow_set_light_matrix`）。
  该函数在 `lastlog-10` 里已经跑过（`[A2Shadow] light view-projection matrix injected by caller`），
  过去拿到的是**全零 proj**，本次之后才是真透视投影。


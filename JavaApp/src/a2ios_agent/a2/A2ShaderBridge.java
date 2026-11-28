// 源码：Air2 Java agent —— [A2-SHADER-BRIDGE] 每帧把渲染矩阵 / 相机 / 太阳 / 时间导出给 native
//
// 谁调用本类（没有第三个入口：全部来自 A2IosCompatAgent 字节码注入的 INVOKESTATIC）：
//   【新路径 · 反射 getter（1.17+/26.x）】
//   · bindRenderSystem(Class)           ← RenderSystem 每帧入口方法头（注入的同一条方法里紧跟其后）
//   · publishFromRenderSystem()         ← 同一个每帧入口方法头
//   · onCameraState(Object)             ← net/minecraft/client/Camera.extractRenderState(<CameraRenderState>,F)V 的每条 RETURN 前
//   · onCameraStateUse(Object)          ← GameRenderer.renderLevel 读 CameraRenderState.projectionMatrix 的那条 GETFIELD 前（规则 M2）
//   · scanRenderSystemGetters()         ← A2IosCompatAgent.premain（启动期探测，只打日志）
//   【旧路径 · 逐帧钩子（1.16.5 一类老版本；新路径找不到 getter 时继续用它兜底）】
//   · onProjectionMatrix(Object)        ← RenderSystem.setProjectionMatrix(Matrix4f…) 方法头
//   · onViewModelMatrix(Object)         ← RenderSystem.setupCamera / setModelViewMatrix / setCamera 方法头
//   · onModelViewMatrixReturned(Object) ← RenderSystem.getModelViewMatrix() 的每条 ARETURN 之前
//   · onLevelDiffuseLighting(Object,Object) ← RenderSystem.setupLevelDiffuseLighting(Vector3f,Vector3f,…) 方法头
//   · onFrameFlip()                     ← RenderSystem.flipFrame(long) 方法头（每帧一次）
//
// 为什么是「文件 + mmap」而不是 JNI 调 native：
//   1) JNI 那条路要求 Java 进程 System.load 我们的 dylib 并让 JNI 符号解析落到
//      libmetallum 上。iOS 的 OpenJDK8（自建 libjvm）里，JNI 符号查找按「类加载器登记过的库」
//      进行；本仓已经两次被这条路咬到（A2Gl2Probe 注释里的 NoClassDefFoundError /
//      RegisterNatives 未生效）。为一个每帧 39 个 float 的管道引入这种不确定性不划算。
//   2) 题目要求「不新增编译目标」。mmap 一个固定格式的文件，两侧各用系统调用即可，
//      不需要新 dylib、不需要 JNI 绑定、不需要动 RegisterNatives。
//   3) 不用「每帧原子 rename」：那要每帧 create+write+close+rename 四次系统调用，
//      而且 reader 侧 inode 每次都换、必须重新 open。这里改成**一次 mmap + seqlock**
//      （序号奇数=正在写，偶数=稳定；读者读前读后序号一致才收），
//      零系统调用/帧，且和 rename 一样不会读到半新半旧的数据。
//
// 文件格式（256 B，**小端**，与 Mac: ~/mtnative/A2ShaderInputs.swift 逐字段对应）：
//   +0    u32 magic      = 0x49533241（字节序 'A''2''S''I'）
//   +4    u32 version    = 1
//   +8    u32 seq        seqlock 序号（写者为奇数）
//   +12   u32 flags      bit0 view 有效 / bit1 proj 有效 / bit2 sun 有效 /
//                        bit3 ticks 为估算值 / bit4 camera 由 view 反解
//   +16   f32 view[16]   列主序（与 glLoadMatrixf 的 upload 顺序一致）
//   +80   f32 proj[16]   列主序
//   +144  f32 camera[3]  世界坐标 xyz（+1 个 pad）
//   +160  f32 sun[3]     单位向量（+1 个 pad）
//   +176  f32 ticks      游戏时间（刻）；bit3 置位时表示是估算值
//   +180  u32 frame      自桥启动以来的帧序号（调试用）
//   +184  u32 checksum   载荷（view16+proj16+cam3+sun3+ticks 共 39 个 float）的位模式校验和，
//                        写者最后写、读者重算比对 ⇒ 撕裂/重排的一帧读不进来
//   +188..+255 保留（0）
package a2;

import java.io.File;
import java.io.RandomAccessFile;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.nio.ByteOrder;
import java.nio.MappedByteBuffer;
import java.nio.channels.FileChannel;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/**
 * ★[A2-SHADER-BRIDGE] 着色器数据桥的 Java 端★
 *
 * <p>每帧把「视图矩阵 / 投影矩阵 / 相机世界坐标 / 太阳方向 / 游戏时间」写进
 * {@code Documents/a2_shader_inputs.bin}（mmap + seqlock），供 native（Swift 侧
 * {@code a2_shader_inputs_get}）读取，后续给屏幕空间光影用。
 *
 * <p>★跨版本怎么拿数据★ 1.16.5 与 26.x 的入口方法名完全不同，本类**不硬编码版本**：
 *
 * <p><b>新路径（默认）</b>：{@link A2IosCompatAgent} 在 {@code com/mojang/blaze3d/systems/RenderSystem}
 * 的「每帧必调」方法头注入 {@code bindRenderSystem(RenderSystem.class)} +
 * {@code publishFromRenderSystem()}，由本类用反射到该类上**按返回类型**找矩阵 getter
 * （0 参 + 返回 {@code Matrix4f}），不依赖任何写死的方法名 —— 26.2 上自动命中
 * {@code getModelViewMatrixCopy()}（26.2 的 client.jar 实测：它只剩这一个矩阵 getter，
 * 没有 flipFrame / getModelViewMatrix / setProjectionMatrix(Matrix4f)，旧钩子一个都挂不上）。
 * 投影矩阵与相机世界坐标在 26.x 已从 RenderSystem 挪到相机渲染状态对象上，
 * 由 {@link #onCameraState(Object)}（{@code Camera.extractRenderState} 返回处注入）**按字段类型**取。
 *
 * <p><b>旧路径（兜底）</b>：新路径一个 getter 都没找到时（1.16.5 一类老版本），
 * 继续用逐帧钩子（{@link #onProjectionMatrix} / {@link #onViewModelMatrix} /
 * {@link #onModelViewMatrixReturned} / {@link #onLevelDiffuseLighting} / {@link #onFrameFlip}）。
 * 两条路都不通时打一行明确的「本版本不导出」并让 native 侧返回 -1 —— 不做空实现、也不假装有数据。
 *
 * <p>★矩阵怎么读★ 现代版本传的是 {@code org.joml.Matrix4f}，1.16.5 传的是混淆后的
 * {@code com.mojang.math.Matrix4f}（真机 jar 里就是默认包里的 {@code b}，16 个
 * {@code protected float} 字段 a..p，见本次交付的 javap 取证）。两者都不用反射拿名字：
 * 按「16 个 float 字段的声明顺序」读（= 列主序，与 {@code Matrix4f.store(FloatBuffer)}
 * 的写盘顺序一致）。只有长度对不上 16 时才放弃这一次采样并打一行日志。
 */
public final class A2ShaderBridge {

    /* ------------------------------------------------------------------ 文件格式 */

    /** 共享区字节数（= 一页的一半，读写都按这个大小映射）。 */
    static final int FILE_BYTES = 256;
    /** magic：'A''2''S''I'（小端 u32）。 */
    static final int MAGIC = 0x49533241;
    /** 格式版本；Swift 侧读到别的版本必须拒绝。 */
    static final int VERSION = 1;

    static final int OFF_MAGIC = 0;
    static final int OFF_VERSION = 4;
    static final int OFF_SEQ = 8;
    static final int OFF_FLAGS = 12;
    static final int OFF_VIEW = 16;
    static final int OFF_PROJ = 80;
    static final int OFF_CAMERA = 144;
    static final int OFF_SUN = 160;
    static final int OFF_TICKS = 176;
    static final int OFF_FRAME = 180;
    /** 载荷校验和：写者最后写、读者重算比对 ⇒ 任何撕裂/重排都读不进去。 */
    static final int OFF_CHECKSUM = 184;

    public static final int FLAG_VIEW = 1;
    public static final int FLAG_PROJ = 2;
    public static final int FLAG_SUN = 4;
    public static final int FLAG_TICKS_ESTIMATED = 8;
    public static final int FLAG_CAMERA_FROM_VIEW = 16;

    /** 本类注入的入口常量（与 A2IosCompatAgent 的 HOOK_* 一一对应，改一处必须改两处）。 */
    static final int SLOT_PROJ = 1;
    static final int SLOT_VIEW = 2;

    /* ------------------------------------------------- 反射 getter 路径（1.17+ / 26.x） */

    /**
     * 候选宿主类名。26.x 只剩第一个（真机 client.jar 26.2 实测：另两个类已不存在）；
     * 后两个是 1.13–1.20 的旧位置，只做「在不在这条搜索路径上」的探测，找不到就跳过。
     */
    private static final String[] RS_OWNER_CANDIDATES = {
        "com.mojang.blaze3d.systems.RenderSystem",
        "com.mojang.blaze3d.platform.GlStateManager",
        "net.minecraft.client.renderer.RenderSystem",
    };

    /** getter 的角色（按方法名判定，判不出来就是 NONE —— 不猜）。 */
    private static final int ROLE_NONE = 0;
    private static final int ROLE_VIEW = 1;
    private static final int ROLE_PROJ = 2;

    /**
     * 两次发布的最小间隔。新路径的帧钩子挂在「每帧一次」的方法上时这个值不生效；
     * 只有当兜底钩子（一帧可能被调几十次的方法）被选中时才起节流作用，
     * 2 ms ≈ 500 Hz，远高于任何手机帧率，不会漏帧。
     */
    private static final long MIN_PUBLISH_GAP_NANOS = 2000000L;

    /** 相机显式来源（CameraRenderState.pos）多久没更新就判定为陈旧（约 2 秒 @60fps）。 */
    private static final int CAMERA_STALE_FRAMES = 120;

    /** 取证：每多少帧打一行「光影输入快照」（10 秒 @60fps）。 */
    private static final int DIAG_EVERY_FRAMES = 600;
    /** 取证：跑满这么多帧还没有 proj 就打「降级报告」（约 2 秒 @60fps）。 */
    private static final int DIAG_NO_PROJ_FRAMES = 120;

    /** JOML {@code Matrix4f} 的 16 个字段名，**列主序**（m&lt;列&gt;&lt;行&gt;）。 */
    private static final String[] JOML_M4F_NAMES = {
        "m00", "m01", "m02", "m03",
        "m10", "m11", "m12", "m13",
        "m20", "m21", "m22", "m23",
        "m30", "m31", "m32", "m33",
    };

    /** 反射 getter 的宿主（由字节码 LDC+INVOKESTATIC bindRenderSystem 传入，带真实类加载器）。 */
    private static volatile Class<?> a2Owner;
    private static volatile boolean a2GettersResolved;
    private static volatile Method a2ViewGetter;
    private static volatile Method a2ProjGetter;
    private static volatile String a2ViewGetterName;
    private static volatile String a2ProjGetterName;
    private static boolean a2GetterCallWarned;
    private static long a2LastPublishNanos;

    /** 相机显式来源（CameraRenderState.pos）的最近一次采样。 */
    private static final float[] a2Camera = new float[3];
    private static volatile boolean a2CameraValid;
    private static volatile int a2CameraFrame;
    private static boolean a2CameraShapeWarned;
    private static boolean a2CameraStaleWarned;

    /* ------------------------------------------------ 取证字段（真机日志用，不参与渲染逻辑） */

    /** 相机渲染状态钩子实际命中的来源（"Camera.extractRenderState" / "…字段使用点"），只打一次。 */
    private static final java.util.Set<String> a2CameraSrcSeen =
            new java.util.HashSet<String>();
    /** CameraRenderState 的字段解析结论（一行文字，进降级报告）。 */
    private static volatile String a2CameraShapeNote = "尚未解析（钩子没被调用过）";
    /** proj 最近一次由相机渲染状态写入的帧号（0 = 从没写过）。 */
    private static volatile int a2ProjFrame;
    /** proj 是否真的从相机渲染状态取到过（a2ProjFrame 可能是第 0 帧，不能用 >0 判）。 */
    private static volatile boolean a2ProjFromState;
    /** "proj 已发布" / "proj 仍不可用" 各只报一次。 */
    private static boolean a2ProjPubWarned;
    private static boolean a2ProjMissingWarned;
    /** 周期取证的下一帧号（每 DIAG_EVERY_FRAMES 帧一行）。 */
    private static int a2NextDiagFrame = 1;
    /** RenderSystem 上「0 参 Matrix4f getter」的个数（降级报告要用）。 */
    private static volatile int a2RsGetterCount = -1;

    /** 一帧里如果拿不到 flipFrame 钩子（老版本没有这个方法），就在每次采样后发布。 */
    private static final String PROP_PATH = "a2.shader.inputs";
    private static final String ENV_PATH = "A2_SHADER_INPUTS";

    /* ------------------------------------------------------------------ 状态 */

    private static MappedByteBuffer a2Map;
    private static Object a2MapHolder;          // 持有 RandomAccessFile，防被 GC 提前关掉
    private static boolean a2MapFailed;
    private static int a2Seq;
    private static int a2Flags;
    private static int a2Frame;
    private static boolean a2FrameHookSeen;
    private static boolean a2ViewShapeWarned;
    private static boolean a2ProjShapeWarned;
    private static boolean a2SunWarned;
    private static boolean a2SunFallbackWarned;
    private static final long A2_START_NANOS = System.nanoTime();

    private static final float[] a2View = new float[16];
    private static final float[] a2Proj = new float[16];
    private static final float[] a2Sun = new float[3];

    /** 每个类只解析一次字段（矩阵是热路径：每帧几十次）。 */
    private static final Map<String, FloatShape> a2Shapes = new ConcurrentHashMap<String, FloatShape>();
    /** 解析失败过的类也记下来，避免每帧重复走反射。 */
    private static final Map<String, Boolean> a2ShapeMisses = new ConcurrentHashMap<String, Boolean>();

    private A2ShaderBridge() {
    }

    /* ------------------------------------------------------------------ 注入入口 */

    /** 钩子：RenderSystem.setProjectionMatrix(Matrix4f…) 头。 */
    public static void onProjectionMatrix(Object matrix) {
        a2Capture(SLOT_PROJ, matrix);
    }

    /** 钩子：RenderSystem.setupCamera / setModelViewMatrix / setCamera 头。 */
    public static void onViewModelMatrix(Object matrix) {
        a2Capture(SLOT_VIEW, matrix);
    }

    /**
     * 钩子：RenderSystem.getModelViewMatrix() 的返回值。
     *
     * <p>这条路只在「该版本没有 setModelViewMatrix 一类写入入口」时才有意义（现代版本把
     * 模型视图栈对外暴露成这个 getter）。捕获的是**调用那一刻**的栈顶矩阵：调用方就是
     * 正在设 uniform 的渲染代码，所以拿到的正是它这一笔要用的 view。
     */
    public static void onModelViewMatrixReturned(Object matrix) {
        a2Capture(SLOT_VIEW, matrix);
    }

    /**
     * 钩子：RenderSystem.setupLevelDiffuseLighting(light0, light1, poseMatrix…) 头。
     *
     * <p>这两个 Vector3f 是 MC 自己给实体着色用的「上/下两个光照方向」，也就是太阳方向的
     * 权威来源（1.16.5 真机 jar 里由 {@code Lighting} 的静态字段喂进来）。第 3 个参数是
     * 实体/物件姿态矩阵，不是相机矩阵，本类**不**拿它当 view——宁可缺，也不塞错的数据。
     */
    public static void onLevelDiffuseLighting(Object light0, Object light1) {
        float[] v = a2ReadVector3(light0);
        if (v == null) {
            v = a2ReadVector3(light1);
        }
        if (v == null) {
            if (!a2SunWarned) {
                a2SunWarned = true;
                System.out.println("[A2-SHADER-BRIDGE] setupLevelDiffuseLighting 的参数不是 3 个 float"
                        + "（" + a2Describe(light0) + "）⇒ 太阳方向改用「游戏时间估算」并置 flags.bit3");
            }
            a2SunFromTicks();
            return;
        }
        float len = (float) Math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
        if (len < 1.0e-6f) {
            a2SunFromTicks();
            return;
        }
        a2Sun[0] = v[0] / len;
        a2Sun[1] = v[1] / len;
        a2Sun[2] = v[2] / len;
        a2Flags |= FLAG_SUN;
        a2SunFallbackWarned = false;
        if (!a2FrameHookSeen) {
            a2Publish();
        }
    }

    /** 钩子：RenderSystem.flipFrame(long) 头 —— 每帧一次的收尾点。 */
    public static void onFrameFlip() {
        if (!a2FrameHookSeen) {
            a2FrameHookSeen = true;
            System.out.println("[A2-SHADER-BRIDGE] 帧钩子已挂上 flipFrame(long)：之后每帧发布一次");
        }
        a2Frame++;
        a2Publish();
    }

    /* ------------------------------------------------------------------ 新路径：反射 getter */

    /**
     * ★新路径入口 1★ 绑定宿主类（字节码在每帧方法头先 LDC 宿主 Class 再调本方法）。
     *
     * <p>为什么由字节码把 {@code Class} 交进来、而不是自己 {@code Class.forName}：
     * RenderSystem 由游戏侧类加载器定义，agent 的 {@code Class.forName} 用系统类加载器
     * 要么找不到、要么**再定义一份**（两个 RenderSystem 互不相同 ⇒ 反射拿到的矩阵跟渲染无关）。
     * {@code LDC 宿主.class} 取到的一定是「此刻正在执行的那个类」，跨类加载器也不会错。
     */
    public static void bindRenderSystem(Class<?> owner) {
        if (owner == null || owner == a2Owner) {
            return;
        }
        a2Owner = owner;
        a2GettersResolved = false;
        a2ViewGetter = null;
        a2ProjGetter = null;
        System.out.println("[A2-SHADER-BRIDGE] 帧钩子宿主绑定：" + owner.getName()
                + "（loader=" + a2LoaderName(owner.getClassLoader()) + "）");
        a2ResolveGetters(owner);
    }

    /**
     * ★新路径入口 2★ 每个帧钩子调用一次：反射读 view / proj + 相机，按 256B 格式发布。
     *
     * <p>这是任务要求的无参入口（{@code a2.A2ShaderBridge.publishFromRenderSystem()V}），
     * 字节码在 {@link #bindRenderSystem(Class)} 之后立刻调它。
     */
    public static void publishFromRenderSystem() {
        Class<?> owner = a2Owner;
        if (owner == null) {
            return;   // 没绑定宿主（字节码只注入了 publish、没注入 bind）⇒ 什么都不写
        }
        long now = System.nanoTime();
        if (a2LastPublishNanos != 0L && now - a2LastPublishNanos < MIN_PUBLISH_GAP_NANOS) {
            return;   // 兜底钩子一帧可能被调很多次：节流，别把 mmap 写爆
        }
        a2LastPublishNanos = now;
        if (!a2GettersResolved) {
            a2ResolveGetters(owner);
        }
        a2Frame++;
        int flags = a2Flags;
        if (a2InvokeGetter(a2ViewGetter, a2View)) {
            flags |= FLAG_VIEW;
        }
        if (a2InvokeGetter(a2ProjGetter, a2Proj)) {
            flags |= FLAG_PROJ;
        }
        // 相机：显式来源（CameraRenderState.pos）优先；没有就保持「由 view 反解」的旧语义。
        if (a2CameraFresh()) {
            flags &= ~FLAG_CAMERA_FROM_VIEW;
        } else if ((flags & FLAG_VIEW) != 0) {
            flags |= FLAG_CAMERA_FROM_VIEW;
        }
        a2Flags = flags;
        if (!a2FrameHookSeen) {
            a2FrameHookSeen = true;
            System.out.println("[A2-SHADER-BRIDGE] 帧钩子已走 publishFromRenderSystem：每帧反射读 view="
                    + a2GetterText(a2ViewGetterName) + "，RenderSystem 上的 proj="
                    + (a2ProjGetter != null ? a2ProjGetterName + "()"
                       : "无（26.x 的 proj 由 CameraRenderState.projectionMatrix 提供，下面单独打）")
                    + "（无硬编码方法名）");
        }
        a2ReportInputs(flags);
        a2Publish();
    }

    /**
     * ★真机取证★ 每帧发布前的三行/三档日志。都是「一次性」或「每 DIAG_EVERY_FRAMES 帧一行」，
     * 不会刷屏，但足以在真机日志里看出四个光影通道缺什么：
     *
     * <ol>
     *   <li>proj 第一次可用 ⇒ 一行带指纹（透视投影的 m23 必须是 −1，m00/m11 是 1/(tan(fov/2)·aspect) 一类）；</li>
     *   <li>连续 {@link #DIAG_NO_PROJ_FRAMES} 帧仍没有 proj ⇒ 一行**降级报告**，写清扫过哪些类/方法、
     *       每条钩子是否命中、以及为什么没匹配上（任务要求的「不许静默」）；</li>
     *   <li>每 {@link #DIAG_EVERY_FRAMES} 帧 ⇒ 一行完整快照（flags / view / proj / camera / frame），
     *       真机上只要看这一行就知道 native 侧该拿到的四通道输入齐不齐。</li>
     * </ol>
     */
    private static void a2ReportInputs(int flags) {
        boolean hasProj = (flags & FLAG_PROJ) != 0;
        if (hasProj && !a2ProjPubWarned) {
            a2ProjPubWarned = true;
            System.out.println("[A2-SHADER-BRIDGE] proj 已发布进共享区（来源=" + a2ProjSourceText()
                    + "）：" + a2M4Fingerprint(a2Proj)
                    + "；camera=" + (a2CameraValid ? a2VecFingerprint(a2Camera) : "无（由 view 反解）"));
        }
        if (!hasProj && !a2ProjMissingWarned && a2Frame >= DIAG_NO_PROJ_FRAMES) {
            a2ProjMissingWarned = true;
            System.out.println("[A2-SHADER-BRIDGE] proj 仍不可用（已跑 " + a2Frame + " 帧）⇒ 降级报告："
                    + a2ProjScanReport());
        }
        if (a2Frame >= a2NextDiagFrame) {
            a2NextDiagFrame = a2Frame + DIAG_EVERY_FRAMES;
            System.out.println("[A2-SHADER-BRIDGE] 光影输入快照 flags=0x" + Integer.toHexString(flags)
                    + " frame=" + a2Frame
                    + " view=" + (((flags & FLAG_VIEW) != 0) ? a2M4Fingerprint(a2View) : "无")
                    + " proj=" + (hasProj ? a2M4Fingerprint(a2Proj) : "无")
                    + " camera=" + (a2CameraValid ? a2VecFingerprint(a2Camera) : "无")
                    + " sun=" + a2VecFingerprint(a2Sun));
        }
    }

    /** proj 的来源描述（给「proj 已发布」那行用）。 */
    private static String a2ProjSourceText() {
        if (a2ProjGetter != null) {
            return a2OwnerName() + "." + a2ProjGetterName + "()（反射 getter）";
        }
        if (a2ProjFromState) {
            return "CameraRenderState.projectionMatrix（相机渲染状态字段）";
        }
        return "未知";
    }

    /**
     * ★降级报告★ 一个 proj 都拿不到时，把「扫过谁、谁没命中、为什么」一次说清。
     *
     * <p>任务要求：找不到时日志仍然写「proj=无」，但必须多打一行说明扫了哪些类/方法、为什么没匹配。
     * 这里逐条列：① RenderSystem 上的 0 参 Matrix4f getter 数量与判定；② 相机渲染状态钩子有没有
     * 被执行过（{@link #a2CameraSrcSeen} 为空 = 注入点一次都没跑）；③ 状态对象的字段解析结论；
     * ④ 结论句。
     */
    private static String a2ProjScanReport() {
        StringBuilder sb = new StringBuilder();
        sb.append("① RenderSystem(").append(a2OwnerName()).append(")：0 参 Matrix4f getter=")
          .append(a2RsGetterCount < 0 ? "未扫描" : String.valueOf(a2RsGetterCount))
          .append("，view=").append(a2GetterText(a2ViewGetterName))
          .append("，proj=").append(a2GetterText(a2ProjGetterName));
        if (a2RsGetterCount == 0) {
            sb.append("（该版本 RenderSystem 不对外给 CPU 侧矩阵）");
        }
        sb.append("；② 相机渲染状态钩子：")
          .append(a2CameraSrcSeen.isEmpty() ? "一次都没被调用（注入点没落在执行路径上）"
                  : "已命中 " + a2CameraSrcSeen);
        sb.append("；③ 状态对象字段：").append(a2CameraShapeNote);
        sb.append("；④ 结论：");
        if (a2CameraSrcSeen.isEmpty()) {
            sb.append("proj 的生产者（Camera.extractRenderState / GameRenderer 读投影矩阵处）都没有执行，"
                    + "按日志里「相机渲染状态钩子已注入」那行核对签名");
        } else if (!a2ProjFromState) {
            sb.append("钩子执行了但没取到 matrix 字段，按上面 ③ 的字段名核对");
        } else {
            sb.append("曾取到过 proj（第 ").append(a2ProjFrame).append(" 帧），但已 ")
              .append(a2Frame - a2ProjFrame).append(" 帧未更新");
        }
        return sb.toString();
    }

    private static String a2OwnerName() {
        Class<?> o = a2Owner;
        return (o == null) ? "未绑定" : o.getName();
    }

    /**
     * ★新路径入口 3★ 相机渲染状态（26.x）：{@code Camera.extractRenderState(<CameraRenderState>,F)V}
     * 每条 RETURN 之前注入，把这一帧的状态对象交进来，由本方法**按字段类型**取
     * proj（Matrix4f）与相机世界坐标（Vec3）。
     *
     * <p>为什么需要它：26.2 的 RenderSystem 已经不再对外提供 CPU 侧投影矩阵
     * （{@code setProjectionMatrix(GpuBufferSlice,ProjectionType)} 收到的是已经上传好的
     * GPU 缓冲切片），投影矩阵搬到了渲染状态对象上。这里按「字段类型 + 名字里有没有 proj/pos」
     * 取，读不到就不置位、不编数据。
     */
    public static void onCameraState(Object state) {
        a2TakeCameraState(state, "Camera.extractRenderState");
    }

    /**
     * ★新路径入口 4★ 同一个状态对象的「使用点」版本。
     *
     * <p>26.2 的 {@code GameRenderer.renderLevel} 在把投影矩阵交给渲染管线之前会
     * {@code GETFIELD CameraRenderState.projectionMatrix}；{@code A2IosCompatAgent} 的规则 M2
     * 在这条指令前插了 {@code DUP + onCameraStateUse(Object)}。与 {@link #onCameraState(Object)}
     * 取的是同一份字段，区别只是**取的时刻**（生产者刚写完 / 消费者马上要用），
     * 日志里因此能直接看出是哪一条钩子在供货。
     */
    public static void onCameraStateUse(Object state) {
        a2TakeCameraState(state, "GameRenderer.renderLevel 读投影矩阵处");
    }

    /**
     * 相机渲染状态的真实处理：按**字段类型**取 proj / view / 相机位置，全都不猜。
     *
     * <p>26.2 的字段布局（真 client.jar javap 取证）：
     * <pre>
     *   public org.joml.Matrix4f projectionMatrix;      ← proj（Camera.extractRenderState 里由
     *                                                      Projection.getMatrix(Matrix4f) 就地填好）
     *   public org.joml.Matrix4f viewRotationMatrix;    ← view（无平移，只有旋转）
     *   public net.minecraft.world.phys.Vec3 pos;       ← 相机世界坐标（public final double x,y,z）
     * </pre>
     */
    private static void a2TakeCameraState(Object state, String src) {
        if (state == null) {
            return;
        }
        if (a2CameraSrcSeen.add(src)) {
            // 每个来源只报一次：真机上「哪条钩子在供货」一眼看清。
            System.out.println("[A2-SHADER-BRIDGE] 相机渲染状态钩子命中（来源=" + src + "）："
                    + state.getClass().getName());
        }
        M4fFieldShape shape = a2M4fShapeOf(state.getClass());
        if (shape == null) {
            a2CameraShapeNote = "字段解析失败（" + state.getClass().getName()
                    + " 里没有可识别的 Matrix4f / 位置字段）";
            if (!a2CameraShapeWarned) {
                a2CameraShapeWarned = true;
                System.out.println("[A2-SHADER-BRIDGE] 相机渲染状态 " + state.getClass().getName()
                        + " 里找不到 Matrix4f 字段 ⇒ proj / 相机位置都保持原来源（不猜）");
            }
            return;
        }
        a2CameraShapeNote = "已解析 " + shape;
        if (shape.projField != null && a2ProjGetter == null) {
            if (a2ReadM4f(shape.projField, state, a2Proj)) {
                if ((a2Flags & FLAG_PROJ) == 0) {
                    // 第一次拿到 proj：立刻打一行带指纹的日志（这就是「投影矩阵真的进来了」的证据）。
                    System.out.println("[A2-SHADER-BRIDGE] proj 来源就位：" + state.getClass().getName()
                            + "." + shape.projField.getName() + "（来源=" + src + "）："
                            + a2M4Fingerprint(a2Proj));
                }
                a2Flags |= FLAG_PROJ;
                a2ProjFrame = a2Frame;
                a2ProjFromState = true;
            } else if ((a2Flags & FLAG_PROJ) == 0 && !a2ProjShapeWarned) {
                a2ProjShapeWarned = true;
                System.out.println("[A2-SHADER-BRIDGE] 相机渲染状态的 " + shape.projField.getName()
                        + " 读不出 16 个 float（对象=" + a2Describe(a2ProjFieldValue(shape, state))
                        + "）⇒ proj 仍不可用");
            }
        }
        if (shape.viewField != null && a2ViewGetter == null) {
            if (a2ReadM4f(shape.viewField, state, a2View)) {
                a2Flags |= FLAG_VIEW;
            }
        }
        if (shape.posField != null) {
            float[] p = a2ReadVec3(shape, state);
            if (p != null) {
                boolean first = !a2CameraValid;
                a2Camera[0] = p[0];
                a2Camera[1] = p[1];
                a2Camera[2] = p[2];
                a2CameraValid = true;
                a2CameraFrame = a2Frame;
                if (first) {
                    System.out.println("[A2-SHADER-BRIDGE] 相机位置来源就位：" + state.getClass().getName()
                            + "." + shape.posField.getName() + " = " + a2VecFingerprint(a2Camera)
                            + "（不再是 view 反解）");
                }
            }
        }
        if (!a2FrameHookSeen) {
            a2Publish();   // 该版本若连帧钩子都没挂上，这里就是唯一的发布点
        }
    }

    /** 只用于日志：把 proj 字段的**对象本身**描述出来（读失败时能看出是 null 还是怪类型）。 */
    private static Object a2ProjFieldValue(M4fFieldShape shape, Object state) {
        try {
            return shape.projField.get(state);
        } catch (Throwable t) {
            return null;
        }
    }

    /**
     * 启动期探测（premain）：把候选宿主类里「0 参 + 返回 Matrix4f」的 public static getter、
     * 返回 / 存放 {@code Matrix4fStack} 的方法与静态字段全部打日志。
     *
     * <p>premain 时游戏 jar 还没进任何类加载器 ⇒ 这里通常**看不到**这些类，此时只打一句
     * 「等到首次帧钩子时再扫」，不做任何提前加载（提前加载会把 MC 类钉在错误的类加载器上）。
     */
    public static void scanRenderSystemGetters() {
        ClassLoader cl = Thread.currentThread().getContextClassLoader();
        if (cl == null) {
            cl = A2ShaderBridge.class.getClassLoader();
        }
        for (int i = 0; i < RS_OWNER_CANDIDATES.length; i++) {
            String n = RS_OWNER_CANDIDATES[i];
            String res = n.replace('.', '/') + ".class";
            if (cl == null || cl.getResource(res) == null) {
                continue;   // 这条搜索路径上没有这个类：不加载、不报错
            }
            try {
                Class<?> c = Class.forName(n, false, cl);   // initialize=false：绝不触发 <clinit>
                System.out.println("[A2-SHADER-BRIDGE] premain 扫描到宿主类：" + n);
                a2LogMatrixSources(c, "premain");
                return;
            } catch (Throwable t) {
                System.out.println("[A2-SHADER-BRIDGE] premain 扫描 " + n + " 失败（不致命）：" + t);
            }
        }
        System.out.println("[A2-SHADER-BRIDGE] premain 阶段看不到 " + RS_OWNER_CANDIDATES[0]
                + "（它由游戏侧类加载器在启动后定义）⇒ 改为首次帧钩子时用宿主 Class 扫描，"
                + "矩阵来源不变");
    }

    /* ------------------------------------------------------------------ 新路径：发现与调用 */

    /**
     * 扫描一个类，打日志 + 定角色。
     *
     * <p>判定只看「静态 + 0 参 + 返回类型简单名 Matrix4f/Matrix4fc」，**不看方法名是否等于某个常量**；
     * 名字只用来区分 view / proj 两个角色，判不出来就保持 NONE（发布时该位不置）。
     */
    private static synchronized void a2ResolveGetters(Class<?> c) {
        if (a2GettersResolved) {
            return;
        }
        a2GettersResolved = true;
        List<Method> cands = a2MatrixGetters(c);
        a2RsGetterCount = cands.size();
        Method view = null;
        Method proj = null;
        for (int i = 0; i < cands.size(); i++) {
            Method m = cands.get(i);
            int role = a2RoleOf(m.getName());
            if (role == ROLE_VIEW && view == null) {
                view = m;
            } else if (role == ROLE_PROJ && proj == null) {
                proj = m;
            }
        }
        a2LogMatrixSources(c, "帧钩子首次调用");
        if (view != null && a2MakeAccessible(view)) {
            a2ViewGetter = view;
            a2ViewGetterName = view.getName();
        }
        if (proj != null && a2MakeAccessible(proj)) {
            a2ProjGetter = proj;
            a2ProjGetterName = proj.getName();
        }
        if (a2ViewGetter == null) {
            System.out.println("[A2-SHADER-BRIDGE] " + c.getName() + " 上没有可判定的 view getter"
                    + "（0 参 Matrix4f getter 共 " + cands.size() + " 个）⇒ 降级：矩阵继续走逐帧钩子"
                    + "（onProjectionMatrix / onViewModelMatrix / onModelViewMatrixReturned），"
                    + "若那些也没命中则本版本不导出矩阵（native 侧 a2_shader_inputs_get 返回 -1）");
            return;
        }
        System.out.println("[A2-SHADER-BRIDGE] 矩阵来源就绪：view=" + a2ViewGetterName + "()"
                + (a2ProjGetter != null
                    ? "，proj=" + a2ProjGetterName + "()"
                    : "，proj=RenderSystem 层没有（26.x 的 CPU 侧投影矩阵在"
                      + " CameraRenderState.projectionMatrix 上，见 onCameraState）"
                      + "；★这一行只描述 RenderSystem★，proj 到底有没有就位看后面的"
                      + "「proj 来源就位 / proj 已发布进共享区」或「proj 仍不可用」那行"));
    }

    /** 打日志：候选矩阵 getter + 候选 Matrix4fStack（方法 / 静态字段）。 */
    private static void a2LogMatrixSources(Class<?> c, String whence) {
        List<Method> cands = a2MatrixGetters(c);
        System.out.println("[A2-SHADER-BRIDGE] 矩阵来源扫描（" + whence + "）：" + c.getName()
                + " 命中 " + cands.size() + " 个 0 参 Matrix4f getter");
        for (int i = 0; i < cands.size(); i++) {
            Method m = cands.get(i);
            System.out.println("[A2-SHADER-BRIDGE] 候选矩阵 getter: " + m.getName() + "()"
                    + "  → " + m.getReturnType().getName()
                    + "（判定=" + a2RoleName(a2RoleOf(m.getName())) + "）");
        }
        try {
            Method[] ms = c.getDeclaredMethods();
            for (int i = 0; i < ms.length; i++) {
                Method m = ms[i];
                if (!Modifier.isStatic(m.getModifiers()) || m.getParameterTypes().length != 0) {
                    continue;
                }
                if (!"Matrix4fStack".equals(m.getReturnType().getSimpleName())) {
                    continue;
                }
                System.out.println("[A2-SHADER-BRIDGE] 候选矩阵栈方法: " + m.getName() + "()  → "
                        + m.getReturnType().getName());
            }
            Field[] fs = c.getDeclaredFields();
            for (int i = 0; i < fs.length; i++) {
                Field f = fs[i];
                if (!Modifier.isStatic(f.getModifiers())) {
                    continue;
                }
                if (!"Matrix4fStack".equals(f.getType().getSimpleName())) {
                    continue;
                }
                System.out.println("[A2-SHADER-BRIDGE] 候选矩阵栈字段: " + f.getName()
                        + "  : " + f.getType().getName()
                        + (Modifier.isPublic(f.getModifiers())
                            ? "（public）"
                            : "（非 public；栈是渲染线程私有的可变状态，本类不读它，只取栈顶 getter）"));
            }
        } catch (Throwable t) {
            System.out.println("[A2-SHADER-BRIDGE] 扫描 " + c.getName() + " 的 Matrix4fStack 失败：" + t);
        }
    }

    /** public static、0 参、返回 Matrix4f（/Matrix4fc）的方法 —— 唯一的「矩阵 getter」判据。 */
    private static List<Method> a2MatrixGetters(Class<?> c) {
        List<Method> out = new ArrayList<Method>();
        try {
            Method[] ms = c.getDeclaredMethods();
            for (int i = 0; i < ms.length; i++) {
                Method m = ms[i];
                int mod = m.getModifiers();
                if (!Modifier.isStatic(mod) || !Modifier.isPublic(mod)) {
                    continue;
                }
                if (m.getParameterTypes().length != 0) {
                    continue;
                }
                String ret = m.getReturnType().getSimpleName();
                if (!"Matrix4f".equals(ret) && !"Matrix4fc".equals(ret)) {
                    continue;
                }
                out.add(m);
            }
        } catch (Throwable t) {
            System.out.println("[A2-SHADER-BRIDGE] 枚举 " + c.getName() + " 的 getter 失败：" + t);
        }
        return out;
    }

    /** 名字 → 角色。只看语义关键词，不看具体名字（getModelViewMatrixCopy / getModelViewMatrix 都算 view）。 */
    private static int a2RoleOf(String methodName) {
        String n = methodName.toLowerCase(java.util.Locale.US);
        if (n.indexOf("proj") >= 0) {
            return ROLE_PROJ;
        }
        if (n.indexOf("modelview") >= 0 || n.indexOf("view") >= 0
                || n.indexOf("pose") >= 0 || n.indexOf("camera") >= 0) {
            return ROLE_VIEW;
        }
        return ROLE_NONE;
    }

    private static String a2RoleName(int role) {
        return role == ROLE_VIEW ? "view" : (role == ROLE_PROJ ? "proj" : "未判定");
    }

    /**
     * 调一个 getter 并把 16 个 float 拷进 dst（列主序）。
     *
     * <p>用 {@code Method.invoke} 而不是 {@code MethodHandle}：iOS 内嵌 JVM 上 invokedynamic
     * 相关设施是历史上出过问题的那一块（A2Gl2Probe 注释里记着同源事故），而这里的开销
     * 是一帧一次、共 1–2 次调用，反射足够，且不需要 Lookup 权限。
     */
    private static boolean a2InvokeGetter(Method m, float[] dst) {
        if (m == null) {
            return false;
        }
        try {
            Object got = m.invoke(null);
            if (got == null) {
                return false;
            }
            float[] v = a2ReadMatrix16(got);
            if (v == null) {
                if (!a2GetterCallWarned) {
                    a2GetterCallWarned = true;
                    System.out.println("[A2-SHADER-BRIDGE] " + m.getName()
                            + "() 返回的 " + a2Describe(got) + " 读不出 16 个 float ⇒ 本次不发布该矩阵");
                }
                return false;
            }
            System.arraycopy(v, 0, dst, 0, 16);
            return true;
        } catch (Throwable t) {
            if (!a2GetterCallWarned) {
                a2GetterCallWarned = true;
                System.out.println("[A2-SHADER-BRIDGE] 调用 " + m.getName() + "() 失败（本次不发布）：" + t);
            }
            return false;
        }
    }

    private static boolean a2MakeAccessible(Method m) {
        try {
            m.setAccessible(true);
            return true;
        } catch (Throwable t) {
            System.out.println("[A2-SHADER-BRIDGE] setAccessible(" + m.getName() + ") 失败：" + t);
            return false;
        }
    }

    /** 相机显式来源是否还新鲜（过期就当作没有，宁可回退到 view 反解，也不用陈旧坐标）。 */
    private static boolean a2CameraFresh() {
        if (!a2CameraValid) {
            return false;
        }
        if (a2Frame - a2CameraFrame > CAMERA_STALE_FRAMES) {
            if (!a2CameraStaleWarned) {
                a2CameraStaleWarned = true;
                System.out.println("[A2-SHADER-BRIDGE] 相机位置已 " + (a2Frame - a2CameraFrame)
                        + " 帧没更新 ⇒ 改回「由 view 反解」");
            }
            a2CameraValid = false;
            return false;
        }
        return true;
    }

    private static String a2LoaderName(ClassLoader cl) {
        return (cl == null) ? "bootstrap" : cl.getClass().getName();
    }

    private static String a2GetterText(String name) {
        return (name == null) ? "无" : name + "()";
    }

    /* ------------------------------------------------------------------ 采样 */

    private static void a2Capture(int slot, Object matrix) {
        if (matrix == null) {
            return;
        }
        float[] dst = (slot == SLOT_PROJ) ? a2Proj : a2View;
        float[] got = a2ReadMatrix16(matrix);
        if (got == null) {
            boolean warned = (slot == SLOT_PROJ) ? a2ProjShapeWarned : a2ViewShapeWarned;
            if (!warned) {
                if (slot == SLOT_PROJ) {
                    a2ProjShapeWarned = true;
                } else {
                    a2ViewShapeWarned = true;
                }
                System.out.println("[A2-SHADER-BRIDGE] " + (slot == SLOT_PROJ ? "投影" : "视图")
                        + "矩阵读不出 16 个 float（" + a2Describe(matrix) + "）⇒ 本次采样丢弃");
            }
            return;
        }
        System.arraycopy(got, 0, dst, 0, 16);
        a2Flags |= (slot == SLOT_PROJ) ? FLAG_PROJ : FLAG_VIEW;
        if (slot == SLOT_VIEW) {
            a2Flags |= FLAG_CAMERA_FROM_VIEW;
        }
        if (!a2FrameHookSeen) {
            a2Publish();   // 没有 flipFrame 钩子的版本：采样即发布
        }
    }

    /** 16 个 float = 一个 4x4 列主序矩阵；读不出就返回 null（绝不返回全零假数据）。 */
    private static float[] a2ReadMatrix16(Object m) {
        FloatShape shape = a2ShapeOf(m.getClass(), 16);
        if (shape == null) {
            return null;
        }
        float[] out = new float[16];
        if (!shape.read(m, out)) {
            return null;
        }
        float sum = 0.0f;
        for (int i = 0; i < 16; i++) {
            sum += Math.abs(out[i]);
        }
        // 全零不是合法矩阵（真矩阵至少有一个非零），说明读到的是错对象 ⇒ 丢弃。
        return (sum > 1.0e-9f) ? out : null;
    }

    private static float[] a2ReadVector3(Object v) {
        if (v == null) {
            return null;
        }
        FloatShape shape = a2ShapeOf(v.getClass(), 3);
        if (shape == null) {
            return null;
        }
        float[] out = new float[3];
        return shape.read(v, out) ? out : null;
    }

    /**
     * 从 {@code view} 反解相机世界坐标（不需要任何 MC 反射）。
     *
     * <p>view = R·T(-cam)：列主序数组里 m[12..14] 是平移 t = -R·cam，
     * 于是 cam = -R<sup>T</sup>·t，展开即
     * cam[i] = -(m[i*4+0]*t.x + m[i*4+1]*t.y + m[i*4+2]*t.z)。
     */
    private static void a2CameraFromView(float[] v, float[] out3) {
        float tx = v[12];
        float ty = v[13];
        float tz = v[14];
        out3[0] = -(v[0] * tx + v[1] * ty + v[2] * tz);
        out3[1] = -(v[4] * tx + v[5] * ty + v[6] * tz);
        out3[2] = -(v[8] * tx + v[9] * ty + v[10] * tz);
    }

    /* ------------------------------------------------------------------ 时间 */

    /**
     * 游戏时间（刻）。
     *
     * <p>★为什么是估算★ 真实值在 {@code Level.getGameTime()} 上，而 1.16.5 与 26.x 的
     * {@code net.minecraft.*} 全被混淆（方法名不可按名反射），按名拿不到。这里用桥自己的
     * 单调时钟按 20 TPS 折算，并把 {@link #FLAG_TICKS_ESTIMATED} 置位，让 native 侧知道
     * 这个值只能用来算**增量**（昼夜进度请以 sun 为准，那是真实值）。
     */
    private static float a2TicksEstimated() {
        long elapsed = System.nanoTime() - A2_START_NANOS;
        return (float) (elapsed / 1.0e9 * 20.0);
    }

    /** 拿不到光照方向时，用（估算的）游戏时间推一个合理的太阳方向 —— 明确是近似值。 */
    private static void a2SunFromTicks() {
        float ticks = a2TicksEstimated();
        double day = (ticks % 24000.0f) / 24000.0;
        double theta = day * Math.PI * 2.0;
        float x = (float) Math.cos(theta);
        float y = (float) Math.sin(theta);
        float z = 0.35f;
        float len = (float) Math.sqrt(x * x + y * y + z * z);
        a2Sun[0] = x / len;
        a2Sun[1] = y / len;
        a2Sun[2] = z / len;
        a2Flags |= FLAG_SUN | FLAG_TICKS_ESTIMATED;
        if (!a2SunFallbackWarned) {
            a2SunFallbackWarned = true;
            System.out.println("[A2-SHADER-BRIDGE] 太阳方向取「游戏时间近似值」（约 x="
                    + a2Fmt(a2Sun[0]) + " y=" + a2Fmt(a2Sun[1]) + " z=" + a2Fmt(a2Sun[2])
                    + "）；这是近似，不是 MC 的光照方向");
        }
        if (!a2FrameHookSeen) {
            a2Publish();
        }
    }

    /* ------------------------------------------------------------------ 发布（mmap + seqlock） */

    private static void a2Publish() {
        MappedByteBuffer b = a2EnsureMapped();
        if (b == null) {
            return;
        }
        float ticks = a2TicksEstimated();
        // ★v1 恒定：ticks 来自桥自己的单调时钟按 20 TPS 折算（真实刻数在混淆的 Level 上，本步拿不到）
        //   ⇒ FLAG_TICKS_ESTIMATED 恒置位，native 侧据此只把 time 当增量用。
        int flags = a2Flags | FLAG_TICKS_ESTIMATED;
        float[] cam;
        if (a2CameraValid && a2Frame - a2CameraFrame <= CAMERA_STALE_FRAMES) {
            // 显式来源（CameraRenderState.pos）：这是 MC 自己的相机坐标，不是反解出来的。
            cam = a2Camera;
            flags &= ~FLAG_CAMERA_FROM_VIEW;
        } else {
            cam = new float[3];
            if ((a2Flags & FLAG_VIEW) != 0) {
                a2CameraFromView(a2View, cam);
            }
        }
        // 载荷摊平成 39 个 float（顺序 = view16 / proj16 / cam3 / sun3 / ticks），
        // 与 Swift 侧 a2_shader_inputs_get 的输出顺序、以及校验和的计算顺序完全一致。
        float[] payload = new float[39];
        System.arraycopy(a2View, 0, payload, 0, 16);
        System.arraycopy(a2Proj, 0, payload, 16, 16);
        payload[32] = cam[0];
        payload[33] = cam[1];
        payload[34] = cam[2];
        payload[35] = a2Sun[0];
        payload[36] = a2Sun[1];
        payload[37] = a2Sun[2];
        payload[38] = ticks;
        int checksum = a2Checksum(payload);
        // seqlock：序号变奇数 ⇒ 正在写；写完变回偶数。读者用「读前读后序号相同」判断有没有撕裂。
        int seq = a2Seq + 1;
        b.putInt(OFF_SEQ, seq);
        b.putInt(OFF_FLAGS, flags);
        for (int i = 0; i < 16; i++) {
            b.putFloat(OFF_VIEW + i * 4, payload[i]);
            b.putFloat(OFF_PROJ + i * 4, payload[16 + i]);
        }
        for (int i = 0; i < 3; i++) {
            b.putFloat(OFF_CAMERA + i * 4, payload[32 + i]);
            b.putFloat(OFF_SUN + i * 4, payload[35 + i]);
        }
        b.putFloat(OFF_TICKS, payload[38]);
        // ★校验和最后写★：不管 ARM 的 store-store 重排怎么来，读者只要拿到的载荷与校验和对不上
        //   就丢弃重读（宁可多读一帧，也不把撕裂矩阵交给光影）。
        b.putInt(OFF_CHECKSUM, checksum);
        b.putInt(OFF_FRAME, a2Frame);
        a2Seq = seq + 1;
        b.putInt(OFF_SEQ, a2Seq);
    }

    /// 载荷校验和（39 个 float 的位模式，sum = sum*31 + bits；与 Swift 侧同一算式）。
    static int a2Checksum(float[] payload) {
        int sum = 0;
        for (int i = 0; i < payload.length; i++) {
            sum = sum * 31 + Float.floatToIntBits(payload[i]);
        }
        return sum;
    }

    private static synchronized MappedByteBuffer a2EnsureMapped() {
        if (a2Map != null) {
            return a2Map;
        }
        if (a2MapFailed) {
            return null;
        }
        try {
            File f = a2ResolveFile();
            File dir = f.getParentFile();
            if (dir != null && !dir.isDirectory() && !dir.mkdirs()) {
                throw new java.io.IOException("无法创建目录 " + dir);
            }
            RandomAccessFile raf = new RandomAccessFile(f, "rw");
            if (raf.length() < FILE_BYTES) {
                raf.setLength(FILE_BYTES);
            }
            FileChannel ch = raf.getChannel();
            MappedByteBuffer m = ch.map(FileChannel.MapMode.READ_WRITE, 0, FILE_BYTES);
            // ★必须显式小端★：MappedByteBuffer 默认 BIG_ENDIAN，Swift 侧按主机序（arm64 小端）读。
            m.order(ByteOrder.LITTLE_ENDIAN);
            m.putInt(OFF_MAGIC, MAGIC);
            m.putInt(OFF_VERSION, VERSION);
            m.putInt(OFF_SEQ, 0);
            m.putInt(OFF_FLAGS, 0);
            a2MapHolder = raf;
            a2Map = m;
            System.out.println("[A2-SHADER-BRIDGE] 共享区就绪 " + f.getAbsolutePath()
                    + "（" + FILE_BYTES + " B, magic=A2SI, version=" + VERSION + "）");
            return m;
        } catch (Throwable t) {
            a2MapFailed = true;
            System.out.println("[A2-SHADER-BRIDGE] 共享区建立失败 ⇒ 本进程不导出（渲染/启动不受影响）：" + t);
            return null;
        }
    }

    /**
     * 共享区路径。优先级：{@code -Da2.shader.inputs}（启动器下发，生产路径）
     * → 环境变量 {@code A2_SHADER_INPUTS} → {@code user.home/Documents/a2_shader_inputs.bin}
     * → 当前目录同名文件（兜底）。
     *
     * <p>native 侧默认值必须与这里一致：{@code NSSearchPathForDirectoriesInDomains(
     * NSDocumentDirectory)/a2_shader_inputs.bin}；也可用 {@code a2_shader_inputs_attach(path)} 显式指定。
     */
    private static File a2ResolveFile() {
        String p = System.getProperty(PROP_PATH);
        if (p != null && p.length() > 0) {
            return new File(p);
        }
        String env = System.getenv(ENV_PATH);
        if (env != null && env.length() > 0) {
            return new File(env);
        }
        String home = System.getProperty("user.home");
        if (home != null && home.length() > 0) {
            return new File(new File(home, "Documents"), "a2_shader_inputs.bin");
        }
        return new File("a2_shader_inputs.bin");
    }

    /* ------------------------------------------------------------------ 反射取 float（不依赖混淆后的字段名） */

    /** 一个类「怎么读出 n 个 float」的方案：单个 float[n] 字段，或 n 个 float 字段（声明顺序）。 */
    private static final class FloatShape {
        private final Field arrayField;
        private final Field[] fields;

        FloatShape(Field arrayField, Field[] fields) {
            this.arrayField = arrayField;
            this.fields = fields;
        }

        boolean read(Object o, float[] out) {
            try {
                if (arrayField != null) {
                    float[] src = (float[]) arrayField.get(o);
                    if (src == null || src.length < out.length) {
                        return false;
                    }
                    System.arraycopy(src, 0, out, 0, out.length);
                    return true;
                }
                for (int i = 0; i < out.length; i++) {
                    out[i] = fields[i].getFloat(o);
                }
                return true;
            } catch (Throwable t) {
                return false;
            }
        }
    }

    private static FloatShape a2ShapeOf(Class<?> c, int count) {
        String key = c.getName() + "#" + count;
        FloatShape cached = a2Shapes.get(key);
        if (cached != null) {
            return cached;
        }
        if (a2ShapeMisses.containsKey(key)) {
            return null;
        }
        FloatShape shape = a2BuildShape(c, count);
        if (shape == null) {
            a2ShapeMisses.put(key, Boolean.TRUE);
        } else {
            a2Shapes.put(key, shape);
        }
        return shape;
    }

    /**
     * 定形状：优先「单个 float[] 字段」，否则「恰好 count 个 float 实例字段，按声明顺序」。
     *
     * <p>1.16.5 的 {@code com.mojang.math.Matrix4f} 落盘成默认包的 {@code b}，字段是
     * {@code protected float a..p}（本次交付附 javap 取证）；现代 {@code org.joml.Matrix4f}
     * 是 {@code public float m00,m01,…} 16 个。两者声明顺序都等于列主序 upload 顺序，
     * 所以「按声明顺序读」对上是可用的。数量对不上就返回 null（不猜）。
     */
    private static FloatShape a2BuildShape(Class<?> c, int count) {
        try {
            Field[] all = c.getDeclaredFields();
            Field arrayField = null;
            java.util.List<Field> floats = new java.util.ArrayList<Field>();
            for (Field f : all) {
                if (Modifier.isStatic(f.getModifiers())) {
                    continue;
                }
                if (f.getType() == float[].class && arrayField == null) {
                    arrayField = f;
                } else if (f.getType() == float.class) {
                    floats.add(f);
                }
            }
            if (arrayField != null) {
                arrayField.setAccessible(true);
                return new FloatShape(arrayField, null);   // 长度在 read() 里校验
            }
            if (count == 16) {
                // ★优先按 JOML 的字段名读★：java.lang.reflect 的字段顺序**没有规范保证**
                //   （HotSpot 通常按声明序返回，别的实现可以不同）。JOML 的 m00..m33 是公开
                //   API 的一部分（m<列><行>），按名字读 m00,m01,… 得到的就是列主序，
                //   与 native 侧 a2_shader_info 的期望顺序、与 glLoadMatrixf 的上传顺序一致。
                Field[] byName = new Field[16];
                boolean named = true;
                for (int i = 0; i < 16 && named; i++) {
                    try {
                        Field f = c.getDeclaredField(JOML_M4F_NAMES[i]);
                        if (f.getType() != float.class || Modifier.isStatic(f.getModifiers())) {
                            named = false;
                        } else {
                            f.setAccessible(true);
                            byName[i] = f;
                        }
                    } catch (Throwable ignored) {
                        named = false;
                    }
                }
                if (named) {
                    return new FloatShape(null, byName);
                }
            }
            if (floats.size() == count) {
                Field[] arr = new Field[count];
                for (int i = 0; i < count; i++) {
                    Field f = floats.get(i);
                    f.setAccessible(true);
                    arr[i] = f;
                }
                return new FloatShape(null, arr);
            }
            return null;
        } catch (Throwable t) {
            return null;
        }
    }

    /* ------------------------------------------------------------------ 渲染状态对象取 proj / 相机 */

    /** 渲染状态对象的取值形状（缓存，一帧只解析一次）。 */
    private static final class M4fFieldShape {
        final Field projField;
        final Field viewField;
        final Field posField;
        final Field posX;
        final Field posY;
        final Field posZ;

        M4fFieldShape(Field projField, Field viewField,
                      Field posField, Field posX, Field posY, Field posZ) {
            this.projField = projField;
            this.viewField = viewField;
            this.posField = posField;
            this.posX = posX;
            this.posY = posY;
            this.posZ = posZ;
        }

        /** 日志用：说清「哪个字段被当成了 proj / view / pos」（没有就是「无」）。 */
        @Override
        public String toString() {
            return "proj=" + (projField == null ? "无" : projField.getName())
                    + " view=" + (viewField == null ? "无" : viewField.getName())
                    + " pos=" + (posField == null ? "无" : posField.getName());
        }
    }

    private static final Map<String, M4fFieldShape> a2M4fShapes =
            new ConcurrentHashMap<String, M4fFieldShape>();
    private static final Map<String, Boolean> a2M4fMisses = new ConcurrentHashMap<String, Boolean>();

    private static M4fFieldShape a2M4fShapeOf(Class<?> c) {
        String key = c.getName();
        M4fFieldShape s = a2M4fShapes.get(key);
        if (s != null) {
            return s;
        }
        if (a2M4fMisses.containsKey(key)) {
            return null;
        }
        s = a2BuildM4fShape(c);
        if (s == null) {
            a2M4fMisses.put(key, Boolean.TRUE);
        } else {
            a2M4fShapes.put(key, s);
        }
        return s;
    }

    /**
     * 定形状：**按字段类型**挑，名字只做「proj / view / pos」这三个语义提示（防止把
     * 别的 Matrix4f 字段当投影）。一个都对不上就返回 null（调用方据此保持原来源，不编数据）。
     */
    private static M4fFieldShape a2BuildM4fShape(Class<?> c) {
        try {
            Field proj = null;
            Field view = null;
            Field pos = null;
            Field[] fs = c.getDeclaredFields();
            for (int i = 0; i < fs.length; i++) {
                Field f = fs[i];
                if (Modifier.isStatic(f.getModifiers())) {
                    continue;
                }
                String tn = f.getType().getSimpleName();
                String fn = f.getName().toLowerCase(java.util.Locale.US);
                if ("Matrix4f".equals(tn) || "Matrix4fc".equals(tn)) {
                    if (proj == null && fn.indexOf("proj") >= 0) {
                        proj = f;
                    } else if (view == null && (fn.indexOf("view") >= 0 || fn.indexOf("pose") >= 0)) {
                        view = f;
                    }
                } else if (pos == null && (fn.indexOf("pos") >= 0 || fn.indexOf("eye") >= 0)) {
                    Field x = a2NumberField(f.getType(), "x");
                    Field y = a2NumberField(f.getType(), "y");
                    Field z = a2NumberField(f.getType(), "z");
                    if (x != null && y != null && z != null) {
                        pos = f;
                    }
                }
            }
            if (proj == null && view == null && pos == null) {
                return null;
            }
            if (proj != null) {
                proj.setAccessible(true);
            }
            if (view != null) {
                view.setAccessible(true);
            }
            Field px = null;
            Field py = null;
            Field pz = null;
            if (pos != null) {
                pos.setAccessible(true);
                px = a2NumberField(pos.getType(), "x");
                py = a2NumberField(pos.getType(), "y");
                pz = a2NumberField(pos.getType(), "z");
                px.setAccessible(true);
                py.setAccessible(true);
                pz.setAccessible(true);
            }
            return new M4fFieldShape(proj, view, pos, px, py, pz);
        } catch (Throwable t) {
            System.out.println("[A2-SHADER-BRIDGE] 解析渲染状态 " + c.getName() + " 的字段失败：" + t);
            return null;
        }
    }

    /** 一个 double/float 数字字段（含 record 风格的公开字段）；不是数字类型就返回 null。 */
    private static Field a2NumberField(Class<?> c, String name) {
        Field f = null;
        try {
            f = c.getField(name);
        } catch (Throwable ignored) {
            try {
                f = c.getDeclaredField(name);
            } catch (Throwable ignoredToo) {
                return null;
            }
        }
        Class<?> t = f.getType();
        if (t != double.class && t != float.class) {
            return null;
        }
        return f;
    }

    /** 读 16 个 float（列主序）：成功拷进 dst 并返回 true；读不到返回 false（不写半截数据）。 */
    private static boolean a2ReadM4f(Field f, Object owner, float[] dst) {
        try {
            float[] got = a2ReadMatrix16(f.get(owner));
            if (got == null) {
                return false;
            }
            System.arraycopy(got, 0, dst, 0, 16);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    /** 读相机世界坐标（x/y/z 都是 double 或 float）。 */
    private static float[] a2ReadVec3(M4fFieldShape shape, Object state) {
        try {
            Object v = shape.posField.get(state);
            if (v == null) {
                return null;
            }
            float[] out = new float[3];
            out[0] = a2Number(shape.posX, v);
            out[1] = a2Number(shape.posY, v);
            out[2] = a2Number(shape.posZ, v);
            return out;
        } catch (Throwable t) {
            return null;
        }
    }

    private static float a2Number(Field f, Object owner) throws IllegalAccessException {
        return (f.getType() == double.class) ? (float) f.getDouble(owner) : f.getFloat(owner);
    }

    /* ------------------------------------------------------------------ 小工具 */

    private static String a2Describe(Object o) {
        return (o == null) ? "null" : o.getClass().getName();
    }

    private static String a2Fmt(float f) {
        return String.format(java.util.Locale.US, "%.3f", Float.valueOf(f));
    }

    /**
     * 矩阵指纹（列主序下标）：m00=0、m11=5、m22=10、<b>m23=11</b>、m32=14、m33=15。
     *
     * <p>为什么挑这几个：标准 OpenGL 透视投影的 <b>m23 恒为 −1</b>（矩阵第 3 行第 2 列），
     * m00 = 1/(tan(fov/2)·aspect)、m11 = 1/tan(fov/2)、m22 = −(far+near)/(far−near)。
     * 真机上只要看到 m23≈−1、m33≈0、m22 是负数，就能确定拿到了**真的透视投影**，
     * 而不是单位矩阵或从 view 反解出来的东西（单位矩阵是 m23=0、m33=1）。
     */
    private static String a2M4Fingerprint(float[] m) {
        return String.format(java.util.Locale.US,
                "[m00=%.4f m11=%.4f m22=%.4f m23=%.4f m32=%.4f m33=%.4f]",
                Float.valueOf(m[0]), Float.valueOf(m[5]), Float.valueOf(m[10]),
                Float.valueOf(m[11]), Float.valueOf(m[14]), Float.valueOf(m[15]));
    }

    /** 三维向量指纹（相机坐标 / 太阳方向用）。 */
    private static String a2VecFingerprint(float[] v) {
        return String.format(java.util.Locale.US, "(%.2f, %.2f, %.2f)",
                Float.valueOf(v[0]), Float.valueOf(v[1]), Float.valueOf(v[2]));
    }
}

package a2;

import java.lang.instrument.ClassFileTransformer;
import java.lang.instrument.Instrumentation;
import java.security.ProtectionDomain;
import java.util.HashSet;
import java.util.Set;

import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.Label;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.Type;

/**
 * Air2 iOS 兼容 javaagent —— 清掉 MC 里所有走 macOS AppKit 的方法体。
 *
 * 真机根因（1.20.1 → lastlog-111，1.19.2 → lastlog-131）：
 *   MC 在「Initializing game」阶段会调 macOS 专属路径
 *   （vanilla 的 MacosUtil.disableCloseWindowMenuItem、应用图标设置等），
 *   它们最终走 ca.weblite.objc.RuntimeUtils.&lt;clinit&gt; → System.load(libjcocoa*.dylib)，
 *   iOS 上 dlopen 到的是 macOS Mach-O，必然失败并中断启动。
 *
 * ★为什么不再按混淆名逐个修★
 *   1.20.1 是 ehg，1.19.2 是 dzm；每个版本的混淆名都不同，硬编码等于每次都补一个。
 *   现在改为【通用规则 C】：扫描每个类，凡是方法体里调用了
 *     ca/weblite/objc/**、com/apple/eawt/**、com/sun/jna/platform/mac/**
 *   的方法，一律把方法体替换成「返回默认值」（void → RETURN，基本类型 → 0，
 *   引用类型 → null）。构造函数 &lt;init&gt; / 静态块 &lt;clinit&gt; 不动
 *   （置空会留下未初始化对象 ⇒ VerifyError）。
 *
 * 规则 A（ehg 精确置空）与规则 B（NarratorMac 定义失败）保留：
 *   A 是已知的 1.20.1 两个方法，语义明确；B 让 MC 自己降级到 Narrator.EMPTY。
 */
public final class A2IosCompatAgent implements ClassFileTransformer {

    /** 规则 A：1.20.1 的 ehg 两个 macOS 方法（菜单 / 应用图标）。 */
    private static final String TARGET_CLASS = "ehg";
    private static final String RENDERSYSTEM_CLASS = "com/mojang/blaze3d/systems/RenderSystem";
    private static final String VERTEX_UPLOADER_CLASS = "com/mojang/blaze3d/vertex/BufferUploader";
    private static final String TARGET_METHOD = "a";
    private static final String[] TARGET_DESCS = { "(J)V", "(Lakp;)V" };

    /** 规则 B：MC 的 macOS 朗读器实现。 */
    private static final String NARRATORMAC_CLASS = "com/mojang/text2speech/NarratorMac";
    /// ★2026-11-07 真机 lastlog-209★ MC 1.12.2 用的是 NarratorOSX（macOS 版）：
    ///   Narrator.getNarrator → NarratorOSX.<init> → ca.weblite.objc.NSObject → JNA
    ///   ⇒ JNA 版本冲突（jar 5.1.0 vs 包内原生 6.1.6）⇒ Error 直接终止启动。
    ///   与 NarratorMac 同样处理：类正常加载，但不碰 AppKit/JNA。
    private static final String NARRATOROSX_CLASS = "com/mojang/text2speech/NarratorOSX";
    /// ★2026-11-07 lastlog-210★ 只把 NarratorOSX 置空不够：构造函数必须调 super()，
    ///   super 又走 NSObject → JNA ⇒ 版本冲突照样发生。
    ///   ⇒ 在**工厂**处拦截：Narrator.getNarrator() 直接返回 null（MC 对 null 旁白有判空）。
    private static final String NARRATOR_CLASS = "com/mojang/text2speech/Narrator";
    /** 规则 D：LWJGL 原生库哈希校验。 */
    private static final String GL11C_CLASS = "org/lwjgl/opengl/GL11C";

    private static final String LWJGL_LIBRARY_CLASS = "org/lwjgl/system/Library";
    /** 规则 F：★[A2-GL2-PROBE] 固定管线入口绑定取证★（GL11 的 <clinit> 末尾插一条探针调用）。 */
    private static final String GL11_CLASS = "org/lwjgl/opengl/GL11";

    /// ★规则 L：[A2-SHADER-BRIDGE]★ 每帧导出的宿主类（矩阵/太阳/时间的 Java 端）。
    ///   注入目标固定是 {@link #RENDERSYSTEM_CLASS}（RenderSystem 在 1.16.5 与 26.x 都保留原名）。
    ///   ★26.2 起换打法★ 不再按写死的方法名找注入点（26.2 把 getModelViewMatrix 改成了
    ///   getModelViewMatrixCopy，并且删掉了 flipFrame / setProjectionMatrix(Matrix4f) ⇒ 旧表全落空），
    ///   改为：① 在这一类里按名字优先级挑一个「每帧必调」的 public static void 方法挂
    ///   HOOK_RS_FRAME（bindRenderSystem + publishFromRenderSystem），矩阵由桥用反射按**返回类型**
    ///   从 getter 取；② 旧的逐帧钩子表（{@link #a2HookKindFor}）继续保留 —— 新路径一个 getter
    ///   都找不到时（1.16.5 一类老版本）它就是唯一活路。
    private static final String SHADER_BRIDGE_OWNER = "a2/A2ShaderBridge";

    /** 规则 L 的注入形态（与 {@link #a2HookKindFor} 的返回值对应）。 */
    private static final int HOOK_PROJ_ARG0 = 1;    // 方法头：ALOAD 0 + onProjectionMatrix(Object)
    private static final int HOOK_VIEW_ARG0 = 2;    // 方法头：ALOAD 0 + onViewModelMatrix(Object)
    private static final int HOOK_VIEW_RETURN = 3;  // 每条 ARETURN 前：DUP + onModelViewMatrixReturned(Object)
    private static final int HOOK_SUN_ARGS = 4;     // 方法头：ALOAD 0,1 + onLevelDiffuseLighting(Object,Object)
    private static final int HOOK_FRAME = 5;        // 方法头：onFrameFlip()
    /// ★新路径★ 方法头：LDC 宿主.class + bindRenderSystem(Class) + publishFromRenderSystem()。
    ///   矩阵从 RenderSystem 的 getter 反射取，**不写死任何方法名**（26.2 上旧钩子全挂不上）。
    private static final int HOOK_RS_FRAME = 6;
    /// ★新路径★ 实例方法每条 RETURN 前：ALOAD 1 + onCameraState(Object)（相机渲染状态对象）。
    private static final int HOOK_CAMERA_STATE = 7;
    /// ★新路径 2★ 字段使用点：`GETFIELD CameraRenderState.projectionMatrix` 之前
    ///   DUP + onCameraStateUse(Object)（栈顶就是状态对象本身）。
    ///   为什么再加这一个点：extractRenderState 的 RETURN 前拿到的是「生产者刚写完」的对象，
    ///   而这里拿到的是「消费者马上要用」的那一刻 —— 两者都命中说明数据链路完整；
    ///   若只有后者命中，说明 extractRenderState 的钩子没被执行（日志会立刻分得清）。
    private static final int HOOK_CAMERA_STATE_USE = 8;

    /** 26.x 的相机渲染状态类（proj / 相机位置的宿主）。按**类型描述符**认，不按混淆名。 */
    private static final String CAMERA_STATE_OWNER =
            "net/minecraft/client/renderer/state/level/CameraRenderState";

    /**
     * 只在**真的读** CameraRenderState 投影矩阵的类上挂「字段使用点」钩子。
     *
     * <p>全量扫每个类太贵（client.jar 3 万多类）。这份名单是 26.2 真 client.jar 用 ASM 静态扫出来的
     * （扫 `GETFIELD CameraRenderState.projectionMatrix`）：生产者是 Camera.extractRenderState，
     * 消费者只有 GameRenderer.renderLevel 一处。LevelRenderer 只读 viewRotationMatrix / pos，
     * 不读 projectionMatrix，所以不在名单里。
     */
    private static final String[] CAMERA_STATE_CONSUMERS = {
        "net/minecraft/client/renderer/GameRenderer",
    };

    /**
     * 「每帧必调」的方法名优先级表（全部按名字认；一个都没有时退到 {@link #FRAME_FALLBACK_MAX} 个
     * public static void 兜底）。26.2 的 RenderSystem 实测只有 pollEvents() 命中 —— 它在
     * {@code Minecraft.runGameLoop} 里每帧调用一次，正是我们要的收尾点。
     */
    private static final String[] FRAME_HOOK_NAMES = {
        "clear",             // 1.17–1.21 的每帧清屏入口（clear(int,int,boolean) / clear(Minecraft)）
        "flipFrame",         // 1.15–1.21 的每帧收尾（flipFrame(long)）
        "pollEvents",        // 26.x 仍有：每帧轮询 GL 事件（Minecraft.runGameLoop 调用）
        "executePendingTasks",
        "setupDefaultState",
    };

    /** 一个认得的每帧入口都没有时，最多挂几个 public static void 方法（配合桥侧 2 ms 节流）。 */
    private static final int FRAME_FALLBACK_MAX = 4;

    /**
     * 内置 ASM 能读的最高 class 文件版本（major）。ASM 9.11 支持到 Java 26（major 70）。
     * ★这条闸门是 26.2 那次「钩子注入失败：IllegalArgumentException」的真正原因★：
     * 26.2 的 client.jar 是 major 69（Java 25），旧的 ASM 9.7 上限是 major 67，
     * ClassReader 在**读类文件头**时就抛 Unsupported class file major version 69，
     * 连方法名都没机会比较 —— 与「方法名改了」无关。
     */
    private static final int A2_ASM_MAX_MAJOR = 70;

    /** 规则 M 的宿主：26.x 的相机（每帧 extractRenderState 把 proj / 相机位置写进渲染状态）。 */
    private static final String CAMERA_CLASS = "net/minecraft/client/Camera";
    /** 26.x 的相机渲染状态类描述符片段（按「参数类型」匹配，不按方法名匹配）。 */
    private static final String CAMERA_STATE_ARG =
            "Lnet/minecraft/client/renderer/state/level/CameraRenderState;";

    /** ★[A2-ANALOG]★ 26.x 的键盘输入类；tick() 里写 moveVector，是模拟轴的唯一注入点。 */
    private static final String ANALOG_KEYBOARD_CLASS = "net/minecraft/client/player/KeyboardInput";

    /** 规则 C：只要方法体碰了这些包，就判定为 macOS 专属实现。 */
    private static final String[] FORBIDDEN_OWNER_PREFIXES = {
        "ca/weblite/objc/",
        "com/apple/eawt/",
        "com/sun/jna/platform/mac/",
    };

    /// ★2026-11-07★ 真机 1.20.1 证据：agent 往 GL11.<clinit> 插的探针调用
    ///   a2/A2Gl2Probe 在游戏侧类加载器里找不到（NoClassDefFoundError）⇒ GL11 初始化失败。
    ///   这里把 agent 自己的 jar 追加到系统类加载器搜索路径，让 a2.* 可被解析。
    private static void a2AppendSelfToSystemSearch(Instrumentation inst) {
        try {
            java.security.CodeSource cs = A2IosCompatAgent.class.getProtectionDomain().getCodeSource();
            if (cs == null || cs.getLocation() == null) {
                System.out.println("[A2IOS-AGENT] agent jar 路径未知 ⇒ 跳过类路径追加");
                return;
            }
            java.io.File f = new java.io.File(cs.getLocation().toURI());
            inst.appendToSystemClassLoaderSearch(new java.util.jar.JarFile(f));
            System.out.println("[A2IOS-AGENT] 已把 agent jar 追加进系统类加载器：" + f.getName());
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] 类路径追加失败（不影响启动）：" + t);
        }
    }

    /// GL2 探针/改写只在启动器真正启用自研 GL2 层（≤1.12）时才有意义；
    /// 其它版本注入会污染 GL11 初始化（1.17+ 的崩溃就是这么来的）。
    private static final boolean A2_GL2_ON = "1".equals(System.getProperty("a2.gl2.shim"));

    /// 「class 文件 major 超出内置 ASM 上限」只报一次（每个类都报会刷满日志）。
    private static boolean a2MajorWarned;

    /// ★2026-11-08★ MC 版本决定 Narrator 怎么处理：
    ///   1.17+ 调用方对 getNarrator() 的 null 有防御 ⇒ 可以返回 null；
    ///   1.16 及更早没防御（1.16.5 实测：NPE this.d is null）⇒ 不能拦，让它正常创建，
    ///   而 macOS 实现类已由本 agent 改成惰性空实现。
    /// 原始版本字符串：必须能区分「MC 1.0」与「-Da2.mc.version 缺失」——
    /// 两者的 minor 都是 0，旧闸门把 1.0 误判成“老启动 jar” ⇒ 把 1.0 的雾调用全置空。
    private static final String A2_MC_VERSION = System.getProperty("a2.mc.version");
    private static final int A2_MC_MINOR = a2ParseMinor(A2_MC_VERSION);

    private static int a2ParseMinor(String v) {
        if (v == null) return 0;
        try {
            String[] parts = v.split("[.]");
            if (parts.length >= 2 && "1".equals(parts[0])) return Integer.parseInt(parts[1]);
        } catch (Throwable ignored) { }
        return 0;
    }

    public static void premain(String args, Instrumentation inst) {
        a2AppendSelfToSystemSearch(inst);
        inst.addTransformer(new A2IosCompatAgent());
        // ★[A2-SHADER-BRIDGE] 启动期探测★ 把 RenderSystem 里「0 参 + 返回 Matrix4f」的 public static
        //   getter 与 Matrix4fStack（方法 / 静态字段）列出来。premain 时游戏 jar 通常还没进任何
        //   类加载器 ⇒ 这一句多半只会打印「等首次帧钩子时再扫」；一旦能看到就当场打候选清单。
        A2ShaderBridge.scanRenderSystemGetters();
        System.out.println("[A2IOS-AGENT] 就位（GL2 注入=" + (A2_GL2_ON ? "开" : "关") + "）");
    }

    /// ★2026-11-07 加固★ 真机 1.19.2 曾出现 ClassFormatError: Truncated class file /
    ///   VerifyError: Bad <init> method call —— 都是本 agent 产出的字节不合法。
    ///   现在：任何异常只记日志并返回 null（等于不转换）；产出前用 ASM 复解析一次，
    ///   解析不过同样丢弃。宁可少改，也绝不把坏字节交给 JVM。
    public byte[] transform(ClassLoader loader, String className, Class<?> classBeingRedefined,
                            ProtectionDomain protectionDomain, byte[] classfileBuffer) {
        try {
            byte[] out = transformImpl(loader, className, classBeingRedefined, protectionDomain, classfileBuffer);
            if (out != null && !a2VerifyClass(out)) {
                System.out.println("[A2IOS-AGENT] 跳过 " + className + "：改写结果不合法（已丢弃）");
                return null;
            }
            return out;
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] 跳过 " + className + "：" + t);
            return null;
        }
    }

    private static boolean a2VerifyClass(byte[] bytes) {
        try {
            new ClassReader(bytes).getClassName();
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    private byte[] transformImpl(ClassLoader loader, String className, Class<?> classBeingRedefined,
                                 ProtectionDomain protectionDomain, byte[] classfileBuffer) {
        if (className == null) {
            return null;
        }
        // ★class 文件版本闸门★（26.2 的「钩子注入失败」根因）
        //   内置 ASM 只认到 major A2_ASM_MAX_MAJOR；更高的版本在 ClassReader 建对象时就抛
        //   IllegalArgumentException（消息是 Unsupported class file major version NN），
        //   任何规则都跑不了。这里先判、先报具体数字，别让它伪装成「某条规则失败」。
        int major = a2ClassMajor(classfileBuffer);
        if (major > A2_ASM_MAX_MAJOR) {
            if (!a2MajorWarned) {
                a2MajorWarned = true;
                System.out.println("[A2IOS-AGENT] class 文件 major " + major + " 超出内置 ASM 上限 "
                        + A2_ASM_MAX_MAJOR + " ⇒ 本进程不改写任何字节（需换更新版 ASM 的 agent jar）；"
                        + "首个命中类：" + className);
            }
            return null;
        }
        // ★[A2-ANALOG]★ 26.x：摇杆的连续轴在 KeyboardInput.tick() 写完之后覆盖 moveVector。
        //   只认 26.x 的可读类名；其它版本（混淆/intermediary）不匹配 ⇒ 不改，native 仍发 8 向键。
        if (ANALOG_KEYBOARD_CLASS.equals(className)) {
            return patchAnalogMoveVector(classfileBuffer);
        }
        // ★规则 I（2026-11-08 1.16.5 真机）★ RenderSystem.fog(...) 在 GLES 下没有
        //   固定管线入口（GL11.glFogfv 指针为空 ⇒ LWJGL Checks.check 抛 NPE）。
        //   雾只影响观感，1.13–1.16 直接置空。
        // ★规则 J（2026-11-08 真机 1.20.1 / 1.16.5 同一崩点）★
        //   `Failed to map GL buffer`：MG(DirectGLES) 的 glMapBuffer/glMapBufferRange 给不出指针
        //   ⇒ 改写成"影子缓冲 + glBufferSubData"，两个版本都绕开。
        // ★规则 K（2026-11-13 1.16.5 静态取证）★ 见 rewriteFixedFog 的注释。
        //
        // ★顺序修正★ 旧版这里是 `if (RenderSystem...) { rewriteBufferMap; return; }`，
        //   **先返回** ⇒ 同一个类上雾置空永远轮不到；反过来雾置空先返回也一样。
        //   现在两条规则串在同一份字节上依次执行，任一命中都返回合并结果。
        byte[] work = classfileBuffer;
        boolean changed = false;

        // ★规则 N（[A2-FBO]，1.16.5 + MG）★
        //   Framebuffer.blitToScreen 的客户端数组路径在 MobileGlues 里是空桩；这里只替换
        //   这一个方法：把「主 FBO 颜色纹理」交给 native 的 GLSL/VBO 上屏器。
        //   ★不启用 GL2 固定管线层★；只在 -Da2.fbo.blit=1（启动链按 1.16.5+MG 下发）时注入。
        if (a2FboBlitGate() && "deg".equals(className)) {
            byte[] fbo = rewriteFramebufferBlit(work);
            if (fbo != null) {
                work = fbo;
                changed = true;
                System.out.println("[A2-FBO] Framebuffer.blitToScreen 已接管（deg.c ⇒ a2.A2FboBlit）");
            } else {
                System.out.println("[A2IOS-AGENT] deg 未找到 c(IIZ)V（FBO 上屏规则未命中）");
            }
        }

        // 规则 I：1.13–1.16 的 RenderSystem.fog 包装层（返回 void，置空安全）。
        //   A2_MC_MINOR==0（老启动 jar 不下发 -Da2.mc.version）也尝试：方法找不到就返回 null。
        if (RENDERSYSTEM_CLASS.equals(className) && a2FogVersionGate()) {
            byte[] noFog = patchVoidMethod(work, "fog");
            if (noFog != null) {
                work = noFog;
                changed = true;
                System.out.println("[A2IOS-AGENT] RenderSystem.fog 已置空（GLES 无 glFogfv）");
            } else {
                System.out.println("[A2IOS-AGENT] RenderSystem 未找到 fog 方法（规则 I 未命中）");
            }
        }

        // 规则 K：把 org/lwjgl/opengl 的固定管线雾入口调用换成 POP2（吞掉这次调用）。
        //   1.16.5 正式版的真实调用点在混淆类 dem(GlStateManager) 里，按类名匹配不到，
        //   只能在「调用点」改。
        if (a2Rewritable(className) && a2FogVersionGate()) {
            byte[] noFixedFog = rewriteFixedFog(work);
            if (noFixedFog != null) {
                work = noFixedFog;
                changed = true;
                System.out.println("[A2IOS-AGENT] GL 固定管线雾调用已置空（glFogf/glFogfv/glFogi）：" + className);
            }
        }

        // 规则 J：缓冲映射兜底。★不再按类名白名单★：1.16.5 正式版里
        //   com/mojang/blaze3d/vertex/BufferUploader 根本不存在（只有 RenderSystem 与 GLX 保留原名），
        //   调用点被混淆 ⇒ 白名单等于永不命中。只有「真的调了 lwjgl map/unmap」的类才会被改写。
        if (a2Rewritable(className)) {
            byte[] mapped = rewriteBufferMap(work);
            if (mapped != null) {
                work = mapped;
                changed = true;
                System.out.println("[A2IOS-AGENT] GL 缓冲映射已改写为影子缓冲：" + className);
            }
        }

        // 规则 L：[A2-SHADER-BRIDGE] 每帧把 view/proj/sun/时间导出给 native。
        //   ★为什么串在这里★ RenderSystem 同时是规则 I（雾）的宿主：旧版 `return` 的顺序问题
        //   已经踩过一次（见上面「顺序修正」注释），所以本规则也只在 work 上叠加、不提前返回。
        //   注入点按「该类实际有哪些方法」选（1.16.5 与 26.x 不同），全都不存在时只打日志。
        if (RENDERSYSTEM_CLASS.equals(className)) {
            byte[] exported = patchFrameExport(work);
            if (exported != null) {
                work = exported;
                changed = true;
            }
        }

        // 规则 M：[A2-SHADER-BRIDGE] 26.x 的投影矩阵 / 相机位置。
        //   26.2 起 RenderSystem 不再对外给 CPU 侧投影矩阵（setProjectionMatrix 收到的是已经上传
        //   好的 GpuBufferSlice），proj 与相机坐标搬到了 CameraRenderState 上，由 Camera 每帧
        //   extractRenderState(...) 填。这里按**参数类型**认那个方法，在它的每条 RETURN 前把状态
        //   对象交给桥，由桥按字段类型取（不按混淆名、不按方法名写死）。
        if (CAMERA_CLASS.equals(className)) {
            byte[] cam = patchCameraRenderState(work);
            if (cam != null) {
                work = cam;
                changed = true;
            }
        }

        // 规则 M2：[A2-SHADER-BRIDGE] 「投影矩阵使用点」钩子（26.x）。
        //   M 的钩子在**生产者**（Camera.extractRenderState）末尾；M2 的钩子在**消费者**
        //   （GameRenderer / LevelRenderer 读 CameraRenderState.projectionMatrix 的那条 GETFIELD）。
        //   两处都拿得到同一个状态对象，但只有 M2 恰好落在「矩阵刚被填好、马上要上传给 GPU」的位置，
        //   而且它不依赖 extractRenderState 的方法签名 —— 26.x 换了一种填法也照样命中。
        if (a2IsCameraStateConsumer(className)) {
            byte[] use = patchCameraStateUseSite(work);
            if (use != null) {
                work = use;
                changed = true;
            }
        }
        // ★[A2-FONT-PROBE] 1.16.5 字体黑字定点诊断★
        //   BakedGlyph 混淆类名 dmz，render 描述符 (ZFFLb;Ldfq;FFFFI)V。
        //   入口记录 RGBA 并强制白色：字变白 ⇒ 顶点色/颜色路径；仍黑 ⇒ 字体纹理 RGB。
        if ((A2_MC_MINOR == 0 || A2_MC_MINOR == 16) && "dmz".equals(className)) {
            byte[] probed = patchFontProbe(work);
            if (probed != null) {
                work = probed;
                changed = true;
                System.out.println("[A2-FONT-PROBE] dmz.a 已注入（1.16.5：日志 + 强制白色）");
            } else {
                System.out.println("[A2-FONT-PROBE] dmz.a(ZFFLb;Ldfq;FFFFI)V 未命中");
            }
        }

        // ★[A2-FONT-ALPHA] 1.16.5 字体纹理改 ALPHA★
        //   现象：BakedGlyph 的 RGBA 已经是白色/正常文字色，字仍纯黑 ⇒ 字体纹理 RGB 为 0。
        //   做法：FontTexture 统一走 InternalGlFormat.INTENSITY 分支，并把该枚举的
        //   GL 值从 GL_INTENSITY(32841) 改成 GL_ALPHA(6406)。这样 gl4es 的 FPE 会把
        //   它归类为 FPE_TEX_ALPHA（只乘 alpha，RGB 保留顶点色），字应恢复白色。
        // ★[A2-FONT-SWIZZLE] 1.16.5 字体纹理 RGB 丢失★
        //   证据：BakedGlyph 的顶点色是白色，强制白色后字仍黑；ALPHA 内部格式又变成黑块。
        //   结论：RGBA 字体纹理的 alpha 正常、RGB 被后端丢成 0。
        //   修法：FontTexture 构造完（纹理已绑定）后设置 swizzle R/G/B = ALPHA，
        //   采样时 RGB 直接取字形 alpha；FPE 的 fColor *= texColor 就会得到白色字形。
        // ★[A2-FONT-ATLAS] 1.16.5 字体专用层★
        //   已证伪：顶点色是白的；强制白无效；GL_ALPHA 黑块；swizzle 调用把 JVM 崩了。
        //   现在只在字体纹理上做「整图重建」：FontTexture 构造完标记纹理 id；
        //   NativeImage 每次子图上传后，读回整张 256x256，把 alpha>0 的像素 RGB 置白，
        //   再用整图 glTexImage2D 重传。整图上传路径是 logo/按钮已经验证可用的路径。
        if ("dmx".equals(className)) {
            byte[] mark = patchFontAtlasMark(work);
            if (mark != null) {
                work = mark;
                changed = true;
                System.out.println("[A2-FONT-ATLAS] dmx.<init> 已标记字体纹理");
            } else {
                System.out.println("[A2-FONT-ATLAS] dmx.<init>(Lvk;Z)V 未命中");
            }
        }
        if ("det".equals(className)) {
            byte[] up = patchNativeUpload(work);
            if (up != null) {
                work = up;
                changed = true;
                System.out.println("[A2-FONT-ATLAS] det.b 已注入整图重建");
            }
        }

        if (changed) {
            return work;
        }

        // 规则 B：把 NarratorMac 变成「合法但空实现」的类。
        //   ★2026-11-01 真机（1.19.2, lastlog-134）★ 旧做法是返回 0xCAFEBABE 让它定义失败，
        //   1.20.1 的 Narrator.getNarrator 用 catch(Throwable) 能接住；1.19.2 只 catch Exception，
        //   ClassFormatError 直接冒到 Main.main ⇒ 启动崩。
        //   ⇒ 改成：类正常加载，但构造只调 super()、其余方法返回默认值 ⇒ 不会碰 AppKit，也不会抛 Error。
        if (NARRATOR_CLASS.equals(className) && A2_MC_MINOR >= 17) {
            byte[] patchedFactory = patchNarratorFactory(classfileBuffer);
            if (patchedFactory != null) {
                System.out.println("[A2IOS-AGENT] Narrator.getNarrator 已改为返回 null（不实例化 macOS 旁白）");
                return patchedFactory;
            }
            return null;
        }
        if (NARRATOROSX_CLASS.equals(className)) {
            byte[] patchedOsx = patchInertClass(className, classfileBuffer);
            if (patchedOsx != null) {
                System.out.println("[A2IOS-AGENT] NarratorOSX 已置为合法空实现（不碰 AppKit/JNA）");
                return patchedOsx;
            }
            return null;
        }
        if (NARRATORMAC_CLASS.equals(className)) {
            byte[] patched = patchInertClass(className, classfileBuffer);
            if (patched != null) {
                System.out.println("[A2IOS-AGENT] NarratorMac 已置为合法空实现（不碰 AppKit）");
                return patched;
            }
            return null;
        }
        // 规则 A：ehg 精确置空。
        if (TARGET_CLASS.equals(className)) {
            byte[] patched = patchEhg(classfileBuffer);
            if (patched != null) {
                return patched;
            }
        }
        // 规则 D：跳过 LWJGL 的原生库哈希校验。
        //   换过 LWJGL 二进制（我们经常换）或启动器解包后字节有差异时，
        //   org.lwjgl.system.Library.checkHash 会直接抛异常终止启动。
        //   这里把 checkHash(String,String) 方法体置空（void，无需返回值）。
        if (LWJGL_LIBRARY_CLASS.equals(className)) {
            byte[] patched = patchCheckHash(classfileBuffer);
            if (patched != null) {
                return patched;
            }
        }
        // 规则 F：★[A2-GL2-PROBE] 固定管线入口绑定取证★
        //   为什么钉 GL11：MC ≤1.12.2 的 glBegin/glEnd/glVertex3f/glColor4f/glMatrixMode/
        //   glLoadIdentity 都是 `org.lwjgl.opengl.GL11` 的 public static native
        //   （javap 实测；glDrawArrays 的 native 声明在 GL11C 上）。取证要在「类刚初始化完」
        //   这一刻做：此时 JNI 尚未绑定到我们的实现，看到的就是原路径。
        //   ★只插一条 INVOKESTATIC a2/A2Gl2Probe.run()V，不改任何原有指令★。
        if (GL11_CLASS.equals(className) && !A2_GL2_ON) {
            return null;   // 非 GL2 链路：不碰 GL11（否则探针类缺失会让 GL11 初始化失败）
        }
        if (GL11_CLASS.equals(className)) {
            byte[] patched = patchGl11Probe(classfileBuffer);
            if (patched != null) {
                return patched;
            }
            return null;   // GL11 不碰 AppKit，不必再走规则 C
        }
        // ★规则 G（2026-11-06）★ GL11C.glGetInteger 字节码级改写。
        //   真机 lastlog-200/201：无论我们怎么 RegisterNatives，MC 读到
        //   MAX_TEXTURE_SIZE 仍是 0 ⇒ 图集 0x0 ⇒ "Unable to fit"。
        //   ⇒ 直接在字节码层改写这个方法：按能力表返回，并打 pname 取证。
        if (GL11_CLASS.equals(className)) {
            // ★规则 H★ GL11.glGetInteger 是 Java 包装（内部转 GL11C），
            //   真机证明 GL11C 那条改写没被命中 ⇒ 包装层也改一份，双路径覆盖。
            byte[] patchedH = patchGl11GlobalGetInteger(classfileBuffer);
            if (patchedH != null) {
                System.out.println("[A2IOS-AGENT] GL11.glGetInteger 已按能力表改写（规则 H）");
            }
            // 规则 F 的探针仍要注入：两者都改，然后一起返回
            byte[] withProbe = patchGl11Probe(patchedH != null ? patchedH : classfileBuffer);
            if (withProbe != null) return withProbe;
            return patchedH;
        }
        if (GL11C_CLASS.equals(className) && !A2_GL2_ON) {
            return null;   // 非 GL2 链路：不碰 GL11C
        }
        if (GL11C_CLASS.equals(className)) {
            byte[] patched = patchGl11cGetInteger(classfileBuffer);
            if (patched != null) {
                System.out.println("[A2IOS-AGENT] GL11C.glGetInteger 已按能力表改写");
                return patched;
            }
            return null;
        }
        // 规则 C：通用 AppKit 方法体置空。
        return patchAppKitMethods(className, classfileBuffer);
    }

    /**
     * 规则 G：把 {@code GL11C.glGetInteger(int)} 改写成「按能力表返回值」。
     *
     * <p>为什么要在字节码层做：这条方法是 Java 实现，内部调 nglGetIntegerv；
     * 我们对该 native 的 RegisterNatives 在真机上始终没被调用到（lastlog-199/200），
     * 而 MC 1.12.2 的图集尺寸完全依赖它 ⇒ 读到 0 就抛 StitcherException。
     *
     * <p>值取自与 a2gl2_stub_nglGetIntegerv 同一张能力表（两边必须一致）：
     * 3379(GL_MAX_TEXTURE_SIZE)=16384、34921=16、34930=16、35660=16、35661=32、
     * 34024=16384；未知 pname ⇒ 0（保持原语义）。
     */
    /// 规则 I / K 的版本闸门：固定管线雾只存在于 1.13–1.16；
    ///   1.12 及更早走自研 GL2（a2.gl2.shim=1），那时雾是真实能力，绝不能置空。
    private static boolean a2FogVersionGate() {
        if (A2_GL2_ON) {
            return false;
        }
        // ★2026-12-06 lastlog-210★ MC 1.0 是合法版本，minor=0 不能当成“属性缺失”。
        //   旧口径 `minor==0 || minor>=13` 会把 1.0 的 EntityRenderer(adt) 雾调用
        //   全部换成 POP2 ⇒ 雾参数从未设置 ⇒ 默认浓雾（用户截图）。
        //   现在只有真正 1.13–1.16 / 26.x 才置空；1.0–1.12 保留真实雾。
        if (A2_MC_VERSION == null) {
            return false;
        }
        return A2_MC_MINOR >= 13 || A2_MC_VERSION.startsWith("26.");
    }

    /// 哪些类允许做调用点改写：只跳过「改了自己就崩」的宿主（JDK / LWJGL / agent 自身 / ASM）。
    private static boolean a2Rewritable(String className) {
        if (className == null) {
            return false;
        }
        return !(className.startsWith("java/")
                || className.startsWith("javax/")
                || className.startsWith("jdk/")
                || className.startsWith("sun/")
                || className.startsWith("com/sun/")
                || className.startsWith("org/lwjgl/")
                || className.startsWith("org/objectweb/")
                || className.startsWith("org/apache/")
                || className.startsWith("a2/"));
    }

    /// 规则 K：把 `org/lwjgl/opengl/*.glFogf|glFogfv|glFogi|glFogiv` 的**调用点**直接换成 POP2。
    ///
    /// <p>为什么必须改调用点、不能只置空 RenderSystem.fog（1.16.5 正式版 client.jar 实测字节码）：
    /// <pre>
    ///   RenderSystem.fog(IFFFF)V              → invokestatic dem.a(I[F)V
    ///   RenderSystem.fogDensity(F)V           → invokestatic dem.a(F)V
    ///   RenderSystem.fogStart(F)V             → invokestatic dem.b(F)V
    ///   RenderSystem.fogEnd(F)V               → invokestatic dem.c(F)V
    ///   RenderSystem.fogMode(I)V / fogi(II)V  → invokestatic dem.o(I)V / dem.l(II)V
    /// 真正碰 GL 的只有 dem（= com.mojang.blaze3d.platform.GlStateManager，被混淆）：
    ///   dem.a(F)V   → GL11.glFogf(2914, f)      dem.b(F)V → glFogf(2915, f)
    ///   dem.c(F)V   → GL11.glFogf(2916, f)      dem.a(I[F)V → glFogfv  ← 真机 NPE 就在这里
    ///   dem.l(II)V  → GL11.glFogi
    /// </pre>
    /// ⇒ 只置空 RenderSystem.fog 只能挡住 5 条路径里的 1 条；dem 是混淆名，按类名匹配不可靠。
    ///
    /// <p>为什么用 POP2 而不是「改调自己的空方法」：这 4 个入口签名都是 (x,y)V，
    ///   形参正好占 2 个 slot（int/float/引用各 1 slot），POP2 语义等价于「吞掉这次调用」，
    ///   而且栈深度不变 ⇒ 原 StackMapTable 仍然合法。好处是不引入任何新类，
    ///   也就没有「游戏侧类加载器解析不到 agent 的 a2.* 」这个失败面。
    ///
    /// <p>返回 null 表示该类没有此类调用（原字节不动）。
    /// ★[A2-FBO] 仅 1.16.5 + MobileGlues 的专用上屏开关★
    ///   启动链在 1.16.5 且渲染器含 mobileglues 时下发 -Da2.fbo.blit=1。
    ///   ★不启用 GL2 固定管线层★；本规则只替换 Framebuffer.blitToScreen 一个方法。
    private static boolean a2FboBlitGate() {
        return A2_MC_MINOR == 16 && "1".equals(System.getProperty("a2.fbo.blit"));
    }

    /// ★[A2-FBO] 把 deg.c(IIZ)V（1.16.5 Framebuffer.blitToScreen）替换成专用上屏★
    ///   原方法走 Tesselator 客户端数组；MG 的 glVertexPointer 族是空桩 ⇒ 默认 FBO 恒黑。
    ///   新方法只调用 a2.A2FboBlit.blit(f, colorTexture, width, height, disableBlend)，
    ///   由 native 用 GLSL/VBO 把颜色纹理画到屏幕。字段 f/i 与签名来自 1.16.5 官方 jar 的
    ///   javap 取证（deg.f=FBO, deg.i=颜色纹理）。
    private static byte[] rewriteFramebufferBlit(byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            final boolean[] hit = {false};
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor target = super.visitMethod(access, name, descriptor, signature, exceptions);
                    if (!"c".equals(name) || !"(IIZ)V".equals(descriptor)) {
                        return target;
                    }
                    hit[0] = true;
                    // 丢弃原方法体：target 一条指令都不收；到 visitEnd 再写新体。
                    return new MethodVisitor(Opcodes.ASM9) {
                        @Override
                        public void visitEnd() {
                            target.visitCode();
                            target.visitVarInsn(Opcodes.ALOAD, 0);
                            target.visitFieldInsn(Opcodes.GETFIELD, "deg", "f", "I");
                            target.visitVarInsn(Opcodes.ALOAD, 0);
                            target.visitFieldInsn(Opcodes.GETFIELD, "deg", "i", "I");
                            target.visitVarInsn(Opcodes.ILOAD, 1);
                            target.visitVarInsn(Opcodes.ILOAD, 2);
                            target.visitVarInsn(Opcodes.ILOAD, 3);
                            target.visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2FboBlit",
                                                   "blit", "(IIIIZ)V", false);
                            target.visitInsn(Opcodes.RETURN);
                            target.visitMaxs(0, 0);
                            target.visitEnd();
                        }
                    };
                }
            }, 0);
            return hit[0] ? cw.toByteArray() : null;
        } catch (Throwable t) {
            System.out.println("[A2-FBO] 改写 deg.c 失败（保留原实现）：" + t);
            return null;
        }
    }

    private static byte[] rewriteFixedFog(byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, 0);
            final boolean[] touched = { false };
            ClassVisitor cv = new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    return new MethodVisitor(Opcodes.ASM9, mv) {
                        @Override
                        public void visitMethodInsn(int opcode, String owner, String mName,
                                                    String mDesc, boolean isInterface) {
                            if (opcode == Opcodes.INVOKESTATIC && owner != null
                                    && owner.startsWith("org/lwjgl/opengl/")
                                    && a2IsFixedFog(mName, mDesc)) {
                                touched[0] = true;
                                super.visitInsn(Opcodes.POP2);
                                return;
                            }
                            super.visitMethodInsn(opcode, owner, mName, mDesc, isInterface);
                        }
                    };
                }
            };
            cr.accept(cv, 0);
            return touched[0] ? cw.toByteArray() : null;
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] rewriteFixedFog 失败：" + t);
            return null;
        }
    }

    /// 固定管线雾入口判定：名字是 glFogf/glFogfv/glFogi/glFogiv，且「返回 void + 形参恰好 2 slot」。
    ///   加 slot 校验是为了万一以后 lwjgl 换了签名，宁可不动字节也不产出非法栈。
    private static boolean a2IsFixedFog(String mName, String mDesc) {
        if (!("glFogf".equals(mName) || "glFogfv".equals(mName)
                || "glFogi".equals(mName) || "glFogiv".equals(mName))) {
            return false;
        }
        if (mDesc == null || !mDesc.endsWith(")V")) {
            return false;
        }
        int slots = 0;
        for (int i = mDesc.indexOf('(') + 1; i < mDesc.length(); i++) {
            char ch = mDesc.charAt(i);
            if (ch == ')') break;
            if (ch == 'Z' || ch == 'B' || ch == 'C' || ch == 'S' || ch == 'I' || ch == 'F') {
                slots += 1;
            } else if (ch == 'J' || ch == 'D') {
                slots += 2;
            } else if (ch == 'L') {
                slots += 1;
                i = mDesc.indexOf(';', i);
                if (i < 0) return false;
            } else if (ch == '[') {
                // 数组：紧跟一个类型描述符，仍只占 1 slot
                i++;
                while (i < mDesc.length() && mDesc.charAt(i) == '[') i++;
                if (i < mDesc.length() && mDesc.charAt(i) == 'L') {
                    i = mDesc.indexOf(';', i);
                    if (i < 0) return false;
                }
                slots += 1;
            } else {
                return false;
            }
        }
        return slots == 2;
    }

    /// 把 GL15.glMapBuffer / GL30.glMapBufferRange / GL15.glUnmapBuffer 的调用改到 a2/A2BufferMap。
    private static byte[] rewriteBufferMap(byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, 0);
            final boolean[] touched = {false};
            ClassVisitor cv = new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    return new MethodVisitor(Opcodes.ASM9, mv) {
                        @Override
                        public void visitMethodInsn(int opcode, String owner, String mName,
                                                    String mDesc, boolean isInterface) {
                            if (opcode == Opcodes.INVOKESTATIC) {
                                final String lower = mName.toLowerCase();
                                final boolean lwjgl = owner != null && owner.startsWith("org/lwjgl/");
                                // ★顺序修正（2026-11-13）★ glUnmapBuffer 的字符串里也含 "mapbuffer"，
                                //   旧版先判 map 分支 ⇒ unmap 被改写成 map(II)ByteBuffer（描述符不匹配 ⇒
                                //   类校验 VerifyError）。unmap 必须最先判。
                                if (lwjgl && lower.contains("unmapbuffer")) {
                                    touched[0] = true;
                                    super.visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2BufferMap", "unmap",
                                            "(I)Z", false);
                                    return;
                                }
                                if (lwjgl && lower.contains("mapbuffer") && lower.contains("range")) {
                                    touched[0] = true;
                                    super.visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2BufferMap", "mapRange",
                                            "(IJJI)Ljava/nio/ByteBuffer;", false);
                                    return;
                                }
                                if (lwjgl && lower.contains("mapbuffer")) {
                                    touched[0] = true;
                                    super.visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2BufferMap", "map",
                                            "(II)Ljava/nio/ByteBuffer;", false);
                                    return;
                                }
                            }
                            super.visitMethodInsn(opcode, owner, mName, mDesc, isInterface);
                        }
                    };
                }
            };
            cr.accept(cv, 0);
            if (!touched[0]) {
                return null;   // 该类没有 map/unmap 调用：安静跳过（不再逐类打日志）
            }
            return cw.toByteArray();
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] rewriteBufferMap 失败：" + t);
            return null;
        }
    }

    /**
     * 规则 L：[A2-SHADER-BRIDGE] 在 {@code com/mojang/blaze3d/systems/RenderSystem} 上挂每帧导出钩子。
     *
     * <p>★26.2 实测（client.jar 全量 ASM dump）★
     * <pre>
     *   26.2 RenderSystem 里与矩阵有关的静态成员只有两个：
     *     getModelViewMatrixCopy()Lorg/joml/Matrix4f;   ← view（唯一的 0 参 Matrix4f getter）
     *     getModelViewStack()Lorg/joml/Matrix4fStack;   ← view 栈
     *   旧表里要的名字一个都不在：没有 getModelViewMatrix()、没有 flipFrame(J)V、
     *   没有 setupLevelDiffuseLighting(Vector3f,Vector3f)；setProjectionMatrix 的形参也变成了
     *   (GpuBufferSlice, ProjectionType) —— 按旧表注入必然「一个都挂不上」。
     * </pre>
     *
     * <p>于是分两层：
     * <ol>
     *   <li><b>新路径</b>：按 {@link #FRAME_HOOK_NAMES} 的优先级挑一个「每帧必调」的 public static
     *       void 方法，注入 {@link #HOOK_RS_FRAME}：{@code LDC 宿主.class → bindRenderSystem(Class)
     *       → publishFromRenderSystem()}。矩阵由桥用反射按**返回类型**从 getter 取，
     *       因此 RenderSystem 以后再把 getModelViewMatrixCopy 改名也不影响。26.2 命中 {@code pollEvents()}。</li>
     *   <li><b>旧路径</b>：{@link #a2HookKindFor} 的老表照旧注入。只有老表的版本（1.16.5 一类）
     *       靠它活；新路径一个 getter 都没有时也必须留着它（任务要求：不许删）。</li>
     * </ol>
     * 同一个方法可能同时命中两条路（例如 flipFrame 既是老表里的 frame，又是新路径的帧钩子），
     * 所以钩子按**位掩码**存，一个方法上可以叠加多组注入。
     *
     * @return 改写后的字节；一个可挂的方法都没有时返回 null（原字节不动）
     */
    private static byte[] patchFrameExport(byte[] classfileBuffer) {
        try {
            final ClassReader plan = new ClassReader(classfileBuffer);
            final java.util.LinkedHashMap<String, Integer> masks =
                    new java.util.LinkedHashMap<String, Integer>();
            final StringBuilder legacy = new StringBuilder();
            // 新路径候选：key=优先级下标（越小越优先），value=name+descriptor
            final java.util.TreeMap<Integer, String> frameCands = new java.util.TreeMap<Integer, String>();
            // 兜底候选：所有 public static void（不含 <clinit>/lambda），用于一个名字都不认识时
            final java.util.List<String> statics = new java.util.ArrayList<String>();
            plan.accept(new ClassVisitor(Opcodes.ASM9) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    String key = name + descriptor;
                    int kind = a2HookKindFor(access, name, descriptor);
                    if (kind != 0) {
                        Integer prev = masks.get(key);
                        masks.put(key, Integer.valueOf((prev == null ? 0 : prev.intValue()) | (1 << kind)));
                        if (legacy.length() > 0) {
                            legacy.append('、');
                        }
                        legacy.append(name).append('=').append(a2HookKindName(kind));
                    }
                    int rank = a2FrameRank(access, name, descriptor);
                    if (rank >= 0) {
                        Integer r = Integer.valueOf(rank);
                        if (!frameCands.containsKey(r)) {
                            frameCands.put(r, key);
                        }
                    } else if (a2FrameFallbackEligible(access, name, descriptor)) {
                        statics.add(key);
                    }
                    return null;
                }
            }, ClassReader.SKIP_CODE | ClassReader.SKIP_DEBUG | ClassReader.SKIP_FRAMES);

            String frameKey = null;
            String frameHow = null;
            if (!frameCands.isEmpty()) {
                Integer best = frameCands.firstKey();
                frameKey = frameCands.get(best);
                frameHow = "名字优先级第 " + (best.intValue() + 1) + " 档（"
                        + FRAME_HOOK_NAMES[best.intValue()] + "）";
            } else if (!statics.isEmpty()) {
                // 一个认得的每帧入口都没有：兜底挂最便宜的若干个 public static void。
                java.util.List<String> picked = a2PickFallbackFrames(statics);
                StringBuilder names = new StringBuilder();
                for (int i = 0; i < picked.size(); i++) {
                    if (i > 0) {
                        names.append('、');
                    }
                    names.append(picked.get(i));
                    Integer prev = masks.get(picked.get(i));
                    masks.put(picked.get(i), Integer.valueOf(
                            (prev == null ? 0 : prev.intValue()) | (1 << HOOK_RS_FRAME)));
                }
                System.out.println("[A2IOS-AGENT] [A2-SHADER-BRIDGE] 认得的每帧入口一个都没有 ⇒ 兜底挂 "
                        + picked.size() + " 个 public static void 方法：" + names
                        + "（无法保证它们都在每帧路径上；判定办法：native 侧 frame 计数是否逐帧上涨）");
            }
            if (frameKey != null) {
                Integer prev = masks.get(frameKey);
                masks.put(frameKey, Integer.valueOf(
                        (prev == null ? 0 : prev.intValue()) | (1 << HOOK_RS_FRAME)));
            }

            if (masks.isEmpty()) {
                System.out.println("[A2IOS-AGENT] [A2-SHADER-BRIDGE] RenderSystem 里既没有可挂的帧导出入口，"
                        + "也没有可用的 public static void 兜底方法 ⇒ 本版本不导出矩阵"
                        + "（native 侧 a2_shader_inputs_get 返回 -1）");
                return null;
            }

            final ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    Integer mask = masks.get(name + descriptor);
                    if (mask == null) {
                        return mv;
                    }
                    return new FrameHookInjector(mv, mask.intValue(), RENDERSYSTEM_CLASS);
                }
            }, 0);

            StringBuilder bound = new StringBuilder();
            for (java.util.Map.Entry<String, Integer> e : masks.entrySet()) {
                if (bound.length() > 0) {
                    bound.append('、');
                }
                bound.append(e.getKey()).append('=')
                     .append(a2MaskNames(e.getValue().intValue()));
            }
            System.out.println("[A2IOS-AGENT] [A2-SHADER-BRIDGE] 帧导出钩子已注入：" + bound);
            if (legacy.length() > 0) {
                System.out.println("[A2IOS-AGENT] [A2-SHADER-BRIDGE] 其中旧表钩子：" + legacy);
            }
            if (frameKey != null) {
                System.out.println("[A2IOS-AGENT] [A2-SHADER-BRIDGE] 帧钩子 = " + frameKey
                        + "（" + frameHow + "）⇒ 每帧调 a2.A2ShaderBridge.publishFromRenderSystem()，"
                        + "矩阵由反射 getter 取");
            }
            return cw.toByteArray();
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] [A2-SHADER-BRIDGE] 钩子注入失败（本版本不导出）："
                    + t.getClass().getName() + ": " + t.getMessage());
            return null;
        }
    }

    /// 新路径的「每帧入口」判定：public static、返回 void、非抽象/本地、不是 <clinit>/lambda。
    /// 命中 {@link #FRAME_HOOK_NAMES} 里哪个就返回哪个的下标（越小越优先），否则 -1。
    private static int a2FrameRank(int access, String name, String descriptor) {
        if ((access & Opcodes.ACC_PUBLIC) == 0 || (access & Opcodes.ACC_STATIC) == 0) {
            return -1;
        }
        if ((access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE)) != 0 || !descriptor.endsWith(")V")) {
            return -1;
        }
        for (int i = 0; i < FRAME_HOOK_NAMES.length; i++) {
            if (FRAME_HOOK_NAMES[i].equals(name)) {
                return i;
            }
        }
        return -1;
    }

    /// 兜底候选：public static void，排除 <clinit>/<init>/lambda$ 与编译器桥接方法。
    private static boolean a2FrameFallbackEligible(int access, String name, String descriptor) {
        if ((access & Opcodes.ACC_PUBLIC) == 0 || (access & Opcodes.ACC_STATIC) == 0) {
            return false;
        }
        if ((access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE | Opcodes.ACC_SYNTHETIC)) != 0) {
            return false;
        }
        if (!descriptor.endsWith(")V")) {
            return false;
        }
        // 排除 <clinit>/<init>（注入进静态块会在类初始化中途调桥）与 lambda$ 合成方法。
        return name.indexOf('<') < 0 && name.indexOf("lambda$") < 0;
    }

    /// 规则 L 的判定表：只接受 static 方法，且参数必须是「16 个 float 的矩阵容器」，
    /// 否则 ALOAD 进去的类型不对（例如 (J)V 的 flipFrame 不能当矩阵源；26.2 的
    /// setProjectionMatrix(GpuBufferSlice,ProjectionType) 更不能 —— 那是已经上传好的 GPU 缓冲）。
    private static int a2HookKindFor(int access, String name, String descriptor) {
        if ((access & Opcodes.ACC_STATIC) == 0) {
            return 0;
        }
        if (!descriptor.endsWith(")V")) {
            // getModelViewMatrix 不返回 void，单独放行（返回类型只要求是引用）
            return ("getModelViewMatrix".equals(name) && descriptor.startsWith("()L"))
                    ? HOOK_VIEW_RETURN : 0;
        }
        boolean[] refs = a2ArgRefMask(descriptor);
        if ("setProjectionMatrix".equals(name) && refs.length >= 1 && refs[0]
                && a2FirstArgLooksLikeMatrix4f(descriptor)) {
            return HOOK_PROJ_ARG0;
        }
        if (("setupCamera".equals(name) || "setModelViewMatrix".equals(name) || "setCamera".equals(name))
                && refs.length >= 1 && refs[0] && a2FirstArgLooksLikeMatrix4f(descriptor)) {
            return HOOK_VIEW_ARG0;
        }
        if ("setupLevelDiffuseLighting".equals(name) && refs.length >= 2 && refs[0] && refs[1]) {
            return HOOK_SUN_ARGS;
        }
        if ("flipFrame".equals(name)) {
            return HOOK_FRAME;
        }
        return 0;
    }

    /**
     * 第一个形参看起来是不是 4x4 矩阵容器。
     *
     * <p>两类放行：名字以 Matrix4f/Matrix4fc 结尾（JOML 或 mojang 的公开名）；
     * 或者类型是**默认包**（{@code Lb;} 这种）—— 那是 1.16.x 混淆后的
     * {@code com.mojang.math.Matrix4f}，按名字无法判定，但它的确是矩阵。
     * 26.2 的 {@code GpuBufferSlice} / {@code ProjectionType} 都带包名且不以 Matrix4f 结尾 ⇒ 拒绝，
     * 免得把「已经上传好的 GPU 缓冲」当矩阵读出一堆垃圾。
     */
    private static boolean a2FirstArgLooksLikeMatrix4f(String descriptor) {
        int i = descriptor.indexOf('(') + 1;
        if (i <= 0 || i >= descriptor.length() || descriptor.charAt(i) != 'L') {
            return false;
        }
        int end = descriptor.indexOf(';', i);
        if (end < 0) {
            return false;
        }
        String internal = descriptor.substring(i + 1, end);
        String dotted = internal.replace('/', '.');
        if (dotted.endsWith("Matrix4f") || dotted.endsWith("Matrix4fc")) {
            return true;
        }
        return dotted.indexOf('.') < 0;   // 默认包 = 混淆后的 com.mojang.math.Matrix4f（1.16.x）
    }

    private static String a2HookKindName(int kind) {
        switch (kind) {
            case HOOK_PROJ_ARG0:   return "proj";
            case HOOK_VIEW_ARG0:   return "view";
            case HOOK_VIEW_RETURN: return "view(返回值)";
            case HOOK_SUN_ARGS:    return "sun";
            case HOOK_FRAME:       return "frame";
            case HOOK_RS_FRAME:    return "frame(反射 getter)";
            case HOOK_CAMERA_STATE: return "camera-state";
            case HOOK_CAMERA_STATE_USE: return "camera-state(使用点)";
            default:               return "?";
        }
    }

    /// 位掩码 → 可读名字（日志用）。
    private static String a2MaskNames(int mask) {
        StringBuilder sb = new StringBuilder();
        int[] kinds = { HOOK_RS_FRAME, HOOK_FRAME, HOOK_PROJ_ARG0, HOOK_VIEW_ARG0,
                        HOOK_VIEW_RETURN, HOOK_SUN_ARGS, HOOK_CAMERA_STATE, HOOK_CAMERA_STATE_USE };
        for (int i = 0; i < kinds.length; i++) {
            if ((mask & (1 << kinds[i])) != 0) {
                if (sb.length() > 0) {
                    sb.append('+');
                }
                sb.append(a2HookKindName(kinds[i]));
            }
        }
        return sb.length() == 0 ? "?" : sb.toString();
    }

    /**
     * 兜底：一个名字认得的每帧入口都没有时，挑几个「最便宜」的 public static void 方法挂上。
     *
     * <p>排序按「形参个数少 → 描述符短」：形参少的包装方法被调得更频繁、注入后开销也最小。
     * 这条路**不能保证**命中每帧路径（所以只在名字表全落空时启用），桥侧还有 2 ms 节流兜住开销。
     */
    private static java.util.List<String> a2PickFallbackFrames(java.util.List<String> sigs) {
        java.util.List<String> sorted = new java.util.ArrayList<String>(sigs);
        java.util.Collections.sort(sorted, new java.util.Comparator<String>() {
            @Override
            public int compare(String a, String b) {
                int pa = a2ParamCount(a.substring(a.indexOf('(')));
                int pb = a2ParamCount(b.substring(b.indexOf('(')));
                if (pa != pb) {
                    return pa - pb;
                }
                return a.length() - b.length();
            }
        });
        return sorted.size() <= FRAME_FALLBACK_MAX
                ? sorted : new java.util.ArrayList<String>(sorted.subList(0, FRAME_FALLBACK_MAX));
    }

    /// 方法描述符里的形参数（只用于兜底排序：数组/引用各算 1 个）。
    private static int a2ParamCount(String descriptor) {
        return a2ArgRefMask(descriptor).length;
    }

    /// 每个形参是不是引用类型（数组也算引用）。只用于挑注入点，不参与字节改写。
    private static boolean[] a2ArgRefMask(String descriptor) {
        java.util.List<Boolean> refs = new java.util.ArrayList<Boolean>();
        int i = descriptor.indexOf('(') + 1;
        while (i < descriptor.length() && descriptor.charAt(i) != ')') {
            char c = descriptor.charAt(i);
            if (c == 'L') {
                int end = descriptor.indexOf(';', i);
                if (end < 0) {
                    break;
                }
                refs.add(Boolean.TRUE);
                i = end + 1;
            } else if (c == '[') {
                int j = i;
                while (j < descriptor.length() && descriptor.charAt(j) == '[') {
                    j++;
                }
                if (j < descriptor.length() && descriptor.charAt(j) == 'L') {
                    int end = descriptor.indexOf(';', j);
                    if (end < 0) {
                        break;
                    }
                    j = end + 1;
                } else {
                    j = j + 1;
                }
                refs.add(Boolean.TRUE);
                i = j;
            } else {
                refs.add(Boolean.FALSE);
                i += 1;
            }
        }
        boolean[] out = new boolean[refs.size()];
        for (int k = 0; k < out.length; k++) {
            out[k] = refs.get(k).booleanValue();
        }
        return out;
    }

    /**
     * 规则 L 的注入器：只加指令、不删不改原指令 ⇒ 原语义不变（最坏是钩子拿到 null 就丢样本）。
     *
     * <p>按**位掩码**叠加：一个方法可以同时是老表里的 frame（flipFrame）和新路径的帧钩子，
     * 那时两条注入都要发出去（老表先跑，把 legacy 采样填好；新路径紧随其后用同一份状态发布）。
     */
    private static final class FrameHookInjector extends MethodVisitor {
        private final int mask;
        private final String owner;
        /** 规则 M2：本方法里实际插进去的「读投影矩阵」钩子数量（0 = 这个方法没读点）。 */
        int useSites;

        FrameHookInjector(MethodVisitor mv, int mask, String owner) {
            super(Opcodes.ASM9, mv);
            this.mask = mask;
            this.owner = owner;
        }

        private boolean has(int kind) {
            return (mask & (1 << kind)) != 0;
        }

        @Override
        public void visitCode() {
            super.visitCode();
            if (has(HOOK_FRAME)) {
                // 老表：每帧收尾（flipFrame(long)）。先跑，让 legacy 采样先就位。
                super.visitMethodInsn(Opcodes.INVOKESTATIC, SHADER_BRIDGE_OWNER,
                        "onFrameFlip", "()V", false);
            }
            if (has(HOOK_RS_FRAME)) {
                // 新路径：LDC 宿主 Class（跨类加载器也指向「正在执行的这个类」）→ 绑定 → 反射发布。
                super.visitLdcInsn(Type.getObjectType(owner));
                super.visitMethodInsn(Opcodes.INVOKESTATIC, SHADER_BRIDGE_OWNER,
                        "bindRenderSystem", "(Ljava/lang/Class;)V", false);
                super.visitMethodInsn(Opcodes.INVOKESTATIC, SHADER_BRIDGE_OWNER,
                        "publishFromRenderSystem", "()V", false);
            }
            if (has(HOOK_PROJ_ARG0)) {
                super.visitVarInsn(Opcodes.ALOAD, 0);
                super.visitMethodInsn(Opcodes.INVOKESTATIC, SHADER_BRIDGE_OWNER,
                        "onProjectionMatrix", "(Ljava/lang/Object;)V", false);
            }
            if (has(HOOK_VIEW_ARG0)) {
                super.visitVarInsn(Opcodes.ALOAD, 0);
                super.visitMethodInsn(Opcodes.INVOKESTATIC, SHADER_BRIDGE_OWNER,
                        "onViewModelMatrix", "(Ljava/lang/Object;)V", false);
            }
            if (has(HOOK_SUN_ARGS)) {
                // 两个形参都是引用 ⇒ 各占 1 个 slot，局部变量号就是 0 / 1。
                super.visitVarInsn(Opcodes.ALOAD, 0);
                super.visitVarInsn(Opcodes.ALOAD, 1);
                super.visitMethodInsn(Opcodes.INVOKESTATIC, SHADER_BRIDGE_OWNER,
                        "onLevelDiffuseLighting", "(Ljava/lang/Object;Ljava/lang/Object;)V", false);
            }
        }

        @Override
        public void visitInsn(int opcode) {
            if (has(HOOK_VIEW_RETURN) && opcode == Opcodes.ARETURN) {
                super.visitInsn(Opcodes.DUP);   // 复制返回值：一份给桥，一份照常返回
                super.visitMethodInsn(Opcodes.INVOKESTATIC, SHADER_BRIDGE_OWNER,
                        "onModelViewMatrixReturned", "(Ljava/lang/Object;)V", false);
            }
            if (has(HOOK_CAMERA_STATE) && opcode == Opcodes.RETURN) {
                // 实例方法（patchCameraRenderState 只认非 static）：0=this，1=第一形参。
                super.visitVarInsn(Opcodes.ALOAD, 1);
                super.visitMethodInsn(Opcodes.INVOKESTATIC, SHADER_BRIDGE_OWNER,
                        "onCameraState", "(Ljava/lang/Object;)V", false);
            }
            super.visitInsn(opcode);
        }

        /**
         * 规则 M2 的注入点：{@code GETFIELD CameraRenderState.projectionMatrix}。
         *
         * <p>GETFIELD 会把栈顶的 objectref 弹掉，所以此刻栈顶**就是**状态对象本身：
         * 在它前面插 {@code DUP + INVOKESTATIC onCameraStateUse(Object)} 等于「取一份副本交出去，
         * 原栈不变」—— 不需要算局部变量号，也不改变任何原有语义（最坏是桥拿到后什么都不做）。
         */
        @Override
        public void visitFieldInsn(int opcode, String owner, String name, String descriptor) {
            if (has(HOOK_CAMERA_STATE_USE) && opcode == Opcodes.GETFIELD
                    && CAMERA_STATE_OWNER.equals(owner)
                    && "projectionMatrix".equals(name)) {
                super.visitInsn(Opcodes.DUP);
                super.visitMethodInsn(Opcodes.INVOKESTATIC, SHADER_BRIDGE_OWNER,
                        "onCameraStateUse", "(Ljava/lang/Object;)V", false);
                useSites++;
            }
            super.visitFieldInsn(opcode, owner, name, descriptor);
        }
    }

    /**
     * 规则 M：[A2-SHADER-BRIDGE] 26.x 的相机渲染状态。
     *
     * <p>26.2 的 projection 不再由 RenderSystem 以 Matrix4f 形式接收（改收已上传的 GpuBufferSlice），
     * 而是由 {@code Camera.extractRenderState(<CameraRenderState>, float)} 每帧写进状态对象：
     * <pre>
     *   CameraRenderState.projectionMatrix  Lorg/joml/Matrix4f;   ← 投影矩阵
     *   CameraRenderState.pos               Lnet/minecraft/world/phys/Vec3;  ← 相机世界坐标
     * </pre>
     * 这里按**参数类型**认方法（不按方法名），在每条 RETURN 前把状态对象交给桥，
     * 由桥按字段类型取。类/方法不存在时安静跳过（老版本没有这个类）。
     *
     * @return 改写后的字节；没有匹配的方法时返回 null（原字节不动）
     */
    private static byte[] patchCameraRenderState(byte[] classfileBuffer) {
        try {
            final ClassReader plan = new ClassReader(classfileBuffer);
            final StringBuilder hit = new StringBuilder();
            plan.accept(new ClassVisitor(Opcodes.ASM9) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    if (a2IsCameraStateSink(access, descriptor)) {
                        if (hit.length() > 0) {
                            hit.append('、');
                        }
                        hit.append(name).append(descriptor);
                    }
                    return null;
                }
            }, ClassReader.SKIP_CODE | ClassReader.SKIP_DEBUG | ClassReader.SKIP_FRAMES);
            if (hit.length() == 0) {
                return null;
            }
            final ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    if (!a2IsCameraStateSink(access, descriptor)) {
                        return mv;
                    }
                    return new FrameHookInjector(mv, 1 << HOOK_CAMERA_STATE, CAMERA_CLASS);
                }
            }, 0);
            System.out.println("[A2IOS-AGENT] [A2-SHADER-BRIDGE] 相机渲染状态钩子已注入：" + hit
                    + "（每条 RETURN 前把状态对象交给桥取 proj / 相机位置）");
            return cw.toByteArray();
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] [A2-SHADER-BRIDGE] 相机渲染状态钩子注入失败（不致命）："
                    + t.getClass().getName() + ": " + t.getMessage());
            return null;
        }
    }

    /// 规则 M 的判定：实例方法、返回 void、第一形参是 CameraRenderState。
    private static boolean a2IsCameraStateSink(int access, String descriptor) {
        if ((access & Opcodes.ACC_STATIC) != 0
                || (access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE)) != 0) {
            return false;
        }
        // 描述符以 '(' 开头，所以第一形参要从下标 1 开始比。
        return descriptor.startsWith("(" + CAMERA_STATE_ARG) && descriptor.endsWith(")V");
    }

    /// 规则 M2 的宿主判定（名单来自 26.2 真 client.jar 的静态扫描结果）。
    private static boolean a2IsCameraStateConsumer(String className) {
        for (int i = 0; i < CAMERA_STATE_CONSUMERS.length; i++) {
            if (CAMERA_STATE_CONSUMERS[i].equals(className)) {
                return true;
            }
        }
        return false;
    }

    /**
     * 规则 M2：[A2-SHADER-BRIDGE] 在**读取投影矩阵的那条 GETFIELD 之前**注入钩子。
     *
     * <p>真 26.2 {@code GameRenderer.renderLevel} 的字节码（javap 取证）：
     * <pre>
     *   aload_1                                   // CameraRenderState
     *   getfield CameraRenderState.projectionMatrix:Lorg/joml/Matrix4f;
     *   ... 交给投影/渲染管线
     * </pre>
     * 在这条 GETFIELD 前插 {@code DUP + onCameraStateUse(Object)} ⇒ 拿到的是**马上要给 GPU 用的**
     * 那个状态对象（proj 已由 Camera.extractRenderState 填好）。
     *
     * <p>注入数量会打日志（0 处 = 该类没有这个字段的读取点，原字节不动）。
     */
    private static byte[] patchCameraStateUseSite(byte[] classfileBuffer) {
        try {
            // ① 先判「这个类里到底有没有读 projectionMatrix」（没有 ⇒ 原字节不动，不产出无用改写）。
            final boolean[] any = { false };
            new ClassReader(classfileBuffer).accept(new ClassVisitor(Opcodes.ASM9) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    if ((access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE)) != 0) {
                        return null;
                    }
                    return new MethodVisitor(Opcodes.ASM9) {
                        @Override
                        public void visitFieldInsn(int op, String owner, String fname, String fdesc) {
                            if (op == Opcodes.GETFIELD && CAMERA_STATE_OWNER.equals(owner)
                                    && "projectionMatrix".equals(fname)) {
                                any[0] = true;
                            }
                        }
                    };
                }
            }, ClassReader.SKIP_DEBUG | ClassReader.SKIP_FRAMES);
            if (!any[0]) {
                return null;
            }
            // ② 真改写：每个方法一个注入器，结束后按 useSites 计数（0 处 = 这个方法没读点）。
            final java.util.List<FrameHookInjector> injs = new java.util.ArrayList<FrameHookInjector>();
            final java.util.List<String> names = new java.util.ArrayList<String>();
            final ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    if ((access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE)) != 0) {
                        return mv;
                    }
                    FrameHookInjector inj = new FrameHookInjector(mv, 1 << HOOK_CAMERA_STATE_USE,
                            CAMERA_STATE_OWNER);
                    injs.add(inj);
                    names.add(name + descriptor);
                    return inj;
                }
            }, 0);
            StringBuilder hit = new StringBuilder();
            int total = 0;
            for (int i = 0; i < injs.size(); i++) {
                int n = injs.get(i).useSites;
                if (n <= 0) {
                    continue;
                }
                total += n;
                if (hit.length() > 0) {
                    hit.append('、');
                }
                hit.append(names.get(i)).append('×').append(n);
            }
            if (total == 0) {
                return null;
            }
            System.out.println("[A2IOS-AGENT] [A2-SHADER-BRIDGE] 投影矩阵使用点钩子已注入："
                    + hit + "（类型=" + a2HookKindName(HOOK_CAMERA_STATE_USE)
                    + "：GETFIELD CameraRenderState.projectionMatrix 前 DUP + onCameraStateUse）");
            return cw.toByteArray();
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] [A2-SHADER-BRIDGE] 使用点钩子注入失败（不致命）："
                    + t.getClass().getName() + ": " + t.getMessage());
            return null;
        }
    }

    /// class 文件的 major 版本（字节 +6/+7）。ASM 的版本闸门用它先判，免得抛个没头没脑的 IAE。
    private static int a2ClassMajor(byte[] b) {
        if (b == null || b.length < 8) {
            return 0;
        }
        return ((b[6] & 0xff) << 8) | (b[7] & 0xff);
    }

    /// ★[A2-FONT-ATLAS]★ FontTexture 构造末尾标记当前 GL 纹理。
    private static byte[] patchFontAtlasMark(byte[] classfileBuffer) {
        final boolean[] hit = { false };
        ClassReader cr = new ClassReader(classfileBuffer);
        ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
        cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String desc,
                                             String signature, String[] exceptions) {
                MethodVisitor mv = super.visitMethod(access, name, desc, signature, exceptions);
                if (!"<init>".equals(name) || !"(Lvk;Z)V".equals(desc)) {
                    return mv;
                }
                hit[0] = true;
                return new MethodVisitor(Opcodes.ASM9, mv) {
                    @Override
                    public void visitInsn(int opcode) {
                        if (opcode == Opcodes.RETURN) {
                            visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2FontAtlas", "markCurrent", "()V", false);
                        }
                        super.visitInsn(opcode);
                    }
                };
            }
        }, 0);
        return hit[0] ? cw.toByteArray() : null;
    }

    /// ★[A2-FONT-ATLAS]★ NativeImage 子图上传返回前调用 afterUpload(width,height)。
    private static byte[] patchNativeUpload(byte[] classfileBuffer) {
        final boolean[] hit = { false };
        ClassReader cr = new ClassReader(classfileBuffer);
        ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
        cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String desc,
                                             String signature, String[] exceptions) {
                MethodVisitor mv = super.visitMethod(access, name, desc, signature, exceptions);
                if (!"b".equals(name) || !"(IIIIIIIZZZZ)V".equals(desc)) {
                    return mv;
                }
                hit[0] = true;
                return new MethodVisitor(Opcodes.ASM9, mv) {
                    @Override
                    public void visitCode() {
                        super.visitCode();
                        // 入口记录 width/height；返回点不再读局部变量（避免 VerifyError）。
                        visitVarInsn(Opcodes.ILOAD, 4);
                        visitVarInsn(Opcodes.ILOAD, 5);
                        visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2FontAtlas", "beforeUpload", "(II)V", false);
                    }
                    @Override
                    public void visitInsn(int opcode) {
                        if (opcode == Opcodes.RETURN) {
                            visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2FontAtlas", "afterUpload", "()V", false);
                        }
                        super.visitInsn(opcode);
                    }
                };
            }
        }, 0);
        return hit[0] ? cw.toByteArray() : null;
    }

    /// ★[A2-FONT-SWIZZLE]★ FontTexture 构造函数末尾调用 A2FontSwizzle.apply()。
    private static byte[] patchFontSwizzle(byte[] classfileBuffer) {
        final boolean[] hit = { false };
        ClassReader cr = new ClassReader(classfileBuffer);
        ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
        cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String desc,
                                             String signature, String[] exceptions) {
                MethodVisitor mv = super.visitMethod(access, name, desc, signature, exceptions);
                if (!"<init>".equals(name) || !"(Lvk;Z)V".equals(desc)) {
                    return mv;
                }
                hit[0] = true;
                return new MethodVisitor(Opcodes.ASM9, mv) {
                    @Override
                    public void visitInsn(int opcode) {
                        if (opcode == Opcodes.RETURN) {
                            visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2FontSwizzle", "apply", "()V", false);
                        }
                        super.visitInsn(opcode);
                    }
                };
            }
        }, 0);
        return hit[0] ? cw.toByteArray() : null;
    }

    /// ★[A2-FONT-ALPHA]★ 把 InternalGlFormat.INTENSITY 的 GL 值 32841 改成 GL_ALPHA 6406。
    private static byte[] patchFontAlphaEnum(byte[] classfileBuffer) {
        final boolean[] hit = { false };
        ClassReader cr = new ClassReader(classfileBuffer);
        ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
        cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String desc,
                                             String signature, String[] exceptions) {
                MethodVisitor mv = super.visitMethod(access, name, desc, signature, exceptions);
                if (!"<clinit>".equals(name)) {
                    return mv;
                }
                return new MethodVisitor(Opcodes.ASM9, mv) {
                    @Override
                    public void visitLdcInsn(Object value) {
                        if (value instanceof Integer && ((Integer) value) == 32841) {
                            value = 6406; // GL_ALPHA
                            hit[0] = true;
                        }
                        super.visitLdcInsn(value);
                    }
                };
            }
        }, 0);
        return hit[0] ? cw.toByteArray() : null;
    }

    /// ★[A2-FONT-ALPHA]★ FontTexture 构造函数里 det$b.a(RGBA) ⇒ det$b.e(INTENSITY/ALPHA)。
    private static byte[] patchFontTextureAlpha(byte[] classfileBuffer) {
        final boolean[] hit = { false };
        ClassReader cr = new ClassReader(classfileBuffer);
        ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
        cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String desc,
                                             String signature, String[] exceptions) {
                MethodVisitor mv = super.visitMethod(access, name, desc, signature, exceptions);
                if (!"<init>".equals(name) || !"(Lvk;Z)V".equals(desc)) {
                    return mv;
                }
                return new MethodVisitor(Opcodes.ASM9, mv) {
                    @Override
                    public void visitFieldInsn(int opcode, String owner, String field, String fdesc) {
                        if (opcode == Opcodes.GETSTATIC && "det$b".equals(owner) && "a".equals(field)) {
                            field = "e";
                            hit[0] = true;
                        }
                        super.visitFieldInsn(opcode, owner, field, fdesc);
                    }
                };
            }
        }, 0);
        return hit[0] ? cw.toByteArray() : null;
    }

    /// ★[A2-FONT-PROBE]★ 1.16.5 BakedGlyph.render：入口记录 RGBA 并强制白色。
    private static byte[] patchFontProbe(byte[] classfileBuffer) {
        final boolean[] found = { false };
        ClassReader cr = new ClassReader(classfileBuffer);
        ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
        cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String desc,
                                             String signature, String[] exceptions) {
                MethodVisitor mv = super.visitMethod(access, name, desc, signature, exceptions);
                if (!"a".equals(name) || !"(ZFFLb;Ldfq;FFFFI)V".equals(desc)) {
                    return mv;
                }
                found[0] = true;
                return new MethodVisitor(Opcodes.ASM9, mv) {
                    @Override
                    public void visitCode() {
                        super.visitCode();
                        visitVarInsn(Opcodes.FLOAD, 6);
                        visitVarInsn(Opcodes.FLOAD, 7);
                        visitVarInsn(Opcodes.FLOAD, 8);
                        visitVarInsn(Opcodes.FLOAD, 9);
                        visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2TextProbe", "log",
                                        "(FFFF)V", false);
                        visitInsn(Opcodes.FCONST_1);
                        visitVarInsn(Opcodes.FSTORE, 6);
                        visitInsn(Opcodes.FCONST_1);
                        visitVarInsn(Opcodes.FSTORE, 7);
                        visitInsn(Opcodes.FCONST_1);
                        visitVarInsn(Opcodes.FSTORE, 8);
                        visitInsn(Opcodes.FCONST_1);
                        visitVarInsn(Opcodes.FSTORE, 9);
                    }
                };
            }
        }, 0);
        return found[0] ? cw.toByteArray() : null;
    }

    private static byte[] patchGl11cGetInteger(byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            // ★必须 COMPUTE_FRAMES★：改写后方法里有条件跳转，缺 stackmap frame 会在
            //   类校验阶段直接 VerifyError（真机 lastlog-202 实证）。
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_FRAMES) {
                @Override
                protected String getCommonSuperClass(String type1, String type2) {
                    return "java/lang/Object";   // 本方法只涉及 int，不需要真实继承关系
                }
            };
            final boolean[] hit = { false };
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    if (!"glGetInteger".equals(name) || !"(I)I".equals(descriptor)) {
                        return super.visitMethod(access, name, descriptor, signature, exceptions);
                    }
                    hit[0] = true;
                    final MethodVisitor out = super.visitMethod(access, name, descriptor, signature, exceptions);
                    // ★原方法体全部丢弃★：只保留我们生成的这一段。
                    //   上一版把新指令插在 visitCode 里、原方法体照旧输出 ⇒ 两段拼在一起，
                    //   校验器直接报 VerifyError（lastlog-202）。
                    return new MethodVisitor(Opcodes.ASM9) {
                        @Override
                        public void visitEnd() {
                            out.visitCode();
                            out.visitVarInsn(Opcodes.ILOAD, 0);
                            out.visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2Gl2Probe",
                                                "noteGetInteger", "(I)V", false);
                            int[][] table = {
                                { 3379, 16384 },   // GL_MAX_TEXTURE_SIZE
                                { 34921, 16 },     // GL_MAX_VERTEX_ATTRIBS
                                { 34930, 16 },     // GL_MAX_TEXTURE_IMAGE_UNITS
                                { 35660, 16 },     // GL_MAX_VERTEX_TEXTURE_IMAGE_UNITS
                                { 35661, 32 },     // GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS
                                { 34024, 16384 },  // GL_MAX_RENDERBUFFER_SIZE
                            };
                            for (int[] row : table) {
                                org.objectweb.asm.Label next = new org.objectweb.asm.Label();
                                out.visitVarInsn(Opcodes.ILOAD, 0);
                                out.visitLdcInsn(row[0]);
                                out.visitJumpInsn(Opcodes.IF_ICMPNE, next);
                                out.visitLdcInsn(row[1]);
                                out.visitInsn(Opcodes.IRETURN);
                                out.visitLabel(next);
                            }
                            out.visitInsn(Opcodes.ICONST_0);
                            out.visitInsn(Opcodes.IRETURN);
                            out.visitMaxs(0, 0);
                            out.visitEnd();
                        }
                    };
                }
            }, 0);
            return hit[0] ? cw.toByteArray() : null;
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] patchGl11cGetInteger 失败：" + t);
            return null;
        }
    }

    /** 规则 H：把 GL11.glGetInteger(I)I 也改写成能力表返回值（包装层兜底）。 */
    private static byte[] patchGl11GlobalGetInteger(byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_FRAMES) {
                @Override
                protected String getCommonSuperClass(String t1, String t2) { return "java/lang/Object"; }
            };
            final boolean[] hit = { false };
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    if (!"glGetInteger".equals(name) || !"(I)I".equals(descriptor)) {
                        return super.visitMethod(access, name, descriptor, signature, exceptions);
                    }
                    hit[0] = true;
                    final MethodVisitor out = super.visitMethod(access, name, descriptor, signature, exceptions);
                    return new MethodVisitor(Opcodes.ASM9) {
                        @Override
                        public void visitEnd() {
                            out.visitCode();
                            out.visitVarInsn(Opcodes.ILOAD, 0);
                            out.visitMethodInsn(Opcodes.INVOKESTATIC, "a2/A2Gl2Probe",
                                                "noteGetInteger", "(I)V", false);
                            int[][] table = {
                                { 3379, 16384 }, { 34921, 16 }, { 34930, 16 },
                                { 35660, 16 }, { 35661, 32 }, { 34024, 16384 },
                            };
                            for (int[] row : table) {
                                org.objectweb.asm.Label next = new org.objectweb.asm.Label();
                                out.visitVarInsn(Opcodes.ILOAD, 0);
                                out.visitLdcInsn(row[0]);
                                out.visitJumpInsn(Opcodes.IF_ICMPNE, next);
                                out.visitLdcInsn(row[1]);
                                out.visitInsn(Opcodes.IRETURN);
                                out.visitLabel(next);
                            }
                            out.visitInsn(Opcodes.ICONST_0);
                            out.visitInsn(Opcodes.IRETURN);
                            out.visitMaxs(0, 0);
                            out.visitEnd();
                        }
                    };
                }
            }, 0);
            return hit[0] ? cw.toByteArray() : null;
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] patchGl11GlobalGetInteger 失败：" + t);
            return null;
        }
    }

    /** 规则 I：把 Narrator.getNarrator() 整个方法体改成 `return null`。 */
    private static byte[] patchNarratorFactory(byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            final boolean[] hit = { false };
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    if (!"getNarrator".equals(name) || !descriptor.startsWith("()L")) {
                        return super.visitMethod(access, name, descriptor, signature, exceptions);
                    }
                    hit[0] = true;
                    final MethodVisitor out = super.visitMethod(access, name, descriptor, signature, exceptions);
                    return new MethodVisitor(Opcodes.ASM9) {
                        @Override
                        public void visitEnd() {
                            out.visitCode();
                            out.visitInsn(Opcodes.ACONST_NULL);
                            out.visitInsn(Opcodes.ARETURN);
                            out.visitMaxs(0, 0);
                            out.visitEnd();
                        }
                    };
                }
            }, 0);
            return hit[0] ? cw.toByteArray() : null;
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] patchNarratorFactory 失败：" + t);
            return null;
        }
    }

    /// 把指定名字、返回 void 的方法体整体替换成 return（规则 I 用）。
    private static byte[] patchVoidMethod(byte[] classfileBuffer, final String methodName) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            final boolean[] hit = { false };
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    if (!methodName.equals(name) || !descriptor.endsWith(")V")) {
                        return super.visitMethod(access, name, descriptor, signature, exceptions);
                    }
                    hit[0] = true;
                    final MethodVisitor out = super.visitMethod(access, name, descriptor, signature, exceptions);
                    return new MethodVisitor(Opcodes.ASM9) {
                        @Override
                        public void visitEnd() {
                            out.visitCode();
                            out.visitInsn(Opcodes.RETURN);
                            out.visitMaxs(0, 0);
                            out.visitEnd();
                        }
                    };
                }
            }, 0);
            return hit[0] ? cw.toByteArray() : null;
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] patchVoidMethod 失败：" + t);
            return null;
        }
    }

    /** 规则 A：ehg 的两个 (J)V、(Lakp;)V 方法体置空。 */
    private static byte[] patchEhg(byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            final boolean[] hit = { false };
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    boolean wanted = false;
                    if (TARGET_METHOD.equals(name)) {
                        for (String d : TARGET_DESCS) {
                            if (d.equals(descriptor)) {
                                wanted = true;
                                break;
                            }
                        }
                    }
                    if (!wanted) {
                        return mv;
                    }
                    hit[0] = true;
                    return new EmptyBody(mv, descriptor);
                }
            }, 0);
            if (!hit[0]) {
                return null;
            }
            System.out.println("[A2IOS-AGENT] ehg.a 已置空（macOS AppKit 菜单/图标）");
            return cw.toByteArray();
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] ehg 改写失败: " + t);
            return null;
        }
    }

    /** 规则 D：把 org/lwjgl/system/Library.checkHash(String,String) 置空。 */
    private static byte[] patchCheckHash(byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            final boolean[] hit = { false };
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    if ("checkHash".equals(name)) {
                        hit[0] = true;
                        return new EmptyBody(mv, descriptor);
                    }
                    return mv;
                }
            }, 0);
            if (!hit[0]) {
                return null;
            }
            System.out.println("[A2IOS-AGENT] LWJGL checkHash 已跳过（换过原生库不再因哈希校验中止）");
            return cw.toByteArray();
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] checkHash 改写失败: " + t);
            return null;
        }
    }

    /**
     * 规则 F：在 {@code GL11.<clinit>} 的每个 RETURN 之前插 {@code a2/A2Gl2Probe.run()V}。
     *
     * 只增一条 static 调用、不改任何原有指令 ⇒ 语义与没有探针时一致（探针自身也只打印）。
     * 为什么选 {@code <clinit>}：GL11 的静态初始化只跑一次，且发生在 MC 第一次 GL 调用之前，
     * 此时还没走到我们的 RegisterNatives，看到的就是**原绑定路径**。
     */
    private static byte[] patchGl11Probe(byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            final boolean[] hit = { false };
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    if (!"<clinit>".equals(name)) {
                        return mv;
                    }
                    hit[0] = true;
                    return new MethodVisitor(Opcodes.ASM9, mv) {
                        @Override
                        public void visitInsn(int opcode) {
                            if (opcode == Opcodes.RETURN) {
                                super.visitMethodInsn(Opcodes.INVOKESTATIC,
                                        "a2/A2Gl2Probe", "run", "()V", false);
                            }
                            super.visitInsn(opcode);
                        }
                    };
                }
            }, 0);
            if (!hit[0]) {
                System.out.println("[A2IOS-AGENT] GL11 没有 <clinit> ⇒ [A2-GL2-PROBE] 探针未注入");
                return null;
            }
            System.out.println("[A2IOS-AGENT] GL11.<clinit> 已注入 [A2-GL2-PROBE] 探针");
            return cw.toByteArray();
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] 规则 F（GL11 探针）改写失败: " + t);
            return null;
        }
    }

    /** 规则 B 用：整类方法体置空；构造只调 super()，保证类合法可加载。 */
    private static byte[] patchInertClass(String className, byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            final String superName = cr.getSuperName();   // ★真实父类★，不能写死 Object（曾导致 VerifyError）
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    if ("<init>".equals(name)) {
                        return new CtorBody(mv, superName);
                    }
                    if ("<clinit>".equals(name)) {
                        return mv;   // 静态初始化保持原样（NarratorMac 的静态块不含 AppKit 调用）
                    }
                    return new EmptyBody(mv, descriptor);
                }
            }, 0);
            return cw.toByteArray();
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] 空实现改写失败 " + className + ": " + t);
            return null;
        }
    }

    /** 构造函数：aload_0; invokespecial Object.<init>; return */
    private static final class CtorBody extends MethodVisitor {
        private final String superName;

        CtorBody(MethodVisitor mv, String superName) {
            super(Opcodes.ASM9, mv);
            this.superName = superName;
        }
        @Override
        public void visitCode() {
            super.visitCode();
            super.visitVarInsn(Opcodes.ALOAD, 0);
            super.visitMethodInsn(Opcodes.INVOKESPECIAL, superName, "<init>", "()V", false);
            super.visitInsn(Opcodes.RETURN);
            super.visitMaxs(1, 1);
            super.visitEnd();
        }
        @Override public void visitInsn(int opcode) { }
        @Override public void visitIntInsn(int opcode, int operand) { }
        @Override public void visitVarInsn(int opcode, int varIndex) { }
        @Override public void visitTypeInsn(int opcode, String type) { }
        @Override public void visitFieldInsn(int opcode, String owner, String name, String descriptor) { }
        @Override public void visitMethodInsn(int opcode, String owner, String name, String descriptor, boolean isInterface) { }
        @Override public void visitInvokeDynamicInsn(String name, String descriptor,
                                                    org.objectweb.asm.Handle bsm, Object... bsmArgs) { }
        @Override public void visitJumpInsn(int opcode, Label label) { }
        @Override public void visitLabel(Label label) { }
        @Override public void visitLdcInsn(Object value) { }
        @Override public void visitIincInsn(int varIndex, int increment) { }
        @Override public void visitTableSwitchInsn(int min, int max, Label dflt, Label... labels) { }
        @Override public void visitLookupSwitchInsn(Label dflt, int[] keys, Label[] labels) { }
        @Override public void visitMultiANewArrayInsn(String descriptor, int numDimensions) { }
        @Override public void visitTryCatchBlock(Label start, Label end, Label handler, String type) { }
        @Override public void visitLocalVariable(String name, String descriptor, String signature,
                                                 Label start, Label end, int index) { }
        @Override public void visitLineNumber(int line, Label start) { }
        @Override public void visitFrame(int type, int numLocal, Object[] local, int numStack, Object[] stack) { }
        @Override public void visitMaxs(int maxStack, int maxLocals) { }
        @Override public void visitEnd() { }
    }

    /**
     * 规则 C：先扫一遍这个类，记下所有调用了被禁包的方法（name+desc）；
     * 有命中就重写一遍，把这些方法的方法体换成返回默认值。
     */
    private static byte[] patchAppKitMethods(String className, byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            final Set<String> offenders = new HashSet<String>();
            cr.accept(new ClassVisitor(Opcodes.ASM9) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    if ("<init>".equals(name) || "<clinit>".equals(name)) {
                        return null;   // 构造函数/静态块不参与判定
                    }
                    final String key = name + descriptor;
                    return new MethodVisitor(Opcodes.ASM9) {
                        @Override
                        public void visitMethodInsn(int opcode, String owner, String mName,
                                                    String mDesc, boolean isInterface) {
                            if (isForbiddenOwner(owner)) {
                                offenders.add(key);
                            }
                        }
                        @Override
                        public void visitFieldInsn(int opcode, String owner, String fName, String fDesc) {
                            if (isForbiddenOwner(owner)) {
                                offenders.add(key);
                            }
                        }
                    };
                }
            }, ClassReader.SKIP_DEBUG | ClassReader.SKIP_FRAMES);

            if (offenders.isEmpty()) {
                return null;
            }

            ClassReader cr2 = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr2, ClassWriter.COMPUTE_MAXS);
            cr2.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    if (offenders.contains(name + descriptor)) {
                        System.out.println("[A2IOS-AGENT] 置空 macOS 方法: " + className + "." + name + descriptor);
                        return new EmptyBody(mv, descriptor);
                    }
                    return mv;
                }
            }, 0);
            return cw.toByteArray();
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] 规则 C 改写失败 " + className + ": " + t);
            return null;
        }
    }

    private static boolean isForbiddenOwner(String owner) {
        if (owner == null) {
            return false;
        }
        for (String p : FORBIDDEN_OWNER_PREFIXES) {
            if (owner.startsWith(p)) {
                return true;
            }
        }
        return false;
    }

    /**
     * ★[A2-ANALOG] 26.x 的 KeyboardInput.tick()：在 RETURN 前覆盖 moveVector★
     *
     * <p>vanilla 的 tick() 把按键压成单位向量并 normalized：
     * <pre>
     *   moveVector = new Vec2(leftImpulse, forwardImpulse).normalized();
     * </pre>
     * 这里在它写完之后调用 {@code a2.A2AnalogInput.overrideMoveVector}：
     * 摇杆未激活时原样返回；激活时返回带力度的 {@code new Vec2(left, forward)}，
     * 于是 LocalPlayer 用 {@code getSpeed() * moveVector.x/y} 自然得到连续方向和速度。
     *
     * <p>为什么不在 LocalPlayer/travel 上改：moveVector 是每 tick 唯一重建的输入向量，
     * 覆盖它不会碰键盘/手柄的原有判定，也不需要改任何 movement 常量。
     */
    private static byte[] patchAnalogMoveVector(byte[] classfileBuffer) {
        try {
            ClassReader cr = new ClassReader(classfileBuffer);
            ClassWriter cw = new ClassWriter(cr, ClassWriter.COMPUTE_MAXS);
            final String[] fieldOwner = { null };
            final String[] fieldName = { null };
            final String[] fieldDesc = { null };
            final boolean[] injected = { false };
            cr.accept(new ClassVisitor(Opcodes.ASM9, cw) {
                @Override
                public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                 String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    if (!"()V".equals(descriptor)) {
                        return mv;
                    }
                    return new MethodVisitor(Opcodes.ASM9, mv) {
                        @Override
                        public void visitFieldInsn(int opcode, String owner, String fname, String fdesc) {
                            super.visitFieldInsn(opcode, owner, fname, fdesc);
                            if (opcode == Opcodes.PUTFIELD
                                    && "moveVector".equals(fname)
                                    && "Lnet/minecraft/world/phys/Vec2;".equals(fdesc)) {
                                fieldOwner[0] = owner;
                                fieldName[0] = fname;
                                fieldDesc[0] = fdesc;
                            }
                        }

                        @Override
                        public void visitInsn(int opcode) {
                            if (opcode == Opcodes.RETURN
                                    && fieldOwner[0] != null
                                    && !injected[0]) {
                                injected[0] = true;
                                super.visitVarInsn(Opcodes.ALOAD, 0);
                                super.visitVarInsn(Opcodes.ALOAD, 0);
                                super.visitFieldInsn(Opcodes.GETFIELD, fieldOwner[0],
                                                     fieldName[0], fieldDesc[0]);
                                super.visitMethodInsn(Opcodes.INVOKESTATIC,
                                                      "a2/A2AnalogInput",
                                                      "overrideMoveVector",
                                                      "(Ljava/lang/Object;)Ljava/lang/Object;",
                                                      false);
                                super.visitTypeInsn(Opcodes.CHECKCAST,
                                                    "net/minecraft/world/phys/Vec2");
                                super.visitFieldInsn(Opcodes.PUTFIELD, fieldOwner[0],
                                                     fieldName[0], fieldDesc[0]);
                            }
                            super.visitInsn(opcode);
                        }
                    };
                }
            }, 0);
            if (!injected[0]) {
                return null;
            }
            System.out.println("[A2IOS-AGENT] [A2-ANALOG] moveVector 钩子已注入："
                    + fieldOwner[0] + "." + fieldName[0]);
            return cw.toByteArray();
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] [A2-ANALOG] moveVector 钩子注入失败：" + t);
            return null;
        }
    }

    /** 丢弃原方法体，只写「返回默认值」。 */
    private static final class EmptyBody extends MethodVisitor {

        private final String descriptor;

        EmptyBody(MethodVisitor mv, String descriptor) {
            super(Opcodes.ASM9, mv);
            this.descriptor = descriptor;
        }

        @Override
        public void visitCode() {
            super.visitCode();
            String ret = descriptor.substring(descriptor.indexOf(')') + 1);
            char c = ret.charAt(0);
            switch (c) {
                case 'V':
                    super.visitInsn(Opcodes.RETURN);
                    break;
                case 'Z':
                case 'B':
                case 'C':
                case 'S':
                case 'I':
                    super.visitInsn(Opcodes.ICONST_0);
                    super.visitInsn(Opcodes.IRETURN);
                    break;
                case 'J':
                    super.visitInsn(Opcodes.LCONST_0);
                    super.visitInsn(Opcodes.LRETURN);
                    break;
                case 'F':
                    super.visitInsn(Opcodes.FCONST_0);
                    super.visitInsn(Opcodes.FRETURN);
                    break;
                case 'D':
                    super.visitInsn(Opcodes.DCONST_0);
                    super.visitInsn(Opcodes.DRETURN);
                    break;
                default:   // Lxxx; 或 [xxx
                    super.visitInsn(Opcodes.ACONST_NULL);
                    super.visitInsn(Opcodes.ARETURN);
                    break;
            }
            super.visitMaxs(2, 8);
            super.visitEnd();
        }

        @Override public void visitInsn(int opcode) { }
        @Override public void visitIntInsn(int opcode, int operand) { }
        @Override public void visitVarInsn(int opcode, int varIndex) { }
        @Override public void visitTypeInsn(int opcode, String type) { }
        @Override public void visitFieldInsn(int opcode, String owner, String name, String descriptor) { }
        @Override public void visitMethodInsn(int opcode, String owner, String name, String descriptor, boolean isInterface) { }
        @Override public void visitInvokeDynamicInsn(String name, String descriptor,
                                                    org.objectweb.asm.Handle bsm, Object... bsmArgs) { }
        @Override public void visitJumpInsn(int opcode, Label label) { }
        @Override public void visitLabel(Label label) { }
        @Override public void visitLdcInsn(Object value) { }
        @Override public void visitIincInsn(int varIndex, int increment) { }
        @Override public void visitTableSwitchInsn(int min, int max, Label dflt, Label... labels) { }
        @Override public void visitLookupSwitchInsn(Label dflt, int[] keys, Label[] labels) { }
        @Override public void visitMultiANewArrayInsn(String descriptor, int numDimensions) { }
        @Override public void visitTryCatchBlock(Label start, Label end, Label handler, String type) { }
        @Override public void visitLocalVariable(String name, String descriptor, String signature,
                                                 Label start, Label end, int index) { }
        @Override public void visitLineNumber(int line, Label start) { }
        @Override public void visitFrame(int type, int numLocal, Object[] local, int numStack, Object[] stack) { }
        @Override public void visitMaxs(int maxStack, int maxLocals) { }
        @Override public void visitEnd() { }
    }
}

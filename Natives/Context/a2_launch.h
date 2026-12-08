// ============================================================================
// Natives/runtime/a2_launch.h
// ★ [RT-P1] facade —— 自研 runtime 层对外入口（launchJVM 可切到本层）
//                      （Air2 命名：A2*/a2_*）
// ----------------------------------------------------------------------------
// 方案：D:\CTF\_RUNTIME_REWRITE_PLAN.md §3.3/§3.4/§3.6 + §4（JavaLauncher 退化为 facade）
//
// 单一职责：本文件【只做启动编排】—— 把 R3/R4/R7/R2 串起来并 dispatch 主类 main。
//   不实现参数拼装/路径拼装/日志/VM 加载（分别归 R3/R4/R7/R2）。
//
// 开关（显式边界）：
//   · `RT_P1_RUNTIME=1`   —— 是否切到 runtime 层（读于 a2_launch_runtime_enabled；默认关 ⇒ 旧链）。
//                           真机侧载不可依赖 env ⇒ 亦接受标志文件 $POJAV_HOME/rt_p1_runtime.enable。
//   · `RT_CP_FORM`        —— classpath 形态 A/B（读于本文件边界，显式传给 R3；见 §3.3）。
//   · `RT_VM_STRICT=1`    —— ignoreUnrecognized 收紧为 NO（读于本文件边界）。
//   · `RT_P1_VERBOSE=1`   —— ★[RT-P1I] 逐项细节日志（verbose 桶，默认关）；读于本文件边界。
//                           亦接受设置项 debug.rt_p1_verbose（设置 → 调试）。默认关 ⇒ 正常启动安静。
//   · `RT_P1_STRICT=1`    —— ★[RT-STRICT] 严格回退门（**优先级最高**，读于 a2_launch_strict_enabled）：
//                           ① 强制切到 runtime 链（覆盖 RT_P1_RUNTIME=0/未置）；② 禁止任何回退旧链——
//                           本该回退处直接阻断启动并输出取证（原因 + 文件:行号 + 关键变量值）。
//                           默认关（=保留“回退旧链”安全网，仅打默认可见告警 + 计数）。
//                           亦接受设置项 debug.rt_p1_strict（设置 → 调试；见 PLPreferences.m 注册）。
//   ★ 环境变量只在 facade 边界读一次 → 显式传给下层；下层不读环境、不靠全局状态隐式决定行为。★
//
// 依赖：a2_log(R7) / a2_argbuilder(R3) / a2_resourcepaths(R4) / a2_vmloader(R2) —— 均为 a2_* +
//   系统框架，1:1 可移植。
// ============================================================================
#ifndef A2_LAUNCH_H
#define A2_LAUNCH_H

#import <Foundation/Foundation.h>

// ----------------------------------------------------------------------------
// 输入：facade（launchJVM）在切换点已有的量；可空项由 R4 自行补全或跳过。
// ----------------------------------------------------------------------------
typedef struct {
    NSString *javaHome;           ///< 选中 JRE home（非空）
    NSString *gameDir;            ///< 实例游戏目录 → -Duser.dir
    NSString *userHome;           ///< POJAV_HOME → -Duser.home
    NSString *tmpDir;             ///< 实例 tmp → -Djava.io.tmpdir
    NSString *frameworksPath;     ///< <bundle>/Frameworks（空 ⇒ R4 由 bundlePath 推）
    NSString *librariesPath;      ///< <...>/libraries
    NSString *lwjglDir;           ///< <libraries>/lwjgl-<ver>
    NSString *frontJar;           ///< launchJar 时 classpath 最前的 jar
} A2LaunchInput;

/// facade 开关：环境变量 `RT_P1_RUNTIME=1`（真机侧载另接受标志文件 `$POJAV_HOME/rt_p1_runtime.enable`）
/// 时为真（默认假 ⇒ 走旧链，行为不变）。
/// ★[RT-STRICT] 若 `RT_P1_STRICT=1`（或设置项 debug.rt_p1_strict）⇒ 本函数恒为真（严格模式强制切链）。
BOOL a2_launch_runtime_enabled(void);

/// ★[RT-STRICT] 严格回退门开关（优先级最高）。真值来源：env `RT_P1_STRICT=1` > 设置项
/// `debug.rt_p1_strict`。为真时：强制 runtime 链 + 禁止任何回退旧链（见 a2_fallback_gate）。
BOOL a2_launch_strict_enabled(void);

/// ★[RT-NOAGENT] P2 第一步开关：**不注入 javaagent**（默认关）。真值来源（边界读一次）：
///   env `RT_NO_AGENT=1` ⇒ 开；`=0` ⇒ 关（显式否决其余来源）；
///   未置 ⇒ 标志文件 `$POJAV_HOME/rt_no_agent.enable` 存在 ⇒ 开；
///   否则 ⇒ 设置项 `debug.rt_no_agent`（设置 → 调试；见 PLPreferences.m 注册）。
/// 为真且运行时链生效时，本层在构建 JavaVMInitArgs **之前**移除全部 `-javaagent:*`
/// （含 agent 专属 `-Dmetallum.mc.version=`），其余参数/资源/主类一律不变。
/// 目的：当场量出「没 agent 这条链差哪一步」= P2 路线图首图。
/// ★ 本开关只在 runtime 链（a2_launch_jvm_with_argv）生效——旧链（pJLI_Launch）不经本层，
///   故其 margv 里的 -javaagent 照原样携带；要一并禁掉请用 `RT_P1_STRICT=1` 强制切链。
BOOL a2_launch_no_agent_enabled(void);

/// ★[RT-STRICT] 回退门：facade 在【唯一回退点】（新链返回可回退码、即将 pJLI_Launch）调用一次。
///   · 非严格（默认）：以【默认可见】级别打高亮告警
///       `[RT-STRICT] FALLBACK -> 旧链: 原因=… 源=文件:行号 回退计数=N 取证=…`
///     并返回 0（允许回退 —— 保留安全网）。计数器为进程内自增（同一次启动多次回退可见 #N）。
///   · 严格（RT_P1_STRICT=1）：打 `[RT-STRICT] BLOCK 禁止回退旧链…` + 取证（原因 + 文件:行号 +
///     关键变量值），返回 1（**禁止回退**：facade 必须阻断启动，绝不进旧链）。
/// reason/loc/details 均为 UTF-8 C 串（可空，空则记 "(未提供)"）。
int a2_fallback_gate(const char *reason, const char *loc, const char *details);

/// 运行时层启动：R3 摄取旧 margv → R4 产出并注入资源路径 → ★JLI_Launch 入口（默认）★
/// → JLI 不可用时才回退 JNI_CreateJavaVM（建 VM 后在本层 dispatch 主类 main）。返回值：
///    0  = 成功（JLI 走到 main 结束并 rc=0；或回退路径下主类 main 正常返回）
///   -1  = R3 判定 jarMode（`-jar` 落在主类之前的 JLI 选项区）⇒ facade **须回退旧链**（尚未建 VM）
///         ★[RT-STRICT] 严格模式下不回退：facade 经 a2_fallback_gate 判定后阻断启动。
///   -8  = R3 摄取失败（未解析出主类 / 参数不足）⇒ facade **须回退旧链**（尚未建 VM）
///         ★[RT-STRICT] 同上：严格模式下阻断而非回退。
///   -2  = 主类为空
///   -3  = 未找到 libjvm.dylib（仅回退路径；JLI 入口不需要它）
///   -4  = R2 建 VM 失败（仅回退路径）
///   -9  = ★[VS-GAP][G6] classpath 与 R3 摄取不一致（版本/路径漂移）⇒ **阻断启动**（不得回退）
///   -13 = ★[JLI-LAUNCH] JLI_Launch 已返回但 rc≠0（主类/启动器异常退出）
///   -14 = ★[JLI-LAUNCH] JLI 入口入参非法（javaHome/主类/argv 为空）⇒ 不启动、也不回退
///   -15 = ★[RT-ENTRY] 按次**要求 JLI**，但 JLI 不可用（libjli 打不开 / 缺 JLI_Launch）
///         ⇒ **拒绝回退**到 JNI_CreateJavaVM（要求 JLI 的调用方不能接受静默换路）
///   -16 = ★[RT-ENTRY] 传入的入口策略值不认识 ⇒ 不猜、不按 Auto 处理，直接拒绝启动
///   （★返回码分配★：-10/-11/-12 已被渲染器 / JRE 档位 / GL 桥的阻断码占用，
///     -13/-14 归 JLI 入口，-15/-16 归按次入口策略）
///   -5..-7 = 主类 main dispatch 失败（FindClass/GetStaticMethodID/执行抛异常；仅回退路径）
/// ★ argc 为「条目计数」（含 argv[0]）；argv[0] 应是 "<javaHome>/bin/java"（R3 会丢弃）。
/// ★ 主类之后出现的 `-jar` 不是 JLI 选项（是传给主类的程序参数）⇒ 归 R3 程序参数，不再是 jarMode。
int a2_launch_jvm_with_argv(int argc, const char *const argv[], A2LaunchInput input);

// ----------------------------------------------------------------------------
// ★[RT-ENTRY] 按次 JVM 入口策略★（只给 `A2JvmHostNative.forceEntry` 用）
// ----------------------------------------------------------------------------
/// 为什么需要它：入口分流原先是**进程级**决定（偏好键 `A2ForceJNIPath` × JRE 是否 java-8），
/// 于是「这一次启动必须走 JLI」只能靠改全局偏好 —— 那会变成进程级残留：
/// Pojav 启动设了 JLI，下一次 self 启动就被上一轮影响。按次传入把它变成**参数**，不落任何状态。
///
/// ★取值与 `A2JvmEntryPolicy`（`Air2/Core/Backend/A2BackendRequest.h`）逐值对齐★：
///   Auto=0 / JLI=1 / JNI=2。两处必须同值 —— 桥接层只做 `(int)` 透传，不做映射表；
///   一旦有人单边调值，这里会以 -16 明确失败而不是"差一个枚举还照跑"。
typedef NS_ENUM(int, A2LaunchEntry) {
    /// 原逻辑：偏好键 `A2ForceJNIPath` 显式指定则从它，否则 java-8 ⇒ JLI、现代 ⇒ JNI。
    A2LaunchEntryAuto = 0,
    /// 必须 `JLI_Launch`。JLI 不可用时返回 `-15`，**不回退**。
    A2LaunchEntryJLI  = 1,
    /// 必须 `JNI_CreateJavaVM`。诊断/排障用。
    A2LaunchEntryJNI  = 2,
};

/// 带「按次入口策略」的启动编排。★`entryPolicy == A2LaunchEntryAuto` 时与
/// `a2_launch_jvm_with_argv` 逐字节等价★（后者就是本函数传 Auto 的一行包装）——
/// 这是 self 链「行为不变」的机械保证，不靠人工比对。
int a2_launch_jvm_with_argv_entry(int argc, const char *const argv[],
                                 A2LaunchInput input, int entryPolicy);

/// 本次进程是否已经创建过 JVM（或已经尝试由 JLI 建 VM）。
/// ★进程内 JVM 只能建一次★：游戏退出后 JVM 仍在，第二次启动必须先重启 App。
/// 调用点：Air2/App/A2LauncherRelaunch（点「启动游戏」前的唯一判据）。
int a2_launch_jvm_created(void);

/// 标记「本进程已经尝试建过 VM」。
///
/// ★只给 `A2JvmHost` 用★（ADR-026 / O1）。存在的理由：Pojav 链自己走
/// `JLI_Launch` 建 VM，不经过 `a2_launch_jvm_with_argv`，而后者内部会置位本标志
/// （见 `a2_launch.m` 的两处 `gA2JvmCreated = 1`）。缺了这条缝，Pojav 建完 VM 后
/// 标志仍是 0 ⇒ 用户再点一次启动会二次建 VM ⇒ SIGTRAP。
///
/// 语义是「尝试过」不是「成功」：JLI_Launch 可能在建 VM 之后才失败，那种情况下
/// 进程里同样已经存在 VM，必须按已建处理。
void a2_launch_mark_jvm_created(void);

#endif /* A2_LAUNCH_H */

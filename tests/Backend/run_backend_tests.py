#!/usr/bin/env python3
"""
Air2 tests/Backend —— 后端策略 / 状态机 / 请求 三组单测运行器（★仓内测试入口★）。

做什么：
  用 clang 把 Air2/Core/Backend 下的【真实实现】分别与三个测试文件编译成
  三个 macOS 可执行文件并运行，汇总 PASS/FAIL。

为什么是【真编译 + 真运行】而不是源码扫描：
  本层要锁住的是「1.0~1.12.2 默认 self（lwjglx）」「1.13~1.16.5 只能 pojav」「JRE 由版本推导」
  这三条产品事实。源码扫描只能证明代码「看起来」在查表；只有把
  A2BackendPolicy 真跑一遍、把 decision 真取出来，才能证明「这个版本真的会
  落到这个后端」。而且这一层是唯一不需要真机、不需要 JRE 就能验证的地方
  （Core/Backend 全部 Foundation-only）。

用法：
    python3 tests/Backend/run_backend_tests.py

退出码：0 = 全部通过；1 = 有 FAIL 或工具链/编译失败。
（无 clang / 无 Foundation 的平台无法运行，属预期；请在 macOS 上跑。）
"""
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))          # 仓根
BACKEND = os.path.join(ROOT, "Air2", "Core", "Backend")
JVM = os.path.join(ROOT, "Air2", "Player", "Jvm")

# 被测的【真实】实现（全部 Foundation-only，不含 UIKit）。
IMPL_CAPABILITIES = os.path.join(BACKEND, "A2BackendCapabilities.m")
IMPL_FACTS        = os.path.join(BACKEND, "A2BackendFacts.m")
IMPL_MATRIX       = os.path.join(BACKEND, "A2BackendMatrix.m")
IMPL_POLICY       = os.path.join(BACKEND, "A2BackendPolicy.m")
IMPL_REQUEST      = os.path.join(BACKEND, "A2BackendRequest.m")
IMPL_SESSION      = os.path.join(BACKEND, "A2BackendSession.m")
IMPL_BUILDER      = os.path.join(JVM, "A2BackendRequestBuilder.m")
IMPL_JVM_HOST     = os.path.join(JVM, "A2JvmHost.m")

# 隔离区（Air2/Player/Backends/Pojav/）。★只被单测链接，不进主 target★ ——
# 隔离区不进工程是 O5 的要求，不代表它的纯逻辑不能被测。
# 反过来：正因为它在隔离区里、日常构建完全不碰它，才更需要单测盯着。
POJAV_DIR         = os.path.join(ROOT, "Air2", "Player", "Backends", "Pojav")
# 隔离区的四个子目录：binder / 投影都按裸文件名 import（`PLProfiles.h`、`utils.h`…）。
# ★2026-12-13★：只加 POJAV_DIR（根）时 `#import "PLProfiles.h"` 编不过 ——
# 那份头在 Contract/ 下，而主 target 与语法门都各自加了这四个目录。
POJAV_CONTRACT    = os.path.join(POJAV_DIR, "Contract")
POJAV_CONTEXT     = os.path.join(POJAV_DIR, "Context")
POJAV_SUPPORT     = os.path.join(POJAV_DIR, "Support")
POJAV_RENDERER    = os.path.join(POJAV_DIR, "Renderer")
IMPL_POJAV_PROJ   = os.path.join(POJAV_DIR, "PojavRuntimeProjection.m")
# profile 投影 = 上游 PLProfiles（257 行 / 100 处调用）的「内脏」。
# 它同样是纯逻辑：不吃 UIKit、不读环境、不写盘，所以能被单测直接链接。
IMPL_POJAV_PROFILE = os.path.join(POJAV_DIR, "PojavProfileProjection.m")
# 会话前置绑定 = 环境字典（RuntimeProjection）+ profile 写盘（ProfileProjection）的组合。
# 它自己不含算法，价值在「两件事必须同时成立」——所以要把两个投影都链进来。
IMPL_POJAV_BINDER = os.path.join(POJAV_DIR, "A2PojavSessionBinder.m")
# PLProfiles 现在被 binder 直接调用（写盘后 `+updateCurrent` 让本进程重读），
# 所以 binder 的测试组合必须把它链进来 —— 只加头搜索路径会变成 undefined symbol。
IMPL_PL_PROFILES  = os.path.join(POJAV_CONTRACT, "PLProfiles.m")
# 内存档位投影 = 上游 A2MemorySettings（内存模型）的「形状翻译」（ADR-030 决定 2）。
# 它只调 A2LaunchMemory 的预算函数，自己不实现公式 ⇒ 也要把那个实现链进来。
IMPL_POJAV_MEMORY = os.path.join(POJAV_DIR, "PojavMemoryProjection.m")

# config.json 值合法性判据（Core/Settings/A2SettingsValue）。纯 Foundation，可单独链接。
SETTINGS          = os.path.join(ROOT, "Air2", "Core", "Settings")
IMPL_SETTINGS_VALUE = os.path.join(SETTINGS, "A2SettingsValue.m")

# Utils 叶子层（A2LaunchMemory = 「-Xmx 怎么算」的唯一实现）。纯 Foundation。
UTILS             = os.path.join(ROOT, "Air2", "Utils")
IMPL_LAUNCH_MEMORY = os.path.join(UTILS, "A2LaunchMemory.m")
# 启动链跨层契约常量 + front 顺序判据（A2LaunchFrontPrefersOwnGlfw）。
# 纯 Foundation，无对象依赖 ⇒ 可单独链接。
IMPL_LAUNCH_CONTRACT = os.path.join(UTILS, "A2LaunchContract.m")

# 后端协议与门面所在目录（Air2/Player/Backends/A2GameBackend.h + A2PojavBackend.*）。
BACKENDS          = os.path.join(ROOT, "Air2", "Player", "Backends")
IMPL_POJAV_BACKEND = os.path.join(BACKENDS, "A2PojavBackend.m")
# Pojav argv 组装（S5a）。★放主 target、不放隔离区★：它是新写的适配层
# （不是搬来的上游代码），门面要调它 ⇒ 必须进包 ⇒ 必须能被主 target 编到。
IMPL_POJAV_ARGV    = os.path.join(BACKENDS, "A2PojavArgvBuilder.m")
# 门面的外层装配 + 只读探测（provider 注入 / diagnosticLine）。
# ★它必须进这份链接清单★：否则测试里 `installEnablementProvider` 无符号，
# 而「开关链路通不通」正是设备回来第一件要判的事（DEVICE-TEST-PLAN T3）。
IMPL_POJAV_DIAG    = os.path.join(BACKENDS, "A2PojavBackendDiagnostics.m")
# 诊断层用 A2Log 打判据行（★真机要看的是它落进 lastlog.txt★，NSLog 不进那份文件）。
# A2Log.m 全静态自包含（路径/机型/控制台都走 static helper），不牵 UIKit ⇒ 可进命令行测试。
IMPL_LOG           = os.path.join(UTILS, "A2Log.m")

# 每项：(可执行文件名, 它需要的实现文件, 测试文件)
PROGRAMS = [
    # 链接 request：capabilities/policy 的 description 与判据行要调
    # A2JvmEntryPolicyName（定义在 A2BackendRequest.m）—— 少了它链接期就缺符号。
    ("backend_policy_tests",
     [IMPL_CAPABILITIES, IMPL_FACTS, IMPL_MATRIX, IMPL_POLICY, IMPL_REQUEST],
     os.path.join(HERE, "backend_policy_tests.m")),
    ("backend_session_tests",
     [IMPL_SESSION],
     os.path.join(HERE, "backend_session_tests.m")),
    ("backend_request_tests",
     [IMPL_REQUEST],
     os.path.join(HERE, "backend_request_tests.m")),
    # ADR-026 / O1：JVM 唯一所有者。这一组锁的是「必崩」级行为
    # （二次建 VM ⇒ SIGTRAP），真机几乎不可能稳定复现。
    # ★IMPL_LOG 必带★：B-4.6 之后 `markExternalJvmCreated` 要打一行判据
    # （`[A2JVM] 外部建 VM 已记账`），少了 A2Log.m 链接期就缺 `_OBJC_CLASS_$_A2Log`。
    ("jvm_host_tests",
     [IMPL_REQUEST, IMPL_JVM_HOST, IMPL_LOG],
     os.path.join(HERE, "jvm_host_tests.m")),
    ("request_builder_tests",
     [IMPL_BUILDER],
     os.path.join(HERE, "request_builder_tests.m")),
    # Phase 4.1：Pojav 路径/环境投影。上游 33 处 getenv("POJAV_HOME") 各自 fallback，
    # 错了不崩，只让 -Duser.home 拿到 "(null)"、存档写到别处 —— 只能靠断言挡。
    ("pojav_runtime_projection_tests",
     [IMPL_POJAV_PROJ],
     os.path.join(HERE, "pojav_runtime_projection_tests.m")),
    # Phase 4.1 续：profile 投影（账号/实例/设置 ⇒ launcher_profiles.json）。
    # 锁住「设置里改了渲染器没生效」「javaVersion 被 0 盖掉」「别名版本判不出主版本」
    # 这三类静默错。
    ("pojav_profile_projection_tests",
     [IMPL_POJAV_PROFILE],
     os.path.join(HERE, "pojav_profile_projection_tests.m")),
    # 会话前置绑定（B-4.7 第一步）：环境 + profile 写盘。
    # 失败形态全是「不崩、只是现象怪」：存档写到别处 / 版本 ID 变空 / 写盘静默跳过。
    ("pojav_session_binder_tests",
     [IMPL_POJAV_BINDER, IMPL_POJAV_PROJ, IMPL_POJAV_PROFILE, IMPL_PL_PROFILES],
     os.path.join(HERE, "pojav_session_binder_tests.m")),
    # 内存档位投影：锁住「-Xmx 太小 ⇒ 进世界 OOM」「-Xmx 太大 ⇒ jetsam 静默 kill」
    # 这两类**不报错**的失败，顺带把 ADR-030 记的「本仓比上游保守」钉成断言。
    ("pojav_memory_projection_tests",
     [IMPL_POJAV_MEMORY, IMPL_LAUNCH_MEMORY],
     os.path.join(HERE, "pojav_memory_projection_tests.m")),
    # Pojav argv 组装：request → 命令行。这一类错**全部不报错**
    # （classpath 两处 ⇒ HotSpot 静默取后者；-Xmx 两处 ⇒ 设置里改的内存"不生效"；
    #  javaHome 相对路径 ⇒ 摸到 /bin/java）。只能在启动前一刻拒掉。
    ("pojav_argv_builder_tests",
     [IMPL_POJAV_ARGV, IMPL_REQUEST],
     os.path.join(HERE, "pojav_argv_builder_tests.m")),
    # Pojav 门面三态（S5b）：关 / 开但 request 非法 / 开且能启动。
    # 这一步**没有真机可验**，所以把"启动前的全部判断"钉死：关闭态不碰 native、
    # 非法 request 不进 native、入口策略必须是 JLI(1)、环境在调用前已生效。
    ("pojav_backend_tests",
     [IMPL_CAPABILITIES, IMPL_REQUEST, IMPL_POJAV_BACKEND, IMPL_POJAV_ARGV,
      IMPL_POJAV_DIAG, IMPL_LOG, IMPL_JVM_HOST],
     os.path.join(HERE, "pojav_backend_tests.m")),
    # ★端到端数据流★：facts → policy → decision → request → 门面。
    # 单组全绿但拼起来错，唯一可能就是「中间漏抄了一个字段」（尤其 entryPolicy）。
    ("backend_flow_tests",
     [IMPL_CAPABILITIES, IMPL_FACTS, IMPL_MATRIX, IMPL_POLICY, IMPL_REQUEST,
      IMPL_POJAV_BACKEND, IMPL_POJAV_ARGV, IMPL_JVM_HOST, IMPL_LOG],
     os.path.join(HERE, "backend_flow_tests.m")),
    # config.json 的「值能不能写进去」判据。上游 Pojav 的 PLPreferences 是万能
    # 对象 get/set，天然会塞 NSDate/NSData；而 A2Settings 的失败方式是整次保存
    # 静默丢失（不是只丢那个键）。这是 B-3 接线前必须钉住的一层。
    ("settings_value_tests",
     [IMPL_SETTINGS_VALUE],
     os.path.join(HERE, "settings_value_tests.m")),
    # front 项顺序（自研 GLFW ⇄ LWJGL 补丁 jar）。失败形态只在真机上出现
    # （26.2 NoSuchMethodError / 1.12.2 ExceptionInInitializerError），且日志不指向
    # classpath ⇒ 必须用单测把「哪个档该谁在前」钉在构建期。
    ("front_order_tests",
     [IMPL_LAUNCH_CONTRACT],
     os.path.join(HERE, "front_order_tests.m")),
    # 后端协议的形状看门狗。协议头没有实现、也没人 import —— 也就是说它
    # **从不参与编译**。这个 mock 实现让它被编一次，并且一旦有人给协议加
    # 第四个 required 方法，这里会缺实现而直接编不过。
    ("backend_protocol_tests",
     [IMPL_CAPABILITIES, IMPL_REQUEST, IMPL_POJAV_BACKEND, IMPL_POJAV_ARGV, IMPL_JVM_HOST,
      IMPL_LOG],
     os.path.join(HERE, "backend_protocol_tests.m")),
]

INCLUDE_DIRS = [BACKEND, JVM, BACKENDS, POJAV_DIR,
                POJAV_CONTRACT, POJAV_CONTEXT, POJAV_SUPPORT, POJAV_RENDERER,
                SETTINGS, UTILS,
                # ★Natives/Context★：`a2_launch.h`（A2LaunchInput）。门面与门面单测都要它 ——
                # 门面必须把 javaHome 装进这个结构体，JLI 才能定位 libjli（ADR-033）。
                # 只加头搜索路径，不链接任何 native 实现（门面仍然只经 A2JvmHost 建 VM）。
                os.path.join(ROOT, "Natives", "Context")]


def find_clang():
    clang = shutil.which("clang")
    if clang:
        return clang
    xcrun = shutil.which("xcrun")
    if xcrun:
        try:
            out = subprocess.run([xcrun, "-f", "clang"], capture_output=True, text=True)
            if out.returncode == 0 and out.stdout.strip():
                return out.stdout.strip()
        except Exception:
            pass
    return None


def build_and_run(clang, name, impls, test_file, tmpdir):
    """编译并运行一个测试程序。返回 (passed, failed, ok)。"""
    binary = os.path.join(tmpdir, name)
    includes = []
    for inc in INCLUDE_DIRS:
        includes += ["-I", inc]

    sources = list(impls) + [test_file]
    cmd = [clang, "-fobjc-arc", "-Wall", "-Wno-unused-parameter"] + includes + \
          ["-framework", "Foundation", "-framework", "CoreFoundation",
           "-o", binary] + sources

    print("\n--- %s ---" % name)
    print("compile: clang -fobjc-arc -I Air2/Core/Backend ... -o %s" % name)
    ci = subprocess.run(cmd, capture_output=True, text=True)
    if ci.stderr.strip():
        print("--- clang 输出 ---")
        print(ci.stderr.strip())
    if ci.returncode != 0:
        print("!! 编译失败（rc=%d）" % ci.returncode)
        return 0, 0, False

    run = subprocess.run([binary], capture_output=True, text=True)
    out = run.stdout + run.stderr
    sys.stdout.write(out)

    passed = sum(1 for ln in out.splitlines() if ln.startswith("PASS"))
    failed = sum(1 for ln in out.splitlines() if ln.startswith("FAIL"))
    print("[runner] %s：PASS=%d FAIL=%d" % (name, passed, failed))

    if failed or run.returncode != 0:
        return passed, failed, False
    if passed == 0:
        print("[runner] %s 未解析到任何用例，视为失败" % name)
        return 0, 0, False
    return passed, failed, True


def check_headers_standalone(clang, tmpdir):
    """每个头文件单独编译一次（-x objective-c-header）。

    为什么需要这一步：单测是按「.m 文件组」编译的，某个 .h 缺 import 时，只要
    同一编译单元里别的 .m 先 import 了那个依赖，就会「碰巧编过」。
    实测过一次：`A2BackendPolicy.h` 用了 `A2JvmThreadPolicy` 却没 import
    `A2BackendRequest.h`，本文件的单测全绿（因为 policy 的 .m 自己 import 了），
    直到有人单独 include 那个头才炸 —— 而那个「有人」可能是别的 target。

    头文件自洽是 Objective-C 里最容易退化、也最容易用一次编译就守住的性质。
    """
    # ★两个目录都查★：`A2PojavBackend.h` 在 Player/Backends，只查 Core/Backend
    # 会让它成为「唯一没人单独编过的头文件」—— 而它恰好 import 了协议头。
    targets = []
    # 隔离区的头也一起查：它们同样「只被单测组编过」，缺 import 一样会退化
    # （PojavProfileProjection.h 目前只依赖 Foundation，但这条不该靠人记住）。
    for d in (BACKEND, BACKENDS, POJAV_DIR):
        if not os.path.isdir(d):
            continue
        for name in sorted(f for f in os.listdir(d) if f.endswith(".h")):
            targets.append((d, name))
    if not targets:
        print("[headers] 没找到头文件，跳过")
        return True

    failed = []
    for d, name in targets:
        # ★用与程序同一套 INCLUDE_DIRS★：写死三个目录会让「隔离区 import 了 Utils
        #   叶子层」这种合法依赖在自检里炸（PojavMemoryProjection.h → A2LaunchMemory.h
        #   就是这么被抓出来的：程序编得过、头自检过不去，因为两处 include 路径不同）。
        includes = []
        for inc in INCLUDE_DIRS:
            includes += ["-I", inc]
        cmd = [clang, "-fsyntax-only", "-x", "objective-c-header", "-fobjc-arc"] + \
              includes + [os.path.join(d, name)]
        p = subprocess.run(cmd, capture_output=True, text=True)
        if p.returncode != 0:
            failed.append((os.path.join(os.path.basename(d), name), p.stderr))

    if failed:
        print("\n[headers] ✗ %d / %d 个头文件不能独立编译：" % (len(failed), len(targets)))
        for name, err in failed:
            print("\n--- %s ---" % name)
            for ln in [l for l in err.splitlines() if l.strip()][:8]:
                print("  " + ln)
        return False

    print("[headers] ✓ %d 个头文件均可独立编译" % len(targets))
    return True


def main():
    missing = []
    for _, impls, test_file in PROGRAMS:
        for src in list(impls) + [test_file]:
            if not os.path.exists(src):
                missing.append(src)
    if missing:
        for src in missing:
            print("缺少源文件: %s" % src)
        return 1

    clang = find_clang()
    if not clang:
        print("找不到 clang（本测试需在装有 Xcode 命令行工具的 macOS 上运行）")
        return 1
    print("clang = %s" % clang)

    tmpdir = tempfile.mkdtemp(prefix="a2backend_tests_")

    headers_ok = check_headers_standalone(clang, tmpdir)

    total_pass = 0
    total_fail = 0
    all_ok = headers_ok
    for name, impls, test_file in PROGRAMS:
        passed, failed, okflag = build_and_run(clang, name, impls, test_file, tmpdir)
        total_pass += passed
        total_fail += failed
        all_ok = all_ok and okflag

    print("\n[runner] 合计：PASS=%d FAIL=%d" % (total_pass, total_fail))
    if not all_ok:
        print("[runner] 存在失败项 ✗")
        return 1
    print("[runner] 全部通过 ✓")
    return 0


if __name__ == "__main__":
    sys.exit(main())

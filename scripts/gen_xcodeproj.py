#!/usr/bin/env python3
"""
生成 Air2.xcodeproj/project.pbxproj

为什么不手写：pbxproj 是 Xcode 的内部格式，结构严格、UUID 到处引用，
手写几乎必错且难排查。用脚本生成，源文件列表从磁盘扫描，
新增文件不用手动改工程。

用法：
    python3 scripts/gen_xcodeproj.py
"""
import os
import sys
import hashlib
import subprocess

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROJECT_NAME = "Air2"
# ★并存测试用的包标识★ 末尾 `.1` 不是笔误：iOS 判断「装的是不是同一个 App」只看
#   CFBundleIdentifier，同 id 安装会直接覆盖旧包（旧包的容器、实例、日志一起被替换）。
#   加 `.1` ⇒ 变成一个独立 App，可以与原包同时装在一台设备上，方便「新版 vs 旧版」
#   当场对照。代价是全新容器：UserDefaults（自研链开关、JVM 入口、内存设置）与
#   Documents 里的实例都不会继承，需要重新设置/导入。
#   ★发布前改回 "dev.airdevs.air2"★（`scripts/package_ipa_cmake.sh` 与 pbxproj 都读这里）。
BUNDLE_ID = "dev.airdevs.air2.1"
DEPLOYMENT_TARGET = "14.0"
MARKETING_VERSION = "0.1.0"


def _git_build_version():
    """CFBundleVersion = 当前提交的短 hash（git rev-parse --short=7 HEAD）。

    为什么不再写死 "1"：真机上版本串变成「0.1.0（1）」，包和提交对不上 ——
    排查真机问题时只能靠日志时间猜是哪一次构建。而且 "1" 长得像一个合法版本号，
    最难被发现（上一版就是这么漏出去的）。
    ★唯一来源★：Air2/Info.plist 里 CFBundleVersion 必须写成 $(CURRENT_PROJECT_VERSION)，
    这个常量随之写进 pbxproj 的 CURRENT_PROJECT_VERSION；plist 里若再写死一个字面量，
    Xcode 会原样采用它 ⇒ 变量被盖掉（这就是「恒为 1」的根因）。
    非 git 环境（导出 tarball / 没有 .git）⇒ 退回 "0" 并告警；绝不再退回 "1"
    （1 会被当成真版本号，等于把问题藏起来）。
    """
    try:
        out = subprocess.run(["git", "-C", ROOT, "rev-parse", "--short=7", "HEAD"],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             timeout=10, check=False)
        if out.returncode == 0:
            short = out.stdout.decode("utf-8", "replace").strip()
            if short:
                return short
        sys.stderr.write("gen_xcodeproj: git rev-parse 不可用 ⇒ CFBundleVersion=0\n")
    except Exception as exc:   # 缺 git / 权限问题都不该让工程生成失败
        sys.stderr.write("gen_xcodeproj: git 调用失败（%s）⇒ CFBundleVersion=0\n" % exc)
    return "0"


# 构建号 = 提交短 hash（Air2/Info.plist 的 CFBundleVersion 引用它，见上）。
BUILD_VERSION = _git_build_version()

# 参与编译的源码根目录。原脚本只扫 Air2/，于是 Natives/ 下的自研启动链
# （a2_launch / a2_argbuilder / a2_vmloader …）永远进不了 target ⇒ 编了也不进包。
# 现在两端都扫：Air2（应用主体）与 Natives（原生层）——同一 target、同一 Sources 阶段。
SOURCE_ROOTS = ("Air2", "Natives")

# ★不进主 target 的目录★（仓根相对路径）。目前只有 Pojav 隔离区一项。
# 它由 `scripts/check_pojav_quarantine.py` 做语法检查，将来单独建 target。
# 判据是**位置**而不是文件名：隔离区的边界就是目录，按名字跳会漏掉
# 「有人把上游文件复制回 Player/」这种情况。
EXCLUDED_SOURCE_DIRS = (
    "Air2/Player/Backends/Pojav",
)

# ★B-4 白名单：隔离区里允许进编译的文件★（docs/B4-POJAV-CONTEXT-COMPILE.md）
#
# 为什么需要：`JavaLauncher.m` 是真正跑 MC 的启动器，而 O1（建 VM 只许走 A2JvmHost）
# 要求它编进 App 才能交出最后一跳。但它满身 Pojav 标识符，移出隔离区会违反
# `verify_backend_boundary.py` 的 R1（判据是位置）。
# ⇒ 折中：**文件不挪，只放开编译**。依赖方向仍由 lint 管（那里没有白名单）。
#
# ★只许加「必须编进 App 才能工作」的文件★，不要因为「顺手」把上游文件放进来：
# 每多一个，主 target 的编译面和链接面就多一份，而这些文件没有主 target 的单测保护。
EXTRA_INCLUDED_SOURCE_FILES = (
    "Air2/Player/Backends/Pojav/Context/JavaLauncher.m",
    "Air2/Player/Backends/Pojav/Contract/LauncherPreferences.m",
    "Air2/Player/Backends/Pojav/Contract/PLProfiles.m",
    "Air2/Player/Backends/Pojav/Support/PLLogOutputView.m",
    "Air2/Player/Backends/Pojav/Support/ios_uikit_bridge.m",
    # ★B-4.5：JavaLauncher 的实现闭包★ —— 只加「它真的会调到、且没有别的实现」的三个。
    #   · utils.m         —— `localize()` 等 22 处调用；
    #   · AmeLaunchProgress.m —— 启动阶段上报（`AmeLaunchProgressSetStage`）；
    #   · ZinkConfig.m    —— 渲染器环境注入（JavaLauncher 调它的 getter）。
    # 判据是「链接期 undefined symbol」，不是「看着相关」：每多一个都要能在
    # CI 的链接错误里指出对应的符号，否则就是顺手带进来的编译面。
    "Air2/Player/Backends/Pojav/Contract/utils.m",
    "Air2/Player/Backends/Pojav/Contract/AmeLaunchProgress.m",
    "Air2/Player/Backends/Pojav/Renderer/ZinkConfig.m",
    # JavaLauncher 的内存档位走投影（ADR-030），不是上游的 A2MemorySettings。
    "Air2/Player/Backends/Pojav/PojavMemoryProjection.m",
    # B-4.5：越狱环境遗留符号的桩（沙盒里这些动作不存在，见文件头表格）。
    "Air2/Player/Backends/Pojav/Contract/PojavLegacyCompat.m",
    # ★B-4.7 第一批：会话前置绑定 + 它依赖的两个投影★
    #   binder 本身不含算法，但它必须能调投影 ⇒ 三者同批进 target，
    #   否则就是「有调用点、符号却不在包里」的链接错。
    "Air2/Player/Backends/Pojav/A2PojavSessionBinder.m",
    "Air2/Player/Backends/Pojav/PojavRuntimeProjection.m",
    "Air2/Player/Backends/Pojav/PojavProfileProjection.m",
    # 协调方：把「实例参数 → 一次真的启动」串起来（调上游 launchJVM）。
    # ★它现在是「可调用」而不是「已调用」★：接线要动 A2LaunchSession 的启动编排，
    #   而那一步必须与 surface 同批（否则起得来也没画面）。
    "Air2/Player/Backends/Pojav/A2PojavLaunchCoordinator.m",
)

# ★B-4：隔离区的头搜索路径★ —— 只为让上面 5 个文件里的裸 import
# （`"utils.h"` / `"PLProfiles.h"` / `"ios_uikit_bridge.h"` …）能解析。
# ★这不是「允许主 target 反向依赖隔离区」★：方向仍由 lint R1/R2 管。
POJAV_INCLUDE_DIRS = [
    # ★根目录必须在内★：`PojavMemoryProjection.h` / `PojavProfileProjection.h` 就放在
    #   `Air2/Player/Backends/Pojav/` 下（不在任何子目录），而 JavaLauncher 是裸 import。
    #   2026-12-13 的编译错 `'PojavMemoryProjection.h' file not found` 就是漏了这一条。
    "$(SRCROOT)/Air2/Player/Backends/Pojav",
    "$(SRCROOT)/Air2/Player/Backends/Pojav/Contract",
    "$(SRCROOT)/Air2/Player/Backends/Pojav/Context",
    "$(SRCROOT)/Air2/Player/Backends/Pojav/Support",
    "$(SRCROOT)/Air2/Player/Backends/Pojav/Renderer",
]

# [A2-INTEGRATION] 第三方 mbedTLS（Apache-2.0）—— TLS-PSK 隧道后端。
# 头在 Libraries/ThirdParty/mbedtls/include；静态库链接见下方 MBEDTLS_LDFLAGS。
MBEDTLS_INCLUDE_DIR = "$(SRCROOT)/Libraries/ThirdParty/mbedtls/include"

# 原生层的头搜索路径：Natives 代码按「裸文件名」互相引用
# （`#include "jni.h"`、`#import "a2_log.h"`、`#import "A2JITEnvironment.h"`），
# 而这些文件分处 Natives/Context 与 Natives/Support ⇒ 需要把各目录加入搜索路径。
NATIVES_INCLUDE_DIRS = [
    "$(SRCROOT)/Natives",
    "$(SRCROOT)/Natives/Context",
    "$(SRCROOT)/Natives/Controls",
    "$(SRCROOT)/Natives/Support",
    # Natives/Renderer：a2_renderer.h 被 Bridge 的 A2LaunchRunner.m 以裸文件名引用（[RENDER-WIRE]）。
    "$(SRCROOT)/Natives/Renderer",
    # Natives/Input：自研 GLFW 窗口/事件/输入层（[A2-OWNGLFW-NATIVE-1]）。
    # a2_own_glfw_bridge.m 以裸文件名 #include "a2_glfw_window.h"，须能被解析。
    "$(SRCROOT)/Natives/Input",
    "$(SRCROOT)/Natives/OwnGlfw",
    # 内建 JIT：A2StikJITProvider.m 以裸文件名 #import "A2StikJITBridge.h"。
    "$(SRCROOT)/Natives/StikJIT",
    # [A2-INTEGRATION] 第三方 mbedTLS 头（TLS-PSK 隧道后端；<mbedtls/ssl.h> 等）。
    MBEDTLS_INCLUDE_DIR,
]

# ----------------------------------------------------------------------------
# Java 启动核心（JavaApp/）随包阶段
# ----------------------------------------------------------------------------
# 为什么是「脚本阶段」而不是把 jar 列进 Resources 阶段：
#   jar 是构建产物，生成 pbxproj 时它在磁盘上还不存在，而 collect_resources() 是按
#   磁盘现状扫描的 —— 列进去会让 verify_pbxproj.py 判「工程声明路径在磁盘上不存在」。
#   脚本阶段既能把 jar 编出来又能拷进 bundle，且不依赖生成时的文件存在性。
# 拷贝目标：<Air2.app>/Java/{air2-launch.jar, air2-lwjgl-patch.jar}（IPA 内为 Payload/Air2.app/Java/…）。
JAVA_PHASE_NAME = "Build Java Launch Core"
JAVA_JAR_NAME = "air2-launch.jar"
# ★决策（org.lwjgl.* 补丁类归属）★：补丁类在 Java 侧、独立 jar，随包到同一目录；
# Bridge 组 classpath 时把它放在最前（先于 libs/lwjgl-<ver>/*）。见 docs/ARCHITECTURE.md [LWJGL-PATCH]。
JAVA_PATCH_JAR_NAME = "air2-lwjgl-patch.jar"
# ★自研 GLFW 最小集 jar★（[A2-OWNGLFW-1]）：覆盖官方 org.lwjgl.glfw.GLFW / Callbacks /
# GLFWNativeCocoa，必须与补丁 jar 同列 classpath 最前（A2LaunchRunner 按 jar 名自动加入 front 项）。
JAVA_OWNGLFW_JAR_NAME = "air2-ownglfw.jar"
# ★Pojav 后端 Java 核心★（ADR-026 §6.5）：25 个 `net/kdt/**` 顶层类，独立 jar、独立源根。
#   为什么不并进主 jar：主 jar 的 `verify` 断言「包内 0 处 net/kdt/pojavlaunch」——
#   那是「Java 侧已是自研」的机器判据。并进去就得删判据，删了就再没东西挡
#   「自研类被 Pojav 类悄悄顶替」。两个 jar ⇒ 两条判据同时成立。
#   运行期 classpath（Pojav 会话）= air2-launch.jar : air2-pojav-core.jar : air2-lwjgl-patch.jar
#   （第三个是实测补的：Pojav 的 Java 侧 import org.lwjgl.glfw.CallbackBridge，
#     iOS 上能用的实现在补丁 jar 里）。
JAVA_POJAV_JAR_NAME = "air2-pojav-core.jar"
JAVA_PHASE_SCRIPT = (
    "set -e\n"
    "cd \"$SRCROOT/JavaApp\"\n"
    "BOOT=$(/usr/libexec/java_home -v 1.8 2>/dev/null || true)\n"
    "make -s all BOOTJDK=\"$BOOT\"\n"          # all ⇒ air2-launch.jar + air2-lwjgl-patch.jar
    "make -s verify BOOTJDK=\"$BOOT\"\n"
    "make -s verify-lwjgl BOOTJDK=\"$BOOT\"\n"
    # 自研 GLFW 最小集：编译 + 薄 JNI 对齐 + 包内自证 + native⇄Java 事件通道对齐（缺一即失败）
    "make -s verify-ownglfw BOOTJDK=\"$BOOT\"\n"
    # Pojav 后端 Java 核心：25 个顶层类 + 主类在 + 无自研类混入（三条判据，缺一即失败）。
    # ★放在拷贝之前★：jar 编不出来就不该让构建继续走到「拷一个旧文件」。
    "make -s verify-pojav BOOTJDK=\"$BOOT\"\n"
    # CONTENTS_FOLDER_PATH 在 -target 构建下可能为空 ⇒ 显式兜底，避免把 jar 写到
    # BUILT_PRODUCTS_DIR 根上（那样 IPA 里没有它，且构建不报错 —— 静默失败最难查）。
    "CFP=\"$CONTENTS_FOLDER_PATH\"\n"
    "[ -n \"$CFP\" ] || CFP=\"Air2.app\"\n"
    "DEST=\"$BUILT_PRODUCTS_DIR/$CFP/Java\"\n"
    "mkdir -p \"$DEST\"\n"
    "cp -f build/" + JAVA_JAR_NAME + " \"$DEST/\"\n"
    "test -f \"$DEST/" + JAVA_JAR_NAME + "\"\n"
    "cp -f build/" + JAVA_PATCH_JAR_NAME + " \"$DEST/\"\n"
    "test -f \"$DEST/" + JAVA_PATCH_JAR_NAME + "\"\n"
    "cp -f build/" + JAVA_OWNGLFW_JAR_NAME + " \"$DEST/\"\n"
    "test -f \"$DEST/" + JAVA_OWNGLFW_JAR_NAME + "\"\n"
    "cp -f build/" + JAVA_POJAV_JAR_NAME + " \"$DEST/\"\n"
    "test -f \"$DEST/" + JAVA_POJAV_JAR_NAME + "\"\n"
    "echo \"note: Java 启动核心 -> $DEST/" + JAVA_JAR_NAME + "\"\n"
    "echo \"note: LWJGL 补丁类 -> $DEST/" + JAVA_PATCH_JAR_NAME + "\"\n"
    "echo \"note: 自研 GLFW 最小集 -> $DEST/" + JAVA_OWNGLFW_JAR_NAME + "\"\n"
    "echo \"note: Pojav 后端 Java 核心 -> $DEST/" + JAVA_POJAV_JAR_NAME + "\"\n"
)


def pbx_escape_script(text):
    """转义 pbxproj 里 shellScript 的字符串字面量（反斜杠、引号、换行、制表）。"""
    return (text.replace("\\", "\\\\")
                .replace('"', '\\"')
                .replace("\n", "\\n")
                .replace("\t", "\\t"))

# ----------------------------------------------------------------------------
# 运行时随包阶段（★防石山：只搬「启动必需 + 必要渲染器」★）
# ----------------------------------------------------------------------------
# 为什么不走 Resources 阶段 / Copy Files 阶段：
#   · 启动链对「目标子目录」有硬要求，Resources 阶段表达不了（它只会把文件平铺到 app 根）：
#       - 渲染器 + LWJGL native → <App>/Frameworks   （-Djava.library.path 指向它，
#                                                     Natives/Context/a2_resourcepaths.m:117）
#       - LWJGL jar            → <App>/libs/lwjgl-<ver>（a2_resourcepaths.m 的 <lwjglDir>/* 尾项）
#       - JVM 运行时           → <App>/java_runtimes/<ver>（a2_vmloader.m:15-27 解析
#                                                     <javaHome>/lib/server/libjvm.dylib）
#   · 且 JRE 体量 ~119 MB，走 Xcode 资源管线得不偿失。
#   ⇒ 用一个独立脚本阶段显式 cp（与已有「Build Java Launch Core」同款做法）。
#   ★本函数与 collect_resources() / scan_sources() 完全解耦★：只新增，不改公共段落。
#
# 源：
#   · Libraries/Renderers/*.dylib 与 Libraries/Frameworks/lib* —— 随仓（BSD-3 / GPL-3，见 docs/DEPENDENCIES.md）
#   · Libraries/Frameworks/sfpew/*.dylib —— 随仓（LGPL-3.0）；★源在子目录、落点平铺★，
#     见 ① 的注释（1.13–1.16.5 的唯一对口渲染器）
#   · Libraries/Jars/lwjgl-*/      —— 随仓（BSD-3）
#   · Libraries/java_runtimes/     —— ★不入 git★（119 MB「防石山」）；由 scripts/stage_runtime.sh
#                                     从本地 Amethyst 构建产物就位（★不上云★）。
# 缺失处理：JRE 缺失只告警不失败（同树其它任务可能未就位；本单的包内断言负责兜底）。
RUNTIME_PHASE_NAME = "Stage Runtime Bundle"


def runtime_stage_script():
    """生成「运行时随包」脚本阶段的 shell 脚本（目标路径与启动链约定一一对应）。"""
    lines = [
        "set -e",
        'APP="$BUILT_PRODUCTS_DIR/$CONTENTS_FOLDER_PATH"',
        'LIB="$SRCROOT/Libraries"',
        'mkdir -p "$APP/Frameworks" "$APP/libs" "$APP/java_runtimes"',
        # ① 渲染器 + LWJGL native → <App>/Frameworks（= -Djava.library.path）
        #   ★第三个通配（Frameworks/sfpew/*.dylib）是 2026-12-08 补的★：sfpew 的产物在
        #   `Libraries/Frameworks/sfpew/` 这一层**子目录**里，前两个通配都够不着它 ⇒
        #   1.13–1.16.5 段唯一对口的渲染器（固定管线→GLSL）连包都进不去，后端再就绪也起不来
        #   （docs/COMPAT-MATRIX.md §1 与 §2.1）。★落点必须平铺到 Frameworks/★：
        #   `a2_sfpew_host_load(frameworksPath)` 传的就是 `<App>/Frameworks`，不接受子目录。
        'for f in "$LIB"/Renderers/*.dylib "$LIB"/Frameworks/lib* "$LIB"/Frameworks/sfpew/*.dylib; do',
        '  [ -f "$f" ] || continue',
        '  cp -f "$f" "$APP/Frameworks/"',
        'done',
        # ①a 包内自证：sfpew 必须在包里（★防「通配写错但没人发现」★—— 这条缺失只会在
        #     真机选 SFPEW 时表现为「包内缺 Frameworks/libSimpleFPEWrapper.dylib」，
        #     而那时已经在测试现场了）。体积下限挡「空文件/占位文件」。
        'if [ ! -f "$APP/Frameworks/libSimpleFPEWrapper.dylib" ]; then',
        '  echo "error: 包内缺 Frameworks/libSimpleFPEWrapper.dylib —— 1.13–1.16.5 将无法启动（见 COMPAT-MATRIX §1）" >&2',
        '  exit 1',
        'fi',
        'if [ "$(wc -c < "$APP/Frameworks/libSimpleFPEWrapper.dylib")" -lt 1000000 ]; then',
        '  echo "error: Frameworks/libSimpleFPEWrapper.dylib 体积异常（<1MB，疑似占位文件）" >&2',
        '  exit 1',
        'fi',
        # ①b [RENDER-SEL] 渲染器的 .framework 依赖（GL4ES → ANGLE：libEGL / libGLESv2）
        #     ★为什么单独一段★：上面那段只搬**文件**（`[ -f ]`），.framework 是**目录**，
        #     会被 `[ -f ] || continue` 跳过 ⇒ 兼容底渲染器 dlopen 时会因 @rpath 解析不到
        #     这两个库而失败。这里按目录整棵 cp -R，语义与 ① 相同（只定目标目录）。
        'for d in "$LIB"/Frameworks/*.framework; do',
        '  [ -d "$d" ] || continue',
        '  rm -rf "$APP/Frameworks/$(basename "$d")"',
        '  cp -R "$d" "$APP/Frameworks/$(basename "$d")"',
        'done',
        # ② LWJGL jar → <App>/libs/lwjgl-<ver>/
        # 图标：直接放进 .app 根（actool 在无模拟器 runtime 的机器上不可用）
        # JIT 脚本：StikDebug 只认 script-name=universal.js ⇒ 把我们的脚本复制成这个名字
        'if [ -f "Assets/Air2JIT69.js" ]; then cp -f "Assets/Air2JIT69.js" "$APP"/UniversalJIT26.js; cp -f "Assets/Air2JIT69.js" "$APP"/universal.js; cp -f "Assets/Air2JIT69.js" "$APP"/Air2JIT69.js; fi',
        # ★Extension 脚本（= tree510 UniversalJIT26Extension.js，字节一致）★：
        #   老 Air 的建 VM 前闰门拿到哨兵 0x690000E0 之后必须下发它（把 legacyCommands[0x69]
        #   换成真建区）+ 设 detachAfterFirstBr，否则 libjvm 讨 JIT 区时无人建区 ⇒ 首帧 SIGBUS。
        #   ★少拷这一份 = 闰门走「degraded mode」，包内自证必须查到这里★。
        'if [ -f "Assets/Air2JIT69Ext.js" ]; then cp -f "Assets/Air2JIT69Ext.js" "$APP"/UniversalJIT26Extension.js; cp -f "Assets/Air2JIT69Ext.js" "$APP"/Air2JIT69Ext.js; fi',
        # 图标：仓库根下的 Air2/Assets/AppIcons（不依赖 $SRC 变量；该脚本在仓库根执行）
        'cp -f "Air2/Assets/AppIcons"/*.png "$APP"/ 2>/dev/null || true',
        'for d in "$LIB"/Jars/lwjgl-*; do',
        '  [ -d "$d" ] || continue',
        '  mkdir -p "$APP/libs/$(basename "$d")"',
        '  cp -f "$d"/*.jar "$APP/libs/$(basename "$d")/"',
        'done',
        # ②b agent jar → <App>/libs/（-javaagent 的落地路径；metallum_agent 是 Metal 后端的唯一入口）
        'if [ -d "$LIB/Agent" ]; then',
        '  for f in "$LIB"/Agent/*.jar; do',
        '    [ -f "$f" ] || continue',
        '    cp -f "$f" "$APP/libs/"',
        '  done',
        'fi',
        # ②b1 ★pojav 运行期依赖：gson + lwjgl 补丁 → <App>/libs/★
        #   `JavaLauncher` 的 classpath 只认 `<App>/libs/*.jar` + `libs/lwjgl-<ver>/*`，
        #   而 pojav 的 Java 侧需要两样本仓自己没在 libs/ 放的东西：
        #     · com.google.gson        —— `Tools.<clinit>` 第一行就 `new GsonBuilder()`
        #     · org.lwjgl.glfw.CallbackBridge —— 在 `air2-lwjgl-patch.jar` 里（官方 LWJGL 没有）
        #   ★缺 gson 的真机现象（2026-12-13 21:21）★：
        #     NoClassDefFoundError: com/google/gson/GsonBuilder
        #       at net.kdt.pojavlaunch.Tools.<clinit>(Tools.java:59)
        #       at net.kdt.pojavlaunch.PojavLauncher.launchMinecraft(PojavLauncher.java:94)
        #   —— 注意它发生在 `launchMinecraft` 里，说明入口/JVM/参数全都对了，
        #      只差「classpath 少一个 jar」。
        'if [ -d "$SRCROOT/JavaApp/libs/others" ]; then',
        '  for f in "$SRCROOT"/JavaApp/libs/others/*.jar; do',
        '    [ -f "$f" ] || continue',
        '    cp -f "$f" "$APP/libs/"',
        '  done',
        'fi',
        'if [ -f "$APP/Java/air2-lwjgl-patch.jar" ]; then',
        '  cp -f "$APP/Java/air2-lwjgl-patch.jar" "$APP/libs/"',
        'fi',
        # ②b1a 包内自证：上面两个 jar 缺任何一个，真机都会在 JVM 深处才失败
        #   （gson ⇒ Tools.<clinit>；CallbackBridge ⇒ 建窗那一步），归因成本极高。
        'if ! ls "$APP"/libs/gson-*.jar >/dev/null 2>&1; then',
        '  echo "error: 包内缺 libs/gson-*.jar —— pojav 的 Tools.<clinit> 会 NoClassDefFoundError" >&2',
        '  exit 1',
        'fi',
        'if [ ! -f "$APP/libs/air2-lwjgl-patch.jar" ]; then',
        '  echo "error: 包内缺 libs/air2-lwjgl-patch.jar —— org.lwjgl.glfw.CallbackBridge 无法解析" >&2',
        '  exit 1',
        'fi',
        # ②b2 ★Pojav 主 jar → <App>/libs/launcher.jar★
        #   `JavaLauncher` 的 classpath 根写死要 `<App>/libs/launcher.jar`（上游 Pojav 布局），
        #   而本仓的主类产物在 `Java/<air2-pojav-core.jar>`（上一阶段 Build Java Launch Core 生成；
        #   两个 phase 的顺序是「先 Build 后 Stage」，所以这里一定已经存在）。
        #   缺它的真机现象（2026-12-13）：弹「该包没有正确打包（JavaApp 未编译或 libs/ 未注入）」
        #   + `[POJAV-LAUNCH] launchJVM 返回 rc=1`（CP-GUARD 的第一道闸门）。
        #   ★只复制、不改名源文件★：`Java/` 那份给自研链用，`libs/` 这份给 pojav 用。
        'if [ -f "$APP/Java/air2-pojav-core.jar" ]; then',
        '  mkdir -p "$APP/libs"',
        '  cp -f "$APP/Java/air2-pojav-core.jar" "$APP/libs/launcher.jar"',
        '  echo "note: libs/launcher.jar <- Java/air2-pojav-core.jar"',
        'fi',
        # ②c 光影包资源 → <App>/Assets/shaderpacks/
        #   ★2026-11-14★ metallum 的 PackHost 从 Bundle.main.resourceURL/Assets/shaderpacks
        #   读取 pack.json 与 fragment.metal；此前没有任何打包规则，全靠手工往 IPA 里塞。
        'if [ -d "$SRCROOT/Assets/shaderpacks" ]; then',
        '  mkdir -p "$APP/Assets"',
        '  rm -rf "$APP/Assets/shaderpacks"',
        '  cp -R "$SRCROOT/Assets/shaderpacks" "$APP/Assets/shaderpacks"',
        '  echo "note: shaderpacks -> $APP/Assets/shaderpacks"',
        'fi',
        # ③ JVM 运行时 → <App>/java_runtimes/<ver>/
        'if [ -d "$LIB/java_runtimes" ]; then',
        '  for r in "$LIB"/java_runtimes/*; do',
        '    [ -d "$r" ] || continue',
        '    rm -rf "$APP/java_runtimes/$(basename "$r")"',
        '    cp -R "$r" "$APP/java_runtimes/$(basename "$r")"',
        '  done',
        'else',
        '  echo "warning: Libraries/java_runtimes 缺失 —— 先跑 scripts/stage_runtime.sh 再出包" >&2',
        'fi',
        'echo "note: runtime bundle -> $APP/{Frameworks,libs,java_runtimes}"',
    ]
    return "\n".join(lines) + "\n"


# libterracotta 是「可选二进制依赖」（工程内无 libterracotta.xcframework）。
# A2Multiplayer.m 以 __attribute__((weak)) 声明其 C ABI，但现代 ld64 对
# 「任何库都不提供」的符号即使声明为 weak 也不放行 ⇒ 链接期须显式 -Wl,-U,<sym>
# 放行未定义符号；运行期缺库时这些函数指针为 NULL，
# [A2Multiplayer checkAvailable] 返回 NO（UI 如实显示「联机组件未就绪」）。
TERRACOTTA_UNDEFINED_SYMS = [
    "_terracotta_ios_start",
    "_terracotta_ios_get_state",
    "_terracotta_ios_set_waiting",
    "_terracotta_ios_set_scanning",
    "_terracotta_ios_start_host_with_port",
    "_terracotta_ios_set_guesting",
    "_terracotta_ios_verify_room_code",
    "_terracotta_ios_get_metadata",
    "_terracotta_ios_free_string",
]


# [A2-INTEGRATION] 第三方 mbedTLS（Apache-2.0）静态库 —— TLS-PSK 隧道后端
# （Natives/Support/a2_tlspsk_mbedtls.m 用；见 docs/DEPENDENCIES.md）。
# ★随仓预编译★（Libraries/ThirdParty/mbedtls/lib/*.a），
# 由 scripts/build_mbedtls_ios.sh 在 Mac 上离线重建（★不上云、不引入包管理器★）。
# 链接顺序固定 mbedtls → mbedx509 → mbedcrypto（被依赖者靠后）。
MBEDTLS_LDFLAGS = [
    "-L$(SRCROOT)/Libraries/ThirdParty/mbedtls/lib",
    "-lmbedtls",
    "-lmbedx509",
    "-lmbedcrypto",
]


def target_ldflags():
    """目标的 OTHER_LDFLAGS：
      ① ★导出 main★：macOS libjli 二段式启动靠 dlsym(RTLD_DEFAULT,"main")
         回调宿主 main；不导出则报 "could not find executable"；
      ② terracotta 未定义符号放行（既有）；
      ③ [A2-INTEGRATION] 第三方 mbedTLS 静态库（TLS-PSK 隧道后端）。
    """
    # ★2026-12-05 lastlog-65★：`-exported_symbol,_main` 是白名单，会把
    #   JNI 入口（Java_org_lwjgl_glfw_GLFW_nInit / pojavInit 等）全部压成
    #   local `t`，Java 侧表现为 UnsatisfiedLinkError: GLFW.nInit()Z。
    #   改成 -export_dynamic 保留全部默认可见性的 native 入口；main 仍是
    #   全局符号，JLI 二段式 dlsym(RTLD_DEFAULT,"main") 不受影响。
    items = ['"-Wl,-export_dynamic"']
    # 内建 JIT 的 Swift 桥（A2StikJITBridge.swift）当前**不参与构建**：
    #   · 全仓无任何代码直接调用 a2_stikjit_*（A2StikJITProvider 走运行时 dlopen
    #     加载 StikJIT.framework；A2StikJITBridge.h 仅声明，只依赖 stdint/stddef）；
    #   · 主线 cace9bd 在生成器里加了 `$(OBJROOT)/stikjit/A2StikJITBridge.o`，却
    #     没有任何步骤生成它（注释所指的 CMakeLists 段落并不存在）⇒ 链接期直接
    #     "clang: error: no such file or directory: ...A2StikJITBridge.o"，构建必红。
    # 故这里不链接桥对象 / framework：构建行为回到基线（基线无这些 flag 且 CI 绿）。
    # ★将来接线时★：先补一个 Run Script / swiftc 步骤把 A2StikJITBridge.swift 编到
    #   $(OBJROOT)/stikjit/，再在此恢复 -F / -weak_framework / .o 三项。
    items += ['"-Wl,-U,%s"' % s for s in TERRACOTTA_UNDEFINED_SYMS]
    items += ['"%s"' % s for s in MBEDTLS_LDFLAGS]
    return "(\n\t\t\t\t\t" + ",\n\t\t\t\t\t".join(items) + ",\n\t\t\t\t)"


def uid(*parts):
    """由内容生成稳定的 24 位十六进制 UUID。

    用确定性哈希而不是随机数：重新生成工程时 UUID 不变，
    git diff 才不会因为 UUID 抖动而炸开。
    """
    h = hashlib.sha1("|".join(parts).encode()).hexdigest()
    return h[:24].upper()


def collect_resources():
    """
    收集需要打进 app 包的资源。

    当前只处理 Assets/ 下的 .xcassets（图标、颜色集）。
    本地化文件（.lproj）将来也在这里收集。
    """
    resources = []
    assets_dir = os.path.join(ROOT, "Assets")
    if not os.path.isdir(assets_dir):
        return resources
    for entry in sorted(os.listdir(assets_dir)):
        if entry.startswith("."):
            continue
        full = os.path.join(assets_dir, entry)
        # 资源目录（.xcassets 资产目录 / .lproj 本地化）或散落的资源文件。
        # 后者用于 Air2JIT69.js（自包含 JIT 脚本，必须随包下发）。
        # ★临时开关 A2_SKIP_ASSETS=1★ 跳过资产目录（actool 在没有模拟器 runtime 的机器上
        #   会报 "No available simulator runtimes" 并让整包编不过）。跳过 ⇒ app 用系统默认图标，
        #   其它功能不受影响；等装好 runtime 或换机器后去掉该环境变量即可恢复。
        if entry.endswith(".xcassets") and os.environ.get("A2_SKIP_ASSETS") == "1":
            print("[gen] 跳过资产目录:", entry)
            continue
        if entry.endswith(".xcassets") or entry.endswith(".lproj") or os.path.isfile(full):
            # 归一化为 POSIX 分隔符：Windows 下 os.path.join 会产出反斜杠，
            # 后续 group_tree() 按 "/" 切分，反斜杠会让所有路径落进空路径孤儿组
            resources.append(os.path.join("Assets", entry).replace(os.sep, "/"))
    return resources


def scan_sources():
    """扫描 SOURCE_ROOTS（Air2/ 与 Natives/）下的所有编译单元与头文件

    ★排除 Pojav 隔离区★（ADR-026 / O5）：`Air2/Player/Backends/Pojav/` 下的
    上游代码有自己的一套符号（`JavaLauncher` / `SurfaceViewController` /
    `PLProfiles` …）和一份自己的 `main` 入口，直接并进主 target 会立刻撞车
    （重复符号、两个 main、UIApplicationMain 被抢）。

    隔离区的代码由 `scripts/check_pojav_quarantine.py` 单独做语法检查，
    将来由一个**独立 target** 编译（Phase 5 接 facade 时建）。

    注意这里是「按目录跳过」而不是「按文件名跳过」：判据必须是位置，
    因为隔离区的边界就是位置 —— 按名字跳的话，哪天有人把 `PLProfiles.m`
    复制回 Player/ 就会被悄悄编进去。
    """
    impl, headers = [], []
    for top in SOURCE_ROOTS:
        base = os.path.join(ROOT, top)
        if not os.path.isdir(base):
            continue
        for dirpath, _, files in os.walk(base):
            rel_dir = os.path.relpath(dirpath, ROOT).replace(os.sep, "/")
            dir_excluded = any(rel_dir == ex or rel_dir.startswith(ex + "/")
                               for ex in EXCLUDED_SOURCE_DIRS)
            for f in sorted(files):
                rel_file = os.path.relpath(os.path.join(dirpath, f), ROOT).replace(os.sep, "/")
                # ★隔离区默认跳过，B-4 白名单逐个放行★（含同名 .h：放进 group 才能被索引）。
                if dir_excluded:
                    stem, _ = os.path.splitext(rel_file)
                    if (rel_file not in EXTRA_INCLUDED_SOURCE_FILES
                            and (stem + ".m") not in EXTRA_INCLUDED_SOURCE_FILES):
                        continue
                if f.endswith(".m") or f.endswith(".mm"):
                    impl.append(os.path.relpath(os.path.join(dirpath, f), ROOT).replace(os.sep, "/"))
                elif f.endswith(".h"):
                    headers.append(os.path.relpath(os.path.join(dirpath, f), ROOT).replace(os.sep, "/"))
    return sorted(impl), sorted(headers)


def group_tree(paths):
    """把平铺的文件路径展开成完整的目录集合。

    注意：不能只收集「有文件的目录」。像 Air2/Core/Path 这种，
    它的父目录 Air2/Core 本身可能没有文件，但必须也建出组来，
    否则 Path 组会成为孤立的、没有被引用的对象，
    Xcode 也找不到它的相对路径。
    """
    groups = {}
    for p in paths:
        parts = p.split("/")
        # 逐级补出所有祖先目录（不含文件名）
        for i in range(1, len(parts)):
            d = "/".join(parts[:i])
            groups.setdefault(d, [])
        # 文件挂到它所在的目录
        group = "/".join(parts[:-1])
        groups.setdefault(group, []).append(p)
    return groups


def build():
    impl_files, header_files = scan_sources()
    all_files = impl_files + header_files

    if not impl_files:
        print("错误：没有找到任何 .m 源文件", file=sys.stderr)
        return 1

    L = []
    add = L.append

    # ---------------- 头部 ----------------
    add("// !$*UTF8*$!")
    add("{")
    add("\tarchiveVersion = 1;")
    add("\tclasses = {")
    add("\t};")
    add("\tobjectVersion = 56;")
    add("\tobjects = {")
    add("")

    # ---------------- PBXBuildFile ----------------
    add("/* Begin PBXBuildFile section */")
    for f in impl_files:
        u = uid("buildfile", f)
        name = os.path.basename(f)
        add(f"\t\t{u} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {uid('fileref', f)} /* {name} */; }};")
    # 资源文件也要有 BuildFile 条目，否则只在 Resources 阶段列出而不会被打包
    for rpath in collect_resources():
        u = uid("buildfile", rpath)
        name = os.path.basename(rpath)
        add(f"\t\t{u} /* {name} in Resources */ = {{isa = PBXBuildFile; fileRef = {uid('fileref', rpath)} /* {name} */; }};")
    add("/* End PBXBuildFile section */")
    add("")

    # ---------------- PBXFileReference ----------------
    add("/* Begin PBXFileReference section */")

    app_ref = uid("fileref", "PRODUCT", PROJECT_NAME)
    add(f"\t\t{app_ref} /* {PROJECT_NAME}.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = {PROJECT_NAME}.app; sourceTree = BUILT_PRODUCTS_DIR; }};")

    plist_ref = uid("fileref", "Info.plist")
    add(f"\t\t{plist_ref} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = \"<group>\"; }};")

    for f in all_files:
        u = uid("fileref", f)
        name = os.path.basename(f)
        if f.endswith(".h"):
            ftype = "sourcecode.c.h"
        else:
            ftype = "sourcecode.c.objc"
        # path 一律加引号：文件名可能含 + - # 等字符
        #（如 A2LauncherViewController+Actions.m），
        # 不加引号会让 Xcode 的旧式 plist 解析器在遇到特殊字符时中断
        add(f"\t\t{u} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ftype}; path = \"{name}\"; sourceTree = \"<group>\"; }};")

    # 资源文件的引用（.xcassets 用 folder.assetcatalog 类型，Xcode 才会编译成 Assets.car）
    for rpath in collect_resources():
        u = uid("fileref", rpath)
        name = os.path.basename(rpath)
        if name.endswith(".xcassets"):
            ftype = "folder.assetcatalog"
        elif name.endswith(".js"):
            ftype = "sourcecode.javascript"
        else:
            ftype = "file"
        add(f"\t\t{u} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ftype}; path = \"{rpath}\"; sourceTree = \"<group>\"; }};")
    add("/* End PBXFileReference section */")
    add("")

    # ---------------- PBXFrameworksBuildPhase ----------------
    frameworks_phase = uid("phase", "frameworks")
    add("/* Begin PBXFrameworksBuildPhase section */")
    add(f"\t\t{frameworks_phase} /* Frameworks */ = {{")
    add("\t\t\tisa = PBXFrameworksBuildPhase;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t};")
    add("/* End PBXFrameworksBuildPhase section */")
    add("")

    # ---------------- PBXGroup ----------------
    add("/* Begin PBXGroup section */")

    main_group = uid("group", "main")
    products_group = uid("group", "Products")

    # 目录组：按真实目录层级嵌套。Air2/ 与 Natives/ 各自一棵子树，都挂在主组下。
    groups = group_tree(all_files)
    all_dirs = sorted(set(list(groups.keys()) + list(SOURCE_ROOTS)), key=lambda x: (x.count("/"), x))
    dir_group_ids = {g: uid("group", g) for g in all_dirs}

    add(f"\t\t{main_group} = {{")
    add("\t\t\tisa = PBXGroup;")
    add("\t\t\tchildren = (")
    for top in SOURCE_ROOTS:
        add(f"\t\t\t\t{dir_group_ids[top]} /* {top} */,")
    add(f"\t\t\t\t{products_group} /* Products */,")
    add("\t\t\t);")
    add("\t\t\tsourceTree = \"<group>\";")
    add("\t\t};")
    add("")

    add(f"\t\t{products_group} /* Products */ = {{")
    add("\t\t\tisa = PBXGroup;")
    add("\t\t\tchildren = (")
    add(f"\t\t\t\t{app_ref} /* {PROJECT_NAME}.app */,")
    add("\t\t\t);")
    add("\t\t\tname = Products;")
    add("\t\t\tsourceTree = \"<group>\";")
    add("\t\t};")
    add("")

    # 目录组：按真实目录层级嵌套。
    #
    # 关键：PBXGroup 的 path 是相对父组的。之前我把所有目录都平铺挂在
    # Air2 组下、path 只写目录名，Xcode 拼出来是 Air2/Version/，
    # 而实际文件在 Air2/UI/Screens/Version/ —— 于是报
    # "Build input file cannot be found"。
    # 必须按真实层级逐层嵌套，每层 path 只写自己那一级。
    # （groups / all_dirs / dir_group_ids 已在主组处算好，Air2 与 Natives 各自一棵子树。）

    def child_groups(g):
        """g 的直接子目录组"""
        out = []
        prefix = g + "/"
        for g2 in sorted(groups.keys()):
            if g2.startswith(prefix) and "/" not in g2[len(prefix):]:
                out.append(g2)
        return out

    for g in all_dirs:
        gid = dir_group_ids[g]
        name = os.path.basename(g)

        add(f"\t\t{gid} /* {name} */ = {{")
        add("\t\t\tisa = PBXGroup;")
        add("\t\t\tchildren = (")

        # 该目录下的文件
        for f in groups.get(g, []):
            add(f"\t\t\t\t{uid('fileref', f)} /* {os.path.basename(f)} */,")

        # Air2 根组额外挂 Info.plist
        if g == "Air2":
            add(f"\t\t\t\t{plist_ref} /* Info.plist */,")

        # 直接子目录组
        for cg in child_groups(g):
            cname = os.path.basename(cg)
            add(f"\t\t\t\t{dir_group_ids[cg]} /* {cname} */,")

        add("\t\t\t);")
        add(f"\t\t\tpath = {name};")
        add("\t\t\tsourceTree = \"<group>\";")
        add("\t\t};")
        add("")

    # Air2 根组额外挂 Products
    # （上面已输出，这里改用它作为主组的孩子）
    # 见下方 main_group 定义处

    add("/* End PBXGroup section */")
    add("")

    # ---------------- PBXNativeTarget ----------------
    target = uid("target", PROJECT_NAME)
    sources_phase = uid("phase", "sources")
    resources_phase = uid("phase", "resources")
    java_phase = uid("phase", "java-launch-core")
    runtime_phase = uid("phase", "runtime-stage")
    project_obj = uid("project", PROJECT_NAME)

    add("/* Begin PBXNativeTarget section */")
    add(f"\t\t{target} /* {PROJECT_NAME} */ = {{")
    add("\t\t\tisa = PBXNativeTarget;")
    add(f"\t\t\tbuildConfigurationList = {uid('cfglist', 'target')} /* Build configuration list for PBXNativeTarget \"{PROJECT_NAME}\" */;")
    add("\t\t\tbuildPhases = (")
    add(f"\t\t\t\t{sources_phase} /* Sources */,")
    add(f"\t\t\t\t{frameworks_phase} /* Frameworks */,")
    add(f"\t\t\t\t{resources_phase} /* Resources */,")
    add(f"\t\t\t\t{java_phase} /* {JAVA_PHASE_NAME} */,")
    add(f"\t\t\t\t{runtime_phase} /* {RUNTIME_PHASE_NAME} */,")
    add("\t\t\t);")
    add("\t\t\tbuildRules = (")
    add("\t\t\t);")
    add("\t\t\tdependencies = (")
    add("\t\t\t);")
    add(f"\t\t\tname = {PROJECT_NAME};")
    add(f"\t\t\tproductName = {PROJECT_NAME};")
    add(f"\t\t\tproductReference = {app_ref} /* {PROJECT_NAME}.app */;")
    add("\t\t\tproductType = \"com.apple.product-type.application\";")
    add("\t\t};")
    add("/* End PBXNativeTarget section */")
    add("")

    # ---------------- PBXProject ----------------
    add("/* Begin PBXProject section */")
    add(f"\t\t{project_obj} /* Project object */ = {{")
    add("\t\t\tisa = PBXProject;")
    add("\t\t\tattributes = {")
    add("\t\t\t\tBuildIndependentTargetsInParallel = 1;")
    add("\t\t\t\tLastUpgradeCheck = 1600;")
    add("\t\t\t\tTargetAttributes = {")
    add(f"\t\t\t\t\t{target} = {{")
    add("\t\t\t\t\t\tCreatedOnToolsVersion = 16.0;")
    add("\t\t\t\t\t};")
    add("\t\t\t\t};")
    add("\t\t\t};")
    add(f"\t\t\tbuildConfigurationList = {uid('cfglist', 'project')} /* Build configuration list for PBXProject \"{PROJECT_NAME}\" */;")
    add("\t\t\tcompatibilityVersion = \"Xcode 14.0\";")
    add("\t\t\tdevelopmentRegion = \"zh-Hans\";")
    add("\t\t\thasScannedForEncodings = 0;")
    add("\t\t\tknownRegions = (")
    add("\t\t\t\t\"zh-Hans\",")
    add("\t\t\t\ten,")
    add("\t\t\t\tBase,")
    add("\t\t\t);")
    add(f"\t\t\tmainGroup = {main_group};")
    add(f"\t\t\tproductRefGroup = {products_group} /* Products */;")
    add("\t\t\tprojectDirPath = \"\";")
    add("\t\t\tprojectRoot = \"\";")
    add("\t\t\ttargets = (")
    add(f"\t\t\t\t{target} /* {PROJECT_NAME} */,")
    add("\t\t\t);")
    add("\t\t};")
    add("/* End PBXProject section */")
    add("")

    # ---------------- PBXResourcesBuildPhase ----------------
    # 收集 Assets/ 下的资源目录（.xcassets 与散落的 bundle 文件）。
    # 图标、本地化都在这里，不加入 Resources 阶段的话不会打进 app 包。
    resource_files = collect_resources()
    add("/* Begin PBXResourcesBuildPhase section */")
    add(f"\t\t{resources_phase} /* Resources */ = {{")
    add("\t\t\tisa = PBXResourcesBuildPhase;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    for rpath in resource_files:
        add(f"\t\t\t\t{uid('buildfile', rpath)} /* {os.path.basename(rpath)} in Resources */,")
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t};")
    add("/* End PBXResourcesBuildPhase section */")
    add("")

    # ---------------- PBXShellScriptBuildPhase ----------------
    # Java 启动核心：编 → 自证（jar 内不得有 Pojav/Boardwalk 类）→ 拷进 Air2.app/Java/。
    add("/* Begin PBXShellScriptBuildPhase section */")
    add(f"\t\t{java_phase} /* {JAVA_PHASE_NAME} */ = {{")
    add("\t\t\tisa = PBXShellScriptBuildPhase;")
    add("\t\t\talwaysOutOfDate = 1;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    add("\t\t\t);")
    add("\t\t\tinputPaths = (")
    add("\t\t\t);")
    add(f"\t\t\tname = \"{JAVA_PHASE_NAME}\";")
    add("\t\t\toutputPaths = (")
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t\tshellPath = /bin/sh;")
    add(f"\t\t\tshellScript = \"{pbx_escape_script(JAVA_PHASE_SCRIPT)}\";")
    add("\t\t};")
    add("")
    # 运行时随包阶段：把 Libraries/ 下「启动必需 + 必要渲染器」放进 <App>/{Frameworks,libs,java_runtimes}。
    # ★独立函数 runtime_stage_script()，不改上面的 Java 阶段与任何公共段落。★
    add(f"\t\t{runtime_phase} /* {RUNTIME_PHASE_NAME} */ = {{")
    add("\t\t\tisa = PBXShellScriptBuildPhase;")
    add("\t\t\talwaysOutOfDate = 1;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    add("\t\t\t);")
    add("\t\t\tinputPaths = (")
    add("\t\t\t);")
    add(f"\t\t\tname = \"{RUNTIME_PHASE_NAME}\";")
    add("\t\t\toutputPaths = (")
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t\tshellPath = /bin/sh;")
    add(f"\t\t\tshellScript = \"{pbx_escape_script(runtime_stage_script())}\";")
    add("\t\t};")
    add("/* End PBXShellScriptBuildPhase section */")
    add("")

    # ---------------- PBXSourcesBuildPhase ----------------
    add("/* Begin PBXSourcesBuildPhase section */")
    add(f"\t\t{sources_phase} /* Sources */ = {{")
    add("\t\t\tisa = PBXSourcesBuildPhase;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    for f in impl_files:
        add(f"\t\t\t\t{uid('buildfile', f)} /* {os.path.basename(f)} in Sources */,")
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t};")
    add("/* End PBXSourcesBuildPhase section */")
    add("")

    # ---------------- XCBuildConfiguration ----------------
    def common_settings(is_target):
        s = {}
        # ★只编真机★ 不写这条时 actool 会同时编 iphonesimulator 变体；
        #   Mac 没装模拟器 runtime 就报 "No available simulator runtimes"（真机 IPA 不受影响）。
        s.update({
            "SUPPORTED_PLATFORMS": "iphoneos",
        })
        if is_target:
            s.update({
                # AppIcon 尚未设计 —— 当前 Assets 里没有图标集。
                # 不设 ASSETCATALOG_COMPILER_APPICON_NAME，actool 就不会
                # 强制要求图标，编译能过；装到设备上显示系统默认图标。
                # 设计好图标后放进 Assets/Images.xcassets/AppIcon.appiconset，
                # 并在这里加回这一行。
                "CODE_SIGN_STYLE": "Automatic",
                # ★ 保留原生层符号：Air2/Bridge 目前为空（启动链尚未接线），
                #   a2_launch_* / A2ArgBuilder 等**暂时没有调用者**，
                #   而 Xcode Release 默认 DEAD_CODE_STRIPPING=YES ⇒ 链接期把这些
                #   入口整段剥掉，产物包里扫不到（「编了也不进包」）。这里关闭
                #   dead_strip，确保原生层真正随包；待 Bridge 接线后即可恢复默认。
                "DEAD_CODE_STRIPPING": "NO",
                # ★ 导出宿主 main★：macOS libjli 二段式启动要 dlsym(RTLD_DEFAULT,"main")。
                #   Xcode 默认 GCC_SYMBOLS_PRIVATE_EXTERN=YES 会把 main 变成 private extern，
                #   dlsym 找不到 ⇒ "could not find executable ... error locating main entrypoint"。
                "GCC_SYMBOLS_PRIVATE_EXTERN": "NO",
                # ★ 脚本阶段要跑 make/javac 并把 jar 写进 .app ⇒ 必须关掉用户脚本沙箱，
                #   否则 Xcode 26 默认在沙箱里执行脚本，写 $BUILT_PRODUCTS_DIR 会被拒。
                "ENABLE_USER_SCRIPT_SANDBOXING": "NO",
                # 原生层头搜索路径（Natives 代码按裸文件名互相引用）。
                "HEADER_SEARCH_PATHS": "(\n\t\t\t\t\t\"$(inherited)\",\n\t\t\t\t\t"
                    + ",\n\t\t\t\t\t".join('"%s"' % d
                                          for d in list(NATIVES_INCLUDE_DIRS) + list(POJAV_INCLUDE_DIRS))
                    + ",\n\t\t\t\t)",
                "CURRENT_PROJECT_VERSION": BUILD_VERSION,
                "GENERATE_INFOPLIST_FILE": "NO",
                "INFOPLIST_FILE": "Air2/Info.plist",
                "LD_RUNPATH_SEARCH_PATHS": '(\n\t\t\t\t\t"$(inherited)",\n\t\t\t\t\t"@executable_path/Frameworks",\n\t\t\t\t)',
                "OTHER_LDFLAGS": target_ldflags(),
                "MARKETING_VERSION": MARKETING_VERSION,
                "PRODUCT_BUNDLE_IDENTIFIER": BUNDLE_ID,
                "PRODUCT_NAME": "$(TARGET_NAME)",
                "SWIFT_EMIT_LOC_STRINGS": "YES",
                "TARGETED_DEVICE_FAMILY": "1,2",
            })
        else:
            s.update({
                "ALWAYS_SEARCH_USER_PATHS": "NO",
                "CLANG_ANALYZER_NONNULL": "YES",
                "CLANG_ENABLE_MODULES": "YES",
                "CLANG_ENABLE_OBJC_ARC": "YES",
                "CLANG_WARN_BLOCK_CAPTURE_AUTORELEASING": "YES",
                "CLANG_WARN_BOOL_CONVERSION": "YES",
                "CLANG_WARN_DOCUMENTATION_COMMENTS": "YES",
                "CLANG_WARN_EMPTY_BODY": "YES",
                "CLANG_WARN_ENUM_CONVERSION": "YES",
                "CLANG_WARN_INT_CONVERSION": "YES",
                "CLANG_WARN_UNREACHABLE_CODE": "YES",
                "COPY_PHASE_STRIP": "NO",
                "ENABLE_STRICT_OBJC_MSGSEND": "YES",
                "GCC_C_LANGUAGE_STANDARD": "gnu17",
                "GCC_NO_COMMON_BLOCKS": "YES",
                "GCC_WARN_UNDECLARED_SELECTOR": "YES",
                "GCC_WARN_UNINITIALIZED_AUTOS": "YES",
                "GCC_WARN_UNUSED_FUNCTION": "YES",
                "GCC_WARN_UNUSED_VARIABLE": "YES",
                "IPHONEOS_DEPLOYMENT_TARGET": DEPLOYMENT_TARGET,
                "SDKROOT": "iphoneos",
            })
        return s

    def emit_config(uuid_str, name, settings, comment):
        add(f"\t\t{uuid_str} /* {comment} */ = {{")
        add("\t\t\tisa = XCBuildConfiguration;")
        add("\t\t\tbuildSettings = {")
        for k in sorted(settings.keys()):
            v = settings[k]
            # 字符串值一律加引号。旧式 plist 里不加引号的值
            # 遇到 $( ) @ / 等字符会解析失败。
            if isinstance(v, str) and not v.startswith(("(", '"')):
                v = '"' + v + '"'
            add(f"\t\t\t\t{k} = {v};")
        add("\t\t\t};")
        add(f"\t\t\tname = {name};")
        add("\t\t};")

    add("/* Begin XCBuildConfiguration section */")

    dbg_proj = uid("cfg", "project", "Debug")
    rel_proj = uid("cfg", "project", "Release")
    dbg_tgt = uid("cfg", "target", "Debug")
    rel_tgt = uid("cfg", "target", "Release")

    proj_dbg = common_settings(False)
    proj_dbg.update({
        "DEBUG_INFORMATION_FORMAT": "dwarf",
        "ENABLE_TESTABILITY": "YES",
        "GCC_DYNAMIC_NO_PIC": "NO",
        "GCC_OPTIMIZATION_LEVEL": "0",
        "GCC_PREPROCESSOR_DEFINITIONS": '(\n\t\t\t\t\t"DEBUG=1",\n\t\t\t\t\t"$(inherited)",\n\t\t\t\t)',
        "MTL_ENABLE_DEBUG_INFO": "INCLUDE_SOURCE",
        "ONLY_ACTIVE_ARCH": "YES",
    })
    emit_config(dbg_proj, "Debug", proj_dbg, f'Build configuration list for PBXProject "{PROJECT_NAME}"')

    proj_rel = common_settings(False)
    proj_rel.update({
        "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
        "ENABLE_NS_ASSERTIONS": "NO",
        "MTL_ENABLE_DEBUG_INFO": "NO",
        "VALIDATE_PRODUCT": "YES",
    })
    emit_config(rel_proj, "Release", proj_rel, f'Build configuration list for PBXProject "{PROJECT_NAME}"')

    emit_config(dbg_tgt, "Debug", common_settings(True), f'Build configuration list for PBXNativeTarget "{PROJECT_NAME}"')
    emit_config(rel_tgt, "Release", common_settings(True), f'Build configuration list for PBXNativeTarget "{PROJECT_NAME}"')

    add("/* End XCBuildConfiguration section */")
    add("")

    # ---------------- XCConfigurationList ----------------
    add("/* Begin XCConfigurationList section */")
    add(f"\t\t{uid('cfglist', 'project')} /* Build configuration list for PBXProject \"{PROJECT_NAME}\" */ = {{")
    add("\t\t\tisa = XCConfigurationList;")
    add("\t\t\tbuildConfigurations = (")
    add(f"\t\t\t\t{dbg_proj} /* Debug */,")
    add(f"\t\t\t\t{rel_proj} /* Release */,")
    add("\t\t\t);")
    add("\t\t\tdefaultConfigurationIsVisible = 0;")
    add("\t\t\tdefaultConfigurationName = Release;")
    add("\t\t};")
    add("")
    add(f"\t\t{uid('cfglist', 'target')} /* Build configuration list for PBXNativeTarget \"{PROJECT_NAME}\" */ = {{")
    add("\t\t\tisa = XCConfigurationList;")
    add("\t\t\tbuildConfigurations = (")
    add(f"\t\t\t\t{dbg_tgt} /* Debug */,")
    add(f"\t\t\t\t{rel_tgt} /* Release */,")
    add("\t\t\t);")
    add("\t\t\tdefaultConfigurationIsVisible = 0;")
    add("\t\t\tdefaultConfigurationName = Release;")
    add("\t\t};")
    add("/* End XCConfigurationList section */")
    add("")

    # ---------------- 收尾 ----------------
    add("\t};")
    add(f"\trootObject = {project_obj} /* Project object */;")
    add("}")

    return "\n".join(L) + "\n"


def main():
    content = build()
    if isinstance(content, int):
        return content

    proj_dir = os.path.join(ROOT, f"{PROJECT_NAME}.xcodeproj")
    os.makedirs(proj_dir, exist_ok=True)

    out = os.path.join(proj_dir, "project.pbxproj")
    # ★newline="\n" 必须显式写★：Windows 上默认的文本模式会把换行翻译成 CRLF，
    # 于是仓库里是 LF、工作树里是 CRLF ⇒ 每次重生成都变成「整文件改动」，
    # 真改动被糊在 170KB 的噪音里看不出来（.gitattributes 的 eol=lf 只在提交时归一化）。
    with open(out, "w", newline="\n") as f:
        f.write(content)

    # 回填 scheme 里的 target UUID。
    # CI 用 -scheme 构建，BlueprintIdentifier 必须与 pbxproj 里的
    # native target UUID 一致，否则 xcodebuild 报 "scheme not found"。
    scheme = os.path.join(proj_dir, "xcshareddata", "xcschemes", f"{PROJECT_NAME}.xcscheme")
    if os.path.exists(scheme):
        target_uuid = uid("target", PROJECT_NAME)
        s = open(scheme).read()
        s = s.replace("PLACEHOLDER_TARGET_UUID", target_uuid)
        with open(scheme, "w", newline="\n") as f:
            f.write(s)
        print(f"  已回填 scheme target UUID: {target_uuid}")

    impl, headers = scan_sources()
    print(f"已生成 {os.path.relpath(out, ROOT)}")
    print(f"  编译单元 {len(impl)} 个")
    print(f"  头文件   {len(headers)} 个")
    print(f"  Bundle ID: {BUNDLE_ID}")
    print(f"  部署目标:  iOS {DEPLOYMENT_TARGET}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""
B-3 接线就绪度检查（**信息性**，默认不阻塞 CI）

为什么需要它：
    「Pojav 后端什么时候可以接线」这件事，现在散在三个地方：`A2PojavBackend.h` 的
    接线清单、`docs/PHASE2-CUTOVER.md` 第六节、以及 `A2JvmHostNative.m` 里那句
    `ops.forceEntry = NULL` 的注释。这些都是**文字**，而文字会过期：
    有人补了 forceEntry 却忘了删注释，下一个人就会以为还差三项。

    这个脚本把「还差什么」变成可执行事实：读代码，逐项给结论。
    它故意**不阻塞** CI —— 未就绪是当前正常状态；等它全绿，才是该接线的信号。
    （用 --strict 时未就绪返回 1，供将来的接线 PR 当 Gate 用。）

检查项（每项都对应一处代码事实，不猜）：
    R1 入口可强制      `A2JvmHostNative.install` 里 `ops.forceEntry` 不是 NULL
    R2 启动器已搬入     隔离区存在 JavaLauncher（Pojav 的建 VM + 跑 main 入口）
    R3 jar 已进包       `gen_xcodeproj.py`（或 build.yml）引用了 air2-pojav-core.jar
    R4 门面已接线      `A2PojavBackend` 的启动路径不再返回 NotWired

另外单独报告（不属于 B-3，但接线前必须知道）：
    · Phase 2 是否已切（`A2LaunchRunner` 仍直调 `a2_launch_jvm_with_argv` 就是没切）

用法：
    python3 scripts/check_wiring_readiness.py            # 打印表格，退出码 0
    python3 scripts/check_wiring_readiness.py --strict   # 未就绪退出 1
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

HOST_NATIVE = os.path.join(ROOT, "Air2", "Bridge", "A2JvmHostNative.m")
FACADE      = os.path.join(ROOT, "Air2", "Player", "Backends", "A2PojavBackend.m")
POJAV_DIR   = os.path.join(ROOT, "Air2", "Player", "Backends", "Pojav")
GEN_PROJ    = os.path.join(ROOT, "scripts", "gen_xcodeproj.py")
BUILD_YML   = os.path.join(ROOT, ".github", "workflows", "build.yml")
LAUNCH_RUN  = os.path.join(ROOT, "Air2", "Bridge", "A2LaunchRunner.m")
LAUNCH_H    = os.path.join(ROOT, "Natives", "Context", "a2_launch.h")
LAUNCH_M    = os.path.join(ROOT, "Natives", "Context", "a2_launch.m")


def read(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def strip_comments(src):
    """去掉 // 与 /* */，避免把注释里的示例当成代码事实。"""
    out = []
    i, n = 0, len(src)
    in_line = in_block = in_str = False
    while i < n:
        c = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if in_line:
            if c == "\n":
                in_line = False
                out.append(c)
            else:
                out.append(" ")
            i += 1
            continue
        if in_block:
            if c == "*" and nxt == "/":
                in_block = False
                out.append("  ")
                i += 2
                continue
            out.append("\n" if c == "\n" else " ")
            i += 1
            continue
        if in_str:
            out.append(c)
            if c == "\\" and nxt:
                out.append(nxt)
                i += 2
                continue
            if c == '"':
                in_str = False
            i += 1
            continue
        if c == "/" and nxt == "/":
            in_line = True
            out.append("  ")
            i += 2
            continue
        if c == "/" and nxt == "*":
            in_block = True
            out.append("  ")
            i += 2
            continue
        if c == '"':
            in_str = True
        out.append(c)
        i += 1
    return "".join(out)


ENTRY_FN = "a2_launch_jvm_with_argv_entry"


def check_force_entry(text=None):
    """R1：ops.forceEntry 必须是**真能兑现**的函数。

    三层判据（缺一不可）：
      ① 赋值不是 `NULL`；
      ② 被赋的函数在本文件里有定义（`static int <name>(`）—— 防「先写个名字占位」；
      ③ native 真的提供按次入口：`a2_launch.h` 有声明、`a2_launch.m` 有定义，
         且本文件确实调用了它 —— 防「桥接了但接错函数」。

    为什么只查「不是 NULL」不够：那份检查在函数体还是空壳时也会报 ✓，而空壳的
    表现恰好是「要求 JLI、实际什么也没做，返回 0 当成功」—— 比没接线更危险。
    ③ 只在读真实文件时执行（`text` 非空 = 自测片段，没有仓上下文）。
    """
    real = text is None
    code = strip_comments(read(HOST_NATIVE) if real else text)
    # ★先判 NULL 再判标识符★：第一版顺序反了，`ops.forceEntry = NULL` 里的 NULL
    #   被当成"函数名"匹配上，于是"未就绪"被报成了 ✓ —— 这种假绿比不检查更糟。
    if re.search(r"ops\.forceEntry\s*=\s*NULL\b", code):
        return False, "ops.forceEntry = NULL（native 还没有按次指定入口的函数）"
    m = re.search(r"ops\.forceEntry\s*=\s*([A-Za-z_][A-Za-z0-9_]*)", code)
    if not m:
        return False, "A2JvmHostNative.install 里没有给 forceEntry 赋值"
    name = m.group(1)
    if not re.search(r"^static\s+int\s+%s\s*\(" % re.escape(name), code, re.M):
        return False, "ops.forceEntry = %s，但本文件没有它的定义（空壳不算就绪）" % name
    if real:
        header = strip_comments(read(LAUNCH_H))
        impl = strip_comments(read(LAUNCH_M))
        if not re.search(r"\b%s\s*\(" % ENTRY_FN, header):
            return False, "a2_launch.h 里没有 %s 的声明" % ENTRY_FN
        if not re.search(r"^int\s+%s\s*\(" % ENTRY_FN, impl, re.M):
            return False, "a2_launch.m 里没有 %s 的实现" % ENTRY_FN
        if not re.search(r"\b%s\s*\(" % ENTRY_FN, code):
            return False, "%s 没有调用 %s（桥接了但没接到按次入口）" % (name, ENTRY_FN)
    return True, "ops.forceEntry = %s → %s" % (name, ENTRY_FN)


def check_launcher_moved():
    """R2：隔离区里必须有 Pojav 的启动器（JavaLauncher）。"""
    if not os.path.isdir(POJAV_DIR):
        return False, "隔离区目录不存在"
    for dirpath, _, files in os.walk(POJAV_DIR):
        for f in files:
            if f.lower() in ("javalauncher.m", "javalauncher.mm"):
                return True, os.path.relpath(os.path.join(dirpath, f), ROOT)
    # 不按「有没有 main 类」猜：搬没搬是文件事实，别用语义推断替代
    return False, "隔离区没有 JavaLauncher.m（Pojav 的建 VM + 跑 main 入口还没搬）"


def check_jar_in_bundle(text=None):
    """R3：jar 要被构建脚本引用，才算进包。"""
    if text is not None:
        return ("air2-pojav-core.jar" in text,
                "合成样本：%s" % ("含 jar 引用" if "air2-pojav-core.jar" in text else "不含 jar 引用"))
    for path in (GEN_PROJ, BUILD_YML):
        code = read(path)
        if "air2-pojav-core.jar" in code:
            return True, "%s 引用了 air2-pojav-core.jar" % os.path.relpath(path, ROOT)
    return False, "gen_xcodeproj.py / build.yml 都没引用 air2-pojav-core.jar（还没进包）"


def check_facade_wired(text=None):
    """R4：门面不仅"不再返回 NotWired"，还要真的走完 request → argv → native。

    ★为什么不能只判"没有 NotWired"★：那是**负向**判据 —— 把整个启动实现体删掉、
    或换成任何别的占位返回，它照样报就绪。接线这件事有两个必须同时存在的正向证据：

      ① 调 `A2PojavArgvBuilder`（request 组不出 argv 就等于没启动）；
      ② 调 `A2JvmHost` 的启动入口（O1：建 VM 只有这一个门，门面不许自己碰 native）。

    与 R1/R3 的口径一致：判"做了什么"，不判"没做什么"。
    """
    code = strip_comments(read(FACADE) if text is None else text)
    if not code:
        return False, "A2PojavBackend.m 不存在"
    if "A2PojavBackendErrorNotWired" in code:
        return False, "A2PojavBackend 仍返回 NotWired（门面未接线）"
    if not re.search(r"A2PojavArgvBuilder\s+planWith\w+\s*:", code):
        return False, "门面没调 A2PojavArgvBuilder（request 组不出 argv）"
    if not re.search(r"A2JvmHost\s+launchWith\w+\s*:", code):
        return False, "门面没调 A2JvmHost 的启动入口（O1：建 VM 只有这一个门）"
    return True, "A2PojavBackend：argv 交 A2PojavArgvBuilder、建 VM 交 A2JvmHost"


def check_phase2_cut():
    """Phase 2 状态（不属于 B-3，但决定「切后端时 JVM 会不会被建两次」）。"""
    code = strip_comments(read(LAUNCH_RUN))
    if re.search(r"\ba2_launch_jvm_with_argv\s*\(", code):
        return False, "A2LaunchRunner 仍直调 a2_launch_jvm_with_argv（Phase 2 未切）"
    return True, "A2LaunchRunner 已不再直调 native（Phase 2 已切）"


CHECKS = [
    ("R1 入口可强制", check_force_entry),
    ("R2 启动器已搬入", check_launcher_moved),
    ("R3 jar 已进包", check_jar_in_bundle),
    ("R4 门面已接线", check_facade_wired),
]


def self_test():
    """阴性/阳性对照：证明这些检查**会**翻转，而不是恒返回某个值。

    为什么必须有：第一版 `ops.forceEntry = NULL` 被正则当成函数名 ⇒ 报 ✓。
    一个只会说"就绪"的检查比没有检查更危险（它让人提前接线）。
    """
    cases = []

    cases.append(("R1 未就绪（NULL）", check_force_entry("void f(){ ops.forceEntry = NULL; }")[0] is False))
    cases.append(("R1 未就绪（没赋值）", check_force_entry("void f(){ ops.launch = g; }")[0] is False))
    cases.append(("R1 就绪（具体函数）",
                  check_force_entry("static int g(int a, const char *const b[], const void *c, int d){return 0;}\n"
                                    "void f(){ ops.forceEntry = g; }")[0] is True))
    cases.append(("R1 注释里的 NULL 不算数",
                  check_force_entry("static int g(int a, const char *const b[], const void *c, int d){return 0;}\n"
                                    "void f(){ /* ops.forceEntry = NULL; */ ops.forceEntry = g; }")[0] is True))
    # ★空壳阴性对照★：赋了名字但本文件没有定义 ⇒ 不许报就绪
    cases.append(("R1 未就绪（赋了名字但没有定义）",
                  check_force_entry("void f(){ ops.forceEntry = not_defined_anywhere; }")[0] is False))

    cases.append(("R3 未就绪（两个脚本都没引用）", check_jar_in_bundle("nope")[0] is False))
    cases.append(("R3 就绪（引用了 jar）",
                  check_jar_in_bundle("cp air2-pojav-core.jar x")[0] is True))

    # 注意用「代码里出现」的样本，不能用注释：注释里的 NotWired 是说明文字（应当忽略）
    cases.append(("R4 未就绪（代码里仍返回 NotWired）",
                  check_facade_wired("return [self fail:A2PojavBackendErrorNotWired];")[0] is False))
    cases.append(("R4 注释里的 NotWired 不算数",
                  check_facade_wired("/* A2PojavBackendErrorNotWired */\n"
                                     "p = [A2PojavArgvBuilder planWithRequest:r error:&e];\n"
                                     "o = [A2JvmHost launchWithArgv:a count:n threadPolicy:t "
                                     "entryPolicy:p nativeInput:NULL error:&e];")[0] is True))
    cases.append(("R4 就绪（argv + 建 VM 都在）",
                  check_facade_wired("p = [A2PojavArgvBuilder planWithRequest:r error:&e];\n"
                                     "o = [A2JvmHost launchWithArgv:a count:n threadPolicy:t "
                                     "entryPolicy:p nativeInput:NULL error:&e];")[0] is True))
    # ★负向判据的病：删掉实现体也报绿 ⇒ 下面两条就是当时漏掉的形态★
    cases.append(("R4 未就绪（只组了 argv，没建 VM）",
                  check_facade_wired("p = [A2PojavArgvBuilder planWithRequest:r error:&e];\n"
                                     "return YES;")[0] is False))
    cases.append(("R4 未就绪（只建 VM，argv 是别人给的）",
                  check_facade_wired("o = [A2JvmHost launchWithArgv:a count:n threadPolicy:t "
                                     "entryPolicy:p nativeInput:NULL error:&e];")[0] is False))
    cases.append(("R4 未就绪（实现体被清空）", check_facade_wired("return YES;")[0] is False))

    failed = [name for name, ok in cases if not ok]
    for name, ok in cases:
        print("  [%s] %s" % ("PASS" if ok else "FAIL", name))
    if failed:
        print("自测失败 %d 项" % len(failed))
        return 1
    print("自测全绿：%d 项对照均按预期翻转" % len(cases))
    return 0


def main():
    if "--self-test" in sys.argv[1:]:
        return self_test()

    strict = "--strict" in sys.argv[1:]
    quiet = bool(os.environ.get("A2_LINT_QUIET"))

    results = [(name, fn()) for name, fn in CHECKS]
    ready = sum(1 for _, (ok, _) in results if ok)
    total = len(results)

    if not quiet:
        print("    B-3（Pojav 接线）就绪度：%d / %d" % (ready, total))
        # 不做定宽对齐：中文宽度算不准，% -16s 会把列挤歪
        for name, (ok, detail) in results:
            print("      %s %s —— %s" % ("✓" if ok else "·", name, detail))
        phase2_ok, phase2_detail = check_phase2_cut()
        print("      %s %s —— %s" % ("✓" if phase2_ok else "·", "Phase 2 已切", phase2_detail))

    if ready == total:
        if not quiet:
            print("    [通过] 四项前置全部就绪 ⇒ 可以开始 B-3 接线")
        return 0

    if not quiet:
        print("    [信息] 还差 %d 项 ⇒ 现在接线只会得到一次明确的 NotWired 失败"
              % (total - ready))
        print("    [提示] 怎么一步步接：docs/PHASE3-POJAV-WIRING.md")
    return 1 if strict else 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""
后端边界检查（ADR-026 / lint_structure.sh 第 10 段）

为什么需要它：
    「双后端」最典型的腐化不是编译不过，而是**边界消失**：
      · 为了让自研兼容 Pojav，在自研代码里插一句 `if (backend == pojav)`；
      · 为了让 Pojav 跑起来，把 Pojav 的类名一路漏进 UI；
      · 两边各自调一次 a2_launch_jvm_with_argv，于是第二个建 VM 的人拿到 SIGTRAP。

    这些都不会报错，只会在真机上表现为「黑屏 / 莫名崩溃 / 输入失灵」。
    所以边界必须由脚本守（ADR-003：用脚本强制规范，而非文档强制）。

六条规则：
    R1 隔离区符号   Pojav 专有标识符只许出现在 Air2/Player/Backends/Pojav/
                    （facade 文件 A2PojavBackend.* 例外：它就是出口）
    R2 隔离区上行   隔离区里的 #import 不得指向 UI/ 或 App/ 的头
    R3 JVM 唯一入口 a2_launch_jvm_with_argv 的真实调用只许在 Air2/Player/Jvm/
                    （Phase 2 之前的既有调用点登记在 BASELINE 豁免表里，迁移后删除）
    R4 后端 ID 常量 A2BackendIDSelf / A2BackendIDPojav 只许策略层、适配层、能力表用
    R5 适配留痕     A2-ADAPT[reason] 的 reason 必须来自固定枚举
    R6 台账双向     隔离区里有多少处 A2-ADAPT，PATCHES.md 就要有多少条（反之亦然）

退出码：0 = 通过；1 = 有违规。
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC_ROOTS = ["Air2", "Natives"]
SRC_EXTS = (".m", ".mm", ".c", ".h")

QUARANTINE_DIR = os.path.join("Air2", "Player", "Backends", "Pojav")
FACADE_FILES = {"A2PojavBackend.m", "A2PojavBackend.h"}

# ---------------------------------------------------------------------------
# R1：Pojav 专有标识符
# ---------------------------------------------------------------------------
# ★只认标识符，不认「pojav」这个字样★：UI 上要写「Pojav」给用户看，那是产品文案，
# 不是依赖。真正要挡的是「代码里出现了 Pojav 的类型/全局变量/桥接函数」。
POJAV_SYMBOL_RE = re.compile(
    r"\b(?:"
    r"Pojav(?:Launcher|ClassLoader|Renderer|Account)\w*"
    r"|CallbackBridge_\w+"
    r"|egl_bridge\w*"
    r"|SurfaceViewController"
    r"|LauncherPreferences"
    r"|PLProfiles"
    r"|gJvmUsedInProcess"
    r"|ameInstallCrashCapture"
    r"|XServerAPI"
    r")\b"
)

# ★许可证页豁免★：GPL 要求保留上游版权人姓名（"PojavLauncher Team"），
# 那是法律文本，不是代码依赖。把它挡掉只会逼人去改许可证。
POJAV_SYMBOL_FILE_EXEMPT = {
    os.path.join("Air2", "UI", "Screens", "About", "A2LicenseViewController.m"),
}

# ---------------------------------------------------------------------------
# R3：JVM 唯一入口
# ---------------------------------------------------------------------------
JVM_ENTRY = "a2_launch_jvm_with_argv"
JVM_ENTRY_ALLOWED_DIR = os.path.join("Air2", "Player", "Jvm")

# ★入口族，不是单个名字★：`a2_launch_jvm_with_argv_entry` 是「按次指定入口」那条
# （R1 用，见 a2_launch.h 的 A2LaunchEntry）。只匹配 `a2_launch_jvm_with_argv` 会
# **看不见它** —— 因为后面紧接的是 `_entry(` 而不是 `(`，`\b` 也断不开下划线。
# 漏检的后果正是 O1 被绕开：多出一条能建 VM 的路，边界脚本却报绿。
JVM_ENTRY_RE = re.compile(r"\ba2_launch_jvm_with_argv(?:_entry)?\s*\(")
JVM_ENTRY_DECL_RE = re.compile(
    r"^\s*(?:extern\s+)?(?:int|void|BOOL)\s+a2_launch_jvm_with_argv(?:_entry)?\s*\(")

# 入口族的结构性补充校验（见 check_r3_entry_family）：两份文件的路径。
LAUNCH_IMPL   = os.path.join("Natives", "Context", "a2_launch.m")
LAUNCH_HEADER = os.path.join("Natives", "Context", "a2_launch.h")

# ★允许装配、不允许策略★：A2JvmHostNative 只把三个真实函数填进函数表，
# 里面没有一处「什么时候建 VM」的判断（那些判断全在 A2JvmHost）。它必须在 Bridge，
# 因为 ADR-002 只允许 Bridge 贴 Natives；放 Player 就多出一条隐式直达通道。
JVM_ENTRY_ALLOWED_FILES = {
    os.path.join("Air2", "Bridge", "A2JvmHostNative.m"),
}

# ★Phase 0 基线豁免★：Phase 2 把这一处迁到 A2JvmHost 后，这两行必须删掉。
# 记在 docs/BASELINE.md 的「继承红项」里，避免它变成永久豁免。
JVM_ENTRY_BASELINE = {
    os.path.join("Air2", "Bridge", "A2LaunchRunner.m"),
}

# ---------------------------------------------------------------------------
# R4：后端 ID 常量
# ---------------------------------------------------------------------------
BACKEND_ID_SYMBOL_RE = re.compile(r"\bA2BackendID(?:Self|Pojav)\b")
BACKEND_ID_ALLOWED_DIRS = [
    os.path.join("Air2", "Core", "Backend"),
    os.path.join("Air2", "Player", "Backends"),
]

# ---------------------------------------------------------------------------
# R5：A2-ADAPT reason 枚举
# ---------------------------------------------------------------------------
# 每个 reason 对应 ADR-026 决策 3 的「可改」类别（九类 + 命名冲突改名）。
ADAPT_REASONS = {
    "wiring",        # 接调用点：把 Pojav 的入口接到宿主
    "injection",     # 装配：surface / sink / 账号投影由外部注入
    "datasource",    # 数据来源换成本仓模型（POJAV_HOME / PLProfiles → A2*）
    "logging",       # 日志出口换成 A2Log
    "path",          # 路径换成 A2GamePath
    "vc-embed",      # 视图控制器嵌入方式
    "platform-api",  # 平台 API 差异（iOS 版本、可用符号）
    "build",         # 构建 / 打包 / 头文件可见性
    "header",        # 头文件与命名空间隔离
    "naming",        # 与仓内命名冲突而改名
}
ADAPT_MARK_RE = re.compile(r"A2-ADAPT\[([^\]]*)\]")


def iter_sources():
    """遍历参与检查的源文件，返回相对路径。"""
    for root in SRC_ROOTS:
        base = os.path.join(ROOT, root)
        if not os.path.isdir(base):
            continue
        for dirpath, dirnames, files in os.walk(base):
            dirnames[:] = [d for d in dirnames if d not in (".git", "build")]
            for f in files:
                if f.endswith(SRC_EXTS):
                    yield os.path.relpath(os.path.join(dirpath, f), ROOT)


def read(rel):
    try:
        with open(os.path.join(ROOT, rel), "r", encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def strip_comments(src):
    """去掉 // 与 /* */ 注释，保留行号（换行原样保留）。"""
    out = []
    i, n = 0, len(src)
    in_line = False
    in_block = False
    in_str = False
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


def line_of(src, pos):
    return src.count("\n", 0, pos) + 1


def in_quarantine(rel):
    return rel == QUARANTINE_DIR or rel.startswith(QUARANTINE_DIR + os.sep)


def in_dirs(rel, dirs):
    return any(rel == d or rel.startswith(d + os.sep) for d in dirs)


def check_r1(sources):
    issues = []
    for rel in sources:
        if in_quarantine(rel) or os.path.basename(rel) in FACADE_FILES:
            continue
        if rel in POJAV_SYMBOL_FILE_EXEMPT:
            continue
        raw = read(rel)
        code = strip_comments(raw)
        for m in POJAV_SYMBOL_RE.finditer(code):
            issues.append("%s:%d 隔离区外出现 Pojav 专有符号 %s（只许在 %s 或 A2PojavBackend facade）"
                          % (rel, line_of(code, m.start()), m.group(0), QUARANTINE_DIR))
    return issues


def _upper_layer_headers():
    """UI/ 与 App/ 下所有头文件的 basename 集合。

    用集合而不是逐个 os.path.exists：头文件在 UI/Components、UI/Screens 等子目录，
    按目录名拼路径会漏掉绝大多数（第一版就是这么漏的，阴性对照当场发现）。
    """
    names = set()
    for layer in ("UI", "App"):
        base = os.path.join(ROOT, "Air2", layer)
        if not os.path.isdir(base):
            continue
        for dirpath, _, files in os.walk(base):
            for f in files:
                if f.endswith(".h"):
                    names.add(f)
    return names


def check_r2(sources):
    issues = []
    upper = _upper_layer_headers()
    for rel in sources:
        if not in_quarantine(rel):
            continue
        code = strip_comments(read(rel))
        for m in re.finditer(r'#\s*import\s+"([^"]+)"', code):
            inc = m.group(1)
            # 只挡「向上依赖 UI/App」：这两层会反过来调后端，形成环。
            if os.path.basename(inc) in upper:
                issues.append("%s:%d 隔离区不得 import 上层头文件 %s"
                              % (rel, line_of(code, m.start()), inc))
    return issues


def check_r3(sources):
    """只查 Air2/ 下的**调用**。

    Natives/ 是 a2_launch 的定义方（函数本体与头文件声明都在那儿），
    对它套这条规则没有意义。声明/定义行用「行首是返回类型」判掉。
    """
    issues = []
    decl_re = JVM_ENTRY_DECL_RE
    for rel in sources:
        if not rel.startswith("Air2" + os.sep):
            continue
        if rel.startswith(JVM_ENTRY_ALLOWED_DIR + os.sep):
            continue
        if rel in JVM_ENTRY_ALLOWED_FILES:
            continue
        code = strip_comments(read(rel))
        for m in JVM_ENTRY_RE.finditer(code):
            if rel in JVM_ENTRY_BASELINE:
                continue
            line_start = code.rfind("\n", 0, m.start()) + 1
            line = code[line_start:code.find("\n", m.start()) if code.find("\n", m.start()) != -1 else len(code)]
            if decl_re.match(line):
                continue
            issues.append("%s:%d 调用了 %s（JVM 唯一入口只许在 %s；既存调用点请登记到 BASELINE 豁免表）"
                          % (rel, line_of(code, m.start()), JVM_ENTRY, JVM_ENTRY_ALLOWED_DIR))
    return issues


def check_r3_entry_family():
    """R3 的结构性补充：**建 VM 的实现只能有一份**，公开入口只能有两个。

    为什么必须单独查：`a2_launch_jvm_with_argv_entry` 是为了让「这一次启动走
    JLI/JNI」成为参数而不是全局偏好（O5：不出现第二套状态）。它和原入口在
    `a2_launch.m` 里都只是一行转调 `a2_launch_jvm_with_argv_impl` ——
    「入口唯一」于是变成「**impl 唯一**」。

    这条契约只靠注释守不住：复制一份 impl 再「顺手改一点」，编译照过、边界照绿，
    但进程里就真的多出第二条建 VM 的路，而 O1（JVM 只建一次、入口唯一）的全部
    结论都建立在「只有一条路」上。这里用文件事实把它钉住。
    """
    issues = []
    impl = strip_comments(read(LAUNCH_IMPL))
    header = strip_comments(read(LAUNCH_HEADER))

    static_defs = re.findall(r"^static\s+int\s+(a2_launch_jvm_with_argv\w*)\s*\(", impl, re.M)
    if len(static_defs) != 1:
        issues.append("%s 里建 VM 的实现（static int …）应恰好 1 份，实际 %d 份：%s"
                      % (LAUNCH_IMPL, len(static_defs), ", ".join(static_defs) or "无"))

    public_defs = re.findall(r"^int\s+(a2_launch_jvm_with_argv\w*)\s*\(", impl, re.M)
    if len(public_defs) != 2:
        issues.append("%s 的公开入口应恰好 2 个（a2_launch_jvm_with_argv / …_entry），实际 %d 个：%s"
                      % (LAUNCH_IMPL, len(public_defs), ", ".join(public_defs) or "无"))

    decls = re.findall(r"^int\s+(a2_launch_jvm_with_argv\w*)\s*\(", header, re.M)
    if sorted(decls) != sorted(public_defs):
        issues.append("入口声明与实现不一致：%s 声明 [%s]，%s 定义 [%s]"
                      % (LAUNCH_HEADER, ", ".join(decls) or "无",
                         LAUNCH_IMPL, ", ".join(public_defs) or "无"))
    return issues


def check_r4(sources):
    issues = []
    for rel in sources:
        if in_dirs(rel, BACKEND_ID_ALLOWED_DIRS):
            continue
        code = strip_comments(read(rel))
        for m in BACKEND_ID_SYMBOL_RE.finditer(code):
            issues.append("%s:%d 使用了后端 ID 常量 %s（只许在策略层 %s / 适配层 %s）"
                          % (rel, line_of(code, m.start()), m.group(0),
                             os.path.join("Air2", "Core", "Backend"),
                             os.path.join("Air2", "Player", "Backends")))
    return issues


def check_r5(sources):
    issues = []
    total = 0
    for rel in sources:
        raw = read(rel)
        for m in ADAPT_MARK_RE.finditer(raw):
            total += 1
            reason = m.group(1).strip()
            if reason not in ADAPT_REASONS:
                issues.append("%s:%d A2-ADAPT[%s] 的 reason 不在枚举内（合法值：%s）"
                              % (rel, line_of(raw, m.start()), reason,
                                 ", ".join(sorted(ADAPT_REASONS))))
    return issues, total


def check_r6(sources, adapt_total):
    """台账双向校验：代码里 N 处标记 ⇔ PATCHES.md 里 N 条。"""
    ledger = os.path.join(ROOT, QUARANTINE_DIR, "PATCHES.md")
    if not os.path.isdir(os.path.join(ROOT, QUARANTINE_DIR)):
        # 隔离区还没建（Phase 3 之前）：此时不该有任何标记。
        if adapt_total:
            return ["隔离区 %s 不存在，但代码里已有 %d 处 A2-ADAPT 标记" % (QUARANTINE_DIR, adapt_total)]
        return []
    if not os.path.exists(ledger):
        if adapt_total:
            return ["存在 A2-ADAPT 标记 %d 处，但缺少台账 %s" % (adapt_total, ledger)]
        return []

    # ★只数「表格记录行」★：形如 `| 1 | 文件 | A2-ADAPT[wiring] | 说明 |`。
    # 不能对整份文档搜 ADAPT_MARK_RE —— 台账的说明文字里必然要把 `A2-ADAPT[reason]`
    # 这种写法讲清楚（否则没人知道该怎么登记），那会把文档自己的解释算成一条记录。
    # 第一版就是这么错的：README 里提一句就多出一条「幽灵台账」。
    entry_re = re.compile(r"^\s*\|\s*\d+\s*\|[^|]*\|[^|]*A2-ADAPT\[[a-z-]+\][^|]*\|")
    entries = 0
    for line in read(os.path.relpath(ledger, ROOT)).splitlines():
        if entry_re.match(line):
            entries += 1
    if entries != adapt_total:
        return ["台账与代码不一致：代码 %d 处标记，PATCHES.md %d 条" % (adapt_total, entries)]
    return []


def main():
    sources = list(iter_sources())
    if not sources:
        print("未找到任何源文件（是否在仓根运行？）")
        return 1

    # 段标题由 lint_structure.sh 打印，这里不重复（直接运行时才打）。
    if not os.environ.get("A2_LINT_QUIET"):
        print("    后端边界：扫描 %d 个源文件；隔离区 = %s" % (len(sources), QUARANTINE_DIR))

    issues = []
    issues += check_r1(sources)
    issues += check_r2(sources)
    issues += check_r3(sources)
    issues += check_r3_entry_family()
    issues += check_r4(sources)
    adapt_issues, adapt_total = check_r5(sources)
    issues += adapt_issues
    issues += check_r6(sources, adapt_total)

    print("    A2-ADAPT 标记：%d 处（reason 枚举 %d 个）" % (adapt_total, len(ADAPT_REASONS)))
    if issues:
        print("  [错误] 后端边界违规 %d 处：" % len(issues))
        for msg in issues:
            print("        %s" % msg)
        return 1

    print("  [通过] 六条边界规则全部成立")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""
把「真机基线录没录到」变成机器判据（对应 docs/BASELINE.md §二 / §4.3）。

背景：
  录一次 B1 要人对着 3000+ 行日志 grep 五六条锚点，还要判断「42 秒算不算稳定」。
  人做这件事一定会走样 —— 要么漏一条，要么把「启动成功」当成「基线通过」。
  本脚本只做一件事：给出 PASS/FAIL 和**缺哪一条**，不解释、不猜。

判据从哪来：
  全部来自 docs/BASELINE.md §4.3 的表格，与文档同源。文档改了这里要跟着改，
  否则就成了两套判据（那比没有判据更糟）。

用法：
    python3 scripts/check_baseline_log.py <lastlog.txt> [--baseline B1|B2] [--min-alive 120]
    python3 scripts/check_baseline_log.py <lastlog.txt> --argv-archive docs/baseline/B1-2026-12-05-argv.txt

退出码：
    0 = 全部判据通过（可以拿这份日志当基准）
    1 = 有判据不满足（输出里写明是哪一条、实测值是多少）
    2 = 用法错误 / 读不到文件
"""
import argparse
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# 判据表：key -> (标题, 是否致命)
# 「致命」= 不满足就不可能是这次录制（例如根本没点启动、没进世界）。
# 「非致命」= 录制发生了但不达标（例如存活时长不够），仍要 FAIL，但信息不同。
CHECKS = {
    "B1": [
        ("tap", "点启动", True),
        ("argv-count", "argv 条数 = 46", True),
        ("vm-thread", "建 VM 线程 = 大栈(8MB)", True),
        ("vm-rc", "a2_launch_jvm_with_argv 返回 rc=0", True),
        # ★classpath 里两个 GLFW jar 的先后（ADR-035）★：26.2 的 NativeLibrariesBootstrap
        #   在类链接期调 `GLFW.getLibrary()`，只有补丁 jar 有它。顺序反了会在 Java 层
        #   抛 NoSuchMethodError —— 那不是「26.2 起不来」，是「装错了顺序」。
        #   老日志（12-12 之前）没有这一行 ⇒ 跳过，不冤枉历史录制。
        ("front-order", "front 顺序 = patch→ownGlfw（B1 形状）", True),
        ("first-frame", "首帧（Setting user / graphics backend）", True),
        ("world", "进入世界（Preparing spawn area / Loaded N advancements）", True),
        ("no-crash", "无崩溃", True),
        ("alive", "存活 >= 120s", False),
    ],
    "B2": [
        ("tap", "点启动", True),
        ("first-frame", "首帧（Setting user / graphics backend）", True),
        ("world", "进入世界（Preparing spawn area / Loaded N advancements）", True),
        ("no-crash", "无崩溃", True),
    ],
}

# B1 的 argv 条数（options 45 + 主类 1）。改动启动链后这个数变了，
# 不是「更新一下常量」就完事 —— 先回答「为什么多/少了一条」。
B1_ARGV_COUNT = 46

# 崩溃关键字。必须排除两类「长得像崩溃但不是」的行：
#   1) `[A2JVM] 信号处理器已复位 SIGSEGV/SIGBUS/...` —— 这是主动复位，正常；
#   2) `A2-CRASH-UI ... 无崩溃产物` —— 这是崩溃面板在说「没崩」。
CRASH_PAT = re.compile(r"EXC_BAD_ACCESS|EXC_CRASH|Fatal error|SIGSEGV 于|崩溃|crash report", re.I)
CRASH_EXCLUDE = ("信号处理器已复位", "无崩溃产物", "不打扰", "崩溃捕获", "crash capture")


def read(path):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return f.read()


def grab(pattern, text, group=1, cast=str):
    m = re.search(pattern, text)
    if not m:
        return None
    try:
        return cast(m.group(group))
    except (TypeError, ValueError):
        return None


def detect_crash(text):
    """返回第一条「像崩溃」的行；没有则 None。"""
    for line in text.splitlines():
        if any(x in line for x in CRASH_EXCLUDE):
            continue
        if CRASH_PAT.search(line):
            return line.strip()
    return None


def argv_options(text):
    """从 `[A2JVM-DIAG]   [NN] xxx` 提取传给 JVM 的 options（不含 argv[0]/主类）。"""
    out = []
    for m in re.finditer(r"\[A2JVM-DIAG\]\s+\[\d+\]\s?(.*)", text):
        out.append(m.group(1).rstrip())
    return out


def normalize_argv(lines):
    """把容器 UUID 归一化，避免同一个包换签名后路径不同导致 diff 全红。

    只替换 `.../Application/<UUID>/` 和 `.../Bundle/Application/<UUID>/` 里的 UUID，
    不动其他部分 —— 其他路径（脚本/资源目录）的变化是**真信号**，不该被吞。
    """
    uuid = re.compile(r"(Application/)[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}")
    return [uuid.sub(r"\1<UUID>", ln) for ln in lines]


def check_b1(text, min_alive):
    results = []

    has_tap = "[A2-LAUNCH] tap：" in text or "[A2-LAUNCH] tap:" in text
    results.append(("tap", has_tap, "找到 `[A2-LAUNCH] tap`" if has_tap else "没有 tap 行 ⇒ 这次没点启动"))

    argv_n = grab(r"自研链启动：.*?argv=(\d+)\s*条", text, cast=int)
    results.append((
        "argv-count",
        argv_n == B1_ARGV_COUNT,
        f"argv={argv_n}" if argv_n is not None else "没有「自研链启动」行",
    ))

    vm_thread = "建 VM 线程=大栈" in text
    results.append(("vm-thread", vm_thread, "找到大栈线程" if vm_thread else "没找到 `建 VM 线程=大栈(8MB)`"))

    rc_ok = bool(re.search(r"a2_launch_jvm_with_argv 返回 rc=0", text))
    rc = grab(r"a2_launch_jvm_with_argv 返回 rc=(-?\d+)", text, cast=int)
    results.append(("vm-rc", rc_ok, f"rc={rc}" if rc is not None else "没有建 VM 返回行"))

    # ★front 顺序★（ADR-035）：B1 的形状是 lwjgl-341 ⇒ patch 在前。
    #   两种「不该 FAIL」的情况要分开：
    #     · 老日志没有这一行（12-12 之前录的）⇒ 跳过，别把历史样本判成错；
    #     · 行在、方向也对 ⇒ 通过。
    #   只有「行在、方向反了」才 FAIL —— 那正是 12-06~12-12 把 26.2 打哑的形态。
    front = re.search(r"\[A2-FRONT\] 顺序=(\S+?)（lwjglDir=([^）]*)）", text)
    if front is None:
        results.append(("front-order", True, "老日志没有 [A2-FRONT] 行（跳过）"))
    else:
        order, lwjgl = front.group(1), front.group(2)
        results.append((
            "front-order",
            order == "patch→ownGlfw",
            f"顺序={order}（{lwjgl}）" if order == "patch→ownGlfw"
            else f"顺序={order}（{lwjgl}）⇒ 26.2 会 NoSuchMethodError：GLFW.getLibrary() 只在补丁 jar 里",
        ))

    first = bool(re.search(r"Using graphics backend|Setting user:", text))
    results.append(("first-frame", first, "首帧已出现" if first else "没有首帧标志"))

    world = bool(re.search(r"Preparing spawn area|Loaded \d+ advancements", text))
    results.append(("world", world, "已进世界" if world else "没有进世界标志"))

    crash_line = detect_crash(text)
    results.append(("no-crash", crash_line is None, crash_line or "无崩溃行"))

    # ★取最大值，不是第一条★：`[A2-HB] 存活 3s` 是最早的一次心跳，
    # 用它判「是否活够 120 秒」会永远 FAIL（第一版就踩了这个坑）。
    alive_vals = [int(x) for x in re.findall(r"\[A2-HB\] 存活 (\d+)s", text)]
    alive = max(alive_vals) if alive_vals else None
    results.append((
        "alive",
        alive is not None and alive >= min_alive,
        f"存活={alive}s（判据 {min_alive}s）" if alive is not None else "没有心跳行",
    ))
    return results


def check_b2(text):
    results = []

    has_tap = "[A2-LAUNCH] tap：" in text or "[A2-LAUNCH] tap:" in text
    results.append(("tap", has_tap, "找到 `[A2-LAUNCH] tap`" if has_tap else "没有 tap 行 ⇒ 这次没点启动"))

    first = bool(re.search(r"Using graphics backend|Setting user:", text))
    results.append(("first-frame", first, "首帧已出现" if first else "没有首帧标志"))

    world = bool(re.search(r"Preparing spawn area|Loaded \d+ advancements", text))
    results.append(("world", world, "已进世界" if world else "没有进世界标志"))

    crash_line = detect_crash(text)
    results.append(("no-crash", crash_line is None, crash_line or "无崩溃行"))
    return results


# ★设备相关参数：跨设备复跑必须忽略★（2026-12-13 真机事故）
#
# 这三条的值由**设备**决定，不由启动链决定：
#   -Xmx…                                ← 设备可用内存（iPhone X 614M vs iPad 3895M）
#   -Dglfw.windowSize=WxH                ← 屏幕像素（2436x1125 vs 2732x2048）
#   -DUIScreen.maximumFramesPerSecond=   ← 刷新率（60 vs 120）
#
# 拿它们判「逐字一致」，会把「换台设备复跑」误报成 3 条回归，而真正的回归
# （classpath 顺序 / -Duser.dir / agent）恰好会淹没在这三条噪音里。
# ★只豁免这三类，其余仍逐字比★：豁免面一旦扩大，这个判据就没有意义了。
DEVICE_DEPENDENT_PREFIXES = (
    "-Xmx",
    "-Dglfw.windowSize=",
    "-DUIScreen.maximumFramesPerSecond=",
)


def _is_device_dependent(line):
    return any(line.startswith(p) for p in DEVICE_DEPENDENT_PREFIXES)


def compare_argv(text, archive_path):
    """把本次日志的 options 与存档逐条比。返回 (ok, 说明)。"""
    if not os.path.exists(archive_path):
        return None, f"存档不存在：{archive_path}"

    with open(archive_path, "r", encoding="utf-8") as f:
        want = normalize_argv([ln.rstrip("\n") for ln in f if ln.strip()])
    got = normalize_argv(argv_options(text))

    if len(want) != len(got):
        return False, f"条数不同：存档 {len(want)} 条，本次 {len(got)} 条"

    diffs, device = [], []
    for i, (w, g) in enumerate(zip(want, got)):
        if w == g:
            continue
        # 两边都是设备相关项才算「设备差异」：一边有、一边没有 = 参数丢了，必须红。
        if _is_device_dependent(w) and _is_device_dependent(g):
            device.append((i, w, g))
            continue
        diffs.append((i, w, g))

    if diffs:
        head = "\n".join(f"    [{i}] 存档: {w}\n    [{i}] 本次: {g}" for i, w, g in diffs[:5])
        return False, f"{len(diffs)} 条不同（前 5 条）：\n{head}"

    note = f"{len(got)} 条逐字相同"
    if device:
        note += f"（另有 {len(device)} 条设备相关差异，已忽略）"
    return True, note


def self_test():
    """用最小样本验证判据逻辑（★判据脚本自己也会腐化★）。

    三类样本，缺一不可：
      1. 全绿 —— 证明「该过的能过」；
      2. 全锚点但存活不足 —— 证明不会把「启动成功」当成「基线通过」；
      3. 没有 tap —— 证明能识别「这次根本没录」，而不是报一堆缺锚点。
    """
    def log(alive, tap=True, world=True, front="patch→ownGlfw"):
        lines = []
        if tap:
            lines.append("[2026-12-05 下午5:58:56.142] [A2-LAUNCH] tap：启动链开关=开 版本=26.2")
        lines += [
            "[A2-LAUNCH] 自研链启动：entry=dev.airdevs.air2.launch.A2Entry plan=p.json argv=46 条",
            "[RT] [A2JVM] 建 VM 线程=大栈(8MB)",
            "[RT] [A2JVM] R5 JNI_CreateJavaVM 返回 rc=0",
            "[2026-12-05 下午5:58:58.219] [A2-LAUNCH] a2_launch_jvm_with_argv 返回 rc=0",
        ]
        if front is not None:
            lines.append("[RT] [A2-FRONT] 顺序=%s（lwjglDir=lwjgl-341）" % front)
        lines += [
            "[06:59:02] [Render thread/INFO]: Setting user: u",
            "[06:59:02] [Render thread/INFO]: Using graphics backend Metal",
        ]
        if world:
            lines += ["[06:59:19] [Server thread/INFO]: Preparing spawn area: 16%",
                      "[06:59:33] [Render thread/INFO]: Loaded 2 advancements"]
        lines.append("[RT] [A2-HB] 存活 %ds（main 线程=1）" % alive)
        lines.append("[RT] [A2-HB] 存活 3s（main 线程=1）")
        return "\n".join(lines)

    cases = [
        ("全绿", log(130), True),
        ("存活不足", log(42), False),
        ("没点启动", log(130, tap=False), False),
        ("没进世界", log(130, world=False), False),
        # 顺序反了 = 12-06~12-12 把 26.2 打哑的形态（ADR-035）。
        ("front 顺序反了", log(130, front="ownGlfw→patch"), False),
        # 老日志没有该行 ⇒ 必须仍然通过，否则历史样本全成「不成立」。
        ("老日志无 [A2-FRONT] 行", log(130, front=None), True),
    ]

    bad = 0
    for name, text, want in cases:
        got = all(ok for _, ok, _ in check_b1(text, 120))
        mark = "PASS" if got == want else "FAIL"
        if got != want:
            bad += 1
        print(f"  [{mark}] self-test {name}：期望{'通过' if want else '不通过'}，实际{'通过' if got else '不通过'}")

    # ★argv 对比的两条自测★：设备差异不算回归，真差异仍要红。
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        arch = os.path.join(td, "argv.txt")
        with open(arch, "w", encoding="utf-8") as f:
            f.write("-Xmx3895M\n-Dglfw.windowSize=2732x2048\n-Duser.dir=/x\n")

        text = "\n".join([
            "[A2JVM-DIAG]   [0] -Xmx614M",
            "[A2JVM-DIAG]   [1] -Dglfw.windowSize=2436x1125",
            "[A2JVM-DIAG]   [2] -Duser.dir=/x",
        ])
        ok, _ = compare_argv(text, arch)
        mark = "PASS" if ok else "FAIL"
        if not ok:
            bad += 1
        print(f"  [{mark}] self-test 设备相关差异不算回归（-Xmx/窗口尺寸）：期望通过，实际{'通过' if ok else '不通过'}")

        ok2, _ = compare_argv(text.replace("-Duser.dir=/x", "-Duser.dir=/y"), arch)
        mark2 = "PASS" if not ok2 else "FAIL"
        if ok2:
            bad += 1
        print(f"  [{mark2}] self-test 非设备差异仍判红（-Duser.dir）：期望不通过，实际{'通过' if ok2 else '不通过'}")

    return 0 if bad == 0 else 1


def main():
    ap = argparse.ArgumentParser(description="真机基线日志判据（docs/BASELINE.md §4.3）")
    ap.add_argument("log", nargs="?", help="lastlog.txt 路径")
    ap.add_argument("--baseline", choices=sorted(CHECKS), default="B1")
    ap.add_argument("--min-alive", type=int, default=120, help="B1 要求的存活秒数（默认 120）")
    ap.add_argument("--argv-archive", help="与存档 argv 逐条对比（B1 建议传）")
    ap.add_argument("--self-test", action="store_true", help="用内置样本验证判据逻辑（CI 用）")
    args = ap.parse_args()

    if args.self_test:
        return self_test()

    if not args.log:
        print("缺少日志路径（或用 --self-test）")
        return 2
    if not os.path.exists(args.log):
        print(f"读不到日志：{args.log}")
        return 2

    text = read(args.log)
    spec = CHECKS[args.baseline]
    results = check_b1(text, args.min_alive) if args.baseline == "B1" else check_b2(text)
    by_key = {k: (ok, note) for k, ok, note in results}

    print(f"基线 {args.baseline} —— {args.log}")
    print("-" * 68)
    failed = []
    for key, title, fatal in spec:
        ok, note = by_key.get(key, (False, "未执行"))
        mark = "PASS" if ok else "FAIL"
        print(f"  [{mark}] {title:<40} {note}")
        if not ok:
            failed.append((key, fatal, note))

    if args.argv_archive:
        ok, note = compare_argv(text, args.argv_archive)
        if ok is None:
            print(f"  [SKIP] argv 存档对比{'':<34} {note}")
        else:
            print(f"  [{'PASS' if ok else 'FAIL'}] argv 与存档逐条对比{'':<24} {note.splitlines()[0]}")
            if not ok:
                print(note if "\n" in note else "")

    print("-" * 68)
    if not failed:
        print("结论：判据全部满足，可作为基准。")
        return 0

    # 区分「这次录制不成立」与「录制了但没达标」：
    # 前者要说「重跑」，后者要说「补时长」。混成一句 FAIL 会让人白跑一趟。
    blocking = [f for f in failed if f[1]]
    if blocking:
        print("结论：这次录制不成立（缺前提），需重新录：")
        for key, _, note in blocking:
            print(f"  · {key}: {note}")
        return 1

    print("结论：录制成立，但未达判据 —— 不要记成通过：")
    for key, _, note in failed:
        print(f"  · {key}: {note}")
    return 1


if __name__ == "__main__":
    sys.exit(main())

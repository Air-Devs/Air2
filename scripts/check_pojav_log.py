#!/usr/bin/env python3
"""
Pojav 后端日志判据（对应 docs/DEVICE-TEST-PLAN.md 的 T3 / T4）。

背景：
  设备回来那一轮只有一次机会（装包、签名、开 JIT 都不便宜）。而「pojav 走没走」这件事
  在 3000+ 行日志里靠人肉看，一定会看走样 —— 最常见的三种形态长得几乎一样：
    · 根本没有这一行        → 没人走到这条路径（协调方没接）；
    · `armed=0`             → 走到了，但开关没开（或 provider 没注入）；
    · `armed=1` 且无 launch → 开关通了，但没人实例化门面去 launch。
  本脚本把这三种分开报，并给出「下一步该看哪里」。

两种模式：
  probe  —— 只要求「开关链路通」（T3 的验收）：provider 注入 + 探测行 + armed=1；
  launch —— 要求真的走到 native（T4 的 P1）：额外要求 launch 行、entry=jli、outcome=0。

★为什么 entry 必须是 jli★：
  Pojav 上游一直用 `pJLI_Launch`；经统一入口后若静默退化成 `JNI_CreateJavaVM`，
  不报错、不告警，症状可能出现在首帧甚至进世界之后（ADR-026 §5.2 的原话）。

用法：
    python3 scripts/check_pojav_log.py <lastlog.txt> [--mode probe|launch]
    python3 scripts/check_pojav_log.py --self-test

退出码：
    0 = 该模式的判据全部满足
    1 = 有判据不满足（逐条写明缺什么、下一步看哪里）
    2 = 用法错误 / 读不到文件
"""
import argparse
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# 崩溃关键字。与 check_baseline_log.py 同一口径（两处口径不一致比没有判据更糟）。
CRASH_PAT = re.compile(r"EXC_BAD_ACCESS|EXC_CRASH|Fatal error|SIGSEGV 于|崩溃|crash report", re.I)
CRASH_EXCLUDE = ("信号处理器已复位", "无崩溃产物", "不打扰", "崩溃捕获", "crash capture")

# 门面的两行判据（格式定义在 A2PojavBackend.m 与 A2PojavBackendDiagnostics.m）。
# ★不要在这里加 `$`★：日志是多行文本，`$` 在非 MULTILINE 下只匹配**整段末尾**，
# 会让「后面还有别的行」的探测行全部失配（第一版就是这么假红的）。
PROBE_PAT = re.compile(
    r"\[POJAV-BACKEND\]\s+probe\s+provider=(\w+)\s+armed=(\d+)\s*\|\s*(.*)")
# ★payload 用可选组★：老日志（门面还没打这个字段）仍能判「有没有走到 native」，
#   但「载荷在不在」会单独判红 —— 那正是会让 JLI 返回 -14 的那一项。
# ★字段顺序与 A2PojavBackend 判据行严格对应★：
#   launch argc=N env=M entry=E [payload=P] [paths=K/3] outcome=O notes=[…] env=[…]
# 两个可选组是为了兼容老日志（payload 与 paths 都是后来补的）。★少写一个可选组，
# 正则就会因为"payload 后面不是 outcome"整条失配 ⇒ 判据报「没有 launch 行」，
# 而那行明明在（这是最容易踩的一种假红）。
LAUNCH_PAT = re.compile(
    r"\[POJAV-BACKEND\]\s+launch\s+argc=(\d+)\s+env=(\d+)\s+entry=(\w+)\s+"
    r"(?:payload=(\d+)\s+)?(?:paths=(\d)/3\s+)?outcome=(-?\d+)")
PROVIDER_PAT = re.compile(r"\[POJAV-BACKEND\]\s+provider\s+已注入")

# outcome 取值（与 A2JvmLaunchOutcome 同义；这里只关心会给排障带来歧义的那几个）。
OUTCOME_NOTE = {
    0: "OK",
    4: "AlreadyCreated —— 本进程已建过 VM。★不是失败★：必须走「请重启 App」，不能原地重试",
    -15: "强制 JLI 但该版本不支持（fail closed，不回退）⇒ 看 capabilities 的 javaMajors",
    -16: "entryPolicy 非法（桥接枚举没有逐值对齐）",
}

# 每条判据的「失败后下一步」，直接写进输出 —— 现场没人愿意再翻文档。
NEXT_STEP = {
    "provider": "App 启动时没调 installEnablementProvider，查 A2AppDelegate",
    "probe":    "门面类没被加载/实例化：查诊断页「打印后端状态」是否可点",
    "armed":    "开关没打开：设置 › 诊断 › 游戏后端 › Pojav 后端（实验）",
    "wired":    "statusLine 缺原文（格式被改过），对照 A2PojavBackend.m 的 statusLine",
    "launch":   "没有 launch 行 ⇒ 开关通了但没人调 launchWithRequest（协调方未接，Phase 2）",
    "entry":    "入口退化成 jni：ADR-026 §5.2 禁止，查 A2JvmHostNative 的 forceEntry 透传",
    "payload":  "门面没把 javaHome 带进 A2LaunchInput：查 A2PojavBackend 的 ⑥ 段（ADR-033）",
    "outcome":  "启动失败，见 outcome 的说明；notes=[…] 里是组装的注释",
    "mem":      "没有内存预算行：PojavMemoryProjection 没被调用（门面在更早的地方就返回了）",
    "crash":    "有崩溃行：先看它前 20 行，通常是 argv/classpath 或 JRE 版本对不上",
}


def read(path):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return f.read()


def detect_crash(text):
    for line in text.splitlines():
        if any(x in line for x in CRASH_EXCLUDE):
            continue
        if CRASH_PAT.search(line):
            return line.strip()
    return None


def last_match(pattern, text):
    """取**最后一条**匹配。

    ★为什么不是第一条★：同一次会话里可能点了两次启动（第二次撞 AlreadyCreated）、
    或改了开关再探一次。判据要反映"最终发生了什么"，第一条会把人引到旧状态上。
    """
    found = None
    for m in pattern.finditer(text):
        found = m
    return found


def check_probe(text):
    results = []

    has_provider = bool(PROVIDER_PAT.search(text))
    results.append(("provider", has_provider,
                    "找到 provider 注入行" if has_provider else "没有 provider 注入行"))

    m = last_match(PROBE_PAT, text)
    has_probe = m is not None
    results.append(("probe", has_probe,
                    "找到探测行" if has_probe else "没有 `[POJAV-BACKEND] probe` 行"))

    provider_state = m.group(1) if m else None
    armed = int(m.group(2)) if m else None
    results.append(("armed", armed == 1,
                    f"armed={armed}" if armed is not None else "探测行里没有 armed"))

    status = m.group(3) if m else ""
    wired = "wired=YES" in status
    results.append(("wired", wired,
                    "statusLine 原文在" if wired else "探测行后半段缺 `wired=YES`"))

    crash = detect_crash(text)
    results.append(("crash", crash is None, crash or "无崩溃行"))
    return results, {"provider": provider_state, "armed": armed}


def check_launch(text):
    results, meta = check_probe(text)

    m = last_match(LAUNCH_PAT, text)
    has_launch = m is not None
    results.append(("launch", has_launch,
                    f"argc={m.group(1)} env={m.group(2)}" if m else "没有 launch 行"))

    entry = m.group(3) if m else None
    results.append(("entry", entry == "jli",
                    f"entry={entry}" if entry else "没有 entry 字段"))

    payload = m.group(4) if m else None
    paths = m.group(5) if m else None
    # ★paths 只作提示、不判对错★：它说的是"调用方给的 request 里 gameDir/dataHome 齐不齐"，
    #   不是"这次启动成不成"。缺它只会让 -Duser.dir / -Djava.io.tmpdir 不下发
    #   （症状是存档写到别处，不是崩）。把它当判红项会在形态 B（JavaLauncher 自己 push
    #   那几条 -D）上稳定误报。
    paths_hint = ("｜paths=%s/3" % paths) if paths else ""
    if payload == "1":
        payload_note = "payload=1（javaHome 已带进 native）" + paths_hint
    elif payload:
        payload_note = "payload=%s ⇒ 空载荷，JLI 必然 -14" % payload + paths_hint
    else:
        payload_note = "没有 payload 字段（门面是旧版 ⇒ 空载荷，JLI 必然 -14）"
    results.append(("payload", payload == "1", payload_note))

    outcome = int(m.group(6)) if m else None
    if outcome is None:
        note = "没有 outcome"
    else:
        note = f"outcome={outcome}（{OUTCOME_NOTE.get(outcome, '未知')}）"
    results.append(("outcome", outcome == 0, note))

    has_mem = "[POJAV-MEM]" in text
    results.append(("mem", has_mem, "找到内存预算行" if has_mem else "没有 `[POJAV-MEM]` 行"))

    meta.update({"entry": entry, "outcome": outcome})
    return results, meta


MODES = {"probe": check_probe, "launch": check_launch}

TITLES = {
    "provider": "provider 已注入",
    "probe":    "探测行存在（门面可实例化）",
    "armed":    "开关已打开（armed=1）",
    "wired":    "statusLine 原文完整（wired=YES）",
    "crash":    "无崩溃",
    "launch":   "走到 native（launch 行）",
    "entry":    "入口策略 = jli（★不许退化 JNI★）",
    "payload":  "载荷带上了 javaHome（★空载荷 ⇒ JLI 必然 -14★）",
    "outcome":  "outcome = 0",
    "mem":      "内存预算投影生效（[POJAV-MEM]）",
}


def self_test():
    """用最小样本验证判据逻辑（★判据脚本自己也会腐化★）。

    五类样本，缺一不可：
      1. probe 全绿          —— 该过的能过；
      2. 没有 provider 注入  —— 能识别「压根没装配」；
      3. armed=0             —— 能识别「装了但开关没开」；
      4. launch 全绿         —— launch 模式的正常态；
      5. entry=jni           —— ★最重要★：静默退化必须判红，否则这条判据等于不存在；
      6. outcome=4           —— 能识别 AlreadyCreated 并给出「请重启」而不是「崩溃」。
    """
    def log(provider=True, armed=1, launch=True, entry="jli", outcome=0, mem=True,
            payload="1", paths="3"):
        lines = []
        if provider:
            lines.append("[2026-12-09 10:00:01.000] [POJAV-BACKEND] provider 已注入"
                         "（键 backend.pojav.enabled，当前=开）")
        lines.append("[2026-12-09 10:00:02.000] [POJAV-BACKEND] probe provider=installed "
                     "armed=%d | [POJAV-BACKEND] wired=YES armed=%d thread=dedicated "
                     "entry=jli java=8,17,21,25" % (armed, armed))
        if mem:
            lines.append("[POJAV-MEM] 模式=auto 请求=0MB 生效=2048MB 设备=6144MB clampedByCeiling=NO")
        if launch:
            pay = ("" if payload is None else "payload=%s " % payload)
            pth = ("" if paths is None else "paths=%s/3 " % paths)
            lines.append("[2026-12-09 10:00:03.000] [POJAV-BACKEND] launch argc=46 env=3 "
                         "entry=%s %s%soutcome=%d notes=[-Xmx 已补] env=[POJAV_HOME=/x]"
                         % (entry, pay, pth, outcome))
        return "\n".join(lines)

    cases = [
        ("probe 全绿",       log(), "probe", True),
        ("没有 provider",    log(provider=False), "probe", False),
        ("开关没开",         log(armed=0), "probe", False),
        ("launch 全绿",      log(), "launch", True),
        ("入口退化 jni",     log(entry="jni"), "launch", False),
        ("已建过 VM",        log(outcome=4), "launch", False),
        # ★空载荷（ADR-033）：改动前门面传 NULL，41 条单测全绿也照挂 —— 这条判据就是那时的缺口
        ("空载荷 payload=0", log(payload="0"), "launch", False),
        ("老日志没有 payload 字段", log(payload=None), "launch", False),
        # ★新格式（2026-12-09 起门面会打 paths=n/3）★：漏了正则里的可选组就会整条失配，
        #   判据报「没有 launch 行」—— 而那行明明在。这条用例专门钉住那个假红。
        ("新格式含 paths=3/3",  log(paths="3"), "launch", True),
        # ★paths 不作对错判据★：形态 B（JavaLauncher 自己 push -D）会给 1/3，不该判红。
        ("paths=1/3 仍判绿",   log(paths="1"), "launch", True),
        ("老日志没有 paths 字段", log(paths=None), "launch", True),
    ]

    bad = 0
    for name, text, mode, want in cases:
        results, _ = MODES[mode](text)
        got = all(ok for _, ok, _ in results)
        mark = "PASS" if got == want else "FAIL"
        if got != want:
            bad += 1
        print(f"  [{mark}] self-test {name}（{mode}）："
              f"期望{'通过' if want else '不通过'}，实际{'通过' if got else '不通过'}")
    return 0 if bad == 0 else 1


def main():
    ap = argparse.ArgumentParser(description="Pojav 后端日志判据（docs/DEVICE-TEST-PLAN.md T3/T4）")
    ap.add_argument("log", nargs="?", help="导出的日志路径（设置 › 关于 › 日志）")
    ap.add_argument("--mode", choices=sorted(MODES), default="probe")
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
    results, meta = MODES[args.mode](text)

    print(f"Pojav 后端判据（mode={args.mode}）—— {args.log}")
    print("-" * 72)
    failed = []
    for key, ok, note in results:
        print(f"  [{'PASS' if ok else 'FAIL'}] {TITLES.get(key, key):<38} {note}")
        if not ok:
            failed.append(key)
    print("-" * 72)

    if not failed:
        print("结论：该模式的判据全部满足。")
        if args.mode == "probe":
            print("      下一步：真启动仍需协调方（Phase 2）；T4 的 P1 判据见 --mode launch。")
        return 0

    print("结论：不满足，按下表逐条处理（★别跳过第一条★）：")
    for key in failed:
        print(f"  · {key}: {NEXT_STEP.get(key, '见 DEVICE-TEST-PLAN.md')}")
    if meta.get("outcome") == 4:
        print("  ⚠ outcome=4 不是崩溃：请重启 App 再测，本次数据不能作 P1 证据。")
    return 1


if __name__ == "__main__":
    sys.exit(main())

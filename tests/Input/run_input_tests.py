#!/usr/bin/env python3
"""
Air2 tests/Input —— 输入层单测运行器。

做什么：
  用 clang 把 Natives/Input 下的【真实实现】与测试文件编译成 macOS 可执行文件并运行。

为什么单独一个 runner（而不是塞进 tests/Backend）：
  Backend 那组是 Foundation-only 的策略层；输入层要 CoreGraphics（CGPoint），
  链接参数不同。混在一起会让 Backend 的"零依赖"性质变得不明确。

为什么是【真编译 + 真运行】：
  手柄的方向判定是 8 扇区边界，差一格的表现是"推北边往东北走"——
  真机上只觉得"手柄有点飘"，没有任何日志能提示。这种错误只能靠断言边界值抓，
  靠眼睛看代码是看不出来的。

用法：
    python3 tests/Input/run_input_tests.py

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
INPUT = os.path.join(ROOT, "Natives", "Input")
SUPPORT = os.path.join(ROOT, "Natives", "Support")

IMPL_GAMEPAD_MATH = os.path.join(INPUT, "A2GamepadMath.m")
IMPL_GAMEPAD_BINDING = os.path.join(INPUT, "A2GamepadBinding.m")
IMPL_KEYCODE_MAP = os.path.join(INPUT, "A2KeyCodeMap.m")
IMPL_LAYOUT_IO = os.path.join(INPUT, "A2ControlLayoutIO.m")
# 布局 IO 会打判据行（evdev 换算失败要留痕），所以链真实实现而不是打桩 ——
# 打桩会让"日志里该有的告警"在测试里静默消失。
IMPL_LOG = os.path.join(SUPPORT, "a2_log.m")

# 每项：(可执行文件名, 实现文件, 测试文件)
PROGRAMS = [
    ("gamepad_math_tests",
     [IMPL_GAMEPAD_MATH],
     os.path.join(HERE, "gamepad_math_tests.m")),
    # 按键绑定与按下状态：引用计数、去重、ReleaseAll、缓冲不足回滚。
    # 手柄的 bug 几乎全在"按下与抬起不配对"，只能靠断言抓。
    ("gamepad_binding_tests",
     [IMPL_GAMEPAD_BINDING],
     os.path.join(HERE, "gamepad_binding_tests.m")),
    # FCL/ZL2 导入：evdev→GLFW 换算、尺寸语义（dp/百分比/wrap_content）、
    # 四种事件优先级。这批错了不会崩，只会"导入后按键全不对"，必须由断言锁住。
    ("control_layout_io_tests",
     [IMPL_KEYCODE_MAP, IMPL_LAYOUT_IO, IMPL_LOG],
     os.path.join(ROOT, "tests", "Natives", "control_layout_io_tests.m")),
]

# 头文件搜索路径：输入层自己 + Support（a2_log.h）
INCLUDE_DIRS = [INPUT, SUPPORT]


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
           "-framework", "CoreGraphics", "-o", binary] + sources

    print("\n--- %s ---" % name)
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


def check_headers_standalone(clang):
    """输入层头文件逐个自洽编译。

    理由同 tests/Backend/run_backend_tests.py：同一个 .m 组里，某个 .h 缺 import
    可能被同组别的文件"碰巧"救活，直到别的 target 单独 include 它才炸。
    """
    headers = [f for f in sorted(os.listdir(INPUT))
               if f.endswith(".h") and (f.startswith("A2Gamepad") or f.startswith("A2KeyCodeMap")
                                        or f.startswith("A2ControlLayoutIO"))]
    if not headers:
        print("[headers] 没有可检查的头文件")
        return True

    failed = []
    for name in headers:
        cmd = [clang, "-fsyntax-only", "-x", "objective-c-header", "-fobjc-arc"] + \
              ["-I", INPUT, "-I", SUPPORT, os.path.join(INPUT, name)]
        p = subprocess.run(cmd, capture_output=True, text=True)
        if p.returncode != 0:
            failed.append((name, p.stderr))

    if failed:
        print("\n[headers] ✗ %d / %d 个头文件不能独立编译：" % (len(failed), len(headers)))
        for name, err in failed:
            print("\n--- %s ---" % name)
            for ln in [l for l in err.splitlines() if l.strip()][:8]:
                print("  " + ln)
        return False

    print("[headers] ✓ %d 个头文件均可独立编译" % len(headers))
    return True


def main():
    missing = []
    for _, impls, test_file in PROGRAMS:
        for src in list(impls) + [test_file]:
            if not os.path.exists(src):
                missing.append(src)
    if missing:
        for src in missing:
            print("缺少源文件或测试文件（未取入对应分支？）: %s" % src)
        # 单个测试缺文件时跳过而不是整体失败：`A2ControlLayoutIO` 的测试来自
        # feat/control-system-runtime，尚未取入时不该让手柄那组也跑不了。
        PROGRAMS[:] = [p for p in PROGRAMS
                       if all(os.path.exists(s) for s in list(p[1]) + [p[2]])]
        if not PROGRAMS:
            print("[runner] 没有可运行的测试，视为失败")
            return 1
        print("[runner] 跳过缺失项，继续运行剩余 %d 组\n" % len(PROGRAMS))

    clang = find_clang()
    if not clang:
        print("找不到 clang（本测试需在装有 Xcode 命令行工具的 macOS 上运行）")
        return 1
    print("clang = %s" % clang)

    tmpdir = tempfile.mkdtemp(prefix="a2input_tests_")

    headers_ok = check_headers_standalone(clang)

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

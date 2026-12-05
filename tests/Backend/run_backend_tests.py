#!/usr/bin/env python3
"""
Air2 tests/Backend —— 后端策略 / 状态机 / 请求 三组单测运行器（★仓内测试入口★）。

做什么：
  用 clang 把 Air2/Core/Backend 下的【真实实现】分别与三个测试文件编译成
  三个 macOS 可执行文件并运行，汇总 PASS/FAIL。

为什么是【真编译 + 真运行】而不是源码扫描：
  本层要锁住的是「1.12.2 只能走 pojav」「1.17 以下不出现 self」「JRE 由版本推导」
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

# 每项：(可执行文件名, 它需要的实现文件, 测试文件)
PROGRAMS = [
    ("backend_policy_tests",
     [IMPL_CAPABILITIES, IMPL_FACTS, IMPL_MATRIX, IMPL_POLICY],
     os.path.join(HERE, "backend_policy_tests.m")),
    ("backend_session_tests",
     [IMPL_SESSION],
     os.path.join(HERE, "backend_session_tests.m")),
    ("backend_request_tests",
     [IMPL_REQUEST],
     os.path.join(HERE, "backend_request_tests.m")),
    # ADR-026 / O1：JVM 唯一所有者。这一组锁的是「必崩」级行为
    # （二次建 VM ⇒ SIGTRAP），真机几乎不可能稳定复现。
    ("jvm_host_tests",
     [IMPL_REQUEST, IMPL_JVM_HOST],
     os.path.join(HERE, "jvm_host_tests.m")),
    ("request_builder_tests",
     [IMPL_BUILDER],
     os.path.join(HERE, "request_builder_tests.m")),
]

INCLUDE_DIRS = [BACKEND, JVM]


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
    total_pass = 0
    total_fail = 0
    all_ok = True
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

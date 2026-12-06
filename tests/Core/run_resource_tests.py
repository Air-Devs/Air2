#!/usr/bin/env python3
"""
Air2 tests/Core —— 已安装资源统一领域层 行为单测运行器。

做什么：
  用 clang 把【仓内真实实现】Core/Resources 全部源文件 + 既有 A2ModScanner /
  A2ResourceScanner / A2GameFiles / A2ZipReader 与测试文件编成 macOS 可执行文件，
  在临时目录里造 mods / resourcepacks / options.txt 真跑一遍。

为什么必须真跑：
  toggle 是「同目录改名」、delete 是「真删文件」、options 是「原子写回」——
  这些全是文件系统上的后果，源码扫描证明不了。

用法：
    python3 tests/Core/run_resource_tests.py
退出码：0 = 全部通过；1 = 有 FAIL 或编译失败。
"""
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))

SOURCES = [
    "Air2/Core/Resources/A2ResourceError.m",
    "Air2/Core/Resources/A2ResourceKind.m",
    "Air2/Core/Resources/A2ResourceItem.m",
    "Air2/Core/Resources/A2ResourceStore.m",
    "Air2/Core/Resources/A2OptionsFile.m",
    "Air2/Core/Resources/A2ResourcePackSelection.m",
    "Air2/Core/Resources/A2NBTReader.m",
    "Air2/Core/Resources/A2World.m",
    "Air2/Core/Resources/A2WorldScanner.m",
    "Air2/Core/Resources/Providers/A2ModResourceProvider.m",
    "Air2/Core/Resources/Providers/A2ResourcePackResourceProvider.m",
    "Air2/Core/Resources/Providers/A2WorldResourceProvider.m",
    "Air2/Core/Resources/Providers/A2ScreenshotResourceProvider.m",
    "Air2/Core/Addons/A2ModScanner.m",
    "Air2/Core/Addons/A2LocalMod.m",
    "Air2/Core/Addons/A2ResourceScanner.m",
    "Air2/Core/Addons/A2ResourcePack.m",
    "Air2/Core/Addons/A2ZipReader.m",
    "Air2/Core/Path/A2GameFiles.m",
    "Air2/Utils/A2Strings.m",
    "Air2/Utils/A2Log.m",
    "tests/Core/resource_domain_tests.m",
]

INCLUDE_DIRS = [
    "Air2/Core/Resources",
    "Air2/Core/Resources/Providers",
    "Air2/Core/Addons",
    "Air2/Core/Path",
    "Air2/Utils",
]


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


def main():
    for src in SOURCES:
        if not os.path.exists(os.path.join(ROOT, src)):
            print("缺少源文件: %s" % src)
            return 1

    clang = find_clang()
    if not clang:
        print("找不到 clang（本测试需在装有 Xcode 命令行工具的 macOS 上运行）")
        return 1
    print("clang = %s" % clang)

    workdir = tempfile.mkdtemp(prefix="a2resource_")
    binary = os.path.join(workdir, "resource_domain_tests")

    cmd = [clang, "-fobjc-arc", "-Wall", "-Wno-unused-parameter"]
    for inc in INCLUDE_DIRS:
        cmd += ["-I", os.path.join(ROOT, inc)]
    cmd += ["-framework", "Foundation", "-framework", "CoreFoundation", "-lz"]
    cmd += ["-o", binary]
    cmd += [os.path.join(ROOT, s) for s in SOURCES]

    print("compile: clang -fobjc-arc ... -o resource_domain_tests")
    ci = subprocess.run(cmd, capture_output=True, text=True)
    if ci.stderr.strip():
        print("--- clang 输出 ---")
        print(ci.stderr.strip())
    if ci.returncode != 0:
        print("!! 编译失败（rc=%d）" % ci.returncode)
        return 1

    env = dict(os.environ)
    env["TMPDIR"] = os.path.join(workdir, "tmp")
    os.makedirs(env["TMPDIR"], exist_ok=True)

    print("run: %s\n" % binary)
    run = subprocess.run([binary], capture_output=True, text=True, env=env)
    out = run.stdout + run.stderr
    sys.stdout.write(out)

    failures = sum(1 for ln in out.splitlines() if ln.startswith("FAIL"))
    checks = 0
    for ln in out.splitlines():
        if ln.startswith("__A2RES_CHECKS="):
            try:
                checks = int(ln.split("=", 1)[1])
            except ValueError:
                checks = 0
    print("\n[runner] 解析结果：CHECK=%d FAIL=%d" % (checks, failures))

    if failures or run.returncode != 0:
        return 1
    if checks == 0:
        print("[runner] 未解析到任何断言，视为失败")
        return 1
    print("[runner] 全部通过 ✓")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""
Air2 —— Pojav 隔离区语法检查（ADR-026 / O5）。

做什么：
  对 Air2/Player/Backends/Pojav 下的每个 .m 跑一次 `clang -fsyntax-only`。
  不做链接、不产生产物、不影响主 target。

为什么需要这个单独的一步：
  隔离区的代码**不加入主 target**（O5：物理隔离，只经 facade 暴露）。所以
  「这些文件能不能编译」这件事，主构建根本不回答。而 Phase 3 的搬运正是
  一批一批往里放代码 —— 没有这一步，放进去的东西要到 Phase 5 接 facade 时
  才发现编不过，那时已经堆了几十个文件，错误互相掩盖。

  换句话说：这一步是**搬运期间的安全网**，让每个批次放进来时就有反馈。

为什么在非 macOS 上不红：
  本仓有开发者用 Linux 做逻辑层开发（Core/Backend 那套是 Foundation-only）。
  没有 iOS SDK 时无法语法检查，此时返回 0 并打印「跳过」——不是为了让它绿，
  而是因为「本机没有 SDK」和「代码编不过」是两件不同的事，混成一个红会让人
  开始忽略这一步。

用法：
    python3 scripts/check_pojav_quarantine.py

退出码：0 = 全部通过或跳过；1 = 有文件语法检查失败。
"""
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
QUARANTINE = os.path.join(ROOT, "Air2", "Player", "Backends", "Pojav")

# 编译参数：
#   -fobjc-arc      仓内全部 ARC（上游 Pojav 也是 ARC，缺了会报一堆 retain/release）
#   -fmodules       Pojav 的头文件大量 `#import <UIKit/UIKit.h>`，走 modules 更快也更接近 Xcode
#   -target         与工程部署目标一致（iOS 14.0），否则可用性检查会误报
TARGET = "arm64-apple-ios14.0"
BASE_FLAGS = ["-fsyntax-only", "-fobjc-arc", "-fmodules", "-Wno-nullability-completeness"]


def find_sdk():
    xcrun = shutil.which("xcrun")
    if not xcrun:
        return None
    try:
        out = subprocess.run([xcrun, "--sdk", "iphoneos", "--show-sdk-path"],
                             capture_output=True, text=True, timeout=30)
        if out.returncode == 0 and out.stdout.strip():
            return out.stdout.strip()
    except Exception:
        pass
    return None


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


def include_dirs():
    """隔离区内所有含 .h 的目录 + Natives（jni.h 的唯一副本在那儿）。

    注意 Pojav 快照里原本也带一份 jni.h，与本仓 `Natives/jni.h` **逐字相同**
    （已 diff 验证，1142 行零差异），所以没有搬第二份 —— 两份同名头并存是
    典型的「今天能编、改天换个编译顺序就炸」。
    """
    dirs = [os.path.join(ROOT, "Natives")]
    for dirpath, _, files in os.walk(QUARANTINE):
        if any(f.endswith(".h") for f in files):
            dirs.append(dirpath)
    # ★叶子层（Utils）要放进来★：隔离区允许依赖 `Air2/Utils`（纯 Foundation 的值对象/
    #   纯函数，如 `A2LaunchMemory`），但**不允许**依赖 `UI/`、`App/`（R2）。
    #   漏掉这一条的表现是「单测编得过、语法门编不过」—— 两边 include 路径不一致，
    #   而给出红/绿的是后者，所以必须在这里补齐，而不是把 header 的 import 去掉。
    #   边界仍由 verify_backend_boundary.py 的 R2 守着：这里只加路径，不放宽规则。
    dirs.append(os.path.join(ROOT, "Air2", "Utils"))
    # Core/Logging（`A2Logger.h`）：同样是纯 Foundation 的叶子设施，`JavaLauncher.m`
    # 用它打启动日志。★只加叶子层★：`Air2/Core/` 下带 UI 的头不在其中。
    dirs.append(os.path.join(ROOT, "Air2", "Core", "Logging"))
    # ★B-4 新增两个叶子层★（2026-12-13）：
    #   · Core/Settings（`A2Settings.h`）—— `LauncherPreferences.m` 的壳转调它；
    #   · Core/Version（`A2JavaRuntimeCatalog.h`）—— `getSelectedJavaHome` 的目录表。
    #   两者都是纯逻辑层（Foundation），不是 UI/App ⇒ R2 不拦。
    #   ★为什么必须在这里也加★：这份语法门与主 target 是两套 include 路径，
    #   只改 gen_xcodeproj 会出现「CI 语法门红、真实编译绿」（或反过来），
    #   而给出红绿判断的是语法门 —— 两边必须同时补。
    dirs.append(os.path.join(ROOT, "Air2", "Core", "Settings"))
    dirs.append(os.path.join(ROOT, "Air2", "Core", "Version"))
    # ★B-4.6★：`JavaLauncher.m` 要借 `A2JvmHost` 的「进程内只建一次 VM」记账。
    #   它是 Player 层的纯逻辑类（不碰 UI/App），R2 不拦。
    dirs.append(os.path.join(ROOT, "Air2", "Player", "Jvm"))
    # ★B-4.6★：`A2JvmHost.h` 自己 import `A2BackendRequest.h`（Core/Backend）。
    dirs.append(os.path.join(ROOT, "Air2", "Core", "Backend"))
    # ★2026-12-13★：`JavaLauncher.m` 改走 native 二段式后 `#import "a2_launch.h"`。
    #   它住在 `Natives/Context`，而这里原来只有 `Natives` 根目录（放 jni.h 的）。
    #   ★为什么必须补★：主 target 的 `NATIVES_INCLUDE_DIRS` 早就含 Context/Support/…，
    #   于是出现「真实编译绿、语法门红」—— 而给红绿的是语法门。
    #   只加路径，R2 不受影响（它管的是 import 的方向，不是搜索路径）。
    dirs.append(os.path.join(ROOT, "Natives", "Context"))
    return dirs


def main():
    if not os.path.isdir(QUARANTINE):
        print("隔离区不存在（Phase 3 之前）：跳过")
        return 0

    sources = []
    for dirpath, _, files in os.walk(QUARANTINE):
        for f in sorted(files):
            if f.endswith(".m") or f.endswith(".mm"):
                sources.append(os.path.join(dirpath, f))

    if not sources:
        print("隔离区暂无 .m 源文件（仅文档骨架）：跳过")
        return 0

    sdk = find_sdk()
    clang = find_clang()
    if not sdk or not clang:
        print("无 iOS SDK / clang（非 macOS 环境）：跳过语法检查（%d 个 .m 未检查）" % len(sources))
        print("  这条不是绿，是「没测」。CI 的 macos runner 会真正执行。")
        return 0

    inc = []
    for d in include_dirs():
        inc += ["-I", d]

    failed = []
    for src in sources:
        rel = os.path.relpath(src, ROOT)
        cmd = [clang] + BASE_FLAGS + ["-target", TARGET, "-isysroot", sdk] + inc + [src]
        p = subprocess.run(cmd, capture_output=True, text=True)
        if p.returncode != 0:
            failed.append((rel, p.stderr))
        else:
            print("  ok   %s" % rel)

    print()
    if failed:
        print("[失败] %d / %d 个文件语法检查未通过：" % (len(failed), len(sources)))
        for rel, err in failed:
            print("\n--- %s ---" % rel)
            # ★先挑 error 行★（2026-12-13 踩过）：原来只打 stderr 头 12 行，
            #   而 clang 会把 include 进来的头文件里的 **warning** 排在前面
            #   （`-Wnullability-inferred-on-nested-type` 一次就刷 10 行），
            #   真正的 `error:` 被挤到第 13 行之后 ⇒ CI 只看到一堆警告，
            #   完全不知道哪里编不过。
            #   现在：有 error 就只打 error（前后各带 2 行上下文），没有才退回头 12 行。
            all_lines = [ln for ln in err.splitlines() if ln.strip()]
            err_idx = [i for i, ln in enumerate(all_lines) if " error:" in ln or ln.startswith("error:")]
            if err_idx:
                picked, last = [], -10
                for i in err_idx:
                    for k in range(max(0, i - 2), min(len(all_lines), i + 3)):
                        if k > last:
                            picked.append(all_lines[k])
                            last = k
                    if len(picked) >= 20:
                        break
                lines = picked[:20]
            else:
                lines = all_lines[:12]
            for ln in lines:
                print("  " + ln)
        return 1

    print("[通过] %d 个隔离区源文件语法检查全部通过" % len(sources))
    return 0


if __name__ == "__main__":
    sys.exit(main())

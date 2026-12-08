#!/usr/bin/env bash
# ============================================================
# Air2 — 结构与规范检查
# 目的：用机器挡住"石山代码"的常见形态
#   1. 未登记的顶层目录
#   2. 超大文件
#   3. 禁用命名
#   4. Core 层依赖 UI 框架
# 依赖：仅 POSIX 工具 + find/grep，兼容 GNU 与 BusyBox
# 退出码非 0 即失败。
# ============================================================
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2

FAIL=0
warn() { printf '  \033[33m[警告]\033[0m %s\n' "$*"; }
err()  { printf '  \033[31m[错误]\033[0m %s\n' "$*"; FAIL=1; }
ok()   { printf '  \033[32m[通过]\033[0m %s\n' "$*"; }

# 收集源文件（跨平台：不用 grep --include）
collect() {
    find "$@" -type f \
        \( -name '*.swift' -o -name '*.m' -o -name '*.mm' \
           -o -name '*.c' -o -name '*.h' -o -name '*.java' \) 2>/dev/null
}

# ------------------------------------------------------------
# 1. 顶层目录白名单
# ------------------------------------------------------------
echo "==> 1. 顶层目录检查"
ALLOWED_TOP="Air2 Air2.xcodeproj Air2JITHelper Natives JavaApp Libraries Assets cmake scripts docs tests .github"
bad_top=0
for path in * .github; do
    [ -e "$path" ] || continue
    [ -d "$path" ] || continue
    case "$path" in .git) continue ;; esac
    if ! printf ' %s ' "$ALLOWED_TOP" | grep -q " $path "; then
        err "未登记的顶层目录: $path （请先在 docs/ARCHITECTURE.md 登记）"
        bad_top=1
    fi
done
[ "$bad_top" -eq 0 ] && ok "顶层目录全部已登记"

# ------------------------------------------------------------
# 2. 文件规模
# ------------------------------------------------------------
# 说明：这里不设硬性行数上限。
#
# 原因：UIKit 的 Auto Layout 是声明式的，一条约束一行，
# 一个稍复杂的卡片 30~40 行约束很正常。按行数强制拆分会把
# 「一个完整的视图」硬切成多份，为了满足指标反而增加了
# 跨文件跳转的成本（分类访问主类私有属性还需要额外的内部头文件）。
#
# 所以行数只作为提示信号：超过 1000 行时，通常确实说明
# 这个文件承担了多个职责，值得看一眼是否需要拆。
# 是否真的拆，由人判断职责边界，不由行数决定。
echo "==> 2. 文件规模检查（提示性）"
HINT=1000
big=0
collect Air2 Natives JavaApp > /tmp/.air2_files.$$
while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ -f "$f" ] || continue
    n=$(wc -l < "$f" | tr -d ' ')
    [ -n "$n" ] || continue
    if [ "$n" -gt "$HINT" ]; then
        warn "$f 有 $n 行，值得确认一下是否承担了多个职责"
        big=1
    fi
done < /tmp/.air2_files.$$
[ "$big" -eq 0 ] && ok "无超长文件"

# ------------------------------------------------------------
# 3. 禁用命名（针对文件名/类型名）
# ------------------------------------------------------------
echo "==> 3. 命名检查"
BAD='(Utils2|ManagerNew|NewManager|Common|Helper)\.'
found=$(cat /tmp/.air2_files.$$ | grep -E "$BAD" || true)
if [ -n "$found" ]; then
    for f in $found; do err "禁用命名: $f"; done
else
    ok "无禁用命名"
fi

# ------------------------------------------------------------
# 4. Core 层不得依赖 UI 框架
# ------------------------------------------------------------
echo "==> 4. 分层检查"
if [ -d Air2/Core ]; then
    corefiles=$(find Air2/Core -type f -name '*.swift' 2>/dev/null)
    leaked=""
    if [ -n "$corefiles" ]; then
        leaked=$(grep -lE '^[[:space:]]*import[[:space:]]+(SwiftUI|UIKit)' $corefiles 2>/dev/null || true)
    fi
    if [ -n "$leaked" ]; then
        for f in $leaked; do err "Core 层不得依赖 UI 框架: $f"; done
    else
        ok "Core 层无 UI 依赖"
    fi
else
    ok "Core 层尚未创建，跳过"
fi

# ------------------------------------------------------------
# 5. 遗留标记统计（提示，不阻塞）
# ------------------------------------------------------------
echo "==> 5. 遗留标记"
n_todo=$(cat /tmp/.air2_files.$$ | xargs grep -lE 'TODO|FIXME|XXX' 2>/dev/null | wc -l | tr -d ' ')
n_todo=${n_todo:-0}
if [ "$n_todo" -gt 0 ]; then
    warn "有 $n_todo 个文件含 TODO/FIXME（超过一个迭代周期未处理应删除）"
else
    ok "无遗留标记"
fi

rm -f /tmp/.air2_files.$$

# ------------------------------------------------------------
# 6. 头文件引用检查
# ------------------------------------------------------------
# 之前这一步只在 CI 跑，本地漏检了三次才被发现。
# 引用了不存在的头文件时，编译器会报错，但等 CI 要几分钟。
echo "==> 6. 头文件引用检查"
if [ -f "$ROOT/scripts/check_imports.py" ]; then
    if ! python3 "$ROOT/scripts/check_imports.py" 2>&1 | tail -20; then
        :   # 详细错误已由脚本输出
    fi
    if ! python3 "$ROOT/scripts/check_imports.py" >/dev/null 2>&1; then
        err "存在无法解析的头文件引用"
    fi
fi

# ------------------------------------------------------------
# 7. ObjC 静态检查
# ------------------------------------------------------------
# 没有本地编译器，靠脚本过滤掉「一眼能看出」的编译错误，
# 减少 CI 往返。真实编译仍需 Xcode。
echo "==> 7. ObjC 静态检查"
if [ -f "$ROOT/scripts/lint_objc.py" ]; then
    if python3 "$ROOT/scripts/lint_objc.py" 2>&1 | tail -20; then
        :
    else
        err "ObjC 静态检查未通过"
    fi
fi

# ------------------------------------------------------------
# 8. 帧性能判据层：与渲染器解耦 + 禁石山（[FRAME-PERF]）
# ------------------------------------------------------------
# 为什么并进这里：本层「不得出现后端专有名」「每个对外函数必须有调用点」两条都是
# 可机器判定的硬约束（同 verify_ownglfw_native.py 的做法）；挂进 lint 才能被 CI 挡住。
echo "==> 8. 帧性能判据层（解耦 / 禁石山）"
if [ -f "$ROOT/scripts/verify_frame_perf_native.py" ]; then
    if ! python3 "$ROOT/scripts/verify_frame_perf_native.py"; then
        err "帧性能判据层静态自证未通过（见上方输出）"
    fi
fi

# ------------------------------------------------------------
# 9. 二级界面去玻璃（MD3 口径）
# ------------------------------------------------------------
# 口径：一级页面（启动器）保留玻璃，二级界面一律 MD3、不许有玻璃 API。
# 判据是「白名单 + 阴性对照 + 二级清单命中 = 0」三条断言，
# 详见 scripts/check_no_glass.py 与 docs/DECISIONS.md。
echo "==> 9. 二级界面去玻璃检查"
if [ -f "$ROOT/scripts/check_no_glass.py" ]; then
    if python3 "$ROOT/scripts/check_no_glass.py" 2>&1 | tail -25; then
        :
    else
        err "二级界面去玻璃检查未通过"
    fi
fi

# ------------------------------------------------------------
# 10. 后端边界（ADR-026）
# ------------------------------------------------------------
# 六条规则：隔离区符号 / 隔离区上行 / JVM 唯一入口 / 后端 ID 常量 /
# A2-ADAPT reason 枚举 / PATCHES.md 台账双向。
# 为什么必须机器化：这几条被违反时都不会编译报错，只会在真机上变成
# 「第二个建 VM 的人拿到 SIGTRAP」「两个后端抢 surface」这类难查问题。
echo "==> 10. 后端边界（ADR-026）"
if [ -f "$ROOT/scripts/verify_backend_boundary.py" ]; then
    if ! A2_LINT_QUIET=1 python3 "$ROOT/scripts/verify_backend_boundary.py"; then
        err "后端边界检查未通过（见上方输出）"
    fi
fi

# ------------------------------------------------------------
# 11. 基线判据脚本自测
# ------------------------------------------------------------
# 判据脚本也在腐化：改一条正则、换个锚点，它就会安静地永远判 PASS ——
# 那时 docs/BASELINE.md 上的「已录」全是假的。用内置样本钉住它的判断力。
echo "==> 11. 判据脚本自测"
if [ -f "$ROOT/scripts/check_baseline_log.py" ]; then
    if ! python3 "$ROOT/scripts/check_baseline_log.py" --self-test; then
        err "基线判据脚本自测失败（判据本身已不可信）"
    fi
fi
# Pojav 后端判据（docs/DEVICE-TEST-PLAN.md 的 T3/T4）。★与基线脚本同款要求★：
# 判据脚本自己腐化，比没有判据更危险 —— 它会让「测过了」变成一句空话。
if [ -f "$ROOT/scripts/check_pojav_log.py" ]; then
    if ! python3 "$ROOT/scripts/check_pojav_log.py" --self-test; then
        err "Pojav 判据脚本自测失败（判据本身已不可信）"
    fi
fi

# ------------------------------------------------------------
# 12. B-3 接线就绪度（信息性：未就绪不报错，但自测必须过）
# ------------------------------------------------------------
# 「Pojav 什么时候可以接线」以前只写在文档里，而文档会过期。这里读代码给结论。
# ★故意不阻塞★：未就绪是当前正常状态；等它 4/4，才是该接线的信号。
# 但**它自己的自测必须阻塞** —— 一个恒说"就绪"的检查比没有更危险（会让人提前接线）。
echo "==> 12. B-3 接线就绪度（信息性）"
if [ -f "$ROOT/scripts/check_wiring_readiness.py" ]; then
    python3 "$ROOT/scripts/check_wiring_readiness.py" || true
    if ! python3 "$ROOT/scripts/check_wiring_readiness.py" --self-test >/tmp/a2_wiring_selftest.out 2>&1; then
        cat /tmp/a2_wiring_selftest.out
        err "接线就绪度检查的自测失败（它的结论不再可信）"
    fi
fi


echo ""
if [ "$FAIL" -eq 0 ]; then
    printf '\033[32m检查通过\033[0m\n'
else
    printf '\033[31m检查失败\033[0m\n'
fi
exit "$FAIL"

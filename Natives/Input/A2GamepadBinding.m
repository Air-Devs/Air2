// ============================================================================
//  Natives/Input/A2GamepadBinding.m
//  Air2 —— 物理手柄按键绑定与按下状态 · 实现
// ----------------------------------------------------------------------------
//  算法选择：**全量重算 + 差异投递**，不做增量。
//  增量写法（按下一个按钮就直接发它绑定的键）在"两个按钮映射同一个键"时
//  一定漏 release：先按 A（走）再按 B（也走），松 B 就发了 release，角色停了，
//  但 A 还按着。全量重算每次拿"所有仍按着的按钮"重算落点计数，
//  计数归零才 release，这类错误从根上不可能出现。
//
//  开销：15 个按钮 × 最多 3 个落点 = 45 次比较，在一帧一次的量级上可忽略。
// ============================================================================
#import "A2GamepadBinding.h"

#include <string.h>

/// GLFW 键码（与 glfw_keycodes.h 一致；这里不 import 是为了让本文件可独立单测）。
enum {
    kKeySpace       = 32,
    kKeyE           = 69,
    kKeyQ           = 81,
    kKeyEscape      = 256,
    kKeyTab         = 258,
    kKeyRight       = 262,
    kKeyLeft        = 263,
    kKeyDown        = 264,
    kKeyUp          = 265,
    kKeyLeftShift   = 340,
    kKeyLeftControl = 341,
};

static A2GamepadTarget A2Key(int code)   { A2GamepadTarget t = { A2GamepadTargetKindKey, code };   return t; }
static A2GamepadTarget A2Mouse(int code) { A2GamepadTarget t = { A2GamepadTargetKindMouse, code }; return t; }

int A2GamepadDefaultBindings(A2GamepadBinding bindings[A2GamepadButtonCount]) {
    if (bindings == NULL) return 0;
    memset(bindings, 0, sizeof(A2GamepadBinding) * A2GamepadButtonCount);

    // 有绑定的按钮才写 count；其余保持 0（= 未绑定，不投递任何键）。
    // Guide 故意不绑：它在 iOS 上由系统占用，绑了也收不到，写了只会误导下一个人。
    bindings[A2GamepadButtonA].targets[0] = A2Key(kKeySpace);
    bindings[A2GamepadButtonA].count = 1;

    bindings[A2GamepadButtonB].targets[0] = A2Key(kKeyLeftShift);
    bindings[A2GamepadButtonB].count = 1;

    bindings[A2GamepadButtonX].targets[0] = A2Key(kKeyE);
    bindings[A2GamepadButtonX].count = 1;

    bindings[A2GamepadButtonY].targets[0] = A2Key(kKeyQ);
    bindings[A2GamepadButtonY].count = 1;

    // 攻击 / 使用走鼠标通道：Minecraft 里这两个是鼠标左/右键，不是键盘键。
    bindings[A2GamepadButtonLeftBumper].targets[0] = A2Mouse(0);
    bindings[A2GamepadButtonLeftBumper].count = 1;

    bindings[A2GamepadButtonRightBumper].targets[0] = A2Mouse(1);
    bindings[A2GamepadButtonRightBumper].count = 1;

    bindings[A2GamepadButtonBack].targets[0] = A2Key(kKeyTab);
    bindings[A2GamepadButtonBack].count = 1;

    bindings[A2GamepadButtonStart].targets[0] = A2Key(kKeyEscape);
    bindings[A2GamepadButtonStart].count = 1;

    // 左摇杆按下 = 疾跑（与屏幕控件的「跑」一致：左 Ctrl）。
    bindings[A2GamepadButtonLeftThumb].targets[0] = A2Key(kKeyLeftControl);
    bindings[A2GamepadButtonLeftThumb].count = 1;

    bindings[A2GamepadButtonDPadUp].targets[0]    = A2Key(kKeyUp);
    bindings[A2GamepadButtonDPadUp].count = 1;
    bindings[A2GamepadButtonDPadRight].targets[0] = A2Key(kKeyRight);
    bindings[A2GamepadButtonDPadRight].count = 1;
    bindings[A2GamepadButtonDPadDown].targets[0]  = A2Key(kKeyDown);
    bindings[A2GamepadButtonDPadDown].count = 1;
    bindings[A2GamepadButtonDPadLeft].targets[0]  = A2Key(kKeyLeft);
    bindings[A2GamepadButtonDPadLeft].count = 1;

    int n = 0;
    for (int i = 0; i < A2GamepadButtonCount; i++) {
        if (bindings[i].count > 0) n++;
    }
    return n;
}

A2GamepadBinding A2GamepadBindingForButton(const A2GamepadBinding bindings[A2GamepadButtonCount],
                                           int button) {
    A2GamepadBinding empty;
    memset(&empty, 0, sizeof(empty));
    if (bindings == NULL || button < 0 || button >= A2GamepadButtonCount) {
        return empty;   // ★越界/未绑定一律返回空，绝不返回未初始化的栈值★
    }
    return bindings[button];
}

void A2GamepadStateReset(A2GamepadState *state) {
    if (state == NULL) return;
    memset(state, 0, sizeof(*state));
}

/// 在数组里找落点，返回下标；没有返回 -1。
static int A2TargetIndex(const A2GamepadTarget *arr, int n, A2GamepadTarget t) {
    for (int i = 0; i < n; i++) {
        if (arr[i].kind == t.kind && arr[i].code == t.code) return i;
    }
    return -1;
}

/// 按当前 heldMask 重算所有落点及其引用计数。
static int A2Recompute(const A2GamepadState *state,
                       const A2GamepadBinding bindings[A2GamepadButtonCount],
                       A2GamepadTarget targets[], int refCount[], int capacity) {
    int n = 0;
    for (int b = 0; b < A2GamepadButtonCount; b++) {
        if ((state->heldMask & (1u << b)) == 0) continue;
        const A2GamepadBinding *bind = &bindings[b];
        for (int k = 0; k < bind->count && k < A2GamepadMaxTargetsPerButton; k++) {
            int idx = A2TargetIndex(targets, n, bind->targets[k]);
            if (idx < 0) {
                if (n >= capacity) continue;   // 容量不足宁可少记，也不写越界
                targets[n] = bind->targets[k];
                refCount[n] = 1;
                n++;
            } else {
                refCount[idx]++;
            }
        }
    }
    return n;
}

int A2GamepadStateApply(A2GamepadState *state,
                        const A2GamepadBinding bindings[A2GamepadButtonCount],
                        int button,
                        int pressed,
                        A2GamepadTarget out[],
                        int outDown[],
                        int maxOut) {
    if (state == NULL || bindings == NULL || button < 0 || button >= A2GamepadButtonCount) return 0;
    if (out == NULL || outDown == NULL || maxOut <= 0) return 0;

    unsigned int bit = (1u << button);
    unsigned int before = state->heldMask;
    if (pressed) state->heldMask |= bit;
    else         state->heldMask &= ~bit;
    if (state->heldMask == before) return 0;   // 重复按/重复松：状态没变，不投递

    const int cap = A2GamepadButtonCount * A2GamepadMaxTargetsPerButton;
    A2GamepadTarget cur[A2GamepadButtonCount * A2GamepadMaxTargetsPerButton];
    int curCount[A2GamepadButtonCount * A2GamepadMaxTargetsPerButton];
    int curN = A2Recompute(state, bindings, cur, curCount, cap);

    // 先数一遍需要投递多少条。缓冲不够就整帧回滚 —— 只发一半会让调用方
    // 永远失去剩下的那半个 press（记账已经前进了，下帧就认为"已经按着"）。
    // 宁可这一帧什么都不发、下帧重来，也不能发明一个"按了但没发"的状态。
    int need = 0;
    for (int i = 0; i < curN; i++) {
        if (A2TargetIndex(state->lastTargets, state->lastRefCountCount, cur[i]) < 0) need++;
    }
    for (int i = 0; i < state->lastRefCountCount; i++) {
        if (A2TargetIndex(cur, curN, state->lastTargets[i]) < 0) need++;
    }
    if (need > maxOut) {
        state->heldMask = before;   // 回滚：这次按键当作没发生
        return 0;
    }

    int emitted = 0;

    // ① 新出现的落点 ⇒ press；已存在的落点只更新计数（不重复 press）。
    for (int i = 0; i < curN; i++) {
        int old = A2TargetIndex(state->lastTargets, state->lastRefCountCount, cur[i]);
        int oldCount = (old >= 0) ? state->lastRefCount[old] : 0;
        if (oldCount == 0) {
            out[emitted] = cur[i];
            outDown[emitted] = 1;
            emitted++;
        }
    }

    // ② 消失的落点 ⇒ release（计数归零才算，不能被"另一个按钮还按着"骗过去）。
    for (int i = 0; i < state->lastRefCountCount; i++) {
        if (A2TargetIndex(cur, curN, state->lastTargets[i]) < 0) {
            out[emitted] = state->lastTargets[i];
            outDown[emitted] = 0;
            emitted++;
        }
    }

    // ③ 记账：本次结果即下次的基线。
    state->lastRefCountCount = curN;
    for (int i = 0; i < curN; i++) {
        state->lastTargets[i] = cur[i];
        state->lastRefCount[i] = curCount[i];
    }
    return emitted;
}

int A2GamepadStateReleaseAll(A2GamepadState *state,
                             A2GamepadTarget out[],
                             int outDown[],
                             int maxOut) {
    if (state == NULL || out == NULL || outDown == NULL || maxOut <= 0) return 0;

    int emitted = 0;
    for (int i = 0; i < state->lastRefCountCount && emitted < maxOut; i++) {
        out[emitted] = state->lastTargets[i];
        outDown[emitted] = 0;
        emitted++;
    }
    state->heldMask = 0;
    state->lastRefCountCount = 0;
    return emitted;
}

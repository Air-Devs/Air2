//
//  A2BackendMatrix.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2BackendMatrix.h"

// ---------------------------------------------------------------------------
// 表
// ---------------------------------------------------------------------------
//
// 每行的含义读法：`[min, max]` 版本区间内 ⇒ 用 `javaMajor` 那档 JRE、`lwjglMajor` 代
// LWJGL、默认走 `defaultBackendID`、允许 `allowed` 里的后端（逗号分隔，有序）。
//
// ★为什么 1.13–1.16.5 的 allowed 里没有 self★
//   自研链是 LWJGL3 + kopper/metallum；1.13–1.16.5 虽然也是 LWJGL3，但其 GL 入口
//   走的是固定管线（glBegin 那套），自研侧没有 SFPEW/GL4ES 的转译路径接线，
//   仓内也从未跑通过。写进 allowed = 允许用户选到一个必然失败的组合。
//
// ★为什么 26.x 允许 pojav 却默认 self★
//   26.3 的 SDL 窗口在 Pojav 侧黑屏（未修）。「允许」是因为它在高版本上技术上能起 VM，
//   「默认」不能拿一个已知黑屏的路径当默认。
//
// ★2026-12-07 修正：1.0–1.12.2 的默认从 pojav 改为 self★
//   自研链对老版本走 LWJGL 3.3.3 + lwjglx 兼容层 + KW gl4es（见 A2LaunchSession
//   的 1.12 分支，wantsLWJGL2=NO），实测 1.0–1.12.2 均能启动，故默认给 self；
//   pojav 用真 lwjgl-2 fat jar，仍作为可选（allowed 里保留）。
//   ≤1.6.4 同样改为 self 可跑（实测 1.1）；pojav 对这段未验证，暂不放开。
//   1.13–1.16.5 仍是 self 缺口（固定管线 GL、无转译接线），只给 pojav —— 不变。
//
// ★2026-12-08 补记：`1.17–1.20.x` 这一行内部**并不均匀**★
//   开发者实测：1.20.1 起 self 能正常启动，1.17–1.20.0 **不能** —— 根因是渲染器
//   （1.17 起强制 GL 3.2 core，包内没有可用的 GL 3.2 渲染器；metallum 无该段类集），
//   不是启动链也不是后端协议。本表**按后端能力分段**，没有「渲染器能力」这一维，
//   所以这里不拆行（拆了也只会让默认后端换来换去，问题还在渲染器上）。
//   收窄承诺与另两条缺口的记账见 `docs/COMPAT-MATRIX.md` §2.1 与 `docs/HANDOVER.md` 第十三章。
//
typedef struct {
    const char *rowID;
    NSInteger  minMajor, minMinor, minPatch;   // patch < 0 ⇒ 该 minor 全含
    NSInteger  maxMajor, maxMinor, maxPatch;
    NSInteger  javaMajor;
    NSInteger  lwjglMajor;
    const char *defaultBackendID;              // "" ⇒ 无默认（该段不支持）
    const char *allowed;                        // 逗号分隔；"" ⇒ 全不允许
    const char *versionRange;                   // 人读
} A2BackendMatrixRowC;

// ★这里只能写字面量★：C 静态初始化不接受 ObjC 对象（`A2BackendIDSelf` 是 NSString 变量）。
// 因此「后端 ID 字面量只有一个来源」这条规则对本文件豁免 —— lint 明文放行本文件，
// 并要求 A2BackendCapabilities.m 的常量值与本表逐字一致（由单测对齐）。
static const A2BackendMatrixRowC kA2BackendMatrix[] = {
    // 26.1 起是 MC 的新版本号方案（26.1 / 26.2 / 26.3 …），不再是 1.x。
    { "matrix.modern-26",     26,  0, -1,  26, 99, -1,  25, 3, "self",  "self,pojav", "26.1–26.x" },
    { "matrix.1.21",           1, 21, -1,   1, 21, -1,  21, 3, "self", "self,pojav", "1.21.x" },
    { "matrix.1.17-1.20",      1, 17, -1,   1, 20, -1,  17, 3, "self", "self,pojav", "1.17–1.20.x" },
    // 1.13–1.16.5：自研不支持（见文件头说明），只能 pojav。
    { "matrix.1.13-1.16",      1, 13, -1,   1, 16, -1,   8, 3, "pojav", "pojav", "1.13–1.16.5" },
    // 1.0–1.12.2：self 用 LWJGL 3.3.3 + lwjglx 兼容层 + KW gl4es（默认）；
    //   pojav 用真 lwjgl-2 fat jar（可选）。二者都能跑，默认给自研。
    { "matrix.1.7-1.12",       1,  7, -1,   1, 12, -1,   8, 2, "self", "self,pojav", "1.7.10–1.12.2" },
    // ≤1.6.4：self 同样能跑（开发者实测 1.1）；pojav 对这段未验证，暂不放开。
    { "matrix.legacy-1.0-1.6", 0,  0, -1,   1,  6, -1,   8, 2, "self", "self",      "≤1.6.4" },
};

static const size_t kA2BackendMatrixCount = sizeof(kA2BackendMatrix) / sizeof(kA2BackendMatrix[0]);

// ---------------------------------------------------------------------------
// 版本号解析
// ---------------------------------------------------------------------------
//
// 只取前缀的三段数字：
//   "1.20.1"                → 1.20.1
//   "1.20"                  → 1.20.（patch 未知）
//   "26.2"                  → 26.2.
//   "1.20.1-forge-47.2.0"   → 1.20.1   （后缀忽略：版本 ID 常带加载器后缀）
//   "24w14a"                → 解析失败（快照号，落表外 ⇒ 不可启动，不猜）
//
// 缺失的 patch 用 -1 表示。比较时：作下限按 0 算，作上限按 999 算 ——
// 这样 "1.20" 能落进 `[1.17, 1.20.x]` 而不是漏出去。
//
typedef struct {
    NSInteger major, minor, patch;   // patch = -1 ⇒ 未给出
    BOOL valid;
} A2MCVersion;

static A2MCVersion A2MCVersionParse(NSString *versionID) {
    A2MCVersion v = { 0, 0, -1, NO };
    if (versionID.length == 0) return v;

    // 逐段读数字：遇非数字即停（后缀/预发布标记都不影响版本段判定）。
    NSInteger parts[3] = { 0, 0, -1 };
    NSInteger got = 0;
    NSUInteger i = 0;
    const NSUInteger n = versionID.length;
    while (i < n && got < 3) {
        unichar c = [versionID characterAtIndex:i];
        if (c < '0' || c > '9') break;
        NSInteger value = 0;
        while (i < n) {
            c = [versionID characterAtIndex:i];
            if (c < '0' || c > '9') break;
            value = value * 10 + (NSInteger)(c - '0');
            if (value > 999999) return v;          // 明显不是版本号
            i++;
        }
        parts[got++] = value;
        if (i < n && [versionID characterAtIndex:i] == '.') {
            i++;
            continue;
        }
        break;
    }

    if (got < 2) return v;                          // 至少要有 major.minor
    v.major = parts[0];
    v.minor = parts[1];
    v.patch = (got >= 3) ? parts[2] : -1;
    v.valid = YES;
    return v;
}

/// 把版本压成一个可比较的整数键。patch 缺失时用 `patchFallback` 补齐。
static NSInteger A2MCVersionKey(A2MCVersion v, NSInteger patchFallback) {
    NSInteger patch = (v.patch >= 0) ? v.patch : patchFallback;
    return v.major * 1000000 + v.minor * 1000 + patch;
}

static BOOL A2MCVersionInRow(A2MCVersion v, const A2BackendMatrixRowC *row) {
    A2MCVersion lo = { row->minMajor, row->minMinor, row->minPatch, YES };
    A2MCVersion hi = { row->maxMajor, row->maxMinor, row->maxPatch, YES };
    // 下限用 0 补、上限用 999 补（见文件头）。
    NSInteger lower = A2MCVersionKey(v, 0);
    NSInteger upper = A2MCVersionKey(v, 999);
    // 注意 patch < 0 的行边界（-1 表示「该 minor 全含」）也要归一化。
    if (A2MCVersionKey(lo, 0) > lower) return NO;
    if (A2MCVersionKey(hi, 999) < upper) return NO;
    return YES;
}

static const A2BackendMatrixRowC *A2MatrixRowForVersionID(NSString *versionID) {
    A2MCVersion v = A2MCVersionParse(versionID);
    if (!v.valid) return NULL;
    for (size_t i = 0; i < kA2BackendMatrixCount; i++) {
        if (A2MCVersionInRow(v, &kA2BackendMatrix[i])) return &kA2BackendMatrix[i];
    }
    return NULL;
}

static const A2BackendMatrixRowC *A2MatrixRowForRowID(NSString *rowID) {
    if (rowID.length == 0) return NULL;
    for (size_t i = 0; i < kA2BackendMatrixCount; i++) {
        if ([rowID isEqualToString:@(kA2BackendMatrix[i].rowID)]) return &kA2BackendMatrix[i];
    }
    return NULL;
}

@implementation A2BackendMatrix

+ (NSArray<NSString *> *)allRowIDs {
    NSMutableArray<NSString *> *ids = [NSMutableArray arrayWithCapacity:kA2BackendMatrixCount];
    for (size_t i = 0; i < kA2BackendMatrixCount; i++) {
        [ids addObject:@(kA2BackendMatrix[i].rowID)];
    }
    return ids;
}

+ (nullable NSString *)rowIDForVersionID:(nullable NSString *)versionID {
    const A2BackendMatrixRowC *row = A2MatrixRowForVersionID(versionID);
    return row ? @(row->rowID) : nil;
}

+ (NSInteger)javaMajorForVersionID:(nullable NSString *)versionID {
    const A2BackendMatrixRowC *row = A2MatrixRowForVersionID(versionID);
    return row ? row->javaMajor : 0;
}

+ (NSInteger)lwjglMajorForVersionID:(nullable NSString *)versionID {
    const A2BackendMatrixRowC *row = A2MatrixRowForVersionID(versionID);
    return row ? row->lwjglMajor : 0;
}

+ (nullable NSString *)defaultBackendIDForVersionID:(nullable NSString *)versionID {
    const A2BackendMatrixRowC *row = A2MatrixRowForVersionID(versionID);
    if (row == NULL || row->defaultBackendID[0] == '\0') return nil;
    return @(row->defaultBackendID);
}

+ (NSArray<NSString *> *)allowedBackendIDsForVersionID:(nullable NSString *)versionID {
    const A2BackendMatrixRowC *row = A2MatrixRowForVersionID(versionID);
    if (row == NULL || row->allowed[0] == '\0') return @[];
    NSString *joined = @(row->allowed);
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *piece in [joined componentsSeparatedByString:@","]) {
        NSString *trimmed = [piece stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceCharacterSet]];
        if (trimmed.length) [out addObject:trimmed];
    }
    return out;
}

+ (NSString *)versionRangeForVersionID:(nullable NSString *)versionID {
    const A2BackendMatrixRowC *row = A2MatrixRowForVersionID(versionID);
    return row ? @(row->versionRange) : @"";
}

@end

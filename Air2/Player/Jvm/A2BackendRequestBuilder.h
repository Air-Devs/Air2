//
//  A2BackendRequestBuilder.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  ★ADR-026 §5.3★ Pojav 侧**唯一**的 JVM 参数拼装点。
//
//  ## 为什么 Pojav 不许自己拼命令行
//
//  Pojav 上游的 `JavaLauncher` 里，参数是一行行 `argv.add("-Dpojav.home=" + ...)`
//  写死的。原样搬进来，就意味着「版本 JSON 里声明的 JVM 参数」与「Pojav 写死的
//  参数」成了两套并行逻辑 —— 今天靠人肉对齐，明天就漂移，而且漂移的症状是
//  「某个版本莫名其妙起不来」，最难查。
//
//  所以规矩是：**Pojav 只声明「我要这几个属性」，不参与怎么拼。**
//  声明是一张字典（`+pojavTemplate`），拼装在这里。这样「命令行只有一处实现」
//  是结构性事实，不靠人守。
//
//  ## 两个必须守住的细节
//
//  1. **输出顺序稳定**：模板是字典，字典无序。不排序的话，同一个模板两次展开
//     能得到两种 argv，黄金串测试会随机失败 —— 那种测试比没有更糟（会被人
//     `continue-on-error` 掉）。所以在这里按 key 字典序定序，且只此一处。
//  2. **占位符缺失即失败**：`{DATA_HOME}` 没被替换就落进命令行，会变成
//     `-Dpojav.home={DATA_HOME}` 这种「看着像参数、其实指向不存在的目录」的值。
//     那种错误要到 Phase 5 才以「游戏目录是空的」形式暴露。所以这里是 nil + error，
//     不是"留个原样凑合跑"。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// builder 的错误域。
FOUNDATION_EXPORT NSString *const A2BackendRequestBuilderErrorDomain;

/// `error.code` 取值。
typedef NS_ENUM(NSInteger, A2BackendRequestBuilderErrorCode) {
    /// 占位符留在了结果里（模板用了 `{XXX}` 但调用方没给）。
    A2BackendRequestBuilderErrorUnresolvedPlaceholder = 1,
    /// 模板里有空 key（会产出 `-D` 这种没有名字的参数）。
    A2BackendRequestBuilderErrorEmptyKey = 2,
};

@interface A2BackendRequestBuilder : NSObject

/// Pojav 链的声明式增量（key 不含 `-D` 前缀；value 可含占位符）。
///
/// ★这里只放「Pojav 侧确实需要、而版本 JSON 不会给」的项★。多放一项的代价是
/// 多一条要维护的漂移面，所以宁可少放：`{RENDERER_LIB}` 这类要等 Phase 5 的
/// surface 能力声明落地后再决定值，现在放进来只会把一个未验证的判据写死。
///
/// 已知占位符：`{DATA_HOME}` / `{GAME_DIR}` / `{JAVA_HOME}`。
+ (NSDictionary<NSString *, NSString *> *)pojavTemplate;

/// 模板 → 有序 `-D…` 参数表。
///
/// @param template     模板；空模板返回 @[]（合法：意味着该后端不加任何属性）。
/// @param placeholders 占位符 → 值。值必须是**绝对路径**，builder 不做路径解析
///                     （路径只由 `Core/Path` 拼装，见 ADR-002）。
///
/// 顺序规则：按 key 的 `compare:` 字典序（与 locale 无关，保证跨机器一致）。
+ (nullable NSArray<NSString *> *)jvmArgumentsWithTemplate:(NSDictionary<NSString *, NSString *> *)template
                                              placeholders:(NSDictionary<NSString *, NSString *> *)placeholders
                                                     error:(NSError *_Nullable *_Nullable)error;

@end

NS_ASSUME_NONNULL_END

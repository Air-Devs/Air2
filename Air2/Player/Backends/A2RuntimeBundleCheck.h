//
//  A2RuntimeBundleCheck.h
//  Air2
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Player/Backends —— 运行时随包清单自检（★真机第一件事★）。
//
//  ★为什么需要它★
//  构建期 `Stage Runtime Bundle` 阶段已经逐件断言过一遍（缺就红），但那只覆盖到
//  「`.app` 组装完成」这一刻。装到设备上之后还有两道会**静默改变包内容**的关口：
//    · 重签（SideStore / StikDebug / TrollStore）：Frameworks 下的 dylib 若签名
//      不匹配，安装可以成功，但 dlopen 时才失败；
//    · IPA 传输/解压：个别打包工具会丢掉 `.framework` 这类**目录**（不是文件）。
//  这两类问题在真机上的症状与「后端写错了」几乎一样（黑屏/闪退/找不到库），
//  而它们的真正答案只需要「列一下包里有什么」——所以把这份清单做成可在
//  App 内直接打印的一页，比让人 SSH 进沙盒翻目录现实得多。
//
//  ★分级★：`required` 只标「缺了连默认版本都起不来」的那几件。
//  渲染器只把 metallum 标必需，其余（sfpew / gl4es 家族 / MoltenVK）按需 ——
//  「全标必需」的自检会天天红，红了就没人看，等于没有。
//
//  ★只读★：本类不创建/删除/移动任何文件，也不改设置。它唯一的副作用是
//  在 `+logSummary` 里写一行判据日志。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 清单里的一项。
@interface A2BundleItem : NSObject

/// 分类（渲染器 / Java / 运行时 / JIT / LWJGL）。设置页按它分组。
@property (nonatomic, copy, readonly) NSString *category;
/// 显示名（人能读的名字，不是文件名）。
@property (nonatomic, copy, readonly) NSString *label;
/// 相对 `<App>` 的路径（如 `Java/air2-launch.jar`）。
@property (nonatomic, copy, readonly) NSString *relativePath;
/// 缺了是否连默认版本都起不来。
@property (nonatomic, assign, readonly, getter=isRequired) BOOL required;
/// 是否真的在包里（文件存在**且**不是 0 字节）。
@property (nonatomic, assign, readonly, getter=isPresent) BOOL present;
/// 字节数；不存在时为 0。目录类项记 0（不递归统计，避免卡住主线程）。
@property (nonatomic, assign, readonly) long long bytes;

@end

@interface A2RuntimeBundleCheck : NSObject

/// 清单（顺序即显示顺序）。★纯读文件系统，不写日志★。
+ (NSArray<A2BundleItem *> *)checkAll;

/// 全部必需项都在？`checkAll` 为空的异常情况下返回 `NO`（宁可红也不假绿）。
+ (BOOL)allRequiredPresent;

/// 一行判据：`[BUNDLE] ok=1 required=6/6 optional=4/11 missing=…`。
/// ★同时写日志★（`+criterion:`）—— 真机 grep 锚点。
+ (NSString *)logSummary;

/// 多行文本（设置页「包内自检」那一行点开后显示 / 复制）。不写日志。
+ (NSString *)reportText;

@end

NS_ASSUME_NONNULL_END

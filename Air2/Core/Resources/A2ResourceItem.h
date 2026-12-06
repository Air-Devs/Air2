//
//  A2ResourceItem.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  已安装资源的统一只读视图模型。
//
//  设计取舍：**不携带 id payload**。
//  曾考虑 `@property id raw` 让 Provider 塞原生对象，但那会把跨层强转带回来，
//  类型安全全丢。这里 Item 只是「投影」，UI 只握 identifier
//  （mod 用磁盘文件名、世界用相对路径），操作时交回 Provider 由它内部映射。
//
//  值对象不可变：操作成功后由 Store 重扫，禁止原地改字段（沿用 A2LocalMod 约定）。
//

#import <Foundation/Foundation.h>
#import "A2ResourceKind.h"
#import "A2ResourceCapabilities.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ResourceItem : NSObject

@property (nonatomic, assign, readonly) A2ResourceKind kind;

/// 稳定定位符：Provider 内部用它找到真实对象（文件名 / 相对路径）。
@property (nonatomic, copy, readonly) NSString *identifier;

/// 主标题（元数据名；解析失败时为去后缀文件名）。
@property (nonatomic, copy, readonly) NSString *displayName;

/// 副标题（版本 / 作者 / 格式），可为空。
@property (nonatomic, copy, readonly, nullable) NSString *subtitle;

/// 第三行细节（大小 / 时间 / 来源），可为空。
@property (nonatomic, copy, readonly, nullable) NSString *detail;

/// 本地缩略图绝对路径（世界图标、截图），可为空。
@property (nonatomic, copy, readonly, nullable) NSString *iconPath;

/// 是否启用（无 .disabled 后缀 / 在 options.txt 列表内）。
@property (nonatomic, assign, readonly, getter=isEnabled) BOOL enabled;

/// 元数据是否有效（解析失败时仍列出，但 UI 灰显且不提供更新等动作）。
@property (nonatomic, assign, readonly, getter=isValid) BOOL valid;

/// 在线项目 / 版本 ID（指纹识别或整合包清单回填，供更新用）。
@property (nonatomic, copy, readonly, nullable) NSString *externalProjectID;
@property (nonatomic, copy, readonly, nullable) NSString *externalVersionID;

/// 该条目实际可用的能力（通常等于 Provider 的能力，个别条目可更少）。
@property (nonatomic, assign, readonly) A2ResourceCapabilities capabilities;

- (instancetype)initWithKind:(A2ResourceKind)kind
                  identifier:(NSString *)identifier
                 displayName:(NSString *)displayName
                    subtitle:(nullable NSString *)subtitle
                      detail:(nullable NSString *)detail
                    iconPath:(nullable NSString *)iconPath
                     enabled:(BOOL)enabled
                       valid:(BOOL)valid
           externalProjectID:(nullable NSString *)externalProjectID
           externalVersionID:(nullable NSString *)externalVersionID
                capabilities:(A2ResourceCapabilities)capabilities NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END

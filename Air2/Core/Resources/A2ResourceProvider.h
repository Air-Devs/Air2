//
//  A2ResourceProvider.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  一类资源的适配器 —— 把「磁盘上的某类资源」映射成统一 Item，并承接操作。
//
//  窄接口原则：必需方法只有 4 个（kind / capabilities / loadItems / toggle / delete，
//  其中 toggle 不支持时按 Unsupported 返回即可）。其余能力用 @optional，
//  接口越窄，实现越不容易腐化；新增一类资源只需再加一个实现。
//
//  线程约定：loadItems 是同步的（大目录由调用方切后台）；toggle/delete 也是同步，
//  调用方同样负责切线程。Provider 内部不加锁、不做队列。
//

#import <Foundation/Foundation.h>
#import "A2ResourceKind.h"
#import "A2ResourceCapabilities.h"
#import "A2ResourceItem.h"

NS_ASSUME_NONNULL_BEGIN

@protocol A2ResourceProvider <NSObject>

@property (nonatomic, assign, readonly) A2ResourceKind kind;
@property (nonatomic, assign, readonly) A2ResourceCapabilities capabilities;

/// 枚举全部条目。
/// 目录不存在按「空」处理（返回 @[]），不算失败——缺目录是首次启动的正常状态；
/// 真正的读失败才返回 nil 并填 error。
- (nullable NSArray<A2ResourceItem *> *)loadItems:(NSError **)error;

/// 切换启用态。不支持时返回 NO 并填 A2ResourceErrorUnsupported。
- (BOOL)toggleItemWithIdentifier:(NSString *)identifier
                         enabled:(BOOL)enabled
                           error:(NSError **)error;

/// 删除。条目不存在返回 NO + A2ResourceErrorNotFound。
- (BOOL)deleteItemWithIdentifier:(NSString *)identifier error:(NSError **)error;

@optional

- (BOOL)renameItemWithIdentifier:(NSString *)identifier
                          toName:(NSString *)name
                           error:(NSError **)error;

- (BOOL)moveItemWithIdentifier:(NSString *)identifier
                       toIndex:(NSInteger)index
                         error:(NSError **)error;

/// 复制一份（存档备份、资源包复制）。成功后应返回新条目的 identifier。
- (nullable NSString *)duplicateItemWithIdentifier:(NSString *)identifier
                                             error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END

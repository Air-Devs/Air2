//
//  A2ResourceListViewController.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ResourceListViewController.h"
#import "A2ResourceStore.h"
#import "A2ResourceItem.h"
#import "A2ResourceRowView.h"
#import "A2EmptyState.h"
#import "A2OptionSheet.h"
#import "A2Toast.h"
#import "A2Log.h"
#import "A2ThemeManager.h"
#import "A2Metrics.h"
#import "A2ResourceError.h"
#import "A2ResourceProvider.h"

@interface A2ResourceListViewController ()
@property (nonatomic, strong) A2ResourceStore *store;
@property (nonatomic, assign) A2ResourceKind kind;
@property (nonatomic, copy) NSArray<A2ResourceItem *> *items;
@property (nonatomic, strong) NSMutableArray<A2ResourceRowView *> *rowViews;
@property (nonatomic, strong, nullable) UIButton *orderButton;
/// 排序态：尾部换成上移/下移。只影响渲染，不改数据。
@property (nonatomic, assign, getter=isOrdering) BOOL ordering;

- (void)reload;
- (void)render;
- (void)addEmptyState;
- (NSArray<A2ResourceItem *> *)reorderableItems;
- (void)refreshOrderButton;
- (void)toggleOrderingMode;
- (void)refreshTitle;
- (void)applyOrderingState;
- (void)moveItem:(A2ResourceItem *)item bySteps:(NSInteger)steps;
- (void)handleToggleForItem:(A2ResourceItem *)item
                        row:(A2ResourceRowView *)row
              desiredEnabled:(BOOL)desiredEnabled;
- (void)presentActionsForItem:(A2ResourceItem *)item;
- (void)presentPreviewForItem:(A2ResourceItem *)item;
- (void)duplicateItem:(A2ResourceItem *)item;
- (void)confirmDeleteForItem:(A2ResourceItem *)item;
- (void)performDeleteForItem:(A2ResourceItem *)item;
- (NSString *)emptySymbolName;
- (NSString *)emptyTitle;
- (NSString *)emptyMessage;
@end

@implementation A2ResourceListViewController

- (instancetype)initWithStore:(A2ResourceStore *)store
                         kind:(A2ResourceKind)kind {
    self = [super init];
    if (!self) {
        return nil;
    }
    _store = store;
    _kind = kind;
    _items = @[];
    _rowViews = [NSMutableArray array];
    return self;
}

- (instancetype)init {
    // 与头文件 NS_UNAVAILABLE 对应：无 store 的列表页是非法状态。
    return nil;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.pageTitle = [NSString stringWithFormat:@"%@管理", A2ResourceKindDisplayName(self.kind)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reload];
}

#pragma mark - 加载

- (void)reload {
    id<A2ResourceProvider> provider = [self.store providerForKind:self.kind];
    if (provider == nil) {
        self.items = @[];
        [self render];
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSArray<A2ResourceItem *> *items = [provider loadItems:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) {
                return;
            }
            if (items == nil) {
                [A2Log log:@"[RES] %@ 列表读取失败：%@",
                         A2ResourceKindDisplayName(self.kind), A2ResourceErrorString(error)];
                self.items = @[];
            } else {
                self.items = items;
            }
            [self render];
        });
    });
}

#pragma mark - 渲染

- (void)render {
    for (UIView *view in self.contentStack.arrangedSubviews.copy) {
        [self.contentStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    [self.rowViews removeAllObjects];

    if (self.items.count == 0) {
        [self addEmptyState];
        [self refreshOrderButton];
        return;
    }

    __weak typeof(self) weakSelf = self;
    for (A2ResourceItem *item in self.items) {
        A2ResourceRowView *row = [[A2ResourceRowView alloc] initWithItem:item];

        __weak typeof(row) weakRow = row;
        row.onToggle = ^(BOOL desiredEnabled) {
            __strong typeof(weakSelf) self = weakSelf;
            [self handleToggleForItem:item row:weakRow desiredEnabled:desiredEnabled];
        };
        row.onDelete = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self confirmDeleteForItem:item];
        };
        row.onMoveEarlier = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self moveItem:item bySteps:-1];
        };
        row.onMoveLater = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self moveItem:item bySteps:1];
        };
        row.onTap = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self presentPreviewForItem:item];
        };
        row.onMore = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self presentActionsForItem:item];
        };

        [self.contentStack addArrangedSubview:row];
        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:self.contentStack.leadingAnchor],
            [row.trailingAnchor constraintEqualToAnchor:self.contentStack.trailingAnchor],
        ]];
        [self.rowViews addObject:row];
    }

    [self applyOrderingState];
    [self refreshOrderButton];
}

- (void)addEmptyState {
    A2EmptyState *empty = [[A2EmptyState alloc] initWithSymbol:[self emptySymbolName]
                                                         title:[self emptyTitle]
                                                       message:[self emptyMessage]];
    [self.contentStack addArrangedSubview:empty];
    [NSLayoutConstraint activateConstraints:@[
        [empty.leadingAnchor constraintEqualToAnchor:self.contentStack.leadingAnchor],
        [empty.trailingAnchor constraintEqualToAnchor:self.contentStack.trailingAnchor],
    ]];
}

#pragma mark - 排序态

/// 可排序的条目 = 能力位带 Reorder 的（资源包里就是「已启用」的那些），按显示顺序。
- (NSArray<A2ResourceItem *> *)reorderableItems {
    NSMutableArray<A2ResourceItem *> *out = [NSMutableArray array];
    for (A2ResourceItem *item in self.items) {
        if ((item.capabilities & A2ResourceCapabilityReorder) != 0) {
            [out addObject:item];
        }
    }
    return out;
}

/// 没有任何可排序条目时，根本不给「排序」入口 —— 不摆一个点了没用的按钮。
- (void)refreshOrderButton {
    BOOL needed = [self reorderableItems].count > 0;

    if (!needed) {
        self.ordering = NO;
        if (self.orderButton != nil) {
            self.orderButton.hidden = YES;
        }
        [self refreshTitle];
        return;
    }

    if (self.orderButton == nil) {
        __weak typeof(self) weakSelf = self;
        self.orderButton = [self addTrailingButtonWithSymbol:@"arrow.up.arrow.down" action:^{
            __strong typeof(weakSelf) self = weakSelf;
            [self toggleOrderingMode];
        }];
        self.orderButton.accessibilityLabel = @"调整顺序";
    }
    self.orderButton.hidden = NO;
    [self refreshTitle];
}

- (void)toggleOrderingMode {
    self.ordering = !self.isOrdering;
    [self applyOrderingState];
    [self refreshTitle];
}

- (void)refreshTitle {
    self.pageTitle = self.isOrdering
        ? [NSString stringWithFormat:@"%@排序", A2ResourceKindDisplayName(self.kind)]
        : [NSString stringWithFormat:@"%@管理", A2ResourceKindDisplayName(self.kind)];

    UIImage *icon = [UIImage systemImageNamed:self.isOrdering ? @"checkmark" : @"arrow.up.arrow.down"];
    [self.orderButton setImage:icon forState:UIControlStateNormal];
    self.orderButton.accessibilityLabel = self.isOrdering ? @"完成排序" : @"调整顺序";
}

- (void)applyOrderingState {
    NSArray<A2ResourceItem *> *reorderable = [self reorderableItems];
    NSMutableDictionary<NSString *, NSNumber *> *rank = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < reorderable.count; i++) {
        rank[reorderable[i].identifier] = @(i);
    }

    for (A2ResourceRowView *row in self.rowViews) {
        row.ordering = self.isOrdering;
        NSNumber *index = rank[row.item.identifier];
        if (index == nil) {
            continue;
        }
        [row setCanMoveEarlier:index.integerValue > 0
                         later:(NSUInteger)index.integerValue + 1 < reorderable.count];
    }
}

- (void)moveItem:(A2ResourceItem *)item bySteps:(NSInteger)steps {
    NSArray<A2ResourceItem *> *reorderable = [self reorderableItems];
    NSUInteger from = NSNotFound;
    for (NSUInteger i = 0; i < reorderable.count; i++) {
        if (reorderable[i] == item) {
            from = i;
            break;
        }
    }
    if (from == NSNotFound) {
        return;
    }
    NSInteger target = (NSInteger)from + steps;
    if (target < 0 || (NSUInteger)target >= reorderable.count) {
        return;
    }

    id<A2ResourceProvider> provider = [self.store providerForKind:self.kind];
    if (![provider respondsToSelector:@selector(moveItemWithIdentifier:toIndex:error:)]) {
        [A2Toast show:@"该类型暂不支持排序" inView:self.view];
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        BOOL ok = [provider moveItemWithIdentifier:item.identifier
                                           toIndex:target
                                             error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) {
                return;
            }
            if (ok) {
                [self reload];
            } else {
                [A2Toast show:A2ResourceErrorString(error) inView:self.view];
            }
        });
    });
}

#pragma mark - 操作

- (void)handleToggleForItem:(A2ResourceItem *)item
                        row:(A2ResourceRowView *)row
              desiredEnabled:(BOOL)desiredEnabled {
    id<A2ResourceProvider> provider = [self.store providerForKind:self.kind];
    if (provider == nil) {
        [row setEnabled:!desiredEnabled animated:YES];
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        BOOL ok = [provider toggleItemWithIdentifier:item.identifier
                                             enabled:desiredEnabled
                                               error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) {
                return;
            }
            if (ok) {
                [A2Toast show:(desiredEnabled ? @"已启用" : @"已禁用") inView:self.view];
                [self reload];
            } else {
                // 模型不可变：失败就把开关拨回去，再提示原因。
                [row setEnabled:!desiredEnabled animated:YES];
                [A2Toast show:A2ResourceErrorString(error) inView:self.view];
            }
        });
    });
}

- (void)presentPreviewForItem:(A2ResourceItem *)item {
    if (self.previewHandler == nil) {
        return;
    }
    self.previewHandler(self, item);
}

/// 「更多」菜单按能力位现攒：条目没有的能力不会出现在菜单里。
/// 目前只有「复制」（存档备份）；重命名等能力等对应 Provider 实现后再挂上来。
- (void)presentActionsForItem:(A2ResourceItem *)item {
    A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:item.displayName message:nil];
    __weak typeof(self) weakSelf = self;

    if ((item.capabilities & A2ResourceCapabilityDuplicate) != 0) {
        [sheet addOptionWithTitle:@"复制一份" selected:NO destructive:NO handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            [self duplicateItem:item];
        }];
    }
    if ((item.capabilities & A2ResourceCapabilityDelete) != 0) {
        [sheet addOptionWithTitle:@"删除" selected:NO destructive:YES handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            [self confirmDeleteForItem:item];
        }];
    }
    [sheet presentFrom:self];
}

- (void)duplicateItem:(A2ResourceItem *)item {
    id<A2ResourceProvider> provider = [self.store providerForKind:self.kind];
    if (![provider respondsToSelector:@selector(duplicateItemWithIdentifier:error:)]) {
        [A2Toast show:@"该类型暂不支持复制" inView:self.view];
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSString *newIdentifier = [provider duplicateItemWithIdentifier:item.identifier error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) {
                return;
            }
            if (newIdentifier.length > 0) {
                [A2Log log:@"[RES] 复制 %@ → %@",
                         A2ResourceKindDisplayName(self.kind), newIdentifier];
                [A2Toast show:@"已复制一份" inView:self.view];
                [self reload];
            } else {
                [A2Toast show:A2ResourceErrorString(error) inView:self.view];
            }
        });
    });
}

- (void)confirmDeleteForItem:(A2ResourceItem *)item {
    NSString *kindName = A2ResourceKindDisplayName(self.kind);
    A2OptionSheet *sheet =
        [A2OptionSheet sheetWithTitle:[NSString stringWithFormat:@"删除%@", kindName]
                              message:[NSString stringWithFormat:@"将删除 %@，不可撤销。",
                                       item.displayName]];
    __weak typeof(self) weakSelf = self;
    [sheet addOptionWithTitle:@"删除" selected:NO destructive:YES handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        [self performDeleteForItem:item];
    }];
    [sheet presentFrom:self];
}

- (void)performDeleteForItem:(A2ResourceItem *)item {
    id<A2ResourceProvider> provider = [self.store providerForKind:self.kind];
    if (provider == nil) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        BOOL ok = [provider deleteItemWithIdentifier:item.identifier error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) {
                return;
            }
            if (ok) {
                [A2Log log:@"[RES] 删除 %@（%@）",
                         A2ResourceKindDisplayName(self.kind), item.identifier];
                [A2Toast show:@"已删除" inView:self.view];
                [self reload];
            } else {
                [A2Toast show:A2ResourceErrorString(error) inView:self.view];
            }
        });
    });
}

#pragma mark - 空态文案（按类型集中映射，不散落到行/页面）

- (NSString *)emptySymbolName {
    switch (self.kind) {
        case A2ResourceKindMod:          return @"puzzlepiece.extension.fill";
        case A2ResourceKindResourcePack: return @"rectangle.stack.fill";
        case A2ResourceKindShaderPack:   return @"sun.max.fill";
        case A2ResourceKindWorld:        return @"map.fill";
        case A2ResourceKindScreenshot:   return @"photo.fill";
        case A2ResourceKindCount:        return @"square.grid.2x2";
    }
    return @"square.grid.2x2";
}

- (NSString *)emptyTitle {
    return [NSString stringWithFormat:@"还没有%@", A2ResourceKindDisplayName(self.kind)];
}

- (NSString *)emptyMessage {
    switch (self.kind) {
        case A2ResourceKindMod:
            return @"把 jar 放进 mods 目录，或去下载页安装";
        case A2ResourceKindResourcePack:
            return @"从下载页安装，或把 zip 放进 resourcepacks";
        case A2ResourceKindShaderPack:
            return @"把光影包放进 shaderpacks";
        case A2ResourceKindWorld:
            return @"把存档放进 saves，或在游戏内新建";
        case A2ResourceKindScreenshot:
            return @"游戏内截图会出现在这里";
        case A2ResourceKindCount:
            return nil;
    }
    return nil;
}

@end

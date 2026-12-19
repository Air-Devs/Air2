//
//  A2InputSettings.h
//  Air2
//
//  输入映射设置分区（设置 → 外观 → 高级设置）。
//  ---------------------------------------------------------------------------
//  · 手柄直通开关（mod 自带手柄支持时开启，绕过我们的映射）
//  · 映射列表（点加号添加：按一下源键 → 选目标键 → 完成）
//  · 引擎接管自动随映射数量/直通开关切换
//
#import <UIKit/UIKit.h>
#import "A2SettingsSection.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2InputSettings : NSObject

/// 输入映射分区（放在"高级设置"位置，作为独立分区）
+ (A2SettingsSection *)buildWithHost:(UIViewController *)host;

/// 同步引擎接管状态（有映射或手柄直通 ⇒ 启用）。映射编辑器保存/删除后调用。
+ (void)syncEngine;

@end

NS_ASSUME_NONNULL_END

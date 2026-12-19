//
//  A2InputSettings.m
//  Air2
//
//  输入映射设置分区（设置 → 外观 → 高级设置）。
//  ---------------------------------------------------------------------------
//  ★引擎接管策略★：有映射 或 开启手柄直通 ⇒ 引擎启用；否则关闭（走老路径）。
//    这保证"没配过映射的用户行为逐字不变"（真机已验证 metallum 路径的新 sink 无效）。
//
#import "A2InputSettings.h"
#import "A2SettingsRow.h"
#import "A2SettingsSection.h"
#import "A2OptionSheet.h"
#import "A2InputMapping.h"
#import "A2InputDefs.h"
#import "A2InputEngine.h"
#import "A2InputMappingEditor.h"
#import "A2Toast.h"
#import "A2Log.h"

@implementation A2InputSettings

/// 引擎接管 = 有映射 或 手柄直通
+ (void)syncEngine {
    A2InputMappingTable *t = [A2InputMappingTable shared];
    BOOL on = (t.mappings.count > 0 || t.gamepadPassthrough);
    a2_input_engine_set_enabled(on ? 1 : 0);
}

+ (A2SettingsSection *)buildWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"按键映射"];

    // ① 手柄直通
    A2SettingsRow *passthrough = [[A2SettingsRow alloc] init];
    passthrough.symbolName = @"gamecontroller.fill";
    passthrough.title = @"手柄直通";
    passthrough.subtitle = @"开启后手柄按键直接下发，供自带手柄支持的 mod 处理";
    passthrough.accessory = A2SettingsRowAccessorySwitch;
    passthrough.on = [A2InputMappingTable shared].gamepadPassthrough;
    passthrough.onToggle = ^(BOOL on) {
        [A2InputMappingTable shared].gamepadPassthrough = on;
        [self syncEngine];
        [A2Toast show:(on ? @"手柄直通已开启" : @"手柄直通已关闭") inView:host.view];
    };
    [section addRow:passthrough];

    // ② 已有映射（每行一个，点击删除；用 A2OptionSheet 确认）
    A2InputMappingTable *table = [A2InputMappingTable shared];
    for (A2InputMapping *m in table.mappings) {
        A2SettingsRow *row = [[A2SettingsRow alloc] init];
        row.symbolName = @"arrow.right";
        row.title = [NSString stringWithFormat:@"%@ %@",
                     A2InputSourceName(m.source),
                     A2InputTargetDisplayName(A2InputTargetKey, m.sourceCode)];
        row.subtitle = [NSString stringWithFormat:@"→ %@ %@",
                        A2InputTargetKindName(m.targetKind),
                        A2InputTargetDisplayName(m.targetKind, m.targetCode)];
        row.accessory = A2SettingsRowAccessoryDisclosure;
        row.destructive = YES;
        A2InputMapping *captured = m;
        row.onTap = ^{
            [A2InputMappingEditor confirmRemoveMapping:captured host:host];
        };
        [section addRow:row];
    }

    // ③ 加号：添加映射
    A2SettingsRow *add = [[A2SettingsRow alloc] init];
    add.symbolName = @"plus";
    add.title = @"添加按键映射";
    add.subtitle = @"先按一下来源按键，再选目标按键，完成后生效";
    add.accessory = A2SettingsRowAccessoryDisclosure;
    add.onTap = ^{
        A2InputMappingEditor *editor = [[A2InputMappingEditor alloc] init];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:editor];
        nav.modalPresentationStyle = UIModalPresentationFullScreen;
        [host presentViewController:nav animated:YES completion:nil];
    };
    [section addRow:add];

    NSInteger count = table.mappings.count;
    section.footerText = count == 0
        ? @"尚未配置映射。触屏/键盘走系统默认，手柄需添加映射后才能控制游戏。鼠标移动四向=光标上/下/左/右。"
        : [NSString stringWithFormat:@"当前 %ld 条映射。手柄摇杆与方向键都可映射到鼠标四向。", (long) count];

    [self syncEngine];
    return section;
}

@end

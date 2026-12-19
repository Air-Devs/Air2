//
//  A2InputMappingEditor.h
//  Air2
//
//  按键映射编辑器 —— 三步流程：
//    ① 选来源（键盘 / 手柄）→ 按一下按键（捕获）
//    ② 选目标种类（键盘键 / 鼠标键 / 鼠标四向）
//    ③ 在列表里选一个目标键 → 完成
//
//  触屏来源暂不提供捕获（控件在设置里编辑布局，键位由布局模型给），
//  但映射表本身支持触屏源——手柄→键盘/鼠标是主要场景。
//
#import <UIKit/UIKit.h>
#import "A2InputMapping.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2InputMappingEditor : UIViewController

/// 删除确认（设置行点击时调用）
+ (void)confirmRemoveMapping:(A2InputMapping *)mapping host:(UIViewController *)host;

@end

NS_ASSUME_NONNULL_END

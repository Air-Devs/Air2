//
//  A2SettingsRow.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program. If not, see <https://www.gnu.org/licenses/gpl-3.0.txt>.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//

#import "A2SettingsRow.h"
#import "A2ThemeManager.h"
#import "A2Typography.h"
#import "A2Switch.h"

@interface A2SettingsRow ()
@property (nonatomic, strong) UIView *fillView;
@property (nonatomic, strong) UIView *iconBox;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UIImageView *chevron;
@property (nonatomic, strong) A2Switch *toggle;
@property (nonatomic, strong) UIImageView *checkmark;
@property (nonatomic, strong) UIImageView *dropdownIcon;
@property (nonatomic, strong) UIImageView *downloadIcon;
@property (nonatomic, strong) UIImageView *warningIcon;
@property (nonatomic, strong) UIView *separator;
@property (nonatomic, strong) UIStackView *textStack;
@property (nonatomic, strong) UIStackView *trailingStack;
@property (nonatomic, strong) UISelectionFeedbackGenerator *feedback;
@end

@implementation A2SettingsRow

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    [self setup];
    return self;
}

- (void)setup {
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.clipsToBounds = YES;
    _feedback = [UISelectionFeedbackGenerator new];
    _accessory = A2SettingsRowAccessoryNone;
    _cardPosition = A2CardPositionSingle;

    // 背景填充（圆角由 cardPosition 决定）
    _fillView = [[UIView alloc] initWithFrame:CGRectZero];
    _fillView.translatesAutoresizingMaskIntoConstraints = NO;
    _fillView.userInteractionEnabled = NO;
    _fillView.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_fillView];

    // ---- 图标 ----
    _iconBox = [[UIView alloc] initWithFrame:CGRectZero];
    _iconBox.translatesAutoresizingMaskIntoConstraints = NO;
    _iconBox.layer.cornerRadius = A2RadiusS;
    _iconBox.layer.cornerCurve = kCACornerCurveContinuous;
    _iconBox.hidden = YES;
    [self addSubview:_iconBox];

    _iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _iconView.translatesAutoresizingMaskIntoConstraints = NO;
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    [_iconBox addSubview:_iconView];

    // ---- 文字 ----
    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _titleLabel.numberOfLines = 1;

    _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _subtitleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    _subtitleLabel.numberOfLines = 2;
    _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _subtitleLabel.hidden = YES;
    // 副标题常常是整句说明（诊断页尤其长）。必须允许被压缩，
    // 否则它会按「单行完整宽度」索取空间，把整行撑到屏幕外。
    [_subtitleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                    forAxis:UILayoutConstraintAxisHorizontal];
    [_titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                 forAxis:UILayoutConstraintAxisHorizontal];

    _textStack = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _subtitleLabel]];
    _textStack.translatesAutoresizingMaskIntoConstraints = NO;
    _textStack.axis = UILayoutConstraintAxisVertical;
    _textStack.spacing = 1;
    // ★Fill 而不是 Leading★：垂直栈的 Leading 对齐只定「贴哪边」，不约束子视图宽度，
    // 长副标题会按自身完整宽度超出文字区、画到屏幕外（用户批注：简介过长超出屏幕、
    // 页面能横向拖动）。Fill 让每个子标签宽度恒等于文字区宽度，越界在结构上不可能。
    _textStack.alignment = UIStackViewAlignmentFill;
    [self addSubview:_textStack];

    // ---- 右侧 ----
    _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _valueLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    _valueLabel.textAlignment = NSTextAlignmentRight;
    _valueLabel.hidden = YES;
    [_valueLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh
                                                 forAxis:UILayoutConstraintAxisHorizontal];

    UIImageSymbolConfiguration *chevCfg =
        [UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightSemibold];
    _chevron = [[UIImageView alloc] initWithImage:
                [UIImage systemImageNamed:@"chevron.right" withConfiguration:chevCfg]];
    _chevron.translatesAutoresizingMaskIntoConstraints = NO;
    // ★2026-11-06 真机反馈（箭头被拉得很长）★ UIImageView 默认 scaleToFill，
    //   而 trailingStack 在文字区等式约束下会被拉宽 ⇒ 箭头图被横向拉伸。
    //   图标一律按原始尺寸居中，不参与拉伸。
    _chevron.contentMode = UIViewContentModeCenter;
    _chevron.hidden = YES;

    // MD3 风格开关（自绘），不用系统 UISwitch —— 外观差异明显
    _toggle = [[A2Switch alloc] initWithFrame:CGRectZero];
    _toggle.hidden = YES;
    __weak typeof(self) weakSelf = self;
    _toggle.onChange = ^(BOOL isOn) {
        __strong typeof(weakSelf) self = weakSelf;
        self.on = isOn;
        if (self.onToggle) self.onToggle(isOn);
    };

    // 下拉箭头（对应 ZL2 的 ▾）
    _dropdownIcon = [self makeIcon:@"chevron.down"];
    _dropdownIcon.hidden = YES;

    // 下载图标（对应 ZL2 的 ⬇，表示可下载）
    _downloadIcon = [self makeIcon:@"arrow.down.to.line"];
    _downloadIcon.hidden = YES;

    // 警告三角（红色，提示该设置可能有问题）
    _warningIcon = [self makeIcon:@"exclamationmark.triangle.fill"];
    _warningIcon.hidden = YES;

    // ★2026-11-07 UI bug★ 原来没有尺寸约束 ⇒ 被 trailingStack 拉伸，
    //   勾选符号被扯成一条横线（用户截图里的蓝色曲线就是这个）。
    //   用 makeIcon 统一给 18×18 + scaleAspectFit。
    _checkmark = [self makeIcon:@"checkmark"];
    _checkmark.hidden = YES;
    [_checkmark setContentHuggingPriority:UILayoutPriorityRequired
                                  forAxis:UILayoutConstraintAxisHorizontal];

    // 顺序即视觉顺序：警告 → 下载 → 当前值 → 选中勾 → 右箭头 → 下拉 → 开关
    _trailingStack = [[UIStackView alloc] initWithArrangedSubviews:
                      @[_warningIcon, _downloadIcon, _valueLabel,
                        _checkmark, _chevron, _dropdownIcon, _toggle]];
    _trailingStack.translatesAutoresizingMaskIntoConstraints = NO;
    _trailingStack.axis = UILayoutConstraintAxisHorizontal;
    _trailingStack.spacing = A2SpaceS;
    _trailingStack.alignment = UIStackViewAlignmentCenter;
    // 右侧控件组按内容宽度收紧，不被文字区的等式约束拉宽
    // ★必须 required★：右侧组只占内容宽，并且始终贴在行尾
    [_trailingStack setContentHuggingPriority:UILayoutPriorityRequired
                                      forAxis:UILayoutConstraintAxisHorizontal];
    [_trailingStack setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                     forAxis:UILayoutConstraintAxisHorizontal];
    // ★2026-11-07 UI bug★ 右侧组里的可拉伸视图（尤其是数值标签）hugging 太低，
    //   会被平分剩余空间 ⇒ 数值浮到行中间、箭头落在自己槽位中央。
    //   统一把右侧组内的所有成员设为「required 抗拉伸/抗压缩」，让它们紧贴行尾排布。
    for (UIView *v in _trailingStack.arrangedSubviews) {
        [v setContentHuggingPriority:UILayoutPriorityRequired
                             forAxis:UILayoutConstraintAxisHorizontal];
        [v setContentCompressionResistancePriority:UILayoutPriorityRequired
                                           forAxis:UILayoutConstraintAxisHorizontal];
    }

    [self addSubview:_trailingStack];

    // ---- 分隔线：与文字左对齐 ----
    _separator = [[UIView alloc] initWithFrame:CGRectZero];
    _separator.translatesAutoresizingMaskIntoConstraints = NO;
    _separator.hidden = YES;
    [self addSubview:_separator];

    // 文字区右边界：必须用等式（不是 >=），否则宽度退化成标题固有宽度
    NSLayoutConstraint *textStackTrailing =
        [_textStack.trailingAnchor constraintEqualToAnchor:_trailingStack.leadingAnchor constant:-A2SpaceM];
    // ★2026-11-06 真机反馈（箭头长度对了但不在最右）★
    //   等式原来与 trailingStack 的抗拉伸同为 999 ⇒ 求解器可能选「文字撑满、右侧组内缩」。
    //   降到 750：右侧组的「贴右 + 不拉伸」优先，文字区在空间不足时才让步。
    textStackTrailing.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        textStackTrailing,
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:A2MinTouchTarget],

        [_fillView.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_fillView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_fillView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_fillView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],

        [_iconBox.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:A2SpaceL],
        [_iconBox.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_iconBox.widthAnchor constraintEqualToConstant:28],
        [_iconBox.heightAnchor constraintEqualToConstant:28],

        [_iconView.centerXAnchor constraintEqualToAnchor:_iconBox.centerXAnchor],
        [_iconView.centerYAnchor constraintEqualToAnchor:_iconBox.centerYAnchor],
        [_iconView.widthAnchor constraintEqualToConstant:16],
        [_iconView.heightAnchor constraintEqualToConstant:16],

        [_textStack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:A2SpaceL],
        [_textStack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_textStack.topAnchor constraintGreaterThanOrEqualToAnchor:self.topAnchor constant:A2SpaceM],
        // 文字区右边界不需要单独约束：下面已经有
        // 「_trailingStack.leading >= _textStack.trailing + 12」限定它。
        // 真正会让整页横向滚动的不是缺这条，而是标签的压缩阻力（见上面的
        // setContentCompressionResistancePriority ⇒ 250）：默认 750 与
        // 基类滚动容器里 750 的「内容撑满可视宽」同优先级，
        // 长副标题于是把内容堆栈撑宽、contentLayoutGuide 变宽 ⇒ 整页可横向拖动。

        [_trailingStack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-A2SpaceL],
        [_trailingStack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_trailingStack.leadingAnchor constraintGreaterThanOrEqualToAnchor:_textStack.trailingAnchor
                                                                  constant:A2SpaceM],
        // ★2026-11-01 真机反馈（阿帅）★「详情/副标题的宽度被限制成选项名长度」。
        //   原因：文字区只钉了 leading，没有与右侧控件建立**等号**关系 ⇒ 宽度退化成
        //   标题的固有宽度，副标题（Fill 对齐）于是按标题宽度换行/截断。
        //   这里补一条高优先级的等式：文字区一直撑到右侧控件，副标题拿到整行宽度。


        [_separator.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_separator.heightAnchor constraintEqualToConstant:1],
    ]];

    // ---- 压缩优先级：决定窄屏时谁先让步 ----
    //
    // 不设的话，文字区与右侧控件都抗拒压缩，整行会把父容器撑宽，
    // 进而在滚动容器里产生【本不该有的水平滚动】（用户需左滑才能看到右侧）。
    //
    // 优先级从低到高：文字区 < 右侧控件
    //   文字先被压缩（titleLabel 已有 truncate，挤一点不影响可读性）
    //   右侧控件（开关/箭头）保持完整，它们被压就完全不可用了
    [_titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                 forAxis:UILayoutConstraintAxisHorizontal];
    [_subtitleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                    forAxis:UILayoutConstraintAxisHorizontal];
    [_titleLabel setContentHuggingPriority:UILayoutPriorityDefaultLow
                                   forAxis:UILayoutConstraintAxisHorizontal];
    [_subtitleLabel setContentHuggingPriority:UILayoutPriorityDefaultLow
                                      forAxis:UILayoutConstraintAxisHorizontal];

    [self applyTheme];

    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleThemeChanged:)
                                              name:A2ThemeDidChangeNotification
                                            object:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

#pragma mark - 属性

- (UIImageView *)makeIcon:(NSString *)name {
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
    UIImageView *v = [[UIImageView alloc] initWithImage:
                      [UIImage systemImageNamed:name withConfiguration:cfg]];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    v.contentMode = UIViewContentModeScaleAspectFit;
    [v.widthAnchor constraintEqualToConstant:18].active = YES;
    [v.heightAnchor constraintEqualToConstant:18].active = YES;
    return v;
}

- (void)setSymbolName:(NSString *)symbolName {
    _symbolName = [symbolName copy];
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightMedium];
    _iconView.image = [UIImage systemImageNamed:symbolName withConfiguration:cfg];
    _iconBox.hidden = (symbolName.length == 0);
    [self updateTextLeading];
    [self applyTheme];
}

- (void)setSymbolColor:(UIColor *)symbolColor {
    _symbolColor = symbolColor;
    [self applyTheme];
}

- (void)setTitle:(NSString *)title {
    _title = [title copy];
    _titleLabel.text = title;
    [self updateAccessibility];
}

- (void)setSubtitle:(NSString *)subtitle {
    _subtitle = [subtitle copy];
    _subtitleLabel.text = subtitle;
    _subtitleLabel.hidden = (subtitle.length == 0);
    [self updateAccessibility];
}

- (void)setValueText:(NSString *)valueText {
    _valueText = [valueText copy];
    _valueLabel.text = valueText;
    _valueLabel.hidden = (valueText.length == 0);
    [self updateAccessibility];
}

- (void)setAccessory:(A2SettingsRowAccessory)accessory {
    _accessory = accessory;
    _chevron.hidden = (accessory != A2SettingsRowAccessoryDisclosure);
    _toggle.hidden = (accessory != A2SettingsRowAccessorySwitch);
    _checkmark.hidden = (accessory != A2SettingsRowAccessoryCheckmark);
    _dropdownIcon.hidden = (accessory != A2SettingsRowAccessoryDropdown &&
                            accessory != A2SettingsRowAccessoryDownloadable);
    _downloadIcon.hidden = (accessory != A2SettingsRowAccessoryDownloadable);
    _warningIcon.hidden = (accessory != A2SettingsRowAccessoryWarning);
    [self updateAccessibility];
}

- (void)setCustomAccessoryView:(UIView *)customAccessoryView {
    if (_customAccessoryView) {
        [_trailingStack removeArrangedSubview:_customAccessoryView];
        [_customAccessoryView removeFromSuperview];
    }
    _customAccessoryView = customAccessoryView;
    if (customAccessoryView) {
        [_trailingStack addArrangedSubview:customAccessoryView];
        self.accessory = A2SettingsRowAccessoryCustom;
    }
}

- (void)setOn:(BOOL)on {
    _on = on;
    [_toggle setOn:on animated:YES];
    [self updateAccessibility];
}

- (void)setDestructive:(BOOL)destructive {
    _destructive = destructive;
    [self applyTheme];
}

- (void)setCardPosition:(A2CardPosition)cardPosition {
    _cardPosition = cardPosition;
    [self applyTheme];
}

- (void)setShowsSeparator:(BOOL)showsSeparator {
    _showsSeparator = showsSeparator;
    _separator.hidden = !showsSeparator;
}

- (void)setUseHighContainer:(BOOL)useHighContainer {
    _useHighContainer = useHighContainer;
    [self applyTheme];
}

/// [JIT-IMPL] 启用/禁用（继承 UIControl.enabled）：置 NO 时整行变暗且不响应交互。
/// 供 JIT 面板按策略启用/禁用「导入配对文件」「开启 JIT」等行。
- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    [self applyTheme];
}

/// 有图标时文字后移
- (void)updateTextLeading {
    CGFloat leading = _iconBox.hidden ? A2SpaceL : (A2SpaceL + 28 + A2SpaceM);
    for (NSLayoutConstraint *c in self.constraints) {
        if (c.firstItem == _textStack && c.firstAttribute == NSLayoutAttributeLeading) {
            c.constant = leading;
        }
    }
    // 分隔线也与文字左对齐
    [self updateSeparatorInsets:leading];
}

- (void)updateSeparatorInsets:(CGFloat)leading {
    // 移除旧的分隔线水平约束
    NSMutableArray *toRemove = [NSMutableArray array];
    for (NSLayoutConstraint *c in self.constraints) {
        if (c.firstItem == _separator || c.secondItem == _separator) {
            if (c.firstAttribute != NSLayoutAttributeBottom &&
                c.firstAttribute != NSLayoutAttributeHeight) {
                [toRemove addObject:c];
            }
        }
    }
    [NSLayoutConstraint deactivateConstraints:toRemove];

    [NSLayoutConstraint activateConstraints:@[
        [_separator.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:leading],
        [_separator.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
    ]];
}

#pragma mark - 无障碍

/// 整行作为一个无障碍元素：标题 + 副标题合成 label，当前值 / 开关状态放 value，
/// 按 accessory 给语义（开关 / 按钮 / 已选中）。
- (void)updateAccessibility {
    self.isAccessibilityElement = YES;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (_title.length > 0) [parts addObject:_title];
    if (_subtitle.length > 0) [parts addObject:_subtitle];
    self.accessibilityLabel = [parts componentsJoinedByString:@"，"];

    UIAccessibilityTraits traits = UIAccessibilityTraitButton;
    switch (_accessory) {
        case A2SettingsRowAccessorySwitch:
            traits = UIAccessibilityTraitButton;
            self.accessibilityValue = _on ? @"已开启" : @"已关闭";
            break;
        case A2SettingsRowAccessoryCheckmark:
            traits = UIAccessibilityTraitButton | UIAccessibilityTraitSelected;
            self.accessibilityValue = nil;
            break;
        case A2SettingsRowAccessoryWarning:
            traits = UIAccessibilityTraitButton;
            self.accessibilityValue = @"有警告";
            break;
        default:
            self.accessibilityValue = _valueText.length > 0 ? _valueText : nil;
            break;
    }
    if (!self.isEnabled) traits |= UIAccessibilityTraitNotEnabled;
    self.accessibilityTraits = traits;
}

#pragma mark - 交互

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    if (!self.isEnabled) return;   // [JIT-IMPL] 禁用行整行不响应
    if (_accessory == A2SettingsRowAccessorySwitch) return;
    [UIView animateWithDuration:A2AnimDurationFast animations:^{
        self.fillView.backgroundColor = [self.fillView.backgroundColor
            colorWithAlphaComponent:0.75];
    }];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    [self applyTheme];
    if (!self.isEnabled) return;   // [JIT-IMPL] 禁用行不触发 onTap / onToggle

    if (_accessory == A2SettingsRowAccessorySwitch) {
        // 点整行也能切开关
        CGPoint p = [touches.anyObject locationInView:self];
        if (CGRectContainsPoint(self.bounds, p)) {
            [_feedback selectionChanged];
            [_toggle setOn:!_toggle.isOn animated:YES];
            self.on = _toggle.isOn;
            if (self.onToggle) self.onToggle(self.on);
        }
        return;
    }

    CGPoint p = [touches.anyObject locationInView:self];
    if (CGRectContainsPoint(self.bounds, p)) {
        [_feedback selectionChanged];
        [self sendActionsForControlEvents:UIControlEventTouchUpInside];
        if (self.onTap) self.onTap();
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    [self applyTheme];
}

#pragma mark - 主题

- (void)handleThemeChanged:(NSNotification *)note {
    [self applyTheme];
}

- (void)applyTheme {
    A2ColorScheme *t = A2ThemeManager.shared.scheme;

    // [JIT-IMPL] 禁用态视觉：整行变暗（UIControl.enabled 的视觉落地）。
    self.alpha = self.isEnabled ? 1.0 : 0.4;

    // ★无障碍★ 设置行是 UIControl，isAccessibilityElement 默认 NO —— 整个设置页
    //   对 VoiceOver 是空的。整行作为单一元素暴露：标题 + 副标题 + 当前值 + 控件语义。
    [self updateAccessibility];

    // 背景：按层级取值，圆角按位置
    UIColor *fill = _useHighContainer ? t.cSurfaceContainerHigh : t.cSurfaceContainerLow;
    _fillView.backgroundColor = fill;
    _fillView.layer.cornerRadius = (_cardPosition == A2CardPositionMiddle)
        ? A2RadiusXS : A2RadiusXL;
    _fillView.layer.maskedCorners = A2CornerMaskForPosition(_cardPosition);

    _iconBox.backgroundColor = self.symbolColor ?: t.cPrimaryContainer;
    _iconView.tintColor = self.symbolColor ? UIColor.whiteColor : t.cOnPrimaryContainer;

    _titleLabel.textColor = self.isDestructive ? t.cError : t.cOnSurface;
    _subtitleLabel.textColor = t.cOnSurfaceVariant;
    _valueLabel.textColor = t.cOnSurfaceVariant;
    _chevron.tintColor = t.cOutline;
    _checkmark.tintColor = t.cPrimary;
    _warningIcon.tintColor = t.cError;
    _dropdownIcon.tintColor = t.cOnSurfaceVariant;
    _downloadIcon.tintColor = t.cPrimary;
    _separator.backgroundColor = [t.cOutlineVariant colorWithAlphaComponent:0.6];
}

@end

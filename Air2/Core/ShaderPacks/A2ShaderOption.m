//
//  A2ShaderOption.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ShaderOption.h"
#import <float.h>
#import <math.h>

NSString *const A2ShaderpackPathPrefKey = @"A2ShaderpackPath";
NSString *const A2ShaderpackEnabledPrefKey = @"A2ShaderpackEnabled";

@implementation A2ShaderOption

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _name = @"";
    _displayName = @"";
    _value = @"";
    _defaultValue = @"";
    _stepValue = 1.0;
    _locations = @[];
    return self;
}

- (NSString *)displayValue {
    if (self.kind == A2ShaderOptionKindBoolean) {
        return self.booleanValue ? @"开" : @"关";
    }
    NSString *label = self.choiceLabels[self.value];
    return label.length > 0 ? label : self.value;
}

- (double)numericValue {
    return self.value.doubleValue;
}

- (void)setNumericValue:(double)value {
    if (!isfinite(value)) return;

    if (self.discrete && self.choices.count > 0) {
        NSUInteger best = 0;
        double bestDistance = DBL_MAX;
        for (NSUInteger i = 0; i < self.choices.count; i++) {
            double candidate = self.choices[i].doubleValue;
            double distance = fabs(candidate - value);
            if (distance < bestDistance) {
                bestDistance = distance;
                best = i;
            }
        }
        self.value = self.choices[best];
        return;
    }

    double lo = MIN(self.minValue, self.maxValue);
    double hi = MAX(self.minValue, self.maxValue);
    double step = self.stepValue > 0.0 ? self.stepValue : 1.0;
    double snapped = round((value - lo) / step) * step + lo;
    snapped = MAX(lo, MIN(hi, snapped));

    if (self.integer) {
        self.value = [NSString stringWithFormat:@"%ld", (long)llround(snapped)];
        return;
    }

    // 按 step 推断小数位；至少 1 位，最对 4 位（shader 参数常见上限）。
    int decimals = 1;
    if (step >= 1.0) decimals = 0;
    else if (step >= 0.1) decimals = 1;
    else if (step >= 0.01) decimals = 2;
    else if (step >= 0.001) decimals = 3;
    else decimals = 4;

    NSString *text = [NSString stringWithFormat:@"%.*f", decimals, snapped];
    // 去掉无意义的尾零，但保留至少一个小数点后的 0（`1` 不写成 `1.0` 也能被
    // shader 接受；这里只为让标签短一些）。
    if ([text containsString:@"."]) {
        while ([text hasSuffix:@"0"]) text = [text substringToIndex:text.length - 1];
        if ([text hasSuffix:@"."]) text = [text substringToIndex:text.length - 1];
    }
    self.value = text.length > 0 ? text : @"0";
}

- (BOOL)isModified {
    if (self.kind == A2ShaderOptionKindBoolean) {
        return self.booleanValue != self.defaultBooleanValue;
    }
    if (self.kind == A2ShaderOptionKindIntegerSlider ||
        self.kind == A2ShaderOptionKindFloatSlider) {
        double a = self.value.doubleValue;
        double b = self.defaultValue.doubleValue;
        return fabs(a - b) > 1e-9;
    }
    return ![self.value isEqualToString:self.defaultValue];
}

- (void)resetToDefault {
    self.booleanValue = self.defaultBooleanValue;
    self.value = self.defaultValue;
}

@end

@implementation A2ShaderOptionLocation
@end

@implementation A2ShaderOptionScreen
@end

@implementation A2ShaderProfile
@end

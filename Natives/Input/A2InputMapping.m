// ============================================================================
//  Natives/Input/A2InputMapping.m
//  Air2 —— 统一输入映射后端 [INPUT-UNIFY] · 绑定表实现
// ----------------------------------------------------------------------------
//  存储用 NSUserDefaults（跟 A2Settings 同款，不引入新依赖）。
//  索引用字典 O(1) 查表：键 = "source:code" 或 "source:id:<identifier>"。
//  ★覆盖语义★：同源同键第二条 = 改绑（编辑器里"先按一下源键 → 选目标键 → 完成"）。
// ============================================================================
#import "A2InputMapping.h"

static NSString *const kA2InputMappingsKey = @"A2InputMappings";
static NSString *const kA2InputGamepadPassthroughKey = @"A2InputGamepadPassthrough";

static NSString *A2MapKey(A2InputSource source, int code, NSString * _Nullable identifier) {
    if (identifier.length > 0) {
        return [NSString stringWithFormat:@"%ld:id:%@", (long) source, identifier];
    }
    return [NSString stringWithFormat:@"%ld:%d", (long) source, code];
}

#pragma mark - A2InputMapping

@interface A2InputMapping ()
@property (nonatomic, assign, readwrite) A2InputSource source;
@property (nonatomic, assign, readwrite) int sourceCode;
@property (nonatomic, copy, readwrite, nullable) NSString *sourceIdentifier;
@property (nonatomic, assign, readwrite) A2InputTargetKind targetKind;
@property (nonatomic, assign, readwrite) int targetCode;
@end

@implementation A2InputMapping

+ (instancetype)mappingFromSource:(A2InputSource)source
                      sourceCode:(int)code
                      identifier:(nullable NSString *)identifier
                      targetKind:(A2InputTargetKind)targetKind
                      targetCode:(int)targetCode {
    A2InputMapping *m = [[self alloc] init];
    m.source = source;
    m.sourceCode = code;
    m.sourceIdentifier = identifier;
    m.targetKind = targetKind;
    m.targetCode = targetCode;
    return m;
}

- (BOOL)matchesSource:(A2InputSource)source code:(int)code identifier:(nullable NSString *)identifier {
    if (source != self.source) return NO;
    if (self.sourceIdentifier != nil) {
        return identifier != nil && [identifier isEqualToString:self.sourceIdentifier];
    }
    return identifier == nil && code == self.sourceCode;
}

- (NSDictionary<NSString *, id> *)dictionaryRepresentation {
    NSMutableDictionary<NSString *, id> *d = [NSMutableDictionary dictionary];
    d[@"source"] = @(self.source);
    d[@"code"] = @(self.sourceCode);
    if (self.sourceIdentifier) d[@"id"] = self.sourceIdentifier;
    d[@"targetKind"] = @(self.targetKind);
    d[@"targetCode"] = @(self.targetCode);
    return d;
}

+ (nullable instancetype)mappingFromDictionary:(NSDictionary<NSString *, id> *)dict {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    NSNumber *s = dict[@"source"], *c = dict[@"code"], *tk = dict[@"targetKind"], *tc = dict[@"targetCode"];
    if (![s isKindOfClass:NSNumber.class] || ![c isKindOfClass:NSNumber.class] ||
        ![tk isKindOfClass:NSNumber.class] || ![tc isKindOfClass:NSNumber.class]) return nil;
    return [self mappingFromSource:(A2InputSource) s.integerValue
                        sourceCode:c.intValue
                        identifier:dict[@"id"]
                        targetKind:(A2InputTargetKind) tk.integerValue
                        targetCode:tc.intValue];
}

@end

#pragma mark - A2InputMappingTable

@interface A2InputMappingTable ()
@property (nonatomic, strong) NSMutableArray<A2InputMapping *> *items;
@property (nonatomic, strong) NSMutableDictionary<NSString *, A2InputMapping *> *index;
@end

@implementation A2InputMappingTable

+ (instancetype)shared {
    static A2InputMappingTable *t = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        t = [[self alloc] init];
    });
    return t;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _items = [NSMutableArray array];
        _index = [NSMutableDictionary dictionary];
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        _gamepadPassthrough = [d boolForKey:kA2InputGamepadPassthroughKey];
        NSArray *saved = [d arrayForKey:kA2InputMappingsKey];
        for (NSDictionary *dict in saved) {
            A2InputMapping *m = [A2InputMapping mappingFromDictionary:dict];
            if (m) [self setMapping:m];
        }
    }
    return self;
}

- (NSArray<A2InputMapping *> *)mappings {
    return [_items copy];
}

- (nullable A2InputMapping *)mappingForSource:(A2InputSource)source code:(int)code identifier:(nullable NSString *)identifier {
    return _index[A2MapKey(source, code, identifier)];
}

- (void)setMapping:(A2InputMapping *)mapping {
    if (!mapping) return;
    NSString *key = A2MapKey(mapping.source, mapping.sourceCode, mapping.sourceIdentifier);
    A2InputMapping *old = _index[key];
    if (old) {
        NSUInteger i = [_items indexOfObjectIdenticalTo:old];
        if (i != NSNotFound) _items[i] = mapping;
    } else {
        [_items addObject:mapping];
    }
    _index[key] = mapping;
    [self save];
}

- (void)removeMappingForSource:(A2InputSource)source code:(int)code identifier:(nullable NSString *)identifier {
    NSString *key = A2MapKey(source, code, identifier);
    A2InputMapping *old = _index[key];
    if (!old) return;
    [_index removeObjectForKey:key];
    [_items removeObjectIdenticalTo:old];
    [self save];
}

- (void)removeAllMappings {
    [_items removeAllObjects];
    [_index removeAllObjects];
    [self save];
}

- (void)setGamepadPassthrough:(BOOL)gamepadPassthrough {
    _gamepadPassthrough = gamepadPassthrough;
    [NSUserDefaults.standardUserDefaults setBool:gamepadPassthrough forKey:kA2InputGamepadPassthroughKey];
}

- (void)save {
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:_items.count];
    for (A2InputMapping *m in _items) [arr addObject:[m dictionaryRepresentation]];
    [NSUserDefaults.standardUserDefaults setObject:arr forKey:kA2InputMappingsKey];
}

@end

#import <Preferences/PSListController.h>

// 面板多级结构（C1 重排）：
// 根页 = 基础开关（联网/压缩/轮数）+ 三个分类子页入口；
// 子页控制器只差 plistName，逻辑全由 plist 数据驱动。

@interface DafeiyuPetAIPrefsRootListController : PSListController
@end

@implementation DafeiyuPetAIPrefsRootListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}
@end

@interface DafeiyuPetAIEngineListController : PSListController
@end

@implementation DafeiyuPetAIEngineListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Engine" target:self];
    }
    return _specifiers;
}
@end

@interface DafeiyuPetAIAppearanceListController : PSListController
@end

@implementation DafeiyuPetAIAppearanceListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Appearance" target:self];
    }
    return _specifiers;
}
@end

@interface DafeiyuPetAIAdvancedListController : PSListController
@end

@implementation DafeiyuPetAIAdvancedListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Advanced" target:self];
    }
    return _specifiers;
}
@end

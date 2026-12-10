#import <Preferences/PSListController.h>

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

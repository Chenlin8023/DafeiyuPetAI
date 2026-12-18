#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

// ============================================================
// C2：入口合体——把「AI 增强」分组注入官方「大肥鱼Pet」面板尾部
// ============================================================
// 官方 DFYRootListController（DFYPrefs.bundle 内，PSListController 子类）
// 的 specifiers 返回值尾部追加我们的 Root.plist 分组（基础 + 分类设置）。
// 行为数据驱动：PSSwitch/PSEdit 按 key/defaults 直接读写偏好域，
// PSLinkCell 的 detail 类名运行时解析（本 bundle 已随 PL 加载进 Settings 进程）。
// specifiers 的 target 统一传官方 controller 实例（push 走官方导航栈）。
//
// 本版我们自己的 entry（大肥鱼 AI 增强）仍保留作保底；实机确认注入成功后下版移除。

// 隐式加载器：仅为了在「我们的 bundle」上下文里解析 Root.plist（plist 的查找
// 以执行 loadSpecifiersFromPlistName 的实例所属 bundle 为准）。
@interface DFYAIInjectedLoader : PSListController
@end

@implementation DFYAIInjectedLoader
- (NSArray *)specifiers { return nil; }
@end

static IMP g_orig_specifiers = NULL;
static DFYAIInjectedLoader *g_loader = nil;

// ---- Settings 进程诊断日志（C2 修复：此前 Settings 侧零可见性，失败无从排查）----
// 与 .diag-sb 同目录，用户可同样方式拉取：/var/mobile/Library/Preferences/.dafeiyupetai.prefs.diag
static void PrefDiag(NSString *line) {
    @try {
        NSString *path = @"/var/mobile/Library/Preferences/.dafeiyupetai.prefs.diag";
        NSString *stamp = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                        dateStyle:NSDateFormatterShortStyle
                                                        timeStyle:NSDateFormatterMediumStyle];
        NSString *out = [NSString stringWithFormat:@"[%@] %@\n", stamp, line];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        } else {
            [fh seekToEndOfFile];
            [fh writeData:[out dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) {}
}

static NSArray *DFYAI_HookedSpecifiers(id self, SEL _cmd) {
    NSArray *base = nil;
    if (g_orig_specifiers) {
        base = ((NSArray *(*)(id, SEL))g_orig_specifiers)(self, _cmd);
    } else {
        // 类上新增的方法（官方未 override specifiers 时走此分支）→ 调 super
        struct objc_super su = { self, class_getSuperclass(object_getClass(self)) };
        base = ((NSArray *(*)(struct objc_super *, SEL))objc_msgSendSuper)(&su, _cmd);
    }
    if (!base) { PrefDiag(@"官方 specifiers 为空，注入跳过"); return nil; }

    // 防重：标记行已存在则直接返回（specifiers getter 可能被多次调用）
    static NSString *const mark = @"DFYAIInjectedRoot";
    for (PSSpecifier *s in base) {
        if ([[s identifier] isEqualToString:mark]) return base;
    }

    @try {
        if (!g_loader) g_loader = [[DFYAIInjectedLoader alloc] init];
        // target 传官方 controller：push/写值全部由官方实例执行
        NSArray *ours = [g_loader loadSpecifiersFromPlistName:@"Root" target:self];
        PrefDiag([NSString stringWithFormat:@"注入：官方面板 %lu 行 + 我们 %lu 行（loader=%@）",
                  (unsigned long)base.count, (unsigned long)ours.count,
                  [ours[0] identifier] ?: @"?"]);
        if ([ours count] > 0) {
            [ours[0] setIdentifier:mark];
            NSMutableArray *all = [base mutableCopy];
            [all addObjectsFromArray:ours];
            return all;
        }
    } @catch (NSException *e) {
        PrefDiag([NSString stringWithFormat:@"注入异常：%@（官方 %lu 行不受影响）",
                  e, (unsigned long)base.count]);
    }
    return base;
}

static BOOL DFYAI_InstallInject(void) {
    Class cls = objc_getClass("DFYRootListController");
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, @selector(specifiers));
    if (m) {
        g_orig_specifiers = method_setImplementation(m, (IMP)DFYAI_HookedSpecifiers);
        PrefDiag(@"install: hook DFYRootListController.specifiers（override 版）");
    } else {
        // 官方未 override → 给官方类新增方法（super 路径）
        class_addMethod(cls, @selector(specifiers), (IMP)DFYAI_HookedSpecifiers, "@@:");
        PrefDiag(@"install: class_addMethod specifiers（官方未 override，super 路径）");
    }
    return YES;
}

static void DFYAI_TryInstall(int attempt) {
    if (DFYAI_InstallInject()) return;
    // C2 修复：官方 DFYPrefs.bundle 只在用户点开「大肥鱼Pet」时才加载，
    // 此前 8 秒窗口远不够——扩为 10 分钟（每 5 秒一查），期间打开官方面板即被捕获。
    if (attempt >= 120) { PrefDiag(@"install: 10 分钟内官方类未出现，放弃（保底入口可用）"); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ DFYAI_TryInstall(attempt + 1); });
}

__attribute__((constructor))
static void DFYAI_Init(void) {
    PrefDiag(@"loaded: DafeiyuPetAIPrefs（C2 注入器 v2，10 分钟窗口）");
    dispatch_async(dispatch_get_main_queue(), ^{ DFYAI_TryInstall(0); });
}

// ============================================================
// 我们自己的面板（本版仍保留 entry 保底；Root.plist 同时用于注入）
// ============================================================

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

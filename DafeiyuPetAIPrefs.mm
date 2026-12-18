#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

// ============================================================
// C2 v4：入口合体——把「大肥鱼 AI 增强」分组注入官方「大肥鱼Pet」面板尾部
// ============================================================
// 逆向定案（analysis/minis-dafeiyupet-172/work/decompiled_prefs.c）：
// 官方 DFYRootListController 不是 PSListController，而是自定义 UIViewController
// 直接当 UITableView 的数据源：
//   viewDidLoad / viewWillAppear: → [self rebuild]
//   rebuild：setSections_(new NSMutableArray) → 逐个 addSection:footer:items:
//            （DFYMenuSection：title / footer / items；DFYMenuItem：title / subtitle /
//              kind / key / handler / options / minValue / maxValue …）
//            → [prefsTable reloadData] → updateHero
//   didSelectRow：kind==@"action" 的 item 直接调用 handler block（无参）
// 所以 v2/v3 挂 PSListController（specifiers / loadSpecifiersFromPlistName:target:）
// 对它完全无效——实机 diag 只有 loaded/install 两行，从无「注入」行 = 钩子从未命中。
// v4 锚点：-[DFYRootListController rebuild]（官方 bundle 惰性加载 → 0.5s 轮询等类出现）。
// 原实现跑完后往 sections 追加我们的 DFYMenuSection：4 个 action 行，分别 push 我们
// 自己的 4 个 PSListController 子页（Root / Engine / Appearance / Advanced）。
// ============================================================

// ---- Settings 进程诊断日志 ----
// 双写：.dafeiyupetai.prefs.diag（专有）+ .dafeiyupetai.diag（用户习惯拉的文件）。
static void PrefDiag(NSString *line) {
    @try {
        NSString *stamp = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                        dateStyle:NSDateFormatterShortStyle
                                                        timeStyle:NSDateFormatterMediumStyle];
        NSString *out = [NSString stringWithFormat:@"[%@] %@\n", stamp, line];
        for (NSString *path in @[@"/var/mobile/Library/Preferences/.dafeiyupetai.prefs.diag",
                                 @"/var/mobile/Library/Preferences/.dafeiyupetai.diag"]) {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (!fh) {
                [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            } else {
                [fh seekToEndOfFile];
                [fh writeData:[out dataUsingEncoding:NSUTF8StringEncoding]];
                [fh closeFile];
            }
        }
    } @catch (NSException *e) {}
}

// 官方类（DFYMenuItem / DFYMenuSection / DFYRootListController）在官方 prefs bundle 里，
// 编译期不可见 → 全部走运行期消息。
static id DFYAI_SendId(id obj, const char *selName) {
    if (!obj) return nil;
    SEL s = sel_registerName(selName);
    if (![obj respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, s);
}

static void DFYAI_SendVoid1(id obj, const char *selName, id arg) {
    if (!obj) return;
    SEL s = sel_registerName(selName);
    if (![obj respondsToSelector:s]) return;
    ((void (*)(id, SEL, id))objc_msgSend)(obj, s, arg);
}

// 增强分组：4 个 action 行，点开即进入我们自己的 4 个列表页。
static NSArray *DFYAI_BuildItems(id rootVC) {
    Class itemCls = objc_getClass("DFYMenuItem");
    if (!itemCls) return nil;
    NSArray *defs = @[
        @[@"联网与记忆", @"联网搜索 · 自动记忆压缩 · 上下文轮数", @"DafeiyuPetAIPrefsRootListController"],
        @[@"引擎与协议", @"协议 · 实现引擎 · 最大输出 tokens", @"DafeiyuPetAIEngineListController"],
        @[@"外观与皮肤", @"桌宠皮肤 · Claude 全量动作", @"DafeiyuPetAIAppearanceListController"],
        @[@"高级选项", @"菜单高级行 · 扩展位", @"DafeiyuPetAIAdvancedListController"],
    ];
    NSMutableArray *items = [NSMutableArray array];
    for (NSArray *d in defs) {
        NSString *title = d[0], *sub = d[1], *pageClsName = d[2];
        id it = [[itemCls alloc] init];
        DFYAI_SendVoid1(it, "setTitle:", title);
        DFYAI_SendVoid1(it, "setSubtitle:", sub);
        DFYAI_SendVoid1(it, "setKind:", @"action");
        __weak id weakRoot = rootVC;
        void (^handler)(void) = ^{
            id root = weakRoot;
            if (!root) return;
            Class pc = NSClassFromString(pageClsName);
            if (!pc) return;
            UIViewController *page = [[pc alloc] init];
            // PSListController 的 plist 查找按 bundle 属性走：显式钉到我们自己的 bundle
            @try { [page setValue:[NSBundle bundleForClass:pc] forKey:@"bundle"]; } @catch (NSException *e) {}
            SEL pushSel = sel_registerName("pushPage:");
            if ([root respondsToSelector:pushSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(root, pushSel, page);
            }
        };
        DFYAI_SendVoid1(it, "setHandler:", [handler copy]); // 官方 setter 非原子 copy，双保险
        [items addObject:it];
    }
    return items;
}

static int g_lastLoggedSections = -1;

static void DFYAI_AppendEnhancedSection(id vc) {
    @try {
        Class secCls = objc_getClass("DFYMenuSection");
        Class itemCls = objc_getClass("DFYMenuItem");
        if (!secCls || !itemCls) {
            PrefDiag(@"v4 注入跳过：DFYMenuSection/DFYMenuItem 类不存在");
            return;
        }
        NSArray *sections = DFYAI_SendId(vc, "sections");
        // 防重：sections 里已有我们的标记 section 就跳过
        for (id sec in sections) {
            id t = DFYAI_SendId(sec, "title");
            if ([t isKindOfClass:[NSString class]] && [(NSString *)t isEqualToString:@"大肥鱼 AI 增强"]) return;
        }
        NSArray *items = DFYAI_BuildItems(vc);
        if (items.count == 0) {
            PrefDiag(@"v4 注入跳过：增强项构建失败（DFYMenuItem alloc 失败？）");
            return;
        }
        id section = [[secCls alloc] init];
        DFYAI_SendVoid1(section, "setTitle:", @"大肥鱼 AI 增强");
        DFYAI_SendVoid1(section, "setFooter:", @"联网搜索 / 记忆压缩 / 协议引擎 / 皮肤 / 高级选项，由 DafeiyuPetAI 插件提供。");
        DFYAI_SendVoid1(section, "setItems:", [items mutableCopy]);

        NSMutableArray *all = sections ? [sections mutableCopy] : [NSMutableArray array];
        [all addObject:section];
        DFYAI_SendVoid1(vc, "setSections:", all);

        id table = DFYAI_SendId(vc, "prefsTable");
        if (table) {
            SEL rs = sel_registerName("reloadData");
            ((void (*)(id, SEL))objc_msgSend)(table, rs);
        }
        if (g_lastLoggedSections != (int)all.count) {
            g_lastLoggedSections = (int)all.count;
            PrefDiag([NSString stringWithFormat:@"注入：官方面板 %lu 节 + 增强 1 节（4 行）（v4 rebuild 钩子）",
                      (unsigned long)(all.count - 1)]);
        }
    } @catch (NSException *e) {
        PrefDiag([NSString stringWithFormat:@"v4 注入异常：%@（官方面板不受影响）", e]);
    }
}

static IMP g_orig_rebuild = NULL;

static void DFYAI_HookedRebuild(id self, SEL _cmd) {
    if (g_orig_rebuild) ((void (*)(id, SEL))g_orig_rebuild)(self, _cmd);
    DFYAI_AppendEnhancedSection(self);
}

static BOOL DFYAI_TryInstall(void) {
    if (g_orig_rebuild) return YES;
    Class cls = objc_getClass("DFYRootListController");
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, sel_registerName("rebuild"));
    if (!m) {
        PrefDiag(@"install 失败：DFYRootListController 无 rebuild 方法");
        return YES; // 不再重试
    }
    g_orig_rebuild = method_setImplementation(m, (IMP)DFYAI_HookedRebuild);
    PrefDiag(@"install: hook DFYRootListController.rebuild 已挂（v4 主锚点）");
    return YES;
}

static void DFYAI_Poll(int attempt) {
    // 官方 DFYPrefs bundle 惰性加载：类出现前每 0.5 秒探一次（最多 10 分钟）
    if (DFYAI_TryInstall()) return;
    if (attempt >= 1200) {
        PrefDiag(@"v4：10 分钟内 DFYRootListController 未出现，放弃挂钩");
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ DFYAI_Poll(attempt + 1); });
}

__attribute__((constructor))
static void DFYAI_Init(void) {
    PrefDiag(@"loaded: DafeiyuPetAIPrefs（C2 注入器 v4：rebuild 钩子 + DFYMenuSection 注入）");
    dispatch_async(dispatch_get_main_queue(), ^{ DFYAI_Poll(0); });
}

// ============================================================
// 我们自己的面板（独立 entry 保底 + v4 注入的 4 个 action 行都进这套页面）
// ============================================================

@interface DFYAIBaseListController : PSListController
- (NSString *)dfyai_plistName;
@end

@implementation DFYAIBaseListController
- (NSString *)dfyai_plistName { return @"Root"; }

- (NSArray *)specifiers {
    if (!_specifiers) {
        // plist 查找按 bundle 走：优先显式传 bundle 的 3 参版本（PSListController.h:13），
        // 不存在则退回 2 参 + KVC 钉 bundle —— 不依赖 PL / 官方页面替我们设置
        NSBundle *b = [NSBundle bundleForClass:[self class]];
        NSString *name = [self dfyai_plistName];
        if ([self respondsToSelector:@selector(loadSpecifiersFromPlistName:target:bundle:)]) {
            _specifiers = [self loadSpecifiersFromPlistName:name target:self bundle:b];
        } else {
            @try { [self setValue:b forKey:@"bundle"]; } @catch (NSException *e) {}
            _specifiers = [self loadSpecifiersFromPlistName:name target:self];
        }
    }
    return _specifiers;
}
@end

@interface DafeiyuPetAIPrefsRootListController : DFYAIBaseListController
@end
@implementation DafeiyuPetAIPrefsRootListController
- (NSString *)dfyai_plistName { return @"Root"; }
@end

@interface DafeiyuPetAIEngineListController : DFYAIBaseListController
@end
@implementation DafeiyuPetAIEngineListController
- (NSString *)dfyai_plistName { return @"Engine"; }
@end

@interface DafeiyuPetAIAppearanceListController : DFYAIBaseListController
@end
@implementation DafeiyuPetAIAppearanceListController
- (NSString *)dfyai_plistName { return @"Appearance"; }
@end

@interface DafeiyuPetAIAdvancedListController : DFYAIBaseListController
@end
@implementation DafeiyuPetAIAdvancedListController
- (NSString *)dfyai_plistName { return @"Advanced"; }
@end
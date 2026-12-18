#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

// ============================================================
// C2 v5：官方面板注入 + 布局重构 + 独立入口下线
// ============================================================
// 逆向定案（analysis/minis-dafeiyupet-172/work/decompiled_prefs.c）：
//  · 官方 DFYRootListController 不是 PSListController，是自定义 UIViewController
//    直接当 UITableView 数据源：rebuild 构建 [DFYMenuSection{title,footer,items}]
//    → reloadData；item.key = 偏好键；kind==action 的行点击直接调 handler block；
//    switch/slider 的 tag = row + section*1000，itemForTag_ 全动态按 sections 反查
//    → 官方节数组任意重排/拆合都安全。
// v5 改动（用户定案：下拉太长 / 删重复入口 / 入口归属重划）：
//  1) NSBundle load 锚点：官方 DFYPrefs.bundle 惰性加载完成的瞬间同步挂 rebuild
//     钩子——消除 v4「首次打开不注入」竞争；0.5s 轮询仅留兜底。
//  2) 官方面板布局重构：启用节并入行为节首；低频项（物理/语音识别/事件音乐/
//     缩放透明度/录音限制/发送延迟）收进「调校」节（关于节之前）；同名 action
//     行去重（官方 rebuild 里「AI 设置」action 出现两次）；搬空的节丢弃。
//  3) 「大肥鱼 AI 增强」节上移到行为节之后；4 行分别进我们的列表页。
//  4) PL 独立入口已删（DafeiyuPetAIPrefs.plist）——本 bundle 改由主 dylib 在
//     Settings 进程加载（DafeiyuPetAI.m dsm_init 的 Settings 分支）。
// ============================================================

static NSString *const DFYAI_MarkTitle = @"大肥鱼 AI 增强";

// ---- Settings 进程诊断日志（与主 dylib 的加载日志共用一个文件）----
static void PrefDiag(NSString *line) {
    @try {
        NSString *stamp = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                        dateStyle:NSDateFormatterShortStyle
                                                        timeStyle:NSDateFormatterMediumStyle];
        NSString *out = [NSString stringWithFormat:@"[%@] %@\n", stamp, line];
        NSString *path = @"/var/mobile/Library/Preferences/.dafeiyupetai.prefs.diag";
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

// 官方类编译期不可见 → 全部运行期消息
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

// 增强节：4 个 action 行，点开即进我们自己的 4 个列表页
static id DFYAI_MakeOurSection(id rootVC) {
    Class secCls = objc_getClass("DFYMenuSection");
    Class itemCls = objc_getClass("DFYMenuItem");
    if (!secCls || !itemCls) return nil;
    NSArray *defs = @[
        @[@"联网与记忆", @"联网搜索 · 自动记忆压缩 · 上下文轮数", @"DafeiyuPetAIPrefsRootListController"],
        @[@"引擎与协议", @"协议 · 实现引擎 · 最大输出 tokens", @"DafeiyuPetAIEngineListController"],
        @[@"外观与动作", @"Claude 全量动作（皮肤在桌宠长按菜单切）", @"DafeiyuPetAIAppearanceListController"],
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
            SEL pushSel = sel_registerName("pushPage:");
            if ([root respondsToSelector:pushSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(root, pushSel, page);
            }
        };
        DFYAI_SendVoid1(it, "setHandler:", [handler copy]); // 官方 setter 非原子，双保险
        [items addObject:it];
    }
    id section = [[secCls alloc] init];
    DFYAI_SendVoid1(section, "setTitle:", DFYAI_MarkTitle);
    DFYAI_SendVoid1(section, "setFooter:",
        @"协议 / 引擎 / 联网 / 记忆压缩 / 动作导入等增强设置；换肤入口在桌宠长按菜单。");
    DFYAI_SendVoid1(section, "setItems:", [items mutableCopy]);
    return section;
}

// ---- 官方面板布局重构 ----

// 低频项偏好键（全部来自 rebuild 反编译的 key 字面量）→ 收进「调校」节。
// chat 样式微调在 chatStyle 子页 options 里（非顶级节），天然不在此列。
static NSSet *DFYAI_TuningKeys(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithObjects:
            @"WhisperEnabled", @"WhisperInterval",
            @"PhysicsEnabled", @"PhysicsThrowPower", @"PhysicsGravity",
            @"PhysicsRestitution", @"PhysicsGroundFriction",
            @"EventsMusic",
            @"Scale", @"Alpha",
            @"VoiceRecordLimit", @"VoiceSendDelay", nil];
    });
    return s;
}

static int g_lastLoggedSections = -1;

static BOOL DFYAI_Restructure(id vc) {
    Class secCls = objc_getClass("DFYMenuSection");
    if (!secCls) return NO;
    NSArray *sections = DFYAI_SendId(vc, "sections");
    if (![sections isKindOfClass:[NSArray class]] || sections.count == 0) return NO;

    // 防重：已有我们的节（rebuild 每次重置 sections，正常不会命中）
    for (id sec in sections) {
        id t = DFYAI_SendId(sec, "title");
        if ([t isKindOfClass:[NSString class]] && [(NSString *)t isEqualToString:DFYAI_MarkTitle]) return YES;
    }

    NSSet *tuningKeys = DFYAI_TuningKeys();
    NSMutableArray *kept = [NSMutableArray array];     // 保留下来的官方节（原序）
    NSMutableArray *tuningItems = [NSMutableArray array];
    NSMutableArray *enableItems = [NSMutableArray array];
    id behaviorSec = nil;
    NSMutableSet *seenActionTitles = [NSMutableSet set];
    NSInteger droppedActions = 0;

    for (id sec in sections) {
        NSArray *items = DFYAI_SendId(sec, "items");
        if (![items isKindOfClass:[NSArray class]]) { [kept addObject:sec]; continue; }
        NSMutableArray *stay = [NSMutableArray array];
        for (id item in items) {
            id key = DFYAI_SendId(item, "key");
            // ① 低频 key → 调校节
            if ([key isKindOfClass:[NSString class]] && [tuningKeys containsObject:key]) {
                [tuningItems addObject:item];
                continue;
            }
            // ② 同名 action 去重（保留第一个）
            id kind = DFYAI_SendId(item, "kind");
            if ([kind isKindOfClass:[NSString class]] && [(NSString *)kind isEqualToString:@"action"]) {
                id title = DFYAI_SendId(item, "title");
                if ([title isKindOfClass:[NSString class]]) {
                    if ([seenActionTitles containsObject:title]) { droppedActions++; continue; }
                    [seenActionTitles addObject:title];
                }
            }
            [stay addObject:item];
        }
        // 启用节判定：含 key=Enabled 且不含 TouchEnabled → 项并入行为节首
        BOOL hasEnabled = NO, hasTouch = NO;
        for (id it in stay) {
            id k = DFYAI_SendId(it, "key");
            if (![k isKindOfClass:[NSString class]]) continue;
            if ([k isEqualToString:@"Enabled"]) hasEnabled = YES;
            if ([k isEqualToString:@"TouchEnabled"]) hasTouch = YES;
        }
        if (hasEnabled && !hasTouch) {
            [enableItems addObjectsFromArray:stay];
            continue;    // 节本身不再保留
        }
        if (stay.count == 0) continue;    // 整节搬空 → 丢弃
        if (hasTouch) behaviorSec = sec;
        if (stay.count != items.count) DFYAI_SendVoid1(sec, "setItems:", stay);
        [kept addObject:sec];
    }
    if (enableItems.count > 0 && behaviorSec) {
        NSMutableArray *merged = [NSMutableArray arrayWithArray:enableItems];
        [merged addObjectsFromArray:(DFYAI_SendId(behaviorSec, "items") ?: @[])];
        DFYAI_SendVoid1(behaviorSec, "setItems:", merged);
    }

    // 组装：官方节原序；我们的节插在行为节之后；调校节在末节（关于）之前
    NSMutableArray *all = [NSMutableArray array];
    BOOL inserted = NO;
    for (NSInteger i = 0; i < kept.count; i++) {
        id sec = kept[i];
        [all addObject:sec];
        if (sec == behaviorSec) {
            id ours = DFYAI_MakeOurSection(vc);
            if (ours) { [all addObject:ours]; inserted = YES; }
        }
    }
    if (!inserted) {
        id ours = DFYAI_MakeOurSection(vc);
        if (ours) [all addObject:ours];
    }
    if (tuningItems.count > 0) {
        id tuneSec = [[secCls alloc] init];
        DFYAI_SendVoid1(tuneSec, "setTitle:", @"调校（低频，一般不动）");
        DFYAI_SendVoid1(tuneSec, "setFooter:",
            @"物理引擎、语音识别、事件音乐、缩放透明度与录音参数收拢于此；常用开关都在上面的分组里。");
        DFYAI_SendVoid1(tuneSec, "setItems:", tuningItems);
        if (all.count > 0) [all insertObject:tuneSec atIndex:all.count - 1];
        else [all addObject:tuneSec];
    }

    DFYAI_SendVoid1(vc, "setSections:", all);
    id table = DFYAI_SendId(vc, "prefsTable");
    if (table) ((void (*)(id, SEL))objc_msgSend)(table, sel_registerName("reloadData"));

    if (g_lastLoggedSections != (int)all.count) {
        g_lastLoggedSections = (int)all.count;
        PrefDiag([NSString stringWithFormat:
            @"重构：官方 %lu 节 → %lu 节（调校 %lu 项，去重 action %ld）+ AI 增强 1 节（v5）",
            (unsigned long)sections.count, (unsigned long)all.count,
            (unsigned long)tuningItems.count, (long)droppedActions]);
    }
    return YES;
}

// ---- rebuild 钩子 ----

static IMP g_orig_rebuild = NULL;

static void DFYAI_HookedRebuild(id self, SEL _cmd) {
    if (g_orig_rebuild) ((void (*)(id, SEL))g_orig_rebuild)(self, _cmd);
    @try {
        if (!DFYAI_Restructure(self)) {
            PrefDiag(@"v5 重构跳过：sections 缺失或类异常（官方面板不受影响）");
        }
    } @catch (NSException *e) {
        PrefDiag([NSString stringWithFormat:@"v5 重构异常：%@（官方面板不受影响）", e]);
    }
}

static BOOL DFYAI_InstallRebuildHook(void) {
    if (g_orig_rebuild) return YES;
    Class cls = objc_getClass("DFYRootListController");
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, sel_registerName("rebuild"));
    if (!m) {
        PrefDiag(@"install 失败：DFYRootListController 无 rebuild 方法");
        return YES;    // 不再重试
    }
    g_orig_rebuild = method_setImplementation(m, (IMP)DFYAI_HookedRebuild);
    PrefDiag(@"install: hook DFYRootListController.rebuild 已挂（v5 主锚点）");
    return YES;
}

// ---- 主锚点 0：官方 DFYPrefs.bundle 加载完成的瞬间同步挂钩 ----
// （bundle load 返回时类已注册，之后的 viewDidLoad 必经钩子 → 首次打开即生效）

static void DFYAI_AfterBundleLoaded(id bundle) {
    if (g_orig_rebuild) return;
    NSString *path = DFYAI_SendId(bundle, "bundlePath");
    if (![path isKindOfClass:[NSString class]]) return;
    // 官方 = DafeiyuPetPrefs.bundle；我们的是 DafeiyuPetAIPrefs.bundle（不含此子串）
    if ([path rangeOfString:@"DafeiyuPetPrefs.bundle"].location == NSNotFound) return;
    if (DFYAI_InstallRebuildHook()) {
        PrefDiag(@"install: 官方 Prefs bundle 加载即挂（v5 NSBundle 锚点）");
    }
}

static IMP g_orig_bundleLoad = NULL;
static IMP g_orig_bundleLoadErr = NULL;

static BOOL DFYAI_HookedBundleLoad(id self, SEL _cmd) {
    BOOL r = ((BOOL (*)(id, SEL))g_orig_bundleLoad)(self, _cmd);
    @try { DFYAI_AfterBundleLoaded(self); } @catch (NSException *e) {}
    return r;
}

static BOOL DFYAI_HookedBundleLoadErr(id self, SEL _cmd, NSError **error) {
    BOOL r = ((BOOL (*)(id, SEL, NSError **))g_orig_bundleLoadErr)(self, _cmd, error);
    @try { DFYAI_AfterBundleLoaded(self); } @catch (NSException *e) {}
    return r;
}

static void DFYAI_InstallBundleHooks(void) {
    Class b = objc_getClass("NSBundle");
    if (!b) { PrefDiag(@"install 失败：NSBundle 类不存在"); return; }
    Method m1 = class_getInstanceMethod(b, @selector(load));
    if (m1 && !g_orig_bundleLoad) {
        g_orig_bundleLoad = method_getImplementation(m1);
        method_setImplementation(m1, (IMP)DFYAI_HookedBundleLoad);
        PrefDiag(@"install: NSBundle.load 已挂（v5 锚点 0）");
    }
    Method m2 = class_getInstanceMethod(b, @selector(loadAndReturnError:));
    if (m2 && !g_orig_bundleLoadErr) {
        g_orig_bundleLoadErr = method_getImplementation(m2);
        method_setImplementation(m2, (IMP)DFYAI_HookedBundleLoadErr);
        PrefDiag(@"install: NSBundle.loadAndReturnError: 已挂（v5 锚点 0）");
    }
}

// ---- 兜底轮询（NSBundle 锚点没咬到时）----

static void DFYAI_Poll(int attempt) {
    if (DFYAI_InstallRebuildHook()) return;
    if (attempt >= 1200) {
        PrefDiag(@"v5：10 分钟内 DFYRootListController 未出现，放弃挂钩");
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ DFYAI_Poll(attempt + 1); });
}

__attribute__((constructor))
static void DFYAI_Init(void) {
    PrefDiag(@"loaded: DafeiyuPetAIPrefs（C2 注入器 v5：bundle 加载锚点 + 官方面板布局重构）");
    dispatch_async(dispatch_get_main_queue(), ^{
        DFYAI_InstallBundleHooks();
        DFYAI_Poll(0);
    });
}

// ============================================================
// 我们自己的面板（v5 起只经官方面板注入的 4 个 action 行进入）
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
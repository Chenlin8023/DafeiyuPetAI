#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

// ============================================================
// C3 v6：增强设置并入官方面板（取消独立「AI 增强」分组与子页）
// ============================================================
// 逆向定案（analysis/minis-dafeiyupet-172/work/decompiled_prefs.c）：
//  · 官方面板是自定义 UITableView 数据源：DFYMenuSection{title,footer,items} +
//    DFYMenuItem{title,subtitle,kind,key,pageTitle,options,handler…}；kind ∈
//    switch / choice / text / action / about / chatStyle；switch/choice/text 的值
//    经 DFYPreferences 读写官方域 com.minis.dafeiyupet（choice 存索引、switch 存
//    bool、text 存字符串），tag = row + section*1000 由 itemForTag_ 全动态反查。
//  · DFYAISettingsPage（供应商页）自成 rebuild：单节 8 项（供应商/地址/模型/
//    提示词/温度/密钥/允许 HTTP/拉取模型）。
// v6 布局原则（用户定案：一个设置只出现一次；设置面板=一次性配置，桌宠菜单=即时操作）：
//  · 供应商页并入：联网搜索 / 协议格式 / 回复字数上限
//  · 聊天节并入：上下文轮数 / 自动记忆压缩
//  · 调校节并入：AI 实现引擎（排障用，低频）
//  · 关于节并入：「大肥鱼 AI 增强」信息行（版本 / 当前配置 / 日志路径）
//  · 根面板不再有独立「AI 增强」节，也不再有任何子页 / plist
//  · 键值写官方域；主 dylib 读官方域优先、自己域兜底（DafeiyuPetAI.m DPYPref）
//  · 我们自己的文字行（回复字数上限 / 上下文轮数 / 压缩参数）编辑页只留页眉「保存」
// v6.1（2026-12-19，用户实机反馈三项入口缺失）：
//  · v6 曾把 上下文轮数/自动压缩 以 items 级插入聊天节——模型层成立（重构日志「聊天 2」）
//    但实机未渲染（根面板数据源活读 sections，机制未定谳）→ 改为独立成节「记忆与上下文」，
//    节级改动在两处面板都实测渲染过（供应商页追加节 / v5 调校节）
//  · 新增 压缩触发条数（默认 6，0=只手动）/ 压缩规则补充（追加进压缩请求）
//  · 新增「桌宠皮肤」节（action + 弹窗切换，写自己域 skin 键，注销后生效）
// v6.2（2026-12-20，用户 build.68 实机反馈）：
//  · 键集合补上 compressThreshold / compressRules（1.1 漏了 → 这两行又出现双「保存」）
//  · 数字键（回复字数上限 / 上下文轮数 / 压缩触发条数）换数字键盘 + 保存前整数校验（越界弹提示不落盘）
//  · 压缩规则补充开多行模式（官方 item.multiline → UITextView，回车换行）
// ============================================================

static NSString *const kDFYAISectionMark = @"AI 增强";      // 供应商页里我们那一节的标题
static NSString *const kDFYAIAboutTitle  = @"大肥鱼 AI 增强";

// ---- Settings 进程诊断日志（追加式；超过 256 KB 从头写）----
static const unsigned long long kPrefDiagMaxBytes = 262144;

static void PrefDiag(NSString *line) {
    @try {
        NSString *stamp = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                        dateStyle:NSDateFormatterShortStyle
                                                        timeStyle:NSDateFormatterMediumStyle];
        NSString *out = [NSString stringWithFormat:@"[%@] %@\n", stamp, line];
        NSString *path = @"/var/mobile/Library/Preferences/.dafeiyupetai.prefs.diag";
        unsigned long long size = [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL] fileSize];
        if (size > kPrefDiagMaxBytes) {
            [@"…日志超过 256 KB，从头重写\n" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        }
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

/// 一次性日志：同一 tag 只写第一次。rebuild 每次都会走到的成功 / 跳过行用它，
/// 否则每进一次面板就追加一行（build.66 实机的刷屏）；异常行照常走 PrefDiag。
static void PrefDiagOnce(NSString *tag, NSString *(^line)(void)) {
    static NSMutableSet *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet set]; });
    @synchronized (seen) {
        if ([seen containsObject:tag]) return;
        [seen addObject:tag];
    }
    PrefDiag(line());
}

// 官方类编译期不可见 → 全部运行期消息
static id DFYAI_Get(id obj, const char *selName) {
    if (!obj) return nil;
    SEL s = sel_registerName(selName);
    if (![obj respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, s);
}

static void DFYAI_Set(id obj, const char *selName, id arg) {
    if (!obj) return;
    SEL s = sel_registerName(selName);
    if (![obj respondsToSelector:s]) return;
    ((void (*)(id, SEL, id))objc_msgSend)(obj, s, arg);
}

static void DFYAI_SetDouble(id obj, const char *selName, double v) {
    if (!obj) return;
    SEL s = sel_registerName(selName);
    if (![obj respondsToSelector:s]) return;
    ((void (*)(id, SEL, double))objc_msgSend)(obj, s, v);
}

static BOOL DFYAI_Is(id obj, const char *selName, NSString *expected) {
    id v = DFYAI_Get(obj, selName);
    return [v isKindOfClass:[NSString class]] && [(NSString *)v isEqualToString:expected];
}

// ---- 读偏好：官方域优先、自己域兜底（与主 dylib DPYPref 同序）----
static id DFYAI_Pref(NSString *key) {
    CFPreferencesAppSynchronize(CFSTR("com.minis.dafeiyupet"));
    id off = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key, CFSTR("com.minis.dafeiyupet"));
    if (off) return off;
    return (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                            CFSTR("com.chenlin8023.dafeiyupetai"));
}

static BOOL DFYAI_Bool(NSString *key, BOOL fallback) {
    id v = DFYAI_Pref(key);
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v boolValue];
    if ([v isKindOfClass:[NSString class]]) return [(NSString *)v length] && ![(NSString *)v isEqualToString:@"0"];
    return fallback;
}

static NSInteger DFYAI_Int(NSString *key, NSInteger fallback) {
    id v = DFYAI_Pref(key);
    if ([v respondsToSelector:@selector(integerValue)]) {
        NSInteger n = [v integerValue];
        return n > 0 ? n : fallback;
    }
    return fallback;
}

/// 与 DFYAI_Int 的差别：0 是合法值（压缩触发条数 0 = 只手动、上下文轮数 0 = 不截断）；
/// 字符串必须整串是整数才算（build.68 实机曾存进汉字），否则回落默认值——与引擎侧 DPYIntPref 同规则
static NSInteger DFYAI_IntAllowZero(NSString *key, NSInteger fallback) {
    id v = DFYAI_Pref(key);
    if ([v isKindOfClass:[NSNumber class]]) return [v integerValue];
    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) {
        NSScanner *scanner = [NSScanner scannerWithString:(NSString *)v];
        long long n = 0;
        if ([scanner scanLongLong:&n] && scanner.isAtEnd) return (NSInteger)n;
    }
    return fallback;
}

// ---- 自己域（皮肤键等只归插件的键；主 dylib DPYSkinPref 读的就是这个域）----
static NSString * const kOwnDomain = @"com.chenlin8023.dafeiyupetai";

static NSInteger DFYAI_ChoiceIndex(NSString *key, NSInteger fallback, NSString *legacyYes) {
    id v = DFYAI_Pref(key);
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v integerValue];   // 官方面板写的索引
    if ([v isKindOfClass:[NSString class]]) {                                       // 老版本自己域写的字符串
        return [(NSString *)v caseInsensitiveCompare:legacyYes] == NSOrderedSame ? 1 : 0;
    }
    return fallback;
}

// ---- DFYMenuItem 构造 ----

static id DFYAI_Item(NSString *title, NSString *kind, NSString *key) {
    id it = [[objc_getClass("DFYMenuItem") alloc] init];
    DFYAI_Set(it, "setTitle:", title);
    DFYAI_Set(it, "setKind:", kind);
    if (key) DFYAI_Set(it, "setKey:", key);
    return it;
}

static id DFYAI_SwitchItem(NSString *title, NSString *subtitle, NSString *key) {
    id it = DFYAI_Item(title, @"switch", key);
    DFYAI_Set(it, "setSubtitle:", subtitle);
    return it;
}

static id DFYAI_TextItem(NSString *title, NSString *subtitle, NSString *key, NSString *placeholder) {
    id it = DFYAI_Item(title, @"text", key);
    DFYAI_Set(it, "setSubtitle:", subtitle);
    DFYAI_Set(it, "setPlaceholder:", placeholder);
    return it;
}

/// 多行文字行：官方编辑页按 item.multiline 换成 UITextView（回车换行；官方 AISystemPrompt 同款开关）
static id DFYAI_MultilineItem(NSString *title, NSString *subtitle, NSString *key, NSString *placeholder) {
    id it = DFYAI_TextItem(title, subtitle, key, placeholder);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(it, sel_registerName("setMultiline:"), YES);
    return it;
}

// ---- 推理强度：点选弹窗，不再手输（build.71 实机：数字档位服务端不收，用户也不该背枚举）----
// 档位表来自服务端校验错误的自动学习：主 dylib 在 mirror 失败时从 422 原文（unknown variant `X`,
// expected one of `none`, …）里抠出合法枚举写 effortVariants；没学过就用常见默认表。

static void DFYAI_Reload(id vc);   // 前置声明（定义在下方）

static NSArray<NSString *> *DFYAI_EffortVariants(void) {
    id v = (__bridge_transfer id)CFPreferencesCopyAppValue(CFSTR("effortVariants"),
                                                          (__bridge CFStringRef)kOwnDomain);
    NSMutableArray *out = [NSMutableArray array];
    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) {
        for (NSString *part in [(NSString *)v componentsSeparatedByString:@","]) {
            NSString *s = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (s.length && s.length <= 16 && ![out containsObject:s]) [out addObject:s];
        }
    }
    if (out.count < 2) return @[@"low", @"medium", @"high", @"max", @"none", @"minimal", @"xhigh", @"ultra"];
    return out;
}

static NSString *DFYAI_EffortPrefValue(void) {
    id v = DFYAI_Pref(@"reasoningEffort");
    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) {   // 旧 choice 行索引兼容
        static NSArray<NSString *> *legacy;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            legacy = @[@"auto", @"none", @"minimal", @"low", @"medium", @"high", @"xhigh", @"max"];
        });
        NSInteger i = [v integerValue];
        return (i >= 0 && (NSUInteger)i < legacy.count) ? legacy[i] : @"";
    }
    return @"";
}

static void DFYAI_WriteEffort(NSString *gear) {
    CFPreferencesSetAppValue(CFSTR("reasoningEffort"), (__bridge CFStringRef)(gear ?: @""),
                             CFSTR("com.minis.dafeiyupet"));
    CFPreferencesAppSynchronize(CFSTR("com.minis.dafeiyupet"));
    PrefDiag([NSString stringWithFormat:@"设置：推理强度 → %@",
              gear.length ? gear : @"服务默认（不发送该字段）"]);
}

static id DFYAI_EffortItem(id rootVC) {
    id it = DFYAI_Item(@"推理强度", @"action", nil);
    __weak id weakItem = it;
    __weak id weakRoot = rootVC;
    void (^refresh)(void) = ^{
        id live = weakItem;
        if (!live) return;
        DFYAI_Set(live, "setSubtitle:", DFYAI_EffortPrefValue().length ? DFYAI_EffortPrefValue()
                                                                       : @"服务默认（不发送该字段）");
        id r = weakRoot;
        if (r) DFYAI_Reload(r);
    };
    void (^handler)(void) = ^{
        id root = weakRoot;
        if (!root) return;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"推理强度"
            message:@"档位表来自服务端校验错误的自动学习（发错一次就学全）。选了模型不支持的档位会 422，日志带原文，换一个即可；服务默认 = 请求里不发该字段。"
                                                     preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"服务默认（不发送）"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *a) { DFYAI_WriteEffort(@""); refresh(); }]];
        for (NSString *gear in DFYAI_EffortVariants()) {
            [alert addAction:[UIAlertAction actionWithTitle:gear
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(__unused UIAlertAction *a) { DFYAI_WriteEffort(gear); refresh(); }]];
        }
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                                  style:UIAlertActionStyleCancel handler:nil]];
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(root,
            sel_registerName("presentViewController:animated:completion:"), alert, YES, nil);
    };
    DFYAI_Set(it, "setSubtitle:", DFYAI_EffortPrefValue().length ? DFYAI_EffortPrefValue()
                                                                 : @"服务默认（不发送该字段）");
    DFYAI_Set(it, "setHandler:", [handler copy]);
    return it;
}

/// choice：值 = 选项索引（官方 DFYChoiceController 写 NSNumber 索引，storeInteger）
static id DFYAI_ChoiceItem(NSString *title, NSString *subtitle, NSString *key, NSArray<NSString *> *titles) {
    id it = DFYAI_Item(title, @"choice", key);
    DFYAI_Set(it, "setSubtitle:", subtitle);
    DFYAI_Set(it, "setPageTitle:", title);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(it, sel_registerName("setStoreInteger:"), YES);
    DFYAI_SetDouble(it, "setMaxValue:", (double)(titles.count - 1));
    NSMutableArray *opts = [NSMutableArray array];
    [titles enumerateObjectsUsingBlock:^(NSString *t, NSUInteger idx, BOOL *stop) {
        id o = DFYAI_Item(t, @"value", nil);
        DFYAI_SetDouble(o, "setMinValue:", (double)idx);
        [opts addObject:o];
    }];
    DFYAI_Set(it, "setOptions:", opts);
    return it;
}

static id DFYAI_Section(NSString *title, NSString *footer, NSArray *items) {
    id sec = [[objc_getClass("DFYMenuSection") alloc] init];
    DFYAI_Set(sec, "setTitle:", title);
    if (footer) DFYAI_Set(sec, "setFooter:", footer);
    DFYAI_Set(sec, "setItems:", [items mutableCopy]);
    return sec;
}

static void DFYAI_Reload(id vc) {
    id table = DFYAI_Get(vc, "prefsTable");
    if (table) ((void (*)(id, SEL))objc_msgSend)(table, sel_registerName("reloadData"));
}

// ---- 关于行：版本 / 当前配置 / 日志路径 ----

static NSString *DFYAI_InstalledVersion(void) {
    NSString *status = [NSString stringWithContentsOfFile:@"/var/lib/dpkg/status"
                                                 encoding:NSUTF8StringEncoding error:NULL];
    NSRange para = [status rangeOfString:@"Package: com.chenlin8023.dafeiyupetai\n"];
    if (para.location == NSNotFound) return @"—";
    NSString *tail = [status substringFromIndex:para.location];
    NSRange v = [tail rangeOfString:@"Version: "];
    if (v.location == NSNotFound) return @"—";
    NSString *line = [[tail substringFromIndex:v.location + 9] componentsSeparatedByString:@"\n"].firstObject;
    return line.length ? line : @"—";
}

static NSString *DFYAI_AboutSubtitle(void) {
    NSString *proto = DFYAI_ChoiceIndex(@"protocol", 0, @"responses") == 1 ? @"Responses" : @"Chat Completions";
    NSString *engine = DFYAI_ChoiceIndex(@"engine", 0, @"original") == 1 ? @"原版引擎" : @"复原引擎";
    return [NSString stringWithFormat:@"%@ · %@ · %@ · 联网%@",
            DFYAI_InstalledVersion(), engine, proto, DFYAI_Bool(@"webSearch", YES) ? @"开" : @"关"];
}

static NSString *DFYAI_AboutBody(void) {
    return [NSString stringWithFormat:
            @"引擎：%@（排障可切原版）\n协议：%@\n联网搜索：%@　自动记忆压缩：%@\n上下文：%@　回复字数上限：%@\n皮肤：%@（设置或桌宠菜单切换）\n\n日志：/var/mobile/Library/Preferences/.dafeiyupetai.diag",
            DFYAI_ChoiceIndex(@"engine", 0, @"original") == 1 ? @"原版 DFYAI（纯文本）" : @"复原引擎（多协议 / 图片 / 联网）",
            DFYAI_ChoiceIndex(@"protocol", 0, @"responses") == 1 ? @"Responses" : @"Chat Completions",
            DFYAI_Bool(@"webSearch", YES) ? @"开" : @"关",
            DFYAI_Bool(@"autoCompress", YES) ? @"开" : @"关",
            DFYAI_IntAllowZero(@"ctxRounds", 6) > 0 ? [NSString stringWithFormat:@"%ld 轮", (long)DFYAI_IntAllowZero(@"ctxRounds", 6)] : @"不截断",
            DFYAI_Int(@"maxTokens", 4096) > 0 ? [NSString stringWithFormat:@"%ld", (long)DFYAI_Int(@"maxTokens", 4096)] : @"默认",
            @"设置「桌宠皮肤」节或桌宠长按菜单"];
}

static id DFYAI_AboutItem(id rootVC) {
    id it = DFYAI_Item(kDFYAIAboutTitle, @"action", nil);
    DFYAI_Set(it, "setSubtitle:", DFYAI_AboutSubtitle());
    __weak id weakRoot = rootVC;
    void (^handler)(void) = ^{
        id root = weakRoot;
        if (!root) return;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:kDFYAIAboutTitle
                                                                       message:DFYAI_AboutBody()
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(root, sel_registerName("presentViewController:animated:completion:"), alert, YES, nil);
    };
    DFYAI_Set(it, "setHandler:", [handler copy]);
    return it;
}

// ---- 记忆与上下文节（v6.1：独立成节；压缩参数与轮数都在这里，聊天节不再插入）----

static id DFYAI_MemorySection(void) {
    NSInteger threshold = DFYAI_IntAllowZero(@"compressThreshold", 6);
    NSString *ruleNote = threshold > 0
        ? [NSString stringWithFormat:
           @"窗口外旧对话攒够 %ld 条自动压成要点；已压缩部分不再随请求，要点以摘要形式常驻。"
           "桌宠长按菜单可「立即压缩记忆」。", (long)threshold]
        : @"已关闭自动（触发条数为 0），仅桌宠长按菜单手动「立即压缩记忆」。";
    return DFYAI_Section(@"记忆与上下文",
        @"压缩不丢记忆：窗口外的旧对话压成要点后仍随每次请求发送。模型上下文再大，"
        "全量发送也可能撞本插件的请求体上限，窗口与摘要是两层保险。",
        @[
            DFYAI_SwitchItem(@"自动记忆压缩", ruleNote, @"autoCompress"),
            DFYAI_TextItem(@"压缩触发条数", @"窗口外攒够 M 条旧对话才刷新一次摘要；只决定压缩节奏，不改变发送范围", @"compressThreshold", @"6"),
            DFYAI_MultilineItem(@"压缩规则补充", @"追加给压缩模型的额外要求，与默认规则冲突时以这里为准；留空用默认",
                                @"compressRules", @"如：保留所有偏好与禁忌"),
            DFYAI_TextItem(@"上下文轮数", @"每次请求携带最近 N 轮（2N 条）对话；0 = 不限。与触发条数没有大小关系", @"ctxRounds", @"6"),
        ]);
}

// ---- 桌宠皮肤节（v6.1：入口回设置；写自己域 skin 键，与主 dylib DPYSkinPref / 桌宠菜单同键）----

static NSString *DFYAI_SkinPrefValue(void) {
    id v = (__bridge_transfer id)CFPreferencesCopyAppValue(CFSTR("skin"), (__bridge CFStringRef)kOwnDomain);
    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) {
        NSString *s = [(NSString *)v stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([s caseInsensitiveCompare:@"claude"] == NSOrderedSame) return @"claude";
    }
    return @"off";
}

static id DFYAI_SkinItem(id rootVC) {
    id it = DFYAI_Item(@"桌宠皮肤", @"action", nil);
    __weak id weakItem = it;
    __weak id weakRoot = rootVC;
    void (^refresh)(void) = ^{
        id live = weakItem;
        if (!live) return;
        DFYAI_Set(live, "setSubtitle:",
                  ([DFYAI_SkinPrefValue() isEqualToString:@"claude"] ? @"Claude（点按切换）" : @"鲸鱼娘（点按切换）"));
        id r = weakRoot;
        if (r) DFYAI_Reload(r);
    };
    void (^handler)(void) = ^{
        id root = weakRoot;
        if (!root) return;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"桌宠皮肤"
            message:@"改动注销后生效；桌宠长按菜单也可切换。皮肤负载未安装时按鲸鱼娘显示。"
                                                             preferredStyle:UIAlertControllerStyleAlert];
        void (^pick)(NSString *) = ^(NSString *write) {
            NSString *value = write;
            CFPreferencesSetAppValue(CFSTR("skin"), (__bridge CFStringRef)value, (__bridge CFStringRef)kOwnDomain);
            CFPreferencesAppSynchronize((__bridge CFStringRef)kOwnDomain);
            PrefDiag([NSString stringWithFormat:@"设置：桌宠皮肤 → %@（注销后生效）", value]);
            refresh();
        };
        [alert addAction:[UIAlertAction actionWithTitle:@"鲸鱼娘（默认）"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *a) { pick(@"off"); }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Claude 皮肤"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *a) { pick(@"claude"); }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                                  style:UIAlertActionStyleCancel handler:nil]];
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(root, sel_registerName("presentViewController:animated:completion:"),
                                                        alert, YES, nil);
    };
    DFYAI_Set(it, "setSubtitle:",
              ([DFYAI_SkinPrefValue() isEqualToString:@"claude"] ? @"Claude（点按切换）" : @"鲸鱼娘（点按切换）"));
    DFYAI_Set(it, "setHandler:", [handler copy]);
    return it;
}

static id DFYAI_SkinSection(id rootVC) {
    return DFYAI_Section(@"桌宠皮肤",
        @"改动注销后生效；桌宠长按菜单也可切换；皮肤负载未安装时按鲸鱼娘显示。",
        @[DFYAI_SkinItem(rootVC)]);
}

// ---- 根面板重构 ----

// 低频项偏好键（全部来自 rebuild 反编译的 key 字面量）→ 收进「调校」节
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

static BOOL DFYAI_Restructure(id vc) {
    // 只处理官方面板根控制器；子页（供应商页 / 聊天样式页等）各有自己的 rebuild
    if (object_getClass(vc) != objc_getClass("DFYRootListController")) return NO;
    NSArray *sections = DFYAI_Get(vc, "sections");
    if (![sections isKindOfClass:[NSArray class]] || sections.count == 0) return NO;
    // 防重：已并入过（正常 rebuild 会重置 sections，不会命中）
    for (id sec in sections) {
        for (id item in (DFYAI_Get(sec, "items") ?: @[])) {
            if (DFYAI_Is(item, "key", @"ctxRounds")) return YES;
        }
    }

    NSSet *tuningKeys = DFYAI_TuningKeys();
    NSMutableArray *kept = [NSMutableArray array];
    NSMutableArray *tuningItems = [NSMutableArray array];
    NSMutableArray *enableItems = [NSMutableArray array];
    id behaviorSec = nil, aboutSec = nil, tuningSec = nil;
    NSMutableSet *seenActionTitles = [NSMutableSet set];
    NSInteger droppedActions = 0;

    for (id sec in sections) {
        NSArray *items = DFYAI_Get(sec, "items");
        if (![items isKindOfClass:[NSArray class]]) { [kept addObject:sec]; continue; }
        NSMutableArray *stay = [NSMutableArray array];
        BOOL hasEnabled = NO, hasTouch = NO, hasAbout = NO;
        for (id item in items) {
            id key = DFYAI_Get(item, "key");
            // ① 低频 key → 调校节
            if ([key isKindOfClass:[NSString class]] && [tuningKeys containsObject:key]) {
                [tuningItems addObject:item];
                continue;
            }
            // ② 同名 action 去重（保留第一个）
            if (DFYAI_Is(item, "kind", @"action")) {
                id title = DFYAI_Get(item, "title");
                if ([title isKindOfClass:[NSString class]]) {
                    if ([seenActionTitles containsObject:title]) { droppedActions++; continue; }
                    [seenActionTitles addObject:title];
                }
            }
            if (DFYAI_Is(item, "key", @"Enabled")) hasEnabled = YES;
            if (DFYAI_Is(item, "key", @"TouchEnabled")) hasTouch = YES;
            if (DFYAI_Is(item, "kind", @"about")) hasAbout = YES;
            [stay addObject:item];
        }
        // 启用节判定：含 key=Enabled 且不含 TouchEnabled → 项并入行为节首
        if (hasEnabled && !hasTouch) {
            [enableItems addObjectsFromArray:stay];
            continue;
        }
        if (stay.count == 0) continue;
        if (hasTouch) behaviorSec = sec;
        if (hasAbout) aboutSec = sec;
        if (hasAbout) {
            // ④ 关于节：并入增强信息行
            [stay addObject:DFYAI_AboutItem(vc)];
        }
        if (stay.count != items.count) DFYAI_Set(sec, "setItems:", stay);
        [kept addObject:sec];
    }
    if (enableItems.count > 0 && behaviorSec) {
        NSMutableArray *merged = [NSMutableArray arrayWithArray:enableItems];
        [merged addObjectsFromArray:(DFYAI_Get(behaviorSec, "items") ?: @[])];
        DFYAI_Set(behaviorSec, "setItems:", merged);
    }

    // 调校节（关于节之前）：AI 实现引擎排首 + 官方低频项
    NSMutableArray *tuneAll = [NSMutableArray array];
    [tuneAll addObject:DFYAI_ChoiceItem(@"AI 实现引擎", @"复原引擎支持多协议 / 图片 / 联网；原版仅纯文本（排障用）",
                                        @"engine", @[@"复原引擎（推荐）", @"原版引擎（排障用）"])];
    [tuneAll addObjectsFromArray:tuningItems];
    tuningSec = DFYAI_Section(@"调校（低频，一般不动）",
                              @"AI 实现引擎、物理引擎、语音识别、事件音乐、缩放透明度与录音参数收拢于此；常用开关都在上面的分组里。",
                              tuneAll);

    // 记忆与上下文、桌宠皮肤：紧跟行为节（老「基础」组的位置）；调校仍紧挨关于节之前
    id memorySec = DFYAI_MemorySection();
    id skinSec = DFYAI_SkinSection(vc);
    NSMutableArray *all = [NSMutableArray array];
    BOOL placed = NO;
    for (id sec in kept) {
        [all addObject:sec];
        if (sec == behaviorSec) {
            [all addObject:memorySec];
            [all addObject:skinSec];
            placed = YES;
        }
        if (sec == aboutSec && tuningSec) [all addObject:tuningSec];
    }
    if (!placed) { [all insertObject:skinSec atIndex:0]; [all insertObject:memorySec atIndex:0]; }
    if (tuningSec && !aboutSec) [all addObject:tuningSec];

    DFYAI_Set(vc, "setSections:", all);
    DFYAI_Reload(vc);

    // 结构 dump：模型层看起来都对、实机却可能不渲染（v6 的聊天节 items 插入）——
    // 下一轮装机日志拿这行跟界面逐节比对，直接定谳渲染问题在哪一层
    NSMutableString *dump = [NSMutableString stringWithString:@"结构："];
    for (id sec in all) {
        NSArray *its = DFYAI_Get(sec, "items");
        [dump appendFormat:@"%@(%lu) ", DFYAI_Get(sec, "title") ?: @"?",
         (unsigned long)([its isKindOfClass:[NSArray class]] ? [(NSArray *)its count] : 0)];
    }
    PrefDiagOnce(@"structure", ^NSString *{ return dump; });

    PrefDiagOnce(@"restructure", ^NSString *{
        return [NSString stringWithFormat:
            @"重构：官方 %lu 节 → %lu 节（调校 %lu 项，去重 action %ld）+ 并入：记忆 4 / 皮肤 1 / 调校 1 / 关于 %ld（v6.5）",
            (unsigned long)sections.count, (unsigned long)all.count,
            (unsigned long)tuningItems.count, (long)droppedActions, aboutSec ? 1L : 0L];
    });
    return YES;
}

// ---- 供应商页（DFYAISettingsPage）并入 ----

static BOOL DFYAI_InjectProviderPage(id vc) {
    NSArray *sections = DFYAI_Get(vc, "sections");
    if (![sections isKindOfClass:[NSArray class]] || sections.count == 0) return NO;
    // 批次 2：官方「供应商」choice 原是 openai_compatible / ollama 二选一——Ollama 接口已去掉，
    // 选项收敛为单项；历史值停在 ollama（索引 1）的顺手改回 0（dfy_writeValue 会刷 AIConfigurationRevision）
    id prefsShared = DFYAI_Get((id)objc_getClass("DFYPreferences"), "shared");
    for (id sec in sections) {
        for (id item in (DFYAI_Get(sec, "items") ?: @[])) {
            if (!DFYAI_Is(item, "key", @"AIProvider")) continue;
            id single = DFYAI_Item(@"OpenAI 兼容", @"value", nil);
            DFYAI_SetDouble(single, "setMinValue:", 0);
            DFYAI_Set(item, "setOptions:", @[single]);
            DFYAI_SetDouble(item, "setMaxValue:", 0);
            if (prefsShared) {
                CFPreferencesAppSynchronize(CFSTR("com.minis.dafeiyupet"));
                id cur = (__bridge_transfer id)CFPreferencesCopyAppValue(CFSTR("AIProvider"),
                                                                        CFSTR("com.minis.dafeiyupet"));
                if ([cur isKindOfClass:[NSNumber class]] && [cur integerValue] == 1) {
                    ((BOOL (*)(id, SEL, id, id))objc_msgSend)(prefsShared,
                        sel_registerName("dfy_writeValue:forKey:"), @0, @"AIProvider");
                    PrefDiag(@"供应商：历史选择为 Ollama，已改回 OpenAI 兼容（引擎已不再实现该接口）");
                }
            }
        }
    }
    for (id sec in sections) {
        if (DFYAI_Is(sec, "title", kDFYAISectionMark)) return YES;
    }
    id ours = DFYAI_Section(kDFYAISectionMark,
        @"由大肥鱼 AI 增强插件提供。协议切换立即生效；回复字数上限仅 Chat Completions 协议发送。",
        @[
            DFYAI_SwitchItem(@"联网搜索", @"回复前先检索网页，适合时效性问题", @"webSearch"),
            DFYAI_ChoiceItem(@"协议格式", @"Chat Completions（通用） / Responses（OpenAI 新接口）",
                             @"protocol", @[@"Chat Completions", @"Responses"]),
            DFYAI_TextItem(@"回复字数上限", @"16–65536；留空使用默认值", @"maxTokens", @"4096"),
            DFYAI_TextItem(@"上下文上限（Token）", @"按估算裁掉较早的对话；留空或 0 = 不限（仍受轮数与压缩控制）",
                           @"ctxTokens", @"例如 32768"),
            DFYAI_ChoiceItem(@"思维链", @"服务默认 = 不发该字段；关闭 = 明确要求服务端不要推理（Responses 协议或支持的服务商生效）",
                             @"thinking", @[@"服务默认", @"启用", @"关闭"]),
            DFYAI_EffortItem(vc),
        ]);
    NSMutableArray *all = [sections mutableCopy];
    [all addObject:ours];
    DFYAI_Set(vc, "setSections:", all);
    DFYAI_Reload(vc);
    PrefDiagOnce(@"provider-inject", ^NSString *{
        return @"供应商页：并入 6 项（联网 / 协议 / 字数 / 上限 / 思维链 / 强度）（v6.5）";
    });
    return YES;
}

// ---- rebuild 钩子 ----

static IMP g_orig_rebuild = NULL;
static IMP g_orig_providerRebuild = NULL;

static void DFYAI_HookedRebuild(id self, SEL _cmd) {
    if (g_orig_rebuild) ((void (*)(id, SEL))g_orig_rebuild)(self, _cmd);
    @try {
        if (!DFYAI_Restructure(self)) {
            PrefDiagOnce(@"restructure-skip", ^NSString *{
                return @"v6 重构跳过：sections 缺失或非根控制器（官方面板不受影响）";
            });
        }
    } @catch (NSException *e) {
        PrefDiag([NSString stringWithFormat:@"v6 重构异常：%@（官方面板不受影响）", e]);
    }
}

static void DFYAI_HookedProviderRebuild(id self, SEL _cmd) {
    if (g_orig_providerRebuild) ((void (*)(id, SEL))g_orig_providerRebuild)(self, _cmd);
    @try {
        DFYAI_InjectProviderPage(self);
    } @catch (NSException *e) {
        PrefDiag([NSString stringWithFormat:@"v6 供应商页并入异常：%@", e]);
    }
}

// ---- 文字编辑页（DFYTextController）：我们自己的键的三件事 ----
// ① 只留页眉右侧「保存」：官方 viewDidLoad 无条件造两个保存控件——页内 120×44 的 UIButton 与
//    导航栏 UIBarButtonItem，指向同一个 save；viewDidLayoutSubviews 以页内按钮的底边（+16）为
//    基准排下面的说明文字。官方布局跑完后把页内按钮移出视图层级，说明文字改以输入卡片底边为基准。
// ② 数字键换数字键盘：官方文字页对非官方键不校验（build.68 实机「上下文轮数」存进了汉字）。
// ③ 保存前校验：非整数 / 越界弹提示、不落盘；留空 = 清掉，走默认值。
// 只动我们自己的键（用户 2026-12-19 定案：删页内、留页眉）；官方文字页原样。

static NSSet *DFYAI_OwnTextKeys(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithObjects:@"maxTokens", @"ctxRounds", @"compressThreshold", @"compressRules",
                                  @"ctxTokens", @"reasoningEffort", nil];
    });
    return s;
}

/// 其中必须是整数的键（数字键盘 + 范围校验）
static NSSet *DFYAI_NumericTextKeys(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithObjects:@"maxTokens", @"ctxRounds", @"compressThreshold", @"ctxTokens", nil];
    });
    return s;
}

/// nil = 可保存；否则是给用户看的提示
static NSString *_Nullable DFYAI_ValidateOwnText(NSString *key, NSString *text) {
    NSString *s = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([key isEqualToString:@"compressRules"]) {
        return s.length > 2000 ? @"压缩规则最多 2000 字" : nil;
    }
    if (!s.length) return nil;   // 留空 = 清掉，走默认值
    NSScanner *scanner = [NSScanner scannerWithString:s];
    long long v = 0;
    if (![scanner scanLongLong:&v] || !scanner.isAtEnd) return @"请输入整数，或留空用默认值";
    if ([key isEqualToString:@"maxTokens"] && (v < 16 || v > 65536)) return @"回复字数上限请填 16–65536";
    if ([key isEqualToString:@"ctxRounds"] && (v < 0 || v > 200)) return @"上下文轮数请填 0–200（0 = 不截断）";
    if ([key isEqualToString:@"compressThreshold"] && (v < 0 || v > 1000)) return @"压缩触发条数请填 0–1000（0 = 只手动）";
    if ([key isEqualToString:@"ctxTokens"] && (v < 0 || v > 2000000)) return @"上下文上限请填 0–2000000（0 或留空 = 不限）";
    if ([key isEqualToString:@"reasoningEffort"]) {
        // 自由档位：各服务商支持的枚举不同（low / high / max…），只放行档位词，原样下发
        for (NSUInteger i = 0; i < s.length; i++) {
            unichar c = [s characterAtIndex:i];
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '_' || c == '-')) {
                return @"只填档位词（字母，如 low / high / max）；留空 = 服务默认";
            }
        }
    }
    return nil;
}

static IMP g_orig_textLoad = NULL;
static IMP g_orig_textSave = NULL;
static IMP g_orig_textLayout = NULL;

static void DFYAI_HookedTextLoad(id self, SEL _cmd) {
    if (g_orig_textLoad) ((void (*)(id, SEL))g_orig_textLoad)(self, _cmd);
    @try {
        id key = DFYAI_Get(self, "prefKey");
        if (![key isKindOfClass:[NSString class]] || ![DFYAI_NumericTextKeys() containsObject:key]) return;
        UITextField *field = DFYAI_Get(self, "field");
        if ([field isKindOfClass:[UITextField class]] && field.keyboardType != UIKeyboardTypeNumberPad) {
            field.keyboardType = UIKeyboardTypeNumberPad;   // 官方在 viewDidLoad 末尾异步弹键盘，这里赶在它前面
            PrefDiagOnce([NSString stringWithFormat:@"numpad-%@", key], ^NSString *{
                return [NSString stringWithFormat:@"文字页：数字键盘（key=%@）", key];
            });
        }
    } @catch (NSException *e) {
        PrefDiag([NSString stringWithFormat:@"文字页键盘异常：%@", e]);
    }
}

static void DFYAI_HookedTextSave(id self, SEL _cmd) {
    @try {
        id key = DFYAI_Get(self, "prefKey");
        if ([key isKindOfClass:[NSString class]] && [DFYAI_OwnTextKeys() containsObject:key]) {
            SEL multilineSel = sel_registerName("multiline");   // 官方 save 也按它取 textView / field
            BOOL multiline = [self respondsToSelector:multilineSel] &&
                             ((BOOL (*)(id, SEL))objc_msgSend)(self, multilineSel);
            id input = DFYAI_Get(self, multiline ? "textView" : "field");
            NSString *text = ([input isKindOfClass:[UITextView class]] || [input isKindOfClass:[UITextField class]])
                ? [input text] : nil;
            NSString *problem = DFYAI_ValidateOwnText(key, text);
            if (problem) {
                PrefDiag([NSString stringWithFormat:@"文字页：拦下不合法输入（key=%@）", key]);
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法保存"
                                                                               message:problem
                                                                        preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(self,
                    sel_registerName("presentViewController:animated:completion:"), alert, YES, nil);
                return;
            }
        }
    } @catch (NSException *e) {
        PrefDiag([NSString stringWithFormat:@"文字页校验异常：%@", e]);
    }
    if (g_orig_textSave) ((void (*)(id, SEL))g_orig_textSave)(self, _cmd);
}

static void DFYAI_HookedTextLayout(id self, SEL _cmd) {
    if (g_orig_textLayout) ((void (*)(id, SEL))g_orig_textLayout)(self, _cmd);
    @try {
        id key = DFYAI_Get(self, "prefKey");
        if (![key isKindOfClass:[NSString class]] || ![DFYAI_OwnTextKeys() containsObject:key]) return;
        // 卡片编辑器分支（dfy_usesCardEditor）没有页内按钮、布局自成一套，不碰
        SEL usesCard = sel_registerName("dfy_usesCardEditor");
        if ([self respondsToSelector:usesCard] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(self, usesCard)) return;
        UIView *button = DFYAI_Get(self, "saveButton");
        if ([button isKindOfClass:[UIView class]] && button.superview) {
            [button removeFromSuperview];
            PrefDiagOnce([NSString stringWithFormat:@"text-page-%@", key], ^NSString *{
                return [NSString stringWithFormat:@"文字页：已移除页内保存，只留页眉保存（key=%@）", key];
            });
        }
        UIView *v = DFYAI_Get(self, "view");
        UIView *card = DFYAI_Get(self, "card");
        UILabel *note = DFYAI_Get(self, "noteLabel");
        if (![v isKindOfClass:[UIView class]] || ![card isKindOfClass:[UIView class]] ||
            ![note isKindOfClass:[UILabel class]]) return;
        // 几何照抄官方 viewDidLayoutSubviews，只把基准从按钮底边换成卡片底边
        CGRect safe = v.safeAreaLayoutGuide.layoutFrame;
        CGRect cardFrame = card.frame;
        CGFloat x = CGRectGetMinX(safe) + 16.0;
        CGFloat w = MAX(0.0, CGRectGetWidth(safe) - 32.0);
        CGFloat y = CGRectGetMaxY(cardFrame) + 16.0;
        CGFloat h = CGRectGetMaxY(safe) - y;
        if (h > 100.0) h = 100.0;
        if (h < 0.0) h = 0.0;
        note.frame = CGRectMake(x, y, w, h);
    } @catch (NSException *e) {
        PrefDiag([NSString stringWithFormat:@"文字页布局异常：%@", e]);
    }
}

static BOOL DFYAI_InstallHooks(void) {
    Class root = objc_getClass("DFYRootListController");
    Class provider = objc_getClass("DFYAISettingsPage");
    if (!root || !provider) return NO;    // 官方 bundle 尚未加载 → 继续轮询
    if (!g_orig_rebuild) {
        Method m = class_getInstanceMethod(root, sel_registerName("rebuild"));
        if (!m) { PrefDiag(@"install 失败：DFYRootListController 无 rebuild 方法"); return YES; }
        g_orig_rebuild = method_setImplementation(m, (IMP)DFYAI_HookedRebuild);
        PrefDiag(@"install: hook DFYRootListController.rebuild 已挂（v6）");
    }
    if (!g_orig_providerRebuild) {
        Method m = class_getInstanceMethod(provider, sel_registerName("rebuild"));
        if (m) {
            g_orig_providerRebuild = method_setImplementation(m, (IMP)DFYAI_HookedProviderRebuild);
            PrefDiag(@"install: hook DFYAISettingsPage.rebuild 已挂（v6 供应商页）");
        }
    }
    if (!g_orig_textLayout) {
        Class text = objc_getClass("DFYTextController");
        SEL layoutSel = sel_registerName("viewDidLayoutSubviews");
        Method m = text ? class_getInstanceMethod(text, layoutSel) : NULL;
        // 只挂 DFYTextController 自己覆写的那份；继承自父类的方法不能动（会波及全部 PSViewController）
        if (m && m != class_getInstanceMethod(class_getSuperclass(text), layoutSel)) {
            g_orig_textLayout = method_getImplementation(m);
            method_setImplementation(m, (IMP)DFYAI_HookedTextLayout);
            PrefDiag(@"install: hook DFYTextController.viewDidLayoutSubviews 已挂（页内保存移除）");
        } else {
            PrefDiag(@"install 提示：DFYTextController 未覆写 viewDidLayoutSubviews，页内保存未处理");
        }
    }
    // 保存前校验 / 数字键盘：save 与 viewDidLoad 都是 DFYTextController 自己覆写的方法
    if (!g_orig_textSave) {
        Method m = class_getInstanceMethod(objc_getClass("DFYTextController"), sel_registerName("save"));
        if (m) {
            g_orig_textSave = method_getImplementation(m);
            method_setImplementation(m, (IMP)DFYAI_HookedTextSave);
            PrefDiag(@"install: hook DFYTextController.save 已挂（我们自己的键保存前校验）");
        }
    }
    if (!g_orig_textLoad) {
        Method m = class_getInstanceMethod(objc_getClass("DFYTextController"), sel_registerName("viewDidLoad"));
        if (m) {
            g_orig_textLoad = method_getImplementation(m);
            method_setImplementation(m, (IMP)DFYAI_HookedTextLoad);
            PrefDiag(@"install: hook DFYTextController.viewDidLoad 已挂（数字键换数字键盘）");
        }
    }
    return YES;
}

// ---- 主锚点 0：官方 DFYPrefs.bundle 加载完成的瞬间同步挂钩 ----

static void DFYAI_AfterBundleLoaded(id bundle) {
    if (g_orig_rebuild && g_orig_providerRebuild) return;
    NSString *path = DFYAI_Get(bundle, "bundlePath");
    if (![path isKindOfClass:[NSString class]]) return;
    if ([path rangeOfString:@"DafeiyuPetPrefs.bundle"].location == NSNotFound) return;
    if (DFYAI_InstallHooks()) PrefDiag(@"install: 官方 Prefs bundle 加载即挂（v6 NSBundle 锚点）");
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
        PrefDiag(@"install: NSBundle.load 已挂（v6 锚点 0）");
    }
    Method m2 = class_getInstanceMethod(b, @selector(loadAndReturnError:));
    if (m2 && !g_orig_bundleLoadErr) {
        g_orig_bundleLoadErr = method_getImplementation(m2);
        method_setImplementation(m2, (IMP)DFYAI_HookedBundleLoadErr);
        PrefDiag(@"install: NSBundle.loadAndReturnError: 已挂（v6 锚点 0）");
    }
}

// ---- 兜底轮询（NSBundle 锚点没咬到时）----

static void DFYAI_Poll(int attempt) {
    if (DFYAI_InstallHooks()) return;
    if (attempt >= 1200) {
        PrefDiag(@"v6：10 分钟内官方 Prefs 类未出现，放弃挂钩");
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ DFYAI_Poll(attempt + 1); });
}

__attribute__((constructor))
static void DFYAI_Init(void) {
    PrefDiag(@"loaded: DafeiyuPetAIPrefs（C3 注入器 v6.5：推理强度档位表自动学习 + 点选弹窗）");
    dispatch_async(dispatch_get_main_queue(), ^{
        DFYAI_InstallBundleHooks();
        DFYAI_Poll(0);
    });
}

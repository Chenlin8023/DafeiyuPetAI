//
//  DafeiyuPetAI.m — com.minis.dafeiyupet 多协议 / 图片 / 选项气泡增强
//  （companion hook，纯 runtime 免 substrate；主体逻辑走复原出来的 DFYAICompat 引擎）
//
//  为什么纯 runtime 不用 Logos %hook：
//    Logos %hook 会让 Theos 把 dylib 链到 /Library/Frameworks/CydiaSubstrate.framework，
//    该绝对路径在 RootHide/ElleKit 环境不存在 → dyld dlopen 失败 → 整个 dylib 静默不加载。
//
//  结构：
//    Reconstructed/DFYAI.*            ← 复原的 DFYAI（请求组装 / 响应解析 / 传输 / 模型列表）
//    Reconstructed/DFYBubbleView.*    ← 复原的 DFYBubbleView（桌宠回语气泡绘制）
//    Reconstructed/DPYOptionBubbleView.* ← 复用气泡外观的选项按钮容器（新增）
//    本文件                            ← 偏好 / 图片仓库 / 选项解析 / 5 个 swizzle
//
//  接上的能力：
//    1. 多协议：chat-completions（原逻辑）/ responses（引擎新增分支）
//    2. 图片输入：多模态 content（chat: image_url+data URI；responses: input_image）
//    3. 选项气泡：回复里的 JSON options → 气泡按钮 → 点击 -[DFYChatPanel sendMessage:value]
//    4. 图片持久化：图片与用户文本绑定落盘，后续回合按历史文本回填（最多 2 张/请求）
//    5. 素材 catalog 注入：动作库 loader completion 追加 sidecar 的 166 个 claude 包
//       （App 自己下载→store 落盘，免 Filza 手工放置；filter 增列 com.minis.dafeiyupet）
//    6. store diag：validatedImports in/out 计数落盘（.dafeiyupetai.diag-app / .diag-sb）
//    7. 皮肤（Claude）：rootPath 重定向 + 基础包自动安装（代点官方安装按钮）+ 回环包源
//    8. 桌宠长按菜单「AI 增强」节：桌宠皮肤 / Claude 动作导入 / 聊天记录管理 / 立即压缩 / 清除
//       （v6：协议 / 引擎 / 字数 / 联网 / 自动压缩 / 上下文全部并入官方设置面板，菜单不再出现）
//       （协议/引擎/字数等一次设置项已归设置.app 面板，v5 用户定案）
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <dlfcn.h>
#import <errno.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

#import "Reconstructed/DFYAI.h"
#import "Reconstructed/DFYBubbleView.h"
#import "Reconstructed/DPYOptionBubbleView.h"

typedef void (^AICompletion)(id content, NSError *error);

static NSString * const kStatusPath    = @"/var/mobile/Library/Preferences/.dafeiyupetai.status";
static NSString * const kLegacySkin    = @"/var/mobile/Library/Preferences/.dafeiyupetai.skin";
static NSString * const kLegacyProto   = @"/var/mobile/Library/Preferences/.dafeiyupetai.protocol";
static NSString * const kLegacyImage   = @"/var/mobile/Library/Preferences/.dafeiyupetai.image";
static NSString * const kPrefsDomain   = @"com.chenlin8023.dafeiyupetai";
static NSString * const kMediaDir      = @"/var/mobile/Library/Preferences/.dafeiyupetai.images";
static NSString * const kMediaIndex    = @"/var/mobile/Library/Preferences/.dafeiyupetai.images/index.json";
static NSString * const kChatSavePath  = @"/var/mobile/Library/Preferences/.dafeiyupetai.chat.json";
static NSString * const kChatTextPath  = @"/var/mobile/Library/Preferences/.dafeiyupetai.chat.txt";
static NSString * const kMemoryPath    = @"/var/mobile/Library/Preferences/.dafeiyupetai.memory.json";

static void DPYDiagLine(NSString *s);   // 定义在 store diag 一节；这里的键盘/缩略图/持久化代码先用
static NSString *DPYBootSkin(void);    // 定义在皮肤一节；loader 合并门控先用

// ============================================================
#pragma mark - 自证日志（64 KiB 追加式，超限只留尾部）
// ============================================================

/// 日志写入串行化：回环服务器线程 / store 回调线程 / 主线程都会追加同一个文件
static NSObject *DPYLogToken(void) {
    static NSObject *token = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        token = [[NSObject alloc] init];
    });
    return token;
}

/// 64 KiB 追加式，超限只留尾部
static void DPYAppendLine(NSString *path, NSString *line) {
    @synchronized (DPYLogToken()) {
        NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
        NSString *all = old ? [old stringByAppendingString:line] : line;
        if (all.length > 64 * 1024) {
            all = [all substringFromIndex:(all.length - 64 * 1024)];
        }
        [all writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
}

static void dsm_status(NSString *s) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    DPYAppendLine(kStatusPath, [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], s]);
    NSLog(@"[DafeiyuPetAI] %@", s);
}

// ============================================================
#pragma mark - 偏好（自己的域为主；v6 起并入官方面板的键以官方域为准）
// ============================================================

/// v6：这些键的设置行已并入官方设置面板（供应商页 / 聊天节 / 调校节），官方
/// DFYPreferences 把值写进官方域 com.minis.dafeiyupet（choice=NSNumber 索引、
/// switch=NSNumber bool、text=NSString）。读取顺序：官方域（面板改过即生效）→
/// 自己的域（老版本写入的值，自然迁移）→ 代码默认值。
static NSString * const kOfficialDomain = @"com.minis.dafeiyupet";

static BOOL DPYKeyIsShared(NSString *key) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithObjects:@"protocol", @"engine", @"maxTokens",
                                 @"webSearch", @"autoCompress", @"ctxRounds",
                                 @"compressThreshold", @"compressRules",
                                 @"thinking", @"reasoningEffort", @"ctxTokens", nil];
    });
    return [s containsObject:key];
}

static id _Nullable DPYPref(NSString *key) {
    id own = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                             (__bridge CFStringRef)kPrefsDomain);
    if (DPYKeyIsShared(key)) {
        CFPreferencesAppSynchronize((__bridge CFStringRef)kOfficialDomain);
        id official = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                                      (__bridge CFStringRef)kOfficialDomain);
        if (official) return official;
    }
    return own;
}

/// 官方面板 choice 行写的是索引；自己这边写的是字符串——统一按索引读
static NSInteger DPYChoiceIndex(NSString *key, NSString *legacySecond) {
    id value = DPYPref(key);
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value integerValue];
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value caseInsensitiveCompare:legacySecond] == NSOrderedSame) {
        return 1;
    }
    return 0;
}

static NSString *DPYProtocolPref(void) {
    if (DPYChoiceIndex(@"protocol", @"responses") == 1) return @"responses";
    // 兼容旧机制：独立文本文件。文件不存在时 content 为 nil，而给 nil 发
    // caseInsensitiveCompare: 返回 0（恰好 == NSOrderedSame）——必须先判 length，否则默认值翻车
    NSString *content = [NSString stringWithContentsOfFile:kLegacyProto
                                                 encoding:NSUTF8StringEncoding
                                                    error:NULL];
    if (content.length) {
        NSString *trimmed = [content stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([trimmed caseInsensitiveCompare:@"responses"] == NSOrderedSame) return @"responses";
    }
    return @"chat";
}

/// engine: "mirror"（默认，全部走复原引擎）| "original"（chat 纯文本走原版 DFYAI）
static NSString *DPYEnginePref(void) {
    if (DPYChoiceIndex(@"engine", @"original") == 1) return @"original";
    return @"mirror";
}

// ============================================================
#pragma mark - 图片仓库（图片 ↔ 用户文本 绑定 + 落盘）
// ============================================================

@interface DPYImageStore : NSObject <DFYAIMediaSource>
@property (nonatomic, strong, nullable) NSData *pendingImage;
+ (instancetype)shared;
- (void)attachPendingImage:(NSData *)data;
- (void)discardPendingImage;
- (BOOL)hasImageForText:(NSString *)text;
- (void)resetAll;
/// 清掉绑定在指定用户文本上的图片（已压缩的旧对话不再随请求发送，图留着只占仓库）
- (NSUInteger)purgeImagesForUserTexts:(NSArray<NSString *> *)texts;
@end

@implementation DPYImageStore {
    NSMutableArray<NSDictionary *> *_index;
    BOOL _indexLoaded;
}

+ (instancetype)shared {
    static DPYImageStore *store = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        store = [[self alloc] init];
    });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _index = [NSMutableArray array];
    }
    return self;
}

- (void)attachPendingImage:(NSData *)data {
    @synchronized (self) {
        self.pendingImage = data;
    }
    if (data.length) {
        dsm_status([NSString stringWithFormat:@"图片已附加（%lu KB），等待发送",
                    (unsigned long)(data.length / 1024)]);
    }
}

- (void)discardPendingImage {
    @synchronized (self) {
        self.pendingImage = nil;
    }
}

- (void)loadIndexIfNeeded {
    if (_indexLoaded) return;
    _indexLoaded = YES;
    NSData *data = [NSData dataWithContentsOfFile:kMediaIndex];
    if (!data.length) return;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:[NSArray class]]) return;
    for (id item in (NSArray *)json) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        id text = item[@"text"];
        id file = item[@"file"];
        if ([text isKindOfClass:[NSString class]] && [file isKindOfClass:[NSString class]]) {
            [_index addObject:@{@"text": text, @"file": file, @"ts": item[@"ts"] ?: @0}];
        }
    }
}

- (void)saveIndex {
    NSData *data = [NSJSONSerialization dataWithJSONObject:_index options:0 error:NULL];
    if (data) [data writeToFile:kMediaIndex atomically:YES];
}

- (NSString *)mediaPathForFile:(NSString *)file {
    return [kMediaDir stringByAppendingPathComponent:file];
}

- (void)removeRecord:(NSDictionary *)record {
    NSString *file = record[@"file"];
    if ([file isKindOfClass:[NSString class]] && file.length) {
        [[NSFileManager defaultManager] removeItemAtPath:[self mediaPathForFile:file] error:NULL];
    }
}

- (void)rememberImage:(NSData *)data forText:(NSString *)text {
    if (!data.length || !text.length) return;
    // 单图不落盘阈值：4 MiB（正常压缩后 100–200 KB）
    if (data.length > 4 * 1024 * 1024) return;

    @synchronized (self) {
        [self loadIndexIfNeeded];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:kMediaDir withIntermediateDirectories:YES attributes:nil error:NULL];

        // 同一文本只保留最新一张
        for (NSInteger i = (NSInteger)_index.count - 1; i >= 0; i--) {
            if ([_index[(NSUInteger)i][@"text"] isEqual:text]) {
                [self removeRecord:_index[(NSUInteger)i]];
                [_index removeObjectAtIndex:(NSUInteger)i];
            }
        }

        NSString *file = [[[NSUUID UUID].UUIDString stringByAppendingString:@".img"] lowercaseString];
        if (![data writeToFile:[self mediaPathForFile:file] atomically:YES]) {
            dsm_status(@"图片落盘失败");
            return;
        }
        [_index insertObject:@{@"text": text,
                               @"file": file,
                               @"ts": @([[NSDate date] timeIntervalSince1970])}
                     atIndex:0];

        // 最多保留 4 张；总量超过 8 MiB 从最旧开始删
        while (_index.count > 4) {
            [self removeRecord:_index.lastObject];
            [_index removeLastObject];
        }
        unsigned long long total = 0;
        for (NSDictionary *record in _index) {
            NSString *path = [self mediaPathForFile:record[@"file"]];
            NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
            total += [attrs[NSFileSize] unsignedLongLongValue];
        }
        while (total > 8 * 1024 * 1024 && _index.count > 1) {
            NSDictionary *oldest = _index.lastObject;
            NSString *path = [self mediaPathForFile:oldest[@"file"]];
            total -= [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL][NSFileSize] unsignedLongLongValue];
            [self removeRecord:oldest];
            [_index removeLastObject];
        }
        [self saveIndex];
    }
}

- (NSData *)imageDataForText:(NSString *)text {
    if (!text.length) return nil;
    @synchronized (self) {
        [self loadIndexIfNeeded];
        for (NSDictionary *record in _index) {
            if (![record[@"text"] isEqual:text]) continue;
            NSData *data = [NSData dataWithContentsOfFile:[self mediaPathForFile:record[@"file"]]];
            return data.length ? data : nil;
        }
    }
    return nil;
}

- (BOOL)hasImageForText:(NSString *)text {
    if (!text.length) return NO;
    @synchronized (self) {
        [self loadIndexIfNeeded];
        for (NSDictionary *record in _index) {
            if ([record[@"text"] isEqual:text]) return YES;
        }
    }
    return NO;
}

- (void)resetAll {
    @synchronized (self) {
        [self loadIndexIfNeeded];
        for (NSDictionary *record in [_index copy]) [self removeRecord:record];
        _index = [NSMutableArray array];
        _indexLoaded = YES;
        [self saveIndex];
        self.pendingImage = nil;
    }
    dsm_status(@"图片仓库已清空（历史绑定一并移除）");
}

- (NSUInteger)purgeImagesForUserTexts:(NSArray<NSString *> *)texts {
    NSUInteger removed = 0;
    if (!texts.count) return 0;
    @synchronized (self) {
        [self loadIndexIfNeeded];
        NSSet *wanted = [NSSet setWithArray:texts];
        NSMutableArray *keep = [NSMutableArray array];
        for (NSDictionary *record in _index) {
            if ([wanted containsObject:record[@"text"]]) {
                [self removeRecord:record];
                removed++;
            } else {
                [keep addObject:record];
            }
        }
        if (removed) {
            _index = keep;
            [self saveIndex];
        }
    }
    return removed;
}

#pragma mark DFYAIMediaSource

- (NSData *)dfyai_imageDataForUserText:(NSString *)text {
    return [self imageDataForText:text];
}

- (NSData *)dfyai_takePendingImageForUserText:(NSString *)text {
    NSData *data = nil;
    @synchronized (self) {
        data = self.pendingImage;
        self.pendingImage = nil;
    }
    if (!data.length) {
        // 兼容旧的放图文件机制
        data = [NSData dataWithContentsOfFile:kLegacyImage];
        if (data.length) {
            [[NSFileManager defaultManager] removeItemAtPath:kLegacyImage error:NULL];
        }
    }
    if (data.length) {
        [self rememberImage:data forText:text];
        dsm_status([NSString stringWithFormat:@"发送图片（%lu KB）并记入历史",
                    (unsigned long)(data.length / 1024)]);
    }
    return data.length ? data : nil;
}

@end

// ============================================================
#pragma mark - 输入栏缩略图
// ============================================================

static UIView *g_inputBar = nil;
static UIImageView *g_thumbnail = nil;

static void dsm_showThumbnail(UIImage *img) {
    if (!img) return;
    UIView *host = g_inputBar.superview ?: g_inputBar;
    if (!host) return;
    if (!g_thumbnail) {
        g_thumbnail = [[UIImageView alloc] init];
        g_thumbnail.contentMode = UIViewContentModeScaleAspectFill;
        g_thumbnail.clipsToBounds = YES;
        g_thumbnail.layer.cornerRadius = 4.0;
    }
    g_thumbnail.image = img;
    if (g_inputBar) {
        CGRect barFrame = [g_inputBar convertRect:g_inputBar.bounds toView:host];
        g_thumbnail.frame = CGRectMake(barFrame.origin.x + 6.0, barFrame.origin.y - 34.0, 28.0, 28.0);
    } else {
        g_thumbnail.frame = CGRectMake(8.0, 8.0, 28.0, 28.0);
    }
    if (g_thumbnail.superview != host) [host addSubview:g_thumbnail];
}

static void dsm_hideThumbnail(void) {
    [g_thumbnail removeFromSuperview];
    g_thumbnail.image = nil;
}

// ============================================================
#pragma mark - 图片压缩（请求体上限 256 KiB，base64 后 ≈ ×1.34）
// ============================================================

static NSData *DPYResizedJPEG(UIImage *image, CGFloat maxSide, CGFloat quality) {
    CGSize size = image.size;
    CGFloat side = MAX(size.width, size.height);
    UIImage *scaled = image;
    if (side > maxSide && side > 0.0) {
        CGFloat scale = maxSide / side;
        CGSize target = CGSizeMake(floor(size.width * scale), floor(size.height * scale));
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = 1.0;
        format.opaque = YES;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
        scaled = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [image drawInRect:CGRectMake(0.0, 0.0, target.width, target.height)];
        }];
    }
    return UIImageJPEGRepresentation(scaled, quality);
}

static NSData *DPYCompressImage(UIImage *image) {
    if (!image) return nil;
    NSArray<NSNumber *> *sides = @[ @1024.0, @768.0, @512.0 ];
    NSArray<NSNumber *> *qualities = @[ @0.8, @0.65, @0.5 ];
    NSData *last = nil;
    for (NSNumber *side in sides) {
        for (NSNumber *quality in qualities) {
            NSData *data = DPYResizedJPEG(image, side.doubleValue, quality.doubleValue);
            if (!data.length) continue;
            last = data;
            if (data.length <= 150 * 1024) return data;
        }
    }
    return last;
}

// ============================================================
#pragma mark - 图片选择（PHPicker：免相册权限、全分辨率；复用粘贴按钮位）
// ============================================================
//
// build.40 及以前用 UIImagePickerController：SpringBoard 没有相册授权，实机只能拿到
// 低分辨率缩略图（压缩后普遍 ≤4 KB——「图片导入不超过 4096 字节」的头号嫌疑，模型端
// 看不清图）。PHPickerViewController 的选择器由照片库服务进程承载，回传全分辨率
// UIImage，不需要任何授权。取图/压缩每一步带尺寸日志，回传一轮日志即可判断
// 4096 问题是否仍存在、残留在哪一层。取完图把焦点还给正在编辑的输入框。

@interface DSMPickerDelegate : NSObject <PHPickerViewControllerDelegate>
@end

static __weak UIView *g_editingInput = nil;     // 正在编辑的输入视图（键盘避让）
static __weak id g_editingPanel = nil;          // 输入视图所在的 DFYChatPanel
static __weak UIView *g_pickerReturnInput = nil; // 打开相册前正在编辑的输入（归还焦点用）
static __weak id g_lastPanel = nil;             // 最近一次发消息的面板（菜单清除聊天用）
static CGFloat g_kbShift = 0.0;                 // 聊天面板当前上移量
static id g_kbObserver = nil;

@implementation DSMPickerDelegate

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    UIView *returnInput = g_pickerReturnInput;
    g_pickerReturnInput = nil;
    if (!results.count) {
        dsm_status(@"PHPicker：未选择图片");
        if (returnInput) [returnInput becomeFirstResponder];
        return;
    }
    NSItemProvider *provider = ((PHPickerResult *)results.firstObject).itemProvider;
    if (![provider hasItemConformingToTypeIdentifier:@"public.image"]) {
        dsm_status([NSString stringWithFormat:@"PHPicker：所选项不是图片（%@）",
                    provider.registeredTypeIdentifiers.firstObject ?: @"?"]);
        if (returnInput) [returnInput becomeFirstResponder];
        return;
    }
    [provider loadObjectOfClass:[UIImage class]
                completionHandler:^(id<NSItemProviderReading> _Nullable object, NSError * _Nullable error) {
        // loadObjectOfClass 的完成回调不保证主线程，回主队列再碰 UIKit
        dispatch_async(dispatch_get_main_queue(), ^{
            if (returnInput) [returnInput becomeFirstResponder];
            UIImage *image = [object isKindOfClass:[UIImage class]] ? (UIImage *)object : nil;
            if (!image) {
                dsm_status([NSString stringWithFormat:@"PHPicker 取图失败: %@",
                            error.localizedDescription ?: @"?"]);
                return;
            }
            NSData *data = DPYCompressImage(image);
            dsm_status([NSString stringWithFormat:@"PHPicker 原图 %ld×%ld scale=%.1f → 压缩 %lu bytes",
                        (long)image.size.width, (long)image.size.height,
                        image.scale, (unsigned long)data.length]);
            if (data.length) {
                [[DPYImageStore shared] attachPendingImage:data];
                dsm_showThumbnail(image);
            } else {
                dsm_status(@"图片读取或压缩失败");
            }
        });
    }];
}

@end

static void dsm_presentImagePicker(void) {
    Class hostCls = objc_getClass("DFYHost");
    id host = hostCls ? ((id (*)(id, SEL))objc_msgSend)((id)hostCls, sel_registerName("shared")) : nil;
    id window = host ? ((id (*)(id, SEL))objc_msgSend)(host, sel_registerName("window")) : nil;
    UIViewController *root = window ? ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("rootViewController")) : nil;
    if (!root) root = [UIApplication sharedApplication].keyWindow.rootViewController;
    if (!root) {
        dsm_status(@"无法找到宿主视图控制器");
        return;
    }

    static DSMPickerDelegate *delegate = nil;
    if (!delegate) delegate = [DSMPickerDelegate new];

    g_pickerReturnInput = g_editingInput;   // 记住焦点，取完图归还（原实现扰乱 firstResponder）

    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.selectionLimit = 1;
    config.filter = [PHPickerFilter imagesFilter];
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = delegate;
    [root presentViewController:picker animated:YES completion:nil];
    dsm_status(@"打开相册选择图片（PHPicker）");
}

// ============================================================
#pragma mark - 键盘避让（输入被键盘遮挡时聊天面板整体上移，收起还原）
// ============================================================

static BOOL g_kbLogged = NO;

static void dsm_kbApplyShift(CGFloat target, double duration) {
    id panel = g_editingPanel;
    if (![panel isKindOfClass:[UIView class]]) { g_kbShift = 0.0; return; }
    UIView *panelView = (UIView *)panel;
    CGFloat useTarget = MAX(0.0, target);
    if (fabs(g_kbShift - useTarget) < 0.5) return;
    g_kbShift = useTarget;
    void (^apply)(void) = ^{
        panelView.transform = useTarget > 0.0
            ? CGAffineTransformMakeTranslation(0.0, -useTarget)
            : CGAffineTransformIdentity;
    };
    if (duration > 0.01) {
        [UIView animateWithDuration:duration delay:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut
                         animations:apply completion:nil];
    } else {
        apply();
    }
}

static void dsm_kbWillChangeFrame(NSNotification *note) {
    @try {
        if (![g_editingPanel isKindOfClass:[UIView class]]) return;   // 没有焦点输入就不动面板
        NSValue *endValue = note.userInfo[UIKeyboardFrameEndUserInfoKey];
        if (![endValue isKindOfClass:[NSValue class]]) return;
        CGRect kbFrame = [endValue CGRectValue];
        if (kbFrame.size.height <= 0.0) {
            dsm_kbApplyShift(0.0, 0.25);   // 键盘收起 / 外接键盘
            return;
        }
        UIView *input = g_editingInput;
        if (!input || !input.window) return;
        // 输入框当前窗口坐标（含已上移）；目标上移量按未位移基线换算，避免叠加位移
        CGRect inputFrame = [input convertRect:input.bounds toView:nil];
        CGFloat overlap = CGRectGetMaxY(inputFrame) + 8.0 - CGRectGetMinY(kbFrame);
        CGFloat target = MAX(0.0, g_kbShift + overlap);
        dsm_kbApplyShift(target, 0.25);
        if (!g_kbLogged) {
            g_kbLogged = YES;
            dsm_status([NSString stringWithFormat:@"键盘避让：面板上移 %.0f pt（输入框底 %.0f，键盘顶 %.0f）",
                        target, CGRectGetMaxY(inputFrame), CGRectGetMinY(kbFrame)]);
        }
    } @catch (NSException *e) {
        dsm_status([NSString stringWithFormat:@"键盘避让异常: %@", e]);
    }
}

static IMP dsm_orig_textDidBegin = NULL;

static void dsm_hooked_textDidBegin(id self, SEL _cmd, id textView) {
    ((void (*)(id, SEL, id))dsm_orig_textDidBegin)(self, _cmd, textView);
    if ([textView isKindOfClass:[UIView class]]) {
        g_editingInput = (UIView *)textView;
        g_editingPanel = self;
        // 上移量由键盘事件（UIKeyboardWillChangeFrame）统一计算，这里只记焦点
    }
}

static IMP dsm_orig_textDidEnd = NULL;

static void dsm_hooked_textDidEnd(id self, SEL _cmd, id textView) {
    ((void (*)(id, SEL, id))dsm_orig_textDidEnd)(self, _cmd, textView);
    if (g_editingInput == (UIView *)textView) {
        g_editingInput = nil;
        // 复位交给键盘收起事件（高度=0 分支）；焦点换到别的输入时会再次触发 begin
    }
}

// ============================================================
#pragma mark - 发送气泡缩略图（带图消息在官方发送气泡右下角挂小图）
// ============================================================
//
// 官方发送气泡（dfySentBubble = DFYChatSurface + UITextView）只显示文本；
// 历史视图（dfy_renderHistory）也是纯文本拼接，没有 cell 可 hook。
// 这里在气泡内右下角加 UIImageView（tag 标记，不碰官方布局），位置随
// dfy_layoutChatContents 钩子对齐；无图消息自动移除。

static NSInteger const kSentThumbTag = 0xDAFE1;

static void dsm_setSentThumb(id panel, NSData *imgData) {
    id bubble = ((id (*)(id, SEL))objc_msgSend)(panel, sel_registerName("dfySentBubble"));
    if (![bubble isKindOfClass:[UIView class]]) return;
    UIView *surface = (UIView *)bubble;
    UIView *old = [surface viewWithTag:kSentThumbTag];
    if (!imgData.length) {
        [old removeFromSuperview];
        return;
    }
    UIImage *img = [UIImage imageWithData:imgData];
    if (!img) {
        [old removeFromSuperview];
        return;
    }
    UIImageView *thumb = [old isKindOfClass:[UIImageView class]] ? (UIImageView *)old : nil;
    if (!thumb) {
        thumb = [[UIImageView alloc] init];
        thumb.tag = kSentThumbTag;
        thumb.contentMode = UIViewContentModeScaleAspectFill;
        thumb.clipsToBounds = YES;
        thumb.layer.cornerRadius = 6.0;
        thumb.userInteractionEnabled = NO;
        [surface addSubview:thumb];
    }
    thumb.image = img;
    thumb.frame = CGRectMake(MAX(6.0, surface.bounds.size.width - 46.0),
                            MAX(6.0, surface.bounds.size.height - 46.0), 40.0, 40.0);
    thumb.hidden = surface.bounds.size.width > 0.0 ? NO : YES;
    DPYDiagLine(@"sent thumb: 已挂到发送气泡");
}

static IMP dsm_orig_layoutChatContents = NULL;

static void dsm_hooked_layoutChatContents(id self, SEL _cmd) {
    ((void (*)(id, SEL))dsm_orig_layoutChatContents)(self, _cmd);
    @try {
        id bubble = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("dfySentBubble"));
        if (![bubble isKindOfClass:[UIView class]]) return;
        UIView *surface = (UIView *)bubble;
        UIView *thumb = [surface viewWithTag:kSentThumbTag];
        if (![thumb isKindOfClass:[UIImageView class]]) return;
        if (surface.hidden || surface.bounds.size.width <= 0.0) {
            thumb.hidden = YES;
            return;
        }
        thumb.hidden = NO;
        thumb.frame = CGRectMake(MAX(6.0, surface.bounds.size.width - 46.0),
                                MAX(6.0, surface.bounds.size.height - 46.0), 40.0, 40.0);
    } @catch (NSException *e) {
        DPYDiagLine([NSString stringWithFormat:@"thumb layout exception: %@", e]);
    }
}

static IMP dsm_orig_renderHistory = NULL;

/// 历史文本图片标记：dfy_renderHistory 把面板历史拼成纯文本贴给 dfyReply，
/// 官方后跑，再把带图用户消息的原文后面补一个 📷（从后往前插，不位移更早位置）。
static void dsm_hooked_renderHistory(id self, SEL _cmd) {
    ((void (*)(id, SEL))dsm_orig_renderHistory)(self, _cmd);
    @try {
        id msgs = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("messages"));
        if (![msgs isKindOfClass:[NSArray class]] || ![(NSArray *)msgs count]) return;
        id replyView = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("dfyReply"));
        if (![replyView isKindOfClass:[UIView class]] ||
            ![replyView respondsToSelector:@selector(text)]) return;
        NSString *text = ((NSString *(*)(id, SEL))objc_msgSend)(replyView, sel_registerName("text"));
        if (![text isKindOfClass:[NSString class]] || !text.length) return;
        NSMutableString *marked = [text mutableCopy];
        NSUInteger markedCount = 0;
        for (NSInteger i = (NSInteger)[(NSArray *)msgs count] - 1; i >= 0; i--) {
            id item = ((NSArray *)msgs)[(NSUInteger)i];
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            if (![((NSDictionary *)item)[@"role"] isEqual:@"user"]) continue;
            id content = ((NSDictionary *)item)[@"content"];
            if (![content isKindOfClass:[NSString class]] || ![(NSString *)content length]) continue;
            if (![[DPYImageStore shared] hasImageForText:(NSString *)content]) continue;
            NSRange found = [marked rangeOfString:(NSString *)content options:NSBackwardsSearch];
            if (found.location == NSNotFound) continue;
            [marked insertString:@" 📷" atIndex:NSMaxRange(found)];
            markedCount++;
            if (markedCount >= 4) break;   // 图片仓库本身最多保留 4 张
        }
        if (markedCount) {
            ((void (*)(id, SEL, id))objc_msgSend)(replyView, sel_registerName("setText:"), marked);
            DPYDiagLine([NSString stringWithFormat:@"history marks: %lu 条带图用户消息",
                         (unsigned long)markedCount]);
        }
    } @catch (NSException *e) {
        DPYDiagLine([NSString stringWithFormat:@"history mark exception: %@", e]);
    }
}

// ============================================================
#pragma mark - 聊天记录持久化（落盘 + 注销后续接 + 菜单清除）
// ============================================================
//
// 官方面板历史是内存态（SpringBoard 重启即失）。取图绑定已按用户文本落盘
// （DPYImageStore），这里把面板 messages（role/content 纯文本）同样落盘：
// 每次收发后保存；面板初始化且历史为空时回灌（续接）；长按菜单一键清除
// （连同图片绑定，避免老文本再次触发历史图回填）。

// ------------------------------------------------------------
// 去重与存档（build.43 定案）：
//   · 实机证据：官方记忆回灌 + 本地存档回灌会双份叠加（4 条变 8 条），且瞬时空面板
//     会用 0 条覆盖存档——「打开对话后历史被抹掉」的真凶。
//   · 对策：chat.json 是唯一事实源、只增不删（grow-only）；面板 init 一律以存档重建；
//     保存与发送前先去重（相邻重复 + 整块对折 A+A→A）。
// ------------------------------------------------------------

static NSArray<NSDictionary *> *DPYValidPairs(NSArray *items) {
    NSMutableArray *out = [NSMutableArray array];
    for (id item in items) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *role = ((NSDictionary *)item)[@"role"];
        NSString *content = ((NSDictionary *)item)[@"content"];
        if (![role isKindOfClass:[NSString class]] || ![content isKindOfClass:[NSString class]]) continue;
        if (![(NSString *)role isEqualToString:@"user"] &&
            ![(NSString *)role isEqualToString:@"assistant"]) continue;
        if (![(NSString *)content length] || [(NSString *)content length] > 32768) continue;   // 批次 2.1：对齐引擎 kDFYAIMaxTextLength
        [out addObject:@{@"role": role, @"content": content}];
    }
    return out;
}

static NSString *DPYPairKey(NSDictionary *p) {
    return [NSString stringWithFormat:@"%@|%@", p[@"role"], p[@"content"]];
}

/// 按键（role+content）首次出现去重。
/// build.44 实锤：官方记忆在每次卡片打开时把旧对话**追加回面板尾部**（非相邻、散落重复，
/// [A16][B12] 且 B⊂A），相邻合并与整块对折都抓不住——只有键集去重能治。
/// 副作用：完全同文的两轮对话只保留首轮进请求/存档（对模型语义无损）。
static NSArray<NSDictionary *> *DPYDedupePairs(NSArray *pairs) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSDictionary *p in pairs) {
        NSString *key = DPYPairKey(p);
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [out addObject:p];
    }
    return out;
}

/// 读 chat.json（唯一事实源，读时去重防御）
static NSArray<NSDictionary *> *DPYChatArchiveLoad(void) {
    NSData *data = [NSData dataWithContentsOfFile:kChatSavePath];
    if (!data.length) return @[];
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:[NSArray class]]) return @[];
    return DPYDedupePairs(DPYValidPairs((NSArray *)json));
}

/// 只增不删合并：existing + 面板里存档没有的条目，尾部 cap 500
static NSArray<NSDictionary *> *DPYChatArchiveMerge(NSArray *existing, NSArray *panelPairs) {
    NSMutableArray *canonical = [existing mutableCopy];
    NSMutableSet *keys = [NSMutableSet set];
    for (NSDictionary *p in existing) [keys addObject:DPYPairKey(p)];
    for (NSDictionary *p in panelPairs) {
        NSString *key = DPYPairKey(p);
        if ([keys containsObject:key]) continue;
        [keys addObject:key];
        [canonical addObject:p];
    }
    NSUInteger overflow = canonical.count > 500 ? canonical.count - 500 : 0;
    if (overflow) [canonical removeObjectsInRange:NSMakeRange(0, overflow)];
    return canonical;
}

static void dsm_chatWrite(NSArray<NSDictionary *> *canonical) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:canonical options:0 error:NULL];
    if (data) [data writeToFile:kChatSavePath atomically:YES];
    NSMutableString *readable = [NSMutableString string];
    for (NSDictionary *p in canonical) {
        [readable appendFormat:@"%@：%@\n\n",
            [(NSString *)p[@"role"] isEqualToString:@"user"] ? @"我" : @"AI", p[@"content"]];
    }
    if (readable.length) {
        [readable writeToFile:kChatTextPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
}

static void dsm_chatSave(id panel) {
    @try {
        id msgs = panel ? ((id (*)(id, SEL))objc_msgSend)(panel, sel_registerName("messages")) : nil;
        if (![msgs isKindOfClass:[NSArray class]]) return;
        NSArray *panelPairs = DPYDedupePairs(DPYValidPairs((NSArray *)msgs));
        NSArray *existing = DPYChatArchiveLoad();
        NSArray *canonical = DPYChatArchiveMerge(existing, panelPairs);
        dsm_chatWrite(canonical);
        // 面板与存档不一致（官方记忆反复追加旧对话/含散落重复）时，以存档为准原地重建面板，
        // 显示与后续发送同步干净（build.44 定案：面板只是存档的一个视图）
        NSMutableArray *marr = [msgs isKindOfClass:[NSMutableArray class]] ? (NSMutableArray *)msgs : nil;
        if (marr && marr.count != canonical.count) {
            [marr removeAllObjects];
            [marr addObjectsFromArray:canonical];
            dsm_status([NSString stringWithFormat:@"chat dedupe: %lu → %lu（面板对齐存档）",
                        (unsigned long)marr.count, (unsigned long)canonical.count]);
        }
        dsm_status([NSString stringWithFormat:@"chat save: %lu 条（存档 %lu 条）",
                    (unsigned long)panelPairs.count, (unsigned long)canonical.count]);
    } @catch (NSException *e) {
        dsm_status([NSString stringWithFormat:@"chat save exception: %@", e]);
    }
}

static IMP dsm_orig_panelInit = NULL;

static id dsm_hooked_panelInit(id self, SEL _cmd, CGRect frame) {
    self = ((id (*)(id, SEL, CGRect))dsm_orig_panelInit)(self, _cmd, frame);
    @try {
        // ① 固定 dfyIdentity = 官方 providerIdentity：官方 init/sendMessage 在 identity 不匹配时
        //    会整段清空 messages 并写空记忆——「打开对话后历史被抹掉」的另一半元凶
        //    （providerIdentity 是实例方法，必须走 shared 单例，build.43 曾发到类上炸掉整个重建）
        Class aiCls = objc_getClass("DFYAI");
        id aiShared = aiCls ? ((id (*)(id, SEL))objc_msgSend)((id)aiCls, sel_registerName("shared")) : nil;
        id provider = aiShared ? ((id (*)(id, SEL))objc_msgSend)(aiShared, sel_registerName("providerIdentity")) : nil;
        if ([provider isKindOfClass:[NSString class]] &&
            [self respondsToSelector:sel_registerName("dfyIdentity")] &&
            [self respondsToSelector:sel_registerName("setDfyIdentity:")]) {
            id cur = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("dfyIdentity"));
            if (![cur isEqual:provider]) {
                ((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("setDfyIdentity:"), provider);
            }
        }
        // ② 以 chat.json 为唯一事实源重建：官方记忆回灌可能为空/重复/与存档不一致，一律覆盖
        id msgs = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("messages"));
        if ([msgs isKindOfClass:[NSMutableArray class]]) {
            NSArray *canonical = DPYChatArchiveLoad();
            [(NSMutableArray *)msgs removeAllObjects];
            [(NSMutableArray *)msgs addObjectsFromArray:canonical];
            if (canonical.count) {
                dsm_status([NSString stringWithFormat:@"chat restore: %lu 条（本地存档重建）",
                            (unsigned long)canonical.count]);
            }
        } else if ([msgs isKindOfClass:[NSArray class]]) {
            dsm_status(@"chat restore: 面板历史不可变，续接跳过");
        }
    } @catch (NSException *e) {
        dsm_status([NSString stringWithFormat:@"chat restore exception: %@", e]);
    }
    return self;
}

// ============================================================
#pragma mark - 选项 JSON 解析 / 回复清洗
// ============================================================

static NSDictionary *g_pendingOptions = nil;       // {message?, options:[...]}，引擎侧剥离后暂存
static __weak DPYOptionBubbleView *g_optionsView = nil; // 由宿主视图持有，面板关闭即自然释放
static NSUInteger g_optionsToken = 0;              // 防止延迟渲染把过期选项贴回来

static NSString *DPYStripOptionsJSON(NSString *text) {
    if (!text.length) return text ?: @"";
    NSString *message = text;

    // 去掉 ```...``` 代码块
    NSRange fence = [message rangeOfString:@"```"];
    while (fence.location != NSNotFound) {
        NSRange close = [message rangeOfString:@"```"
                                       options:0
                                         range:NSMakeRange(NSMaxRange(fence), message.length - NSMaxRange(fence))];
        if (close.location == NSNotFound) break;
        message = [message stringByReplacingCharactersInRange:NSMakeRange(fence.location, NSMaxRange(close) - fence.location)
                                                    withString:@""];
        fence = [message rangeOfString:@"```"];
    }
    // 去掉 { ... } 对象
    NSRange open = [message rangeOfString:@"{"];
    NSRange lastClose = [message rangeOfString:@"}" options:NSBackwardsSearch];
    if (open.location != NSNotFound && lastClose.location != NSNotFound && lastClose.location > open.location) {
        message = [message stringByReplacingCharactersInRange:NSMakeRange(open.location, lastClose.location - open.location + 1)
                                                    withString:@""];
    }
    return [message stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/// 兼容纯 JSON / ```json``` 代码块 / 文本里夹 JSON 三种形式。
static NSDictionary *DPYParseOptionsJSON(NSString *text) {
    if (!text.length) return nil;

    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    [candidates addObject:text];

    NSRange fence = [text rangeOfString:@"```"];
    while (fence.location != NSNotFound) {
        NSRange close = [text rangeOfString:@"```"
                                    options:0
                                      range:NSMakeRange(NSMaxRange(fence), text.length - NSMaxRange(fence))];
        if (close.location == NSNotFound) break;
        NSString *inner = [text substringWithRange:NSMakeRange(NSMaxRange(fence), close.location - NSMaxRange(fence))];
        inner = [inner stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([inner hasPrefix:@"json"]) inner = [inner substringFromIndex:4];
        [candidates addObject:[inner stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]];
        fence = [text rangeOfString:@"```" options:0 range:NSMakeRange(NSMaxRange(close), text.length - NSMaxRange(close))];
    }

    NSRange open = [text rangeOfString:@"{"];
    NSRange lastClose = [text rangeOfString:@"}" options:NSBackwardsSearch];
    if (open.location != NSNotFound && lastClose.location != NSNotFound && lastClose.location > open.location) {
        [candidates addObject:[text substringWithRange:NSMakeRange(open.location, lastClose.location - open.location + 1)]];
    }

    for (NSString *candidate in candidates) {
        NSData *cd = [candidate length] ? [candidate dataUsingEncoding:NSUTF8StringEncoding] : nil;
        if (!cd.length) continue;
        id json = [NSJSONSerialization JSONObjectWithData:cd
                                                  options:0
                                                    error:NULL];
        if ([json isKindOfClass:[NSDictionary class]] &&
            [((NSDictionary *)json)[@"options"] isKindOfClass:[NSArray class]] &&
            [((NSDictionary *)json)[@"options"] count]) {
            return json;
        }
    }
    return nil;
}

/// 引擎返回前调用：识别 options JSON → 剥离并暂存，历史里只留干净文本。
static NSString *DPYProcessReplyText(NSString *text) {
    if (![text isKindOfClass:[NSString class]]) return text;
    NSDictionary *json = DPYParseOptionsJSON(text);
    if (!json) {
        g_pendingOptions = nil;
        return text;
    }
    id message = json[@"message"];
    NSString *clean = [message isKindOfClass:[NSString class]] && [message length]
        ? message
        : DPYStripOptionsJSON(text);
    g_pendingOptions = json;
    dsm_status([NSString stringWithFormat:@"options: %lu 项（已从正文剥离）",
                (unsigned long)[json[@"options"] count]]);
    return clean.length ? clean : @"（请选择）";
}

// ============================================================
#pragma mark - 选项气泡渲染
// ============================================================

static void DPYRemoveOptions(void) {
    g_optionsToken++;
    [g_optionsView removeFromSuperview];
    g_optionsView = nil;
    g_pendingOptions = nil;
}

static void DPYRenderOptions(id panel, NSArray *options) {
    [g_optionsView removeFromSuperview];
    g_optionsView = nil;

    if (![panel isKindOfClass:[UIView class]] || !options.count) return;

    DPYOptionBubbleView *bubble = [[DPYOptionBubbleView alloc] initWithOptions:options];
    __weak id weakPanel = panel;
    bubble.onSelect = ^(NSString *label) {
        DPYRemoveOptions();
        id strongPanel = weakPanel;
        if (strongPanel) {
            // label = 用户可见中文原文（用户拍板：选项输入保持原文，不发机器 value）
            dsm_status([NSString stringWithFormat:@"选项点击 → sendMessage:%@", label]);
            ((void (*)(id, SEL, id))objc_msgSend)(strongPanel, sel_registerName("sendMessage:"), label);
        }
    };

    // host 用 panel 本身（不是气泡的 superview），避免内部 stack/card 裁剪。
    UIView *host = (UIView *)panel;
    UIView *chatBubble = nil;
    UIView *sentBubble = nil;
    if ([panel respondsToSelector:sel_registerName("dfyChatBubble")]) {
        id candidate = ((id (*)(id, SEL))objc_msgSend)(panel, sel_registerName("dfyChatBubble"));
        if ([candidate isKindOfClass:[UIView class]] && !((UIView *)candidate).hidden) {
            chatBubble = (UIView *)candidate;
        }
    }
    if (!chatBubble && [panel respondsToSelector:sel_registerName("dfySentBubble")]) {
        id candidate = ((id (*)(id, SEL))objc_msgSend)(panel, sel_registerName("dfySentBubble"));
        if ([candidate isKindOfClass:[UIView class]] && !((UIView *)candidate).hidden) {
            sentBubble = (UIView *)candidate;
        }
    }

    CGRect hostBounds = host.bounds;
    CGSize size = bubble.bounds.size;

    // 有气泡 → 贴气泡下方；没有（普通聊天/历史文本模式）→ 回到 v0.1 的左侧固定位，
    // 不再贴屏幕底（用户反馈：0.2.0 变成屏幕底部是回退）。
    CGFloat x = 20.0;
    CGFloat y = 120.0;
    UIView *anchor = chatBubble ?: sentBubble;
    if (anchor) {
        CGRect frame = [anchor convertRect:anchor.bounds toView:host];
        x = frame.origin.x;
        y = CGRectGetMaxY(frame) + 6.0;
    }

    // 不允许遮住输入框：底部上限取输入框 top - 6。
    CGFloat limitY = CGRectGetMaxY(hostBounds) - 8.0;
    if ([panel respondsToSelector:sel_registerName("field")]) {
        id field = ((id (*)(id, SEL))objc_msgSend)(panel, sel_registerName("field"));
        if ([field isKindOfClass:[UIView class]]) {
            CGRect fieldFrame = [(UIView *)field convertRect:((UIView *)field).bounds toView:host];
            if (fieldFrame.size.height > 0.0) {
                limitY = MIN(limitY, CGRectGetMinY(fieldFrame) - 6.0);
            }
        }
    }
    if (y + size.height > limitY) {
        y = MAX(8.0, limitY - size.height);
    }

    CGFloat maxX = CGRectGetMaxX(hostBounds) - size.width - 8.0;
    if (maxX < 8.0) maxX = 8.0;
    if (x > maxX) x = maxX;
    if (x < 8.0) x = 8.0;
    CGFloat maxY = CGRectGetMaxY(hostBounds) - size.height - 8.0;
    if (maxY < 8.0) maxY = 8.0;
    if (y > maxY) y = maxY;
    if (y < 8.0) y = 8.0;

    bubble.frame = CGRectMake(x, y, size.width, size.height);
    [host addSubview:bubble];
    g_optionsView = bubble;
}

// ============================================================
#pragma mark - 上下文窗口 + 记忆压缩（原版只有末 12 条 = 6 轮；窗口外旧对话压成摘要前缀）
// ============================================================
//
// 原版 DFYAI::request:history:complete: 写死只带末 12 条历史（6 轮）。
// 复原引擎已开放 maxHistoryItems（0=不限）与 memoryPrefix（{role,content} 摘要前缀）。
// 本节：
//   · ctxRounds pref：随请求携带的轮数，0 = 不截尾；设置面板「记忆与上下文」节可填
//   · 自动压缩：窗口外旧消息 ≥ 上次压缩后新增「压缩触发条数」条（默认 6，0 = 只手动）时，
//     后台调 AI 生成要点摘要，缓存 .dafeiyupetai.memory.json {summary, srcCount, updatedAt}；
//     请求组装时作为 system 前缀注入，让旧对话以要点形式继续生效
//   · compressRules pref：用户追加给压缩模型的额外要求（设置面板可填，留空用默认）
//   · 桌宠菜单可手动触发压缩 / 打开聊天记录管理视图（压缩开关与参数已归设置面板）

/// 整数偏好：NSNumber 直取；NSString 必须整串是整数才算（官方文字页对非官方键不校验，
/// build.68 实机曾把汉字存进「上下文轮数」）；其余回落默认值
static NSInteger DPYIntPref(NSString *key, NSInteger fallback) {
    id value = DPYPref(key);
    if ([value isKindOfClass:[NSNumber class]]) return [value integerValue];
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
        NSScanner *scanner = [NSScanner scannerWithString:(NSString *)value];
        long long v = 0;
        if ([scanner scanLongLong:&v] && scanner.isAtEnd) return (NSInteger)v;
    }
    return fallback;
}

static NSInteger DPYCtxRoundsPref(void) {
    return DPYIntPref(@"ctxRounds", 6);   // 默认对齐原版；0 = 不截尾
}

static BOOL DPYAutoCompressOn(void) {
    id value = DPYPref(@"autoCompress");
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value boolValue];
    if ([value isKindOfClass:[NSString class]]) return ![(NSString *)value isEqualToString:@"0"];
    return YES;   // 默认开
}

static NSDictionary *DPYMemoryLoad(void) {
    NSData *data = [NSData dataWithContentsOfFile:kMemoryPath];
    if (!data.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [json isKindOfClass:[NSDictionary class]] ? (NSDictionary *)json : nil;
}

static BOOL DPYMemorySave(NSString *summary, NSInteger srcCount) {
    @try {
        // updatedAt 必须是 JSON 合法类型：build.44 曾写 [NSDate date] → NSJSONSerialization
        // 在主线程抛异常 → SIGABRT → 安全模式（.ips 实锤），严禁塞非 property-list 对象
        NSDictionary *dict = @{@"summary": summary ?: @"",
                               @"srcCount": @(srcCount),
                               @"updatedAt": @([NSDate date].timeIntervalSince1970)};
        NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:NULL];
        return data ? [data writeToFile:kMemoryPath atomically:YES] : NO;
    } @catch (NSException *e) {
        dsm_status([NSString stringWithFormat:@"memory save exception: %@", e]);
        return NO;
    }
}

/// 把旧消息压成要点文本（限长：单条 400 字、总量 6000 字、最多 120 条）
static NSString *DPYMemoryTranscript(NSArray<NSDictionary *> *older) {
    NSMutableString *out = [NSMutableString string];
    NSUInteger count = MIN(older.count, (NSUInteger)120);
    for (NSUInteger i = older.count - count; i < older.count; i++) {
        NSDictionary *item = older[i];
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *role = ((NSDictionary *)item)[@"role"];
        NSString *content = ((NSDictionary *)item)[@"content"];
        if (![role isKindOfClass:[NSString class]] || ![content isKindOfClass:[NSString class]]) continue;
        NSString *who = [role isEqualToString:@"user"] ? @"主人" : @"桌宠";
        NSString *body = [(NSString *)content length] > 400
            ? [((NSString *)content) substringToIndex:400] : (NSString *)content;
        [out appendFormat:@"%@：%@\n", who, body];
        if (out.length > 6000) break;
    }
    return out;
}

/// 整会话重置：存档 / 人读导出 / 摘要 / 图片仓库 / 面板内存历史。
/// 三条清空路径统一走这里——桌宠菜单「清除聊天记录与图片」、聊天记录视图「清空」、
/// 官方聊天面板「···」→「新对话」（build.68 实机：官方新对话只清面板内存，旧摘要被新会话
/// 继承、旧图片一直留在仓库）。
static void DPYResetSession(NSString *reason) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:kChatSavePath error:NULL];
    [fm removeItemAtPath:kChatTextPath error:NULL];
    [fm removeItemAtPath:kMemoryPath error:NULL];
    [[DPYImageStore shared] resetAll];
    id panel = g_lastPanel;
    if (panel) {
        id msgs = ((id (*)(id, SEL))objc_msgSend)(panel, sel_registerName("messages"));
        if ([msgs isKindOfClass:[NSMutableArray class]]) [msgs removeAllObjects];
        if ([(id)panel respondsToSelector:sel_registerName("dfy_renderHistory")]) {
            ((void (*)(id, SEL))objc_msgSend)(panel, sel_registerName("dfy_renderHistory"));
        }
    }
    dsm_status([NSString stringWithFormat:@"会话已重置（%@）：存档 / 摘要 / 图片绑定", reason]);
}

static BOOL g_memCompressing = NO;

static NSInteger DPYCompressThreshold(void) {
    return DPYIntPref(@"compressThreshold", 6);   // 用户 2026-12-19：触发条数可自行填写；0 = 不自动压缩（只手动）
}

/// 上下文上限（Token）：0 或留空 = 不限（仍受轮数与压缩控制）；非整数值按 DPYIntPref 回落 0
static NSInteger DPYCtxTokensPref(void) {
    return DPYIntPref(@"ctxTokens", 0);
}

/// 粗估 token：CJK 类字符按 1、其余按 1/4。只做上限裁剪，不追求精确分词
static NSUInteger DPYEstimateTokens(NSString *text) {
    if (!text.length) return 0;
    NSUInteger cjk = 0, other = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        if ([text characterAtIndex:i] >= 0x2E80) cjk++; else other++;
    }
    return cjk + (other + 3) / 4;
}

static NSString *_Nullable DPYCompressRules(void) {
    id value = DPYPref(@"compressRules");
    if (![value isKindOfClass:[NSString class]]) return nil;
    NSString *trimmed = [(NSString *)value stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return trimmed.length ? trimmed : nil;
}

static void DPYCompressMemory(NSArray<NSDictionary *> *older, BOOL manual) {
    if (g_memCompressing) {
        if (manual) dsm_status(@"记忆压缩：已有一次压缩在进行，请稍候");
        return;
    }
    NSString *transcript = DPYMemoryTranscript(older);
    if (transcript.length < 10) {
        if (manual) dsm_status(@"记忆压缩：窗口外没有可压缩的对话");
        return;
    }
    g_memCompressing = YES;
    NSString *rules = DPYCompressRules();
    dsm_status([NSString stringWithFormat:@"记忆压缩：开始（%lu 条旧对话%@）",
                (unsigned long)older.count, rules ? @"，含自定义规则" : @""]);
    NSString *prompt = [NSString stringWithFormat:
        @"把以下与桌宠的早期对话压缩成简洁的中文要点备忘，保留：人名、称呼、主人的偏好与习惯、"
        "约定或承诺、未完成的话题。控制在 300 字内，用「- 」列表。"
        "直接输出要点正文，不要输出 JSON 选项，不要寒暄：\n\n%@", transcript];
    if (rules) {
        prompt = [prompt stringByAppendingFormat:@"\n\n主人补充的压缩规则（与上面冲突时以主人的为准）：\n%@", rules];
    }

    DFYAICompat *ai = [[DFYAICompat alloc] init];
    ai.protocolOverride = DPYProtocolPref();
    ai.maxHistoryItems = 0;
    ai.memoryPrefix = nil;
    ai.mediaSource = nil;
    [ai request:prompt history:nil complete:^(id content, NSError *error) {
        g_memCompressing = NO;
        if (error) {
            dsm_status([NSString stringWithFormat:@"记忆压缩失败: %@", error.localizedDescription ?: @"?"]);
            return;
        }
        NSString *summary = [content isKindOfClass:[NSString class]] ? DPYProcessReplyText(content) : nil;
        if (!summary.length) {
            dsm_status(@"记忆压缩失败: 摘要为空");
            return;
        }
        NSInteger srcCount = (NSInteger)older.count;
        DPYMemorySave(summary, srcCount);
        // 已压缩的旧对话从此不随请求发送 → 绑定在它们上面的图片一并清掉
        NSMutableArray<NSString *> *oldTexts = [NSMutableArray array];
        for (NSDictionary *item in older) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            if ([item[@"role"] isEqual:@"user"] && [item[@"content"] isKindOfClass:[NSString class]]) {
                [oldTexts addObject:item[@"content"]];
            }
        }
        NSUInteger purged = [[DPYImageStore shared] purgeImagesForUserTexts:oldTexts];
        if (purged) {
            dsm_status([NSString stringWithFormat:@"压缩对应图片已清理：%lu 张", (unsigned long)purged]);
        }
        NSString *preview = summary.length > 40 ? [summary substringToIndex:40] : summary;
        dsm_status([NSString stringWithFormat:@"记忆压缩完成：%ld 条旧对话 → 摘要 %lu 字（下次请求生效）「%@…」",
                    (long)srcCount, (unsigned long)summary.length, preview]);
    }];
}

/// 请求组装前调用：按记忆压缩进度裁掉已压缩旧对话 + 按窗口截尾，返回「本次实际发送」的历史。
/// 裁剪全部在此完成：引擎侧 maxHistoryItems 置 0，不再二次截断。
/// 同时设置 ai.memoryPrefix（摘要前缀），并按需触发自动压缩（窗口外未压缩条数 ≥ 压缩触发条数）。
///
/// build.46 定案：build.45 只是把摘要加进了 system 前缀，被压缩的原始对话依旧整段发给
/// 模型（token 双倍浪费）；srcCount 表示「存档前 srcCount 条已进摘要」，这些条目从此舍弃。
static NSArray<NSDictionary *> *DPYApplyContextPolicy(DFYAICompat *ai, NSArray *historyItems) {
    NSInteger rounds = DPYCtxRoundsPref();
    NSUInteger window = rounds <= 0 ? 0 : (NSUInteger)rounds * 2;   // 0 = 全部（不截尾）
    ai.maxHistoryItems = 0;   // 裁剪由本函数全权负责，引擎不再按条数截断

    NSDictionary *mem = DPYMemoryLoad();
    NSString *summary = [mem isKindOfClass:[NSDictionary class]] ? mem[@"summary"] : nil;
    if ([summary isKindOfClass:[NSString class]] && summary.length) {
        ai.memoryPrefix = @[@{@"role": @"system",
                              @"content": [NSString stringWithFormat:
                                           @"[早期对话记忆摘要，仅供参考]\n%@", (NSString *)summary]}];
    } else {
        ai.memoryPrefix = nil;
    }

    NSArray *items = [historyItems isKindOfClass:[NSArray class]] ? (NSArray *)historyItems : @[];
    NSInteger srcCount = [mem isKindOfClass:[NSDictionary class]]
        ? [(NSNumber *)mem[@"srcCount"] integerValue] : 0;
    // ① 舍弃已压缩部分（srcCount 越界时按 0 处理，宁可多发不误删）
    NSUInteger start = (srcCount > 0 && (NSUInteger)srcCount < items.count) ? (NSUInteger)srcCount : 0;
    // ② 窗口截尾（ctxRounds=0 表示不截尾）
    if (window > 0 && items.count - start > window) start = items.count - window;
    NSArray *send = start ? [items subarrayWithRange:NSMakeRange(start, items.count - start)] : items;
    if (start != 0) {
        dsm_status([NSString stringWithFormat:
                    @"ctx trim: 存档 %lu 条 → 发送 %lu 条（已压缩舍弃 %ld，窗口 %@）",
                    (unsigned long)items.count, (unsigned long)send.count, (long)srcCount,
                    window ? [NSString stringWithFormat:@"%ld 轮", (long)rounds] : @"不限"]);
    }

    // ③b 上下文上限（Token）：超出后从最旧开始再裁（都是已入档的内容，安全；至少保最新一条）。
    // 每条代价只算一次，从最新往旧累计，第一个超限的旧条目起全部舍弃。
    NSInteger tokenCap = DPYCtxTokensPref();
    if (tokenCap > 0 && send.count > 1) {
        NSMutableArray<NSNumber *> *costs = [NSMutableArray arrayWithCapacity:send.count];
        for (NSDictionary *item in send) {
            NSString *body = [item isKindOfClass:[NSDictionary class]] &&
                             [item[@"content"] isKindOfClass:[NSString class]]
                ? (NSString *)item[@"content"] : @"";
            [costs addObject:@(DPYEstimateTokens(body))];
        }
        NSUInteger first = send.count;      // 保留后缀的起点
        unsigned long long acc = 0;
        for (NSUInteger i = send.count; i > 0; i--) {
            unsigned long long c = [costs[i - 1] unsignedLongLongValue];
            if (acc + c > (unsigned long long)tokenCap && first < send.count) break;
            acc += c;
            first = i - 1;
        }
        if (first > 0) {
            dsm_status([NSString stringWithFormat:
                        @"ctx token trim: 上限 %ld → 按估算再裁最旧 %lu 条（余约 %llu token）",
                        (long)tokenCap, (unsigned long)first, acc]);
            send = [send subarrayWithRange:NSMakeRange(first, send.count - first)];
        }
    }

    // ③ 自动压缩：窗口外且未压缩条数 ≥ 压缩触发条数（默认 6，0 = 不自动）才触发
    NSInteger threshold = DPYCompressThreshold();
    if (DPYAutoCompressOn() && threshold > 0 && window > 0 && items.count > window) {
        NSArray *older = [items subarrayWithRange:NSMakeRange(0, items.count - window)];
        if ((NSInteger)older.count >= srcCount + threshold) {
            DPYCompressMemory(older, NO);
        }
    }
    return send;
}

// ============================================================
#pragma mark - 联网搜索（function calling：web_search 工具，设备侧执行）
// ============================================================
//
// 模型侧（引擎 DFYAICompat）：请求体带 tools；响应是 function_call 时回调本节的执行器，
// 把结果作为 function_call_output 回传，模型最终轮的正文才送回聊天面板。工具最多 2 轮。
// 执行器在后台队列同步跑（引擎保证）。搜索端点两级：必应 RSS → DuckDuckGo lite 兜底
// （build.48 实测：DuckDuckGo 在国内网络 15s 超时恒失败，必应 RSS 直连可达）。

static BOOL DPYWebSearchOn(void) {
    id value = DPYPref(@"webSearch");
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value boolValue];
    if ([value isKindOfClass:[NSString class]]) return ![(NSString *)value isEqualToString:@"0"];
    return YES;   // 默认开
}

/// C0：menuAdvanced 从设置面板 PSSwitch 写入 NSNumber，菜单写 NSString——双读（硬规则）
static BOOL DPYMenuAdvancedOn(void) {
    id value = DPYPref(@"menuAdvanced");
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value boolValue];
    return [value isEqual:@"1"];
}

/// chat 协议回复字数上限的当前生效值（菜单显示与引擎 DFYAIMaxTokensPreference 同逻辑）
static NSInteger DPYMaxTokensCurrent(void) {
    id value = DPYPref(@"maxTokens");
    NSInteger n = [value respondsToSelector:@selector(integerValue)]
        ? [value integerValue] : 0;
    return (n > 0) ? MIN(MAX(n, 16), 65536) : 4096;   // 批次 2.1：钢位 8192 → 65536
}

/// 通用形状 {name, description, parameters}；引擎按协议整形（responses 扁平 / chat 嵌套）
static NSArray<NSDictionary *> *DPYWebSearchTools(void) {
    return @[@{@"name": @"web_search",
               @"description": @"搜索互联网，获取实时信息（新闻、天气、价格、时间、事实核查等）。"
                                @"参数 query 是搜索关键词，中英文皆可。",
               @"parameters": @{@"type": @"object",
                                @"properties": @{@"query": @{@"type": @"string",
                                                             @"description": @"搜索关键词，多个词用空格分隔"}},
                                @"required": @[@"query"]}}];
}

static NSString *DPYDecodeHTMLEntities(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || !s.length) return @"";
    NSMutableString *m = [s mutableCopy];
    NSDictionary *map = @{@"&amp;": @"&", @"&lt;": @"<", @"&gt;": @">",
                          @"&quot;": @"\"", @"&#x27;": @"'", @"&#39;": @"'", @"&nbsp;": @" "};
    for (NSString *key in map) {
        [m replaceOccurrencesOfString:key withString:map[key] options:0 range:NSMakeRange(0, m.length)];
    }
    return m;
}

static NSString *DPYStripHTMLTags(NSString *html) {
    if (![html isKindOfClass:[NSString class]]) return @"";
    NSMutableString *out = [html mutableCopy];
    static NSRegularExpression *tagRe = nil;
    static NSRegularExpression *wsRe = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tagRe = [NSRegularExpression regularExpressionWithPattern:@"<[^>]*>" options:0 error:NULL];
        wsRe = [NSRegularExpression regularExpressionWithPattern:@"[ \t\r\n]+" options:0 error:NULL];
    });
    [tagRe replaceMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:@""];
    [wsRe replaceMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:@" "];
    return DPYDecodeHTMLEntities(out);
}

/// lite 版结果链接有时被包成跳转：//duckduckgo.com/l/?uddg=<编码后原链>&rut=…
static NSString *DPYWebSearchUnwrapURL(NSString *href) {
    if (![href isKindOfClass:[NSString class]]) return @"";
    NSRange u = [href rangeOfString:@"uddg="];
    if (u.location == NSNotFound) return href;
    NSString *param = [href substringFromIndex:u.location + 5];
    NSRange amp = [param rangeOfString:@"&"];
    if (amp.location != NSNotFound) param = [param substringToIndex:amp.location];
    param = [param stringByReplacingOccurrencesOfString:@"+" withString:@"%20"];
    return [param stringByRemovingPercentEncoding] ?: param;
}

/// 共用取回器：后台队列同步 GET（信号量等结果），返回 UTF-8 正文，失败 nil。
/// 端点两级：①必应 RSS（国内直连可达，&format=rss 返回结构稳定的 XML）
/// ②DuckDuckGo lite（海外网络才可达——build.48 实测国内 15s 超时恒失败，降为备选）。
static NSString *DPYWebSearchGet(NSString *urlString) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return nil;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 15.0;
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_2_1 like Mac OS X) AppleWebKit/605.1.15"
              " (KHTML, like Gecko) Version/17.2 Mobile/15E148 Safari/604.1"
        forHTTPHeaderField:@"User-Agent"];
    // 只在后台队列被调（引擎保证），信号量等结果不会卡主线程
    __block NSData *data = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *d, NSURLResponse *resp, NSError *err) {
            if (!err) data = d;
            dispatch_semaphore_signal(sem);
        }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)));
    return data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

/// RSS 单字段提取：<![CDATA[…]]> 与 HTML 实体一并清掉；找不到返回 nil
static NSString *DPYWebSearchXMLTag(NSString *xml, NSString *tag) {
    if (![xml isKindOfClass:[NSString class]] || !xml.length) return nil;
    NSRange open = [xml rangeOfString:[NSString stringWithFormat:@"<%@>", tag]];
    if (open.location == NSNotFound) return nil;
    NSRange searchRange = NSMakeRange(open.location + open.length, xml.length - open.location - open.length);
    NSRange close = [xml rangeOfString:[NSString stringWithFormat:@"</%@>", tag]
                                options:0 range:searchRange];
    if (close.location == NSNotFound) return nil;
    NSString *inner = [xml substringWithRange:NSMakeRange(open.location + open.length,
                                                          close.location - open.location - open.length)];
    if ([inner hasPrefix:@"<![CDATA["] && [inner hasSuffix:@"]]>"]) {
        inner = [inner substringWithRange:NSMakeRange(9, inner.length - 12)];
    }
    return DPYStripHTMLTags(inner);
}

/// 必应 RSS 解析 → @[ @[title, href, snippet] …]（item 不足三字段的行丢弃）
static NSArray *DPYWebSearchParseBingRSS(NSString *rss) {
    if (![rss isKindOfClass:[NSString class]] || !rss.length) return nil;
    NSMutableArray *items = [NSMutableArray array];
    NSUInteger pos = 0;
    while (pos < rss.length) {
        NSRange open = [rss rangeOfString:@"<item>" options:0 range:NSMakeRange(pos, rss.length - pos)];
        if (open.location == NSNotFound) break;
        NSRange close = [rss rangeOfString:@"</item>"
                                  options:0 range:NSMakeRange(open.location, rss.length - open.location)];
        if (close.location == NSNotFound) break;
        NSString *item = [rss substringWithRange:NSMakeRange(open.location,
                                                             close.location + 7 - open.location)];
        NSString *title = DPYWebSearchXMLTag(item, @"title");
        NSString *href = DPYWebSearchXMLTag(item, @"link");
        if (title.length && href.length) {
            NSString *snippet = DPYWebSearchXMLTag(item, @"description") ?: @"";
            [items addObject:@[title, href, snippet]];
        }
        pos = close.location + 7;
    }
    return items;
}

static NSString *DPYWebSearchPerform(NSString *name, NSString *arguments) {
    if (![name isEqualToString:@"web_search"]) {
        dsm_status([NSString stringWithFormat:@"web_search tool: 未知工具「%@」", name]);
        return @"(未知工具)";
    }
    NSString *query = nil;
    if ([arguments isKindOfClass:[NSString class]]) {
        NSData *d = [arguments dataUsingEncoding:NSUTF8StringEncoding];
        id json = d.length ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
        if ([json isKindOfClass:[NSDictionary class]] &&
            [((NSDictionary *)json)[@"query"] isKindOfClass:[NSString class]]) {
            query = ((NSDictionary *)json)[@"query"];
        } else if ([(NSString *)arguments length]) {
            query = arguments;   // 模型直接给了裸关键词
        }
    }
    if (!query.length) {
        dsm_status(@"web_search tool: 参数缺 query");
        return @"(参数缺 query)";
    }
    dsm_status([NSString stringWithFormat:@"web_search tool: 搜索「%@」", query]);

    NSString *encoded = [query stringByAddingPercentEncodingWithAllowedCharacters:
                         [NSCharacterSet URLQueryAllowedCharacterSet]] ?: query;

    // 端点①：必应 RSS（国内可达；www.bing.com 302 到 cn.bing.com 由系统会话自动跟）
    NSArray *results = DPYWebSearchParseBingRSS(DPYWebSearchGet(
        [NSString stringWithFormat:@"https://www.bing.com/search?q=%@&format=rss", encoded]));
    NSString *source = results.count ? @"必应" : nil;

    // 端点②：DuckDuckGo lite（海外网络兜底）
    if (!results.count) {
        NSString *html = DPYWebSearchGet(
            [@"https://lite.duckduckgo.com/lite/?q=" stringByAppendingString:encoded]);
        if ([html isKindOfClass:[NSString class]] && html.length) {
            static NSRegularExpression *linkRe = nil;
            static NSRegularExpression *snipRe = nil;
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                linkRe = [NSRegularExpression regularExpressionWithPattern:
                         @"<a([^>]*?href=\"([^\"]+)\"[^>]*)>(.*?)</a>"
                         options:NSRegularExpressionCaseInsensitive | NSRegularExpressionDotMatchesLineSeparators
                           error:NULL];
                snipRe = [NSRegularExpression regularExpressionWithPattern:
                         @"<td[^>]*class=['\"]result-snippet['\"][^>]*>(.*?)</td>"
                         options:NSRegularExpressionCaseInsensitive | NSRegularExpressionDotMatchesLineSeparators
                           error:NULL];
            });
            NSMutableArray *rows = [NSMutableArray array];
            for (NSTextCheckingResult *m in [linkRe matchesInString:html options:0
                                                              range:NSMakeRange(0, html.length)]) {
                NSString *attrs = [html substringWithRange:[m rangeAtIndex:1]];
                if ([attrs rangeOfString:@"result-link"].location == NSNotFound) continue;   // 滤掉导航链接
                [rows addObject:@[DPYStripHTMLTags([html substringWithRange:[m rangeAtIndex:3]]),
                                  DPYWebSearchUnwrapURL([html substringWithRange:[m rangeAtIndex:2]])]];
            }
            NSMutableArray *snippets = [NSMutableArray array];
            for (NSTextCheckingResult *m in [snipRe matchesInString:html options:0
                                                           range:NSMakeRange(0, html.length)]) {
                [snippets addObject:DPYStripHTMLTags([html substringWithRange:[m rangeAtIndex:1]])];
            }
            if (rows.count) {
                NSMutableArray *merged = [NSMutableArray array];
                for (NSUInteger i = 0; i < rows.count; i++) {
                    NSString *snippet = (i < snippets.count) ? snippets[i] : @"";
                    [merged addObject:@[rows[i][0], rows[i][1], snippet]];
                }
                results = merged;
                source = @"DuckDuckGo";
            }
        }
    }

    if (!results.count) {
        dsm_status(@"web_search tool: 无响应或 0 条结果（必应与 DuckDuckGo 均未返回）");
        return @"(搜索无响应或无结果：必应与 DuckDuckGo 两个端点均失败)";
    }
    NSMutableString *out = [NSMutableString stringWithFormat:@"%@搜索「%@」的结果：\n", source, query];
    NSUInteger n = MIN(results.count, (NSUInteger)5);
    for (NSUInteger i = 0; i < n; i++) {
        NSString *snippet = results[i][2];
        if (snippet.length > 200) snippet = [snippet substringToIndex:200];
        [out appendFormat:@"\n%lu. %@\n   %@\n   %@",
            (unsigned long)(i + 1), results[i][0], snippet, results[i][1]];
        if (out.length > 3500) break;
    }
    dsm_status([NSString stringWithFormat:@"web_search tool: %lu 条结果回传模型（%lu 字，%@）",
                (unsigned long)n, (unsigned long)out.length, source]);
    return out;
}

// ============================================================
#pragma mark - swizzle：DFYAI request:history:complete:
// ============================================================

static IMP dsm_orig_request = NULL;

// 前置声明（定义在 DPYSetPref 前）：mirror 失败时从服务端 422 原文里学 reasoning_effort 档位表
static void DPYLearnEffortVariants(NSString *message);

static id dsm_hooked_request(id self, SEL _cmd, id text, id history, id completion) {
    // 新一轮请求开始：上一轮没来得及展示的选项一律作废
    g_pendingOptions = nil;
    g_optionsToken++;

    // 关键：完成块来自主包 sendMessage: 的栈，ARC 对 id 类型只 objc_retain（栈 block 的
    // retain 是 no-op，不会 Block_copy）。不先 copy 成堆块，sendMessage: 返回后栈帧被复用，
    // 网络回调再调用就 PC=0xffffffffffffffff（EXC_BAD_ACCESS + PAC 失败，实机已复现）。
    AICompletion completionBlock = completion ? (AICompletion)[completion copy] : nil;

    NSString *protocol = DPYProtocolPref();
    NSString *engine = DPYEnginePref();
    DPYImageStore *store = [DPYImageStore shared];
    BOOL hasPendingImage = store.pendingImage.length > 0 ||
        [[NSFileManager defaultManager] fileExistsAtPath:kLegacyImage];

    BOOL useMirror = ![engine isEqualToString:@"original"] ||
                     [protocol isEqualToString:@"responses"] ||
                     hasPendingImage;

    if (!useMirror) {
        // 直通原版也要留痕：否则菜单里切了引擎，日志里什么都不出现，无从判断是否真切了
        dsm_status([NSString stringWithFormat:@"engine: original (protocol=%@，直通原版)", protocol]);
        AICompletion origCompletion = completionBlock;
        AICompletion logged = ^(id content, NSError *error) {
            if (error) {
                dsm_status([NSString stringWithFormat:@"original fail: %@", error.localizedDescription ?: @"?"]);
            } else {
                dsm_status([NSString stringWithFormat:@"original ok (%lu chars)",
                            (unsigned long)[(NSString *)content length]]);
            }
            if (origCompletion) origCompletion(content, error);
        };
        return ((id (*)(id, SEL, id, id, id))dsm_orig_request)(self, _cmd, text, history, [logged copy]);
    }

    DFYAICompat *ai = [DFYAICompat shared];
    ai.mediaSource = store;
    ai.protocolOverride = protocol;
    // 发送前先去重：官方回灌叠加出的 [A A] 不再重复发给模型（详见「去重与存档」一节）
    NSArray *cleanHistory = [history isKindOfClass:[NSArray class]]
        ? DPYDedupePairs((NSArray *)history) : nil;
    if (cleanHistory && history && [(NSArray *)history count] != cleanHistory.count) {
        dsm_status([NSString stringWithFormat:@"history dedupe: %lu → %lu（本次请求）",
                    (unsigned long)[(NSArray *)history count], (unsigned long)cleanHistory.count]);
        id marr = [g_lastPanel respondsToSelector:sel_registerName("messages")]
            ? ((id (*)(id, SEL))objc_msgSend)(g_lastPanel, sel_registerName("messages")) : nil;
        if ([marr isKindOfClass:[NSMutableArray class]] && ((NSMutableArray *)marr).count != cleanHistory.count) {
            [(NSMutableArray *)marr removeAllObjects];
            [(NSMutableArray *)marr addObjectsFromArray:cleanHistory];
        }
    }
    // 上下文窗口 + 已压缩部分舍弃 + 记忆摘要前缀 + 自动压缩（详见「上下文窗口 + 记忆压缩」一节）
    NSArray *sendHistory = DPYApplyContextPolicy(ai, cleanHistory);

    // 联网搜索（function calling）：开关在这里接线；压缩用的独立实例不设置 tools，天然不带
    if (DPYWebSearchOn()) {
        ai.tools = DPYWebSearchTools();
        ai.functionCallHandler = ^NSString *(NSString *name, NSString *arguments) {
            return DPYWebSearchPerform(name, arguments);
        };
    } else {
        ai.tools = nil;
        ai.functionCallHandler = nil;
    }

    dsm_status([NSString stringWithFormat:@"engine: %@ (protocol=%@%@)",
                @"mirror", protocol, hasPendingImage ? @", 带图" : @""]);
    if (![protocol isEqualToString:@"responses"]) {
        dsm_status([NSString stringWithFormat:@"max tokens: %ld（chat 协议生效）", (long)DPYMaxTokensCurrent()]);
    }

    NSURLSessionDataTask *task = [ai request:text history:sendHistory complete:^(id content, NSError *error) {
        if ([content isKindOfClass:[NSString class]]) {
            content = DPYProcessReplyText(content);
        }
        if (completionBlock) {
            completionBlock(content, error);
        }
        if (error) {
            dsm_status([NSString stringWithFormat:@"mirror fail: (code %ld) %@",
                        (long)error.code, error.localizedDescription ?: @"?"]);
            DPYLearnEffortVariants(error.localizedDescription);
            // HTTP 失败时带出发出去的 URL 和请求体结构：服务端拒了什么，一轮日志就能定位
            NSString *info = error.userInfo[DFYAIErrorRequestInfoKey];
            if ([info isKindOfClass:[NSString class]] && [(NSString *)info length]) {
                dsm_status([NSString stringWithFormat:@"mirror request: %@", info]);
            }
        } else {
            dsm_status([NSString stringWithFormat:@"mirror ok (%lu chars)",
                        (unsigned long)[(NSString *)content length]]);
        }
    }];

    if (!store.pendingImage.length) dsm_hideThumbnail();
    return task;
}

// ============================================================
#pragma mark - swizzle：DFYChatPanel dfy_presentChatText:reply:
// ============================================================

static IMP dsm_orig_presentChatText = NULL;

static void dsm_hooked_presentChatText(id self, SEL _cmd, id text, bool reply) {
    g_lastPanel = self;
    if (!reply) {
        // 用户消息开始展示 = 上一轮选项已过期
        DPYRemoveOptions();
        ((void (*)(id, SEL, id, bool))dsm_orig_presentChatText)(self, _cmd, text, reply);
        // 待办2·实时对话侧：带图消息在发送气泡右下角挂缩略图；无图消息移除旧缩略图。
        // 刚发的图此时还没绑定（引擎在请求时才绑定），先看已绑定、再看待发图。
        @try {
            if ([text isKindOfClass:[NSString class]]) {
                DPYImageStore *store = [DPYImageStore shared];
                NSData *imgData = [store imageDataForText:text];
                if (!imgData.length) imgData = store.pendingImage;
                dsm_setSentThumb(self, imgData);
            }
        } @catch (NSException *e) {
            DPYDiagLine([NSString stringWithFormat:@"sent thumb exception: %@", e]);
        }
        dsm_chatSave(self);
        return;
    }

    // 引擎已剥离的暂存优先；否则从正文里就地解析（original 路径兜底）。
    NSDictionary *json = g_pendingOptions;
    g_pendingOptions = nil;
    if (!json) json = DPYParseOptionsJSON(text);

    if (!json) {
        ((void (*)(id, SEL, id, bool))dsm_orig_presentChatText)(self, _cmd, text, reply);
        dsm_chatSave(self);
        return;
    }

    id message = json[@"message"];
    NSString *clean = [message isKindOfClass:[NSString class]] && [message length]
        ? message
        : DPYStripOptionsJSON(text);
    dsm_status([NSString stringWithFormat:@"present options: %lu 项",
                (unsigned long)[json[@"options"] count]]);

    ((void (*)(id, SEL, id, bool))dsm_orig_presentChatText)(self, _cmd, clean.length ? clean : @"（请选择）", reply);
    dsm_chatSave(self);

    // 等气泡/面板把这一轮布局跑完（逐字揭示也会改 frame），再贴选项。
    NSUInteger token = ++g_optionsToken;
    NSArray *options = json[@"options"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != g_optionsToken) return;
        DPYRenderOptions(self, options);
    });
}

// ============================================================
#pragma mark - swizzle：粘贴按钮改图片入口
// ============================================================

static IMP dsm_orig_dfy_paste = NULL;
static void dsm_hooked_dfy_paste(id self, SEL _cmd) {
    dsm_presentImagePicker();
}

static IMP dsm_orig_dfyPaste = NULL;
static id dsm_hooked_dfyPaste(id self, SEL _cmd) {
    id button = ((id (*)(id, SEL))dsm_orig_dfyPaste)(self, _cmd);
    if ([button isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)button;
        if (![b.currentTitle isEqualToString:@"📷"]) {
            [b setTitle:@"📷" forState:UIControlStateNormal];
        }
        if (b.superview) g_inputBar = b.superview;
    }
    return button;
}

// ============================================================
#pragma mark - swizzle：sendMessage:（新消息发出即清选项）
// ============================================================

static IMP dsm_orig_sendMessage = NULL;
static void dsm_hooked_sendMessage(id self, SEL _cmd, id message) {
    DPYRemoveOptions();
    ((void (*)(id, SEL, id))dsm_orig_sendMessage)(self, _cmd, message);
    g_lastPanel = self;
    dsm_chatSave(self);
}

// ============================================================
#pragma mark - 动作库 catalog 注入（路线②：loader completion 包装）
// ============================================================
//
// 动作库/导入管线（DFYActionCatalogLoader + DFYFrameImportStore）在 App 与 SpringBoard
// 两个二进制里都有；本 dylib 靠 filter 追加 com.minis.dafeiyupet 进 App 进程。
// 官方 catalog 的 parse 是全或无且 repository/package.url 双 pin（taikulayyds 硬编码），
// 自家 entry 没法走正门 —— 在官方数据解析完成、送达 UI 之前把 sidecar entry 追加进返回
// 数组（校验只跑官方数据，追加内容免检）；下载层 importURLString: 无 host pin，zip 落盘
// 由 store 自己写（euid=mobile），从根上避开 Filza 手工放置的属主坑。

/// sidecar 路径：优先 dylib 加载路径同目录（deb 里 /var/mobile/... 会被 Bootstrap 装进
/// jbroot，运行时读真实 /var/mobile 永远扑空——build.27 实锤），从加载路径反解符合硬规则 4；
/// 最后退回真实 /var/mobile（手工 Filza 替换迭代的入口）。
static NSString *DPYClaudeSidecarPath(void) {
    Dl_info info;
    if (dladdr((void *)&DPYClaudeSidecarPath, &info) && info.dli_fname) {
        NSString *dir = [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
        NSString *p = [dir stringByAppendingPathComponent:@".dafeiyupetai.claude-catalog.json"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;
    }
    return @"/var/mobile/Library/Preferences/.dafeiyupetai.claude-catalog.json";
}

/// sidecar 由 skins-pipeline/emit-catalog-entries.py 生成（166 个 claude 包的 App catalog
/// entry），随 deb 投放在 dylib 同目录。
static NSArray *DPYClaudeCatalogEntries(void) {
    static NSArray *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = DPYClaudeSidecarPath();
        NSDictionary *doc = nil;
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data) doc = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        NSArray *actions = [doc isKindOfClass:[NSDictionary class]] ? doc[@"actions"] : nil;
        NSMutableArray *valid = [NSMutableArray array];
        for (NSDictionary *e in actions) {
            if ([e isKindOfClass:[NSDictionary class]] && e[@"clip"] && e[@"package"][@"url"]) {
                [valid addObject:e];
            }
        }
        cached = valid;
        dsm_status([NSString stringWithFormat:@"claude sidecar: %lu entries (%@)",
                    (unsigned long)valid.count,
                    valid.count ? path : [path stringByAppendingString:@" → empty/missing"]]);
    });
    return cached;
}

static IMP dsm_orig_loaderInit = NULL;

typedef void (^DPYCatalogCompletion)(NSArray *actions, NSError *error);

static id dsm_hooked_loaderInit(id self, SEL _cmd, id completion) {
    id block = [completion copy];   // 栈块显式 copy（0.2.0 崩溃定案）
    DPYCatalogCompletion orig = (DPYCatalogCompletion)block;
    DPYCatalogCompletion wrapped = ^(NSArray *actions, NSError *error) {
        if (orig) {
            if (!error && actions.count && [DPYBootSkin() isEqualToString:@"claude"]) {
                NSArray *extra = DPYClaudeCatalogEntries();
                if (extra.count) {
                    NSMutableArray *merged = [actions mutableCopy];
                    [merged addObjectsFromArray:extra];
                    dsm_status([NSString stringWithFormat:@"catalog merged: official=%lu + claude=%lu",
                                (unsigned long)actions.count, (unsigned long)extra.count]);
                    actions = merged;
                }
            } else if (!error && actions.count) {
                // 鲸鱼娘形态：官方 catalog 原样通过，claude sidecar 不再混入动作库
            }
            orig(actions, error);
        }
    };
    return ((id (*)(id, SEL, id))dsm_orig_loaderInit)(self, _cmd, [wrapped copy]);
}

// ============================================================
#pragma mark - store diag（validatedImports in/out 计数 —— 两次实机盲飞的教训）
// ============================================================

static void DPYDiagLine(NSString *s) {
    NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
    NSString *tag = [bid isEqualToString:@"com.minis.dafeiyupet"] ? @"app" : @"sb";
    NSString *path = [NSString stringWithFormat:@"/var/mobile/Library/Preferences/.dafeiyupetai.diag-%@", tag];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    DPYAppendLine(path, [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], s]);
}

static IMP dsm_orig_validatedImports = NULL;

// ============================================================
// B0：设置.app PreferenceLoader 入口诊断（这台设备上入口从未显示——用户定案：
// 设置面板是管理源头，必须修好，桌宠菜单只做快捷入口）
// deb 侧产物已验证合规（入口 plist / bundle Info / bundle PAC 断言全过），
// 问题必然在设备侧：PL 目录落点 / Settings 沙盒可见性 / PL 组件本身。
// 证据落 .diag-sb，回传后按证据修。
// ============================================================
#include <sys/stat.h>
#include <dirent.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

static void DPYDiagStatPath(const char *p, NSMutableString *out) {
    struct stat st;
    if (stat(p, &st) == 0) {
        [out appendFormat:@"  [ok] %s (%s, %ld bytes)\n",
            p, S_ISDIR(st.st_mode) ? "dir" : "file", (long)st.st_size];
    } else {
        [out appendFormat:@"  [--] %s (errno=%d: %s)\n", p, errno, strerror(errno)];
    }
}

static void DPYDiagPreferenceLoader(void) {
    NSMutableString *out = [NSMutableString stringWithString:@"PL diag begin\n"];
    // jbroot 反解：roothide 把 /var/jb 做成指向真身的符号链接
    char buf[512];
    ssize_t n = readlink("/var/jb", buf, sizeof(buf) - 1);
    if (n > 0) { buf[n] = 0; [out appendFormat:@"  /var/jb -> %s\n", buf]; }
    else [out appendFormat:@"  /var/jb readlink 失败 errno=%d\n", errno];

    DPYDiagStatPath("/var/jb", out);
    DPYDiagStatPath("/var/jb/Library/PreferenceLoader", out);
    DPYDiagStatPath("/var/jb/Library/PreferenceLoader/Preferences", out);
    DPYDiagStatPath("/var/jb/Library/PreferenceLoader/Preferences/DafeiyuPetAIPrefs.plist", out);
    DPYDiagStatPath("/var/jb/Library/PreferenceBundles/DafeiyuPetAIPrefs.bundle", out);
    DPYDiagStatPath("/var/jb/Library/PreferenceBundles/DafeiyuPetAIPrefs.bundle/DafeiyuPetAIPrefs", out);
    DPYDiagStatPath("/Library/PreferenceLoader/Preferences/DafeiyuPetAIPrefs.plist", out);
    DPYDiagStatPath("/Library/PreferenceBundles/DafeiyuPetAIPrefs.bundle", out);

    // PL Preferences 目录清点：判断 PL 组件是否在装、别的插件条目是否可见
    const char *dirs[] = {"/var/jb/Library/PreferenceLoader/Preferences",
                          "/Library/PreferenceLoader/Preferences"};
    for (NSUInteger i = 0; i < sizeof(dirs) / sizeof(dirs[0]); i++) {
        DIR *d = opendir(dirs[i]);
        if (!d) {
            [out appendFormat:@"  opendir %s 失败 errno=%d\n", dirs[i], errno];
            continue;
        }
        NSUInteger cnt = 0;
        NSMutableString *names = [NSMutableString string];
        struct dirent *e;
        while ((e = readdir(d))) {
            if (e->d_name[0] == '.') continue;
            cnt++;
            [names appendFormat:@"%s ", e->d_name];
        }
        closedir(d);
        [out appendFormat:@"  %s: %lu 项: %@\n", dirs[i], (unsigned long)cnt, names];
    }
    [out appendString:@"PL diag end"];

    // ---- v2（build.52）：/var/jb 不存在（build.51 实锤 errno=2）→ 改从 dylib 自身
    // 加载路径反查 jbroot 真身；并探测 RootHide 的 jbroot() API（dlsym 命中才用，
    // 文档签名 const char *jbroot(const char *path)）
    [out appendString:@"\nPL diag v2 begin\n"];
    Dl_info info;
    const char *dylibPath = (dladdr((void *)&DPYDiagPreferenceLoader, &info) && info.dli_fname)
        ? info.dli_fname : NULL;
    [out appendFormat:@"  dylib: %s\n", dylibPath ?: "(dladdr 失败)"];

    NSString *jbPrefix = nil;
    if (dylibPath) {
        NSString *p = [NSString stringWithUTF8String:dylibPath];
        NSRange libRange = [p rangeOfString:@"/Library/MobileSubstrate/"];
        if (libRange.location != NSNotFound) {
            jbPrefix = [p substringToIndex:libRange.location];
        }
    }
    [out appendFormat:@"  jbroot(反查): %@\n", jbPrefix ?: @"(未能从 dylib 路径推出)"];

    // RootHide jbroot() API 探测：命中则拿官方口径的真实前缀
    typedef const char *(*jbr_t)(const char *);
    jbr_t jbr = (jbr_t)dlsym(RTLD_DEFAULT, "jbroot");
    if (jbr) {
        const char *r = jbr("/Library/PreferenceLoader/Preferences");
        [out appendFormat:@"  jbroot() API: 命中 → %s\n", r ?: "(返回 NULL)"];
        if (r) {
            DPYDiagStatPath(r, out);
            NSString *ns = [NSString stringWithUTF8String:r];
            DPYDiagStatPath([ns stringByAppendingPathComponent:@"DafeiyuPetAIPrefs.plist"].UTF8String, out);
        }
        const char *r2 = jbr("/");
        [out appendFormat:@"  jbroot(\"/\") → %s\n", r2 ?: "(返回 NULL)"];
        // build.53：jbroot() 命中即以前缀为准（dladdr 反查在 TweakInject 布局下推不出）
        if (r2) {
            NSString *p = [NSString stringWithUTF8String:r2];
            if ([p hasSuffix:@"/"]) p = [p substringToIndex:p.length - 1];
            jbPrefix = p;
        }
    } else {
        [out appendString:@"  jbroot() API: 未命中（dlsym NULL）\n"];
    }

    if ([jbPrefix isKindOfClass:[NSString class]] && jbPrefix.length) {
        // 反查前缀下的 PL 目录 + 顶层清点
        NSString *plPrefs = [jbPrefix stringByAppendingPathComponent:
                             @"Library/PreferenceLoader/Preferences"];
        DPYDiagStatPath(plPrefs.UTF8String, out);
        DPYDiagStatPath([plPrefs stringByAppendingPathComponent:
                         @"DafeiyuPetAIPrefs.plist"].UTF8String, out);
        DPYDiagStatPath([jbPrefix stringByAppendingPathComponent:
                         @"Library/PreferenceBundles/DafeiyuPetAIPrefs.bundle"].UTF8String, out);
        DIR *d = opendir(jbPrefix.UTF8String);
        if (d) {
            NSMutableString *names = [NSMutableString string];
            struct dirent *e;
            while ((e = readdir(d))) {
                if (e->d_name[0] == '.') continue;
                [names appendFormat:@"%s ", e->d_name];
            }
            closedir(d);
            [out appendFormat:@"  jbroot 顶层: %@\n", names];
        } else {
            [out appendFormat:@"  opendir jbroot 失败 errno=%d\n", errno];
        }

        // ---- v3（build.53）：三个定谳清点
        [out appendString:@"\nPL diag v3 begin\n"];
        // ① PL Preferences 目录里都有谁的 entry（判断 PL 是否在用、别的插件面板可见吗）
        NSString *plDir = [jbPrefix stringByAppendingPathComponent:
                           @"Library/PreferenceLoader/Preferences"];
        DIR *d3 = opendir(plDir.UTF8String);
        if (d3) {
            NSMutableString *names = [NSMutableString string];
            struct dirent *e;
            while ((e = readdir(d3))) {
                if (e->d_name[0] == '.') continue;
                [names appendFormat:@"%@ ", [NSString stringWithUTF8String:e->d_name]];
            }
            closedir(d3);
            [out appendFormat:@"  PL Preferences 全量: %@\n", names];
        } else {
            [out appendFormat:@"  opendir PL Preferences 失败 errno=%d\n", errno];
        }
        // ② TweakInject 目录全量清点：找 PreferenceLoader 组件本体
        NSString *tiDir = [jbPrefix stringByAppendingPathComponent:@"usr/lib/TweakInject"];
        DIR *d4 = opendir(tiDir.UTF8String);
        if (d4) {
            NSMutableString *names = [NSMutableString string];
            struct dirent *e;
            while ((e = readdir(d4))) {
                if (e->d_name[0] == '.') continue;
                [names appendFormat:@"%@ ", [NSString stringWithUTF8String:e->d_name]];
            }
            closedir(d4);
            [out appendFormat:@"  TweakInject 全量: %@\n", names];
        } else {
            [out appendFormat:@"  opendir TweakInject 失败 errno=%d\n", errno];
        }
        // ③ bundle 在不在 jbroot 的 PreferenceBundles 下
        NSString *bundleDir = [jbPrefix stringByAppendingPathComponent:
                               @"Library/PreferenceBundles/DafeiyuPetAIPrefs.bundle"];
        DPYDiagStatPath(bundleDir.UTF8String, out);
        DPYDiagStatPath([bundleDir stringByAppendingPathComponent:
                         @"DafeiyuPetAIPrefs"].UTF8String, out);
        DPYDiagStatPath([bundleDir stringByAppendingPathComponent:
                         @"Info.plist"].UTF8String, out);
        [out appendString:@"PL diag v3 end"];

        // ---- v4（build.54）：邻居逐字段对比。v3 实锤 PL 在跑、邻居 24 个 entry 都在列、
        // bundle 三件在位——剩下唯一可能是我们 entry plist 的内容/格式与邻居有差异
        // （v2 观察到安装后被转成 binary plist：184B vs 源 XML ~650B）。
        [out appendString:@"\nPL diag v4 begin\n"];
        NSArray *cmpPaths = @[
            [plDir stringByAppendingPathComponent:@"DafeiyuPetAIPrefs.plist"],
            [plDir stringByAppendingPathComponent:@"com.minis.dafeiyupet.prefs.plist"],
            [plDir stringByAppendingPathComponent:@"CranePrefs.plist"],
        ];
        for (NSString *p in cmpPaths) {
            NSData *d4 = [NSData dataWithContentsOfFile:p];
            if (!d4.length) {
                [out appendFormat:@"  [%@] 读取失败或空\n", p.lastPathComponent];
                continue;
            }
            id obj = nil;
            NSError *err = nil;
            NSPropertyListFormat fmt = NSPropertyListXMLFormat_v1_0;
            obj = [NSPropertyListSerialization propertyListWithData:d4
                                                            options:NSPropertyListImmutable
                                                             format:&fmt
                                                              error:&err];
            if (!obj) {
                [out appendFormat:@"  [%@] %lu 字节，反序列化失败: %@\n",
                    p.lastPathComponent, (unsigned long)d4.length, err.localizedDescription ?: @""];
                continue;
            }
            NSString *desc = [obj description];
            if (desc.length > 700) desc = [[desc substringToIndex:700] stringByAppendingString:@" …"];
            [out appendFormat:@"  [%@] %lu 字节 fmt=%lu → %@\n",
                p.lastPathComponent, (unsigned long)d4.length,
                (unsigned long)fmt, desc];
        }
        // PL 本体的注入 Filter（确认它注入 com.apple.Preferences）
        NSString *plFilter = [jbPrefix stringByAppendingPathComponent:
                              @"usr/lib/TweakInject/PreferenceLoader.plist"];
        NSData *pd = [NSData dataWithContentsOfFile:plFilter];
        if (pd.length) {
            id pf = [NSPropertyListSerialization propertyListWithData:pd
                                                              options:NSPropertyListImmutable
                                                               format:NULL
                                                                error:NULL];
            NSString *pdesc = [(id)pf description] ?: @"(非 plist)";
            if (pdesc.length > 400) pdesc = [[pdesc substringToIndex:400] stringByAppendingString:@" …"];
            [out appendFormat:@"  [PreferenceLoader.plist] %lu 字节 → %@\n",
                (unsigned long)pd.length, pdesc];
        } else {
            [out appendFormat:@"  [PreferenceLoader.plist] 读取失败 errno=%d\n", errno];
        }
        [out appendString:@"PL diag v4 end"];
    }
    [out appendString:@"PL diag v2 end"];
    DPYDiagLine(out);
}


static id dsm_hooked_validatedImports(id self, SEL _cmd, id candidates) {
    id result = ((id (*)(id, SEL, id))dsm_orig_validatedImports)(self, _cmd, candidates);
    NSUInteger inC = 0, outC = 0;
    if ([candidates respondsToSelector:@selector(count)]) inC = [(id)candidates count];
    if ([result respondsToSelector:@selector(count)]) outC = [(id)result count];
    DPYDiagLine([NSString stringWithFormat:@"validatedImports in=%lu out=%lu",
                (unsigned long)inC, (unsigned long)outC]);
    return result;
}

// ============================================================
#pragma mark - 皮肤（b 方案：rootPath 重定向 + 基础包自动安装）
// ============================================================
//
// 基础包链路（decompiled.c 逐函数核对，2026-12-12 修正）：
//   -[DFYAssets clips] → rootPath → <root>/basic-webp.plist（纯结构校验，与文件属主无关）
//   → -[DFYBaseActions configureWithCatalogPath:<root>/basic-webp-catalog.json]（parseCatalogData
//   全或无 + 恰 16 条 / profile / 640×360 / alias 帧数）→ refresh：已装快照的
//   manifest.clip、frameCount 与 catalog 条目一致就计入 ready——**不比 sha256**。
// 官方没有自动安装：安装只由 DFYBaseActionsSetup 的按钮触发
//   -[DFYBaseActions installWithProgress:completion:]（validateAndStart: → next: 逐条
//   importURLString → activateBaseActions: 写 BaseActions 指针）。
// build.30–36 待机静态的两段真因（实机日志「basic-webp.plist 缺失或不安全」+「idle has no frames」）：
//   ① 仓库 .gitattributes 的 `*.plist text eol=lf` 把皮肤目录的**二进制** basic-webp.plist
//      压坏（包内 73460 字节，官方 73462）→ plist 解析失败 → 行为目录恒为空；
//   ② refresh 太松：皮肤 catalog 沿用官方 clip/帧数，鲸鱼娘的旧包被判成已就绪
//      （build.36：attempts=0 就 ready），自动安装从未触发。
// 皮肤策略：hook configureWithCatalogPath: 起一条主队列重试链，严格对账不过就替用户按这个按钮；
//   catalog 用 taikulayyds 假形状 URL 过 parseCatalogData 的 URL pin、sha256/bytes 用真值，
//   下载层只对皮肤 catalog 登记过的 tag 做重写：deb 内置 zip → 回环 HTTP，否则 → fork Releases
//   （store 下载器拒 file:// 但收任意 HTTP 200；loopback 免 ATS）。

// 皮肤回环包源线程已退役删除：本地直喂（bfd16d0）后它再无流量，且皮肤负载不再随包发布。

static NSString *DPYSkinDir(void) {
    Dl_info info;
    if (dladdr((void *)&DPYSkinDir, &info) && info.dli_fname) {
        NSString *dir = [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
        NSString *skin = [dir stringByAppendingPathComponent:@"DafeiyuPetSkin-claude"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:
                 [skin stringByAppendingPathComponent:@"basic-webp.plist"]]) {
            return skin;
        }
    }
    return nil;
}

/// BOOL getter 统一调用：对象/方法缺失时返回 NO，而不是 unrecognized selector 崩 SpringBoard
static BOOL DPYFlag(id obj, const char *name) {
    if (!obj) return NO;
    SEL sel = sel_registerName(name);
    if (![obj respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

static id DPYSharedStore(void) {
    Class cls = objc_getClass("DFYFrameImportStore");
    return cls ? ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("shared")) : nil;
}

static id DPYBaseStore(void) {
    Class cls = objc_getClass("DFYFrameImportStore");
    return cls ? ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("baseActionsStore")) : nil;
}

/// 从服务端校验错误里学「reasoning_effort 的合法档位表」（build.71 实机：DeepSeek 422 原文
/// 「unknown variant `4`, expected one of `none`, `minimal`, …」——服务端自己把合法枚举写在
/// 报错里，比任何硬编码 / /models 元数据都权威；标准 /models 只有模型 id 拿不到能力信息）。
/// 学到的表写自己域 effortVariants（逗号分隔），设置面板的档位点选优先用它。
static void DPYLearnEffortVariants(NSString *message) {
    if (![message isKindOfClass:[NSString class]]) return;
    NSRange oneOf = [message rangeOfString:@"expected one of "];
    if (oneOf.location == NSNotFound) return;
    NSString *tail = [message substringFromIndex:NSMaxRange(oneOf)];
    NSArray *parts = [tail componentsSeparatedByString:@"`"];   // 反引号里是档位，隔位取
    NSMutableArray<NSString *> *variants = [NSMutableArray array];
    NSCharacterSet *bad = [[NSCharacterSet alphanumericCharacterSet] invertedSet];
    for (NSUInteger i = 1; i < parts.count; i += 2) {
        if (![parts[i] isKindOfClass:[NSString class]]) break;
        NSString *v = [(NSString *)parts[i] stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!v.length || v.length > 16) break;
        NSString *lower = v.lowercaseString;
        NSRange underscore = [lower rangeOfString:@"_"];
        NSMutableString *check = [lower mutableCopy];
        if (underscore.location != NSNotFound) [check replaceOccurrencesOfString:@"_"
                                             withString:@"a" options:0 range:underscore];
        if ([check rangeOfCharacterFromSet:bad].location != NSNotFound) break;
        if (![variants containsObject:lower]) [variants addObject:lower];
    }
    if (variants.count < 2) return;
    NSString *joined = [variants componentsJoinedByString:@","];
    CFPreferencesSetAppValue(CFSTR("effortVariants"), (__bridge CFStringRef)joined,
                             (__bridge CFStringRef)kPrefsDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
    dsm_status([NSString stringWithFormat:@"推理强度：服务端档位表 %@（设置里已可直接点选）", joined]);
}

static void DPYSetPref(NSString *key, NSString *value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFTypeRef)value,
                             (__bridge CFStringRef)kPrefsDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
    // v6：并入官方面板的键同步写官方域（类型对齐面板：choice 写索引、其余原样），
    // 否则设置面板会显示旧值
    if (DPYKeyIsShared(key)) {
        id typed = value;
        if ([key isEqualToString:@"protocol"]) typed = @([value isEqualToString:@"responses"] ? 1 : 0);
        else if ([key isEqualToString:@"engine"]) typed = @([value isEqualToString:@"original"] ? 1 : 0);
        CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFTypeRef)typed,
                                 (__bridge CFStringRef)kOfficialDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kOfficialDomain);
    }
}

// skin 读取顺序：CFPreferences（设置面板 / 长按菜单）→ legacy 文件（Filza 手工切换，同 protocol 约定）
static NSString *DPYSkinPref(void) {
    id value = DPYPref(@"skin");
    if ([value isKindOfClass:[NSString class]]) {
        if ([(NSString *)value caseInsensitiveCompare:@"claude"] == NSOrderedSame) return @"claude";
        if ([(NSString *)value caseInsensitiveCompare:@"off"] == NSOrderedSame) return @"off";
    }
    // 文件不存在时 content 为 nil，给 nil 发 caseInsensitiveCompare: 返回 0（恰好 == NSOrderedSame）
    // ——不先判 length 就会把"没有皮肤文件"判成 claude（build.35 及之前的安全模式触发器之一）
    NSString *content = [NSString stringWithContentsOfFile:kLegacySkin
                                                 encoding:NSUTF8StringEncoding
                                                    error:NULL];
    if (content.length) {
        NSString *trimmed = [content stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([trimmed caseInsensitiveCompare:@"claude"] == NSOrderedSame) return @"claude";
        if ([trimmed caseInsensitiveCompare:@"off"] == NSOrderedSame) return @"off";
    }
    return @"off";
}

/// 本次 SpringBoard 生命周期里实际生效的皮肤：pref 运行期可改，但注销才换。
/// rootPath / 基础包安装 / URL 重写全都认这个值，避免跑着跑着一半鲸鱼娘一半 Claude。
static NSString *DPYBootSkin(void) {
    static NSString *skin = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        skin = DPYSkinPref();
        // 皮肤线已转向鲸鱼娘（2026-12-14）：Claude 负载不再随包发布。
        // pref 还写着 claude 但皮肤目录不在时，一律按鲸鱼娘（off）生效，所有 Claude 分支休眠。
        if ([skin isEqualToString:@"claude"] && !DPYSkinDir()) {
            skin = @"off";
            DPYDiagLine(@"skin: pref=claude 但皮肤负载不存在 → 按鲸鱼娘生效");
        }
    });
    return skin;
}

static IMP dsm_orig_rootPath = NULL;

static id dsm_hooked_rootPath(id self, SEL _cmd) {
    if ([DPYBootSkin() isEqualToString:@"claude"]) {
        static NSString *cached;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            NSString *skin = DPYSkinDir();
            if (skin) {
                cached = skin;
                // 官方对 basic-webp.plist 是结构校验，读不出来就只剩静态吉祥物且只进系统日志。
                // 这里自证一下能否解析（build.30–36 静态待机 = 该文件被 git 当文本归一化改坏）。
                NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:
                                       [skin stringByAppendingPathComponent:@"basic-webp.plist"]];
                DPYDiagLine([NSString stringWithFormat:
                             @"rootPath -> skin %@ | basic-webp.plist %@ (%lu clips)",
                             skin, plist ? @"parsed" : @"UNREADABLE", (unsigned long)plist.count]);
            }
        });
        if (cached) return cached;
    }
    return ((id (*)(id, SEL))dsm_orig_rootPath)(self, _cmd);
}

/// 皮肤 catalog 登记：releaseTag → clip。只重写这里登记过的 tag——官方鲸鱼娘基础包的 URL
/// host 前缀相同、14 个 clip 同名，靠 tag（zip 哈希）区分才不会误伤。
static NSDictionary *DPYSkinBaseTags(void) {
    static NSDictionary *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *map = [NSMutableDictionary dictionary];
        NSString *path = [DPYSkinDir() stringByAppendingPathComponent:@"basic-webp-catalog.json"];
        NSData *data = [NSData dataWithContentsOfFile:path];
        id doc = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        id actions = [doc isKindOfClass:[NSDictionary class]] ? doc[@"actions"] : nil;
        if ([actions isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)actions) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSString *tag = item[@"releaseTag"];
                if ([tag isKindOfClass:[NSString class]] && tag.length) map[tag] = item[@"clip"];
            }
        }
        cached = map;
        DPYDiagLine([NSString stringWithFormat:@"skin base tags: %lu from %@",
                     (unsigned long)map.count, path.lastPathComponent]);
    });
    return cached;
}

static NSString *DPYRewriteSkinURL(NSString *urlString) {
    if (![urlString isKindOfClass:[NSString class]] ||
        ![DPYBootSkin() isEqualToString:@"claude"]) {
        return nil;
    }
    NSString *tag = urlString.lastPathComponent.stringByDeletingPathExtension;
    NSString *clip = DPYSkinBaseTags()[tag];
    if (![clip isKindOfClass:[NSString class]]) return nil;
    // 本地直喂（build.40）：官方下载器只收 https（FUN_00053600 校验 scheme，静态 C 函数挂不了），
    // 所以不再给回环 http；返回本地 zip 路径，由 importURLString 钩子换成一个必拒的 https 地址，
    // 任务秒报连接错误时经 didCompleteWithError 钩子把本地 zip 喂进官方校验/提交管线
    NSString *local = [DPYSkinDir() stringByAppendingPathComponent:
                       [NSString stringWithFormat:@"packages/%@.zip", clip]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:local]) {
        return local;
    }
    return [NSString stringWithFormat:
            @"https://github.com/Chenlin8023/Dafeiyu-Pet-actions/releases/download/%@/%@.zip",
            tag, tag];
}

static IMP dsm_orig_importURLString = NULL;
static NSMutableDictionary *g_loopbackZips = nil;   // action -> 本地 zip 路径（本地直喂登记）

static void dsm_hooked_importURLString(id self, SEL _cmd, NSString *urlString, id action,
                                       NSString *sha, unsigned long long bytes,
                                       id progress, id completion) {
    NSString *rewritten = DPYRewriteSkinURL(urlString);
    if (rewritten) {
        if ([rewritten hasPrefix:@"/"]) {
            // 本地 zip 在盘上：给官方一个必拒的 https 地址（连接秒拒），真数据走
            // didCompleteWithError 钩子直喂 validateAndCommitJob（校验/提交全走官方代码）
            NSString *clip = rewritten.lastPathComponent.stringByDeletingPathExtension;
            @synchronized (DPYLogToken()) {
                if (!g_loopbackZips) g_loopbackZips = [NSMutableDictionary dictionary];
                g_loopbackZips[action] = rewritten;
            }
            DPYDiagLine([NSString stringWithFormat:@"base import %@: 本地直喂 %@",
                         action, rewritten.lastPathComponent]);
            urlString = [NSString stringWithFormat:@"https://127.0.0.1:1/%@.zip", clip];
        } else {
            DPYDiagLine([NSString stringWithFormat:@"base import %@: %@ -> %@",
                         action, urlString.lastPathComponent, rewritten.lastPathComponent]);
            urlString = rewritten;
        }
    }
    ((void (*)(id, SEL, NSString *, id, NSString *, unsigned long long, id, id))
     dsm_orig_importURLString)(self, _cmd, urlString, action, sha, bytes, progress, completion);
}

// ------------------------------------------------------------
// 本地直喂：官方下载器只收 https（URL 校验 FUN_00053600 是静态 C 函数挂不了钩），
// 所以给它的 import URL 是 127.0.0.1:1 的必拒 https 地址。任务秒报连接错误时，
// 在这里把本地 zip 写进 job 的 payload fd，标记 responseAccepted/expected/received，
// 然后调官方 validateAndCommitJob:——uid/sha256/bytes/manifest/逐帧校验和提交
// （generations、staged.json→激活）全部走官方代码，我们只替它"下载"。
// （逆向依据：didComplete 要求 responseAccepted && (expected<0 || received==expected)
//   才进 validateAndCommit；payload 由 didReceiveData 写 archiveFD。）
// ------------------------------------------------------------

static IMP dsm_orig_storeDidComplete = NULL;

static id DPYStoreObject(id store, const char *name);   // 定义在皮肤独立仓库一节

static id DPYJobIvar(id job, const char *name) {
    Ivar ivar = class_getInstanceVariable(object_getClass(job), name);
    return ivar ? object_getIvar(job, ivar) : nil;
}

static BOOL DPYJobSetNumber(id job, const char *name, long long value) {
    Ivar ivar = class_getInstanceVariable(object_getClass(job), name);
    if (!ivar) return NO;
    const char *type = ivar_getTypeEncoding(ivar);
    if (!type) return NO;
    uint8_t *p = (uint8_t *)(__bridge void *)job + ivar_getOffset(ivar);
    switch (type[0]) {
        case 'B': case 'c': *(BOOL *)p = (BOOL)value; return YES;
        case 'i':           *(int *)p = (int)value; return YES;
        case 'q':           *(long long *)p = value; return YES;
        case 'Q':           *(unsigned long long *)p = (unsigned long long)value; return YES;
        default: return NO;
    }
}

static long long DPYJobGetNumber(id job, const char *name) {
    Ivar ivar = class_getInstanceVariable(object_getClass(job), name);
    if (!ivar) return -1;
    const char *type = ivar_getTypeEncoding(ivar);
    if (!type) return -1;
    uint8_t *p = (uint8_t *)(__bridge void *)job + ivar_getOffset(ivar);
    switch (type[0]) {
        case 'B': case 'c': return *(BOOL *)p;
        case 'i':           return *(int *)p;
        case 'q':           return *(long long *)p;
        case 'Q':           return (long long)(*(unsigned long long *)p);
        default: return -1;
    }
}

static void dsm_hooked_storeDidComplete(id self, SEL _cmd, id session, id task, NSError *error) {
    @try {
        id job = DPYStoreObject(self, "_active");
        NSString *action = job ? DPYJobIvar(job, "_action") : nil;
        NSString *zipPath = nil;
        if ([action isKindOfClass:[NSString class]] && DPYJobIvar(job, "_task") == task &&
            DPYJobGetNumber(job, "_finished") == 0) {
            @synchronized (DPYLogToken()) {
                zipPath = g_loopbackZips[action];
            }
        }
        NSData *zip = zipPath ? [NSData dataWithContentsOfFile:zipPath] : nil;
        long long fd = zip ? DPYJobGetNumber(job, "_archiveFD") : -1;
        BOOL fed = NO;
        if (zip.length && fd >= 0) {
            const uint8_t *p = zip.bytes;
            NSUInteger left = zip.length;
            fed = YES;
            while (left > 0) {
                ssize_t n = write((int)fd, p, left);
                if (n <= 0) {
                    if (errno == EINTR) continue;
                    fed = NO;
                    break;
                }
                p += n;
                left -= (NSUInteger)n;
            }
            if (fed) fsync((int)fd);
        }
        if (fed) {
            DPYJobSetNumber(job, "_responseAccepted", 1);
            DPYJobSetNumber(job, "_expected", (long long)zip.length);
            DPYJobSetNumber(job, "_received", (long long)zip.length);
            ((void (*)(id, SEL, id, double, id))objc_msgSend)
                (self, sel_registerName("reportJob:fraction:status:"), job, 0.9,
                 @"本地包已就位，走官方校验");
            ((void (*)(id, SEL, id))objc_msgSend)
                (self, sel_registerName("validateAndCommitJob:"), job);
            DPYDiagLine([NSString stringWithFormat:@"base feed %@: %lu bytes -> 官方校验/提交",
                         action, (unsigned long)zip.length]);
            return;   // 不调 orig：官方 didComplete 会因没有响应体再 finishJob 一次
        }
        if (zipPath) {
            DPYDiagLine([NSString stringWithFormat:
                         @"base feed %@ failed (zip=%@ fd=%lld err=%@)",
                         action, zip ? @"ok" : @"unreadable", fd, error.localizedDescription ?: @"-"]);
        }
    } @catch (NSException *e) {
        DPYDiagLine([NSString stringWithFormat:@"base feed exception: %@", e]);
    }
    ((void (*)(id, SEL, id, id, id))dsm_orig_storeDidComplete)(self, _cmd, session, task, error);
}

// ------------------------------------------------------------
// Claude 生效时，把解析器喂入的已导入快照里那 16 个鲸鱼娘基础包过滤掉：
// 否则自动抽选（基础行为 + 全部有效导入动作）还会随机蹦出鲸鱼娘（build.39 实机现象）。
// 只动解析器的数据源，不动公共仓库本身；skin=off 时不过滤，鲸鱼娘原样可用。
// ------------------------------------------------------------

static IMP dsm_orig_resolverUpdateSnapshots = NULL;

/// 2026-12-14 前批量导入的 166 个 Claude 动作 id（sidecar 里正是 claude-001…claude-166）。
/// 鲸鱼娘形态下从解析器喂入里剔除，公共仓库本身不动（回 Claude 形态时全量可用）。
static NSSet *DPYClaudeActionSet(void) {
    static NSSet *set = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableSet *built = [NSMutableSet set];
        for (NSInteger i = 1; i <= 166; i++) {
            [built addObject:[NSString stringWithFormat:@"claude-%03ld", (long)i]];
        }
        set = built;
    });
    return set;
}

static void dsm_hooked_resolverUpdateSnapshots(id self, SEL _cmd, id snapshots) {
    id filtered = snapshots;
    if ([snapshots isKindOfClass:[NSDictionary class]]) {
        NSString *skin = DPYBootSkin();
        NSMutableSet *drop = nil;
        if ([skin isEqualToString:@"claude"]) {
            // Claude 形态：过滤集 = 皮肤 catalog 的 16 个 clip id ∪ plist 的 17 个行为短 id，
            // 鲸鱼娘包无论以 clip id 还是短 id 为键进过公共仓库，都不再进解析器
            drop = [NSMutableSet setWithArray:DPYSkinBaseTags().allValues];
            NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:
                                   [DPYSkinDir() stringByAppendingPathComponent:@"basic-webp.plist"]];
            if ([plist isKindOfClass:[NSDictionary class]]) {
                [drop addObjectsFromArray:plist.allKeys];
            }
        } else {
            // 鲸鱼娘形态：剔除此前批量导入的 166 个 Claude 动作，让动作库/随机抽选全是鲸鱼娘
            drop = [NSMutableSet set];
            for (NSString *key in [(NSDictionary *)snapshots allKeys]) {
                if ([key isKindOfClass:[NSString class]] &&
                    ([(NSString *)key hasPrefix:@"claude-"] || [DPYClaudeActionSet() containsObject:key])) {
                    [drop addObject:key];
                }
            }
        }
        if (drop.count) {
            NSMutableDictionary *kept = [(NSDictionary *)snapshots mutableCopy] ?: [NSMutableDictionary dictionary];
            NSUInteger removed = 0;
            for (NSString *key in drop) {
                if ([kept objectForKey:key]) {
                    [kept removeObjectForKey:key];
                    removed++;
                }
            }
            // 日志防刷屏（build.43 实锤：此钩子每秒被调几十次，逢调用必打会淹没诊断并耗 CPU）：
            // 只在「剔除数或总数」变化时输出一行
            static NSUInteger s_lastRemoved = NSUIntegerMax;
            static NSUInteger s_lastTotal = NSUIntegerMax;
            if (removed != s_lastRemoved || ((NSDictionary *)snapshots).count != s_lastTotal) {
                s_lastRemoved = removed;
                s_lastTotal = ((NSDictionary *)snapshots).count;
                DPYDiagLine([NSString stringWithFormat:@"resolver feed: 过滤 %lu 个%@条目（%@生效，共 %lu 键）",
                             (unsigned long)removed,
                             [skin isEqualToString:@"claude"] ? @"鲸鱼娘" : @"Claude 动作",
                             [skin isEqualToString:@"claude"] ? @"Claude" : @"鲸鱼娘",
                             (unsigned long)s_lastTotal]);
            }
            filtered = kept;
        }
    }
    ((void (*)(id, SEL, id))dsm_orig_resolverUpdateSnapshots)(self, _cmd, filtered);
}

// ------------------------------------------------------------
// 皮肤独立基础包仓库：Claude 生效时 +[DFYFrameImportStore baseActionsStore] 改指
// 官方数据目录下自建的一棵 BaseActions，鲸鱼娘的 16 个基础包原地保留
// ------------------------------------------------------------
// 官方三处消费者（DFYBaseActions init / base 层读帧 / base 层隔离）全走这个类方法。
// 皮肤 catalog 为过 parseCatalogData 的严格校验沿用了官方的 clip 与帧数 → 两套包在
// 仓库里同名同位，共用一份就是互相顶替（切回鲸鱼娘得重下 16 个包，期间帧还是错角色）。
// 实例用官方指定构造器建，参数照抄官方单例的 ivar（按名查表；BOOL 不能走 object_getIvar），
// 路径全部从官方根反解，不自己拼 jbroot 字面量。必须在官方第一次调用前挂好：
// DFYBaseActions init 会拿返回的 store 对象登记观察者，挂晚了就绑在旧仓库上。

static IMP dsm_orig_baseStore = NULL;
static id g_skinBaseStore = nil;

// 官方类，实现在官方二进制里；这里只声明不实现（不进 classlist，不会同名双注册），
// 为的是让编译器按 init 族管引用计数
// （反编译 0x4df74 核对：root, platformVar, writable, baseTier；restore 在自己的队列上异步跑）
@interface DFYFrameImportStore : NSObject
- (instancetype)initWithRootPath:(NSString *)rootPath
                platformVarPath:(NSString *)platformVarPath
                      writable:(BOOL)writable
                      baseTier:(BOOL)baseTier;
@end

static id DPYStoreObject(id store, const char *name) {
    Ivar ivar = class_getInstanceVariable(object_getClass(store), name);
    return ivar ? object_getIvar(store, ivar) : nil;
}

static BOOL DPYStoreFlag(id store, const char *name) {
    Ivar ivar = class_getInstanceVariable(object_getClass(store), name);
    if (!ivar) return NO;
    const char *type = ivar_getTypeEncoding(ivar);
    if (!type || (type[0] != 'B' && type[0] != 'c')) return NO;
    return *(BOOL *)((uint8_t *)(__bridge void *)store + ivar_getOffset(ivar));
}

static id DPYMakeSkinBaseStore(id official) {
    NSString *officialRoot = DPYStoreObject(official, "_rootPath");
    NSString *officialVar = DPYStoreObject(official, "_platformVarPath");
    if (![officialRoot isKindOfClass:[NSString class]] || !officialRoot.length ||
        ![officialVar isKindOfClass:[NSString class]] || !officialVar.length ||
        ![officialRoot hasPrefix:officialVar]) return nil;
    // 官方布局硬约束（prepareRoot → FUN_00050128）：根目录必须字面等于
    // platformVarPath + "/mobile/Library/Application Support/DafeiyuPet/BaseActions"，
    // 而且实际使用的是 realpath(platformVarPath) + 同一后缀。所以独立仓库不能改目录名
    // （build.37 实测 BaseActions-claude → 「platform-var-layout」12 次全败），
    // 只能给它换一个"平台 var"目录，后缀照抄官方根。
    NSString *suffix = [officialRoot substringFromIndex:officialVar.length];
    BOOL writable = DPYStoreFlag(official, "_writable");
    // "平台 var" 直接借用官方根的上一级（…/DafeiyuPet）：mobile 属主、必然存在，
    // 不用预建目录，也不赌上一级 Application Support 的写权限。仓库会在它下面自己建
    // mobile/Library/Application Support/DafeiyuPet/BaseActions，与官方的
    // BaseActions/、ImportedActions/ 两个名字不冲突。
    NSString *skinVar = [officialRoot stringByDeletingLastPathComponent];
    NSString *skinRoot = [skinVar stringByAppendingString:suffix];
    // alloc 先落到 id：接收者若保持 Class 型，instancetype 会跟着变成 Class，实例方法查不到
    id allocated = [objc_getClass("DFYFrameImportStore") alloc];
    DFYFrameImportStore *store = [allocated initWithRootPath:skinRoot
                                             platformVarPath:skinVar
                                                   writable:writable
                                                   baseTier:YES];
    DPYDiagLine([NSString stringWithFormat:@"skin base store: var=%@ root=%@ (writable=%d, ok=%d)",
                 skinVar, skinRoot, writable, store != nil]);
    return store;
}

static id dsm_hooked_baseStore(id self, SEL _cmd) {
    id official = ((id (*)(id, SEL))dsm_orig_baseStore)(self, _cmd);
    if (!official || ![DPYBootSkin() isEqualToString:@"claude"]) return official;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            g_skinBaseStore = DPYMakeSkinBaseStore(official);
        } @catch (NSException *e) {
            g_skinBaseStore = nil;
            DPYDiagLine([NSString stringWithFormat:@"skin base store exception: %@", e]);
        }
    });
    return g_skinBaseStore ?: official;
}

// ------------------------------------------------------------
// 基础包自动安装：configureWithCatalogPath: 之后严格对账不过就代点官方安装按钮
// ------------------------------------------------------------

static BOOL g_baseChainOn = NO;
static NSInteger g_baseAttempts = 0;
static NSInteger g_baseWaits = 0;
static NSString *g_baseLastStatus = nil;
static NSString *g_baseCatalogRequest = nil;   // 最近一次 configureWithCatalogPath: 的入参
static NSString *g_baseLastAudit = nil;

/// 严格对账：base store 每个目标的 receipt{sha256,bytes} 必须等于当前 catalog 条目的 package 值。
/// 不能拿官方 ready 当触发条件——它只比 manifest.clip / frameCount，而皮肤 catalog 为过校验
/// 沿用了官方的 clip 与帧数，鲸鱼娘的旧包会被判成"已就绪"（build.36 实机：attempts=0 就 ready，
/// 自动安装从未触发）。catalog 读不到时 *auditOk = NO，由调用方退回 ready 判定。
static BOOL DPYBaseAudit(NSString *catalogPath, BOOL *auditOk) {
    *auditOk = NO;
    id store = DPYBaseStore();
    if (!store || catalogPath.length == 0 || !DPYFlag(store, "restored")) return NO;
    NSData *data = [NSData dataWithContentsOfFile:catalogPath];
    id doc = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    id actions = [doc isKindOfClass:[NSDictionary class]] ? doc[@"actions"] : nil;
    if (![actions isKindOfClass:[NSArray class]] || ![(NSArray *)actions count]) return NO;
    id raw = ((id (*)(id, SEL))objc_msgSend)(store, sel_registerName("allSnapshots"));
    if (![raw isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *snapshots = (NSDictionary *)raw;
    Class importer = objc_getClass("DFYActionRepositoryImport");

    NSUInteger total = 0, bad = 0;
    NSString *firstBad = nil;
    for (id item in (NSArray *)actions) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *entry = (NSDictionary *)item;
        id pkg = entry[@"package"];
        id target = entry[@"clip"];
        if (![pkg isKindOfClass:[NSDictionary class]] || ![target isKindOfClass:[NSString class]]) continue;
        if (importer) {
            id mapped = ((id (*)(id, SEL, id))objc_msgSend)((id)importer,
                                                           sel_registerName("runtimeTargetForSourceID:"), target);
            if ([mapped isKindOfClass:[NSString class]]) target = mapped;
        }
        id receipt = snapshots[target];
        if ([receipt isKindOfClass:[NSDictionary class]]) receipt = ((NSDictionary *)receipt)[@"receipt"];
        total++;
        BOOL same = [receipt isKindOfClass:[NSDictionary class]] &&
                    [[(NSDictionary *)receipt objectForKey:@"sha256"] isEqual:[pkg objectForKey:@"sha256"]] &&
                    [[(NSDictionary *)receipt objectForKey:@"bytes"] unsignedLongLongValue] ==
                        [[(NSDictionary *)pkg objectForKey:@"bytes"] unsignedLongLongValue];
        if (!same) {
            bad++;
            if (!firstBad) firstBad = target;
        }
    }
    if (total == 0) return NO;
    *auditOk = YES;
    NSString *line = [NSString stringWithFormat:@"base check: %lu/%lu match (first mismatch=%@)",
                      (unsigned long)(total - bad), (unsigned long)total, firstBad ?: @"-"];
    @synchronized (DPYLogToken()) {
        if (![line isEqualToString:g_baseLastAudit]) {
            g_baseLastAudit = [line copy];
            DPYDiagLine(line);
        }
    }
    return bad == 0;
}

static void DPYBaseTick(id base) {
    if (!base) { g_baseChainOn = NO; return; }

    // 只有 Claude 形态要装皮肤基础包；鲸鱼娘形态下官方仓库原样不动、也不碰
    if (![DPYBootSkin() isEqualToString:@"claude"]) {
        DPYDiagLine(@"base install: not needed (skin=off)");
        // build.36 的跨仓库记号（Claude 包曾顶掉鲸鱼娘）已随独立仓库作废，清掉
        if (DPYPref(@"skinBaseActive")) DPYSetPref(@"skinBaseActive", nil);
        g_baseChainOn = NO;
        return;
    }
    // 晚挂钩兜底：DFYBaseActions 若已绑在官方仓库（或皮肤仓库没建起来），这时再装
    // 顶掉的就是鲸鱼娘的包 → 宁可保持静态吉祥物也不动官方仓库
    id bound = DPYStoreObject(base, "_store");
    if (!g_skinBaseStore || bound != g_skinBaseStore) {
        NSString *boundName = bound ? NSStringFromClass(object_getClass(bound)) : @"(nil)";
        DPYDiagLine([NSString stringWithFormat:
                     @"base install: skipped, DFYBaseActions not bound to skin store (bound=%@, skin=%@)",
                     boundName, g_skinBaseStore ? @"ok" : @"unavailable"]);
        g_baseChainOn = NO;
        return;
    }
    // 必须等皮肤 catalog 顶掉官方 catalog：DFYBaseActions init 先用官方路径 configure，
    // 紧接着 -[DFYAssets clips] 才用当前 root 的路径再 configure 一次
    NSString *skinCatalog = [DPYSkinDir() stringByAppendingPathComponent:@"basic-webp-catalog.json"];
    if (![g_baseCatalogRequest isEqualToString:skinCatalog] || DPYFlag(base, "installing") ||
        !DPYFlag(DPYBaseStore(), "restored")) {
        // catalog 还没换过来 / store 还没扫完指针 / 用户正在安装页里操作：等，但最多约 5 分钟
        if (++g_baseWaits > 100) {
            DPYDiagLine(@"base install: waited too long, stop");
            g_baseChainOn = NO;
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try { DPYBaseTick(base); } @catch (NSException *e) {
                g_baseChainOn = NO;
                DPYDiagLine([NSString stringWithFormat:@"base install exception: %@", e]);
            }
        });
        return;
    }

    BOOL auditOk = NO;
    BOOL match = DPYBaseAudit(g_baseCatalogRequest, &auditOk);
    if (auditOk ? match : DPYFlag(base, "ready")) {
        DPYDiagLine([NSString stringWithFormat:@"base actions current (skin=%@, attempts=%ld, audit=%@)",
                     DPYBootSkin(), (long)g_baseAttempts, auditOk ? @"sha256" : @"ready-flag"]);
        g_baseChainOn = NO;
        return;
    }
    if (g_baseAttempts >= 12) {
        DPYDiagLine([NSString stringWithFormat:@"base install: gave up after %ld attempts", (long)g_baseAttempts]);
        g_baseChainOn = NO;
        return;
    }
    g_baseAttempts++;
    DPYDiagLine([NSString stringWithFormat:@"base install: attempt %ld (skin=%@)",
                 (long)g_baseAttempts, DPYBootSkin()]);
    // 官方进度块签名 void (^)(NSString *status)；store 回调可能不在主线程，只落日志
    void (^progress)(NSString *) = ^(NSString *status) {
        if (![status isKindOfClass:[NSString class]]) return;
        @synchronized (DPYLogToken()) {
            if ([status isEqualToString:g_baseLastStatus]) return;
            g_baseLastStatus = [status copy];
        }
        DPYDiagLine([NSString stringWithFormat:@"base install: %@", status]);
    };
    // installWithProgress:completion: 的出口（反汇编 0x4b074–0x4b15c 核对）：成功 nil；
    // catalog 解析失败传 catalogError；正在安装 / 已装齐分别传 code 2 / 1 —— 都是 NSError
    void (^completion)(NSError *) = ^(NSError *error) {
        if ([error isKindOfClass:[NSError class]]) {
            DPYDiagLine([NSString stringWithFormat:@"base install #%ld failed: %@ (code %ld)",
                         (long)g_baseAttempts, error.localizedDescription ?: @"?", (long)error.code]);
        } else {
            DPYDiagLine(@"base install: finished");
            // 官方安装页收场时靠 store 的变更通知刷桌宠；这里替用户点的安装没有那一幕，
            // 补发一次同名导入变更通知，让 DFYPetView 走 dfy_actionSourcesChanged: 换帧
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @try {
                    [[NSNotificationCenter defaultCenter]
                        postNotificationName:@"DFYFrameImportDidChangeNotification" object:nil];
                    DPYDiagLine(@"pet refresh posted");
                } @catch (NSException *e) {
                    DPYDiagLine([NSString stringWithFormat:@"pet refresh exception: %@", e]);
                }
            });
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)((error ? 8.0 : 1.5) * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try { DPYBaseTick(base); } @catch (NSException *e) {
                g_baseChainOn = NO;
                DPYDiagLine([NSString stringWithFormat:@"base install exception: %@", e]);
            }
        });
    };
    ((void (*)(id, SEL, id, id))objc_msgSend)(base,
                                              sel_registerName("installWithProgress:completion:"),
                                              [progress copy], [completion copy]);
}

static void DPYBaseStart(id base) {
    // init 用官方 catalog、clips 用当前 root 的 catalog 会连调两次；延迟到主队列只留一条链
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            if (g_baseChainOn) return;
            g_baseChainOn = YES;
            g_baseAttempts = 0;
            g_baseWaits = 0;
            g_baseLastStatus = nil;
            DPYBaseTick(base);
        } @catch (NSException *e) {
            g_baseChainOn = NO;
            DPYDiagLine([NSString stringWithFormat:@"base install exception: %@", e]);
        }
    });
}

static IMP dsm_orig_baseConfigure = NULL;

static void dsm_hooked_baseConfigure(id self, SEL _cmd, id path) {
    g_baseCatalogRequest = [path copy];
    ((void (*)(id, SEL, id))dsm_orig_baseConfigure)(self, _cmd, path);
    DPYBaseStart(self);
}

// ------------------------------------------------------------
// 桌宠长按菜单：「AI 增强」节（皮肤 / 联网搜索 / 聊天记录管理）
// ------------------------------------------------------------
//
// v5 用户定案：协议 / 回复字数 / 实现引擎属一次设置型开关，归设置.app 面板专属，
// 菜单不再出现；换肤入口归桌宠侧（设置面板的皮肤行已删）。菜单保持即时操作项。
//
// 官方长按菜单 DFYPetMenu 是
// UIScrollView + UIStackView：按钮统一由 dfy_button:tag: 造、dfy_rebuild 每次整列重建、
// dfy_place 按内容算高。hook dfy_rebuild，官方建完后在主页面尾部追加一节——样式复用
// dfy_button:tag:，再把 target 从菜单自己的 dfy_choose: 换成我们的对象。

typedef NS_ENUM(NSInteger, DPYMenuTag) {
    DPYMenuTagSkin = 0x9001,
    DPYMenuTagProtocol = 0x9002,
    DPYMenuTagEngine = 0x9003,
    DPYMenuTagClearChat = 0x9004,
    DPYMenuTagCtx = 0x9005,
    DPYMenuTagMemToggle = 0x9006,
    DPYMenuTagMemNow = 0x9007,
    DPYMenuTagChatMgr = 0x9008,
    DPYMenuTagMore = 0x9009,
    DPYMenuTagWebSearch = 0x900B,
    DPYMenuTagMaxTokens = 0x900C,   // chat 协议回复字数上限（responses 协议不受此限）
    DPYMenuTagSkinActions = 0x900D, // Claude 皮肤：动作自动导入开关（v6 归桌宠侧）
};

/// skinActions：Claude 皮肤生效时是否自动批量导入缺失动作（默认开；面板/菜单双类型读）
static BOOL DPYSkinActionsOn(void) {
    id value = DPYPref(@"skinActions");
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value boolValue];
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
        return [(NSString *)value caseInsensitiveCompare:@"off"] != NSOrderedSame;
    }
    return YES;
}

// ------------------------------------------------------------
// 聊天记录管理视图：宿主窗口内浮动卡片（不用 UIKit modal——SpringBoard 里
// present 的模态路由不可靠：全屏盖脸、按钮点不动、触摸穿透，实机复现）。
// 结构：全屏遮罩容器（拦截穿透，点遮罩关闭）+ 居中卡片（浏览 + 复制/清空/关闭）。
// ------------------------------------------------------------

static __strong id g_viewerVC = nil;   // 浮动卡片 VC 强引用（target-action 需要存活）

@interface DPYChatViewerVC : UIViewController
@property (nonatomic, assign) BOOL initialMemoryTab;   // 打开时默认停在哪个页
- (void)dpyClose;
@end

@interface DPYChatViewerVC ()
@property (nonatomic, assign) BOOL currentMemoryTab;   // 当前显示的页（NO=聊天记录 / YES=记忆摘要）
@end

@implementation DPYChatViewerVC

static NSInteger const kViewerTagDim = 0xDAFE2;
static NSInteger const kViewerTagCard = 0xDAFE3;
static NSInteger const kViewerTagBody = 0xDAFE4;
static NSInteger const kViewerTagTabChat = 0xDAFE5;
static NSInteger const kViewerTagTabMem = 0xDAFE6;

/// 「聊天记录」页正文：直接读人类可读 .chat.txt
- (NSString *)dpy_chatTabText {
    NSString *text = [NSString stringWithContentsOfFile:kChatTextPath
                                               encoding:NSUTF8StringEncoding error:NULL];
    return ([text isKindOfClass:[NSString class]] && text.length) ? text : @"（暂无聊天记录）";
}

/// 「记忆摘要」页正文：memory.json 的摘要 + 元信息（build.46：与聊天记录分成两页，
/// 之前两行菜单开的是同一个视图，用户分不清；摘要行现在默认停在这一页）
- (NSString *)dpy_memoryTabText {
    NSDictionary *mem = DPYMemoryLoad();
    NSString *summary = [mem isKindOfClass:[NSDictionary class]] ? mem[@"summary"] : nil;
    if (![summary isKindOfClass:[NSString class]] || !summary.length) {
        return @"（未生成记忆摘要）\n\n在长按菜单「AI 增强 → 立即压缩记忆」可把窗口外旧对话压成要点。\n"
               @"摘要作为 system 前缀注入后续请求；已压缩的原始对话已从请求中舍弃（不占 token）。";
    }
    NSInteger src = [mem isKindOfClass:[NSDictionary class]]
        ? [(NSNumber *)mem[@"srcCount"] integerValue] : 0;
    double updated = [mem isKindOfClass:[NSDictionary class]]
        ? [(NSNumber *)mem[@"updatedAt"] doubleValue] : 0.0;
    NSString *when = @"—";
    if (updated > 0) {
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"yyyy-MM-dd HH:mm";
        when = [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:updated]];
    }
    return [NSString stringWithFormat:
        @"记忆摘要：%lu 字 · 已压缩 %ld 条旧对话（原始对话已从请求中舍弃）\n生成于 %@\n\n%@",
        (unsigned long)summary.length, (long)src, when, summary];
}

- (void)dpy_showTab:(BOOL)memory {
    UITextView *body = (UITextView *)[self.view viewWithTag:kViewerTagBody];
    if (![body isKindOfClass:[UITextView class]]) return;
    self.currentMemoryTab = memory;
    body.text = memory ? [self dpy_memoryTabText] : [self dpy_chatTabText];
    [body setContentOffset:CGPointZero animated:NO];   // 切页滚回顶部
    for (NSInteger tag = kViewerTagTabChat; tag <= kViewerTagTabMem; tag++) {
        UIButton *b = (UIButton *)[self.view viewWithTag:tag];
        if (![b isKindOfClass:[UIButton class]]) continue;
        BOOL active = (memory && tag == kViewerTagTabMem) || (!memory && tag == kViewerTagTabChat);
        b.backgroundColor = [UIColor colorWithWhite:(active ? 0.38 : 0.22) alpha:1.0];
    }
}

- (void)dpy_switchTab:(UIButton *)sender {
    [self dpy_showTab:sender.tag == kViewerTagTabMem];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    self.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIView *dim = [[UIView alloc] init];
    dim.tag = kViewerTagDim;
    dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [dim addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dpyClose)]];
    [self.view addSubview:dim];

    UIView *card = [[UIView alloc] init];
    card.tag = kViewerTagCard;
    card.backgroundColor = [UIColor colorWithWhite:0.09 alpha:1.0];
    card.layer.cornerRadius = 16.0;
    card.clipsToBounds = YES;
    [self.view addSubview:card];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"聊天记录管理";
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont boldSystemFontOfSize:17.0];
    [card addSubview:title];

    // 双 Tab：「聊天记录」/「记忆摘要」（记忆状态行打开时默认停在摘要页）
    NSArray *tabs = @[@[@"聊天记录", @(kViewerTagTabChat)], @[@"记忆摘要", @(kViewerTagTabMem)]];
    for (NSArray *spec in tabs) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = ((NSNumber *)spec[1]).integerValue;
        b.backgroundColor = [UIColor colorWithWhite:0.22 alpha:1.0];
        b.layer.cornerRadius = 8.0;
        [b setTitle:spec[0] forState:UIControlStateNormal];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14.0];
        [b addTarget:self action:@selector(dpy_switchTab:) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:b];
    }

    UITextView *body = [[UITextView alloc] init];
    body.tag = kViewerTagBody;
    body.backgroundColor = [UIColor colorWithWhite:0.14 alpha:1.0];
    body.textColor = UIColor.whiteColor;
    body.font = [UIFont systemFontOfSize:13.0];
    body.layer.cornerRadius = 8.0;
    body.editable = NO;
    body.alwaysBounceVertical = YES;
    [card addSubview:body];

    NSArray *labels = @[@"复制", @"清空", @"关闭"];
    NSArray *actions = @[[NSValue valueWithPointer:@selector(copyAll:)],
                         [NSValue valueWithPointer:@selector(clearAll:)],
                         [NSValue valueWithPointer:@selector(dpyCloseTap:)]];
    for (NSUInteger i = 0; i < 3; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = 100 + (NSInteger)i;
        b.backgroundColor = [UIColor colorWithWhite:0.22 alpha:1.0];
        b.layer.cornerRadius = 8.0;
        [b setTitle:labels[i] forState:UIControlStateNormal];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        SEL sel = (SEL)[actions[i] pointerValue];
        [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:b];
    }
    [self dpy_showTab:self.initialMemoryTab];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIView *dim = [self.view viewWithTag:kViewerTagDim];
    UIView *card = [self.view viewWithTag:kViewerTagCard];
    UITextView *body = (UITextView *)[self.view viewWithTag:kViewerTagBody];
    if (!dim || !card || ![body isKindOfClass:[UITextView class]]) return;
    dim.frame = self.view.bounds;
    CGFloat cw = MIN(360.0, self.view.bounds.size.width - 36.0);
    CGFloat ch = MIN(470.0, self.view.bounds.size.height - 130.0);
    card.frame = CGRectMake((self.view.bounds.size.width - cw) / 2.0,
                            (self.view.bounds.size.height - ch) / 2.0, cw, ch);
    UILabel *title = nil;
    for (UIView *sub in card.subviews) if ([sub isKindOfClass:[UILabel class]]) title = (UILabel *)sub;
    title.frame = CGRectMake(16.0, 12.0, cw - 32.0, 24.0);
    CGFloat tw = (cw - 24.0 - 8.0) / 2.0;
    for (NSInteger tag = kViewerTagTabChat; tag <= kViewerTagTabMem; tag++) {
        UIButton *b = (UIButton *)[card viewWithTag:tag];
        if ([b isKindOfClass:[UIButton class]]) {
            b.frame = CGRectMake(12.0 + (tw + 8.0) * (tag - kViewerTagTabChat), 42.0, tw, 30.0);
        }
    }
    body.frame = CGRectMake(12.0, 78.0, cw - 24.0, ch - 128.0);
    CGFloat bw = (cw - 40.0 - 16.0) / 3.0;
    for (NSInteger i = 0; i < 3; i++) {
        UIButton *b = (UIButton *)[card viewWithTag:100 + i];
        if ([b isKindOfClass:[UIButton class]]) {
            b.frame = CGRectMake(12.0 + (bw + 8.0) * i, ch - 42.0, bw, 34.0);
        }
    }
}

- (void)copyAll:(id)sender {
    // 复制当前页（在哪个页就复制哪个页的正文）
    NSString *text = self.currentMemoryTab ? [self dpy_memoryTabText] : [self dpy_chatTabText];
    [UIPasteboard generalPasteboard].string = text;
    dsm_status(self.currentMemoryTab ? @"记忆摘要已复制到剪贴板" : @"聊天记录已复制到剪贴板");
}

- (void)clearAll:(id)sender {
    DPYResetSession(@"聊天记录视图");
    [self dpy_showTab:self.currentMemoryTab];   // 两个页都按清空后的状态重读
}

- (void)dpyCloseTap:(id)sender { [self dpyClose]; }

- (void)dpyClose {
    [self.view removeFromSuperview];
    g_viewerVC = nil;
    dsm_status(@"聊天记录视图已关闭");
}

@end

static void dsm_presentChatViewer(id anchorView, BOOL memoryTab) {
    // 挂到菜单卡片本体：菜单按钮实机可点 = 这个视图链已验证能收触摸。
    // build.43 挂 host.window → 穿透 + respring；build.44 挂 DFYHost.view → view 只有
    // ~100pt（桌宠本体）且尺寸护栏拦住了自己（宿主 view 未就绪）。勿再换挂点。
    UIView *anchor = [anchorView isKindOfClass:[UIView class]] ? (UIView *)anchorView : nil;
    if (!anchor || anchor.bounds.size.width < 120.0) {
        dsm_status(@"无法打开聊天记录视图（菜单卡片未就绪）");
        return;
    }
    if (g_viewerVC) { [g_viewerVC performSelector:@selector(dpyClose)]; }   // 已开着就先关
    DPYChatViewerVC *viewer = [[DPYChatViewerVC alloc] init];
    viewer.initialMemoryTab = memoryTab;
    g_viewerVC = viewer;
    [viewer loadViewIfNeeded];
    viewer.view.frame = anchor.bounds;
    viewer.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [anchor addSubview:viewer.view];
    dsm_status([NSString stringWithFormat:@"聊天记录视图已打开（%@页，卡片 %fx%f，点遮罩或「关闭」退出）",
                memoryTab ? @"记忆摘要" : @"聊天记录",
                anchor.bounds.size.width, anchor.bounds.size.height]);
}

@interface DPYMenuTarget : NSObject
+ (instancetype)shared;
- (void)dpy_menuTap:(UIButton *)sender;
@end

@implementation DPYMenuTarget

+ (instancetype)shared {
    static DPYMenuTarget *target = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        target = [[self alloc] init];
    });
    return target;
}

- (void)dpy_menuTap:(UIButton *)sender {
    @try {
        if (sender.tag == DPYMenuTagSkin) {
            // 只翻 pref，不提供注销：从这里弹的 UIAlertController 在 SpringBoard 里点不动
            // （build.36/37 实机），生效时机留给用户自己注销；标题里写清"注销后切换为 X"
            NSString *next = [DPYSkinPref() isEqualToString:@"claude"] ? @"off" : @"claude";
            DPYSetPref(@"skin", next);
            dsm_status([NSString stringWithFormat:@"菜单：桌宠皮肤 → %@（注销后生效）", next]);
        } else if (sender.tag == DPYMenuTagSkinActions) {
            BOOL on = !DPYSkinActionsOn();
            DPYSetPref(@"skinActions", on ? @"on" : @"off");
            dsm_status([NSString stringWithFormat:@"菜单：Claude 动作自动导入 → %@", on ? @"开" : @"关"]);
        } else if (sender.tag == DPYMenuTagProtocol) {
            NSString *next = [DPYProtocolPref() isEqualToString:@"responses"] ? @"chat" : @"responses";
            DPYSetPref(@"protocol", next);
            dsm_status([NSString stringWithFormat:@"菜单：协议 → %@", next]);
        } else if (sender.tag == DPYMenuTagEngine) {
            NSString *next = [DPYEnginePref() isEqualToString:@"original"] ? @"mirror" : @"original";
            DPYSetPref(@"engine", next);
            dsm_status([NSString stringWithFormat:@"菜单：实现引擎 → %@", next]);
        } else if (sender.tag == DPYMenuTagClearChat) {
            // 清持久化 JSON + 面板内存历史 + 图片绑定 + 摘要缓存（避免老文本/旧摘要残留）
            DPYResetSession(@"桌宠菜单");
        } else if (sender.tag == DPYMenuTagCtx) {
            // 上下文轮数循环：6 → 12 → 20 → 50 → 全部 → 6（0 = 不截断）
            static const NSInteger kRounds[] = {6, 12, 20, 50, 0};
            NSInteger cur = DPYCtxRoundsPref();
            NSInteger next = 6;
            for (NSUInteger i = 0; i < sizeof(kRounds) / sizeof(kRounds[0]); i++) {
                if (kRounds[i] == cur) {
                    next = kRounds[(i + 1) % (sizeof(kRounds) / sizeof(kRounds[0]))];
                    break;
                }
            }
            DPYSetPref(@"ctxRounds", [NSString stringWithFormat:@"%ld", (long)next]);
            dsm_status([NSString stringWithFormat:@"菜单：上下文 → %@",
                        next > 0 ? [NSString stringWithFormat:@"%ld 轮", (long)next] : @"全部"]);
        } else if (sender.tag == DPYMenuTagMemToggle) {
            BOOL on = !DPYAutoCompressOn();
            DPYSetPref(@"autoCompress", on ? @"1" : @"0");
            dsm_status([NSString stringWithFormat:@"菜单：自动记忆压缩 → %@", on ? @"开" : @"关"]);
        } else if (sender.tag == DPYMenuTagMemNow) {
            // build.46：g_lastPanel 是 weak，聊天卡片关闭后面板即释放 → 读到 nil →
            // 「仅 0 条」五连击全是这个（.status 03:43–03:45 实锤）。改从存档（唯一事实源）读。
            NSArray *pairs = DPYChatArchiveLoad();
            if (pairs.count < 6) {
                dsm_status([NSString stringWithFormat:@"记忆压缩：存档仅 %lu 条有效对话，聊满 3 轮再试（保留最近 1 轮）",
                            (unsigned long)pairs.count]);
            } else {
                NSArray *older = [pairs subarrayWithRange:NSMakeRange(0, pairs.count - 2)];   // 保留最近 1 轮
                DPYCompressMemory(older, YES);
            }
            // 拒绝路径也不 return：统一走菜单重建，「点到了」有视觉反馈（build.45 的门槛 return 是无反应元凶之一）
        } else if (sender.tag == DPYMenuTagChatMgr) {
            dsm_presentChatViewer(sender.superview.superview, NO);   // 菜单卡片本体做挂点
            return;
        } else if (sender.tag == DPYMenuTagWebSearch) {
            BOOL on = !DPYWebSearchOn();
            DPYSetPref(@"webSearch", on ? @"1" : @"0");
            dsm_status([NSString stringWithFormat:@"菜单：联网搜索 → %@", on ? @"开" : @"关"]);
        } else if (sender.tag == DPYMenuTagMaxTokens) {
            // chat 协议回复字数上限：512 → 2048 → 4096 → 8192 → 512 循环（默认 4096）
            static const NSInteger kToks[] = {512, 2048, 4096, 8192};
            NSInteger cur = [DPYPref(@"maxTokens") respondsToSelector:@selector(integerValue)]
                ? [(id)DPYPref(@"maxTokens") integerValue] : 4096;
            if (cur <= 0) cur = 4096;
            NSInteger next = kToks[0];
            for (NSUInteger i = 0; i < sizeof(kToks) / sizeof(kToks[0]); i++) {
                if (kToks[i] == cur) {
                    next = kToks[(i + 1) % (sizeof(kToks) / sizeof(kToks[0]))];
                    break;
                }
            }
            DPYSetPref(@"maxTokens", [NSString stringWithFormat:@"%ld", (long)next]);
            dsm_status([NSString stringWithFormat:@"菜单：回复字数 → %ld（chat 协议生效）", (long)next]);
        } else if (sender.tag == DPYMenuTagMore) {
            // 折叠/展开高级行（上下文/压缩/清除/皮肤）
            BOOL advanced = DPYMenuAdvancedOn();
            DPYSetPref(@"menuAdvanced", advanced ? @"0" : @"1");
            dsm_status([NSString stringWithFormat:@"菜单：高级项 → %@", advanced ? @"收起" : @"展开"]);
        } else {
            return;
        }
        // 按钮在 dfyStack（UIStackView）里，stack 的 superview 即菜单；重建后标题即新状态
        id menu = sender.superview.superview;
        ((void (*)(id, SEL))objc_msgSend)(menu, sel_registerName("dfy_rebuild"));
    } @catch (NSException *e) {
        dsm_status([NSString stringWithFormat:@"菜单异常: %@", e]);
    }
}

@end

static void dsm_menu_row(id menu, NSString *title, NSInteger tag) {
    ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(menu, sel_registerName("dfy_button:tag:"),
                                                     title, tag);
    id stack = ((id (*)(id, SEL))objc_msgSend)(menu, sel_registerName("dfyStack"));
    UIView *last = [stack isKindOfClass:[UIStackView class]]
        ? ((UIStackView *)stack).arrangedSubviews.lastObject : nil;
    if ([last isKindOfClass:[UIButton class]]) {
        UIButton *button = (UIButton *)last;
        [button removeTarget:menu action:sel_registerName("dfy_choose:")
             forControlEvents:UIControlEventAllEvents];
        [button addTarget:[DPYMenuTarget shared] action:@selector(dpy_menuTap:)
             forControlEvents:UIControlEventTouchUpInside];
    }
}

static IMP dsm_orig_menuRebuild = NULL;

static void dsm_hooked_menuRebuild(id menu, SEL _cmd) {
    ((void (*)(id, SEL))dsm_orig_menuRebuild)(menu, _cmd);
    @try {
        // 子页面（间隔 / 心情 / 返回）不追加
        if (DPYFlag(menu, "dfyIntervals") || DPYFlag(menu, "dfyMoods")) return;
        // 原版「碎碎念」组整体下架（设置面板已有入口，菜单腾位）：
        // C0 起按钮按 tag 下架（REVERSE-DOSSIER §1.2 实锤 0x6b=碎碎念开关、0x6c=听一句；
        // 按钮标题动态变体「碎碎念：开/关」对标题过滤脆弱）；组标题是静态 UILabel 文案
        // （不含动态值），标题含「碎碎念」的 UILabel 一并移除。两判据互补，任一命中即删。
        id stackView = ((id (*)(id, SEL))objc_msgSend)(menu, sel_registerName("dfyStack"));
        if ([stackView isKindOfClass:[UIStackView class]]) {
            for (UIView *row in [((UIStackView *)stackView).arrangedSubviews copy]) {
                BOOL remove = NO;
                if ([row isKindOfClass:[UIButton class]]) {
                    NSInteger tag = ((UIButton *)row).tag;
                    remove = (tag == 0x6b || tag == 0x6c);
                } else if ([row isKindOfClass:[UILabel class]]) {
                    NSString *text = ((UILabel *)row).text;
                    remove = [text isKindOfClass:[NSString class]] &&
                             [text rangeOfString:@"碎碎念"].location != NSNotFound;
                }
                if (remove) {
                    [((UIStackView *)stackView) removeArrangedSubview:row];
                    [row removeFromSuperview];
                }
            }
        }
        ((void (*)(id, SEL, id))objc_msgSend)(menu, sel_registerName("dfy_heading:"), @"AI 增强");
        // v6 布局原则（用户定案）：一个设置只出现一次。设置面板 = 一次性配置（协议 /
        // 引擎 / 字数 / 联网 / 自动压缩 / 上下文）；桌宠菜单只留即时操作与桌宠专属项
        // （皮肤 / 聊天记录 / 立即压缩 / 清除）。不再有折叠行。
        if (DPYSkinDir()) {
            BOOL claudeNow = [DPYBootSkin() isEqualToString:@"claude"];
            BOOL claudeNext = [DPYSkinPref() isEqualToString:@"claude"];
            NSString *skinTitle = nil;
            if (claudeNow == claudeNext) {
                skinTitle = [NSString stringWithFormat:@"桌宠皮肤：%@", claudeNow ? @"Claude" : @"鲸鱼娘"];
            } else {
                // 待生效状态：再点一下可取消，不提供注销入口
                skinTitle = [NSString stringWithFormat:@"桌宠皮肤：注销后切换为 %@", claudeNext ? @"Claude" : @"鲸鱼娘"];
            }
            dsm_menu_row(menu, skinTitle, DPYMenuTagSkin);
            if (claudeNext) {
                // Claude 皮肤的动作自动导入是皮肤配套项 → 归桌宠侧，仅在选了 Claude 时出现
                dsm_menu_row(menu, [NSString stringWithFormat:@"Claude 动作自动导入：%@",
                                    DPYSkinActionsOn() ? @"开" : @"关"], DPYMenuTagSkinActions);
            }
        }
        dsm_menu_row(menu, @"聊天记录管理", DPYMenuTagChatMgr);
        dsm_menu_row(menu, @"立即压缩记忆", DPYMenuTagMemNow);
        // 摘要查看入口不单列：聊天记录管理视图里就有双 Tab（build.48 用户定案）
        dsm_menu_row(menu, @"清除聊天记录与图片", DPYMenuTagClearChat);
        ((void (*)(id, SEL))objc_msgSend)(menu, sel_registerName("dfy_place"));
    } @catch (NSException *e) {
        DPYDiagLine([NSString stringWithFormat:@"menu append exception: %@", e]);
    }
}

// ============================================================
#pragma mark - C0：官方聊天面板「更多」菜单（v6 起不再追加开关）
// ============================================================
//
// build.48–64 曾往官方 dfy_more_ 表（≥8 动作 + 含破坏性项识别）追加「联网搜索 /
// 自动记忆压缩」两个开关。v6 用户定案「一个设置只出现一次」：这两个开关并入设置面板
// （供应商页 / 聊天节），面板侧入口随之删除。官方 dfy_presentSheet:sender: 不再挂钩；
// 识别特征（REVERSE-DOSSIER §4.4/§5.4）保留在此备查。


// ============================================================
#pragma mark - Claude 全量动作自动导入（skin=claude → 批量补齐 ImportedActions）
// ============================================================
//
// 效仿鲸鱼基础包的批量下载：skin=claude 且 skinActions 未显式关闭时，把侧车 166 条
// 逐条喂给 -[DFYFrameImportStore importURLString:...]（与动作库多选导入同一管线），
// 走 fork Releases 直链。去重直接问 store（installedActionIdentifiers）——不要读
// current.json：那个根路径在 roothide 下过 jbroot()，字面量路径永远读不到（build.35
// 每次都"166 to import"的根因）。失败的条目本轮最多重试 3 次，断网时等 30 秒。

static void DPYBatchStep(NSMutableArray *pending, NSInteger total, NSMutableDictionary *attempts,
                          NSInteger done, NSInteger failed) {
    if (pending.count == 0) {
        DPYDiagLine([NSString stringWithFormat:@"skin actions batch: done ok=%ld failed=%ld of %ld",
                     (long)done, (long)failed, (long)total]);
        dsm_status([NSString stringWithFormat:@"claude 动作批量导入完成 %ld/%ld",
                    (long)done, (long)total]);
        return;
    }
    id store = DPYSharedStore();
    if (!store) { DPYDiagLine(@"skin actions batch: no store"); return; }

    // 让路：store 还在事务里时不插队。上一条的 completion 可能先于 cleanJob: 到达，
    // 所以前几下密轮询（不拖慢批量节奏），之后按 2 秒等用户在动作库里的手动导入，约 10 分钟放弃
    static NSInteger busyWaits = 0;
    if (DPYFlag(store, "importing")) {
        busyWaits++;
        if (busyWaits > 300) {
            DPYDiagLine(@"skin actions batch: store busy too long, abort");
            return;
        }
        double delay = busyWaits <= 10 ? 0.3 : 2.0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try { DPYBatchStep(pending, total, attempts, done, failed); } @catch (NSException *e) {
                DPYDiagLine([NSString stringWithFormat:@"skin batch exception: %@", e]);
            }
        });
        return;
    }
    busyWaits = 0;

    NSDictionary *entry = pending.firstObject;
    [pending removeObjectAtIndex:0];
    NSString *clip = entry[@"clip"];
    NSDictionary *pkg = entry[@"package"];
    unsigned long long bytes = [pkg[@"bytes"] isKindOfClass:[NSNumber class]]
        ? [pkg[@"bytes"] unsignedLongLongValue] : 0;
    void (^completion)(NSError *) = ^(NSError *error) {
        NSInteger ok = done, bad = failed;
        double delay = 0.1;
        if (error) {
            NSInteger tries = [attempts[clip] unsignedIntegerValue] + 1;
            attempts[clip] = @(tries);
            DPYDiagLine([NSString stringWithFormat:@"skin batch %@ FAIL(%ld): %@ (code %ld)",
                         clip, (long)tries, error.localizedDescription ?: @"?", (long)error.code]);
            if (tries <= 3) {
                [pending addObject:entry];
            } else {
                bad++;
            }
            delay = (error.code == NSURLErrorNotConnectedToInternet) ? 30.0 : (tries >= 2 ? 15.0 : 3.0);
        } else {
            ok++;
            if (ok % 10 == 0 || ok == total) {
                DPYDiagLine([NSString stringWithFormat:@"skin actions batch: %ld/%ld", (long)ok, (long)total]);
            }
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try { DPYBatchStep(pending, total, attempts, ok, bad); } @catch (NSException *e) {
                DPYDiagLine([NSString stringWithFormat:@"skin batch exception: %@", e]);
            }
        });
    };
    ((void (*)(id, SEL, NSString *, id, NSString *, unsigned long long,
               void (^)(double), void (^)(NSError *)))objc_msgSend)(
        store,
        sel_registerName("importURLString:forAction:expectedSHA256:expectedBytes:progress:completion:"),
        pkg[@"url"], clip, pkg[@"sha256"], bytes, ^(double progress){}, [completion copy]);
}

/// 等 store 扫完指针（restored）再读已装清单，否则会把已装的当缺的全量重导
static void DPYBatchWhenRestored(NSInteger waits) {
    id store = DPYSharedStore();
    if (!store) return;
    if (!DPYFlag(store, "restored")) {
        // 动作多时 restoreAtEpoch: 要逐代次重校验，实机 183 个超过 60 秒 → 放宽到约 5 分钟
        if (waits >= 150) {
            DPYDiagLine(@"skin actions batch: store not restored, skip");
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try { DPYBatchWhenRestored(waits + 1); } @catch (NSException *e) {
                DPYDiagLine([NSString stringWithFormat:@"skin batch exception: %@", e]);
            }
        });
        return;
    }
    NSMutableArray *pending = [NSMutableArray array];
    NSSet *have = [NSSet set];
    id installed = ((id (*)(id, SEL))objc_msgSend)(store, sel_registerName("installedActionIdentifiers"));
    if ([installed isKindOfClass:[NSArray class]]) have = [NSSet setWithArray:installed];
    for (NSDictionary *e in DPYClaudeCatalogEntries()) {
        NSString *clip = e[@"clip"];
        if (![have containsObject:clip] && [e[@"package"][@"url"] isKindOfClass:[NSString class]]) {
            [pending addObject:e];
        }
    }
    NSInteger total = (NSInteger)pending.count;
    DPYDiagLine([NSString stringWithFormat:@"skin actions batch: %ld to import (installed=%lu)",
                 (long)total, (unsigned long)have.count]);
    if (total == 0) return;
    dsm_status([NSString stringWithFormat:@"claude 动作批量导入开始 %ld 条", (long)total]);
    DPYBatchStep(pending, total, [NSMutableDictionary dictionary], 0, 0);
}

static void DPYStartBatchImport(void) {
    // 全部准备/读取延迟到主队列 + @try：constructor 里任何异常都是开机安全模式
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
            if ([bid isEqualToString:@"com.minis.dafeiyupet"]) return;   // 只在 SpringBoard 侧
            if (![DPYBootSkin() isEqualToString:@"claude"]) return;
            id toggle = DPYPref(@"skinActions");
            if ([toggle isKindOfClass:[NSString class]] &&
                [(NSString *)toggle caseInsensitiveCompare:@"off"] == NSOrderedSame) return;
            if ([toggle isKindOfClass:[NSNumber class]] && ![toggle boolValue]) return;
            if (DPYClaudeCatalogEntries().count == 0) return;
            DPYBatchWhenRestored(0);
        } @catch (NSException *e) {
            DPYDiagLine([NSString stringWithFormat:@"skin batch exception: %@", e]);
        }
    });
}

// ============================================================
#pragma mark - 安装（DFYAI/DFYChatPanel 由主包提供，加载顺序不定 → 重试）
// ============================================================

static void dsm_install(void);

static BOOL dsm_swizzle(Class cls, const char *selector, IMP replacement, IMP *storage) {
    if (!cls) return NO;
    Method method = class_getInstanceMethod(cls, sel_registerName(selector));
    if (!method) return NO;
    if (!*storage) {
        *storage = method_getImplementation(method);
        method_setImplementation(method, replacement);
    }
    return YES;
}

// 官方聊天面板「···」→「新对话」（UIAlertAction，样式 2 破坏性项，标题 CFString@0x91468）：
// 官方处理器只清面板内存，不碰我们的存档 / 摘要 / 图片仓库——下次开面板存档把旧对话重建回来、
// 摘要继续注入（build.68 实机）。在 UIAlertAction 创建处包一层：仅 dfy_more: 调用期间、标题
// 精确匹配才包；点击时先整会话重置，再走官方处理器。
static IMP dsm_orig_more = NULL;
static IMP dsm_orig_actionTitle = NULL;
static BOOL g_inChatMore = NO;

static id dsm_hooked_actionTitle(id cls, SEL _cmd, NSString *title, NSInteger style,
                                 void (^handler)(UIAlertAction *)) {
    if (g_inChatMore && [title isKindOfClass:[NSString class]] && [title isEqualToString:@"新对话"]) {
        // 主包传来的 block 参数：异步使用前显式 copy（build.22 栈块实锤）
        void (^handlerCopy)(UIAlertAction *) = [handler copy];
        return ((id (*)(id, SEL, id, NSInteger, id))dsm_orig_actionTitle)(
            cls, _cmd, title, style, ^(UIAlertAction *action) {
                DPYResetSession(@"官方新对话");
                if (handlerCopy) handlerCopy(action);
            });
    }
    return ((id (*)(id, SEL, id, NSInteger, id))dsm_orig_actionTitle)(cls, _cmd, title, style, handler);
}

static void dsm_hooked_more(id self, SEL _cmd, id sender) {
    g_inChatMore = YES;
    @try {
        if (dsm_orig_more) ((void (*)(id, SEL, id))dsm_orig_more)(self, _cmd, sender);
    } @finally {
        g_inChatMore = NO;
    }
}

static void dsm_install(void) {
    static NSInteger rounds = 0;
    static BOOL diagLogged = NO;
    BOOL pending = NO;

    // catalog / 皮肤管线钩子：类在官方 dylib 里，加载顺序不定 → 没到齐就半秒后重试
    // （dsm_swizzle 已挂钩时自动跳过，重试轮里重复调用无害）
    pending |= !dsm_swizzle(objc_getClass("DFYActionCatalogLoader"), "initWithCompletion:",
                            (IMP)dsm_hooked_loaderInit, &dsm_orig_loaderInit);
    Class storeCls = objc_getClass("DFYFrameImportStore");
    pending |= !dsm_swizzle(storeCls, "validatedImports:",
                            (IMP)dsm_hooked_validatedImports, &dsm_orig_validatedImports);
    pending |= !dsm_swizzle(storeCls,
                            "importURLString:forAction:expectedSHA256:expectedBytes:progress:completion:",
                            (IMP)dsm_hooked_importURLString, &dsm_orig_importURLString);
    // 本地直喂与解析器过滤（两侧都挂：App 侧地图为空时钩子只是直通）
    pending |= !dsm_swizzle(storeCls, "URLSession:task:didCompleteWithError:",
                            (IMP)dsm_hooked_storeDidComplete, &dsm_orig_storeDidComplete);
    pending |= !dsm_swizzle(objc_getClass("DFYActionSourceResolver"), "updateSnapshots:",
                            (IMP)dsm_hooked_resolverUpdateSnapshots, &dsm_orig_resolverUpdateSnapshots);
    pending |= !dsm_swizzle(objc_getClass("DFYAssets"), "rootPath",
                            (IMP)dsm_hooked_rootPath, &dsm_orig_rootPath);
    // 皮肤独立基础包仓库是类方法 → 挂在 metaclass 的方法表上（class_getInstanceMethod 拿不到）。
    // 两侧都挂：App 内的动作库也读 base 层，跟 SpringBoard 看同一个仓库才不会两副面孔
    if (storeCls) {
        Method storeMethod = class_getClassMethod(storeCls, sel_registerName("baseActionsStore"));
        if (storeMethod && !dsm_orig_baseStore) {
            dsm_orig_baseStore = method_getImplementation(storeMethod);
            method_setImplementation(storeMethod, (IMP)dsm_hooked_baseStore);
        }
        if (!dsm_orig_baseStore) pending = YES;
    }

    // 聊天引擎、基础包安装、长按菜单只在 SpringBoard 侧（App 二进制没有这些类，别在 App 里空转重试）
    NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
    BOOL appSide = [bid isEqualToString:@"com.minis.dafeiyupet"];
    if (!appSide) {
        pending |= !dsm_swizzle(objc_getClass("DFYBaseActions"), "configureWithCatalogPath:",
                                (IMP)dsm_hooked_baseConfigure, &dsm_orig_baseConfigure);
        pending |= !dsm_swizzle(objc_getClass("DFYPetMenu"), "dfy_rebuild",
                                (IMP)dsm_hooked_menuRebuild, &dsm_orig_menuRebuild);
        // v6：C0 聊天面板 more 菜单的联网/压缩开关已并入设置面板，不再挂钩
        // 官方 dylib 晚到时，configure 可能发生在挂钩之前 → 兜一次起点。
        // 延迟 5 秒再碰 shared：constructor 里提前初始化官方单例的时序风险不值得冒
        static BOOL baseKick = NO;
        if (dsm_orig_baseConfigure && !baseKick) {
            baseKick = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @try {
                    id base = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("DFYBaseActions"),
                                                              sel_registerName("shared"));
                    DPYBaseStart(base);
                } @catch (NSException *e) {
                    DPYDiagLine([NSString stringWithFormat:@"base kick exception: %@", e]);
                }
            });
        }
    }

    if (storeCls && !diagLogged) {
        diagLogged = YES;
        DPYDiagLine([NSString stringWithFormat:@"diag on: store hooked (sidecar=%lu, skinDir=%@, baseStore=%@)",
                     (unsigned long)DPYClaudeCatalogEntries().count,
                     DPYSkinDir() ? @"yes" : @"no",
                     dsm_orig_baseStore ? @"hooked" : @"official"]);
        DPYDiagPreferenceLoader();   // B0：设置.app 入口缺失诊断
    }

    // 20 秒还没到齐就不再等（官方包没装时不至于每半秒空转一次）
    rounds++;
    if (pending && rounds < 40) {
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                         dispatch_get_main_queue(), NULL, (dispatch_function_t)dsm_install);
        return;
    }
    if (appSide) {
        dsm_status([NSString stringWithFormat:@"app side: catalog hooks installed (%@)",
                    pending ? @"partial" : @"ok"]);
        return;
    }
    Class aiCls = objc_getClass("DFYAI");
    if (!dsm_swizzle(aiCls, "request:history:complete:", (IMP)dsm_hooked_request, &dsm_orig_request)) {
        pending = YES;
    }

    Class panelCls = objc_getClass("DFYChatPanel");
    if (!dsm_swizzle(panelCls, "dfy_presentChatText:reply:", (IMP)dsm_hooked_presentChatText, &dsm_orig_presentChatText)) {
        pending = YES;
    }
    if (!dsm_swizzle(panelCls, "dfy_paste", (IMP)dsm_hooked_dfy_paste, &dsm_orig_dfy_paste)) {
        pending = YES;
    }
    if (!dsm_swizzle(panelCls, "dfyPaste", (IMP)dsm_hooked_dfyPaste, &dsm_orig_dfyPaste)) {
        pending = YES;
    }
    if (!dsm_swizzle(panelCls, "sendMessage:", (IMP)dsm_hooked_sendMessage, &dsm_orig_sendMessage)) {
        pending = YES;
    }
    // 待办1/2/5：键盘避让的焦点跟踪、发送气泡缩略图的对齐、历史图片标记、聊天记录续接
    if (!dsm_swizzle(panelCls, "initWithFrame:", (IMP)dsm_hooked_panelInit, &dsm_orig_panelInit)) {
        pending = YES;
    }
    if (!dsm_swizzle(panelCls, "dfy_layoutChatContents", (IMP)dsm_hooked_layoutChatContents,
                    &dsm_orig_layoutChatContents)) {
        pending = YES;
    }
    if (!dsm_swizzle(panelCls, "dfy_renderHistory", (IMP)dsm_hooked_renderHistory, &dsm_orig_renderHistory)) {
        pending = YES;
    }
    if (!dsm_swizzle(panelCls, "dfy_more:", (IMP)dsm_hooked_more, &dsm_orig_more)) {
        pending = YES;
    }
    // 类方法挂 metaclass；是全局钩子，但入口第一句就是 g_inChatMore 判断，平时零开销
    if (!dsm_orig_actionTitle) {
        Method actionMethod = class_getClassMethod([UIAlertAction class],
                                                   @selector(actionWithTitle:style:handler:));
        if (actionMethod) {
            dsm_orig_actionTitle = method_getImplementation(actionMethod);
            method_setImplementation(actionMethod, (IMP)dsm_hooked_actionTitle);
            dsm_status(@"hooked: UIAlertAction actionWithTitle:style:handler:（只包官方「新对话」）");
        }
    }
    if (!dsm_swizzle(panelCls, "textViewDidBeginEditing:", (IMP)dsm_hooked_textDidBegin, &dsm_orig_textDidBegin)) {
        pending = YES;
    }
    if (!dsm_swizzle(panelCls, "textViewDidEndEditing:", (IMP)dsm_hooked_textDidEnd, &dsm_orig_textDidEnd)) {
        pending = YES;
    }
    static BOOL kbObserverOn = NO;
    if (!kbObserverOn) {
        kbObserverOn = YES;
        g_kbObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIKeyboardWillChangeFrameNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) { dsm_kbWillChangeFrame(note); }];
        dsm_status(@"键盘避让：已注册");
    }

    if (!pending) {
        dsm_status([NSString stringWithFormat:
                    @"hooked: DFYAI + DFYChatPanel + 皮肤管线 (engine=%@, protocol=%@, skin=%@)",
                    DPYEnginePref(), DPYProtocolPref(), DPYBootSkin()]);
        return;
    }

    // 兜底重试也要有上限（发热排查定案：这条尾巴原先无上限，官方 dylib 缺类时会 0.5s 空转到底）
    if (rounds >= 80) {
        dsm_status(@"hooked: 40s 内仍有类缺失，停止重试（剩余钩子本次不生效）");
        return;
    }
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), NULL, (dispatch_function_t)dsm_install);
}

// ============================================================
#pragma mark - v5：设置.app 侧——加载 Prefs bundle（PL 独立入口已删）
// ============================================================
// 入口 plist 已删除（用户定案：官方面板注入已实机验证，重复入口下线），
// PreferenceLoader 不再加载我们的 DafeiyuPetAIPrefs.bundle → 由本 dylib 在
// Settings 进程里手动加载：RootHide jbroot() API → <jbroot>/Library/PreferenceBundles/…，
// 字面量路径兜底。bundle 构造器（DafeiyuPetAIPrefs.mm）自装注入钩子并记 .prefs.diag。

static void DPYSettingsDiag(NSString *line) {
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

static void dsm_loadPrefsBundle(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            NSMutableArray *paths = [NSMutableArray array];
            // RootHide jbroot() API（文档签名 const char *jbroot(const char *path)）
            typedef const char *(*jbr_t)(const char *);
            jbr_t jbr = (jbr_t)dlsym(RTLD_DEFAULT, "jbroot");
            if (jbr) {
                const char *r = jbr("/Library/PreferenceBundles/DafeiyuPetAIPrefs.bundle");
                if (r) [paths addObject:[NSString stringWithUTF8String:r]];
            }
            [paths addObject:@"/Library/PreferenceBundles/DafeiyuPetAIPrefs.bundle"];
            for (NSString *p in paths) {
                NSBundle *b = [NSBundle bundleWithPath:p];
                if (!b) continue;
                BOOL loaded = [b isLoaded];
                if (!loaded) {
                    NSError *err = nil;
                    loaded = [b loadAndReturnError:&err];
                    if (!loaded) {
                        DPYSettingsDiag([NSString stringWithFormat:@"settings: Prefs bundle 加载失败（%@）%@", p,
                                         err ? [NSString stringWithFormat:@"：%@", err.localizedDescription] : @""]);
                        continue;
                    }
                }
                DPYSettingsDiag([NSString stringWithFormat:@"settings: Prefs bundle 已加载（%@）", p]);
                return;
            }
            DPYSettingsDiag(@"settings: Prefs bundle 未找到（jbroot 与字面量路径均无）");
        } @catch (NSException *e) {
            DPYSettingsDiag([NSString stringWithFormat:@"settings: 加载异常 %@", e]);
        }
    });
}

__attribute__((constructor))
static void dsm_init(void) {
    @try {
        NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
        // v5：Settings 侧只加载注入器 bundle，桌宠侧链路（引擎/皮肤/菜单钩子）全部跳过
        if ([bid isEqualToString:@"com.apple.Preferences"]) {
            dsm_loadPrefsBundle();
            return;
        }
        dsm_status(@"loaded: DafeiyuPetAI（复原引擎版）");
        // 回环包源线程已退役删除；皮肤负载不再随包发布（转向鲸鱼娘）
        DPYStartBatchImport();
    } @catch (NSException *e) {
        dsm_status([NSString stringWithFormat:@"ctor exception: %@", e]);
    }
    dsm_install();
}

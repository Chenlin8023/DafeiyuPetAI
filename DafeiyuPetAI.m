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
//    8. 桌宠长按菜单「AI 增强」节：桌宠皮肤 / 协议 / 引擎（设置.app 的入口在这台设备上不显示）
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <arpa/inet.h>
#import <dlfcn.h>
#import <errno.h>
#import <netinet/in.h>
#import <pthread.h>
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
#pragma mark - 偏好（只读写自己的域，绝不碰主包 plist）
// ============================================================

static id _Nullable DPYPref(NSString *key) {
    return (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                           (__bridge CFStringRef)kPrefsDomain);
}

static NSString *DPYProtocolPref(void) {
    id value = DPYPref(@"protocol");
    if ([value isKindOfClass:[NSString class]]) {
        if ([(NSString *)value caseInsensitiveCompare:@"responses"] == NSOrderedSame) return @"responses";
        if ([(NSString *)value caseInsensitiveCompare:@"chat"] == NSOrderedSame) return @"chat";
    }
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
    id value = DPYPref(@"engine");
    if ([value isKindOfClass:[NSString class]] &&
        [(NSString *)value caseInsensitiveCompare:@"original"] == NSOrderedSame) {
        return @"original";
    }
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
#pragma mark - 图片选择（复用粘贴按钮位）
// ============================================================

@interface DSMPickerDelegate : NSObject <UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@end

@implementation DSMPickerDelegate
- (void)imagePickerController:(UIImagePickerController *)picker
didFinishPickingMediaWithInfo:(NSDictionary<NSString *, id> *)info {
    UIImage *image = info[UIImagePickerControllerOriginalImage];
    NSData *data = DPYCompressImage(image);
    if (data.length) {
        [[DPYImageStore shared] attachPendingImage:data];
        dsm_showThumbnail(image);
    } else {
        dsm_status(@"图片读取或压缩失败");
    }
    [picker dismissViewControllerAnimated:YES completion:nil];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}
@end

static void dsm_presentImagePicker(void) {
    Class hostCls = objc_getClass("DFYHost");
    id host = hostCls ? ((id (*)(id, SEL))objc_msgSend)((id)hostCls, sel_registerName("shared")) : nil;
    id window = host ? ((id (*)(id, SEL))objc_msgSend)(host, sel_registerName("window")) : nil;
    UIViewController *root = window ? ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("rootViewController")) : nil;
    if (!root) root = [UIApplication sharedApplication].keyWindow.rootViewController;

    static DSMPickerDelegate *delegate = nil;
    if (!delegate) delegate = [DSMPickerDelegate new];

    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.delegate = delegate;
    if (root) {
        [root presentViewController:picker animated:YES completion:nil];
        dsm_status(@"打开相册选择图片");
    } else {
        dsm_status(@"无法找到宿主视图控制器");
    }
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
#pragma mark - swizzle：DFYAI request:history:complete:
// ============================================================

static IMP dsm_orig_request = NULL;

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

    dsm_status([NSString stringWithFormat:@"engine: %@ (protocol=%@%@)",
                @"mirror", protocol, hasPendingImage ? @", 带图" : @""]);

    NSURLSessionDataTask *task = [ai request:text history:history complete:^(id content, NSError *error) {
        if ([content isKindOfClass:[NSString class]]) {
            content = DPYProcessReplyText(content);
        }
        if (completionBlock) {
            completionBlock(content, error);
        }
        if (error) {
            dsm_status([NSString stringWithFormat:@"mirror fail: (code %ld) %@",
                        (long)error.code, error.localizedDescription ?: @"?"]);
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
    if (!reply) {
        // 用户消息开始展示 = 上一轮选项已过期
        DPYRemoveOptions();
        ((void (*)(id, SEL, id, bool))dsm_orig_presentChatText)(self, _cmd, text, reply);
        return;
    }

    // 引擎已剥离的暂存优先；否则从正文里就地解析（original 路径兜底）。
    NSDictionary *json = g_pendingOptions;
    g_pendingOptions = nil;
    if (!json) json = DPYParseOptionsJSON(text);

    if (!json) {
        ((void (*)(id, SEL, id, bool))dsm_orig_presentChatText)(self, _cmd, text, reply);
        return;
    }

    id message = json[@"message"];
    NSString *clean = [message isKindOfClass:[NSString class]] && [message length]
        ? message
        : DPYStripOptionsJSON(text);
    dsm_status([NSString stringWithFormat:@"present options: %lu 项",
                (unsigned long)[json[@"options"] count]]);

    ((void (*)(id, SEL, id, bool))dsm_orig_presentChatText)(self, _cmd, clean.length ? clean : @"（请选择）", reply);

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
            if (!error && actions.count) {
                NSArray *extra = DPYClaudeCatalogEntries();
                if (extra.count) {
                    NSMutableArray *merged = [actions mutableCopy];
                    [merged addObjectsFromArray:extra];
                    dsm_status([NSString stringWithFormat:@"catalog merged: official=%lu + claude=%lu",
                                (unsigned long)actions.count, (unsigned long)extra.count]);
                    actions = merged;
                }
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

static NSInteger g_skinServerPort = 0;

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

static void DPYSetPref(NSString *key, NSString *value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFTypeRef)value,
                             (__bridge CFStringRef)kPrefsDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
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
    if (!skin) skin = DPYSkinPref();
    return skin;
}

// 2 MiB 级响应 send() 可能短写，必须循环发完
static BOOL dsm_send_all(int c, const void *bytes, size_t length) {
    const char *p = (const char *)bytes;
    while (length > 0) {
        ssize_t n = send(c, p, length, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (n == 0) return NO;
        p += n;
        length -= (size_t)n;
    }
    return YES;
}

static void *dsm_skin_server_main(void *arg) {
    int fd = (int)(intptr_t)arg;
    for (;;) {
        int c = accept(fd, NULL, NULL);
        if (c < 0) continue;
        @autoreleasepool {
            // 请求头可能分片，收到空行为止
            char buf[4096];
            size_t used = 0;
            BOOL complete = NO;
            while (used < sizeof(buf) - 1) {
                ssize_t n = recv(c, buf + used, sizeof(buf) - 1 - used, 0);
                if (n <= 0) break;
                used += (size_t)n;
                buf[used] = '\0';
                if (memmem(buf, used, "\r\n\r\n", 4) || memmem(buf, used, "\n\n", 2)) {
                    complete = YES;
                    break;
                }
            }
            // 只认 GET /<clip>.zip；charset 无 '/'，天然免目录遍历
            char path[128] = {0};
            NSData *data = nil;
            if (complete &&
                sscanf(buf, "GET /%127[a-z0-9.-] HTTP", path) == 1 &&
                strlen(path) > 4 && strcmp(path + strlen(path) - 4, ".zip") == 0) {
                NSString *file = [DPYSkinDir() stringByAppendingPathComponent:
                                  [NSString stringWithFormat:@"packages/%s", path]];
                data = [NSData dataWithContentsOfFile:file];
            }
            if (data) {
                NSString *head = [NSString stringWithFormat:
                                  @"HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\n"
                                  "Content-Length: %lu\r\nConnection: close\r\n\r\n",
                                  (unsigned long)data.length];
                const char *headBytes = head.UTF8String;
                BOOL ok = dsm_send_all(c, headBytes, strlen(headBytes)) &&
                          dsm_send_all(c, data.bytes, data.length);
                DPYDiagLine([NSString stringWithFormat:@"skin server: GET %s -> %@ (%lu bytes)",
                             path, ok ? @"200" : @"send failed", (unsigned long)data.length]);
            } else {
                static const char kNotFound[] =
                    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                dsm_send_all(c, kNotFound, sizeof(kNotFound) - 1);
                DPYDiagLine([NSString stringWithFormat:@"skin server: GET %s -> 404",
                             path[0] ? path : "?"]);
            }
            close(c);
        }
    }
    return NULL;
}

static void DPYStartSkinServer(void) {
    NSString *skin = DPYSkinDir();
    if (!skin) {
        DPYDiagLine(@"skin server: dir missing, not started");
        return;
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { DPYDiagLine(@"skin server: socket failed"); return; }
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 8) != 0) {
        close(fd);
        DPYDiagLine(@"skin server: bind/listen failed");
        return;
    }
    socklen_t alen = sizeof(addr);
    getsockname(fd, (struct sockaddr *)&addr, &alen);
    g_skinServerPort = ntohs(addr.sin_port);
    pthread_t tid;
    if (pthread_create(&tid, NULL, dsm_skin_server_main, (void *)(intptr_t)fd) != 0) {
        close(fd);
        g_skinServerPort = 0;
        DPYDiagLine(@"skin server: pthread_create failed");
        return;
    }
    pthread_detach(tid);
    DPYDiagLine([NSString stringWithFormat:@"skin server: 127.0.0.1:%ld root=%@",
                (long)g_skinServerPort, skin]);
    dsm_status([NSString stringWithFormat:@"skin server on :%ld", (long)g_skinServerPort]);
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

static void dsm_hooked_resolverUpdateSnapshots(id self, SEL _cmd, id snapshots) {
    id filtered = snapshots;
    if ([DPYBootSkin() isEqualToString:@"claude"] && [snapshots isKindOfClass:[NSDictionary class]]) {
        // 过滤集 = 皮肤 catalog 的 16 个 clip id ∪ plist 的 17 个行为短 id：
        // 鲸鱼娘包无论以 clip id 还是短 id 为键进过公共仓库，都不再进解析器
        NSMutableSet *drop = [NSMutableSet setWithArray:DPYSkinBaseTags().allValues];
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:
                               [DPYSkinDir() stringByAppendingPathComponent:@"basic-webp.plist"]];
        if ([plist isKindOfClass:[NSDictionary class]]) {
            [drop addObjectsFromArray:plist.allKeys];
        }
        if (drop.count) {
            NSMutableDictionary *kept = [(NSDictionary *)snapshots mutableCopy] ?: [NSMutableDictionary dictionary];
            NSUInteger removed = 0;
            for (NSString *key in [(NSDictionary *)snapshots allKeys]) {
                if ([drop containsObject:key]) {
                    [kept removeObjectForKey:key];
                    removed++;
                }
            }
            if (removed) {
                DPYDiagLine([NSString stringWithFormat:@"resolver feed: 过滤 %lu 个鲸鱼娘条目（Claude 生效）",
                             (unsigned long)removed]);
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
// 桌宠长按菜单：「AI 增强」节（皮肤 / 协议 / 引擎）
// ------------------------------------------------------------
//
// 设置.app 的 PreferenceLoader 入口在这台设备上从没显示过。官方长按菜单 DFYPetMenu 是
// UIScrollView + UIStackView：按钮统一由 dfy_button:tag: 造、dfy_rebuild 每次整列重建、
// dfy_place 按内容算高。hook dfy_rebuild，官方建完后在主页面尾部追加一节——样式复用
// dfy_button:tag:，再把 target 从菜单自己的 dfy_choose: 换成我们的对象。

typedef NS_ENUM(NSInteger, DPYMenuTag) {
    DPYMenuTagSkin = 0x9001,
    DPYMenuTagProtocol = 0x9002,
    DPYMenuTagEngine = 0x9003,
};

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
        } else if (sender.tag == DPYMenuTagProtocol) {
            NSString *next = [DPYProtocolPref() isEqualToString:@"responses"] ? @"chat" : @"responses";
            DPYSetPref(@"protocol", next);
            dsm_status([NSString stringWithFormat:@"菜单：协议 → %@", next]);
        } else if (sender.tag == DPYMenuTagEngine) {
            NSString *next = [DPYEnginePref() isEqualToString:@"original"] ? @"mirror" : @"original";
            DPYSetPref(@"engine", next);
            dsm_status([NSString stringWithFormat:@"菜单：实现引擎 → %@", next]);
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
        ((void (*)(id, SEL, id))objc_msgSend)(menu, sel_registerName("dfy_heading:"), @"AI 增强");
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
        }
        dsm_menu_row(menu, [NSString stringWithFormat:@"协议：%@",
                            [DPYProtocolPref() isEqualToString:@"responses"] ? @"Responses" : @"Chat Completions"],
                     DPYMenuTagProtocol);
        dsm_menu_row(menu, [NSString stringWithFormat:@"实现引擎：%@",
                            [DPYEnginePref() isEqualToString:@"original"] ? @"原版 DFYAI" : @"复原引擎"],
                     DPYMenuTagEngine);
        ((void (*)(id, SEL))objc_msgSend)(menu, sel_registerName("dfy_place"));
    } @catch (NSException *e) {
        DPYDiagLine([NSString stringWithFormat:@"menu append exception: %@", e]);
    }
}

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

__attribute__((constructor))
static void dsm_init(void) {
    dsm_status(@"loaded: DafeiyuPetAI（复原引擎版）");
    // constructor 里任何异常 = 开机安全模式，全部兜 @try
    @try {
        // 皮肤目录在就起回环服务（不看 pref：pref 现在能在长按菜单里改）
        if (DPYSkinDir()) {
            DPYStartSkinServer();
        }
        DPYStartBatchImport();
    } @catch (NSException *e) {
        dsm_status([NSString stringWithFormat:@"ctor exception: %@", e]);
    }
    dsm_install();
}

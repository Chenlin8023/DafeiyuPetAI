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
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <arpa/inet.h>
#import <dlfcn.h>
#import <netinet/in.h>
#import <pthread.h>
#import <objc/runtime.h>
#import <objc/message.h>

#import "Reconstructed/DFYAI.h"
#import "Reconstructed/DFYBubbleView.h"
#import "Reconstructed/DPYOptionBubbleView.h"

typedef void (^AICompletion)(id content, NSError *error);

static NSString * const kStatusPath    = @"/var/mobile/Library/Preferences/.dafeiyupetai.status";
static NSString * const kLegacyProto   = @"/var/mobile/Library/Preferences/.dafeiyupetai.protocol";
static NSString * const kLegacyImage   = @"/var/mobile/Library/Preferences/.dafeiyupetai.image";
static NSString * const kPrefsDomain   = @"com.chenlin8023.dafeiyupetai";
static NSString * const kMediaDir      = @"/var/mobile/Library/Preferences/.dafeiyupetai.images";
static NSString * const kMediaIndex    = @"/var/mobile/Library/Preferences/.dafeiyupetai.images/index.json";

// ============================================================
#pragma mark - 自证日志（64 KiB 追加式，超限只留尾部）
// ============================================================

static void dsm_status(NSString *s) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], s];

    NSString *old = [NSString stringWithContentsOfFile:kStatusPath encoding:NSUTF8StringEncoding error:NULL];
    NSString *all = old ? [old stringByAppendingString:line] : line;
    if (all.length > 64 * 1024) {
        all = [all substringFromIndex:(all.length - 64 * 1024)];
    }
    [all writeToFile:kStatusPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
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
    // 兼容旧机制：独立文本文件
    NSString *content = [NSString stringWithContentsOfFile:kLegacyProto
                                                 encoding:NSUTF8StringEncoding
                                                    error:NULL];
    NSString *trimmed = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed caseInsensitiveCompare:@"responses"] == NSOrderedSame) return @"responses";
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
        return ((id (*)(id, SEL, id, id, id))dsm_orig_request)(self, _cmd, text, history, completionBlock);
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
            dsm_status([NSString stringWithFormat:@"mirror fail: %@", error.localizedDescription ?: @"?"]);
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
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], s];
    NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    NSString *all = old ? [old stringByAppendingString:line] : line;
    if (all.length > 64 * 1024) {
        all = [all substringFromIndex:(all.length - 64 * 1024)];
    }
    [all writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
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
#pragma mark - 皮肤（b 方案：rootPath 重定向 + 回环 HTTP 包源）
// ============================================================
//
// 基础包链路：-[DFYAssets rootPath]（缓存 ivar+0x10，resolveRoot 按候选目录找
// basic.webp.plist）→ clips() 读 <root>/basic-webp.plist + 用 <root>/basic-webp-catalog.json
// configure DFYBaseActions → parseCatalogData（全或无，repository/package.url 双 pin）→
// DFYBaseActions::next_ 按 receipt.sha256/bytes 对账，缺则走
// -[DFYFrameImportStore importURLString:forAction:expectedSHA256:expectedBytes:...] 下载
// → store 落盘 generations/<rev>（快照 directory=绝对路径，_DFYCopyImportedWebPFrame
// 直读目录+全量 manifest/帧校验）。
// 皮肤策略：catalog 填 taikulayyds 假形状 URL 过校验、sha256/bytes 用真 claude 包；
// 下载时 hook 重写到 http://127.0.0.1:<port>/<clip>.zip（store 下载器拒 file:// 但收
// 任意 HTTP 200；loopback 免 ATS）；首次安装后 receipt 对账通过=永久免下载。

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

static void *dsm_skin_server_main(void *arg) {
    int fd = (int)(intptr_t)arg;
    for (;;) {
        int c = accept(fd, NULL, NULL);
        if (c < 0) continue;
        char buf[2048] = {0};
        ssize_t n = recv(c, buf, sizeof(buf) - 1, 0);
        if (n <= 0) { close(c); continue; }
        char path[96] = {0};
        // 只认 GET /<clip>.zip；charset 无 '/'，天然免目录遍历
        if (sscanf(buf, "GET /%95[a-z0-9.-] HTTP", path) == 1 &&
            strlen(path) > 4 && strcmp(path + strlen(path) - 4, ".zip") == 0) {
            NSString *file = [DPYSkinDir() stringByAppendingPathComponent:
                              [NSString stringWithFormat:@"packages/%s", path]];
            NSData *data = [NSData dataWithContentsOfFile:file];
            if (data) {
                NSMutableString *head = [NSMutableString string];
                [head appendFormat:@"HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\n"
                                    "Content-Length: %lu\r\nConnection: close\r\n\r\n",
                          (unsigned long)data.length];
                send(c, head.UTF8String, head.length, 0);
                send(c, data.bytes, data.length, 0);
                close(c);
                continue;
            }
        }
        send(c, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", 59, 0);
        close(c);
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
    pthread_create(&tid, NULL, dsm_skin_server_main, (void *)(intptr_t)fd);
    pthread_detach(tid);
    DPYDiagLine([NSString stringWithFormat:@"skin server: 127.0.0.1:%ld root=%@",
                (long)g_skinServerPort, skin]);
    dsm_status([NSString stringWithFormat:@"skin server on :%ld", (long)g_skinServerPort]);
}

// skin 读取顺序：CFPreferences（设置面板）→ legacy 文件（Filza 手工切换，同 protocol 约定）
static NSString *DPYSkinPref(void) {
    id value = DPYPref(@"skin");
    if ([value isKindOfClass:[NSString class]]) {
        if ([(NSString *)value caseInsensitiveCompare:@"claude"] == NSOrderedSame) return @"claude";
        if ([(NSString *)value caseInsensitiveCompare:@"off"] == NSOrderedSame) return @"off";
    }
    NSString *content = [NSString stringWithContentsOfFile:
                         @"/var/mobile/Library/Preferences/.dafeiyupetai.skin"
                         encoding:NSUTF8StringEncoding error:NULL];
    NSString *trimmed = [content stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed caseInsensitiveCompare:@"claude"] == NSOrderedSame) return @"claude";
    if ([trimmed caseInsensitiveCompare:@"off"] == NSOrderedSame) return @"off";
    return @"off";
}

static IMP dsm_orig_rootPath = NULL;

static id dsm_hooked_rootPath(id self, SEL _cmd) {
    if ([DPYSkinPref() isEqualToString:@"claude"]) {
        static NSString *cached;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            NSString *skin = DPYSkinDir();
            if (skin) {
                cached = skin;
                DPYDiagLine([NSString stringWithFormat:@"rootPath -> skin %@", skin]);
            }
        });
        if (cached) return cached;
    }
    return ((id (*)(id, SEL))dsm_orig_rootPath)(self, _cmd);
}

static IMP dsm_orig_importURLString = NULL;

static void dsm_hooked_importURLString(id self, SEL _cmd, NSString *urlString, id action,
                                       NSString *sha, unsigned long long bytes,
                                       id progress, id completion) {
    NSString *rewritten = urlString;
    if ([urlString hasPrefix:
             @"https://github.com/taikulayyds/Dafeiyu-Pet-actions/releases/download/"]) {
        NSString *skin = DPYSkinDir();
        NSString *tag = [urlString.lastPathComponent stringByDeletingPathExtension];
        NSRange r = [tag rangeOfString:@"-12fps-" options:NSBackwardsSearch];
        NSString *clip = (skin && r.location != NSNotFound && r.location > 0)
            ? [tag substringToIndex:r.location] : nil;
        NSString *local = clip ? [skin stringByAppendingPathComponent:
                                 [NSString stringWithFormat:@"packages/%@.zip", clip]] : nil;
        if (local && [[NSFileManager defaultManager] fileExistsAtPath:local]) {
            rewritten = [NSString stringWithFormat:@"http://127.0.0.1:%ld/%@.zip",
                         (long)g_skinServerPort, clip];
            DPYDiagLine([NSString stringWithFormat:@"importURL rewrite: %@ -> %@ (sha=%@)",
                        urlString.lastPathComponent, rewritten.lastPathComponent,
                        sha ? [sha substringToIndex:MIN(12, sha.length)] : @"-"]);
        }
    }
    ((void (*)(id, SEL, NSString *, id, NSString *, unsigned long long, id, id))
     dsm_orig_importURLString)(self, _cmd, rewritten, action, sha, bytes, progress, completion);
}

// ============================================================
#pragma mark - Claude 全量动作自动导入（skin=claude → 批量补齐 ImportedActions）
// ============================================================
//
// 效仿鲸鱼基础包的批量下载：skin=claude 且 skinActions 未显式关闭时，把侧车 166 条
// 逐条喂给 -[DFYFrameImportStore importURLString:...]（与动作库多选导入同一管线），
// 走 fork Releases 直链；对 current.json 已有 clip 去重，一次性补齐后不再重复。

static void DPYBatchStep(NSMutableArray *pending, id store, NSInteger done, NSInteger total) {
    if (pending.count == 0) {
        DPYDiagLine([NSString stringWithFormat:@"skin actions batch: done %ld/%ld",
                    (long)done, (long)total]);
        dsm_status([NSString stringWithFormat:@"claude 动作批量导入完成 %ld/%ld",
                    (long)done, (long)total]);
        return;
    }
    NSDictionary *entry = pending.firstObject;
    [pending removeObjectAtIndex:0];
    NSString *clip = entry[@"clip"];
    NSDictionary *pkg = entry[@"package"];
    unsigned long long bytes = 0;
    if ([pkg[@"bytes"] isKindOfClass:[NSNumber class]]) {
        bytes = [pkg[@"bytes"] unsignedLongLongValue];
    }
    void (^completion)(NSError *) = ^(NSError *error) {
        if (error) {
            DPYDiagLine([NSString stringWithFormat:@"skin batch %@ FAIL: %@",
                        clip, error.localizedDescription ?: @"?"]);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            DPYBatchStep(pending, store, done + 1, total);
        });
    };
    ((void (*)(id, SEL, NSString *, id, NSString *, unsigned long long,
               void (^)(double), void (^)(NSError *)))objc_msgSend)(
        store,
        sel_registerName("importURLString:forAction:expectedSHA256:expectedBytes:progress:completion:"),
        pkg[@"url"], clip, pkg[@"sha256"], bytes, ^(double p){}, completion);
}

static void DPYStartBatchImport(void) {
    // 全部准备/读取延迟到主队列 + @try：constructor 里任何异常都是开机安全模式
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
            if ([bid isEqualToString:@"com.minis.dafeiyupet"]) return;   // 只在 SpringBoard 侧
            if (![DPYSkinPref() isEqualToString:@"claude"]) return;
            id toggle = DPYPref(@"skinActions");
            if ([toggle isKindOfClass:[NSString class]] &&
                [(NSString *)toggle caseInsensitiveCompare:@"off"] == NSOrderedSame) return;
            if ([toggle isKindOfClass:[NSNumber class]] && ![toggle boolValue]) return;

            NSString *pointer = @"/var/mobile/Library/Application Support/DafeiyuPet/ImportedActions/current.json";
            NSDictionary *doc = nil;
            NSData *pdata = [NSData dataWithContentsOfFile:pointer];
            if (pdata.length) {
                doc = [NSJSONSerialization JSONObjectWithData:pdata options:0 error:NULL];
            }
            NSSet *have = [NSSet set];
            if ([doc isKindOfClass:[NSDictionary class]]) {
                NSDictionary *imports = doc[@"imports"];
                if ([imports isKindOfClass:[NSDictionary class]]) {
                    have = [NSSet setWithArray:[imports allKeys]];
                }
            }

            NSMutableArray *pending = [NSMutableArray array];
            for (NSDictionary *e in DPYClaudeCatalogEntries()) {
                NSString *clip = e[@"clip"];
                if (![have containsObject:clip] && e[@"package"][@"url"]) [pending addObject:e];
            }
            if (pending.count == 0) {
                DPYDiagLine(@"skin actions batch: all present, skip");
                return;
            }
            NSInteger total = pending.count;
            DPYDiagLine([NSString stringWithFormat:@"skin actions batch: %ld to import", (long)total]);
            dsm_status([NSString stringWithFormat:@"claude 动作批量导入开始 %ld 条", (long)total]);
            id store = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("DFYFrameImportStore"), sel_registerName("shared"));
            if (store) DPYBatchStep(pending, store, 0, total);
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
    BOOL pending = NO;

    // catalog 管线钩子：App / SpringBoard 谁有类装谁（dsm_swizzle 已挂钩时自动跳过，
    // 重试轮里重复调用无害）
    Class loaderCls = objc_getClass("DFYActionCatalogLoader");
    if (loaderCls) {
        dsm_swizzle(loaderCls, "initWithCompletion:",
                    (IMP)dsm_hooked_loaderInit, &dsm_orig_loaderInit);
    }
    Class storeCls = objc_getClass("DFYFrameImportStore");
    if (storeCls) {
        dsm_swizzle(storeCls, "validatedImports:",
                    (IMP)dsm_hooked_validatedImports, &dsm_orig_validatedImports);
        dsm_swizzle(storeCls,
                    "importURLString:forAction:expectedSHA256:expectedBytes:progress:completion:",
                    (IMP)dsm_hooked_importURLString, &dsm_orig_importURLString);
        DPYDiagLine([NSString stringWithFormat:@"diag on: store hooked (loader=%@, sidecar=%lu)",
                     loaderCls ? @"yes" : @"no",
                     (unsigned long)DPYClaudeCatalogEntries().count]);
    }
    Class assetsCls = objc_getClass("DFYAssets");
    if (assetsCls) {
        dsm_swizzle(assetsCls, "rootPath", (IMP)dsm_hooked_rootPath, &dsm_orig_rootPath);
    }

    // 聊天引擎只在 SpringBoard 侧（App 二进制没有 DFYAI/DFYChatPanel，别在 App 里空转重试）
    NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
    if ([bid isEqualToString:@"com.minis.dafeiyupet"]) {
        dsm_status(@"app side: catalog hooks installed");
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
        dsm_status([NSString stringWithFormat:@"hooked: DFYAI + DFYChatPanel (engine=%@, protocol=%@)",
                    DPYEnginePref(), DPYProtocolPref()]);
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
        if ([DPYSkinPref() isEqualToString:@"claude"]) {
            DPYStartSkinServer();
        }
        DPYStartBatchImport();
    } @catch (NSException *e) {
        dsm_status([NSString stringWithFormat:@"ctor exception: %@", e]);
    }
    dsm_install();
}

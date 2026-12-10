//
//  DafeiyuPetAI.m — com.minis.dafeiyupet 多供应商协议增强（companion hook，纯 runtime 免 substrate）
//
//  第一版：协议抽象。偏好 AIProtocol = "chat"(默认，直通原逻辑) | "responses"(自实现)。
//    chat-completions：原包已实现，直通不动。
//    responses：swizzle request:history:complete:，按 OpenAI /v1/responses 协议
//               自己拼 input 请求体、发送、解析 output[]、主线程回调 completion。
//
//  为什么纯 runtime 不用 Logos %hook：
//    Logos %hook 会让 Theos 把 dylib 链到 /Library/Frameworks/CydiaSubstrate.framework，
//    该绝对路径在 RootHide/ElleKit 环境不存在 → dyld dlopen 失败 → 整个 dylib 静默不加载。
//    故改手动 swizzle（class_getInstanceMethod + method_setImplementation），零 substrate 依赖。
//
//  还原依据（analysis/minis-dafeiyupet-172/work/decompiled.c）：
//    -[DFYAI request:history:complete:] @0x4850（3 参：text/history/completion）
//    响应解析 FUN_00004f04：ollama→resp["message"]["content"]，openai→resp["choices"][0]["message"]["content"]
//    completion 块签名：void (^)(id content, NSError *error)，主线程回调
//    +[DFYAIConfiguration dfy_current:(id*)err] → 配置；+[DFYAICredentials dfy_keyForScope:error:] → key

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

typedef void (^AICompletion)(id content, NSError *error);

static NSString * const kStatusPath = @"/var/mobile/Library/Preferences/.dafeiyupetai.status";

static void dsm_status(NSString *s) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], s];

    NSString *old = [NSString stringWithContentsOfFile:kStatusPath encoding:NSUTF8StringEncoding error:NULL];
    NSString *all = old ? [old stringByAppendingString:line] : line;
    // 上限 64KB，超了只留尾部（追加式日志，不覆盖）
    if (all.length > 64 * 1024) {
        all = [all substringFromIndex:(all.length - 64 * 1024)];
    }
    [all writeToFile:kStatusPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSLog(@"[DafeiyuPetAI] %@", s);
}

static NSString *dsm_protocol(void) {
    // 优先读自己的偏好域（设置页开关写这里），key=protocol；值 chat/responses，大小写不敏感
    NSString *v = (__bridge_transfer id)CFPreferencesCopyAppValue(CFSTR("protocol"), CFSTR("com.chenlin8023.dafeiyupetai"));
    if ([v isKindOfClass:[NSString class]]) {
        if ([v caseInsensitiveCompare:@"responses"] == NSOrderedSame) return @"responses";
        if ([v caseInsensitiveCompare:@"chat"] == NSOrderedSame) return @"chat";
    }
    // 兼容旧机制：独立文件 .dafeiyupetai.protocol（内容填 responses 即启用）
    NSString *content = [NSString stringWithContentsOfFile:@"/var/mobile/Library/Preferences/.dafeiyupetai.protocol" encoding:NSUTF8StringEncoding error:NULL];
    NSString *fv = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([fv caseInsensitiveCompare:@"responses"] == NSOrderedSame) return @"responses";
    return @"chat";
}

// +[DFYAIConfiguration dfy_current:(id*)err] -> 配置对象
static id dsm_config(void) {
    Class cls = objc_getClass("DFYAIConfiguration");
    if (!cls) return nil;
    return ((id (*)(id, SEL, id *))objc_msgSend)((id)cls, sel_registerName("dfy_current:"), NULL);
}

// +[DFYAICredentials dfy_keyForScope:error:] -> key
static NSString *dsm_key(id scope) {
    Class cls = objc_getClass("DFYAICredentials");
    if (!cls) return nil;
    return ((id (*)(id, SEL, id, id *))objc_msgSend)((id)cls, sel_registerName("dfy_keyForScope:error:"), scope, NULL);
}

static NSString *dsm_str(id obj, const char *sel) {
    if (!obj) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}

static NSURL *dsm_url(id obj, const char *sel) {
    if (!obj) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}

// 由 chatURL 派生 responsesURL：.../chat/completions -> .../responses
static NSString *dsm_responsesURL(id config) {
    NSURL *chat = dsm_url(config, "chatURL");
    NSString *s = chat.absoluteString;
    if (!s.length) return nil;
    if ([s hasSuffix:@"/chat/completions"]) {
        return [s stringByReplacingOccurrencesOfString:@"/chat/completions" withString:@"/responses"];
    }
    return [s stringByAppendingPathComponent:@"responses"];
}

// 待发图片：相册选图(内存) 优先，其次旧的放图文件
static NSData *g_pendingImage = nil;

// 输入栏 + 缩略图（视觉反馈）
static UIView *g_inputBar = nil;
static UIImageView *g_thumbnail = nil;

static void dsm_showThumbnail(UIImage *img) {
    if (!g_inputBar || !img) return;
    UIView *host = g_inputBar.superview ?: g_inputBar;
    if (!g_thumbnail) {
        g_thumbnail = [[UIImageView alloc] init];
        g_thumbnail.contentMode = UIViewContentModeScaleAspectFill;
        g_thumbnail.clipsToBounds = YES;
        g_thumbnail.layer.cornerRadius = 4;
    }
    g_thumbnail.image = img;
    // 浮在输入框上方，不占输入栏（避开麦克风/粘贴/发送）
    CGRect barFrame = [g_inputBar convertRect:g_inputBar.bounds toView:host];
    g_thumbnail.frame = CGRectMake(barFrame.origin.x + 6, barFrame.origin.y - 34, 28, 28);
    if (g_thumbnail.superview != host) {
        [host addSubview:g_thumbnail];
    }
}

static void dsm_hideThumbnail(void) {
    [g_thumbnail removeFromSuperview];
    g_thumbnail.image = nil;
}

static NSData *dsm_consumePendingImage(void) {
    if (g_pendingImage) {
        NSData *d = g_pendingImage;
        g_pendingImage = nil;
        dsm_hideThumbnail();
        return d;
    }
    NSString *path = @"/var/mobile/Library/Preferences/.dafeiyupetai.image";
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return nil;
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    return data;
}

// 魔数检测图片 MIME（iOS 截图多为 PNG）
static NSString *dsm_imageMime(NSData *data) {
    const unsigned char *b = data.bytes;
    if (data.length >= 8 && b[0]==0x89 && b[1]==0x50 && b[2]==0x4E && b[3]==0x47) return @"image/png";
    if (data.length >= 3 && b[0]==0xFF && b[1]==0xD8 && b[2]==0xFF) return @"image/jpeg";
    if (data.length >= 4 && b[0]=='G' && b[1]=='I' && b[2]=='F' && b[3]=='8') return @"image/gif";
    return @"image/jpeg";
}

// 拼 messages（system + 最近 12 条历史 + 本条 user）；带图时 user content 转多模态数组
static NSArray *dsm_buildMessages(id config, id text, id history, NSData *imageData, NSString *protocol) {
    NSMutableArray *arr = [NSMutableArray array];
    NSString *prompt = dsm_str(config, "prompt");
    if (prompt.length) [arr addObject:@{@"role":@"system", @"content":prompt}];

    if ([history isKindOfClass:[NSArray class]]) {
        NSArray *h = (NSArray *)history;
        NSInteger n = [h count];
        NSInteger start = n > 12 ? n - 12 : 0;
        for (NSInteger i = start; i < n; i++) {
            id item = [h objectAtIndex:i];
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            id role = item[@"role"], content = item[@"content"];
            if ([role isKindOfClass:[NSString class]] && [content isKindOfClass:[NSString class]] && [content length]) {
                [arr addObject:@{@"role":role, @"content":content}];
            }
        }
    }

    NSString *t = ([text isKindOfClass:[NSString class]] && [text length]) ? text : @"";
    if (imageData.length) {
        NSString *b64 = [imageData base64EncodedStringWithOptions:0];
        NSString *dataURI = [NSString stringWithFormat:@"data:%@;base64,%@", dsm_imageMime(imageData), b64];
        NSArray *content;
        if ([protocol isEqualToString:@"responses"]) {
            content = @[@{@"type":@"input_text", @"text":t}, @{@"type":@"input_image", @"image_url":dataURI}];
        } else {
            content = @[@{@"type":@"text", @"text":t}, @{@"type":@"image_url", @"image_url":@{@"url":dataURI}}];
        }
        [arr addObject:@{@"role":@"user", @"content":content}];
    } else if (t.length) {
        [arr addObject:@{@"role":@"user", @"content":t}];
    }
    return arr;
}

// 解析 responses 响应：output[] 里 type==message 的 content[] 里 type==output_text 的 text
static NSString *dsm_parseResponses(id json) {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *output = json[@"output"];
    if (![output isKindOfClass:[NSArray class]]) return nil;
    for (id item in output) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        if (![item[@"type"] isEqual:@"message"]) continue;
        NSArray *content = item[@"content"];
        if (![content isKindOfClass:[NSArray class]]) continue;
        for (id c in content) {
            if (![c isKindOfClass:[NSDictionary class]]) continue;
            if ([c[@"type"] isEqual:@"output_text"]) {
                NSString *t = c[@"text"];
                if ([t isKindOfClass:[NSString class]] && t.length) return t;
            }
        }
    }
    return nil;
}

// 解析 chat-completions 响应：choices[0].message.content
static NSString *dsm_parseChat(id json) {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *choices = json[@"choices"];
    if (![choices isKindOfClass:[NSArray class]] || !choices.count) return nil;
    id first = choices[0];
    if (![first isKindOfClass:[NSDictionary class]]) return nil;
    id msg = first[@"message"];
    if (![msg isKindOfClass:[NSDictionary class]]) return nil;
    id content = msg[@"content"];
    if ([content isKindOfClass:[NSString class]] && [content length]) return content;
    return nil;
}

// 统一发送：protocol = "chat" | "responses"，拼请求、发送、解析、主线程回调 completion
static void dsm_sendRequest(NSString *protocol, id config, NSArray *messages, AICompletion comp) {
    NSString *model = dsm_str(config, "model");
    NSString *key = dsm_key(dsm_str(config, "scope"));
    double temp = config ? ((double (*)(id, SEL))objc_msgSend)(config, sel_registerName("temperature")) : 0.85;

    NSString *url;
    NSDictionary *body;
    if ([protocol isEqualToString:@"responses"]) {
        url = dsm_responsesURL(config);
        body = @{@"model":model, @"input":messages, @"stream":@NO, @"max_output_tokens":@420, @"temperature":@(temp)};
    } else {
        NSURL *chat = dsm_url(config, "chatURL");
        url = chat.absoluteString;
        body = @{@"model":model, @"messages":messages, @"stream":@NO, @"max_tokens":@420, @"temperature":@(temp)};
    }

    if (!url.length || !model.length) {
        NSError *err = [NSError errorWithDomain:@"DafeiyuPetAI" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"配置缺失：请先在设置里填好 AI 端点与模型"}];
        dispatch_async(dispatch_get_main_queue(), ^{ if (comp) comp(nil, err); });
        return;
    }

    NSError *serr = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:&serr];
    if (!data) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (comp) comp(nil, serr); });
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    if (key.length) [req setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    req.HTTPBody = data;
    req.timeoutInterval = 45;

    BOOL hasImage = [messages.lastObject[@"content"] isKindOfClass:[NSArray class]];
    dsm_status([NSString stringWithFormat:@"%@ -> %@ (model=%@)%@", protocol, url, model, hasImage ? @" [图]" : @""]);

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *rdata, NSURLResponse *resp, NSError *err) {
        NSError *outErr = err;
        NSString *text = nil;
        long status = 0;
        if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
            status = (long)((NSHTTPURLResponse *)resp).statusCode;
        }
        if (!outErr && rdata) {
            id json = [NSJSONSerialization JSONObjectWithData:rdata options:0 error:&outErr];
            if (!outErr) {
                text = [protocol isEqualToString:@"responses"] ? dsm_parseResponses(json) : dsm_parseChat(json);
                if (!text) {
                    outErr = [NSError errorWithDomain:@"DafeiyuPetAI" code:-2 userInfo:@{NSLocalizedDescriptionKey:@"端点未返回可识别的文本内容（模型可能不支持该协议/视觉）"}];
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (comp) comp(text, outErr);
            if (text) {
                dsm_status([NSString stringWithFormat:@"%@ ok (HTTP %ld, %lu chars)", protocol, status, (unsigned long)text.length]);
            } else {
                NSString *why = outErr.localizedDescription ? outErr.localizedDescription : @"?";
                dsm_status([NSString stringWithFormat:@"%@ fail: HTTP %ld, %@", protocol, status, why]);
            }
        });
    }];
    [task resume];
}

// ---------- 图片输入 UI：输入框旁「照片」按钮 + 相册选择 ----------

@interface DSMPickerDelegate : NSObject <UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@end
@implementation DSMPickerDelegate
- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<NSString *,id> *)info {
    UIImage *img = info[UIImagePickerControllerOriginalImage];
    g_pendingImage = img ? UIImageJPEGRepresentation(img, 0.9) : nil;
    if (g_pendingImage) {
        dsm_showThumbnail(img);
        dsm_status(@"图片已附加，等待发送");
    } else {
        dsm_status(@"图片读取失败");
    }
    [picker dismissViewControllerAnimated:YES completion:nil];
}
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}
@end

// 打开相册选择器（复用「粘贴」按钮触发）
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

// hook 粘贴动作 dfy_paste → 改为打开相册
static IMP dsm_orig_dfy_paste = NULL;
static void dsm_hooked_dfy_paste(id self, SEL _cmd) {
    dsm_presentImagePicker();
}

// hook 粘贴按钮 getter dfyPaste → 把标题改成 📷（视觉上替换成相机）
static IMP dsm_orig_dfyPaste = NULL;
static id dsm_hooked_dfyPaste(id self, SEL _cmd) {
    id btn = ((id (*)(id, SEL))dsm_orig_dfyPaste)(self, _cmd);
    if ([btn isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)btn;
        if (![b.currentTitle isEqualToString:@"📷"]) {
            [b setTitle:@"📷" forState:UIControlStateNormal];
        }
        if (b.superview) g_inputBar = b.superview;
    }
    return btn;
}

// ---------- 气泡多选项按钮 ----------

static UIView *g_optionsView = nil;

// 解析选项 JSON：兼容纯 JSON / ```json``` 代码块 / 文本里夹 JSON 三种形式
static NSDictionary *dsm_parseOptionsJSON(NSString *text) {
    if (!text.length) return nil;

    NSMutableArray *cands = [NSMutableArray array];
    [cands addObject:text];  // 1) 整段就是 JSON

    // 2) ``` ... ``` 代码块
    NSRange f = [text rangeOfString:@"```"];
    while (f.location != NSNotFound) {
        NSRange c = [text rangeOfString:@"```" options:0 range:NSMakeRange(NSMaxRange(f), text.length - NSMaxRange(f))];
        if (c.location == NSNotFound) break;
        NSString *inner = [text substringWithRange:NSMakeRange(NSMaxRange(f), c.location - NSMaxRange(f))];
        inner = [inner stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([inner hasPrefix:@"json"]) inner = [inner substringFromIndex:4];
        [cands addObject:[inner stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]];
        f = [text rangeOfString:@"```" options:0 range:NSMakeRange(NSMaxRange(c), text.length - NSMaxRange(c))];
    }

    // 3) 第一个 { 到最后一个 }
    NSRange o = [text rangeOfString:@"{"];
    NSRange cl = [text rangeOfString:@"}" options:NSBackwardsSearch];
    if (o.location != NSNotFound && cl.location != NSNotFound && cl.location > o.location) {
        [cands addObject:[text substringWithRange:NSMakeRange(o.location, cl.location - o.location + 1)]];
    }

    for (NSString *s in cands) {
        id j = [NSJSONSerialization JSONObjectWithData:[s dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
        if ([j isKindOfClass:[NSDictionary class]] &&
            [j[@"options"] isKindOfClass:[NSArray class]] && [j[@"options"] count]) {
            return j;
        }
    }
    return nil;
}

static void dsm_renderOptions(id panel, NSArray *options) {
    [g_optionsView removeFromSuperview];
    g_optionsView = nil;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6;
    stack.alignment = UIStackViewAlignmentLeading;

    for (id o in options) {
        NSString *label, *value;
        if ([o isKindOfClass:[NSDictionary class]]) {
            NSDictionary *d = (NSDictionary *)o;
            label = [d[@"label"] isKindOfClass:[NSString class]] ? d[@"label"] : @"?";
            value = [d[@"value"] isKindOfClass:[NSString class]] ? d[@"value"] : label;
        } else if ([o isKindOfClass:[NSString class]]) {
            label = value = (NSString *)o;
        } else {
            continue;
        }
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:label forState:UIControlStateNormal];
        b.backgroundColor = [UIColor colorWithWhite:0.93 alpha:1];
        b.layer.cornerRadius = 8;
        b.contentEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 12);
        NSString *sendValue = value;
        __weak id weakPanel = panel;
        [b addAction:[UIAction actionWithHandler:^(UIAction *a) {
            id strong = weakPanel;
            [g_optionsView removeFromSuperview];
            g_optionsView = nil;
            if (strong) {
                ((void (*)(id, SEL, id))objc_msgSend)(strong, sel_registerName("sendMessage:"), sendValue);
            }
        }] forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:b];
    }

    // 定位：气泡下方
    id bubbleObj = ((id (*)(id, SEL))objc_msgSend)(panel, sel_registerName("dfyChatBubble"));
    UIView *bubble = [bubbleObj isKindOfClass:[UIView class]] ? (UIView *)bubbleObj : nil;
    UIView *host = bubble ? bubble.superview : ([panel isKindOfClass:[UIView class]] ? (UIView *)panel : nil);
    if (!host) return;

    CGRect bf = bubble ? bubble.frame : CGRectMake(20, 120, 200, 60);
    CGFloat height = options.count * 38 + (options.count - 1) * 6;
    stack.frame = CGRectMake(bf.origin.x, bf.origin.y + bf.size.height + 6, 160, height);
    [host addSubview:stack];
    g_optionsView = stack;
}

// hook dfy_presentChatText:reply: → 识别选项 JSON（仅 AI 回复 reply=1），剥离后渲染按钮
static IMP dsm_orig_presentChatText = NULL;
static void dsm_hooked_presentChatText(id self, SEL _cmd, id text, bool reply) {
    if (reply) {
        NSDictionary *json = dsm_parseOptionsJSON(text);
        if (json) {
            NSString *message = [json[@"message"] isKindOfClass:[NSString class]] ? json[@"message"] : @"";
            NSArray *options = json[@"options"];
            if (!message.length) {
                message = [text copy];
                // 去掉 ```...``` 代码块
                NSRange f = [message rangeOfString:@"```"];
                while (f.location != NSNotFound) {
                    NSRange c = [message rangeOfString:@"```" options:0 range:NSMakeRange(NSMaxRange(f), message.length - NSMaxRange(f))];
                    if (c.location == NSNotFound) break;
                    message = [message stringByReplacingCharactersInRange:NSMakeRange(f.location, NSMaxRange(c) - f.location) withString:@""];
                    f = [message rangeOfString:@"```"];
                }
                // 去掉 { ... } 对象
                NSRange o = [message rangeOfString:@"{"];
                NSRange cl = [message rangeOfString:@"}" options:NSBackwardsSearch];
                if (o.location != NSNotFound && cl.location != NSNotFound && cl.location > o.location) {
                    message = [message stringByReplacingCharactersInRange:NSMakeRange(o.location, cl.location - o.location + 1) withString:@""];
                }
                message = [message stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            }
            dsm_status([NSString stringWithFormat:@"options: %lu 项", (unsigned long)options.count]);
            ((void (*)(id, SEL, id, bool))dsm_orig_presentChatText)(self, _cmd, message, reply);
            dsm_renderOptions(self, options);
            return;
        }
    }
    ((void (*)(id, SEL, id, bool))dsm_orig_presentChatText)(self, _cmd, text, reply);
}

// ---------- 手动 swizzle（免 substrate） ----------

static IMP dsm_orig_request = NULL;

static void dsm_hooked_request(id self, SEL _cmd, id text, id history, id completion) {
    NSString *proto = dsm_protocol();
    NSData *imageData = dsm_consumePendingImage();

    // responses 协议，或带图（chat 带图也要自实现才能注入多模态）
    if ([proto isEqualToString:@"responses"] || imageData.length) {
        id config = dsm_config();
        NSArray *messages = dsm_buildMessages(config, text, history, imageData, proto);
        dsm_sendRequest(proto, config, messages, (AICompletion)completion);
        return;
    }
    // chat 无图：走原逻辑
    ((void (*)(id, SEL, id, id, id))dsm_orig_request)(self, _cmd, text, history, completion);
}

// DFYAI 是 DafeiyuPet.dylib 里的类，加载顺序不定 → 构造器 + 重试，等类出现再 swizzle。
static void dsm_install(void);

static void dsm_install(void) {
    BOOL retryNeeded = NO;

    // hook 1: DFYAI request:history:complete:（多协议 + 图片注入）
    Class aiCls = objc_getClass("DFYAI");
    Method m = aiCls ? class_getInstanceMethod(aiCls, sel_registerName("request:history:complete:")) : NULL;
    if (m) {
        if (!dsm_orig_request) {
            dsm_orig_request = method_getImplementation(m);
            method_setImplementation(m, (IMP)dsm_hooked_request);
            dsm_status([NSString stringWithFormat:@"hooked: DFYAI, protocol=%@", dsm_protocol()]);
        }
    } else {
        retryNeeded = YES;
    }

    // hook 2: DFYChatPanel dfy_paste（粘贴动作 → 打开相册）
    Class panelCls = objc_getClass("DFYChatPanel");
    Method pm = panelCls ? class_getInstanceMethod(panelCls, sel_registerName("dfy_paste")) : NULL;
    if (pm) {
        if (!dsm_orig_dfy_paste) {
            dsm_orig_dfy_paste = method_getImplementation(pm);
            method_setImplementation(pm, (IMP)dsm_hooked_dfy_paste);
        }
    } else {
        retryNeeded = YES;
    }

    // hook 3: DFYChatPanel dfyPaste（粘贴按钮 getter → 改标题 📷）
    Method gm = panelCls ? class_getInstanceMethod(panelCls, sel_registerName("dfyPaste")) : NULL;
    if (gm) {
        if (!dsm_orig_dfyPaste) {
            dsm_orig_dfyPaste = method_getImplementation(gm);
            method_setImplementation(gm, (IMP)dsm_hooked_dfyPaste);
        }
    } else {
        retryNeeded = YES;
    }

    // hook 4: DFYChatPanel dfy_presentChatText:reply:（识别选项 JSON → 渲染按钮）
    Method rm = panelCls ? class_getInstanceMethod(panelCls, sel_registerName("dfy_presentChatText:reply:")) : NULL;
    if (rm) {
        if (!dsm_orig_presentChatText) {
            dsm_orig_presentChatText = method_getImplementation(rm);
            method_setImplementation(rm, (IMP)dsm_hooked_presentChatText);
            dsm_status(@"hooked: presentChatText");
        }
    } else {
        retryNeeded = YES;
    }

    if (retryNeeded) {
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                         dispatch_get_main_queue(), NULL, (dispatch_function_t)dsm_install);
    }
}

__attribute__((constructor))
static void dsm_init(void) {
    dsm_status(@"loaded: DafeiyuPetAI constructor ran");
    dsm_install();
}

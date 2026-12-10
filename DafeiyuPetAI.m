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
    // 独立纯文本文件：cfprefsd / DafeiyuPet 都不碰它，不会被「拉取模型」等写 plist 的操作还原。
    // 文件内容填 responses 即启用 responses 协议；不存在/其他值 = chat。
    NSString *path = @"/var/mobile/Library/Preferences/.dafeiyupetai.protocol";
    NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    NSString *v = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([v caseInsensitiveCompare:@"responses"] == NSOrderedSame) return @"responses";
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

// 拼 messages（与原包一致：system + 最近 12 条历史 + 本条 user）
static NSArray *dsm_buildMessages(id config, id text, id history) {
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
    if ([text isKindOfClass:[NSString class]] && [text length]) {
        [arr addObject:@{@"role":@"user", @"content":text}];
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

// responses 协议自实现：拼请求、发送、解析、主线程回调 completion
static void dsm_sendResponses(id self, id text, id history, id completion) {
    AICompletion comp = (AICompletion)completion;

    id config = dsm_config();
    NSString *url = dsm_responsesURL(config);
    NSString *model = dsm_str(config, "model");
    NSString *key = dsm_key(dsm_str(config, "scope"));
    double temp = config ? ((double (*)(id, SEL))objc_msgSend)(config, sel_registerName("temperature")) : 0.85;

    if (!url.length || !model.length) {
        NSError *err = [NSError errorWithDomain:@"DafeiyuPetAI" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"配置缺失：请先在设置里填好 AI 端点与模型"}];
        dispatch_async(dispatch_get_main_queue(), ^{ if (comp) comp(nil, err); });
        return;
    }

    NSArray *messages = dsm_buildMessages(config, text, history);
    NSDictionary *body = @{
        @"model": model,
        @"input": messages,
        @"stream": @NO,
        @"max_output_tokens": @420,
        @"temperature": @(temp),
    };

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

    dsm_status([NSString stringWithFormat:@"responses -> %@ (model=%@)", url, model]);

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
                text = dsm_parseResponses(json);
                if (!text) {
                    outErr = [NSError errorWithDomain:@"DafeiyuPetAI" code:-2 userInfo:@{NSLocalizedDescriptionKey:@"端点未返回可识别的 responses 内容（该模型可能不支持 /responses）"}];
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (comp) comp(text, outErr);
            if (text) {
                dsm_status([NSString stringWithFormat:@"responses ok (HTTP %ld, %lu chars)", status, (unsigned long)text.length]);
            } else {
                NSString *why = outErr.localizedDescription ? outErr.localizedDescription : @"?";
                dsm_status([NSString stringWithFormat:@"responses fail: HTTP %ld, %@", status, why]);
            }
        });
    }];
    [task resume];
}

// ---------- 手动 swizzle（免 substrate） ----------

static IMP dsm_orig_request = NULL;

static void dsm_hooked_request(id self, SEL _cmd, id text, id history, id completion) {
    NSString *proto = dsm_protocol();
    if ([proto isEqualToString:@"responses"]) {
        dsm_sendResponses(self, text, history, completion);
        return;
    }
    // chat-completions 走原逻辑
    ((void (*)(id, SEL, id, id, id))dsm_orig_request)(self, _cmd, text, history, completion);
}

// DFYAI 是 DafeiyuPet.dylib 里的类，加载顺序不定 → 构造器 + 重试，等类出现再 swizzle。
static void dsm_install(void);

static void dsm_install(void) {
    Class cls = objc_getClass("DFYAI");
    Method m = cls ? class_getInstanceMethod(cls, sel_registerName("request:history:complete:")) : NULL;
    if (!m) {
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                         dispatch_get_main_queue(), NULL, (dispatch_function_t)dsm_install);
        return;
    }
    if (!dsm_orig_request) {
        dsm_orig_request = method_getImplementation(m);
        method_setImplementation(m, (IMP)dsm_hooked_request);
        dsm_status([NSString stringWithFormat:@"hooked: DFYAI found, protocol=%@", dsm_protocol()]);
    }
}

__attribute__((constructor))
static void dsm_init(void) {
    dsm_status(@"loaded: DafeiyuPetAI constructor ran");
    dsm_install();
}

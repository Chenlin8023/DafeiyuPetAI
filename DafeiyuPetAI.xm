//
//  DafeiyuPetAI.xm — com.minis.dafeiyupet 多供应商协议增强（companion hook）
//
//  第一版：协议抽象。偏好 AIProtocol = "chat"(默认，直通原逻辑) | "responses"(自实现)。
//    chat-completions：原包已实现，%orig 直通不动。
//    responses：hook request:history:complete:，按 OpenAI /v1/responses 协议
//               自己拼 input 请求体、发送、解析 output[]、主线程回调 completion。
//
//  还原依据（analysis/minis-dafeiyupet-172/work/decompiled.c）：
//    -[DFYAI request:history:complete:] @0x4850（3 参：text/history/completion）
//      内部拼 {role,content} messages → {model,messages,stream:false,max_tokens,temperature}
//    响应解析 FUN_00004f04：ollama→resp["message"]["content"]，openai→resp["choices"][0]["message"]["content"]
//    completion 块签名：void (^)(id content, NSError *error)，主线程回调
//    +[DFYAIConfiguration dfy_current:(id*)err] → 配置；+[DFYAICredentials dfy_keyForScope:error:] → key
//
//  注意：responses 协议仅当模型端点支持 /responses 才可用；不支持会据实把错误回给用户。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

typedef void (^AICompletion)(id content, NSError *error);

static NSString * const kPrefDomain = @"com.minis.dafeiyupet";
static NSString * const kStatusPath = @"/var/mobile/Library/Preferences/.dafeiyupetai.status";

static void dsm_status(NSString *s) {
    [s writeToFile:kStatusPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSLog(@"[DafeiyuPetAI] %@", s);
}

static NSString *dsm_pref(NSString *key) {
    return (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                           (__bridge CFStringRef)kPrefDomain);
}

static NSString *dsm_protocol(void) {
    // 直接读偏好文件，大小写不敏感扫 key（容错用户写成 aiprotocol / AIPROTOCOL 等）
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/com.minis.dafeiyupet.plist"];
    for (NSString *k in d) {
        if ([k caseInsensitiveCompare:@"aiprotocol"] == NSOrderedSame) {
            id v = d[k];
            if ([v isKindOfClass:[NSString class]] &&
                [v caseInsensitiveCompare:@"responses"] == NSOrderedSame) {
                return @"responses";
            }
        }
    }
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

%group AI
%hook DFYAI
- (void)request:(id)text history:(id)history complete:(id)completion {
    NSString *proto = dsm_protocol();
    if ([proto isEqualToString:@"responses"]) {
        dsm_sendResponses(self, text, history, completion);
        return;
    }
    // chat-completions 走原逻辑
    %orig;
}
%end
%end

// DFYAI 是 DafeiyuPet.dylib 里的类，加载顺序不定 → 构造器 + 重试，等类出现再 %init。
static void dsm_tryInit(void);

static void dsm_tryInit(void) {
    if (objc_getClass("DFYAI")) {
        %init(AI);
        dsm_status([NSString stringWithFormat:@"hooked: DFYAI found, protocol=%@", dsm_protocol()]);
    } else {
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                         dispatch_get_main_queue(), NULL, (dispatch_function_t)dsm_tryInit);
    }
}

%ctor {
    dsm_status(@"loaded: DafeiyuPetAI constructor ran");
    dsm_tryInit();
}

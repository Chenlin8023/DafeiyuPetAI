//
//  DFYAI.m — `DFYAI` 复原实现（运行时类名 DFYAICompat，见头文件说明）
//
//  对照反编译：analysis/minis-dafeiyupet-172/work/decompiled.c
//  原版行为要点（逐条对应）：
//    · 单例 + _messages / _identity 两个 ivar（@0x407c/@0x4124）
//    · 请求体 {model,messages,stream:false} + openai: max_tokens(420)/temperature
//    · 历史只取最近 12 条；role ∈ {system,assistant,user}；content 必须是 NSString 且 ≤8192
//    · 当前文本先 trim，非空且 ≤8192 字符
//    · 请求体上限 0x40000（纯文本；带图请求 DPYEXT 放宽到 4 MiB）；响应体上限 0x10000；HTTP ≥300 视为错误（401/403 特判）
//    · 响应 JSON 必须是 dictionary；responses→output[].message / openai→choices[0].message.content
//      （批次 2 起 Ollama 分支删除：官方 choice 只留 OpenAI 兼容，误存旧值按 openai 处理）
//    · 响应文本 trim 后 0<len≤8192，否则错误
//    · identity 变化时丢弃历史；completion 一律主线程
//
//  DPYEXT 标注 = 复原之外新增（responses 协议 / 多模态图片 / 历史图片 / 参数覆盖）。
//

#import "DFYAI.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <UIKit/UIKit.h>

// 说明：头文件已给出 nullable 契约，实现体不启用 NS_ASSUME_NONNULL，
// 避免与声明中的 nullable 冲突（clang 对实现体默认 nonnull 会报错）。

// ===== 原版常量 =====
// 批次 2.1：8192 → 32768。build.70 实机：联网搜索长回复触顶直接报错（04:16:19，
// 两轮搜索结果让回答变长，用户要求大幅提高）。流式文本上限 65536 仍是它的 2 倍够用；
// 历史条目 / 记忆前缀共用此常量，同步放宽。
static const NSUInteger kDFYAIMaxTextLength       = 0x8000;   // 32768
static const NSUInteger kDFYAIMaxHistoryItems     = 12;
// 批次 2.1：256 KiB → 1 MiB。长回复会进存档并在后续请求里作为历史重发，纯文本体放宽；
// 实际体量由 ctxTokens / 轮数 / 压缩控制。
static const NSUInteger kDFYAIMaxBodyBytes        = 0x100000; // 1 MiB（纯文本）
static const NSUInteger kDFYAIMaxBodyBytesMedia   = 0x400000; // DPYEXT：带图请求放宽到 4 MiB
// 批次 2.1：64 KiB → 512 KiB。chat 非流式响应体上限——3 万字 CJK 回复的 JSON 约 96 KB。
static const NSUInteger kDFYAIMaxResponseBytes    = 0x80000;  // 512 KiB
static const NSUInteger kDFYAIMaxModelLength      = 0x80;     // 128
// DPYEXT（build.50）：420 是原版给非思考模型的默认；DeepSeek thinking 模型把 max_tokens 烧在
// reasoning 上 → content 空（mirror fail code -4）或正文截断（build.49 实测 chat 协议两次）。
// responses 分支当年就不带 max_output_tokens（同理）；chat 分支默认提到 4096，maxTokens 偏好可覆盖。
static const NSInteger  kDFYAIMaxTokens           = 4096;
static const NSTimeInterval kDFYAIChatTimeout     = 45.0;
static const NSTimeInterval kDFYAIModelsTimeout   = 20.0;
// DPYEXT：流式（SSE）——每个增量各带一层 JSON 包装，completed 事件再带一遍全文，字节量远大于正文
static const NSTimeInterval kDFYAIStreamTimeout   = 150.0;   // 总时长
static const NSTimeInterval kDFYAIStreamIdleTimeout = 90.0;  // 包间空闲
static const unsigned long long kDFYAIMaxStreamBytes = 0x400000;        // 4 MiB
static const NSUInteger kDFYAIMaxStreamText       = 0x10000;            // 65536 字符（调用方再按 8192 截判）

static NSString * const kDFYAIErrorDomain = @"DafeiyuPet.AI";

// DPYEXT：HTTP 失败时挂在 error.userInfo 上的诊断串，声明见 DFYAI.h
NSString * const DFYAIErrorRequestInfoKey = @"DFYAIErrorRequestInfo";
static NSString * const kDFYAIIdentityFallback = @"invalid-configuration";
static NSString * const kDFYAIProtocolDomain = @"com.chenlin8023.dafeiyupetai";

static NSString * const kDFYAIErrorRedirect = @"禁止 HTTP 重定向（防止 API Key 被带到第三方）";
// DPYEXT（批次 2）：工具轮 reasoning 重放一条都没有时的合成占位开关。PetDFY 原版默认开，
// 但只在 plaintext 回传形态下生效；我们原样重放服务端发回的 reasoning 项，不主动发 include，
// 合成留给「服务端既不发 reasoning 又要求回传」的角落场景——默认关，实机遇到再开。
static const BOOL kDFYAISyntheticReasoning = NO;
static NSString * const kDFYAISyntheticReasoningText = @"-";

// ===== 原版错误码 =====
typedef NS_ENUM(NSInteger, DFYAIErrorCode) {
    DFYAIErrorInvalidKey       = -2,
    DFYAIErrorInvalidConfig    = -3,
    DFYAIErrorBadContent       = -4,
    DFYAIErrorTimeout          = -5,
    DFYAIErrorIdentityChanged  = -30,
    DFYAIErrorRedirectRefused  = -31,
    DFYAIErrorResponseTooLarge = -32,
    DFYAIErrorBadJSON          = -33,
};

static NSError *DFYAIError(NSInteger code, NSString * _Nullable description) {
    return [NSError errorWithDomain:kDFYAIErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: description ?: @""}];
}

static NSString *DFYAITrim(id _Nullable value) {
    if (![value isKindOfClass:[NSString class]]) return @"";
    return [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static BOOL DFYAIValidModel(id _Nullable value) {
    if (![value isKindOfClass:[NSString class]]) return NO;
    NSString *s = (NSString *)value;
    if (s.length == 0 || s.length > kDFYAIMaxModelLength) return NO;
    return [s rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location == NSNotFound;
}

static void DFYAICompleteOnMain(DFYAICompletion _Nullable completion, id _Nullable content, NSError * _Nullable error) {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(content, error);
    });
}

// ===== 平台类（主包 DafeiyuPet.dylib 提供，运行时解析，避免链接期依赖） =====

static id DFYAIConfigCurrent(NSError ** _Nullable error) {
    Class cls = objc_getClass("DFYAIConfiguration");
    if (!cls) {
        if (error) *error = DFYAIError(DFYAIErrorInvalidConfig, @"主包 AI 配置类不可用（DafeiyuPet 未加载？）");
        return nil;
    }
    return ((id (*)(id, SEL, NSError **))objc_msgSend)((id)cls, sel_registerName("dfy_current:"), error);
}

static id _Nullable DFYAIKeyForScope(id _Nullable scope, NSError ** _Nullable error) {
    Class cls = objc_getClass("DFYAICredentials");
    if (!cls) {
        if (error) *error = DFYAIError(DFYAIErrorInvalidConfig, @"主包凭据类不可用（DafeiyuPet 未加载？）");
        return nil;
    }
    return ((id (*)(id, SEL, id, NSError **))objc_msgSend)((id)cls, sel_registerName("dfy_keyForScope:error:"), scope, error);
}

static id _Nullable DFYPreferencesShared(void) {
    Class cls = objc_getClass("DFYPreferences");
    if (!cls) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("shared"));
}

static id _Nullable DFYPreferencesString(id prefs, NSString *key, NSString *fallback) {
    if (!prefs) return fallback;
    return ((id (*)(id, SEL, id, id))objc_msgSend)(prefs, sel_registerName("stringForKey:fallback:"), key, fallback);
}

static id _Nullable DFYAIGet(id _Nullable object, const char *selector) {
    if (!object) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, sel_registerName(selector));
}

static double DFYAIGetDouble(id _Nullable object, const char *selector) {
    if (!object) return 0.0;
    return ((double (*)(id, SEL))objc_msgSend)(object, sel_registerName(selector));
}

// ===== DPYEXT：本增强包自己的偏好（只读；v6 起协议 / 字数以官方域为准） =====
// 这两个键的设置行已并入官方设置面板（供应商页），官方 DFYPreferences 写进官方域
// com.minis.dafeiyupet；自己域里的旧值仅作迁移兜底。

static id _Nullable DFYAIOwnPref(NSString *key) {
    CFPreferencesAppSynchronize(CFSTR("com.minis.dafeiyupet"));
    id official = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                                  CFSTR("com.minis.dafeiyupet"));
    if (official) return official;
    return (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kDFYAIProtocolDomain);
}

static NSString *DFYAIProtocolPreference(void) {
    id value = DFYAIOwnPref(@"protocol");
    if ([value isKindOfClass:[NSNumber class]]) {           // 官方面板 choice：索引 0=chat 1=responses
        return [(NSNumber *)value integerValue] == 1 ? @"responses" : @"chat";
    }
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value caseInsensitiveCompare:@"responses"] == NSOrderedSame) {
        return @"responses";
    }
    return @"chat";
}

static NSInteger DFYAIMaxTokensPreference(void) {
    id value = DFYAIOwnPref(@"maxTokens");
    if ([value respondsToSelector:@selector(integerValue)]) {
        NSInteger n = [value integerValue];
        if (n > 0) return MIN(MAX(n, 16), 65536);   // 批次 2.1：钢位 8192 → 65536（chat max_tokens 可拉满）
    }
    return kDFYAIMaxTokens;
}

// ===== DPYEXT（批次 2）：思维链 / 推理强度（供应商页 choice 行写官方域索引；语义对齐 PetDFY）=====

/// choice 行读值：官方面板写 NSNumber 索引，老版本写字符串——两种都接，非法回落默认
static NSString *DFYAIPrefChoice(NSString *key, NSArray<NSString *> *values, NSString *fallback) {
    id value = DFYAIOwnPref(key);
    if ([value isKindOfClass:[NSNumber class]]) {
        NSInteger idx = [value integerValue];
        if (idx >= 0 && (NSUInteger)idx < values.count) return values[idx];
    } else if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
        for (NSString *candidate in values) {
            if ([candidate caseInsensitiveCompare:(NSString *)value] == NSOrderedSame) return candidate;
        }
    }
    return fallback;
}

/// 思维链：auto = 不发字段（服务端自己决定）；off = 下发 effort none；on 只改 effort 取值
static NSString *DFYAICurrentThinking(void) {
    return DFYAIPrefChoice(@"thinking", @[@"auto", @"on", @"off"], @"auto");
}

/// 推理强度（批次 2.1 改自由档位）：各服务商支持的枚举不同（low / high / max…），原样下发；
/// 留空 / auto = 不发字段。旧 choice 行写的是 NSNumber 索引，按当时的 8 档表映射兼容。
static NSString *DFYAICurrentEffort(void) {
    id value = DFYAIOwnPref(@"reasoningEffort");
    if ([value isKindOfClass:[NSNumber class]]) {
        static NSArray<NSString *> *legacy;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            legacy = @[@"auto", @"none", @"minimal", @"low", @"medium", @"high", @"xhigh", @"max"];
        });
        NSInteger idx = [value integerValue];
        return (idx >= 0 && (NSUInteger)idx < legacy.count) ? legacy[idx] : @"auto";
    }
    if ([value isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)value stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length && s.length <= 16) {
            if ([s caseInsensitiveCompare:@"auto"] == NSOrderedSame) return @"auto";
            return s.lowercaseString;
        }
    }
    return @"auto";
}

// ===== 角色白名单（对应 0x95c58 常量数组：system/assistant/user） =====
static BOOL DFYAIAllowedRole(id _Nullable role) {
    if (![role isKindOfClass:[NSString class]]) return NO;
    return [role isEqualToString:@"system"] || [role isEqualToString:@"assistant"] || [role isEqualToString:@"user"];
}

// ===== DPYEXT：多模态 content =====

static NSString *DFYAIImageMimeType(NSData *data) {
    const unsigned char *b = data.bytes;
    if (data.length >= 8 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) return @"image/png";
    if (data.length >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) return @"image/jpeg";
    if (data.length >= 4 && b[0] == 'G' && b[1] == 'I' && b[2] == 'F' && b[3] == '8') return @"image/gif";
    if (data.length >= 12 && b[8] == 'W' && b[9] == 'E' && b[10] == 'B' && b[11] == 'P') return @"image/webp";
    return @"image/jpeg";
}

static NSString *DFYAIDataURI(NSData *data) {
    return [NSString stringWithFormat:@"data:%@;base64,%@",
            DFYAIImageMimeType(data),
            [data base64EncodedStringWithOptions:0]];
}

/// 从 messages 的 content（字符串或 parts 数组）里取回纯文本，供历史图片匹配。
static NSString * _Nullable DFYAITextFromContent(id _Nullable content) {
    if ([content isKindOfClass:[NSString class]]) return content;
    if (![content isKindOfClass:[NSArray class]]) return nil;
    NSMutableString *text = [NSMutableString string];
    for (id part in (NSArray *)content) {
        if (![part isKindOfClass:[NSDictionary class]]) continue;
        NSString *t = part[@"text"];
        if ([t isKindOfClass:[NSString class]]) [text appendString:t];
    }
    return text.length ? text : nil;
}

static id DFYAIMessageObject(NSString *role, NSString *text, NSData * _Nullable image, BOOL responses) {
    if (image.length > 0 && [role isEqualToString:@"user"]) {
        NSString *uri = DFYAIDataURI(image);
        NSArray *parts;
        if (responses) {
            parts = @[ @{@"type": @"input_text", @"text": text ?: @""},
                       @{@"type": @"input_image", @"image_url": uri} ];
        } else {
            parts = @[ @{@"type": @"text", @"text": text ?: @""},
                       @{@"type": @"image_url", @"image_url": @{@"url": uri}} ];
        }
        if (responses) {
            return @{@"type": @"message", @"role": role, @"content": parts};
        }
        return @{@"role": role, @"content": parts};
    }
    // DPYEXT：Responses 的 input 条目一律用带 type 的标准 message 项。省略 type 的
    // EasyInputMessage 只有官方端点宽松接受，按 type 解析的中转站会直接 400。
    if (responses) {
        return @{@"type": @"message", @"role": role,
                 @"content": @[ @{@"type": @"input_text", @"text": text ?: @""} ]};
    }
    return @{@"role": role, @"content": text ?: @""};
}

static NSURL *DFYAIResponsesURL(NSURL *chatURL) {
    NSString *s = chatURL.absoluteString;
    if (!s.length) return chatURL;
    if ([s hasSuffix:@"/chat/completions"]) {
        return [NSURL URLWithString:[s stringByReplacingOccurrencesOfString:@"/chat/completions"
                                                                 withString:@"/responses"]];
    }
    if ([s hasSuffix:@"/"]) return [NSURL URLWithString:[s stringByAppendingString:@"responses"]];
    return [NSURL URLWithString:[s stringByAppendingString:@"/responses"]];
}

/// 解析 JSON 里的 API 错误对象：{"error":{"message":"..."}} / {"error":"..."}
static NSString * _Nullable DFYAIAPIErrorText(id _Nullable json) {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    id err = ((NSDictionary *)json)[@"error"];
    if ([err isKindOfClass:[NSDictionary class]]) {
        NSString *message = ((NSDictionary *)err)[@"message"];
        if ([message isKindOfClass:[NSString class]] && message.length) return message;
    }
    if ([err isKindOfClass:[NSString class]] && [(NSString *)err length]) return err;
    NSString *info = ((NSDictionary *)json)[@"message"];
    if ([info isKindOfClass:[NSString class]] && info.length) return info;
    return nil;
}

/// DPYEXT：响应体不是 JSON 时（网关的 HTML 404/502 页等）从原文里抠一句可读的错误。
static NSString * _Nullable DFYAIRawErrorText(NSData *data) {
    if (!data.length) return nil;
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s.length) return nil;
    NSRange open = [s rangeOfString:@"<title" options:NSCaseInsensitiveSearch];
    if (open.location != NSNotFound) {
        NSRange rest = NSMakeRange(open.location, s.length - open.location);
        NSRange start = [s rangeOfString:@">" options:0 range:rest];
        NSRange end = [s rangeOfString:@"</title>" options:NSCaseInsensitiveSearch range:rest];
        if (start.location != NSNotFound && end.location > start.location + 1) {
            return [[s substringWithRange:NSMakeRange(start.location + 1, end.location - start.location - 1)]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        }
    }
    s = [[s componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
         componentsJoinedByString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"<[^>]*>" withString:@""
                                             options:NSRegularExpressionSearch
                                               range:NSMakeRange(0, s.length)];
    return s.length ? s : nil;
}

/// DPYEXT：请求体脱敏摘要——只留结构：图片 data URI 换占位、长文本截短。
/// HTTP 4xx 时挂到 error.userInfo[DFYAIErrorRequestInfoKey]，排障日志用（不含 API Key）。
static id DFYAIRequestDebugValue(id value) {
    if ([value isKindOfClass:[NSString class]]) {
        NSString *s = value;
        if ([s hasPrefix:@"data:image"]) {
            return [NSString stringWithFormat:@"<image %lu chars>", (unsigned long)s.length];
        }
        if (s.length > 120) return [[s substringToIndex:120] stringByAppendingString:@"…"];
        return s;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        [(NSDictionary *)value enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
            out[key] = DFYAIRequestDebugValue(obj);
        }];
        return out;
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id item in (NSArray *)value) [out addObject:DFYAIRequestDebugValue(item)];
        return out;
    }
    return value;
}

static NSString *DFYAIRequestInfo(NSURLRequest *request, NSDictionary *body) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:DFYAIRequestDebugValue(body)
                                                   options:NSJSONWritingSortedKeys
                                                     error:NULL];
    NSString *text = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : nil;
    if (text.length > 900) text = [[text substringToIndex:900] stringByAppendingString:@"…"];
    return [NSString stringWithFormat:@"%@ %@ | %@", request.HTTPMethod ?: @"?",
            request.URL.absoluteString ?: @"?", text ?: @"?"];
}

#pragma mark - 模型拉取任务（对应 DFYAIModelTask）

@implementation DFYAIModelTaskCompat
- (void)cancel {
    self.cancelled = YES;
    [self.child cancel];
}
@end

#pragma mark - 传输层（对应 DFYAITransport dfy_start:identity:complete:）

typedef void (^DFYAITransportBlock)(id _Nullable json, NSError * _Nullable error);

@interface DFYAITransportCompat : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong, nullable) NSURLSession *session;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *task;
@property (nonatomic, strong) NSMutableData *buffer;
@property (nonatomic, strong, nullable) NSError *failure;
@property (nonatomic, copy, nullable) NSString *identity;
@property (nonatomic, copy, nullable) DFYAITransportBlock completion;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) NSInteger httpStatus;   // DPYEXT：≥300 时留着读完响应体再报错
// DPYEXT：流式（SSE）。Codex 型中转站只收 "stream": true（实机 openminds.one 的 400 原文）。
// 传输层只负责把增量拼成完整正文，收场时还原成非流式响应的 JSON 形状，调用方解析不用改。
@property (nonatomic, assign) BOOL streamExpected;   // 请求侧声明了要流式 → 放宽总时长
@property (nonatomic, assign) BOOL streaming;        // 响应真是 text/event-stream
@property (nonatomic, copy) NSString *protocolName;  // responses / chat：决定还原成哪种 JSON
@property (nonatomic, strong, nullable) NSMutableData *pending;      // 还没切出完整事件的 SSE 字节
@property (nonatomic, strong, nullable) NSMutableString *streamText; // 累积的正文
// DPYEXT：chat 流里 thinking 模型的 reasoning_content 增量。工具轮回传 assistant 条目时
// 必须原样带上（DeepSeek 400 实锤：The reasoning_content in the thinking mode must be
// passed back to the API——build.48 chat 协议工具轮翻车根因）。
@property (nonatomic, strong, nullable) NSMutableString *streamReasoning;
@property (nonatomic, copy, nullable) NSString *streamError;         // 流内错误事件带的原因
@property (nonatomic, assign) unsigned long long streamBytes;
@property (nonatomic, assign) NSUInteger streamEvents;               // 排障：处理过的事件数
@property (nonatomic, copy, nullable) NSString *streamFirstEvent;    // 排障：首个事件类型
@property (nonatomic, strong, nullable) NSMutableArray<NSDictionary *> *functionCalls; // DPYEXT：流内捕获的 function_call 项
// DPYEXT：流内捕获的 reasoning 输出项（responses）。DeepSeek thinking 模型要求把上一轮的
// reasoning 原样传回（build.68 实机 400：The reasoning_text in the thinking mode must be
// passed back to the API），工具轮在 function_call 前重放这些项。
@property (nonatomic, strong, nullable) NSMutableArray<NSDictionary *> *reasoningItems;
- (NSURLSessionDataTask *)startRequest:(NSURLRequest *)request
                              identity:(NSString *)identity
                              complete:(DFYAITransportBlock)complete;
@end

@implementation DFYAITransportCompat

- (NSURLSessionDataTask *)startRequest:(NSURLRequest *)request
                              identity:(NSString *)identity
                              complete:(DFYAITransportBlock)complete {
    self.identity = identity;
    self.completion = complete;
    self.buffer = [NSMutableData data];

    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    // 流式：包间空闲放宽到 90 秒（推理模型可能先闷头想一阵才吐第一个字），总时长另放宽——
    // 卡在哪一步由排障日志的 stream events=/first= 给出
    config.timeoutIntervalForRequest = self.streamExpected ? kDFYAIStreamIdleTimeout : kDFYAIChatTimeout;
    config.timeoutIntervalForResource = self.streamExpected ? kDFYAIStreamTimeout : 75.0;
    config.URLCache = nil;
    config.HTTPCookieStorage = nil;
    config.HTTPShouldSetCookies = NO;
    config.URLCredentialStorage = nil;

    self.session = [NSURLSession sessionWithConfiguration:config
                                                 delegate:self
                                            delegateQueue:[NSOperationQueue mainQueue]];
    self.task = [self.session dataTaskWithRequest:request];
    [self.task resume];
    return self.task;
}

#pragma mark DPYEXT：SSE 流式解析

- (void)dfyai_failStream:(NSString *)message {
    if (!self.failure) self.failure = DFYAIError(DFYAIErrorResponseTooLarge, message);
    [self.task cancel];
}

- (void)dfyai_streamConsume:(NSData *)data {
    self.streamBytes += data.length;
    if (self.streamBytes > kDFYAIMaxStreamBytes) {
        [self dfyai_failStream:@"流式响应体超过 4 MiB 上限"];
        return;
    }
    [self.pending appendData:data];
    // 事件以空行结尾：LF 版 "\n\n" 或 CRLF 版 "\r\n\r\n"，取先出现的；分隔符可能跨包，留着下次再切
    NSData *lf2 = [NSData dataWithBytes:"\n\n" length:2];
    NSData *crlf2 = [NSData dataWithBytes:"\r\n\r\n" length:4];
    for (;;) {
        NSRange whole = NSMakeRange(0, self.pending.length);
        NSRange a = [self.pending rangeOfData:lf2 options:0 range:whole];
        NSRange b = [self.pending rangeOfData:crlf2 options:0 range:whole];
        NSRange sep = a;
        if (a.location == NSNotFound || (b.location != NSNotFound && b.location < a.location)) sep = b;
        if (sep.location == NSNotFound) break;
        NSData *chunk = [self.pending subdataWithRange:NSMakeRange(0, sep.location)];
        [self.pending replaceBytesInRange:NSMakeRange(0, sep.location + sep.length) withBytes:NULL length:0];
        [self dfyai_streamEvent:chunk];
        if (self.failure) return;
    }
}

- (void)dfyai_streamEvent:(NSData *)chunk {
    NSString *block = [[NSString alloc] initWithData:chunk encoding:NSUTF8StringEncoding];
    if (!block) return;
    NSMutableString *data = [NSMutableString string];
    NSString *eventType = nil;
    for (NSString *raw in [block componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByReplacingOccurrencesOfString:@"\r" withString:@""];
        if ([line hasPrefix:@"event:"]) {
            eventType = [[line substringFromIndex:6]
                         stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        } else if ([line hasPrefix:@"data:"]) {
            NSString *value = [line substringFromIndex:5];
            if ([value hasPrefix:@" "]) value = [value substringFromIndex:1];
            if (data.length) [data appendString:@"\n"];
            [data appendString:value];
        }
        // 其余（注释行 ": keep-alive"、id:、retry:）忽略
    }
    if (!data.length) return;
    if ([data isEqualToString:@"[DONE]"]) return;
    id json = [NSJSONSerialization JSONObjectWithData:[data dataUsingEncoding:NSUTF8StringEncoding]
                                               options:0 error:NULL];
    [self dfyai_streamJSON:json type:eventType];
}

- (void)dfyai_appendStreamText:(NSString *)text {
    if (![text isKindOfClass:[NSString class]] || !text.length) return;
    if (self.streamText.length + text.length > kDFYAIMaxStreamText) {
        [self dfyai_failStream:@"流式回复超过长度上限"];
        return;
    }
    [self.streamText appendString:text];
}

- (void)dfyai_streamJSON:(id)json type:(NSString *)eventType {
    if (![json isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *event = (NSDictionary *)json;
    id typeValue = event[@"type"];
    NSString *type = [typeValue isKindOfClass:[NSString class]] ? typeValue : eventType;
    self.streamEvents++;
    if (!self.streamFirstEvent.length && type.length) self.streamFirstEvent = type;

    // ---- OpenAI Responses 事件 ----
    if ([type isEqualToString:@"response.output_text.delta"]) {
        [self dfyai_appendStreamText:event[@"delta"]];
        return;
    }
    if ([type isEqualToString:@"response.output_text.done"]) {
        // 平时靠 delta 已经拼齐；只在实现不发 delta 时兜底
        if (self.streamText.length == 0) [self dfyai_appendStreamText:event[@"text"]];
        return;
    }
    if ([type isEqualToString:@"response.completed"]) {
        // 兜底：个别实现只发 completed 不发 delta，从完整响应对象里取 output_text
        if (self.streamText.length == 0) {
            id response = event[@"response"];
            id output = [response isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)response)[@"output"] : nil;
            if ([output isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)output) {
                    id parts = [item isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)item)[@"content"] : nil;
                    if (![parts isKindOfClass:[NSArray class]]) continue;
                    for (id part in (NSArray *)parts) {
                        if ([part isKindOfClass:[NSDictionary class]] &&
                            [((NSDictionary *)part)[@"type"] isEqual:@"output_text"]) {
                            [self dfyai_appendStreamText:((NSDictionary *)part)[@"text"]];
                        }
                    }
                }
            }
        }
        // DPYEXT：function calling 兜底——实现不发 output_item.done 时从完整响应里取调用项
        id response = event[@"response"];
        id output = [response isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)response)[@"output"] : nil;
        if ([output isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)output) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                if ([((NSDictionary *)item)[@"type"] isEqual:@"function_call"]) {
                    if (!self.functionCalls) self.functionCalls = [NSMutableArray array];
                    [self.functionCalls addObject:item];
                }
            }
        }
        [self dfyai_captureReasoningFromOutput:output];
        return;
    }
    if ([type isEqualToString:@"response.incomplete"]) {
        id response = event[@"response"];
        id details = [response isKindOfClass:[NSDictionary class]]
            ? ((NSDictionary *)response)[@"incomplete_details"] : nil;
        id reason = [details isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)details)[@"reason"] : nil;
        // 已有正文就按截断处理交给调用方；一个字没有才报错，并带上原因（多半是输出上限）
        if (self.streamText.length == 0) {
            self.streamError = [NSString stringWithFormat:@"响应未完成（%@）",
                                [reason isKindOfClass:[NSString class]] ? reason : @"response.incomplete"];
        }
        return;
    }
    if ([type isEqualToString:@"response.failed"]) {
        NSString *message = nil;
        id response = event[@"response"];
        if ([response isKindOfClass:[NSDictionary class]]) message = DFYAIAPIErrorText(response);
        if (!message.length) message = DFYAIAPIErrorText(event);
        self.streamError = message.length ? message : @"响应失败（response.failed）";
        return;
    }
    if ([type isEqualToString:@"error"]) {
        NSString *message = DFYAIAPIErrorText(event);
        self.streamError = message.length ? message : @"服务端返回流内错误";
        return;
    }
    if ([type isEqualToString:@"response.output_item.done"]) {
        // DPYEXT：function calling——模型选择调用工具时正文可能一个字没有，靠这里拿完整调用项
        id item = event[@"item"];
        if ([item isKindOfClass:[NSDictionary class]] &&
            [((NSDictionary *)item)[@"type"] isEqual:@"function_call"]) {
            if (!self.functionCalls) self.functionCalls = [NSMutableArray array];
            [self.functionCalls addObject:item];
        }
        if ([item isKindOfClass:[NSDictionary class]] &&
            [((NSDictionary *)item)[@"type"] isEqual:@"reasoning"]) {
            [self dfyai_captureReasoningItem:item];
        }
        return;
    }
    // DPYEXT：reasoning 增量（response.reasoning_text.delta 等）——有的实现不发 reasoning
    // 输出项只发增量文本；没有可重放的 reasoning 项时用它合成一条，保住多轮结构
    if ([type hasPrefix:@"response.reasoning"]) {
        id delta = event[@"delta"];
        if ([delta isKindOfClass:[NSString class]] && [(NSString *)delta length]) {
            if (!self.streamReasoning) self.streamReasoning = [NSMutableString string];
            [self.streamReasoning appendString:delta];
        }
        return;
    }
    if ([type hasPrefix:@"response."]) return;   // created / in_progress / output_item.* / reasoning 等过程事件

    // ---- chat completions 流：choices[0].delta.content ----
    id choices = event[@"choices"];
    if ([choices isKindOfClass:[NSArray class]] && [(NSArray *)choices count]) {
        id first = ((NSArray *)choices)[0];
        if ([first isKindOfClass:[NSDictionary class]]) {
            id delta = ((NSDictionary *)first)[@"delta"];
            if ([delta isKindOfClass:[NSDictionary class]]) {
                [self dfyai_appendStreamText:((NSDictionary *)delta)[@"content"]];
                // DPYEXT：thinking 模型增量还带 reasoning_content——工具轮回传必带（否则 400）
                id reasoning = ((NSDictionary *)delta)[@"reasoning_content"];
                if ([reasoning isKindOfClass:[NSString class]] && [(NSString *)reasoning length]) {
                    if (!self.streamReasoning) self.streamReasoning = [NSMutableString string];
                    [self.streamReasoning appendString:reasoning];
                }
            }
        }
        return;
    }

    // 既不是已知事件、又带 error / message 字段的，当错误
    NSString *apiError = DFYAIAPIErrorText(event);
    if (apiError.length) self.streamError = apiError;
}

/// 流式收场：把累积正文还原成调用方已经会解析的非流式 JSON
- (id)dfyai_streamResult {
    NSString *text = self.streamText ?: @"";
    if ([self.protocolName isEqualToString:@"responses"]) {
        NSMutableArray *output = [NSMutableArray array];
        // DPYEXT：reasoning 输出项原样并回（工具轮要在 function_call 前重放）；
        // 只有增量文本、没有输出项时合成一条占位（形状对齐原版逆向：summary 空 + reasoning_text）
        [output addObjectsFromArray:self.reasoningItems ?: @[]];
        if (self.reasoningItems.count == 0 && self.streamReasoning.length) {
            [output addObject:@{ @"type": @"reasoning", @"summary": @[],
                                 @"content": @[ @{ @"type": @"reasoning_text",
                                                   @"text": [self.streamReasoning copy] } ] }];
        }
        [output addObjectsFromArray:self.functionCalls ?: @[]];
        [output addObject:@{ @"type": @"message", @"role": @"assistant",
                             @"content": @[ @{ @"type": @"output_text", @"text": text } ] }];
        return @{ @"output": output };
    }
    // DPYEXT：chat 分支把 reasoning_content 并回 message，工具轮提取链才有料可回传
    NSMutableDictionary *message = [NSMutableDictionary dictionaryWithDictionary:
        @{ @"role": @"assistant", @"content": text }];
    if (self.streamReasoning.length) message[@"reasoning_content"] = [self.streamReasoning copy];
    return @{ @"choices": @[ @{ @"message": message } ] };
}

/// DPYEXT：从响应 output 数组里收 reasoning 输出项（原样保存，供工具轮重放）
- (void)dfyai_captureReasoningFromOutput:(id)output {
    if (![output isKindOfClass:[NSArray class]]) return;
    for (id item in (NSArray *)output) {
        if ([item isKindOfClass:[NSDictionary class]] &&
            [((NSDictionary *)item)[@"type"] isEqual:@"reasoning"]) {
            [self dfyai_captureReasoningItem:item];
        }
    }
}

- (void)dfyai_captureReasoningItem:(NSDictionary *)item {
    if (![item isKindOfClass:[NSDictionary class]]) return;
    if (!self.reasoningItems) self.reasoningItems = [NSMutableArray array];
    [self.reasoningItems addObject:item];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    // 原版：拒绝一切重定向，避免 Authorization 被 302 带到第三方。
    self.failure = DFYAIError(DFYAIErrorRedirectRefused, kDFYAIErrorRedirect);
    completionHandler(nil);
}

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential * _Nullable))completionHandler {
    // 原版：serverTrust 走默认处理，其它一律取消。
    BOOL isServerTrust = [challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust];
    completionHandler(isServerTrust ? NSURLSessionAuthChallengePerformDefaultHandling
                                    : NSURLSessionAuthChallengeCancelAuthenticationChallenge,
                      nil);
}

- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    if (!self.failure && [response isKindOfClass:[NSHTTPURLResponse class]]) {
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        NSInteger status = http.statusCode;
        if (status == 401 || status == 403) {
            self.failure = DFYAIError(status, @"API Key 无效、已过期或无权限");
        } else if (status >= 300) {
            // DPYEXT：其余错误码不在这里取消——响应体里有服务端的拒绝原因
            // （参数不支持 / 路径不对 / 模型不存在…），读完再报，否则只能看到一个裸状态码。
            self.httpStatus = status;
        } else if ([http.MIMEType.lowercaseString isEqualToString:@"text/event-stream"]) {
            // DPYEXT：以响应的 Content-Type 为准进入流式，不认请求里声没声明
            self.streaming = YES;
            self.pending = [NSMutableData data];
            self.streamText = [NSMutableString string];
        }
    }
    if (response.expectedContentLength > (long long)kDFYAIMaxResponseBytes) {
        self.failure = DFYAIError(DFYAIErrorResponseTooLarge, @"响应体超过 64 KiB 上限");
    }
    completionHandler(self.failure ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    if (self.failure) return;
    if (self.streaming) {
        // 流式逐事件消化，不在 buffer 里囤整包
        [self dfyai_streamConsume:data];
        return;
    }
    if (self.buffer.length + data.length > kDFYAIMaxResponseBytes) {
        self.failure = DFYAIError(DFYAIErrorResponseTooLarge, @"响应体超过 64 KiB 上限");
        [dataTask cancel];
        return;
    }
    [self.buffer appendData:data];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError * _Nullable)error {
    if (self.finished) return;
    self.finished = YES;

    NSError *outError = self.failure;
    id json = nil;

    if (!outError) {
        if (error.code == NSURLErrorTimedOut) {
            outError = DFYAIError(DFYAIErrorTimeout, @"请求超时");
        } else {
            outError = error;
        }
    }

    // 原版：完成时再比对一次 identity（配置在请求期间被改 → 丢弃结果）。
    if (!outError) {
        NSError *cfgError = nil;
        id cfg = DFYAIConfigCurrent(&cfgError);
        NSString *currentIdentity = cfg ? DFYAIGet(cfg, "identity") : nil;
        if (![self.identity isEqual:currentIdentity]) {
            outError = DFYAIError(DFYAIErrorIdentityChanged, @"AI 配置已变更，本次响应已丢弃");
        }
    }

    if (!outError) {
        // DPYEXT：声明了流式、响应是 2xx 却没标 text/event-stream 的，看正文开头再认一次
        //（有的中转站流式响应标成 text/plain 或 application/json）
        if (self.streamExpected && !self.streaming && self.buffer.length >= 5 &&
            memcmp(self.buffer.bytes, "data:", 5) == 0) {
            self.streaming = YES;
            self.pending = [NSMutableData data];
            self.streamText = [NSMutableString string];
            [self dfyai_streamConsume:self.buffer];
            self.buffer = [NSMutableData data];
            if (self.failure) outError = self.failure;
        }
        if (self.streaming && !outError && self.pending.length) {
            // 最后一个事件后面没跟空行就断流：把尾巴当完整事件收掉
            NSData *tail = [self.pending copy];
            self.pending = [NSMutableData data];
            [self dfyai_streamEvent:tail];
        }
    }

    if (!outError) {
        if (self.streaming) {
            // DPYEXT：流内错误事件 → 直接成错；否则把拼好的正文还原成非流式 JSON 交给调用方。
            // 流被掐断且没收到正文时 json 里正文为空，由调用方按"响应内容为空"报错
            if (self.streamError.length) {
                outError = DFYAIError(DFYAIErrorBadContent, self.streamError);
            } else {
                json = [self dfyai_streamResult];
            }
        } else {
            NSError *jsonError = nil;
            NSData *buf = self.buffer;
            if (buf.length) {
                json = [NSJSONSerialization JSONObjectWithData:buf options:0 error:&jsonError];
            }
            if (self.httpStatus >= 300) {
                // DPYEXT：把服务端错误原文（error.message / message，非 JSON 则取页面标题）带出来，最多 240 字
                NSString *detail = DFYAIAPIErrorText(json);
                if (!detail.length) detail = DFYAIRawErrorText(buf);
                if (detail.length > 240) detail = [[detail substringToIndex:240] stringByAppendingString:@"…"];
                NSString *text = [NSString stringWithFormat:@"HTTP %ld", (long)self.httpStatus];
                if (detail.length) text = [text stringByAppendingFormat:@": %@", detail];
                outError = DFYAIError(self.httpStatus, text);
                json = nil;
            } else if (![json isKindOfClass:[NSDictionary class]]) {
                json = nil;
                outError = DFYAIError(DFYAIErrorBadJSON, @"响应不是合法 JSON 对象");
            }
        }
    }

    DFYAITransportBlock completion = self.completion;
    self.completion = nil;

    if (completion) completion(json, outError);

    [self.session finishTasksAndInvalidate];
    self.session = nil;
    self.task = nil;
}

@end

#pragma mark - DFYAICompat

@interface DFYAICompat ()
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *messages;
@property (nonatomic, strong) DFYAITransportCompat *activeTransport; // 仅用于保活（session 也会持有 delegate）
// DPYEXT：function calling 循环
- (nullable NSURLSessionDataTask *)dfyai_roundRequest:(id)text
                                               history:(id _Nullable)history
                                              complete:(nullable DFYAICompletion)completion
                                             extraItems:(nullable NSArray<NSDictionary *> *)extraItems
                                                  round:(NSUInteger)round;
- (nullable NSDictionary *)dfyai_extractToolCallFromJSON:(id)json responses:(BOOL)responses;
- (nullable NSArray<NSDictionary *> *)dfyai_extractReasoningFromJSON:(id)json responses:(BOOL)responses;
- (NSArray<NSDictionary *> *)dfyai_toolFollowUpItems:(NSDictionary *)call
                                              output:(NSString *)output
                                     reasoningItems:(nullable NSArray<NSDictionary *> *)reasoningItems
                                           responses:(BOOL)responses;
- (NSString *)dfyai_extractContentFromJSON:(id)json responses:(BOOL)responses;
- (NSArray<NSString *> *)dfyai_modelsFromJSON:(id)json;
@end

@implementation DFYAICompat

+ (instancetype)shared {
    static DFYAICompat *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[self alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _messages = [NSMutableArray array];
        _maxHistoryImages = 2;
        _maxHistoryItems = 12;   // 对齐原版：末 12 条 = 6 轮
    }
    return self;
}

#pragma mark 配置读取（原版 6 个只读 getter）

- (NSString *)apiKey {
    id cfg = DFYAIConfigCurrent(NULL);
    if (!cfg) return nil;
    return DFYAIKeyForScope(DFYAIGet(cfg, "scope"), NULL);
}

- (NSString *)baseURL {
    NSString *value = DFYPreferencesString(DFYPreferencesShared(), @"AIBaseURL", @"https://api.deepseek.com");
    return value;
}

- (NSString *)model {
    return DFYAIGet(DFYAIConfigCurrent(NULL), "model");
}

- (NSString *)endpoint {
    return [DFYAIGet(DFYAIConfigCurrent(NULL), "chatURL") absoluteString];
}

- (NSString *)systemPrompt {
    return DFYAIGet(DFYAIConfigCurrent(NULL), "prompt");
}

- (BOOL)isConfigured {
    id cfg = DFYAIConfigCurrent(NULL);
    if (!cfg) return NO;
    if ([[DFYAIGet(cfg, "chatURL") scheme] isEqualToString:@"http"]) return YES;
    return self.apiKey.length > 0;
}

- (NSString *)providerIdentity {
    NSString *identity = DFYAIGet(DFYAIConfigCurrent(NULL), "identity");
    return identity.length ? identity : kDFYAIIdentityFallback;
}

#pragma mark 请求构造（原版 -[DFYAI dfy_requestForConfig:models:error:]，@0x44c8）

- (NSURLRequest *)dfy_requestForConfig:(id)config
                                models:(BOOL)models
                                 error:(NSError **)error {
    NSURL *url = DFYAIGet(config, models ? "modelsURL" : "chatURL");
    if (!url) {
        if (error) *error = DFYAIError(DFYAIErrorInvalidConfig, @"AI 端点 URL 为空");
        return nil;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = models ? kDFYAIModelsTimeout : kDFYAIChatTimeout;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    // 批次 2：Ollama 接口已去掉（官方 choice 只留 OpenAI 兼容），一律走 Key / Authorization。

    // 只有 https 才取 Key / 加 Authorization（http 内网端点原版不加头）。
    if (![[request.URL scheme] isEqualToString:@"https"]) {
        return request;
    }

    id scope = DFYAIGet(config, "scope");
    NSString *key = nil;
    if (error) {
        key = DFYAIKeyForScope(scope, error);
        if (*error) return nil;
        if (!key.length) {
            *error = DFYAIError(DFYAIErrorInvalidKey, @"未配置 API Key（Keychain 读取为空或失败）");
            return nil;
        }
    } else {
        NSError *keyError = nil;
        key = DFYAIKeyForScope(scope, &keyError);
        if (!key.length) return nil;
    }

    // 原版对 Key 有长度上限且拒绝控制字符（上限常量反编译不可读，取 512 与常见 Key 长度上界对齐）。
    BOOL illegal = key.length > 512 ||
        [key rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound;
    if (illegal) {
        if (error) *error = DFYAIError(DFYAIErrorInvalidKey, @"API Key 含非法字符或长度异常");
        return nil;
    }

    [request setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    return request;
}

#pragma mark 请求主流程（原版 -[DFYAI request:history:complete:]，@0x4764）

- (NSURLSessionDataTask *)request:(id)text
                          history:(id)history
                         complete:(DFYAICompletion)completion {
    // DPYEXT：工具调用循环入口（round 0）。模型返回 function_call 时，后续轮在
    // dfyai_roundRequest 的完成回调里经 functionCallHandler 执行并自动重发。
    return [self dfyai_roundRequest:text history:history complete:completion extraItems:nil round:0];
}

/// DPYEXT：带轮次的请求实现。extraItems = 工具后续轮追加进 input 尾部的条目
/// （responses: function_call / function_call_output；chat: assistant.tool_calls + role=tool）。
- (NSURLSessionDataTask *)dfyai_roundRequest:(id)text
                                     history:(id)history
                                    complete:(DFYAICompletion)completion
                                   extraItems:(NSArray<NSDictionary *> *)extraItems
                                        round:(NSUInteger)round {
    NSError *configError = nil;
    id config = DFYAIConfigCurrent(&configError);
    if (!config) {
        DFYAICompleteOnMain(completion, nil, configError);
        return nil;
    }

    if (![text isKindOfClass:[NSString class]]) {
        DFYAICompleteOnMain(completion, nil, DFYAIError(DFYAIErrorInvalidConfig, @"输入文本类型错误"));
        return nil;
    }
    NSString *trimmed = DFYAITrim(text);
    if (trimmed.length == 0 || ((NSString *)text).length > kDFYAIMaxTextLength) {
        DFYAICompleteOnMain(completion, nil,
                            DFYAIError(DFYAIErrorInvalidConfig,
                                       [NSString stringWithFormat:@"输入必须是 1–%lu 字符", (unsigned long)kDFYAIMaxTextLength]));
        return nil;
    }

    NSError *requestError = nil;
    NSMutableURLRequest *request = (NSMutableURLRequest *)[self dfy_requestForConfig:config models:NO error:&requestError];
    if (!request) {
        DFYAICompleteOnMain(completion, nil, requestError);
        return nil;
    }

    // DPYEXT：协议选择。批次 2 起去掉 Ollama 接口（官方 choice 只留 OpenAI 兼容），
    // 误存的 provider==ollama 旧值按 OpenAI 兼容处理。
    NSString *protocol = self.protocolOverride ?: DFYAIProtocolPreference();
    BOOL responses = [protocol isEqualToString:@"responses"];

    if (responses) {
        request.URL = DFYAIResponsesURL(request.URL);
    }

    // ---- messages 组装（system + 最近 12 条历史 + 本条 user） ----
    NSMutableArray *messages = [NSMutableArray array];
    id promptValue = DFYAIGet(config, "prompt");
    NSString *prompt = [promptValue isKindOfClass:[NSString class]] ? promptValue : @"";
    if (!responses) {
        // Responses 的系统提示走顶层 instructions（见下方请求体），不进 input
        [messages addObject:DFYAIMessageObject(@"system", prompt, nil, NO)];
    }

    NSUInteger attachedImages = 0;
    // DPYEXT：记忆摘要前缀（窗口外旧对话的压缩要点），插在系统提示之后、历史窗口之前
    for (NSDictionary *mem in self.memoryPrefix) {
        if (![mem isKindOfClass:[NSDictionary class]]) continue;
        NSString *role = ((NSDictionary *)mem)[@"role"];
        NSString *body = DFYAITextFromContent(((NSDictionary *)mem)[@"content"]);
        if (![role isKindOfClass:[NSString class]] || !body.length || body.length > kDFYAIMaxTextLength) continue;
        [messages addObject:DFYAIMessageObject(role, body, nil, responses)];
    }
    if ([history isKindOfClass:[NSArray class]]) {
        NSArray *items = (NSArray *)history;
        NSUInteger cap = self.maxHistoryItems;   // DPYEXT：0 = 不截断（原版写死 12）
        NSUInteger start = (cap == 0 || items.count <= cap) ? 0 : items.count - cap;
        for (NSUInteger i = start; i < items.count; i++) {
            id item = items[i];
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            id role = ((NSDictionary *)item)[@"role"];
            id content = ((NSDictionary *)item)[@"content"];
            if (!DFYAIAllowedRole(role)) continue;

            NSString *body = DFYAITextFromContent(content);
            if (!body.length || body.length > kDFYAIMaxTextLength) continue;

            NSData *image = nil;
            if ([role isEqualToString:@"user"] && self.mediaSource &&
                (self.maxHistoryImages <= 0 || attachedImages < (NSUInteger)self.maxHistoryImages)) {
                image = [self.mediaSource dfyai_imageDataForUserText:body];
                if (image.length) attachedImages++;
            }
            [messages addObject:DFYAIMessageObject(role, body, image, responses)];
        }
    }

    // 当前回合：先问 mediaSource 取走待发图片（同时绑定到本条文本，供后续历史回填）。
    // DPYEXT：工具后续轮（round>0）里待发图已在 round 0 被取走——从绑定表回读，
    // 否则带图消息一触发 function_call，后续轮的 input 就把图丢了。
    NSData *currentImage = nil;
    if (self.mediaSource) {
        currentImage = [self.mediaSource dfyai_takePendingImageForUserText:trimmed];
        if (!currentImage.length && round > 0) {
            currentImage = [self.mediaSource dfyai_imageDataForUserText:trimmed];
        }
    }
    [messages addObject:DFYAIMessageObject(@"user", trimmed, currentImage, responses)];

    // DPYEXT：工具后续轮的补充条目（构造见 dfyai_toolFollowUpItems）
    for (NSDictionary *extra in extraItems) {
        if ([extra isKindOfClass:[NSDictionary class]]) [messages addObject:extra];
    }

    // ---- 请求体 ----
    NSString *model = DFYAIGet(config, "model");
    double temperature = DFYAIGetDouble(config, "temperature");
    NSInteger maxTokens = DFYAIMaxTokensPreference();

    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    body[@"model"] = model ?: @"";
    if (responses) {
        // DPYEXT：Codex 线格式——实机中转站原文「本站只支持流式请求，请开启 "stream": true」，
        // 且点名只收 Codex CLI / Codex Desktop 那一套。照 Codex 的发法：
        //   流式 + store:false；系统提示放顶层 instructions，input 里只留 user / assistant；
        //   不带 temperature（推理模型 400「Unsupported parameter」）；
        //   不带 max_output_tokens（推理 token 计入其中，420 会把正文挤没；长度由调用方按字符截判）。
        body[@"input"] = messages;
        if (prompt.length) body[@"instructions"] = prompt;
        body[@"stream"] = @YES;
        body[@"store"] = @NO;
    } else {
        body[@"stream"] = @NO;
        body[@"messages"] = messages;
        body[@"max_tokens"] = @(maxTokens);
        body[@"temperature"] = @(temperature);
    }
    // DPYEXT：思维链 / 推理强度（批次 2，语义对齐 PetDFY 原版逆向 PDAIHelpers.m 1032–1036/1084–1088）。
    // 默认 auto 什么都不发——openminds Codex 线对多余参数很挑剔（temperature 曾 400），
    // 用户显式选择才发。off = reasoning effort none（要求服务端别推理）。
    {
        NSString *thinking = DFYAICurrentThinking();
        NSString *effort = DFYAICurrentEffort();
        if (responses) {
            if ([thinking isEqualToString:@"off"]) body[@"reasoning"] = @{@"effort": @"none"};
            else if (![effort isEqualToString:@"auto"]) body[@"reasoning"] = @{@"effort": effort};
        } else {
            if ([thinking isEqualToString:@"off"]) body[@"reasoning_effort"] = @"none";
            else if (![effort isEqualToString:@"auto"]) body[@"reasoning_effort"] = effort;
        }
    }
    // DPYEXT：function calling——调用方给通用形状 {name,description,parameters}，
    // 这里按协议整形（responses 扁平 / chat 嵌套 function）；不带 tool_choice 默认即 auto。
    if (self.tools.count > 0) {
        NSMutableArray *tools = [NSMutableArray array];
        for (NSDictionary *tool in self.tools) {
            if (![tool isKindOfClass:[NSDictionary class]]) continue;
            NSString *name = tool[@"name"];
            if (![name isKindOfClass:[NSString class]] || ![(NSString *)name length]) continue;
            id desc = [tool[@"description"] isKindOfClass:[NSString class]] ? tool[@"description"] : @"";
            id params = [tool[@"parameters"] isKindOfClass:[NSDictionary class]]
                ? tool[@"parameters"] : @{@"type": @"object", @"properties": @{}};
            if (responses) {
                [tools addObject:@{@"type": @"function", @"name": name,
                                   @"description": desc, @"parameters": params}];
            } else {
                [tools addObject:@{@"type": @"function",
                                   @"function": @{@"name": name, @"description": desc,
                                                  @"parameters": params}}];
            }
        }
        if (tools.count) body[@"tools"] = tools;
    }
    if (responses) {
        [request setValue:@"text/event-stream" forHTTPHeaderField:@"Accept"];
    }

    NSError *serializeError = nil;
    NSData *payload = [NSJSONSerialization dataWithJSONObject:body options:0 error:&serializeError];
    if (!payload) {
        DFYAICompleteOnMain(completion, nil, serializeError);
        return nil;
    }
    // DPYEXT：多模态图片 base64 体积远大于纯文本，带图请求单独放宽上限。
    BOOL hasAnyImage = currentImage.length > 0 || attachedImages > 0;
    NSUInteger bodyLimit = hasAnyImage ? kDFYAIMaxBodyBytesMedia : kDFYAIMaxBodyBytes;
    if (payload.length > bodyLimit) {
        DFYAICompleteOnMain(completion, nil,
                            DFYAIError(DFYAIErrorInvalidConfig,
                                       [NSString stringWithFormat:@"请求体超过 %lu KiB 上限",
                                        (unsigned long)(bodyLimit / 1024)]));
        return nil;
    }

    request.HTTPMethod = @"POST";
    request.HTTPBody = payload;

    // ---- 发送 + 解析 ----
    NSString *identity = DFYAIGet(config, "identity");
    DFYAITransportCompat *transport = [[DFYAITransportCompat alloc] init];
    transport.streamExpected = responses;
    transport.protocolName = responses ? @"responses" : @"chat";
    self.activeTransport = transport; // 保活到 completion（session 结束后由 ARC 释放）

    NSURLSessionDataTask *task = [transport startRequest:request
                                                identity:identity ?: @""
                                                complete:^(id json, NSError *error) {
        NSError *outError = error;
        NSString *content = nil;

        if (!outError) {
            NSString *apiError = DFYAIAPIErrorText(json);
            if (apiError.length) {
                outError = DFYAIError(DFYAIErrorBadContent, apiError);
            }
        }

        // DPYEXT：工具调用。响应是 function_call 且还有轮次/执行器 → 后台执行工具，
        // 把 function_call + function_call_output 作为补充条目自动发后续轮；本轮不回调。
        // 每轮是独立请求：取消外层 task 不会中止后续轮（取消语义留给超时兜底）。
        if (!outError && self.tools.count > 0 && self.functionCallHandler && round < 2) {
            NSArray<NSDictionary *> *roundReasoning = [self dfyai_extractReasoningFromJSON:json responses:responses];
            NSDictionary *toolCall = [self dfyai_extractToolCallFromJSON:json responses:responses];
            if (toolCall) {
                NSString *toolName = toolCall[@"name"];
                NSString *toolArgs = toolCall[@"arguments"];
                // 先捕进局部量：共享实例的下一次请求可能改写属性，后台执行期间不能重读
                NSString *(^handler)(NSString *, NSString *) = self.functionCallHandler;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    NSString *toolOutput = @"";
                    @try {
                        toolOutput = handler(toolName, toolArgs) ?: @"";
                    } @catch (NSException *e) {
                        toolOutput = [NSString stringWithFormat:@"(工具执行异常: %@)", e];
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        NSArray *extra = [self dfyai_toolFollowUpItems:toolCall
                                                                 output:toolOutput
                                                        reasoningItems:roundReasoning
                                                              responses:responses];
                        [self dfyai_roundRequest:text history:history complete:completion
                                     extraItems:extra round:round + 1];
                    });
                });
                return;
            }
        }

        if (!outError) {
            content = [self dfyai_extractContentFromJSON:json responses:responses];
        }

        if (!outError) {
            NSString *clean = DFYAITrim(content);
            if (clean.length == 0 || clean.length > kDFYAIMaxTextLength) {
                outError = DFYAIError(DFYAIErrorBadContent,
                                      [NSString stringWithFormat:@"响应内容为空或超过 %lu 字符",
                                       (unsigned long)kDFYAIMaxTextLength]);
                clean = nil;
            }
            content = clean;
        }

        // DPYEXT：HTTP 失败、或流式请求没拿到正文时，把「方法 + URL + 脱敏请求体」挂到 userInfo，
        // 给排障日志用；流式再附事件数 / 首个事件 / 字节数，一眼看出卡在服务端哪一步
        BOOL httpFailure = outError && [outError.domain isEqualToString:kDFYAIErrorDomain] &&
                           outError.code >= 300 && outError.code < 1000;
        BOOL streamFailure = outError && transport.streaming &&
                             outError.code != DFYAIErrorIdentityChanged;
        if (httpFailure || streamFailure) {
            NSMutableDictionary *info = [outError.userInfo mutableCopy] ?: [NSMutableDictionary dictionary];
            NSString *requestInfo = DFYAIRequestInfo(request, body);
            if (transport.streaming) {
                NSString *firstEvent = transport.streamFirstEvent.length ? transport.streamFirstEvent : @"-";
                NSString *streamError = transport.streamError.length ? transport.streamError : @"-";
                requestInfo = [requestInfo stringByAppendingFormat:
                               @" || stream events=%lu first=%@ bytes=%llu text=%lu err=%@",
                               (unsigned long)transport.streamEvents, firstEvent,
                               transport.streamBytes, (unsigned long)transport.streamText.length, streamError];
            }
            info[DFYAIErrorRequestInfoKey] = requestInfo;
            outError = [NSError errorWithDomain:outError.domain code:outError.code userInfo:info];
        }

        if (completion) completion(content, outError);
    }];

    return task;
}

/// DPYEXT：从响应 JSON 里取 function_call（responses: output[] 的 function_call 项；
/// chat: choices[0].message.tool_calls[0]）。返回 {name, arguments, call_id}，没有则 nil。
- (NSDictionary *)dfyai_extractToolCallFromJSON:(id)json responses:(BOOL)responses {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    if (responses) {
        id output = ((NSDictionary *)json)[@"output"];
        if (![output isKindOfClass:[NSArray class]]) return nil;
        for (id item in (NSArray *)output) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            if (![((NSDictionary *)item)[@"type"] isEqual:@"function_call"]) continue;
            id name = ((NSDictionary *)item)[@"name"];
            if (![name isKindOfClass:[NSString class]] || ![(NSString *)name length]) continue;
            return @{@"name": name,
                     @"arguments": [((NSDictionary *)item)[@"arguments"] isKindOfClass:[NSString class]]
                         ? ((NSDictionary *)item)[@"arguments"] : @"{}",
                     @"call_id": [((NSDictionary *)item)[@"call_id"] isKindOfClass:[NSString class]]
                         ? ((NSDictionary *)item)[@"call_id"] : @"call_0"};
        }
        return nil;
    }
    id choices = ((NSDictionary *)json)[@"choices"];
    if (![choices isKindOfClass:[NSArray class]] || ![(NSArray *)choices count]) return nil;
    id first = ((NSArray *)choices)[0];
    id message = [first isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)first)[@"message"] : nil;
    id toolCalls = [message isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)message)[@"tool_calls"] : nil;
    if (![toolCalls isKindOfClass:[NSArray class]] || ![(NSArray *)toolCalls count]) return nil;
    for (id tc in (NSArray *)toolCalls) {
        if (![tc isKindOfClass:[NSDictionary class]]) continue;
        id fn = ((NSDictionary *)tc)[@"function"];
        if (![fn isKindOfClass:[NSDictionary class]]) continue;
        id name = ((NSDictionary *)fn)[@"name"];
        if (![name isKindOfClass:[NSString class]] || ![(NSString *)name length]) continue;
        // DPYEXT：把 reasoning_content 一并捕出——thinking 模型工具轮回传 assistant 条目时必带
        id reasoning = [message isKindOfClass:[NSDictionary class]]
            ? ((NSDictionary *)message)[@"reasoning_content"] : nil;
        return @{@"name": name,
                 @"arguments": [((NSDictionary *)fn)[@"arguments"] isKindOfClass:[NSString class]]
                     ? ((NSDictionary *)fn)[@"arguments"] : @"{}",
                 @"call_id": [((NSDictionary *)tc)[@"id"] isKindOfClass:[NSString class]]
                     ? ((NSDictionary *)tc)[@"id"] : @"call_0",
                 @"reasoning": [reasoning isKindOfClass:[NSString class]] ? reasoning : @""};
    }
    return nil;
}

/// DPYEXT：工具后续轮追加进 messages 的条目（responses 与 chat 各自的线格式）。
/// reasoningItems = 本轮响应里的 reasoning 输出项（原样），重放在 function_call 之前——
/// DeepSeek thinking 模型要求把上一轮 reasoning 传回（build.68 实机 400），一条都没有时按
/// 合成开关补一条占位（形状对齐 PetDFY 原版逆向：summary 空数组 + reasoning_text）。
/// 合成默认关：对不要求回传的服务商发假推理可能被拒，留给实机裁决。
- (NSArray<NSDictionary *> *)dfyai_toolFollowUpItems:(NSDictionary *)call
                                              output:(NSString *)output
                                     reasoningItems:(nullable NSArray<NSDictionary *> *)reasoningItems
                                           responses:(BOOL)responses {
    if (responses) {
        NSMutableArray *items = [NSMutableArray array];
        if (reasoningItems.count) {
            [items addObjectsFromArray:reasoningItems];
        } else if (kDFYAISyntheticReasoning && ![DFYAICurrentThinking() isEqualToString:@"off"]) {
            [items addObject:@{@"type": @"reasoning", @"summary": @[],
                               @"content": @[@{@"type": @"reasoning_text",
                                               @"text": kDFYAISyntheticReasoningText}]}];
        }
        [items addObject:@{@"type": @"function_call",
                            @"call_id": call[@"call_id"], @"name": call[@"name"],
                            @"arguments": call[@"arguments"] ?: @"{}"}];
        [items addObject:@{@"type": @"function_call_output",
                            @"call_id": call[@"call_id"], @"output": output ?: @""}];
        return items;
    }
    // chat：assistant 条目带 tool_calls；thinking 模型（DeepSeek reasoner 线）还必须原样回传
    // reasoning_content，否则服务端 400（build.48 实测），非 thinking 模型无该字段、行为不变
    NSString *reasoning = [call[@"reasoning"] isKindOfClass:[NSString class]] ? call[@"reasoning"] : nil;
    NSMutableDictionary *assistant = [NSMutableDictionary dictionaryWithDictionary:
        @{@"role": @"assistant", @"content": @"",
          @"tool_calls": @[@{@"id": call[@"call_id"], @"type": @"function",
                            @"function": @{@"name": call[@"name"],
                                          @"arguments": call[@"arguments"] ?: @"{}"}}]}];
    if (reasoning.length) assistant[@"reasoning_content"] = reasoning;
    return @[assistant,
             @{@"role": @"tool", @"tool_call_id": call[@"call_id"],
               @"content": output ?: @""}];
}

/// DPYEXT：从响应 JSON 里收 reasoning 输出项（responses: output[] 的 type=reasoning 项；
/// chat: message.reasoning_content 文本，包成同形状）。空数组 = 本轮没有可重放的推理。
- (nullable NSArray<NSDictionary *> *)dfyai_extractReasoningFromJSON:(id)json responses:(BOOL)responses {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    if (responses) {
        id output = ((NSDictionary *)json)[@"output"];
        if (![output isKindOfClass:[NSArray class]]) return nil;
        NSMutableArray *items = [NSMutableArray array];
        for (id item in (NSArray *)output) {
            if ([item isKindOfClass:[NSDictionary class]] &&
                [((NSDictionary *)item)[@"type"] isEqual:@"reasoning"]) {
                [items addObject:item];
            }
        }
        return items;
    }
    id choices = ((NSDictionary *)json)[@"choices"];
    if (![choices isKindOfClass:[NSArray class]] || ![(NSArray *)choices count]) return nil;
    id first = ((NSArray *)choices)[0];
    id message = [first isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)first)[@"message"] : nil;
    id reasoning = [message isKindOfClass:[NSDictionary class]]
        ? ((NSDictionary *)message)[@"reasoning_content"] : nil;
    if (![reasoning isKindOfClass:[NSString class]] || ![(NSString *)reasoning length]) return nil;
    return @[ @{ @"type": @"reasoning", @"summary": @[],
                 @"content": @[ @{ @"type": @"reasoning_text", @"text": reasoning } ] } ];
}

/// 对应 FUN_00004f04 @0x4f04；responses 分支为 DPYEXT。
- (NSString *)dfyai_extractContentFromJSON:(id)json responses:(BOOL)responses {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;

    id value = nil;
    if (responses) {
        id output = ((NSDictionary *)json)[@"output"];
        if ([output isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)output) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                if (![item[@"type"] isEqual:@"message"]) continue;
                id parts = item[@"content"];
                if (![parts isKindOfClass:[NSArray class]]) continue;
                for (id part in (NSArray *)parts) {
                    if (![part isKindOfClass:[NSDictionary class]]) continue;
                    if ([part[@"type"] isEqual:@"output_text"]) {
                        value = part[@"text"];
                        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) break;
                        value = nil;
                    }
                }
                if (value) break;
            }
        }
    } else {
        id choices = ((NSDictionary *)json)[@"choices"];
        if ([choices isKindOfClass:[NSArray class]] && [(NSArray *)choices count]) {
            id first = ((NSArray *)choices)[0];
            if ([first isKindOfClass:[NSDictionary class]]) {
                id message = first[@"message"];
                if ([message isKindOfClass:[NSDictionary class]]) {
                    value = message[@"content"];
                }
            }
        }
    }

    return [value isKindOfClass:[NSString class]] ? value : nil;
}

- (void)ask:(id)text history:(id)history complete:(DFYAICompletion)completion {
    [self request:text history:history complete:completion];
}

#pragma mark 模型列表（原版 fetchModelsWithCompletion: @0x513c）

- (DFYAIModelTaskCompat *)fetchModelsWithCompletion:(void (^)(NSArray<NSString *> * _Nullable, NSError * _Nullable))completion {
    NSError *configError = nil;
    id config = DFYAIConfigCurrent(&configError);
    if (!config) {
        if (completion) {
            NSError *error = configError;
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
        }
        return nil;
    }

    NSError *requestError = nil;
    NSMutableURLRequest *request = (NSMutableURLRequest *)[self dfy_requestForConfig:config models:YES error:&requestError];
    if (!request) {
        if (completion) {
            NSError *error = requestError;
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
        }
        return nil;
    }
    request.HTTPMethod = @"GET";

    NSString *identity = DFYAIGet(config, "identity");

    DFYAIModelTaskCompat *modelTask = [[DFYAIModelTaskCompat alloc] init];
    DFYAITransportCompat *transport = [[DFYAITransportCompat alloc] init];

    modelTask.child = [transport startRequest:request
                                     identity:identity ?: @""
                                     complete:^(id json, NSError *error) {
        if (error) {
            if (completion) completion(nil, error);
            return;
        }
        if (modelTask.cancelled) return;

        NSArray *models = [self dfyai_modelsFromJSON:json];
        NSError *outError = nil;
        if (!models.count) {
            outError = DFYAIError(DFYAIErrorBadContent, @"未能从响应中解析出模型列表");
            models = nil;
        }
        if (completion) completion(models, outError);
    }];

    return modelTask;
}

- (NSArray<NSString *> *)dfyai_modelsFromJSON:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    id list = ((NSDictionary *)json)[@"data"];
    if (![list isKindOfClass:[NSArray class]]) return nil;

    NSMutableSet<NSString *> *set = [NSMutableSet set];
    for (id item in (NSArray *)list) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        id name = item[@"id"];
        if (DFYAIValidModel(name)) [set addObject:name];
        if (set.count >= 200) break;
    }
    if (!set.count) return nil;
    return [set.allObjects sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}

#pragma mark 探活 / 会话（原版同名方法）

- (void)probeWithCompletion:(void (^)(NSString *summary))completion {
    [self fetchModelsWithCompletion:^(NSArray<NSString *> *models, NSError *error) {
        NSString *text;
        if (error) {
            text = error.localizedDescription ?: @"连接失败";
        } else {
            text = [NSString stringWithFormat:@"连接正常，可用模型 %lu 个", (unsigned long)models.count];
        }
        if (completion) completion(text);
    }];
}

- (void)resetConversation {
    [self.messages removeAllObjects];
    self.identity = nil;
}

- (void)chat:(id)text complete:(DFYAICompletion)completion {
    NSString *identity = self.providerIdentity;
    if (![self.identity isEqual:identity]) {
        [self.messages removeAllObjects];
        self.identity = identity;
    }

    NSArray *historyCopy = [self.messages copy];
    __weak typeof(self) weakSelf = self;
    [self ask:text history:historyCopy complete:^(id content, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;

        if (![identity isEqual:self.providerIdentity]) {
            if (completion) completion(nil, DFYAIError(DFYAIErrorIdentityChanged, @"AI 配置已变更，本次响应已丢弃"));
            return;
        }

        if ([content isKindOfClass:[NSString class]] && [(NSString *)content length]) {
            NSString *userText = [text isKindOfClass:[NSString class]] ? text : @"";
            [self.messages addObject:@{@"role": @"user", @"content": userText}];
            [self.messages addObject:@{@"role": @"assistant", @"content": content}];
            while (self.messages.count > kDFYAIMaxHistoryItems) {
                [self.messages removeObjectsInRange:NSMakeRange(0, 2)];
            }
        }
        if (completion) completion(content, error);
    }];
}

@end

// NS_ASSUME_NONNULL 已在文件头关闭（见上）。

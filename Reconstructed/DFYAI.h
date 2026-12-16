//
//  DFYAI.h — com.minis.dafeiyupet 1.7.2 `DFYAI`（AI 请求/响应/历史层）复原
//
//  复原依据：analysis/minis-dafeiyupet-172/work/decompiled.c（arm64 / Ghidra 12.1.4）
//    -[DFYAI shared]                          @0x407c
//    -[DFYAI init]                            @0x4124
//    -[DFYAI apiKey]                          @0x4184
//    -[DFYAI baseURL]                         @0x4210
//    -[DFYAI model]                           @0x4268
//    -[DFYAI endpoint]                        @0x42b4
//    -[DFYAI systemPrompt]                    @0x431c
//    -[DFYAI isConfigured]                    @0x4368
//    -[DFYAI providerIdentity]                @0x445c
//    -[DFYAI dfy_requestForConfig:models:error:] @0x44c8
//    -[DFYAI ask:history:complete:]           @0x4748
//    -[DFYAI request:history:complete:]       @0x4764
//    -[DFYAI fetchModelsWithCompletion:]      @0x513c
//    -[DFYAI probeWithCompletion:]            @0x59a4
//    -[DFYAI resetConversation]               @0x5ad8
//    -[DFYAI chat:complete:]                  @0x5b04
//  辅助函数：_DFYAIError @0x5eac / _DFYAITrim @0x5f7c / _DFYAIValidModel @0x5fe4
//  响应解析：FUN_00004f04 @0x4f04（ollama → message.content；openai → choices[0].message.content）
//  传输层：DFYAITransport dfy_start:identity:complete: @0x9ec0（ephemeral / 主队列 / 禁重定向 / 64 KiB）
//
//  ⚠ 运行时类名改为 DFYAICompat：主包 DafeiyuPet.dylib 也定义了 DFYAI，
//     同名类在同一进程双注册会被 objc runtime 随机压制（可能压掉主包原类，整包失灵）。
//     选择器与行为保持与原类一一对应，便于逐方法对照。
//
//  扩展（非原版，全部标注 DPYEXT）：protocol=responses、多模态图片、历史图片回填、
//  图片/上下文由 DFYAIMediaSource 提供。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 与原版 completion 块一致的签名：void (^)(id content, NSError *error)，主线程回调。
typedef void (^DFYAICompletion)(id _Nullable content, NSError * _Nullable error);

/// 与原版 `-[DFYAIModelTask cancel]` 对位的可取消句柄（fetchModels 用）。
@interface DFYAIModelTaskCompat : NSObject
@property (nonatomic, strong, nullable) NSURLSessionDataTask *child;
@property (nonatomic, assign) BOOL cancelled;
- (void)cancel;
@end

/// DPYEXT：为引擎提供图片（原版没有图片能力）。
/// 两个方法都由引擎在主线程调用。
@protocol DFYAIMediaSource <NSObject>
/// 历史回合：返回该条用户文本当时附带的图片（无则 nil）。
- (nullable NSData *)dfyai_imageDataForUserText:(NSString *)text;
/// 当前回合：取走待发图片并把它与该条用户文本绑定（用于后续历史回填）。
- (nullable NSData *)dfyai_takePendingImageForUserText:(NSString *)text;
@end

/// DPYEXT：HTTP 失败时挂在 error.userInfo 上的诊断串（方法 + URL + 脱敏请求体摘要：
/// 图片 data URI 换占位、长文本截短，不含 API Key）。只给排障日志用，不是稳定接口。
FOUNDATION_EXPORT NSString * const DFYAIErrorRequestInfoKey;

@interface DFYAICompat : NSObject

/// 对应原 ivar：_messages（NSMutableArray）/ _identity（NSString）。
@property (nonatomic, strong, readonly) NSMutableArray<NSDictionary *> *messages;
@property (nonatomic, copy, nullable) NSString *identity;

/// DPYEXT：nil = 读本增强包偏好域（protocol: chat/responses）；设置后优先。
@property (nonatomic, copy, nullable) NSString *protocolOverride;
/// DPYEXT：历史图片源（弱引用，由伴随 dylib 提供）。
@property (nonatomic, weak, nullable) id<DFYAIMediaSource> mediaSource;
/// DPYEXT：单次请求最多回填几张历史图片（默认 2，控制 token / 体积）。
@property (nonatomic, assign) NSInteger maxHistoryImages;
/// DPYEXT：单次请求携带的历史条数上限（0 = 不限制）。默认 12，对齐原版行为
/// （原版在 request:history:complete: 内写死保留末 12 条 = 6 轮）。
@property (nonatomic, assign) NSUInteger maxHistoryItems;
/// DPYEXT：早期对话的记忆摘要（{role, content} 字典数组），插在系统提示之后、
/// 历史窗口之前，让窗口外的旧对话以要点形式继续生效。
@property (nonatomic, copy, nullable) NSArray<NSDictionary *> *memoryPrefix;
/// DPYEXT：function calling 工具表，通用形状 {name, description, parameters}（字典数组）。
/// 非空时引擎按协议整形进请求体（responses 扁平 / chat 嵌套 function；ollama 不带）。
/// 响应若带 function_call，经 functionCallHandler 执行后自动发后续轮（工具最多 2 轮）。
@property (nonatomic, copy, nullable) NSArray<NSDictionary *> *tools;
/// DPYEXT：工具执行器，引擎在后台队列调用（可同步做网络请求，勿碰 UIKit）；
/// 返回值作为 function_call_output 回传模型，最终轮正文才走原 completion。
@property (nonatomic, copy, nullable) NSString * _Nullable (^functionCallHandler)(NSString *name, NSString *arguments);

+ (instancetype)shared;

// ===== 与原类一一对应 =====
- (nullable NSString *)apiKey;
- (nullable NSString *)baseURL;
- (nullable NSString *)model;
- (nullable NSString *)endpoint;
- (nullable NSString *)systemPrompt;
- (BOOL)isConfigured;
- (NSString *)providerIdentity;
- (nullable NSURLRequest *)dfy_requestForConfig:(id)config
                                         models:(BOOL)models
                                          error:(NSError * _Nullable * _Nullable)error;
- (void)ask:(id)text history:(id _Nullable)history complete:(nullable DFYAICompletion)completion;
/// 返回底层 NSURLSessionDataTask（可 cancel），与原版返回 transport dataTask 对位。
- (nullable NSURLSessionDataTask *)request:(id)text
                                   history:(id _Nullable)history
                                  complete:(nullable DFYAICompletion)completion;
- (nullable DFYAIModelTaskCompat *)fetchModelsWithCompletion:(void (^)(NSArray<NSString *> * _Nullable models,
                                                                     NSError * _Nullable error))completion;
- (void)probeWithCompletion:(void (^)(NSString *summary))completion;
- (void)resetConversation;
- (void)chat:(id)text complete:(nullable DFYAICompletion)completion;

@end

NS_ASSUME_NONNULL_END

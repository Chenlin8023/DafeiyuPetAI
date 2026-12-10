//
//  DPYOptionBubbleView.h — 气泡多选项按钮（本增强包新增，非原版类）
//
//  视觉直接复用复原出来的 DFYBubbleViewCompat（圆角 12 / 白底 0.94 / 阴影 / 尾巴），
//  在气泡里放一列胶囊按钮；点击回传 value，由调用方转给 -[DFYChatPanel sendMessage:]。
//

#import "DFYBubbleView.h"

NS_ASSUME_NONNULL_BEGIN

@interface DPYOptionBubbleView : DFYBubbleViewCompat

/// 点击某项后回调 label（用户可见中文原文；不是机器 value）。
/// 调用方负责把气泡移除（或由本类先移除自己）。
@property (nonatomic, copy, nullable) void (^onSelect)(NSString *label);

/// options 支持：@{@"label":..., @"value":...} 或纯字符串（两者都当 label==value）。
/// 最多渲染 6 项（多余忽略，避免气泡超高）。
- (instancetype)initWithOptions:(NSArray *)options;

/// 与 initWithOptions: 完全一致的尺寸计算（供定位时预算高度）。
+ (CGSize)sizeForOptions:(NSArray *)options;

@end

NS_ASSUME_NONNULL_END

//
//  DFYBubbleView.h — com.minis.dafeiyupet 1.7.2 `DFYBubbleView`（桌宠回语气泡）复原
//
//  复原依据：analysis/minis-dafeiyupet-172/work/decompiled.c
//    -[DFYBubbleView initWithText:]   @0x493d8（反编译切片内 0x45668）
//    -[DFYBubbleView setTailOnTop:]   @0x49734
//    -[DFYBubbleView setTailX:]       @0x4977c
//    -[DFYBubbleView layoutSubviews]  @0x49790
//    -[DFYBubbleView drawRect:]       @0x49854
//    -[DFYBubbleView tailOnTop]       @0x499fc
//    -[DFYBubbleView tailX]           @0x49a10
//    -[DFYBubbleView dfyLabel]        @0x49a24
//    -[DFYBubbleView setDfyLabel:]    @0x49a38
//    -[DFYBubbleView .cxx_destruct]   @0x49a80
//
//  原版几何（全部来自反编译常量）：
//    · 圆角 12；白底 alpha≈0.94；阴影 black 0.12 / radius 10 / offset (0,4)
//    · 标签 14pt 黑色、居中、多行；左右内边距 12
//    · 宽度 = max(文本宽 + 24, 64)，文本最大行宽 = min(216, 屏宽 - 48)
//    · 高度 = 文本高 + 23（尾部另占 8）
//    · tailOnTop: 单词气泡尾巴朝上（标签 y=15），否则朝下（标签 y=8）
//    · 尾巴三角形：顶点在 tailX（限制在 [20, w-20]），底边 12、高 7
//
//  ⚠ 运行时类名改为 DFYBubbleViewCompat，理由同 DFYAICompat（避免与主包同名类双注册）。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface DFYBubbleViewCompat : UIView

/// 对应原 ivar _dfyLabel。
@property (nonatomic, strong) UILabel *dfyLabel;
/// 对应原 ivar _tailOnTop / setTailOnTop:。
@property (nonatomic, assign) BOOL tailOnTop;
/// 对应原 ivar _tailX / setTailX:。
@property (nonatomic, assign) double tailX;

- (instancetype)initWithText:(nullable NSString *)text;

@end

NS_ASSUME_NONNULL_END

//
//  DFYBubbleView.m — `DFYBubbleView` 复原实现（运行时类名 DFYBubbleViewCompat）
//
//  说明：原类 ivar 顺序为 _dfyLabel / _tailOnTop / _tailX（从 .cxx_destruct 与
//  偏移访问可证），这里用同名属性表达，语义一一对应。
//  绘制细节遵循反编译常量，不做“美化”。
//

#import "DFYBubbleView.h"

@implementation DFYBubbleViewCompat

- (instancetype)initWithText:(NSString *)text {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    // 原版：透明背景 + 非不透明 + 默认不接收触摸（纯展示）。
    self.backgroundColor = [UIColor clearColor];
    self.opaque = NO;
    self.userInteractionEnabled = NO;

    self.layer.shadowColor = [UIColor blackColor].CGColor;
    self.layer.shadowOpacity = 0.12f;
    self.layer.shadowRadius = 10.0;
    self.layer.shadowOffset = CGSizeMake(0.0, 4.0);

    // 原版：[[UILabel alloc] init] + systemFontOfSize:14
    _dfyLabel = [[UILabel alloc] init];
    _dfyLabel.font = [UIFont systemFontOfSize:14.0];
    _dfyLabel.textColor = [UIColor blackColor];
    _dfyLabel.text = text;
    _dfyLabel.numberOfLines = 0;
    _dfyLabel.textAlignment = NSTextAlignmentCenter;

    // 尺寸：文本最大行宽 = min(216, 屏宽 - 48)；宽 = max(文本宽+24, 64)；高 = 文本高+23。
    CGFloat screenWidth = CGRectGetWidth([UIScreen mainScreen].bounds);
    CGFloat maxTextWidth = screenWidth - 48.0;
    if (maxTextWidth > 216.0) maxTextWidth = 216.0;
    if (maxTextWidth < 1.0) maxTextWidth = 1.0;

    CGSize textSize = CGSizeZero;
    if (text.length) {
        textSize = [text boundingRectWithSize:CGSizeMake(maxTextWidth, 320.0)
                                     options:(NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading)
                                  attributes:@{NSFontAttributeName: _dfyLabel.font}
                                     context:nil].size;
    }

    CGFloat width = trunc(textSize.width) + 24.0;
    if (width < 64.0) width = 64.0;
    CGFloat height = trunc(textSize.height) + 23.0;
    if (height < 23.0) height = 23.0;

    self.bounds = CGRectMake(0.0, 0.0, width, height);
    _tailX = width * 0.5;

    [self addSubview:_dfyLabel];
    return self;
}

- (void)setTailOnTop:(BOOL)tailOnTop {
    _tailOnTop = tailOnTop;
    [self setNeedsLayout];
    [self setNeedsDisplay];
}

- (void)setTailX:(double)tailX {
    _tailX = tailX;
    [self setNeedsDisplay];
}

- (void)layoutSubviews {
    [super layoutSubviews];

    // 原版：tailOnTop ? 15 : 8；标签 frame = (12, y, w-24, h-23)。
    CGFloat y = self.tailOnTop ? 15.0 : 8.0;
    CGRect bounds = self.bounds;
    CGFloat width = bounds.size.width - 24.0;
    if (width < 0.0) width = 0.0;
    self.dfyLabel.frame = CGRectMake(12.0, y, width, bounds.size.height - 23.0);
}

- (void)drawRect:(CGRect)rect {
    CGRect bounds = self.bounds;

    // 气泡主体：x=0.5、y=(tailOnTop ? 7.5 : 0.5)、w-1、h-8，圆角 12。
    CGFloat bodyY = self.tailOnTop ? 7.5 : 0.5;
    CGFloat bodyWidth = bounds.size.width - 1.0;
    CGFloat bodyHeight = bounds.size.height - 8.0;
    if (bodyWidth < 0.0) bodyWidth = 0.0;
    if (bodyHeight < 0.0) bodyHeight = 0.0;
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0.5, bodyY, bodyWidth, bodyHeight)
                                                   cornerRadius:12.0];

    // 尾巴：顶点 tailX（限制 20…w-20），底边宽 12、高 7。
    CGFloat tailX = self.tailX;
    if (tailX < 20.0) tailX = 20.0;
    if (tailX > bounds.size.width - 20.0) tailX = bounds.size.width - 20.0;
    CGFloat baseY = self.tailOnTop ? 7.0 : bounds.size.height - 7.0;
    CGFloat tipY = self.tailOnTop ? 0.0 : bounds.size.height;
    [path moveToPoint:CGPointMake(tailX - 6.0, baseY)];
    [path addLineToPoint:CGPointMake(tailX, tipY)];
    [path addLineToPoint:CGPointMake(tailX + 6.0, baseY)];
    [path closePath];

    [[UIColor colorWithWhite:1.0 alpha:0.94] setFill];
    [path fill];

    // 原版把合并后的路径交给阴影，避免阴影按 label 走样。
    self.layer.shadowPath = path.CGPath;
}

@end

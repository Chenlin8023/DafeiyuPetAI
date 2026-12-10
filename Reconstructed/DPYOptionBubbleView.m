//
//  DPYOptionBubbleView.m — 气泡多选项按钮实现
//

#import "DPYOptionBubbleView.h"

static const NSUInteger kDPYOptionMaxItems = 6;
static const CGFloat kDPYOptionRowHeight = 32.0;
static const CGFloat kDPYOptionRowGap = 6.0;
static const CGFloat kDPYOptionContentTop = 10.0;
static const CGFloat kDPYOptionTailSpace = 8.0;
static const CGFloat kDPYOptionMaxWidth = 240.0;
static const CGFloat kDPYOptionMinWidth = 150.0;

@implementation DPYOptionBubbleView {
    UIStackView *_stack;
    NSArray<NSString *> *_values;
    CGFloat _contentHeight;
}

+ (NSArray<NSDictionary *> *)dpy_normalize:(NSArray *)options {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (id option in options) {
        if (items.count >= kDPYOptionMaxItems) break;
        NSString *label = nil;
        NSString *value = nil;
        if ([option isKindOfClass:[NSDictionary class]]) {
            id l = ((NSDictionary *)option)[@"label"];
            id v = ((NSDictionary *)option)[@"value"];
            label = [l isKindOfClass:[NSString class]] ? l : nil;
            value = [v isKindOfClass:[NSString class]] ? v : nil;
            if (!label.length) label = value;
            if (!value.length) value = label;
        } else if ([option isKindOfClass:[NSString class]]) {
            label = value = option;
        }
        if (!label.length || !value.length) continue;
        [items addObject:@{@"label": label, @"value": value}];
    }
    return items;
}

+ (CGSize)sizeForOptions:(NSArray *)options {
    NSArray<NSDictionary *> *items = [self dpy_normalize:options];
    UIFont *font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    CGFloat maxTitleWidth = 0.0;
    for (NSDictionary *item in items) {
        CGSize size = [item[@"label"] boundingRectWithSize:CGSizeMake(200.0, kDPYOptionRowHeight)
                                                   options:NSStringDrawingUsesLineFragmentOrigin
                                                attributes:@{NSFontAttributeName: font}
                                                   context:nil].size;
        if (size.width > maxTitleWidth) maxTitleWidth = size.width;
    }
    CGFloat width = maxTitleWidth + 20.0 /* 按钮左右内边距 */ + 24.0 /* 气泡左右边距 */;
    if (width < kDPYOptionMinWidth) width = kDPYOptionMinWidth;
    if (width > kDPYOptionMaxWidth) width = kDPYOptionMaxWidth;

    NSUInteger rows = items.count;
    CGFloat contentHeight = rows > 0 ? rows * kDPYOptionRowHeight + (rows - 1) * kDPYOptionRowGap : 0.0;
    CGFloat height = contentHeight + kDPYOptionContentTop * 2.0 + kDPYOptionTailSpace;
    return CGSizeMake(ceil(width), ceil(height));
}

- (instancetype)initWithOptions:(NSArray *)options {
    self = [super initWithText:@""];
    if (!self) return nil;

    // 复原类默认关闭交互（原版是纯展示气泡），选项气泡需要开。
    self.userInteractionEnabled = YES;
    self.dfyLabel.hidden = YES;

    NSArray<NSDictionary *> *items = [[self class] dpy_normalize:options];
    NSMutableArray<NSString *> *values = [NSMutableArray array];
    // 点击回传 label（用户可见中文原文），不是机器 value——用户拍板：选项输入保持原文
    for (NSDictionary *item in items) [values addObject:item[@"label"]];
    _values = values;

    CGSize size = [[self class] sizeForOptions:options];
    self.bounds = CGRectMake(0.0, 0.0, size.width, size.height);
    self.tailX = size.width * 0.5;

    NSUInteger rows = items.count;
    _contentHeight = rows > 0 ? rows * kDPYOptionRowHeight + (rows - 1) * kDPYOptionRowGap : 0.0;

    _stack = [[UIStackView alloc] init];
    _stack.axis = UILayoutConstraintAxisVertical;
    _stack.spacing = kDPYOptionRowGap;
    _stack.distribution = UIStackViewDistributionFillEqually;
    _stack.alignment = UIStackViewAlignmentFill;

    UIFont *font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    for (NSUInteger i = 0; i < items.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:items[i][@"label"] forState:UIControlStateNormal];
        button.titleLabel.font = font;
        button.titleLabel.adjustsFontSizeToFitWidth = YES;
        button.titleLabel.minimumScaleFactor = 0.8;
        button.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [button setTitleColor:[UIColor colorWithRed:0.20 green:0.40 blue:0.66 alpha:1.0]
                     forState:UIControlStateNormal];
        button.backgroundColor = [UIColor colorWithWhite:0.93 alpha:1.0];
        button.layer.cornerRadius = 8.0;
        button.tag = (NSInteger)i;
        [button addTarget:self action:@selector(dpy_optionTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_stack addArrangedSubview:button];
    }
    [self addSubview:_stack];

    [self setNeedsLayout];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    CGFloat width = bounds.size.width - 24.0;
    if (width < 0.0) width = 0.0;
    _stack.frame = CGRectMake(12.0, kDPYOptionContentTop, width, _contentHeight);
}

- (void)dpy_optionTapped:(UIButton *)sender {
    NSInteger index = sender.tag;
    if (index < 0 || (NSUInteger)index >= _values.count) return;
    NSString *label = _values[(NSUInteger)index];   // 发送/显示都用 label 原文
    void (^handler)(NSString *) = self.onSelect;
    if (handler) handler(label);
}

@end

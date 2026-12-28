// UnsentLoggerUI — inline recovered-message viewer for unsent iMessages.
// Runs inside MobileSMS (com.apple.MobileSMS). Companion to UnsentLogger (imagent).
//
// Tapping an "unsent a message" stamp in a conversation expands an inline card with the
// original text and images directly UNDER that line in the transcript (following messages
// are pushed down). Tapping the same stamp again collapses it.
//
// It does NOT touch Notification Center / SpringBoard / APNs.

#import <UIKit/UIKit.h>
#import <QuickLook/QuickLook.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

static NSString * const ULBaseDir = @"/var/mobile/Library/SMS/UnsentLogger";
static char ULImagePathKey;

#pragma mark - Runtime helpers

static id ULGet(id obj, const char *name) {
    if (!obj) return nil;
    SEL sel = sel_registerName(name);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL ULBoolMsg(id obj, const char *name) {
    if (!obj) return NO;
    SEL sel = sel_registerName(name);
    if (![obj respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

static long long ULLongMsg(id obj, const char *name) {
    if (!obj) return 0;
    SEL sel = sel_registerName(name);
    if (![obj respondsToSelector:sel]) return 0;
    return ((long long (*)(id, SEL))objc_msgSend)(obj, sel);
}

static NSArray *ULChatItems(id vc) {
    id a = ULGet(vc, "chatItems");
    return [a isKindOfClass:[NSArray class]] ? (NSArray *)a : @[];
}

static UICollectionView *ULCollectionView(id vc) {
    id cv = ULGet(vc, "collectionView");
    return [cv isKindOfClass:[UICollectionView class]] ? (UICollectionView *)cv : nil;
}

static id ULRetractionIMItem(id item) {
    id im = ULGet(item, "IMChatItem");
    if (!im) im = ULGet(item, "imMessageRetractionChatItem");
    return im;
}

#pragma mark - Reading imagent's log

static NSDictionary *ULLoadUnsentEvent(NSString *guid, long long partIndex) {
    if (![guid isKindOfClass:[NSString class]] || !guid.length) return nil;
    NSString *path = [ULBaseDir stringByAppendingPathComponent:@"unsent.jsonl"];
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:NULL];
    if (!data.length) return nil;
    NSString *all = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!all.length) return nil;
    NSDictionary *exact = nil;
    NSDictionary *latest = nil;
    for (NSString *line in [all componentsSeparatedByString:@"\n"]) {
        if (line.length < 2) continue;
        NSData *ld = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (!ld.length) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:ld options:0 error:NULL];
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *ev = (NSDictionary *)obj;
        NSString *g = ev[@"guid"];
        if (![g isKindOfClass:[NSString class]] || ![g isEqualToString:guid]) continue;
        latest = ev;
        long long p = [ev[@"partIndex"] longLongValue];
        if (p == partIndex || p < 0) exact = ev;
    }
    return exact ?: latest;
}

static NSString *ULUnsentDateText(NSDictionary *event) {
    double ms = [event[@"loggedAtMs"] doubleValue];
    if (ms <= 0) return nil;
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateStyle = NSDateFormatterMediumStyle;
        fmt.timeStyle = NSDateFormatterShortStyle;
    });
    return [fmt stringFromDate:[NSDate dateWithTimeIntervalSince1970:ms / 1000.0]];
}

static BOOL ULIsImageAttachment(NSDictionary *att) {
    NSString *type = [att[@"type"] isKindOfClass:[NSString class]] ? att[@"type"] : @"";
    if ([type.lowercaseString hasPrefix:@"image/"]) return YES;
    NSString *name = [att[@"filename"] isKindOfClass:[NSString class]] ? att[@"filename"] : @"";
    static NSSet *exts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = [NSSet setWithObjects:@"jpg", @"jpeg", @"png", @"gif", @"heic", @"heif",
                @"webp", @"bmp", @"tif", @"tiff", nil];
    });
    return [exts containsObject:name.pathExtension.lowercaseString];
}

#pragma mark - Native Quick Look image viewer

static id ULActiveQuickLookSource = nil;

@interface ULQuickLookSource : NSObject <QLPreviewControllerDataSource, QLPreviewControllerDelegate>
@property (nonatomic, strong) NSURL *url;
@end

@implementation ULQuickLookSource
- (NSInteger)numberOfPreviewItemsInPreviewController:(QLPreviewController *)controller {
    return self.url ? 1 : 0;
}
- (id<QLPreviewItem>)previewController:(QLPreviewController *)controller previewItemAtIndex:(NSInteger)index {
    return self.url;
}
- (void)previewControllerDidDismiss:(QLPreviewController *)controller {
    ULActiveQuickLookSource = nil;
}
@end

#pragma mark - Full-screen image viewer

@interface ULImageViewerController : UIViewController <UIScrollViewDelegate>
@property (nonatomic, strong) UIImage *image;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UIButton *closeButton;
- (instancetype)initWithImage:(UIImage *)image;
@end

@implementation ULImageViewerController

- (instancetype)initWithImage:(UIImage *)image {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _image = image;
        self.modalPresentationStyle = UIModalPresentationFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    }
    return self;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIStatusBarAnimation)preferredStatusBarUpdateAnimation { return UIStatusBarAnimationFade; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sv.backgroundColor = [UIColor blackColor];
    sv.delegate = self;
    sv.minimumZoomScale = 1.0;
    sv.maximumZoomScale = 5.0;
    sv.bouncesZoom = YES;
    sv.showsVerticalScrollIndicator = NO;
    sv.showsHorizontalScrollIndicator = NO;
    if (@available(iOS 11.0, *)) {
        sv.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    }
    [self.view addSubview:sv];
    self.scrollView = sv;

    UIImageView *iv = [[UIImageView alloc] initWithImage:self.image];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.userInteractionEnabled = YES;
    iv.frame = sv.bounds;
    [sv addSubview:iv];
    self.imageView = iv;

    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(ulDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    [sv addGestureRecognizer:doubleTap];

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold];
        [btn setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:cfg] forState:UIControlStateNormal];
    } else {
        [btn setTitle:@"Done" forState:UIControlStateNormal];
    }
    btn.tintColor = [UIColor whiteColor];
    btn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.5];
    btn.layer.cornerRadius = 18.0;
    btn.accessibilityLabel = @"Close";
    [btn addTarget:self action:@selector(ulClose) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:btn];
    self.closeButton = btn;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.scrollView.frame = self.view.bounds;
    if (self.scrollView.zoomScale <= 1.0001) {
        self.imageView.frame = self.scrollView.bounds;
        self.scrollView.contentSize = self.scrollView.bounds.size;
    }
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat size = 36.0;
    self.closeButton.frame = CGRectMake(self.view.bounds.size.width - safe.right - size - 14.0,
                                        safe.top + 10.0, size, size);
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return self.imageView;
}

- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    CGSize boundsSize = scrollView.bounds.size;
    CGRect frame = self.imageView.frame;
    if (frame.size.width < boundsSize.width) {
        frame.origin.x = (boundsSize.width - frame.size.width) / 2.0;
    } else {
        frame.origin.x = 0.0;
    }
    if (frame.size.height < boundsSize.height) {
        frame.origin.y = (boundsSize.height - frame.size.height) / 2.0;
    } else {
        frame.origin.y = 0.0;
    }
    self.imageView.frame = frame;
}

- (void)ulDoubleTap:(UITapGestureRecognizer *)gr {
    UIScrollView *sv = self.scrollView;
    if (sv.zoomScale > 1.0001) {
        [sv setZoomScale:1.0 animated:YES];
        return;
    }
    CGPoint p = [gr locationInView:self.imageView];
    CGFloat z = 2.5;
    CGFloat w = sv.bounds.size.width / z;
    CGFloat h = sv.bounds.size.height / z;
    CGRect rect = CGRectMake(p.x - w / 2.0, p.y - h / 2.0, w, h);
    [sv zoomToRect:rect animated:YES];
}

- (void)ulClose {
    [self.presentingViewController dismissViewControllerAnimated:YES completion:nil];
}

@end

#pragma mark - Recovered-message bubble

@interface ULUnsentPanelView : UIView
@property (nonatomic, copy) NSString *messageKey;
@property (nonatomic, assign) BOOL outgoing;
@property (nonatomic, assign) CGFloat panelHeight;
@property (nonatomic, assign) CGFloat panelWidth;
+ (instancetype)bubbleWithEvent:(NSDictionary *)event
                        baseDir:(NSString *)baseDir
                       maxWidth:(CGFloat)maxWidth
                       outgoing:(BOOL)outgoing
                     messageKey:(NSString *)key;
@end

@implementation ULUnsentPanelView

static UIColor *ULBubbleColor(BOOL outgoing) {
    if (outgoing) return [UIColor systemBlueColor];
    return [UIColor colorWithDynamicProvider:^UIColor *(__unused UITraitCollection *tc) {
        if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor colorWithRed:0.169 green:0.169 blue:0.180 alpha:1.0]; // #2B2B2E
        }
        return [UIColor colorWithRed:0.914 green:0.914 blue:0.922 alpha:1.0]; // #E9E9EB
    }];
}

static const CGFloat ULBalloonTailWidth = 5.0;

// Outline of an iMessage-style balloon: rounded body plus a small tail on the
// bottom corner (left for incoming, right for outgoing). The bounds include
// ULBalloonTailWidth of transparent space on the tail side for the protrusion.
static UIBezierPath *ULBalloonPath(CGRect bounds, BOOL outgoing, BOOL withTail) {
    const CGFloat R = 18.0;
    const CGFloat T = ULBalloonTailWidth;
    CGFloat W = bounds.size.width, H = bounds.size.height;
    CGFloat L = outgoing ? 0.0 : T;
    CGFloat Rr = outgoing ? (W - T) : W;
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(L + R, 0.0)];
    [p addLineToPoint:CGPointMake(Rr - R, 0.0)];
    [p addArcWithCenter:CGPointMake(Rr - R, R) radius:R startAngle:-M_PI_2 endAngle:0.0 clockwise:YES];
    if (outgoing && withTail) {
        [p addLineToPoint:CGPointMake(Rr, H - 11.0)];
        [p addCurveToPoint:CGPointMake(W, H - 1.5) controlPoint1:CGPointMake(Rr, H - 4.0) controlPoint2:CGPointMake(Rr + 2.5, H - 1.5)];
        [p addCurveToPoint:CGPointMake(Rr - 26.0, H) controlPoint1:CGPointMake(Rr + 1.0, H) controlPoint2:CGPointMake(Rr - 10.0, H)];
    } else {
        [p addLineToPoint:CGPointMake(Rr, H - R)];
        [p addArcWithCenter:CGPointMake(Rr - R, H - R) radius:R startAngle:0.0 endAngle:M_PI_2 clockwise:YES];
    }
    if (!outgoing && withTail) {
        [p addLineToPoint:CGPointMake(L + 26.0, H)];
        [p addCurveToPoint:CGPointMake(0.0, H - 1.5) controlPoint1:CGPointMake(L + 10.0, H) controlPoint2:CGPointMake(L - 1.0, H)];
        [p addCurveToPoint:CGPointMake(L, H - 11.0) controlPoint1:CGPointMake(L - 2.5, H - 1.5) controlPoint2:CGPointMake(L, H - 4.0)];
        [p addLineToPoint:CGPointMake(L, R)];
    } else {
        [p addLineToPoint:CGPointMake(L + R, H)];
        [p addArcWithCenter:CGPointMake(L + R, H - R) radius:R startAngle:M_PI_2 endAngle:M_PI clockwise:YES];
        [p addLineToPoint:CGPointMake(L, R)];
    }
    [p addArcWithCenter:CGPointMake(L + R, R) radius:R startAngle:M_PI endAngle:3.0 * M_PI_2 clockwise:YES];
    [p closePath];
    return p;
}

static void ULAddBalloonBackground(UIView *view, UIColor *color, BOOL outgoing, BOOL withTail) {
    CAShapeLayer *layer = [CAShapeLayer layer];
    layer.frame = view.bounds;
    layer.path = ULBalloonPath(view.bounds, outgoing, withTail).CGPath;
    layer.fillColor = color.CGColor;
    [view.layer insertSublayer:layer atIndex:0];
}

+ (instancetype)bubbleWithEvent:(NSDictionary *)event
                        baseDir:(NSString *)baseDir
                       maxWidth:(CGFloat)maxWidth
                       outgoing:(BOOL)outgoing
                     messageKey:(NSString *)key {
    CGFloat w = MAX(60.0, maxWidth);
    ULUnsentPanelView *bubble = [[ULUnsentPanelView alloc] initWithFrame:CGRectMake(0, 0, w, 10)];
    bubble.messageKey = key;
    bubble.outgoing = outgoing;
    bubble.opaque = NO;
    bubble.backgroundColor = [UIColor clearColor];
    bubble.clipsToBounds = NO;
    [bubble buildWithEvent:event baseDir:baseDir maxWidth:w];
    return bubble;
}

- (void)buildWithEvent:(NSDictionary *)event baseDir:(NSString *)baseDir maxWidth:(CGFloat)maxWidth {
    const CGFloat hPad = 12.0;
    const CGFloat vPad = 8.0;
    const CGFloat gap = 2.0;              // native spacing between consecutive bubbles
    const CGFloat T = ULBalloonTailWidth; // reserved tail protrusion
    UIColor *textColor = self.outgoing ? [UIColor whiteColor] : [UIColor labelColor];
    UIColor *bubbleColor = ULBubbleColor(self.outgoing);
    UIFont *font = [UIFont systemFontOfSize:17.0];
    if (@available(iOS 11.0, *)) {
        font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:font];
    }

    NSString *text = [event[@"text"] isKindOfClass:[NSString class]] ? event[@"text"] : @"";
    BOOL hasText = (text.length > 0);

    // Collect attachment blocks first (images and unavailable/notes).
    NSMutableArray *blocks = [NSMutableArray array]; // @{@"kind": @"image"/@"note", ...}
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *atts = [event[@"attachments"] isKindOfClass:[NSArray class]] ? event[@"attachments"] : @[];
    for (id value in atts) {
        if (![value isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *a = (NSDictionary *)value;
        NSString *name = [a[@"filename"] isKindOfClass:[NSString class]] && [a[@"filename"] length] ? a[@"filename"] : @"attachment";
        BOOL available = [a[@"available"] boolValue];
        NSString *rel = [a[@"relativePath"] isKindOfClass:[NSString class]] ? a[@"relativePath"] : nil;
        NSString *abs = [a[@"savedPath"] isKindOfClass:[NSString class]] ? a[@"savedPath"] : nil;
        NSString *path = nil;
        if (available && rel.length && baseDir.length) path = [baseDir stringByAppendingPathComponent:rel];
        if ((!path.length || ![fm fileExistsAtPath:path]) && available && abs.length) path = abs;
        UIImage *img = nil;
        if (available && path.length && ULIsImageAttachment(a)) {
            img = [UIImage imageWithContentsOfFile:path];
        }
        if (img) {
            [blocks addObject:[@{@"kind": @"image", @"image": img, @"name": name, @"path": (path ?: @"")} mutableCopy]];
        } else if (available) {
            [blocks addObject:@{@"kind": @"note", @"text": [NSString stringWithFormat:@"Attachment: %@", name]}];
        } else {
            [blocks addObject:@{@"kind": @"note", @"text": [NSString stringWithFormat:@"%@ — not available (it had not been downloaded before the unsend)", name]}];
        }
    }

    // Each piece (text, every image, every note) is its own separate balloon, as in
    // iMessage. The last balloon in the stack carries the tail.
    NSMutableArray *pieces = [NSMutableArray array]; // @{@"view":view, @"bodyW":@, @"bodyH":@, @"colored":@(BOOL)}
    CGFloat maxBodyW = 0.0;

    if (hasText) {
        CGRect tr = [text boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)
                                       options:NSStringDrawingUsesLineFragmentOrigin
                                    attributes:@{NSFontAttributeName: font}
                                       context:nil];
        CGFloat textNaturalW = ceil(tr.size.width);
        CGFloat bodyW = MIN(maxWidth, MAX(48.0, textNaturalW + hPad * 2.0));
        CGFloat innerW = MAX(30.0, bodyW - hPad * 2.0);

        UITextView *tv = [[UITextView alloc] init];
        tv.backgroundColor = [UIColor clearColor];
        tv.editable = NO;
        tv.selectable = YES;
        tv.scrollEnabled = NO;
        tv.textContainerInset = UIEdgeInsetsZero;
        tv.textContainer.lineFragmentPadding = 0.0;
        tv.font = font;
        tv.textColor = textColor;
        tv.text = text;
        tv.dataDetectorTypes = UIDataDetectorTypeLink;
        UIColor *linkColor = self.outgoing ? [UIColor whiteColor] : [UIColor systemBlueColor];
        tv.linkTextAttributes = @{ NSForegroundColorAttributeName: linkColor,
                                   NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle) };
        tv.tintColor = linkColor;
        CGSize fit = [tv sizeThatFits:CGSizeMake(innerW, CGFLOAT_MAX)];
        CGFloat h = ceil(fit.height);
        CGFloat bodyH = h + vPad * 2.0;
        CGFloat outerW = bodyW + T;
        CGFloat bodyX = self.outgoing ? 0.0 : T;

        UIView *bubble = [[UIView alloc] initWithFrame:CGRectMake(0, 0, outerW, bodyH)];
        bubble.backgroundColor = [UIColor clearColor];
        tv.frame = CGRectMake(bodyX + hPad, vPad, innerW, h);
        [bubble addSubview:tv];
        [self addSubview:bubble];
        [pieces addObject:@{@"view": bubble, @"bodyW": @(bodyW), @"bodyH": @(bodyH), @"colored": @YES}];
        maxBodyW = MAX(maxBodyW, bodyW);
    }

    for (NSDictionary *blk in blocks) {
        if ([blk[@"kind"] isEqualToString:@"image"]) {
            UIImage *img = blk[@"image"];
            CGFloat iw = img.size.width, ih = img.size.height;
            CGFloat bodyW = (iw > 0.0) ? MIN(maxWidth, MAX(60.0, iw)) : maxWidth;
            CGFloat bodyH = (iw > 0.0 && ih > 0.0) ? (bodyW * ih / iw) : 150.0;
            if (bodyH > 230.0) {
                bodyH = 230.0;
                if (iw > 0.0 && ih > 0.0) bodyW = MIN(maxWidth, bodyH * iw / ih);
            }
            bodyW = MIN(maxWidth, MAX(60.0, ceil(bodyW)));
            bodyH = ceil(bodyH);

            UIView *wrap = [[UIView alloc] initWithFrame:CGRectMake(0, 0, bodyW + T, bodyH)];
            wrap.backgroundColor = [UIColor clearColor];
            UIImageView *iv = [[UIImageView alloc] initWithImage:img];
            iv.contentMode = UIViewContentModeScaleAspectFill;
            iv.clipsToBounds = YES;
            iv.layer.cornerRadius = 18.0;
            iv.layer.cornerCurve = kCACornerCurveContinuous;
            iv.userInteractionEnabled = YES;
            iv.isAccessibilityElement = YES;
            iv.accessibilityTraits = UIAccessibilityTraitButton;
            iv.accessibilityLabel = [blk[@"name"] isKindOfClass:[NSString class]] ? blk[@"name"] : @"image";
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(ulImageTapped:)];
            [iv addGestureRecognizer:tap];
            CGFloat bodyX = self.outgoing ? 0.0 : T;
            iv.frame = CGRectMake(bodyX, 0, bodyW, bodyH);
            if ([blk[@"path"] isKindOfClass:[NSString class]] && [(NSString *)blk[@"path"] length]) {
                objc_setAssociatedObject(iv, &ULImagePathKey, blk[@"path"], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            [wrap addSubview:iv];
            [self addSubview:wrap];
            [pieces addObject:@{@"view": wrap, @"bodyW": @(bodyW), @"bodyH": @(bodyH), @"colored": @NO}];
            maxBodyW = MAX(maxBodyW, bodyW);
        } else {
            UILabel *l = [[UILabel alloc] init];
            l.numberOfLines = 0;
            l.text = [blk[@"text"] isKindOfClass:[NSString class]] ? blk[@"text"] : @"";
            l.font = [UIFont italicSystemFontOfSize:13.0];
            l.textColor = self.outgoing ? [UIColor colorWithWhite:1.0 alpha:0.85] : [UIColor secondaryLabelColor];
            CGFloat bodyW = MIN(maxWidth, 220.0);
            CGFloat innerW = MAX(30.0, bodyW - hPad * 2.0);
            CGSize sz = [l sizeThatFits:CGSizeMake(innerW, CGFLOAT_MAX)];
            CGFloat h = ceil(sz.height);
            CGFloat bodyH = h + vPad * 2.0;
            CGFloat outerW = bodyW + T;
            CGFloat bodyX = self.outgoing ? 0.0 : T;
            UIView *bubble = [[UIView alloc] initWithFrame:CGRectMake(0, 0, outerW, bodyH)];
            bubble.backgroundColor = [UIColor clearColor];
            l.frame = CGRectMake(bodyX + hPad, vPad, innerW, h);
            [bubble addSubview:l];
            [self addSubview:bubble];
            [pieces addObject:@{@"view": bubble, @"bodyW": @(bodyW), @"bodyH": @(bodyH), @"colored": @YES}];
            maxBodyW = MAX(maxBodyW, bodyW);
        }
    }

    if (!hasText && !blocks.count) {
        UILabel *l = [[UILabel alloc] init];
        l.numberOfLines = 0;
        l.text = @"(no recoverable content)";
        l.font = [UIFont italicSystemFontOfSize:13.0];
        l.textColor = self.outgoing ? [UIColor colorWithWhite:1.0 alpha:0.85] : [UIColor secondaryLabelColor];
        CGFloat bodyW = MIN(maxWidth, 220.0);
        CGFloat innerW = MAX(30.0, bodyW - hPad * 2.0);
        CGSize sz = [l sizeThatFits:CGSizeMake(innerW, CGFLOAT_MAX)];
        CGFloat h = ceil(sz.height);
        CGFloat bodyH = h + vPad * 2.0;
        CGFloat outerW = bodyW + T;
        CGFloat bodyX = self.outgoing ? 0.0 : T;
        UIView *bubble = [[UIView alloc] initWithFrame:CGRectMake(0, 0, outerW, bodyH)];
        bubble.backgroundColor = [UIColor clearColor];
        l.frame = CGRectMake(bodyX + hPad, vPad, innerW, h);
        [bubble addSubview:l];
        [self addSubview:bubble];
        [pieces addObject:@{@"view": bubble, @"bodyW": @(bodyW), @"bodyH": @(bodyH), @"colored": @YES}];
        maxBodyW = MAX(maxBodyW, bodyW);
    }

    if (maxBodyW <= 0.0) maxBodyW = 48.0;
    maxBodyW = MIN(maxWidth, maxBodyW);
    self.panelWidth = ceil(maxBodyW + T);

    CGFloat y = 0.0;
    for (NSUInteger i = 0; i < pieces.count; i++) {
        NSDictionary *p = pieces[i];
        UIView *v = p[@"view"];
        CGFloat bodyW = [p[@"bodyW"] doubleValue];
        CGFloat bodyH = [p[@"bodyH"] doubleValue];
        BOOL colored = [p[@"colored"] boolValue];
        BOOL withTail = (i + 1 == pieces.count);
        CGFloat outerW = bodyW + T;
        CGFloat x = self.outgoing ? (maxBodyW - bodyW) : 0.0;
        v.frame = CGRectMake(x, y, outerW, bodyH);
        if (colored || withTail) {
            ULAddBalloonBackground(v, bubbleColor, self.outgoing, withTail);
        }
        y += bodyH;
        if (i + 1 < pieces.count) y += gap;
    }
    self.panelHeight = ceil(y);
}

- (void)ulImageTapped:(UITapGestureRecognizer *)gr {
    UIView *v = gr.view;
    UIImage *img = [v isKindOfClass:[UIImageView class]] ? ((UIImageView *)v).image : nil;
    if (!img) return;
    UIWindow *win = self.window;
    if (!win) {
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            if (w.isKeyWindow) { win = w; break; }
        }
    }
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc) return;

    // Prefer the native iOS Quick Look preview, with the original saved image file.
    NSString *path = objc_getAssociatedObject(v, &ULImagePathKey);
    if ([path isKindOfClass:[NSString class]] && path.length &&
        [[NSFileManager defaultManager] fileExistsAtPath:path]) {
        QLPreviewController *ql = [[QLPreviewController alloc] init];
        ULQuickLookSource *src = [[ULQuickLookSource alloc] init];
        src.url = [NSURL fileURLWithPath:path];
        ql.dataSource = src;
        ql.delegate = src;
        ql.modalPresentationStyle = UIModalPresentationFullScreen;
        ULActiveQuickLookSource = src;
        [vc presentViewController:ql animated:YES completion:nil];
        return;
    }

    // Fallback: in-tweak full-screen viewer if the attachment file is unavailable.
    ULImageViewerController *viewer = [[ULImageViewerController alloc] initWithImage:img];
    [vc presentViewController:viewer animated:YES completion:nil];
}

@end

#pragma mark - Inline expansion state

static char ULCellKeyAssoc;
static const CGFloat ULExpandedSideMargin = 12.0;
static const CGFloat ULExpandedTopGap = 6.0;
static const CGFloat ULExpandedBottomGap = 10.0;

static NSString *ULExpandedKey = nil;
static NSString *ULExpandedGUID = nil;
static long long ULExpandedPart = 0;
static CGFloat ULExpandedExtra = 0.0;
static CGFloat ULExpandedBaseHeight = 0.0;
static CGFloat ULExpandedStampCenterY = -1.0;
static ULUnsentPanelView *ULExpandedPanel = nil;
static __weak UIViewController *ULExpandedVC = nil;

static Class ULRetractionChatItemClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"CKMessageRetractionChatItem"); });
    return cls;
}

static BOOL ULIsRetractionChatItem(id item) {
    Class cls = ULRetractionChatItemClass();
    return cls && item && [item isKindOfClass:cls];
}

static NSString *ULKeyForChatItem(id item) {
    if (!ULIsRetractionChatItem(item)) return nil;
    id im = ULRetractionIMItem(item);
    if (!im) return nil;
    if (![im respondsToSelector:sel_registerName("messageGUID")]) return nil;
    if (![im respondsToSelector:sel_registerName("partIndex")]) return nil;
    id g = ULGet(im, "messageGUID");
    if (![g isKindOfClass:[NSString class]] || ![(NSString *)g length]) return nil;
    return [NSString stringWithFormat:@"%@|%lld", (NSString *)g, ULLongMsg(im, "partIndex")];
}

static BOOL ULShouldExpandChatItem(id item) {
    if (!ULExpandedKey.length || !ULExpandedVC || !item) return NO;
    if (!ULIsRetractionChatItem(item)) return NO;
    id key = ULKeyForChatItem(item);
    return [key isKindOfClass:[NSString class]] && [key isEqualToString:ULExpandedKey];
}

static void ULReloadTranscriptLayout(UIViewController *vc) {
    UICollectionView *cv = ULCollectionView(vc);
    if (!cv) return;
    id layout = ULGet(cv, "collectionViewLayout");
    SEL reloadSel = sel_registerName("reloadLayout");
    if (layout && [layout respondsToSelector:reloadSel]) {
        ((void (*)(id, SEL))objc_msgSend)(layout, reloadSel);
    } else {
        ((void (*)(id, SEL))objc_msgSend)(cv, sel_registerName("reloadData"));
    }
    [cv layoutIfNeeded];
}

// Brings the expanded stamp cell (including the whole recovered card) into view if
// the card now extends past the visible transcript area.
static void ULEnsureExpandedVisible(UIViewController *vc) {
    UICollectionView *cv = ULCollectionView(vc);
    if (!cv || !ULExpandedKey.length) return;
    NSArray *items = ULChatItems(vc);
    NSUInteger idx = NSNotFound;
    for (NSUInteger i = 0; i < items.count; i++) {
        NSString *key = ULKeyForChatItem(items[i]);
        if ([key isKindOfClass:[NSString class]] && [key isEqualToString:ULExpandedKey]) {
            idx = i;
            break;
        }
    }
    if (idx == NSNotFound) return;
    NSIndexPath *ip = [NSIndexPath indexPathForItem:(NSInteger)idx inSection:0];
    UICollectionViewCell *cell = [cv cellForItemAtIndexPath:ip];
    if (!cell) return;
    CGRect frame = cell.frame;
    UIEdgeInsets inset = cv.adjustedContentInset;
    CGRect bounds = cv.bounds;
    CGPoint off = cv.contentOffset;
    CGFloat visibleTop = off.y + inset.top;
    CGFloat visibleBottom = off.y + bounds.size.height - inset.bottom;
    CGFloat delta = 0.0;
    if (CGRectGetMaxY(frame) > visibleBottom + 0.5) {
        delta = CGRectGetMaxY(frame) - visibleBottom;
    } else if (CGRectGetMinY(frame) < visibleTop - 0.5) {
        delta = CGRectGetMinY(frame) - visibleTop;
    }
    if (fabs(delta) < 0.5) return;
    CGFloat newY = off.y + delta;
    CGFloat minY = -inset.top;
    CGFloat maxY = MAX(minY, cv.contentSize.height - bounds.size.height + inset.bottom);
    newY = MIN(MAX(newY, minY), maxY);
    [cv setContentOffset:CGPointMake(off.x, newY) animated:YES];
}

static BOOL ULCollapsing = NO;

static void ULCollapseExpanded(UIViewController *vc, BOOL reloadLayout) {
    ULCollapsing = NO;
    if (ULExpandedPanel) [ULExpandedPanel removeFromSuperview];
    ULExpandedPanel = nil;
    ULExpandedKey = nil;
    ULExpandedGUID = nil;
    ULExpandedPart = 0;
    ULExpandedExtra = 0.0;
    ULExpandedBaseHeight = 0.0;
    ULExpandedStampCenterY = -1.0;
    if (vc && ULExpandedVC == vc) ULExpandedVC = nil;
    if (reloadLayout && vc) ULReloadTranscriptLayout(vc);
}

static void ULCollapseExpandedAnimated(UIViewController *vc) {
    ULUnsentPanelView *panel = ULExpandedPanel;
    if (!vc || !panel || ULCollapsing) {
        if (!ULCollapsing) ULCollapseExpanded(vc, YES);
        return;
    }
    ULCollapsing = YES;
    panel.userInteractionEnabled = NO;
    [UIView animateWithDuration:0.18 delay:0.0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        panel.alpha = 0.0;
        panel.transform = CGAffineTransformMakeTranslation(0, -6.0);
    } completion:^(__unused BOOL finished) {
        ULCollapsing = NO;
        if (ULExpandedPanel == panel) ULCollapseExpanded(vc, YES);
    }];
}

static void ULResetStampCell(UIView *cell) {
    if (!cell) return;
    objc_setAssociatedObject(cell, &ULCellKeyAssoc, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (ULExpandedPanel && ULExpandedPanel.superview == cell) {
        [ULExpandedPanel removeFromSuperview];
    }
}

static void ULPrepareStampCell(UIView *cell, id item) {
    if (!cell) return;
    NSString *key = ULKeyForChatItem(item);
    if (key.length) {
        objc_setAssociatedObject(cell, &ULCellKeyAssoc, key, OBJC_ASSOCIATION_COPY_NONATOMIC);
    } else {
        objc_setAssociatedObject(cell, &ULCellKeyAssoc, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (ULExpandedPanel && ULExpandedPanel.superview == cell &&
        !(key.length && ULExpandedKey.length && [key isEqualToString:ULExpandedKey])) {
        [ULExpandedPanel removeFromSuperview];
    }
}

// Runs after the stamp cell's own -layoutSubviews. If this cell hosts the open
// recovered message, the stamp text is confined to the top (normal-height) band and
// the card is laid out directly below it, inside the taller cell.
static void ULAdjustStampCell(UIView *cell) {
    if (!cell || ![cell isKindOfClass:[UIView class]]) return;
    ULUnsentPanelView *panel = ULExpandedPanel;
    NSString *key = objc_getAssociatedObject(cell, &ULCellKeyAssoc);
    BOOL expanded = (panel && ULExpandedKey.length && key.length && [key isEqualToString:ULExpandedKey]);
    if (!expanded) {
        if (panel && panel.superview == cell) [panel removeFromSuperview];
        return;
    }
    CGFloat W = CGRectGetWidth(cell.bounds);
    CGFloat H = CGRectGetHeight(cell.bounds);
    if (W <= 1.0 || H <= 1.0) return;

    CGFloat extra = ULExpandedExtra;
    CGFloat baseH = ULExpandedBaseHeight > 0.0 ? ULExpandedBaseHeight : MAX(0.0, H - extra);
    if (baseH > H) baseH = H;

    UIView *stamp = ULGet(cell, "stampTextView");
    if (stamp) {
        CGFloat maxW = MAX(40.0, W - ULExpandedSideMargin * 2.0);
        CGSize fit = [stamp sizeThatFits:CGSizeMake(maxW, CGFLOAT_MAX)];
        CGFloat sw = fit.width;
        CGFloat sh = fit.height;
        if (sw <= 0.0) sw = CGRectGetWidth(stamp.bounds);
        if (sh <= 0.0) sh = CGRectGetHeight(stamp.bounds);
        sw = MIN(sw, maxW);
        sh = MIN(sh, baseH > 0.0 ? baseH : sh);
        CGFloat sx = (W - sw) / 2.0;
        CGFloat sy = (ULExpandedStampCenterY > 0.0) ? (ULExpandedStampCenterY - sh / 2.0) : ((baseH - sh) / 2.0);
        CGRect f = stamp.frame;
        if (fabs(CGRectGetMinX(f) - sx) > 0.5 || fabs(CGRectGetMinY(f) - sy) > 0.5 ||
            fabs(CGRectGetWidth(f) - sw) > 0.5 || fabs(CGRectGetHeight(f) - sh) > 0.5) {
            stamp.frame = CGRectMake(sx, sy, sw, sh);
        }
    }

    if (panel.superview != cell) {
        [panel removeFromSuperview];
        [cell addSubview:panel];
    }
    CGFloat naturalW = panel.panelWidth > 0.0 ? panel.panelWidth : CGRectGetWidth(panel.bounds);
    CGFloat pw = MIN(naturalW, W - ULExpandedSideMargin * 2.0);
    CGFloat ph = panel.panelHeight;
    CGFloat px = panel.outgoing ? (W - ULExpandedSideMargin - pw) : ULExpandedSideMargin;
    CGRect target = CGRectMake(px, baseH + ULExpandedTopGap, pw, ph);
    if (!CGRectEqualToRect(panel.frame, target)) {
        panel.frame = target;
    }
}

static BOOL ULHandleRetractionTap(UIViewController *vc, id item) {
    @try {
        if (!vc || !item) return NO;
        id imItem = ULRetractionIMItem(item);
        if (!imItem) {
            if (ULExpandedKey.length) ULCollapseExpanded(vc, YES);
            return NO;
        }
        if (ULBoolMsg(imItem, "isFailedRetraction")) {
            // A failed retraction can be retried through Apple's own confirmation alert.
            return NO;
        }
        id guidObj = ULGet(imItem, "messageGUID");
        if (![guidObj isKindOfClass:[NSString class]] || ![(NSString *)guidObj length]) {
            if (ULExpandedKey.length) ULCollapseExpanded(vc, YES);
            return NO;
        }
        NSString *guid = (NSString *)guidObj;
        long long partIndex = ULLongMsg(imItem, "partIndex");
        NSDictionary *event = ULLoadUnsentEvent(guid, partIndex);
        if (!event) {
            if (ULExpandedKey.length) ULCollapseExpanded(vc, YES);
            return NO;
        }

        NSString *key = [NSString stringWithFormat:@"%@|%lld", guid, partIndex];
        if (ULExpandedKey.length && [ULExpandedKey isEqualToString:key]) {
            if (!ULCollapsing) ULCollapseExpandedAnimated(vc);
            return YES;
        }

        UICollectionView *cv = ULCollectionView(vc);
        if (!cv) return NO;
        CGFloat W = CGRectGetWidth(cv.bounds);
        if (W < 200.0) W = CGRectGetWidth(UIScreen.mainScreen.bounds);
        CGFloat maxBubbleW = MIN(W - ULExpandedSideMargin * 2.0 - 48.0, 320.0);
        if (maxBubbleW < 140.0) maxBubbleW = W - ULExpandedSideMargin * 2.0;
        if (maxBubbleW < 120.0) return NO;
        BOOL outgoing = [event[@"isFromMe"] boolValue];

        // Capture the unexpanded geometry of the tapped row, so the stamp and card
        // stay put if the cell's height changes through an animation/layout pass.
        CGFloat baseH = 0.0;
        CGFloat stampCenterY = -1.0;
        NSUInteger itemIndex = [ULChatItems(vc) indexOfObjectIdenticalTo:item];
        if (itemIndex != NSNotFound) {
            NSIndexPath *ip = [NSIndexPath indexPathForItem:(NSInteger)itemIndex inSection:0];
            UICollectionViewCell *cell = [cv cellForItemAtIndexPath:ip];
            if (cell) {
                baseH = CGRectGetHeight(cell.bounds);
                UIView *stamp = ULGet(cell, "stampTextView");
                if (stamp) {
                    CGPoint center = [stamp convertPoint:CGPointMake(CGRectGetMidX(stamp.bounds), CGRectGetMidY(stamp.bounds)) toView:cell];
                    stampCenterY = center.y;
                }
            }
        }

        if (ULExpandedVC && ULExpandedVC != vc) {
            ULCollapseExpanded(ULExpandedVC, NO);
        }
        if (ULExpandedPanel) [ULExpandedPanel removeFromSuperview];
        ULUnsentPanelView *panel = [ULUnsentPanelView bubbleWithEvent:event
                                                             baseDir:ULBaseDir
                                                            maxWidth:maxBubbleW
                                                            outgoing:outgoing
                                                          messageKey:key];
        if (!panel || panel.panelHeight <= 0.0) return NO;

        ULExpandedPanel = panel;
        ULExpandedKey = [key copy];
        ULExpandedGUID = [guid copy];
        ULExpandedPart = partIndex;
        ULExpandedExtra = ULExpandedTopGap + panel.panelHeight + ULExpandedBottomGap;
        ULExpandedBaseHeight = baseH;
        ULExpandedStampCenterY = stampCenterY;
        ULExpandedVC = vc;

        ULReloadTranscriptLayout(vc);
        ULEnsureExpandedVisible(vc);
        panel.alpha = 0.0;
        panel.transform = CGAffineTransformMakeTranslation(0, -6.0);
        [UIView animateWithDuration:0.22 delay:0.0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
            panel.alpha = 1.0;
            panel.transform = CGAffineTransformIdentity;
        } completion:nil];
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

#pragma mark - Hooks

%hook CKChatItem

- (CGSize)size {
    CGSize s = %orig;
    if (ULExpandedExtra > 0.0 && ULShouldExpandChatItem(self)) {
        s.height += ULExpandedExtra;
    }
    return s;
}

%end

%hook CKTranscriptCell

- (void)layoutSubviews {
    %orig;
    ULAdjustStampCell((UIView *)self);
}

%end

%hook CKTranscriptStampCell

- (void)configureForChatItem:(id)item context:(id)context {
    %orig;
    ULPrepareStampCell((UIView *)self, item);
}

- (void)prepareForReuse {
    %orig;
    ULResetStampCell((UIView *)self);
}

%end

%hook CKTranscriptCollectionViewController

- (void)_handleTapOnMessageRetractionChatItem:(id)item {
    if (![NSThread isMainThread]) {
        // UIKit work must run on the main thread. Real taps already arrive there.
        UIViewController *vc = (UIViewController *)self;
        dispatch_async(dispatch_get_main_queue(), ^{
            ULHandleRetractionTap(vc, item);
        });
        return;
    }
    if (ULHandleRetractionTap((UIViewController *)self, item)) return;
    %orig;
}

%end

%ctor {
    @autoreleasepool {
        NSLog(@"[UnsentLoggerUI] loaded in MobileSMS (inline); log dir=%@", ULBaseDir);
    }
}
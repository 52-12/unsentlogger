// UnsentLoggerUI — in-iMessage viewer for recovered unsent messages.
// Runs inside MobileSMS (com.apple.MobileSMS). Companion to UnsentLogger (imagent).
//
// Tapping an "unsent a message" stamp in a conversation expands a card with the
// original text and images (read from imagent's log in /var/mobile/Library/SMS/UnsentLogger).
// Tapping the same stamp again collapses the card.
//
// It does NOT touch Notification Center / SpringBoard / APNs.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

static NSString * const ULBaseDir = @"/var/mobile/Library/SMS/UnsentLogger";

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

// The transcript view controller's own view is the scrolling collection view, so its
// subviews live in content coordinates. Overlay the card on the containing (chat)
// controller's view instead, which is fixed in viewport coordinates.
static UIView *ULHostView(UIViewController *vc) {
    UIView *parentView = vc.parentViewController.view;
    if (parentView && parentView.window) return parentView;
    if (vc.view.window) return vc.view.window;
    return parentView ?: vc.view;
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

#pragma mark - Recovered-message card

@interface ULUnsentPanelView : UIView
@property (nonatomic, copy) NSString *messageKey;
@property (nonatomic, copy) void (^onClose)(void);
@property (nonatomic, assign) BOOL floating;
@property (nonatomic, assign) CGFloat panelHeight;
+ (instancetype)panelWithEvent:(NSDictionary *)event
                       baseDir:(NSString *)baseDir
                         width:(CGFloat)width
                     maxHeight:(CGFloat)maxHeight
                    messageKey:(NSString *)key;
@end

@implementation ULUnsentPanelView

+ (instancetype)panelWithEvent:(NSDictionary *)event
                       baseDir:(NSString *)baseDir
                         width:(CGFloat)width
                     maxHeight:(CGFloat)maxHeight
                    messageKey:(NSString *)key {
    ULUnsentPanelView *panel = [[ULUnsentPanelView alloc] initWithFrame:CGRectMake(0, 0, width, 10)];
    panel.messageKey = key;
    panel.opaque = NO;
    panel.backgroundColor = [UIColor secondarySystemBackgroundColor];
    panel.layer.cornerRadius = 16.0;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.layer.borderWidth = 0.5;
    panel.layer.borderColor = [UIColor separatorColor].CGColor;
    panel.clipsToBounds = YES;
    [panel buildWithEvent:event baseDir:baseDir maxHeight:maxHeight];
    return panel;
}

- (void)buildWithEvent:(NSDictionary *)event baseDir:(NSString *)baseDir maxHeight:(CGFloat)maxHeight {
    const CGFloat pad = 14.0;
    const CGFloat spacing = 10.0;
    CGFloat width = self.bounds.size.width;
    CGFloat contentW = MAX(40.0, width - pad * 2.0);

    // Blurred material background.
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial]];
    blur.frame = self.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:blur];

    // Header.
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(pad, 13.0, contentW - 32.0, 16.0)];
    title.text = @"Original message";
    title.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    title.textColor = [UIColor secondaryLabelColor];
    title.adjustsFontForContentSizeCategory = YES;
    [self addSubview:title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImage *xmark = [UIImage systemImageNamed:@"xmark"
                             withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12.0 weight:UIImageSymbolWeightSemibold]];
    [close setImage:xmark forState:UIControlStateNormal];
    close.tintColor = [UIColor secondaryLabelColor];
    close.frame = CGRectMake(width - pad - 26.0, 8.0, 28.0, 28.0);
    close.accessibilityLabel = @"Close";
    [close addTarget:self action:@selector(handleClose) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:close];

    CGFloat y = 13.0 + 18.0;
    NSString *dateText = ULUnsentDateText(event);
    if (dateText.length) {
        UILabel *date = [[UILabel alloc] initWithFrame:CGRectMake(pad, y, contentW, 14.0)];
        date.text = [NSString stringWithFormat:@"Unsent %@", dateText];
        date.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
        date.textColor = [UIColor tertiaryLabelColor];
        [self addSubview:date];
        y += 17.0;
    }
    CGFloat fixedTop = y + 3.0;

    // Scrollable body.
    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.backgroundColor = [UIColor clearColor];
    scroll.showsVerticalScrollIndicator = YES;
    scroll.alwaysBounceVertical = NO;
    scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    UIView *content = [[UIView alloc] init];
    content.backgroundColor = [UIColor clearColor];
    [scroll addSubview:content];

    CGFloat cy = 0.0;
    BOOL hasBlock = NO;

    NSString *text = [event[@"text"] isKindOfClass:[NSString class]] ? event[@"text"] : @"";
    if (text.length) {
        UITextView *tv = [[UITextView alloc] init];
        tv.backgroundColor = [UIColor clearColor];
        tv.editable = NO;
        tv.selectable = YES;
        tv.scrollEnabled = NO;
        tv.textContainerInset = UIEdgeInsetsZero;
        tv.textContainer.lineFragmentPadding = 0.0;
        tv.font = [UIFont systemFontOfSize:16.0];
        tv.textColor = [UIColor labelColor];
        tv.text = text;
        tv.dataDetectorTypes = UIDataDetectorTypeNone;
        CGSize fit = [tv sizeThatFits:CGSizeMake(contentW, CGFLOAT_MAX)];
        CGFloat h = ceil(fit.height);
        tv.frame = CGRectMake(pad, cy, contentW, h);
        [content addSubview:tv];
        cy += h + spacing;
        hasBlock = YES;
    }

    NSArray *atts = [event[@"attachments"] isKindOfClass:[NSArray class]] ? event[@"attachments"] : @[];
    NSFileManager *fm = [NSFileManager defaultManager];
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
            CGFloat iw = img.size.width, ih = img.size.height;
            CGFloat h = (iw > 0 && ih > 0) ? (contentW * ih / iw) : 140.0;
            h = ceil(MIN(MAX(h, 60.0), 230.0));
            UIImageView *iv = [[UIImageView alloc] initWithImage:img];
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.clipsToBounds = YES;
            iv.layer.cornerRadius = 12.0;
            iv.layer.cornerCurve = kCACornerCurveContinuous;
            iv.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.12];
            iv.frame = CGRectMake(pad, cy, contentW, h);
            iv.accessibilityLabel = name;
            [content addSubview:iv];
            cy += h + spacing;
            hasBlock = YES;
        } else {
            UILabel *l = [[UILabel alloc] init];
            l.numberOfLines = 0;
            if (available) {
                l.text = [NSString stringWithFormat:@"Attachment: %@", name];
                l.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
            } else {
                l.text = [NSString stringWithFormat:@"%@ — not available (it had not been downloaded before the unsend)", name];
                l.font = [UIFont italicSystemFontOfSize:13.0];
            }
            l.textColor = [UIColor secondaryLabelColor];
            CGSize sz = [l sizeThatFits:CGSizeMake(contentW, CGFLOAT_MAX)];
            CGFloat h = ceil(sz.height);
            l.frame = CGRectMake(pad, cy, contentW, h);
            [content addSubview:l];
            cy += h + spacing;
            hasBlock = YES;
        }
    }

    if (!hasBlock) {
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(pad, cy, contentW, 20.0)];
        l.text = @"(no recoverable content)";
        l.font = [UIFont italicSystemFontOfSize:13.0];
        l.textColor = [UIColor secondaryLabelColor];
        [content addSubview:l];
        cy += 20.0 + spacing;
        hasBlock = YES;
    }
    if (hasBlock) cy -= spacing;
    CGFloat bodyH = MAX(cy + 12.0, 28.0);

    CGFloat maxBodyH = MAX(60.0, maxHeight - fixedTop);
    CGFloat viewportH = MIN(bodyH, maxBodyH);
    self.panelHeight = fixedTop + viewportH;

    scroll.frame = CGRectMake(0.0, fixedTop, width, viewportH);
    content.frame = CGRectMake(0.0, 0.0, width, bodyH);
    scroll.contentSize = CGSizeMake(width, bodyH);
    scroll.scrollEnabled = (bodyH > viewportH + 0.5);
    [self addSubview:scroll];
}

- (void)handleClose {
    if (self.onClose) self.onClose();
}

@end

#pragma mark - Panel lifecycle

static char ULPanelAssocKey;
static char ULAnchorGUIDKey;
static char ULAnchorPartKey;

static void ULCollapsePanel(UIViewController *vc, BOOL animated) {
    if (!vc) return;
    ULUnsentPanelView *panel = objc_getAssociatedObject(vc, &ULPanelAssocKey);
    objc_setAssociatedObject(vc, &ULPanelAssocKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(vc, &ULAnchorGUIDKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(vc, &ULAnchorPartKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!panel) return;
    if (!animated) {
        [panel removeFromSuperview];
        return;
    }
    [UIView animateWithDuration:0.16 delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
                         panel.alpha = 0.0;
                         panel.transform = CGAffineTransformMakeScale(0.97, 0.97);
                     }
                     completion:^(__unused BOOL finished) {
                         [panel removeFromSuperview];
                     }];
}

static BOOL ULComputePanelFrame(UIViewController *vc, ULUnsentPanelView *panel, CGRect *outFrame) {
    if (!vc || !panel || !vc.isViewLoaded) return NO;
    UIView *host = ULHostView(vc);
    CGFloat W = host.bounds.size.width, H = host.bounds.size.height;
    if (W <= 0.0 || H <= 0.0) return NO;
    CGFloat pw = panel.bounds.size.width;
    CGFloat ph = panel.panelHeight;
    CGFloat x = floor((W - pw) / 2.0);
    CGFloat topLimit = host.safeAreaInsets.top + 8.0;
    CGFloat bottomLimit = H - host.safeAreaInsets.bottom - 8.0;

    UICollectionView *cv = ULCollectionView(vc);
    if (cv) {
        CGRect cvRect = [cv convertRect:cv.bounds toView:host];
        CGFloat contentBottom = CGRectGetMaxY(cvRect) - MAX(cv.adjustedContentInset.bottom, 0.0) - 8.0;
        if (contentBottom > topLimit + 100.0 && contentBottom < bottomLimit) bottomLimit = contentBottom;
    }
    if (bottomLimit - topLimit < ph) {
        bottomLimit = H - 8.0;
    }

    CGFloat y = 0.0;
    if (panel.floating) {
        y = bottomLimit - ph - 10.0;
    } else {
        NSArray *items = ULChatItems(vc);
        NSString *anchorGUID = objc_getAssociatedObject(vc, &ULAnchorGUIDKey);
        long long anchorPart = [objc_getAssociatedObject(vc, &ULAnchorPartKey) longLongValue];
        if (![anchorGUID isKindOfClass:[NSString class]] || !anchorGUID.length || !cv) return NO;
        NSUInteger idx = NSNotFound;
        NSUInteger guidOnlyIdx = NSNotFound;
        for (NSUInteger i = 0; i < items.count; i++) {
            id im = ULGet(items[i], "IMChatItem");
            if (!im) continue;
            id g = ULGet(im, "messageGUID");
            if (![g isKindOfClass:[NSString class]] || ![(NSString *)g isEqualToString:anchorGUID]) continue;
            if (guidOnlyIdx == NSNotFound) guidOnlyIdx = i;
            if (ULLongMsg(im, "partIndex") == anchorPart) { idx = i; break; }
        }
        if (idx == NSNotFound) idx = guidOnlyIdx;
        if (idx == NSNotFound) return NO;
        NSIndexPath *ip = [NSIndexPath indexPathForItem:(NSInteger)idx inSection:0];
        UICollectionViewCell *cell = [cv cellForItemAtIndexPath:ip];
        if (!cell) return NO;
        CGRect anchor = [cell convertRect:cell.bounds toView:host];
        if (CGRectIsEmpty(anchor) || !CGRectIntersectsRect(anchor, host.bounds)) return NO;
        CGFloat below = CGRectGetMaxY(anchor) + 6.0;
        CGFloat above = CGRectGetMinY(anchor) - 6.0 - ph;
        if (below + ph <= bottomLimit) {
            y = below;
        } else if (above >= topLimit) {
            y = above;
        } else {
            y = MAX(topLimit, bottomLimit - ph);
        }
    }
    if (y + ph > bottomLimit) y = bottomLimit - ph;
    if (y < topLimit) y = topLimit;
    *outFrame = CGRectMake(x, y, pw, ph);
    return YES;
}

static void ULUpdatePanelPosition(UIViewController *vc, BOOL collapseIfAnchorGone) {
    ULUnsentPanelView *panel = objc_getAssociatedObject(vc, &ULPanelAssocKey);
    if (!panel) return;
    CGRect f;
    if (!ULComputePanelFrame(vc, panel, &f)) {
        if (collapseIfAnchorGone) ULCollapsePanel(vc, NO);
        return;
    }
    if (!CGRectEqualToRect(panel.frame, f)) panel.frame = f;
}

static BOOL ULHandleRetractionTap(UIViewController *vc, id item) {
    @try {
        if (!vc || !item || !vc.isViewLoaded) return NO;
        id imItem = ULRetractionIMItem(item);
        if (!imItem) {
            ULCollapsePanel(vc, YES);
            return NO;
        }
        if (ULBoolMsg(imItem, "isFailedRetraction")) {
            // A failed retraction can be retried through Apple's own confirmation alert.
            return NO;
        }
        NSString *guid = ULGet(imItem, "messageGUID");
        if (![guid isKindOfClass:[NSString class]] || !guid.length) {
            ULCollapsePanel(vc, YES);
            return NO;
        }
        long long partIndex = ULLongMsg(imItem, "partIndex");
        NSDictionary *event = ULLoadUnsentEvent(guid, partIndex);
        if (!event) {
            ULCollapsePanel(vc, YES);
            return NO;
        }

        NSString *key = [NSString stringWithFormat:@"%@|%lld", guid, partIndex];
        ULUnsentPanelView *existing = objc_getAssociatedObject(vc, &ULPanelAssocKey);
        if (existing && [existing.messageKey isEqualToString:key]) {
            ULCollapsePanel(vc, YES);
            return YES;
        }
        if (existing) ULCollapsePanel(vc, NO);

        UIView *host = ULHostView(vc);
        CGFloat maxH = MIN(380.0, host.bounds.size.height * 0.5);
        CGFloat width = MIN(host.bounds.size.width - 24.0, 440.0);
        if (width < 200.0 || maxH < 120.0) return NO;

        ULUnsentPanelView *panel = [ULUnsentPanelView panelWithEvent:event
                                                             baseDir:ULBaseDir
                                                               width:width
                                                           maxHeight:maxH
                                                          messageKey:key];
        if (!panel) return NO;

        objc_setAssociatedObject(vc, &ULAnchorGUIDKey, guid, OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(vc, &ULAnchorPartKey, @(partIndex), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(vc, &ULPanelAssocKey, panel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        CGRect frame;
        panel.floating = NO;
        if (!ULComputePanelFrame(vc, panel, &frame)) {
            // The item is not in the transcript's chat items (for example a synthetic
            // test item): show the card as a floating overlay near the bottom instead.
            panel.floating = YES;
            if (!ULComputePanelFrame(vc, panel, &frame)) {
                ULCollapsePanel(vc, NO);
                return NO;
            }
        }
        panel.frame = frame;
        panel.transform = CGAffineTransformMakeScale(0.97, 0.97);
        panel.alpha = 0.0;
        __weak UIViewController *weakVC = vc;
        panel.onClose = ^{
            UIViewController *strongVC = weakVC;
            if (strongVC) ULCollapsePanel(strongVC, YES);
        };
        [host addSubview:panel];
        [UIView animateWithDuration:0.18 delay:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
                             panel.alpha = 1.0;
                             panel.transform = CGAffineTransformIdentity;
                         }
                         completion:nil];
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

#pragma mark - Hooks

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

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    %orig;
    ULUpdatePanelPosition((UIViewController *)self, YES);
}

%end

%ctor {
    @autoreleasepool {
        NSLog(@"[UnsentLoggerUI] loaded in MobileSMS; log dir=%@", ULBaseDir);
    }
}

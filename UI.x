// UnsentLoggerUI — inline recovered-message viewer for unsent iMessages.
// Runs inside MobileSMS (com.apple.MobileSMS). Companion to UnsentLogger (imagent).
//
// Tapping an "unsent a message" stamp in a conversation expands an inline card with the
// original text and images directly UNDER that line in the transcript (following messages
// are pushed down). Tapping the same stamp again collapses it.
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
    bubble.backgroundColor = ULBubbleColor(outgoing);
    bubble.layer.cornerRadius = 18.0;
    bubble.layer.cornerCurve = kCACornerCurveContinuous;
    bubble.clipsToBounds = YES;
    [bubble buildWithEvent:event baseDir:baseDir maxWidth:w];
    return bubble;
}

- (void)buildWithEvent:(NSDictionary *)event baseDir:(NSString *)baseDir maxWidth:(CGFloat)maxWidth {
    const CGFloat hPad = 12.0;
    const CGFloat vPad = 8.0;
    const CGFloat gap = 6.0;
    UIColor *textColor = self.outgoing ? [UIColor whiteColor] : [UIColor labelColor];
    UIFont *font = [UIFont systemFontOfSize:17.0];
    CGFloat maxInnerW = MAX(40.0, maxWidth - hPad * 2.0);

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
            [blocks addObject:[@{@"kind": @"image", @"image": img, @"name": name} mutableCopy]];
        } else if (available) {
            [blocks addObject:@{@"kind": @"note", @"text": [NSString stringWithFormat:@"Attachment: %@", name]}];
        } else {
            [blocks addObject:@{@"kind": @"note", @"text": [NSString stringWithFormat:@"%@ — not available (it had not been downloaded before the unsend)", name]}];
        }
    }

    // Width of a text bubble hugs the text (up to maxWidth), like a real iMessage bubble.
    CGFloat textNaturalW = 0.0;
    if (hasText) {
        CGRect r = [text boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)
                                      options:NSStringDrawingUsesLineFragmentOrigin
                                   attributes:@{NSFontAttributeName: font}
                                      context:nil];
        textNaturalW = ceil(r.size.width);
    }

    // Decide image display widths / heights.
    CGFloat maxImageH = 230.0;
    for (NSMutableDictionary *blk in blocks) {
        if (![blk[@"kind"] isEqualToString:@"image"]) continue;
        UIImage *img = blk[@"image"];
        CGFloat iw = img.size.width, ih = img.size.height;
        CGFloat displayW = maxInnerW;
        if (!hasText) {
            CGFloat natural = (iw > 0.0) ? iw : maxInnerW;
            displayW = MIN(maxInnerW, MAX(120.0, natural));
        }
        CGFloat displayH = (iw > 0.0 && ih > 0.0) ? (displayW * ih / iw) : 140.0;
        if (displayH > maxImageH) {
            displayH = maxImageH;
            if (iw > 0.0 && ih > 0.0) displayW = MIN(displayW, displayH * iw / ih);
        }
        blk[@"w"] = @(displayW);
        blk[@"h"] = @(ceil(displayH));
    }

    CGFloat bubbleW = 0.0;
    if (hasText) bubbleW = MIN(maxWidth, MAX(48.0, textNaturalW + hPad * 2.0));
    for (NSDictionary *blk in blocks) {
        if ([blk[@"kind"] isEqualToString:@"image"]) {
            bubbleW = MAX(bubbleW, [blk[@"w"] doubleValue] + hPad * 2.0);
        } else {
            bubbleW = MAX(bubbleW, MIN(maxWidth, 220.0));
        }
    }
    if (bubbleW <= 0.0) bubbleW = MIN(maxWidth, 220.0);
    bubbleW = MIN(maxWidth, MAX(bubbleW, 48.0));
    CGFloat innerW = MAX(30.0, bubbleW - hPad * 2.0);
    self.panelWidth = bubbleW;

    // Lay out vertically.
    CGFloat y = vPad;

    if (hasText) {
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
        tv.dataDetectorTypes = UIDataDetectorTypeNone;
        CGSize fit = [tv sizeThatFits:CGSizeMake(innerW, CGFLOAT_MAX)];
        CGFloat h = ceil(fit.height);
        tv.frame = CGRectMake(hPad, y, innerW, h);
        [self addSubview:tv];
        y += h;
        if (blocks.count) y += gap;
    }

    for (NSUInteger i = 0; i < blocks.count; i++) {
        NSDictionary *blk = blocks[i];
        if ([blk[@"kind"] isEqualToString:@"image"]) {
            UIImage *img = blk[@"image"];
            CGFloat w = MIN(innerW, [blk[@"w"] doubleValue]);
            CGFloat h = [blk[@"h"] doubleValue];
            if ((!hasText) && w < innerW) {
                // image-only bubble: keep the tight width that drove bubbleW
                w = MAX(40.0, bubbleW - hPad * 2.0);
            }
            UIImageView *iv = [[UIImageView alloc] initWithImage:img];
            iv.contentMode = UIViewContentModeScaleAspectFill;
            iv.clipsToBounds = YES;
            iv.layer.cornerRadius = 12.0;
            iv.layer.cornerCurve = kCACornerCurveContinuous;
            iv.frame = CGRectMake(hPad, y, w, h);
            iv.accessibilityLabel = [blk[@"name"] isKindOfClass:[NSString class]] ? blk[@"name"] : @"image";
            [self addSubview:iv];
            y += h;
        } else {
            UILabel *l = [[UILabel alloc] init];
            l.numberOfLines = 0;
            l.text = [blk[@"text"] isKindOfClass:[NSString class]] ? blk[@"text"] : @"";
            l.font = [UIFont italicSystemFontOfSize:13.0];
            l.textColor = self.outgoing ? [UIColor colorWithWhite:1.0 alpha:0.85] : [UIColor secondaryLabelColor];
            CGSize sz = [l sizeThatFits:CGSizeMake(innerW, CGFLOAT_MAX)];
            CGFloat h = ceil(sz.height);
            l.frame = CGRectMake(hPad, y, innerW, h);
            [self addSubview:l];
            y += h;
        }
        if (i + 1 < blocks.count) y += gap;
    }

    if (!hasText && !blocks.count) {
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(hPad, y, innerW, 20.0)];
        l.text = @"(no recoverable content)";
        l.font = [UIFont italicSystemFontOfSize:13.0];
        l.textColor = self.outgoing ? [UIColor colorWithWhite:1.0 alpha:0.85] : [UIColor secondaryLabelColor];
        [self addSubview:l];
        y += 20.0;
    }

    self.panelHeight = ceil(y + vPad);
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

static void ULCollapseExpanded(UIViewController *vc, BOOL reloadLayout) {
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
            ULCollapseExpanded(vc, YES);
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
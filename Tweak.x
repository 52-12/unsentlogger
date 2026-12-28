// UnsentLogger — logs retracted ("Unsent") iMessages, including attachments.
// Runs inside imagent (com.apple.imagent), where IMDaemonCore owns message persistence.
// It does NOT hook Notification Center / SpringBoard / APNs.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>

static NSString * const ULBaseDir = @"/var/mobile/Library/Logs/UnsentLogger";
static const NSTimeInterval ULCacheTTL = 24.0 * 60.0 * 60.0;
static const unsigned long long ULCacheMaxBytes = 512ULL * 1024ULL * 1024ULL;
static const NSUInteger ULPruneEveryNStores = 20;

static NSRecursiveLock *ULLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSRecursiveLock alloc] init]; });
    return lock;
}

static NSString *ULPath(NSString *sub) {
    return sub.length ? [ULBaseDir stringByAppendingPathComponent:sub] : ULBaseDir;
}
static NSString *ULCacheDir(void) { return ULPath(@"cache"); }
static NSString *ULAttachDir(void) { return ULPath(@"attachments"); }
static NSString *ULJSONLPath(void) { return ULPath(@"unsent.jsonl"); }
static NSString *ULTxtPath(void) { return ULPath(@"unsent.txt"); }

static void ULEnsureDir(NSString *path) {
    if (!path.length) return;
    [[NSFileManager defaultManager] createDirectoryAtPath:path
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
}

static NSString *ULSafe(NSString *s, NSUInteger maxLen) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return @"unknown";
    static NSCharacterSet *ok;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ok = [NSCharacterSet characterSetWithCharactersInString:
              @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"];
    });
    NSMutableString *out = [NSMutableString stringWithCapacity:MIN(s.length, maxLen)];
    for (NSUInteger i = 0; i < s.length && out.length < maxLen; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < 128 && [ok characterIsMember:c]) {
            [out appendFormat:@"%C", c];
        } else {
            [out appendString:@"_"];
        }
    }
    return out.length ? out : @"unknown";
}

static NSString *ULISO8601(NSDate *date) {
    static NSISO8601DateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSISO8601DateFormatter alloc] init];
        fmt.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    });
    return [fmt stringFromDate:date ?: [NSDate date]];
}

static id ULProp(id obj, NSString *key) {
    if (!obj || !key.length) return nil;
    @try {
        if ([obj respondsToSelector:NSSelectorFromString(key)]) {
            return [obj valueForKey:key];
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static NSString *ULStr(id obj, NSString *key) {
    id v = ULProp(obj, key);
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return nil;
}

static long long ULInt(id obj, NSString *key, long long def) {
    id v = ULProp(obj, key);
    if ([v isKindOfClass:[NSNumber class]]) return [v longLongValue];
    if ([v isKindOfClass:[NSString class]]) return [v longLongValue];
    return def;
}

static BOOL ULBool(id obj, NSString *key) {
    id v = ULProp(obj, key);
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    return NO;
}

static double ULDateMs(id obj, NSString *key) {
    id v = ULProp(obj, key);
    if ([v isKindOfClass:[NSDate class]]) return [(NSDate *)v timeIntervalSince1970] * 1000.0;
    if ([v isKindOfClass:[NSNumber class]]) return [v doubleValue];
    return 0.0;
}

static NSArray *ULIndexArray(id obj, NSString *key) {
    id v = ULProp(obj, key);
    NSMutableArray *out = [NSMutableArray array];
    if ([v isKindOfClass:[NSIndexSet class]]) {
        NSIndexSet *set = (NSIndexSet *)v;
        NSUInteger idx = [set firstIndex];
        while (idx != NSNotFound) {
            [out addObject:@(idx)];
            idx = [set indexGreaterThanIndex:idx];
        }
    } else if ([v isKindOfClass:[NSArray class]]) {
        for (id x in (NSArray *)v) {
            if ([x isKindOfClass:[NSNumber class]]) [out addObject:x];
        }
    }
    return out;
}

static NSArray *ULStringArray(id obj, NSString *key) {
    id v = ULProp(obj, key);
    if (![v isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *out = [NSMutableArray array];
    for (id x in (NSArray *)v) {
        if ([x isKindOfClass:[NSString class]] && [(NSString *)x length]) [out addObject:x];
    }
    return out;
}

static NSString *ULPlainText(id msg) {
    if (!msg) return @"";
    NSString *s = ULStr(msg, @"plainBody");
    if (s.length) return s;
    id body = ULProp(msg, @"body");
    if ([body isKindOfClass:[NSAttributedString class]]) {
        s = [(NSAttributedString *)body string];
    } else if ([body isKindOfClass:[NSString class]]) {
        s = body;
    }
    return s ?: @"";
}

static void ULAddChatFields(NSMutableDictionary *out, id chat) {
    if (!chat || !out) return;
    NSString *cg = ULStr(chat, @"guid");
    if (!cg.length) cg = ULStr(chat, @"chatGUID");
    if (cg.length) out[@"chatGUID"] = cg;
    NSString *ci = ULStr(chat, @"chatIdentifier");
    if (!ci.length) ci = ULStr(chat, @"roomName");
    if (!ci.length) ci = ULStr(chat, @"identifier");
    if (ci.length) out[@"chatIdentifier"] = ci;
    NSString *dn = ULStr(chat, @"displayName");
    if (dn.length) out[@"chatDisplayName"] = dn;
}

static NSMutableDictionary *ULSnapshot(id msg, id chat) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (!msg) {
        ULAddChatFields(d, chat);
        return d;
    }
    NSString *guid = ULStr(msg, @"guid");
    if (guid.length) d[@"guid"] = guid;
    NSString *sender = ULStr(msg, @"sender");
    if (sender.length) d[@"sender"] = sender;
    NSString *handle = ULStr(msg, @"handle");
    if (handle.length) d[@"handle"] = handle;
    NSString *unformatted = ULStr(msg, @"unformattedID");
    if (unformatted.length) d[@"unformattedID"] = unformatted;
    NSString *service = ULStr(msg, @"service");
    if (service.length) d[@"service"] = service;
    NSString *accountID = ULStr(msg, @"accountID");
    if (accountID.length) d[@"accountID"] = accountID;
    NSString *roomName = ULStr(msg, @"roomName");
    if (roomName.length) d[@"roomName"] = roomName;
    NSString *subject = ULStr(msg, @"subject");
    if (subject.length) d[@"subject"] = subject;
    NSString *balloon = ULStr(msg, @"balloonBundleID");
    if (balloon.length) d[@"balloonBundleID"] = balloon;
    NSString *replyTo = ULStr(msg, @"replyToGUID");
    if (replyTo.length) d[@"replyToGUID"] = replyTo;
    NSString *threadId = ULStr(msg, @"threadIdentifier");
    if (threadId.length) d[@"threadIdentifier"] = threadId;

    d[@"isFromMe"] = @(ULBool(msg, @"isFromMe"));
    d[@"isSent"] = @(ULBool(msg, @"isSent"));
    d[@"isDelivered"] = @(ULBool(msg, @"isDelivered"));
    d[@"isRead"] = @(ULBool(msg, @"isRead"));
    d[@"isFullyRetracted"] = @(ULBool(msg, @"isFullyRetracted"));
    d[@"text"] = ULPlainText(msg);
    d[@"partCount"] = @(ULInt(msg, @"partCount", 0));
    d[@"messageTimeMs"] = @(ULDateMs(msg, @"time"));
    d[@"dateEditedMs"] = @(ULDateMs(msg, @"dateEdited"));
    d[@"retractedPartIndexes"] = ULIndexArray(msg, @"retractedPartIndexes");
    d[@"editedPartIndexes"] = ULIndexArray(msg, @"editedPartIndexes");
    d[@"fileTransferGUIDs"] = ULStringArray(msg, @"fileTransferGUIDs");

    ULAddChatFields(d, chat);
    return d;
}

// MARK: - Attachment helpers

static NSString *ULTransferFilePath(id transfer) {
    if (!transfer) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *key in @[@"localPath", @"localURL", @"transferDataURL", @"temporaryHighQualityLocalURL"]) {
        id v = ULProp(transfer, key);
        NSString *p = nil;
        if ([v isKindOfClass:[NSString class]]) {
            p = v;
            if ([p hasPrefix:@"file://"]) p = [[NSURL URLWithString:p] path];
        } else if ([v isKindOfClass:[NSURL class]]) {
            p = [(NSURL *)v path];
        }
        if (p.length && [fm fileExistsAtPath:p]) return p;
    }
    return nil;
}

static NSDictionary *ULTransferMeta(id transfer, NSString *messageGUID, NSString *chatGUID) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (!transfer) return d;
    NSString *g = ULStr(transfer, @"guid"); if (g.length) d[@"transferGUID"] = g;
    NSString *mg = ULStr(transfer, @"messageGUID");
    if (mg.length) d[@"messageGUID"] = mg;
    if (messageGUID.length) d[@"messageGUID"] = messageGUID;
    if (chatGUID.length) d[@"chatGUID"] = chatGUID;
    NSString *fn = ULStr(transfer, @"filename"); if (fn.length) d[@"filename"] = fn;
    NSString *tfn = ULStr(transfer, @"transferredFilename"); if (tfn.length) d[@"transferredFilename"] = tfn;
    NSString *type = ULStr(transfer, @"type"); if (type.length) d[@"type"] = type;
    NSString *mime = ULStr(transfer, @"mimeType"); if (mime.length) d[@"mimeType"] = mime;
    NSString *uti = ULStr(transfer, @"utiType"); if (uti.length) d[@"utiType"] = uti;
    NSString *lp = ULStr(transfer, @"localPath"); if (lp.length) d[@"localPath"] = lp;
    NSString *opath = ULTransferFilePath(transfer); if (opath.length) d[@"resolvedPath"] = opath;
    d[@"isIncoming"] = @(ULBool(transfer, @"isIncoming"));
    d[@"isSticker"] = @(ULBool(transfer, @"isSticker"));
    d[@"isAuxImage"] = @(ULBool(transfer, @"isAuxImage"));
    d[@"isAuxVideo"] = @(ULBool(transfer, @"isAuxVideo"));
    d[@"hideAttachment"] = @(ULBool(transfer, @"hideAttachment"));
    d[@"totalBytes"] = @(ULInt(transfer, @"totalBytes", 0));
    d[@"transferState"] = @(ULInt(transfer, @"transferState", 0));
    return d;
}

static id ULAttachmentStore(void) {
    static id store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"IMDAttachmentStore");
        SEL sel = sel_registerName("sharedInstance");
        if (cls && [cls respondsToSelector:sel]) {
            store = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel);
        }
    });
    return store;
}

static id ULAttachmentWithGUID(NSString *guid) {
    if (!guid.length) return nil;
    id store = ULAttachmentStore();
    SEL sel = sel_registerName("attachmentWithGUID:");
    if (store && [store respondsToSelector:sel]) {
        return ((id (*)(id, SEL, id))objc_msgSend)(store, sel, guid);
    }
    return nil;
}

// MARK: - Rolling pre-unsend cache

static NSString *ULCacheMessageDir(NSString *guid) {
    return [ULCacheDir() stringByAppendingPathComponent:ULSafe(guid, 96)];
}

static NSString *ULCacheAttachmentsDir(NSString *guid) {
    return [ULCacheMessageDir(guid) stringByAppendingPathComponent:@"attachments"];
}

static NSDictionary *ULLoadCacheSnapshot(NSString *guid) {
    if (!guid.length) return nil;
    NSString *path = [ULCacheMessageDir(guid) stringByAppendingPathComponent:@"meta.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

static void ULSaveCacheSnapshotLocked(NSDictionary *snap) {
    NSString *guid = snap[@"guid"];
    if (![guid isKindOfClass:[NSString class]] || !guid.length) return;
    NSString *dir = ULCacheMessageDir(guid);
    ULEnsureDir(dir);
    NSMutableDictionary *m = [snap mutableCopy];
    m[@"cachedAtMs"] = @((long long)([[NSDate date] timeIntervalSince1970] * 1000.0));
    NSData *data = [NSJSONSerialization dataWithJSONObject:m options:0 error:NULL];
    if (data.length) {
        [data writeToFile:[dir stringByAppendingPathComponent:@"meta.json"] atomically:YES];
    }
}

static void ULCacheTransfer(id transfer, NSString *messageGUID, NSString *chatGUID) {
    if (!transfer || !messageGUID.length) return;
    @synchronized (ULLock()) {
        @try {
            NSString *tguid = ULStr(transfer, @"guid");
            if (!tguid.length) tguid = ULStr(transfer, @"originalGUID");
            if (!tguid.length) return;
            NSString *attDir = ULCacheAttachmentsDir(messageGUID);
            ULEnsureDir(attDir);
            NSDictionary *meta = ULTransferMeta(transfer, messageGUID, chatGUID);
            NSData *metaData = [NSJSONSerialization dataWithJSONObject:meta options:0 error:NULL];
            if (metaData.length) {
                [metaData writeToFile:[attDir stringByAppendingPathComponent:
                                       [NSString stringWithFormat:@"%@.json", ULSafe(tguid, 96)]]
                           atomically:YES];
            }
            NSString *src = ULTransferFilePath(transfer);
            if (!src.length) return;
            NSString *name = ULStr(transfer, @"filename");
            if (!name.length) name = src.lastPathComponent;
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *prefix = [ULSafe(tguid, 96) stringByAppendingString:@"__"];
            NSString *oldPath = nil;
            for (NSString *existing in [fm contentsOfDirectoryAtPath:attDir error:NULL]) {
                if ([existing hasPrefix:prefix]) { oldPath = [attDir stringByAppendingPathComponent:existing]; break; }
            }
            unsigned long long srcSize = [[fm attributesOfItemAtPath:src error:NULL][NSFileSize] unsignedLongLongValue];
            if (oldPath) {
                unsigned long long oldSize = [[fm attributesOfItemAtPath:oldPath error:NULL][NSFileSize] unsignedLongLongValue];
                if (oldSize >= srcSize && oldSize > 0) return; // already cached (complete)
                [fm removeItemAtPath:oldPath error:NULL];   // replace partial/stale copy
            }
            NSString *dst = [attDir stringByAppendingPathComponent:
                             [prefix stringByAppendingString:ULSafe(name, 140)]];
            [fm copyItemAtPath:src toPath:dst error:NULL];
        } @catch (__unused NSException *e) {}
    }
}

static unsigned long long ULDirectorySize(NSString *path) {
    NSFileManager *fm = [NSFileManager defaultManager];
    unsigned long long total = 0;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:path];
    for (NSString *rel in en) {
        (void)rel;
        NSDictionary *a = [en fileAttributes];
        if ([a[NSFileType] isEqual:NSFileTypeRegular]) total += [a[NSFileSize] unsignedLongLongValue];
    }
    return total;
}

static void ULPruneCacheLocked(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *cache = ULCacheDir();
    NSArray *names = [fm contentsOfDirectoryAtPath:cache error:NULL];
    if (!names.count) return;
    NSDate *now = [NSDate date];
    NSMutableArray *live = [NSMutableArray array]; // @[date, path, size]
    for (NSString *name in names) {
        NSString *dir = [cache stringByAppendingPathComponent:name];
        NSDictionary *a = [fm attributesOfItemAtPath:dir error:NULL];
        NSDate *date = a[NSFileModificationDate] ?: a[NSFileCreationDate] ?: [NSDate distantPast];
        if ([now timeIntervalSinceDate:date] > ULCacheTTL) {
            [fm removeItemAtPath:dir error:NULL];
            continue;
        }
        unsigned long long size = ULDirectorySize(dir);
        [live addObject:@[date, dir, @(size)]];
    }
    [live sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        return [(NSDate *)b[0] compare:(NSDate *)a[0]]; // newest first
    }];
    unsigned long long total = 0;
    for (NSArray *e in live) {
        unsigned long long size = [e[2] unsignedLongLongValue];
        if (total + size > ULCacheMaxBytes) {
            [fm removeItemAtPath:e[1] error:NULL];
        } else {
            total += size;
        }
    }
}

static void ULNoteStoreAndMaybePruneLocked(void) {
    static NSUInteger count = 0;
    count++;
    if (count % ULPruneEveryNStores == 0) ULPruneCacheLocked();
}

// MARK: - Attachment promotion

static void ULCopyIntoEventDir(NSString *src, NSString *dst) {
    if (!src.length || !dst.length) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:dst]) {
        [fm removeItemAtPath:dst error:NULL];
    }
    [fm copyItemAtPath:src toPath:dst error:NULL];
}

static NSArray *ULPromoteAttachments(NSString *messageGUID, NSArray *transferGUIDs) {
    NSMutableArray *out = [NSMutableArray array];
    if (!messageGUID.length || !transferGUIDs.count) return out;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *eventDir = [ULAttachDir() stringByAppendingPathComponent:ULSafe(messageGUID, 96)];
    ULEnsureDir(eventDir);
    NSString *cacheAttDir = ULCacheAttachmentsDir(messageGUID);
    NSUInteger ordinal = 0;
    for (id value in transferGUIDs) {
        if (![value isKindOfClass:[NSString class]] || ![(NSString *)value length]) continue;
        NSString *tguid = value;
        ordinal++;
        NSString *cachedFile = nil;
        for (NSString *f in [fm contentsOfDirectoryAtPath:cacheAttDir error:NULL]) {
            if ([f hasPrefix:[ULSafe(tguid, 96) stringByAppendingString:@"__"]]) {
                cachedFile = [cacheAttDir stringByAppendingPathComponent:f];
                break;
            }
        }
        NSMutableDictionary *meta = [NSMutableDictionary dictionary];
        NSString *metaPath = [cacheAttDir stringByAppendingPathComponent:
                              [NSString stringWithFormat:@"%@.json", ULSafe(tguid, 96)]];
        NSData *metaData = [NSData dataWithContentsOfFile:metaPath];
        if (metaData.length) {
            id obj = [NSJSONSerialization JSONObjectWithData:metaData options:0 error:NULL];
            if ([obj isKindOfClass:[NSDictionary class]]) [meta addEntriesFromDictionary:obj];
        }

        NSString *source = @"cache";
        NSString *src = cachedFile;
        if (!src.length) {
            id transfer = ULAttachmentWithGUID(tguid);
            if (transfer) {
                NSDictionary *liveMeta = ULTransferMeta(transfer, messageGUID, nil);
                for (NSString *k in liveMeta) {
                    if (!meta[k]) meta[k] = liveMeta[k];
                }
                src = ULTransferFilePath(transfer);
                source = @"live";
            }
        }

        NSMutableDictionary *rec = [NSMutableDictionary dictionary];
        rec[@"transferGUID"] = tguid;
        NSString *name = meta[@"filename"];
        if (![name isKindOfClass:[NSString class]] || !name.length) name = src.lastPathComponent;
        if (![name isKindOfClass:[NSString class]] || !name.length) name = @"attachment";
        rec[@"filename"] = name;
        rec[@"type"] = meta[@"type"] ?: @"";
        rec[@"isSticker"] = meta[@"isSticker"] ?: @NO;
        rec[@"isAuxImage"] = meta[@"isAuxImage"] ?: @NO;
        rec[@"isAuxVideo"] = meta[@"isAuxVideo"] ?: @NO;

        if (src.length) {
            NSString *dstName = [NSString stringWithFormat:@"%04lu_%@", (unsigned long)ordinal, ULSafe(name, 140)];
            NSString *dst = [eventDir stringByAppendingPathComponent:dstName];
            ULCopyIntoEventDir(src, dst);
            if ([fm fileExistsAtPath:dst]) {
                NSDictionary *da = [fm attributesOfItemAtPath:dst error:NULL];
                rec[@"available"] = @YES;
                rec[@"source"] = source;
                rec[@"savedPath"] = dst;
                rec[@"relativePath"] = [NSString stringWithFormat:@"attachments/%@/%@", ULSafe(messageGUID, 96), dstName];
                rec[@"sizeBytes"] = da[NSFileSize] ?: @0;
            } else {
                rec[@"available"] = @NO;
                rec[@"error"] = @"copy-failed";
            }
        } else {
            rec[@"available"] = @NO;
            rec[@"error"] = @"file-not-found";
        }
        [out addObject:rec];
    }
    return out;
}

// MARK: - Log writing

static void ULAppendData(NSString *path, NSData *data) {
    if (!path.length || !data.length) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:nil attributes:nil];
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:data];
    } @catch (__unused NSException *e) {}
    @finally {
        @try { [fh closeFile]; } @catch (__unused NSException *e) {}
    }
}

static NSString *ULSummaryText(NSDictionary *event) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"\n============================================================\n"];
    [s appendFormat:@"Logged:     %@\n", event[@"loggedAt"] ?: @""];
    [s appendFormat:@"GUID:       %@\n", event[@"guid"] ?: @""];
    [s appendFormat:@"Direction:  %@\n", [event[@"isFromMe"] boolValue] ? @"outgoing (from me)" : @"incoming (to me)"];
    [s appendFormat:@"From:       %@\n", event[@"sender"] ?: @""];
    [s appendFormat:@"Service:    %@\n", event[@"service"] ?: @""];
    [s appendFormat:@"Chat:       %@  (%@)\n", event[@"chatIdentifier"] ?: @"", event[@"chatGUID"] ?: @""];
    [s appendFormat:@"Unsent part: %@   (retracted indexes: %@; editType=%@; via=%@)\n",
        event[@"partIndex"] ?: @"?", event[@"retractedPartIndexes"] ?: @[],
        event[@"editType"] ?: @"?", event[@"detectedVia"] ?: @""];
    [s appendString:@"--- Original text ---\n"];
    NSString *text = event[@"text"];
    [s appendFormat:@"%@\n", ([text isKindOfClass:[NSString class]] && text.length) ? text : @"(no text)"];
    NSArray *atts = event[@"attachments"];
    if ([atts isKindOfClass:[NSArray class]] && atts.count) {
        [s appendFormat:@"--- Attachments (%lu) ---\n", (unsigned long)atts.count];
        for (NSDictionary *a in atts) {
            [s appendFormat:@"- %@  [%@]  %@\n", a[@"filename"] ?: @"?", a[@"transferGUID"] ?: @"?",
                [a[@"available"] boolValue] ? (a[@"savedPath"] ?: @"saved") : (a[@"error"] ?: @"missing")];
        }
    }
    NSString *after = event[@"remainingText"];
    if ([after isKindOfClass:[NSString class]] && after.length &&
        ![after isEqualToString:(text ?: @"")]) {
        [s appendFormat:@"--- Text remaining after unsend ---\n%@\n", after];
    }
    [s appendString:@"============================================================\n"];
    return s;
}

static NSString *ULDetectionKey(NSString *guid, NSArray *retracted, long long partIndex, BOOL fullyRetracted) {
    if (!guid.length) guid = @"unknown";
    if (fullyRetracted) return [guid stringByAppendingString:@"|full"];
    if (retracted.count == 1) return [NSString stringWithFormat:@"%@|%@", guid, retracted[0]];
    if (retracted.count > 1) return [guid stringByAppendingString:@"|full"];
    if (partIndex >= 0) return [NSString stringWithFormat:@"%@|%lld", guid, partIndex];
    return [guid stringByAppendingString:@"|full"];
}

static BOOL ULShouldMarkEventLocked(NSString *key) {
    static NSMutableSet *seen;
    static NSMutableArray *order;
    if (!seen) { seen = [NSMutableSet set]; order = [NSMutableArray array]; }
    if (!key.length || [seen containsObject:key]) return NO;
    [seen addObject:key];
    [order addObject:key];
    if (order.count > 512) {
        NSUInteger drop = order.count - 384;
        for (NSUInteger i = 0; i < drop; i++) [seen removeObject:order[i]];
        [order removeObjectsInRange:NSMakeRange(0, drop)];
    }
    return YES;
}

static void ULLogUnsentEvent(id updated, id previous, long long partIndex, unsigned long long editType,
                             id chat, id store, NSString *detectedVia) {
    @synchronized (ULLock()) {
        @try {
            NSDictionary *cache = nil;
            NSMutableDictionary *orig = previous ? ULSnapshot(previous, nil) : [NSMutableDictionary dictionary];
            NSString *guid = orig[@"guid"];
            if (!guid.length) guid = ULStr(updated, @"guid");
            if (guid.length) {
                cache = ULLoadCacheSnapshot(guid);
                if (cache) {
                    for (NSString *k in cache) {
                        if ([k isEqualToString:@"cachedAtMs"]) continue;
                        id cur = orig[k];
                        BOOL empty = !cur ||
                            ([cur isKindOfClass:[NSString class]] && ![(NSString *)cur length]) ||
                            ([cur isKindOfClass:[NSArray class]] && ![(NSArray *)cur count]);
                        if (empty) orig[k] = cache[k];
                    }
                }
            }
            if (!orig[@"guid"] && guid.length) orig[@"guid"] = guid;
            if (![orig[@"text"] isKindOfClass:[NSString class]]) orig[@"text"] = @"";
            if (![orig[@"fileTransferGUIDs"] isKindOfClass:[NSArray class]]) orig[@"fileTransferGUIDs"] = @[];
            ULAddChatFields(orig, chat);
            if (!orig[@"chatGUID"] && guid.length && store) {
                SEL sel = sel_registerName("chatForMessageGUID:");
                if ([store respondsToSelector:sel]) {
                    id liveChat = ((id (*)(id, SEL, id))objc_msgSend)(store, sel, guid);
                    ULAddChatFields(orig, liveChat);
                }
            }
            if (!orig[@"chatGUID"] && cache[@"chatGUID"]) orig[@"chatGUID"] = cache[@"chatGUID"];
            if (!orig[@"chatIdentifier"] && cache[@"chatIdentifier"]) orig[@"chatIdentifier"] = cache[@"chatIdentifier"];
            if (!orig[@"chatDisplayName"] && cache[@"chatDisplayName"]) orig[@"chatDisplayName"] = cache[@"chatDisplayName"];

            // Only iMessage supports Unsend. Cache/service may be absent for odd items; allow those.
            NSString *service = orig[@"service"];
            if ([service isKindOfClass:[NSString class]] && service.length &&
                [service caseInsensitiveCompare:@"iMessage"] != NSOrderedSame) {
                return;
            }

            NSDictionary *after = updated ? ULSnapshot(updated, nil) : @{};
            NSArray *retracted = after[@"retractedPartIndexes"];
            if (![retracted isKindOfClass:[NSArray class]]) retracted = @[];
            BOOL fully = [after[@"isFullyRetracted"] boolValue];
            BOOL hasContent = ([(NSString *)orig[@"text"] length] > 0) ||
                              ([(NSArray *)orig[@"fileTransferGUIDs"] count] > 0);
            // If the only thing we have is empty text, skip.
            if (!hasContent) return;

            NSString *key = ULDetectionKey(guid, retracted, partIndex, fully);
            if (!ULShouldMarkEventLocked(key)) return;

            NSMutableArray *transferGUIDs = [NSMutableArray array];
            [transferGUIDs addObjectsFromArray:orig[@"fileTransferGUIDs"] ?: @[]];
            if (!transferGUIDs.count && [(NSArray *)after[@"fileTransferGUIDs"] count]) {
                [transferGUIDs addObjectsFromArray:after[@"fileTransferGUIDs"]];
            }
            NSArray *attachments = ULPromoteAttachments(guid, transferGUIDs);

            NSDate *now = [NSDate date];
            NSMutableDictionary *event = [NSMutableDictionary dictionary];
            event[@"version"] = @1;
            event[@"event"] = @"unsent";
            event[@"loggedAt"] = ULISO8601(now);
            event[@"loggedAtMs"] = @((long long)([now timeIntervalSince1970] * 1000.0));
            event[@"detectedVia"] = detectedVia ?: @"";
            event[@"editType"] = @(editType);
            event[@"partIndex"] = @(partIndex);
            event[@"guid"] = guid ?: @"";
            event[@"isFromMe"] = orig[@"isFromMe"] ?: @NO;
            event[@"sender"] = orig[@"sender"] ?: @"";
            event[@"service"] = orig[@"service"] ?: @"";
            event[@"chatGUID"] = orig[@"chatGUID"] ?: @"";
            event[@"chatIdentifier"] = orig[@"chatIdentifier"] ?: @"";
            event[@"chatDisplayName"] = orig[@"chatDisplayName"] ?: @"";
            event[@"text"] = orig[@"text"] ?: @"";
            event[@"remainingText"] = ([after[@"text"] isKindOfClass:[NSString class]] ? after[@"text"] : @"");
            event[@"retractedPartIndexes"] = retracted;
            event[@"isFullyRetracted"] = @(fully);
            event[@"attachments"] = attachments;
            event[@"usedCacheFallback"] = @(previous == nil);
            event[@"original"] = orig;
            event[@"after"] = after;

            NSData *json = [NSJSONSerialization dataWithJSONObject:event options:0 error:NULL];
            if (json.length) {
                NSMutableData *line = [json mutableCopy];
                [line appendBytes:"\n" length:1];
                ULAppendData(ULJSONLPath(), line);
            }
            NSData *summary = [ULSummaryText(event) dataUsingEncoding:NSUTF8StringEncoding];
            ULAppendData(ULTxtPath(), summary);
            NSLog(@"[UnsentLogger] logged unsent guid=%@ via=%@ textLen=%lu attachments=%lu",
                  guid ?: @"?", detectedVia ?: @"?", (unsigned long)[(NSString *)orig[@"text"] length],
                  (unsigned long)attachments.count);
        } @catch (__unused NSException *e) {}
    }
}

static BOOL ULMessageLooksRetracted(id msg) {
    if (!msg) return NO;
    if (ULBool(msg, @"isFullyRetracted")) return YES;
    if (ULIndexArray(msg, @"retractedPartIndexes").count > 0) return YES;
    return NO;
}

static void ULHandleStoredMessage(id store, id message) {
    if (!message) return;
    @synchronized (ULLock()) {
        @try {
            NSString *guid = ULStr(message, @"guid");
            if (!guid.length) return;
            NSString *service = ULStr(message, @"service");
            if (service.length && [service caseInsensitiveCompare:@"iMessage"] != NSOrderedSame) return;

            NSDictionary *cache = ULLoadCacheSnapshot(guid);
            BOOL retracted = ULMessageLooksRetracted(message);
            NSString *newText = ULPlainText(message);
            if (retracted) {
                BOOL hadContent = cache &&
                    (([(NSString *)cache[@"text"] length] > 0) ||
                     ([(NSArray *)cache[@"fileTransferGUIDs"] count] > 0));
                // Fallback when the daemon did not pass through storeEditedMessage.
                if (hadContent) {
                    ULLogUnsentEvent(message, nil, -1, 2, nil, store, @"storeMessage(retracted)");
                }
                return; // never overwrite the original cache with a retracted copy
            }
            NSMutableDictionary *snap = ULSnapshot(message, nil);
            if (cache) {
                // Keep a previously known chat GUID; message snapshots do not carry it.
                if (cache[@"chatGUID"] && !snap[@"chatGUID"]) snap[@"chatGUID"] = cache[@"chatGUID"];
                if (cache[@"chatIdentifier"] && !snap[@"chatIdentifier"]) snap[@"chatIdentifier"] = cache[@"chatIdentifier"];
            }
            // Only cache messages that could be worth recovering.
            if ((newText.length > 0) || ([(NSArray *)snap[@"fileTransferGUIDs"] count] > 0)) {
                ULSaveCacheSnapshotLocked(snap);
                ULNoteStoreAndMaybePruneLocked();
            }
        } @catch (__unused NSException *e) {}
    }
}

// MARK: - Hooks

%hook IMDMessageStore

- (id)storeMessage:(id)message forceReplace:(BOOL)replace modifyError:(BOOL)error modifyFlags:(BOOL)flags flagMask:(unsigned long long)mask updateMessageCache:(BOOL)cache calculateUnreadCount:(BOOL)count reindexMessage:(BOOL)reindex {
    ULHandleStoredMessage(self, message);
    return %orig;
}

- (id)storeMessage:(id)message forceReplace:(BOOL)replace modifyError:(BOOL)error modifyFlags:(BOOL)flags flagMask:(unsigned long long)mask updateMessageCache:(BOOL)cache calculateUnreadCount:(BOOL)count {
    ULHandleStoredMessage(self, message);
    return %orig;
}

- (id)storeMessage:(id)message forceReplace:(BOOL)replace modifyError:(BOOL)error modifyFlags:(BOOL)flags flagMask:(unsigned long long)mask {
    ULHandleStoredMessage(self, message);
    return %orig;
}

- (id)storeEditedMessage:(id)message editedPartIndex:(long long)index editType:(unsigned long long)type previousMessage:(id)previousMessage chat:(id)chat updatedAssociatedMessageItems:(id *)items {
    @try {
        BOOL retracted = (type == 2) || ULMessageLooksRetracted(message);
        if (!retracted && previousMessage) {
            NSString *before = ULPlainText(previousMessage);
            NSString *after = ULPlainText(message);
            if (before.length > 0 && after.length == 0 && ULProp(message, @"dateEdited")) retracted = YES;
        }
        if (retracted) {
            ULLogUnsentEvent(message, previousMessage, index, type, chat, nil, @"storeEditedMessage");
        }
    } @catch (__unused NSException *e) {}
    return %orig;
}

%end

%hook IMDAttachmentStore

- (BOOL)storeAttachment:(id)attachment associateWithMessageWithGUID:(id)messageGUID chatGUID:(id)chatGUID storeAtExternalLocation:(BOOL)location {
    BOOL ok = %orig;
    if (ok) ULCacheTransfer(attachment, messageGUID, chatGUID);
    return ok;
}

- (BOOL)storeAttachment:(id)attachment associateWithMessageWithGUID:(id)messageGUID {
    BOOL ok = %orig;
    if (ok) ULCacheTransfer(attachment, messageGUID, nil);
    return ok;
}

- (BOOL)updateAttachment:(id)attachment {
    BOOL ok = %orig;
    if (ok) {
        NSString *messageGUID = ULStr(attachment, @"messageGUID");
        ULCacheTransfer(attachment, messageGUID, nil);
    }
    return ok;
}

- (BOOL)updateAttachment:(id)attachment chatGUID:(id)chatGUID storeAtExternalPath:(BOOL)path {
    BOOL ok = %orig;
    if (ok) {
        NSString *messageGUID = ULStr(attachment, @"messageGUID");
        ULCacheTransfer(attachment, messageGUID, chatGUID);
    }
    return ok;
}

%end

__attribute__((constructor)) static void ULInit(void) {
    @autoreleasepool {
        ULEnsureDir(ULBaseDir);
        ULEnsureDir(ULCacheDir());
        ULEnsureDir(ULAttachDir());
        @synchronized (ULLock()) {
            ULPruneCacheLocked();
        }
        NSLog(@"[UnsentLogger] loaded in imagent; log dir=%@", ULBaseDir);
    }
}

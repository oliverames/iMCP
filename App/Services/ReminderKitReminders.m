// Reminder actions: tags, links, flags, subtasks, Recently Deleted, and restore.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
//
// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec.
// See THIRD-PARTY-NOTICES.md. They are the parameters of Reminders' Recently Deleted query
// (the account, 30 days, no prefetch, completed reminders counted) and the shape of its answer.
#import "ReminderKitBridgeInternal.h"
#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>

#pragma mark - Reminder metadata actions

static NSString *cleanTag(NSString *raw) {
    NSString *t = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([t hasPrefix:@"#"]) t = [t substringFromIndex:1];
    return t;
}

static NSSet *lowerSet(NSArray *a) {
    NSMutableSet *s = [NSMutableSet set];
    for (NSString *x in a) [s addObject:[x lowercaseString]];
    return s;
}

NSDictionary *rkActionTags(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    NSArray *want = args[@"tags"] ?: @[];
    id reminder = rkFetchReminder(args[@"id"]);
    NSArray *before = rkTagNames(reminder);
    NSSet *beforeSet = lowerSet(before);
    NSMutableArray *wantClean = [NSMutableArray array];
    for (NSString *t in want) [wantClean addObject:cleanTag(t)];
    NSSet *wantSet = lowerSet(wantClean);

    id save = rkNewSave();
    id change = [save updateReminder:reminder];
    id ctx = [change hashtagContext];
    NEED(ctx, addHashtagWithType:name:);
    NEED(ctx, hashtags);
    NEED(ctx, removeHashtag:);
    NEED(ctx, removeAllHashtags);
    if ([mode isEqualToString:@"clear"]) {
        [ctx removeAllHashtags];
    } else {
        if ([mode isEqualToString:@"add"] || [mode isEqualToString:@"set"]) {
            NSMutableSet *added = [NSMutableSet set];
            for (NSString *t in wantClean) {
                NSString *key = [t lowercaseString];
                if ([beforeSet containsObject:key] || [added containsObject:key]) continue;
                [added addObject:key];
                [ctx addHashtagWithType:1 name:t];
            }
        }
        if ([mode isEqualToString:@"set"] || [mode isEqualToString:@"remove"]) {
            for (id h in [ctx hashtags] ?: @[]) {
                NSString *n = rkSafeValue(h, @"name");
                BOOL listed = [wantSet containsObject:[n lowercaseString]];
                if (([mode isEqualToString:@"remove"] && listed) || ([mode isEqualToString:@"set"] && !listed)) [ctx removeHashtag:h];
            }
        }
    }
    rkCommit(save);

    NSArray *after = rkTagNames(rkFetchReminder(args[@"id"]));
    NSSet *afterSet = lowerSet(after);
    BOOL verified;
    if ([mode isEqualToString:@"clear"]) verified = afterSet.count == 0;
    else if ([mode isEqualToString:@"set"]) verified = [afterSet isEqualToSet:wantSet];
    else if ([mode isEqualToString:@"add"]) verified = [wantSet isSubsetOfSet:afterSet];
    else {
        NSMutableSet *left = [wantSet mutableCopy];
        [left intersectSet:afterSet];
        verified = left.count == 0;
    }
    return @{ @"id" : args[@"id"], @"tagsBefore" : before, @"tags" : after, @"verified" : @(verified) };
}

NSDictionary *rkActionLinkAdd(NSDictionary *args) {
    NSString *urlText = args[@"url"];
    NSURL *url = [NSURL URLWithString:urlText];
    if (!url) rkFail(@"invalid_arguments", @"url is not a valid URL.");
    id reminder = rkFetchReminder(args[@"id"]);
    NSArray *before = rkLinkURLs(reminder);
    id save = rkNewSave();
    id change = [save updateReminder:reminder];
    id ctx = [change attachmentContext];
    NEED(ctx, addURLAttachmentWithURL:);
    [ctx addURLAttachmentWithURL:url];
    rkCommit(save);
    NSArray *after = rkLinkURLs(rkFetchReminder(args[@"id"]));
    BOOL verified = NO;
    for (NSString *u in after) if ([u isEqualToString:url.absoluteString]) verified = YES;
    return @{ @"id" : args[@"id"], @"linksBefore" : before, @"links" : after, @"verified" : @(verified) };
}

NSDictionary *rkActionFlags(NSDictionary *args) {
    id reminder = rkFetchReminder(args[@"id"]);
    id save = rkNewSave();
    id change = [save updateReminder:reminder];
    NSNumber *flagged = args[@"flagged"], *urgent = args[@"urgent"];
    if ([flagged isKindOfClass:[NSNumber class]]) {
        id ctx = [change flaggedContext];
        NEED(ctx, setFlagged:);
        [ctx setFlagged:[flagged boolValue] ? 1 : 0];
    }
    if ([urgent isKindOfClass:[NSNumber class]]) {
        id ctx = [change urgentAlarmContext];
        NEED(ctx, setIsUrgentStateEnabledForCurrentUser:);
        [ctx setIsUrgentStateEnabledForCurrentUser:[urgent boolValue]];
    }
    rkCommit(save);
    id after = rkFetchReminder(args[@"id"]);
    BOOL ok = YES;
    if ([flagged isKindOfClass:[NSNumber class]]) ok = ok && (rkIsFlagged(after) == [flagged boolValue]);
    if ([urgent isKindOfClass:[NSNumber class]]) ok = ok && (rkIsUrgent(after) == [urgent boolValue]);
    return @{ @"id" : args[@"id"], @"flagged" : @(rkIsFlagged(after)), @"urgent" : @(rkIsUrgent(after)), @"verified" : @(ok) };
}

#pragma mark - Assignment, early reminders, messaging contacts, and attachments

static NSString *assignmentShareeName(id sharee) {
    id v = rkSafeValue(sharee, @"displayName");
    if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *key in @[ @"firstName", @"lastName" ]) {
        id part = rkSafeValue(sharee, key);
        if ([part isKindOfClass:[NSString class]] && [part length]) [parts addObject:part];
    }
    if (parts.count) return [parts componentsJoinedByString:@" "];
    id address = rkSafeValue(sharee, @"address");
    return [address isKindOfClass:[NSString class]] ? address : @"";
}

static NSString *assignmentShareeID(id sharee) {
    if (!sharee || ![sharee respondsToSelector:@selector(remObjectID)]) return nil;
    @try { return rkUuidString([sharee remObjectID]); } @catch (NSException *ex) { return nil; }
}

static NSString *assignmentShareeAddress(id sharee) {
    id v = rkSafeValue(sharee, @"address");
    return [v isKindOfClass:[NSString class]] && [v length] ? v : nil;
}

id rkAssignmentShareeFor(NSDictionary *args, id reminder, id *ownerOut) {
    NSString *shareeID = [args[@"sharee_id"] isKindOfClass:[NSString class]] ? args[@"sharee_id"] : nil;
    NSString *address = [args[@"address"] isKindOfClass:[NSString class]] ? args[@"address"] : nil;
    NSString *name = [args[@"name"] isKindOfClass:[NSString class]] ? args[@"name"] : nil;
    NSString *descriptor = shareeID ?: address ?: name ?: @"";
    id store = rkTheStore();
    NEED(store, fetchListWithObjectID:error:);
    NSString *lid = rkListIDOfReminder(reminder);
    id list = lid ? [store fetchListWithObjectID:rkObjectIDFor(@"REMList", lid) error:nil] : nil;
    if (!list) rkFail(@"not_found", [NSString stringWithFormat:@"No one matching '%@' shares this list. reminders_sharees lists the people.", descriptor]);
    NEED(list, shareeContext);
    id ctx = [list shareeContext];
    NEED(ctx, sharees);
    NEED(ctx, sharedOwner);
    id owner = [ctx sharedOwner];
    if (ownerOut) *ownerOut = owner;
    NSArray *sharees = [ctx sharees] ?: @[];
    if (shareeID.length) {
        for (id s in sharees) {
            NSString *sid = assignmentShareeID(s);
            if (sid && [sid caseInsensitiveCompare:shareeID] == NSOrderedSame) return s;
        }
        rkFail(@"not_found", [NSString stringWithFormat:@"No one matching '%@' shares this list. reminders_sharees lists the people.", descriptor]);
    }
    if (address.length) {
        for (id s in sharees) {
            NSString *stored = assignmentShareeAddress(s);
            if (!stored) continue;
            if ([stored caseInsensitiveCompare:address] == NSOrderedSame) return s;
            NSRange colon = [stored rangeOfString:@":"];
            NSString *suffix = colon.location != NSNotFound ? [stored substringFromIndex:colon.location + 1] : stored;
            if ([suffix caseInsensitiveCompare:address] == NSOrderedSame) return s;
        }
        rkFail(@"not_found", [NSString stringWithFormat:@"No one matching '%@' shares this list. reminders_sharees lists the people.", descriptor]);
    }
    if (name.length) {
        if ([name caseInsensitiveCompare:@"me"] == NSOrderedSame) {
            for (id s in sharees) {
                id current = rkSafeValue(s, @"isCurrentUser");
                if ([current respondsToSelector:@selector(boolValue)] && [current boolValue]) return s;
            }
            if (owner) return owner;
            rkFail(@"not_found", [NSString stringWithFormat:@"No one matching '%@' shares this list. reminders_sharees lists the people.", descriptor]);
        }
        NSMutableArray *exact = [NSMutableArray array];
        NSMutableArray *partial = [NSMutableArray array];
        for (id s in sharees) {
            NSString *display = assignmentShareeName(s);
            if ([display caseInsensitiveCompare:name] == NSOrderedSame) [exact addObject:s];
            else if ([display rangeOfString:name options:NSCaseInsensitiveSearch].location != NSNotFound) [partial addObject:s];
        }
        NSArray *matches = exact.count ? exact : partial;
        if (matches.count == 1) return matches[0];
        if (matches.count > 1) {
            NSMutableArray *names = [NSMutableArray array];
            for (id m in matches) {
                NSString *n = assignmentShareeName(m);
                [names addObject:[n length] ? n : (assignmentShareeAddress(m) ?: @"")];
            }
            rkFail(@"ambiguous", [NSString stringWithFormat:@"More than one person matching '%@' shares this list: %@. Pass sharee_id.", name, [names componentsJoinedByString:@", "]]);
        }
        rkFail(@"not_found", [NSString stringWithFormat:@"No one matching '%@' shares this list. reminders_sharees lists the people.", descriptor]);
    }
    rkFail(@"invalid_arguments", @"Pass sharee_id, address, or name to assign the reminder.");
    return nil;
}

id rkShareeObjectID(id sharee) {
    Class cls = rkCls(@"REMObjectID");
    NEED(cls, objectIDWithURL:);
    NSURL *url = [NSURL URLWithString:[@"x-apple-reminderkit://REMCDSharee/" stringByAppendingString:rkIdOf(sharee)]];
    id oid = [cls objectIDWithURL:url];
    if (!oid) rkFail(@"reminderkit_changed", @"Could not build a ReminderKit sharee identifier.");
    return oid;
}

NSDictionary *rkActionAssignment(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    BOOL isSet = [mode isEqualToString:@"set"];
    if (!isSet && ![mode isEqualToString:@"clear"]) rkFail(@"invalid_arguments", @"mode must be set or clear.");
    id reminder = rkFetchReminder(args[@"id"]);
    id sharee = nil;
    id owner = nil;
    id assigneeOID = nil;
    id originatorOID = nil;
    if (isSet) {
        sharee = rkAssignmentShareeFor(args, reminder, &owner);
        if (!owner) rkFail(@"not_found", @"The list's owner could not be found, so the reminder cannot be assigned.");
        assigneeOID = rkShareeObjectID(sharee);
        originatorOID = rkShareeObjectID(owner);
    }
    id save = rkNewSave();
    id change = [save updateReminder:reminder];
    id ctx = [change assignmentContext];
    NEED(ctx, removeAllAssignments);
    [ctx removeAllAssignments];
    if (isSet) {
        NEED(ctx, addAssignmentWithAssigneeID:originatorID:status:);
        [ctx addAssignmentWithAssigneeID:assigneeOID originatorID:originatorOID status:1];
    }
    rkCommit(save);
    NSDictionary *assignment = rkAssignmentOf(rkFetchReminder(args[@"id"]));
    BOOL verified;
    if (isSet) {
        NSString *wantID = rkIdOf(sharee);
        NSString *gotID = [assignment[@"assignee"] isKindOfClass:[NSDictionary class]] ? assignment[@"assignee"][@"id"] : nil;
        verified = gotID && [gotID caseInsensitiveCompare:wantID] == NSOrderedSame;
    } else {
        verified = assignment == nil;
    }
    return @{ @"id" : args[@"id"], @"assignment" : assignment ?: [NSNull null], @"verified" : @(verified) };
}

/// Sets or clears the early reminder on a reminder change item already in a save request.
void rkApplyEarlyAlert(id change, id reminder, BOOL isSet, NSInteger unit, NSInteger count) {
    if (isSet) {
        id due = rkSafeValue(reminder, @"dueDateComponents") ?: rkSafeValue(reminder, @"dueDate");
        if (!due) rkFail(@"early_reminder_requires_due_date", @"An early reminder needs a due date.");
    }
    id ctx = [change dueDateDeltaAlertContext];
    // Explicitly remove existing alert UUIDs before removeAllFetchedDueDateDeltaAlerts,
    // matching remctl-private.m:2677-2690.
    if ([ctx respondsToSelector:@selector(removeDueDateDeltaAlertsWithIdentifiers:)]) {
        id rCtx = [reminder respondsToSelector:@selector(dueDateDeltaAlertContext)] ? [reminder dueDateDeltaAlertContext] : nil;
        id raw = rCtx ? (rkSafeValue(rCtx, @"dueDateDeltaAlerts") ?: rkSafeValue(rCtx, @"fetchedDueDateDeltaAlerts") ?: rkSafeValue(rCtx, @"alerts")) : nil;
        NSArray *alerts = [raw isKindOfClass:[NSArray class]] ? raw : ([raw isKindOfClass:[NSDictionary class]] ? [raw allValues] : @[]);
        NSMutableArray *uuids = [NSMutableArray array];
        for (id item in alerts) {
            id rawID = rkSafeValue(item, @"identifier") ?: rkSafeValue(item, @"uuid");
            if (!rawID && [item respondsToSelector:@selector(remObjectID)]) {
                id oid = [item remObjectID];
                if ([oid respondsToSelector:@selector(uuid)]) rawID = [oid uuid];
            }
            if ([rawID isKindOfClass:[NSUUID class]]) {
                [uuids addObject:rawID];
            } else if ([rawID isKindOfClass:[NSString class]]) {
                NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:(NSString *)rawID];
                if (uuid) [uuids addObject:uuid];
            }
        }
        if (uuids.count) {
            [ctx removeDueDateDeltaAlertsWithIdentifiers:uuids];
        }
    }
    NEED(ctx, removeAllFetchedDueDateDeltaAlerts);
    [ctx removeAllFetchedDueDateDeltaAlerts];
    if (isSet) {
        Class cls = rkCls(@"REMDueDateDeltaInterval");
        id interval = [cls alloc];
        NEED(interval, initWithUnit:count:);
        interval = [interval initWithUnit:unit count:count];
        if (!interval) rkFail(@"reminderkit_changed", @"Could not create an early reminder interval.");
        NEED(ctx, addDueDateDeltaAlertWithDueDateDelta:);
        [ctx addDueDateDeltaAlertWithDueDateDelta:interval];
    }
}

NSDictionary *rkActionEarlyAlert(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    BOOL isSet = [mode isEqualToString:@"set"];
    if (!isSet && ![mode isEqualToString:@"clear"]) rkFail(@"invalid_arguments", @"mode must be set or clear.");
    id reminder = rkFetchReminder(args[@"id"]);
    NSInteger unit = [args[@"unit"] integerValue];
    NSInteger count = [args[@"count"] integerValue];
    id save = rkNewSave();
    id change = [save updateReminder:reminder];
    rkApplyEarlyAlert(change, reminder, isSet, unit, count);
    rkCommit(save);
    NSArray *early = rkEarlyRemindersOf(rkFetchReminder(args[@"id"]));
    BOOL verified = NO;
    if (isSet) {
        if (early.count) {
            NSDictionary *first = early[0];
            verified = [first[@"unitCode"] respondsToSelector:@selector(intValue)] && [first[@"count"] respondsToSelector:@selector(intValue)]
                && [first[@"unitCode"] intValue] == unit && [first[@"count"] intValue] == count;
        }
    } else {
        verified = early.count == 0;
    }
    return @{ @"id" : args[@"id"], @"earlyReminders" : early, @"verified" : @(verified) };
}

NSArray *rkStringValuesOf(id value) {
    NSMutableArray *out = [NSMutableArray array];
    if ([value isKindOfClass:[NSArray class]]) {
        for (id v in value) if ([v isKindOfClass:[NSString class]]) [out addObject:v];
    }
    return out;
}

/// Sets the messaging contact on a reminder change item already in a save request; no handles clears it.
void rkApplyMessagingContact(id change, NSArray *phones, NSArray *emails) {
    id handles = nil;
    if (phones.count || emails.count) {
        Class cls = rkCls(@"REMContactRepresentation");
        handles = [cls alloc];
        NEED(handles, initWithPhones:emails:);
        handles = [handles initWithPhones:phones emails:emails];
        if (!handles) rkFail(@"reminderkit_changed", @"Could not create messaging contact handles.");
    }
    NEED(change, setContactHandles:);
    [change setContactHandles:handles];
}

NSDictionary *rkActionMessagingContact(NSDictionary *args) {
    id reminder = rkFetchReminder(args[@"id"]);
    NSArray *phones = rkStringValuesOf(args[@"phones"]);
    NSArray *emails = rkStringValuesOf(args[@"emails"]);
    id save = rkNewSave();
    id change = [save updateReminder:reminder];
    rkApplyMessagingContact(change, phones, emails);
    rkCommit(save);
    NSDictionary *contact = rkMessagingContactOf(rkFetchReminder(args[@"id"]));
    NSMutableSet *wantEmails = [NSMutableSet set];
    for (NSString *e in emails) [wantEmails addObject:[e lowercaseString]];
    NSMutableSet *gotEmails = [NSMutableSet set];
    for (NSString *e in [contact[@"emails"] isKindOfClass:[NSArray class]] ? contact[@"emails"] : @[]) [gotEmails addObject:[e lowercaseString]];
    BOOL verified = [[NSSet setWithArray:phones] isEqualToSet:[NSSet setWithArray:[contact[@"phones"] isKindOfClass:[NSArray class]] ? contact[@"phones"] : @[]]]
        && [wantEmails isEqualToSet:gotEmails];
    return @{ @"id" : args[@"id"], @"messagingContact" : contact ?: [NSNull null], @"verified" : @(verified) };
}

NSDictionary *rkActionAttachmentsList(NSDictionary *args) {
    id reminder = rkFetchReminder(args[@"id"]);
    return @{ @"id" : args[@"id"], @"attachments" : rkAttachmentsOf(reminder) };
}

static NSString *mimeTypeForFilename(NSString *filename) {
    NSString *ext = [[filename pathExtension] lowercaseString];
    if ([ext isEqualToString:@"png"]) return @"image/png";
    if ([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"]) return @"image/jpeg";
    if ([ext isEqualToString:@"heic"]) return @"image/heic";
    if ([ext isEqualToString:@"webp"]) return @"image/webp";
    return @"application/octet-stream";
}

NSDictionary *rkActionAttachmentAdd(NSDictionary *args) {
    id reminder = rkFetchReminder(args[@"id"]);
    NSString *base64 = [args[@"dataBase64"] isKindOfClass:[NSString class]] ? args[@"dataBase64"] : @"";
    NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    if (!data) rkFail(@"invalid_image_data", @"data is not valid base64.");
    if (data.length == 0 || data.length > 8 * 1024 * 1024) rkFail(@"image_too_large", @"That image is empty or larger than 8 MB.");
    NSString *filename = [args[@"filename"] isKindOfClass:[NSString class]] ? args[@"filename"] : @"";
    NSSet<NSString *> *allowedExts = [NSSet setWithObjects:@"png", @"jpg", @"jpeg", @"heic", @"heif", @"webp", @"gif", @"tiff", @"tif", @"bmp", nil];
    NSString *ext = @"";
    NSRange dot = [filename rangeOfString:@"." options:NSBackwardsSearch];
    if (dot.location != NSNotFound && dot.location + 1 < filename.length) {
        NSString *candidate = [[filename substringFromIndex:dot.location + 1] lowercaseString];
        if ([allowedExts containsObject:candidate]) ext = candidate;
    }
    NSString *tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    if (![[NSFileManager defaultManager] createDirectoryAtPath:tempDir withIntermediateDirectories:YES attributes:nil error:nil]) {
        rkFail(@"attachment_failed", @"That image could not be written to a temporary file.");
    }
    NSString *tempName = ext.length ? [@"image." stringByAppendingString:ext] : @"image";
    NSString *tempPath = [tempDir stringByAppendingPathComponent:tempName];
    NSInteger beforeCount = rkAttachmentsOf(reminder).count;
    @try {
        if (![data writeToFile:tempPath atomically:YES]) rkFail(@"attachment_failed", @"That image could not be written to a temporary file.");
        NSURL *url = [NSURL fileURLWithPath:tempPath];
        NSUInteger pixelWidth = 0;
        NSUInteger pixelHeight = 0;
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (source) {
            CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
            if (props) {
                NSNumber *w = CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
                NSNumber *h = CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
                NSNumber *orientation = CFDictionaryGetValue(props, kCGImagePropertyOrientation);
                if ([w isKindOfClass:[NSNumber class]] && [h isKindOfClass:[NSNumber class]]) {
                    pixelWidth = (NSUInteger)w.unsignedLongLongValue;
                    pixelHeight = (NSUInteger)h.unsignedLongLongValue;
                    if ([orientation isKindOfClass:[NSNumber class]] && orientation.integerValue >= 5 && orientation.integerValue <= 8) {
                        NSUInteger tmp = pixelWidth;
                        pixelWidth = pixelHeight;
                        pixelHeight = tmp;
                    }
                }
                CFRelease(props);
            }
            CFRelease(source);
        }
        if (pixelWidth == 0 || pixelHeight == 0) {
            NSImage *image = [[NSImage alloc] initWithContentsOfURL:url];
            for (NSImageRep *rep in image.representations) {
                if (rep.pixelsWide > 0 && rep.pixelsHigh > 0) {
                    pixelWidth = (NSUInteger)rep.pixelsWide;
                    pixelHeight = (NSUInteger)rep.pixelsHigh;
                    break;
                }
            }
            if ((pixelWidth == 0 || pixelHeight == 0) && image && image.size.width > 0 && image.size.height > 0) {
                pixelWidth = (NSUInteger)lrint(image.size.width);
                pixelHeight = (NSUInteger)lrint(image.size.height);
            }
        }
        if (pixelWidth == 0 || pixelHeight == 0) {
            rkFail(@"invalid_image", @"That data is not a readable image.");
        }
        id save = rkNewSave();
        id change = [save updateReminder:reminder];
        id ctx = [change attachmentContext];
        NEED(ctx, addImageAttachmentWithURL:width:height:error:);
        NSError *e = nil;
        id attachment = [ctx addImageAttachmentWithURL:url width:pixelWidth height:pixelHeight error:&e];
        if (!attachment || e) {
            rkFail(@"attachment_failed", [NSString stringWithFormat:@"That image could not be attached: %@", rkErrText(e)]);
        }
        rkCommit(save);
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:tempDir error:nil];
    }
    NSArray *attachments = rkAttachmentsOf(rkFetchReminder(args[@"id"]));
    // ReminderKit may store the image under the temporary file's name, so a new attachment is the proof.
    BOOL verified = NO;
    for (NSDictionary *a in attachments) {
        id name = a[@"filename"];
        if ([name isKindOfClass:[NSString class]] && [name caseInsensitiveCompare:filename] == NSOrderedSame) verified = YES;
    }
    verified = verified || attachments.count > beforeCount;
    return @{ @"id" : args[@"id"], @"filename" : filename, @"attachments" : attachments, @"verified" : @(verified) };
}

NSDictionary *rkActionAttachmentData(NSDictionary *args) {
    id reminder = rkFetchReminder(args[@"id"]);
    NSArray *items = rkAttachmentItems(reminder);
    NSInteger index = [args[@"index"] integerValue];
    if (index < 0 || index >= (NSInteger)items.count) rkFail(@"invalid_index", [NSString stringWithFormat:@"There is no attachment at index %ld.", (long)index]);
    NSDictionary *pair = items[index];
    NSDictionary *info = pair[@"info"];
    NSURL *url = [pair[@"url"] isKindOfClass:[NSURL class]] ? pair[@"url"] : nil;
    if (!url || ![[NSFileManager defaultManager] isReadableFileAtPath:url.path]) rkFail(@"attachment_unavailable", @"That attachment's file isn't on this Mac yet.");
    NSNumber *fileSize = nil;
    if ([url getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil] && fileSize != nil && fileSize.unsignedLongLongValue > 8ULL * 1024ULL * 1024ULL) {
        rkFail(@"attachment_too_large", @"That attachment is larger than 8 MB.");
    }
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (!data) rkFail(@"attachment_unavailable", @"That attachment's file isn't on this Mac yet.");
    if (data.length > 8 * 1024 * 1024) rkFail(@"attachment_too_large", @"That attachment is larger than 8 MB.");
    NSString *filename = [info[@"filename"] isKindOfClass:[NSString class]] ? info[@"filename"] : url.lastPathComponent;
    return @{ @"filename" : filename ?: @"", @"mimeType" : mimeTypeForFilename(filename ?: @""), @"dataBase64" : [data base64EncodedStringWithOptions:0], @"bytes" : @(data.length) };
}

#pragma mark - Subtasks

static BOOL hasSubtasks(id reminder) {
    id store = rkTheStore();
    if (![store respondsToSelector:@selector(fetchRemindersWithParentReminderIDs:error:)]) return NO;
    id subs = [store fetchRemindersWithParentReminderIDs:@[ [reminder remObjectID] ] error:nil];
    for (id s in ([subs isKindOfClass:[NSDictionary class]] ? [subs allValues] : subs) ?: @[]) {
        if ([s isKindOfClass:[NSArray class]]) {
            if ([s count] > 0) return YES;
        } else if (s) {
            return YES;
        }
    }
    return NO;
}

NSDictionary *rkActionSubtasks(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    id store = rkTheStore();
    if ([mode isEqualToString:@"create"]) {
        id parent = rkFetchReminder(args[@"parent_id"]);
        if (rkParentIDOf(parent)) rkFail(@"invalid_target", @"The parent is itself a subtask. Reminders allows one level of subtasks.");
        id save = rkNewSave();
        id pc = [save updateReminder:parent];
        id ctx = [pc subtaskContext];
        NEED(ctx, addReminderChangeItem:);
        id sub = [save addReminderWithTitle:args[@"title"] toReminderSubtaskContextChangeItem:ctx];
        if (!sub) rkFail(@"reminderkit_changed", @"addReminderWithTitle returned nil");
        NSString *newID = rkUuidString([sub remObjectID]);
        rkCommit(save);
        id after = rkFetchReminder(newID);
        BOOL verified = [rkParentIDOf(after) isEqualToString:[rkIdOf(parent) uppercaseString]] || [[rkParentIDOf(after) lowercaseString] isEqualToString:[rkIdOf(parent) lowercaseString]];
        return @{ @"id" : newID, @"parentId" : rkIdOf(parent), @"title" : args[@"title"], @"verified" : @(verified) };
    }
    if ([mode isEqualToString:@"list"]) {
        id parent = rkFetchReminder(args[@"parent_id"]);
        NSMutableArray *out = [NSMutableArray array];
        id subs = [store fetchRemindersWithParentReminderIDs:@[ [parent remObjectID] ] error:nil];
        for (id s in ([subs isKindOfClass:[NSDictionary class]] ? [subs allValues] : subs) ?: @[]) {
            if ([s isKindOfClass:[NSArray class]]) { for (id x in s) [out addObject:@{ @"id" : rkIdOf(x), @"title" : rkNameOf(x) }]; }
            else [out addObject:@{ @"id" : rkIdOf(s), @"title" : rkNameOf(s) }];
        }
        return @{ @"parentId" : rkIdOf(parent), @"subtasks" : out };
    }
    // move
    id child = rkFetchReminder(args[@"id"]);
    BOOL topLevel = [args[@"top_level"] boolValue];
    if (hasSubtasks(child)) rkFail(@"invalid_target", @"That reminder has subtasks of its own, and Reminders allows one level.");
    id save = rkNewSave();
    id cc = [save updateReminder:child];
    if (topLevel) {
        if (!rkParentIDOf(child)) return @{ @"id" : args[@"id"], @"parentId" : [NSNull null], @"verified" : @YES, @"note" : @"The reminder was already top level." };
        NEED(cc, removeFromParentReminder);
        NSString *lid = rkListIDOfReminder(child);
        id list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", lid) error:nil];
        if (!list) rkFail(@"not_found", @"The reminder's list could not be fetched.");
        id lc = [save updateList:list];
        NEED(lc, addReminderChangeItem:);
        [cc removeFromParentReminder];
        [lc addReminderChangeItem:cc];
    } else {
        id parent = rkFetchReminder(args[@"parent_id"]);
        if ([rkIdOf(parent) caseInsensitiveCompare:rkIdOf(child)] == NSOrderedSame) rkFail(@"invalid_target", @"A reminder cannot be its own parent.");
        if (rkParentIDOf(parent)) rkFail(@"invalid_target", @"The parent is itself a subtask.");
        if (![rkListIDOfReminder(parent) isEqualToString:rkListIDOfReminder(child)]) rkFail(@"invalid_target", @"The parent must be in the same list.");
        id pc = [save updateReminder:parent];
        id ctx = [pc subtaskContext];
        NEED(ctx, addReminderChangeItem:);
        [ctx addReminderChangeItem:cc];
    }
    rkCommit(save);
    id after = rkFetchReminder(args[@"id"]);
    NSString *p = rkParentIDOf(after);
    BOOL verified = topLevel ? (p == nil) : (p && [p caseInsensitiveCompare:args[@"parent_id"]] == NSOrderedSame);
    return @{ @"id" : args[@"id"], @"parentId" : p ?: [NSNull null], @"verified" : @(verified) };
}

#pragma mark - Recently Deleted and restore

static id fetchIncludingDeleted(NSString *uuidText) {
    id store = rkTheStore();
    NEED(store, fetchReminderIncludingMarkedForDeleteWithObjectID:error:);
    NSError *e = nil;
    return [store fetchReminderIncludingMarkedForDeleteWithObjectID:rkObjectIDFor(@"REMReminder", uuidText) error:&e];
}

/// The list a reminder is in, or came from, as far as ReminderKit can say: its own list, or else
/// its parent's (a subtask is always in its parent's list). A reminder deleted through EventKit no
/// longer records its list (seen live 2026-12-02), so this is nil for it unless its parent still knows.
NSString *rkDeletedReminderListID(id reminder) {
    if (!reminder) return nil;
    NSString *lid = rkListIDOfReminder(reminder);
    if (lid) return lid;
    NSString *parentID = rkParentIDOf(reminder);
    id parent = parentID ? fetchIncludingDeleted(parentID) : nil;
    return parent ? rkListIDOfReminder(parent) : nil;
}

/// The list that ReminderKit records for a reminder, deleted or not. It changes nothing.
/// iMCP uses it to keep reminders in lists that aren't shared out of reach when EventKit can't find them.
NSDictionary *rkActionReminderList(NSDictionary *args) {
    id r = fetchIncludingDeleted(args[@"id"]);
    NSString *lid = rkDeletedReminderListID(r);
    return @{ @"found" : @(r != nil), @"listId" : lid ?: [NSNull null] };
}

/// What one Recently Deleted query collects as it walks the subtask tree.
@interface IMCPDeletedWalk : NSObject
@property (nonatomic, strong) NSMutableArray *rows;
@property (nonatomic, strong) NSMutableDictionary *listNames;
@property (nonatomic, strong) NSMutableSet *liveLists;
@property (nonatomic, strong) NSISO8601DateFormatter *iso;
@property (nonatomic) BOOL truncated;
@end

@implementation IMCPDeletedWalk
@end

static const NSUInteger rkMaxDeletedRows = 2000;

/// Adds a row for each reminder at this level of the query's answer, then for its subtasks.
/// A subtask whose own list ReminderKit doesn't record takes its parent's.
static void walkDeleted(IMCPDeletedWalk *walk, NSArray *level, NSString *parentID, NSString *parentListID, NSInteger depth) {
    if (depth > 32) rkFail(@"reminderkit_changed", @"Recently Deleted came back nested deeper than Reminders allows.");
    id store = rkTheStore();
    for (id item in level) {
        if (walk.rows.count >= rkMaxDeletedRows) {
            walk.truncated = YES;
            return;
        }
        id objectID = [item isKindOfClass:[NSDictionary class]] ? item[@"objectID"] : nil;
        id uuid = [objectID isKindOfClass:[NSDictionary class]] ? objectID[@"uuid"] : nil;
        NSUUID *parsed = [uuid isKindOfClass:[NSString class]] ? [[NSUUID alloc] initWithUUIDString:uuid] : nil;
        if (!parsed) rkFail(@"reminderkit_changed", @"Recently Deleted came back without a reminder id. Apple may have changed the private API.");
        NSString *rid = parsed.UUIDString;
        id r = fetchIncludingDeleted(rid);
        NSString *listID = (r ? rkDeletedReminderListID(r) : nil) ?: parentListID;
        NSMutableDictionary *row = [NSMutableDictionary dictionary];
        row[@"id"] = rid;
        row[@"deepLink"] = rkReminderDeepLink(rid);
        row[@"title"] = r ? rkNameOf(r) : @"";
        row[@"parentId"] = parentID ?: (r ? rkParentIDOf(r) : nil) ?: [NSNull null];
        row[@"listId"] = listID ?: [NSNull null];
        id done = item[@"isCompleted"];
        if ([done respondsToSelector:@selector(boolValue)]) row[@"completed"] = @([done boolValue]);
        id modified = r ? rkSafeValue(r, @"lastModifiedDate") : nil;
        row[@"lastModified"] = [modified isKindOfClass:[NSDate class]] ? [walk.iso stringFromDate:modified] : [NSNull null];
        row[@"listName"] = [NSNull null];
        if (listID) {
            if (!walk.listNames[listID]) {
                id listOID = rkObjectIDFor(@"REMList", listID);
                id list = [store respondsToSelector:@selector(fetchListIncludingMarkedForDeleteWithObjectID:error:)]
                    ? [store fetchListIncludingMarkedForDeleteWithObjectID:listOID error:nil]
                    : nil;
                walk.listNames[listID] = list ? rkNameOf(list) : @"";
                if ([store fetchListWithObjectID:listOID error:nil]) [walk.liveLists addObject:listID];
            }
            if ([walk.listNames[listID] length]) row[@"listName"] = walk.listNames[listID];
            row[@"listDeleted"] = @(![walk.liveLists containsObject:listID]);
        }
        if (!r) row[@"note"] = @"ReminderKit listed this reminder but could not read it.";
        [walk.rows addObject:row];
        id subtasks = item[@"subtasks"];
        if ([subtasks isKindOfClass:[NSArray class]] && [subtasks count]) walkDeleted(walk, subtasks, rid, listID, depth + 1);
    }
}

/// Reminders in Recently Deleted, in every account that has it, deleted within the last 30 days.
/// Each row has the reminder's id, title, whether it was completed, its parent (for a subtask), the list it
/// came from when ReminderKit still knows it, and when it was last changed, which for a deleted reminder is
/// usually when it was deleted (ReminderKit keeps no separate deletion date).
///
/// It runs Reminders' own Recently Deleted query (REMRemindersListDataView_RecentlyDeletedInvocation through
/// -[REMStore resultFromPerformingSwiftInvocation:parametersData:storages:error:]), which answers with object ids
/// and the subtask tree, then reads each reminder with fetchReminderIncludingMarkedForDeleteWithObjectID:.
/// The query's parameters (account, 30 days, no prefetch, completed counted) follow RemCTL's.
static NSArray *recentlyDeletedItemsForAccount(id store, id account) {
    NEED(store, resultFromPerformingSwiftInvocation:parametersData:storages:error:);
    Class invocationClass = rkCls(@"REMRemindersListDataView_RecentlyDeletedInvocation");
    id oid = [account remObjectID];
    NEED(oid, entityName);
    NSDictionary *params = @{
        @"accountID" : @{ @"uuid" : [[oid uuid] UUIDString], @"entityName" : [oid entityName] },
        @"deletedAfterDate" : [NSDate dateWithTimeIntervalSinceNow:-30 * 24 * 60 * 60],
        @"remindersPrefetch" : @{ @"base" : @"none" },
        @"countCompleted" : @YES,
    };
    NSError *e = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:params format:NSPropertyListBinaryFormat_v1_0 options:0 error:&e];
    if (!data) rkFail(@"read_failed", [@"The Recently Deleted query could not be built: " stringByAppendingString:rkErrText(e)]);
    id invocation = [invocationClass alloc];
    NEED(invocation, initWithFetchResultTokenToDiffAgainst:);
    invocation = [invocation initWithFetchResultTokenToDiffAgainst:nil];
    e = nil;
    id result = [store resultFromPerformingSwiftInvocation:invocation parametersData:data storages:nil error:&e];
    if (!result) rkFail(@"read_failed", [@"Reminders didn't answer the Recently Deleted query: " stringByAppendingString:rkErrText(e)]);
    id resultData = rkSafeValue(result, @"resultData");
    id plist = [resultData isKindOfClass:[NSData class]] ? [NSPropertyListSerialization propertyListWithData:resultData options:0 format:NULL error:nil] : nil;
    id model = [plist isKindOfClass:[NSDictionary class]] ? plist[@"model"] : nil;
    id items = [model isKindOfClass:[NSDictionary class]] ? model[@"reminders"] : nil;
    if (![items isKindOfClass:[NSArray class]]) {
        rkFail(@"reminderkit_changed", @"Recently Deleted came back in a shape iMCP doesn't know. Apple may have changed the private API.");
    }
    return items;
}

NSDictionary *rkActionRecentlyDeleted(NSDictionary *args) {
    (void)args;
    id store = rkTheStore();
    NEED(store, fetchReminderIncludingMarkedForDeleteWithObjectID:error:);
    IMCPDeletedWalk *walk = [IMCPDeletedWalk new];
    walk.rows = [NSMutableArray array];
    walk.listNames = [NSMutableDictionary dictionary];
    walk.liveLists = [NSMutableSet set];
    walk.iso = [NSISO8601DateFormatter new];
    NSInteger accountsRead = 0;

    for (id account in rkAccounts()) {
        id caps = [account respondsToSelector:@selector(capabilities)] ? [account capabilities] : nil;
        id supports = rkSafeValue(caps, @"supportsRecentlyDeletedList");
        if (![supports respondsToSelector:@selector(boolValue)] || ![supports boolValue]) continue;
        NSArray *items = recentlyDeletedItemsForAccount(store, account);
        accountsRead++;
        walkDeleted(walk, items, nil, nil, 0);
    }
    return @{ @"deleted" : walk.rows, @"accountsRead" : @(accountsRead), @"truncated" : @(walk.truncated) };
}

/// The subtask objects of a reminder, in the order ReminderKit returns them (see subtaskIDsOf in ReminderKitRecords.m).
static NSArray *subtaskRemindersOf(id reminder) {
    id store = rkTheStore();
    if (![store respondsToSelector:@selector(fetchRemindersWithParentReminderIDs:error:)]) return @[];
    id subs = [store fetchRemindersWithParentReminderIDs:@[ [reminder remObjectID] ] error:nil];
    NSMutableArray *out = [NSMutableArray array];
    for (id s in ([subs isKindOfClass:[NSDictionary class]] ? [subs allValues] : subs) ?: @[]) {
        if ([s isKindOfClass:[NSArray class]]) { for (id x in s) [out addObject:x]; }
        else [out addObject:s];
    }
    return out;
}

static void collectDescendantReminders(id parent, NSMutableArray *out, NSMutableSet *seen) {
    for (id child in subtaskRemindersOf(parent)) {
        NSString *childID = [[rkIdOf(child) lowercaseString] stringByReplacingOccurrencesOfString:@"-" withString:@""];
        if (!childID.length || [seen containsObject:childID]) continue;
        [seen addObject:childID];
        [out addObject:child];
        collectDescendantReminders(child, out, seen);
    }
}

NSDictionary *rkActionRestore(NSDictionary *args) {
    id store = rkTheStore();
    NEED(store, fetchReminderIncludingMarkedForDeleteWithObjectID:error:);
    NSError *e = nil;
    id oid = rkObjectIDFor(@"REMReminder", args[@"id"]);
    id r = [store fetchReminderIncludingMarkedForDeleteWithObjectID:oid error:&e];
    if (!r) rkFail(@"not_found", @"No deleted reminder with that id is still recoverable.");
    // The caller may name the list. Otherwise it goes back to the list ReminderKit still records for it or its parent.
    id list = nil;
    if (args[@"list"] || args[@"list_id"]) list = rkFindList(args);
    else {
        NSString *lid = rkDeletedReminderListID(r);
        if (!lid) rkFail(@"list_required", @"ReminderKit no longer records which list that reminder came from. Pass list or list_id to say where to restore it.");
        list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", lid) error:nil];
        if (!list) rkFail(@"list_required", @"The list that reminder came from was deleted too. Pass list or list_id to say where to restore it.");
    }
    if (!list) rkFail(@"not_found", @"The list to restore into could not be fetched.");
    // Verify the target is a top-level deleted reminder in the destination list's account,
    // matching remctl-private.m:1000-1031.
    id account = [list respondsToSelector:@selector(account)] ? [list account] : nil;
    id caps = [account respondsToSelector:@selector(capabilities)] ? [account capabilities] : nil;
    id supports = rkSafeValue(caps, @"supportsRecentlyDeletedList");
    if (![supports respondsToSelector:@selector(boolValue)] || ![supports boolValue]) {
        rkFail(@"unsupported", @"This account does not support Recently Deleted.");
    }
    NSDictionary *deletedRoot = nil;
    for (NSDictionary *item in recentlyDeletedItemsForAccount(store, account)) {
        id itemOID = [item isKindOfClass:[NSDictionary class]] ? item[@"objectID"] : nil;
        NSString *uuid = [itemOID isKindOfClass:[NSDictionary class]] ? itemOID[@"uuid"] : nil;
        if ([uuid isKindOfClass:[NSString class]] && [uuid caseInsensitiveCompare:args[@"id"]] == NSOrderedSame) {
            deletedRoot = item;
            break;
        }
    }
    if (!deletedRoot) {
        rkFail(@"not_found", @"Reminder is not a recoverable top-level item in the destination account; restore its parent if it is a subtask.");
    }
    id save = rkNewSave();
    id lc = [save updateList:list];
    NEED(lc, undeleteReminderWithID:usingUndo:);
    [lc undeleteReminderWithID:oid usingUndo:nil];
    // RemCTL undeletes only the root in this save; the subtask subtree comes back with it.
    // Walk deleted subtasks from the Recently Deleted tree via fetchReminderIncludingMarkedForDeleteWithObjectID:
    // and reparent each one to the destination list in the same save.
    NSMutableArray *pending = [NSMutableArray array];
    if ([deletedRoot[@"subtasks"] isKindOfClass:[NSArray class]]) {
        [pending addObjectsFromArray:deletedRoot[@"subtasks"]];
    }
    NSMutableSet *seen = [NSMutableSet set];
    while (pending.count) {
        NSDictionary *child = pending.lastObject;
        [pending removeLastObject];
        if (![child isKindOfClass:[NSDictionary class]]) continue;
        id childOIDDict = [child[@"objectID"] isKindOfClass:[NSDictionary class]] ? child[@"objectID"] : nil;
        NSString *childUUID = [childOIDDict[@"uuid"] isKindOfClass:[NSString class]] ? childOIDDict[@"uuid"] : nil;
        if (!childUUID.length) continue;
        NSString *norm = [childUUID lowercaseString];
        if ([seen containsObject:norm]) continue;
        [seen addObject:norm];
        id childOID = rkObjectIDFor(@"REMReminder", childUUID);
        NSError *ce = nil;
        id childReminder = [store fetchReminderIncludingMarkedForDeleteWithObjectID:childOID error:&ce];
        if (!childReminder) {
            rkFail(@"not_found", [NSString stringWithFormat:@"Deleted subtask %@ is no longer available.", childUUID]);
        }
        id childChange = [save updateReminder:childReminder];
        NEED(childChange, setListID:);
        [childChange setListID:[list remObjectID]];
        if ([child[@"subtasks"] isKindOfClass:[NSArray class]]) {
            [pending addObjectsFromArray:child[@"subtasks"]];
        }
    }
    rkCommit(save);
    NSError *e2 = nil;
    id after = [store fetchReminderWithObjectID:oid error:&e2];
    NSMutableArray *subtasksRestored = [NSMutableArray array];
    if (after) {
        NSMutableArray *restoredDescendants = [NSMutableArray array];
        collectDescendantReminders(after, restoredDescendants, [NSMutableSet set]);
        for (id child in restoredDescendants) [subtasksRestored addObject:rkIdOf(child)];
    }
    return @{ @"id" : args[@"id"], @"deepLink" : rkReminderDeepLink(args[@"id"]) ?: [NSNull null], @"restored" : @(after != nil), @"verified" : @(after != nil), @"reminder" : after ? rkReminderSummary(after) : [NSNull null], @"subtasksRestored" : subtasksRestored };
}

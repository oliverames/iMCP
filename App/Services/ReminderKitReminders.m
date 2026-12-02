// Reminder actions: tags, links, flags, subtasks, and restore.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
#import "ReminderKitBridgeInternal.h"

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

#pragma mark - Subtasks

static BOOL hasSubtasks(id reminder) {
    id store = rkTheStore();
    if (![store respondsToSelector:@selector(fetchRemindersWithParentReminderIDs:error:)]) return NO;
    id r = [store fetchRemindersWithParentReminderIDs:@[ [reminder remObjectID] ] error:nil];
    return [r respondsToSelector:@selector(count)] && [r count] > 0;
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

#pragma mark - Restore

/// The list that ReminderKit records for a reminder, deleted or not. It changes nothing.
/// iMCP uses it to keep reminders in lists that aren't shared out of reach when EventKit can't find them.
NSDictionary *rkActionReminderList(NSDictionary *args) {
    id store = rkTheStore();
    NEED(store, fetchReminderIncludingMarkedForDeleteWithObjectID:error:);
    NSError *e = nil;
    id r = [store fetchReminderIncludingMarkedForDeleteWithObjectID:rkObjectIDFor(@"REMReminder", args[@"id"]) error:&e];
    NSString *lid = r ? rkListIDOfReminder(r) : nil;
    return @{ @"found" : @(r != nil), @"listId" : lid ?: [NSNull null] };
}

NSDictionary *rkActionRestore(NSDictionary *args) {
    id store = rkTheStore();
    NEED(store, fetchReminderIncludingMarkedForDeleteWithObjectID:error:);
    NSError *e = nil;
    id oid = rkObjectIDFor(@"REMReminder", args[@"id"]);
    id r = [store fetchReminderIncludingMarkedForDeleteWithObjectID:oid error:&e];
    if (!r) rkFail(@"not_found", @"No deleted reminder with that id is still recoverable.");
    // A deleted reminder no longer says which list it came from, so the caller names the list
    // unless ReminderKit still knows it.
    id list = nil;
    if (args[@"list"] || args[@"list_id"]) list = rkFindList(args);
    else {
        NSString *lid = rkListIDOfReminder(r);
        if (!lid) rkFail(@"list_required", @"ReminderKit no longer records which list that reminder came from. Pass list or list_id to say where to restore it.");
        list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", lid) error:nil];
    }
    if (!list) rkFail(@"not_found", @"The list to restore into could not be fetched.");
    id save = rkNewSave();
    id lc = [save updateList:list];
    NEED(lc, undeleteReminderWithID:usingUndo:);
    [lc undeleteReminderWithID:oid usingUndo:nil];
    rkCommit(save);
    NSError *e2 = nil;
    id after = [store fetchReminderWithObjectID:oid error:&e2];
    return @{ @"id" : args[@"id"], @"restored" : @(after != nil), @"verified" : @(after != nil), @"reminder" : after ? rkReminderSummary(after) : [NSNull null] };
}

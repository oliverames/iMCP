// Reminder actions: tags, links, flags, subtasks, Recently Deleted, and restore.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
//
// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec.
// See THIRD-PARTY-NOTICES.md. They are the parameters of Reminders' Recently Deleted query
// (the account, 30 days, no prefetch, completed reminders counted) and the shape of its answer.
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
NSDictionary *rkActionRecentlyDeleted(NSDictionary *args) {
    (void)args;
    id store = rkTheStore();
    NEED(store, resultFromPerformingSwiftInvocation:parametersData:storages:error:);
    NEED(store, fetchReminderIncludingMarkedForDeleteWithObjectID:error:);
    Class invocationClass = rkCls(@"REMRemindersListDataView_RecentlyDeletedInvocation");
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
        accountsRead++;
        walkDeleted(walk, items, nil, nil, 0);
    }
    return @{ @"deleted" : walk.rows, @"accountsRead" : @(accountsRead), @"truncated" : @(walk.truncated) };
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
    id save = rkNewSave();
    id lc = [save updateList:list];
    NEED(lc, undeleteReminderWithID:usingUndo:);
    [lc undeleteReminderWithID:oid usingUndo:nil];
    rkCommit(save);
    NSError *e2 = nil;
    id after = [store fetchReminderWithObjectID:oid error:&e2];
    return @{ @"id" : args[@"id"], @"deepLink" : rkReminderDeepLink(args[@"id"]) ?: [NSNull null], @"restored" : @(after != nil), @"verified" : @(after != nil), @"reminder" : after ? rkReminderSummary(after) : [NSNull null] };
}

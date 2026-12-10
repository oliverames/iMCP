// Custom smart lists and templates.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
#import "ReminderKitBridgeInternal.h"

#pragma mark - Smart lists

/// A smart-list summary with its kind. rkSmartSummary (ReminderKitReading.m) carries
/// id, name, filter, badge, and pinned; the kind is added here so list/get/edit agree.
static NSDictionary *smartSummaryWithKind(id s, NSString *kind) {
    NSMutableDictionary *d = [rkSmartSummary(s) mutableCopy];
    d[@"kind"] = kind;
    return d;
}

/// Built-in smart lists have no name of their own in ReminderKit (the name is their
/// type), so fall back to RemCTL's type names when rkNameOf finds nothing.
static NSString *builtinSmartListName(id s) {
    NSString *name = rkNameOf(s);
    if (name.length) return name;
    id type = rkSafeValue(s, @"smartListType");
    NSDictionary *names = @{
        @"com.apple.reminders.smartlist.all" : @"All",
        @"com.apple.reminders.smartlist.today" : @"Today",
        @"com.apple.reminders.smartlist.scheduled" : @"Scheduled",
        @"com.apple.reminders.smartlist.flagged" : @"Flagged",
        @"com.apple.reminders.smartlist.completed" : @"Completed",
        @"com.apple.reminders.smartlist.assigned" : @"Assigned",
        @"com.apple.reminders.smartlist.urgent" : @"Urgent",
    };
    if ([type isKindOfClass:[NSString class]] && names[type]) return names[type];
    if ([type isKindOfClass:[NSString class]] && [type containsString:@"."]) return [[type componentsSeparatedByString:@"."] lastObject];
    return name;
}

static NSDictionary *builtinSmartSummary(id s) {
    NSMutableDictionary *d = [smartSummaryWithKind(s, @"builtin") mutableCopy];
    NSString *name = builtinSmartListName(s);
    if (name.length) d[@"name"] = name;
    return d;
}

/// The built-in smart lists the account exposes, one per known type. RemCTL reads
/// these rows from the Reminders database; through ReminderKit the way in is
/// REMSmartListsDataView's fetchNonCustomSmartListWithSmartListType:createIfNeeded:error:,
/// asked with createIfNeeded NO so listing never creates one. A type the account does
/// not expose (or a macOS without the data view) is skipped, never an error: listing
/// still answers with the custom lists.
static NSArray *builtinSmartLists(void) {
    Class cls = NSClassFromString(@"REMSmartListsDataView");
    if (!cls) return @[];
    id view = nil;
    @try { view = [[cls alloc] initWithStore:rkTheStore()]; } @catch (NSException *ex) { return @[]; }
    if (!view || ![view respondsToSelector:@selector(fetchNonCustomSmartListWithSmartListType:createIfNeeded:error:)]) return @[];
    NSArray *types = @[
        @"com.apple.reminders.smartlist.all",
        @"com.apple.reminders.smartlist.today",
        @"com.apple.reminders.smartlist.scheduled",
        @"com.apple.reminders.smartlist.flagged",
        @"com.apple.reminders.smartlist.completed",
        @"com.apple.reminders.smartlist.assigned",
        @"com.apple.reminders.smartlist.urgent",
    ];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *type in types) {
        id s = nil;
        @try {
            NSError *e = nil;
            s = [view fetchNonCustomSmartListWithSmartListType:type createIfNeeded:NO error:&e];
        } @catch (NSException *ex) { s = nil; }
        if (s) [out addObject:s];
    }
    return out;
}

static NSDictionary *smartSectionSummary(id sec) {
    NSString *sid = nil;
    @try { sid = rkIdOf(sec); } @catch (NSException *ex) { sid = nil; }
    if (!sid.length) return nil;
    return @{ @"id" : sid, @"name" : rkNameOf(sec) };
}

static NSArray *smartSectionsFromObjects(id secs) {
    NSMutableArray *out = [NSMutableArray array];
    if (![secs isKindOfClass:[NSArray class]]) return out;
    for (id sec in secs) {
        NSDictionary *d = smartSectionSummary(sec);
        if (d) [out addObject:d];
    }
    return out;
}

/// The sections of a custom smart list, read defensively: an empty array when they
/// cannot be read, never a failure. RemCTL reads its section rows from the database;
/// through ReminderKit the way in is
/// REMSmartListSectionsDataView's fetchSmartListSectionsInSmartList:error:, which
/// takes the smart list object itself (passing its object id throws). Fallback: the
/// section ids recorded on the smart list's storage, fetched by object id.
static NSArray *smartListSections(id smartList) {
    @try {
        Class cls = NSClassFromString(@"REMSmartListSectionsDataView");
        if (cls) {
            id view = [[cls alloc] initWithStore:rkTheStore()];
            if (view && [view respondsToSelector:@selector(fetchSmartListSectionsInSmartList:error:)]) {
                NSError *e = nil;
                id secs = [view fetchSmartListSectionsInSmartList:smartList error:&e];
                if ([secs isKindOfClass:[NSArray class]]) return smartSectionsFromObjects(secs);
            }
        }
        id storage = [smartList respondsToSelector:@selector(storage)] ? [smartList storage] : nil;
        id ordering = rkSafeValue(storage, @"unsavedSectionIDsOrdering");
        if ([ordering isKindOfClass:[NSArray class]] && [ordering count]) {
            NSMutableArray *oids = [NSMutableArray array];
            for (id o in ordering) if ([o respondsToSelector:@selector(uuid)]) [oids addObject:o];
            id store = rkTheStore();
            if (oids.count && [store respondsToSelector:@selector(fetchSmartListSectionsWithObjectIDs:error:)]) {
                NSError *e = nil;
                id secs = [store fetchSmartListSectionsWithObjectIDs:oids error:&e];
                if ([secs isKindOfClass:[NSArray class]]) return smartSectionsFromObjects(secs);
            }
        }
    } @catch (NSException *ex) { /* sections are best-effort; see above */ }
    return @[];
}

static NSArray *smartListManualOrder(id smartList) {
    @try {
        id storage = [smartList respondsToSelector:@selector(storage)] ? [smartList storage] : nil;
        id ordering = [storage respondsToSelector:@selector(manualOrdering)] ? [storage manualOrdering] : nil;
        if (!ordering || ![ordering respondsToSelector:@selector(topLevelElementIDs)]) return @[];
        NSMutableArray *out = [NSMutableArray array];
        for (id oid in [ordering topLevelElementIDs] ?: @[]) {
            NSString *uuid = nil;
            if ([oid isKindOfClass:[NSString class]]) uuid = oid;
            else if ([oid respondsToSelector:@selector(uuid)]) uuid = rkUuidString(oid);
            if (uuid.length) [out addObject:uuid];
        }
        return out;
    } @catch (NSException *ex) { /* manual order is best-effort */ }
    return @[];
}

/// The one custom smart list named by smart_list_id (case-insensitive) or, failing
/// that, by a unique smart_list name (case-insensitive). Ambiguous names fail here;
/// no match returns nil and the caller fails with its own not_found wording. This is
/// the matching delete has always used, shared by get, edit, delete, and smart_sections.list.
static id resolveCustomSmartList(NSDictionary *args) {
    NSString *wantID = [args[@"smart_list_id"] isKindOfClass:[NSString class]] ? args[@"smart_list_id"] : nil;
    NSString *wantName = [args[@"smart_list"] isKindOfClass:[NSString class]] ? args[@"smart_list"] : nil;
    if (!wantID && !wantName) rkFail(@"invalid_arguments", @"Pass smart_list_id or smart_list.");
    id target = nil;
    NSMutableArray *matches = [NSMutableArray array];
    for (id s in rkCustomSmartLists()) {
        if (wantID) { if ([rkIdOf(s) caseInsensitiveCompare:wantID] == NSOrderedSame) target = s; }
        else if ([rkNameOf(s) caseInsensitiveCompare:wantName] == NSOrderedSame) [matches addObject:s];
    }
    if (!target && matches.count == 1) target = matches[0];
    if (matches.count > 1) rkFail(@"ambiguous", @"More than one smart list has that name. Pass smart_list_id.");
    return target;
}

NSDictionary *rkActionSmartLists(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    if ([mode isEqualToString:@"list"]) {
        NSMutableArray *out = [NSMutableArray array];
        NSMutableSet *seen = [NSMutableSet set];
        for (id s in rkCustomSmartLists()) {
            [out addObject:smartSummaryWithKind(s, @"custom")];
            NSString *sid = rkIdOf(s);
            if (sid.length) [seen addObject:[sid lowercaseString]];
        }
        for (id s in builtinSmartLists()) {
            NSString *sid = nil;
            @try { sid = rkIdOf(s); } @catch (NSException *ex) { sid = nil; }
            if (sid.length && [seen containsObject:[sid lowercaseString]]) continue;
            if (sid.length) [seen addObject:[sid lowercaseString]];
            [out addObject:builtinSmartSummary(s)];
        }
        return @{ @"smartLists" : out };
    }
    id account = rkPrimaryAccount();
    if ([mode isEqualToString:@"create"]) {
        NSString *name = args[@"name"];
        for (id s in rkCustomSmartLists()) if ([rkNameOf(s) caseInsensitiveCompare:name] == NSOrderedSame) rkFail(@"duplicate", [NSString stringWithFormat:@"A smart list named '%@' already exists.", name]);
        id caps = [account capabilities];
        if (![caps respondsToSelector:@selector(supportsCustomSmartLists)] || ![caps supportsCustomSmartLists]) rkFail(@"unsupported", @"The active account does not support custom smart lists.");
        NSData *filter = [NSJSONSerialization dataWithJSONObject:args[@"filter"] options:0 error:nil];
        if (!filter) rkFail(@"invalid_arguments", @"filter is not valid JSON.");
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        id sl = [save addCustomSmartListWithName:name toAccountChangeItem:ac smartListObjectID:nil];
        if (!sl) rkFail(@"reminderkit_changed", @"addCustomSmartListWithName returned nil");
        [sl setParentOwnerID:[account remObjectID]];
        [ac addSmartListChangeItem:sl];
        @try {
            [sl setValue:@(20220430) forKey:@"minimumSupportedVersion"];
            [sl setValue:@(20220430) forKey:@"effectiveMinimumSupportedVersion"];
        } @catch (NSException *ex) { /* optional metadata */ }
        NEED(sl, setSmartListType:);
        NEED(sl, setFilterData:);
        [sl setSmartListType:@"com.apple.reminders.smartlist.custom"];
        [sl setFilterData:filter];
        NSString *sid = rkUuidString([sl remObjectID]);
        rkCommit(save);
        BOOL found = NO;
        id got = nil;
        for (id s in rkCustomSmartLists()) if ([rkIdOf(s) isEqual:sid]) { found = YES; got = s; }
        BOOL verified = found && [rkDecodeJSONData(rkSafeValue(got, @"filterData")) isEqual:args[@"filter"]];
        return @{ @"smartList" : found ? smartSummaryWithKind(got, @"custom") : [NSNull null], @"verified" : @(verified) };
    }
    if ([mode isEqualToString:@"get"]) {
        id target = resolveCustomSmartList(args);
        if (!target) rkFail(@"not_found", @"No custom smart list matches.");
        return @{
            @"smartList" : smartSummaryWithKind(target, @"custom"),
            @"sections" : smartListSections(target),
            @"manualOrder" : smartListManualOrder(target),
        };
    }
    if ([mode isEqualToString:@"edit"]) {
        id target = resolveCustomSmartList(args);
        if (!target) rkFail(@"not_found", @"No custom smart list matches.");
        NSData *filter = [NSJSONSerialization dataWithJSONObject:args[@"filter"] options:0 error:nil];
        if (!filter) rkFail(@"invalid_arguments", @"filter is not valid JSON.");
        NSString *sid = rkIdOf(target);
        id save = rkNewSave();
        id sc = [save updateSmartList:target];
        if (!sc) rkFail(@"reminderkit_changed", @"Could not create a ReminderKit smart-list change item.");
        NEED(sc, setSmartListType:);
        NEED(sc, setFilterData:);
        id existingType = rkSafeValue(target, @"smartListType");
        if ([existingType isKindOfClass:[NSString class]] && [existingType length]) [sc setSmartListType:existingType];
        [sc setFilterData:filter];
        rkCommit(save);
        id got = nil;
        for (id s in rkCustomSmartLists()) if ([rkIdOf(s) caseInsensitiveCompare:sid] == NSOrderedSame) got = s;
        BOOL verified = got && [rkDecodeJSONData(rkSafeValue(got, @"filterData")) isEqual:args[@"filter"]];
        return @{ @"smartList" : got ? smartSummaryWithKind(got, @"custom") : [NSNull null], @"verified" : @(verified) };
    }
    if ([mode isEqualToString:@"delete"]) {
        id target = resolveCustomSmartList(args);
        if (!target) rkFail(@"not_found", @"No custom smart list matches. Built-in smart lists are never deleted.");
        NSString *sid = rkIdOf(target);
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        id sc = [save updateSmartList:target];
        NEED(sc, removeFromParentWithAccountChangeItem:);
        [sc removeFromParentWithAccountChangeItem:ac];
        rkCommit(save);
        BOOL gone = YES;
        for (id s in rkCustomSmartLists()) if ([rkIdOf(s) isEqual:sid]) gone = NO;
        return @{ @"deletedId" : sid, @"verified" : @(gone) };
    }
    rkFail(@"invalid_arguments", @"Unknown smart_lists mode.");
    return nil;
}

NSDictionary *rkActionSmartSectionsList(NSDictionary *args) {
    id target = resolveCustomSmartList(args);
    if (!target) rkFail(@"not_found", @"No custom smart list matches.");
    return @{ @"smartListId" : rkIdOf(target), @"sections" : smartListSections(target) };
}

#pragma mark - Templates

/// The list a template was saved from, when ReminderKit still records it (REMTemplate.storage.configuration).
static id templateSourceListID(id t) {
    id lid = rkSafeValue(rkSafeValue(rkSafeValue(t, @"storage"), @"configuration"), @"sourceListID");
    NSString *text = [lid respondsToSelector:@selector(uuid)] ? rkUuidString(lid) : nil;
    return text ?: (id)[NSNull null];
}

static NSDictionary *templateSummary(id t) {
    return @{ @"id" : rkIdOf(t), @"name" : rkNameOf(t), @"badge" : rkBadgeInfo(t), @"sourceListId" : templateSourceListID(t) };
}

/// The reminders a template stored, read defensively and never failing for a missing
/// read path. RemCTL reads its template contents from the Reminders database
/// (ZREMCDSAVEDREMINDER); through ReminderKit the candidates, in order, are the
/// template's reminders/templateReminders/storedReminders/contents, then the
/// storage's and configuration's savedReminders/reminderIDs. The recorded
/// sourceListID is deliberately not a fallback: it is the list the template was
/// saved from, and its current reminders may no longer be the template's contents.
/// When no candidate vends an array, readable stays NO, the caller returns an
/// empty list with contentsUnavailable, and nothing is fabricated.
static NSArray *templateContents(id t, BOOL *readable) {
    if (readable) *readable = NO;
    id raw = nil;
    for (NSString *key in @[ @"reminders", @"templateReminders", @"storedReminders", @"contents" ]) {
        id v = rkSafeValue(t, key);
        if ([v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSSet class]]) { raw = v; break; }
    }
    if (!raw) {
        id storage = rkSafeValue(t, @"storage");
        id configuration = rkSafeValue(storage, @"configuration");
        NSMutableArray *objects = [NSMutableArray array];
        if (storage) [objects addObject:storage];
        if (configuration) [objects addObject:configuration];
        for (id obj in objects) {
            for (NSString *key in @[ @"savedReminders", @"reminderIDs" ]) {
                id v = rkSafeValue(obj, key);
                if ([v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSSet class]]) { raw = v; break; }
            }
            if (raw) break;
        }
    }
    if (!raw) return @[];
    if (readable) *readable = YES;
    NSMutableArray *out = [NSMutableArray array];
    for (id item in raw) {
        if (out.count >= 1000) break;
        @try {
            if ([item respondsToSelector:@selector(remObjectID)]) {
                NSDictionary *summary = rkReminderSummary(item);
                if (summary) [out addObject:summary];
                continue;
            }
            NSString *uuidText = nil;
            if ([item isKindOfClass:[NSString class]]) uuidText = item;
            else if ([item isKindOfClass:[NSUUID class]]) uuidText = [(NSUUID *)item UUIDString];
            else if ([item respondsToSelector:@selector(uuid)]) uuidText = rkUuidString(item);
            if (!uuidText.length) continue;
            id reminder = rkFetchReminder(uuidText);
            if (reminder) [out addObject:rkReminderSummary(reminder)];
        } @catch (NSException *ex) { /* skip a stored entry that cannot be read */ }
    }
    return out;
}

NSDictionary *rkActionTemplates(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    id store = rkTheStore();
    if ([mode isEqualToString:@"list"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id t in rkTemplates()) [out addObject:templateSummary(t)];
        return @{ @"templates" : out };
    }
    id account = rkPrimaryAccount();
    id caps = [account capabilities];
    if ([caps respondsToSelector:@selector(supportsTemplates)] && ![caps supportsTemplates]) rkFail(@"unsupported", @"The active account does not support templates.");
    if ([mode isEqualToString:@"create"]) {
        NSString *name = args[@"name"];
        for (id t in rkTemplates()) if ([rkNameOf(t) caseInsensitiveCompare:name] == NSOrderedSame) rkFail(@"duplicate", [NSString stringWithFormat:@"A template named '%@' already exists.", name]);
        id list = rkFindList(args);
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        id cfg = [[rkCls(@"REMTemplateConfiguration") alloc] initWithSourceListID:[list remObjectID] shouldSaveCompleted:[args[@"include_completed"] boolValue]];
        id t = [save addTemplateWithName:name configuration:cfg toAccountChangeItem:ac];
        if (!t) rkFail(@"reminderkit_changed", @"addTemplateWithName returned nil");
        NSString *tid = rkUuidString([t remObjectID]);
        rkCommit(save);
        id got = nil;
        for (id x in rkTemplates()) if ([rkIdOf(x) isEqual:tid]) got = x;
        return @{ @"template" : got ? templateSummary(got) : [NSNull null], @"verified" : @(got != nil) };
    }
    id target = nil;
    NSMutableArray *matches = [NSMutableArray array];
    for (id t in rkTemplates()) {
        if (args[@"template_id"]) { if ([rkIdOf(t) caseInsensitiveCompare:args[@"template_id"]] == NSOrderedSame) target = t; }
        else if ([rkNameOf(t) caseInsensitiveCompare:args[@"template"]] == NSOrderedSame) [matches addObject:t];
    }
    if (!target && matches.count == 1) target = matches[0];
    if (matches.count > 1) rkFail(@"ambiguous", @"More than one template has that name. Pass template_id.");
    if (!target) rkFail(@"not_found", @"No template matches.");
    if ([mode isEqualToString:@"get"]) {
        BOOL readable = NO;
        NSArray *reminders = templateContents(target, &readable);
        NSMutableDictionary *result = [@{ @"template" : templateSummary(target), @"reminders" : reminders, @"verified" : @YES } mutableCopy];
        if (!readable) result[@"contentsUnavailable"] = @YES;
        return result;
    }
    if ([mode isEqualToString:@"apply"]) {
        NSMutableSet *before = [NSMutableSet set];
        for (id l in rkAllListsAndGroups()) [before addObject:rkIdOf(l)];
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        NEED(save, addListUsingTemplate:toAccountChangeItem:);
        id nl = [save addListUsingTemplate:target toAccountChangeItem:ac];
        if (!nl) rkFail(@"reminderkit_changed", @"addListUsingTemplate returned nil");
        rkCommit(save);
        NSMutableArray *created = [NSMutableArray array];
        for (id l in rkAllListsAndGroups()) if (![before containsObject:rkIdOf(l)]) [created addObject:rkListSummary(l)];
        return @{ @"createdLists" : created, @"verified" : @((BOOL)(created.count == 1)) };
    }
    if ([mode isEqualToString:@"delete"]) {
        NSString *tid = rkIdOf(target);
        id save = rkNewSave();
        id tc = [save updateTemplate:target];
        NEED(tc, removeFromParentAccount);
        [tc removeFromParentAccount];
        rkCommit(save);
        BOOL gone = YES;
        for (id t in rkTemplates()) if ([rkIdOf(t) isEqual:tid]) gone = NO;
        (void)store;
        return @{ @"deletedId" : tid, @"verified" : @(gone) };
    }
    rkFail(@"invalid_arguments", @"Unknown templates mode.");
    return nil;
}

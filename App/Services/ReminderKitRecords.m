// Reading the private side of many reminders at once: tags, links, flag, urgent, section, parent, subtasks,
// the flagged and urgent reminders, and the tags in use across the account.
// Part of the ReminderKit bridge (see ReminderKitBridge.m). Everything here only reads.
#import "ReminderKitBridgeInternal.h"

static NSArray *subtaskIDsOf(id reminder) {
    id store = rkTheStore();
    if (![store respondsToSelector:@selector(fetchRemindersWithParentReminderIDs:error:)]) return @[];
    id subs = [store fetchRemindersWithParentReminderIDs:@[ [reminder remObjectID] ] error:nil];
    NSMutableArray *out = [NSMutableArray array];
    for (id s in ([subs isKindOfClass:[NSDictionary class]] ? [subs allValues] : subs) ?: @[]) {
        if ([s isKindOfClass:[NSArray class]]) { for (id x in s) [out addObject:rkIdOf(x)]; }
        else [out addObject:rkIdOf(s)];
    }
    return out;
}

static BOOL wants(NSSet *fields, NSString *name) {
    return fields.count == 0 || [fields containsObject:name];
}

/// The reminders in the lists of `args[@"list_ids"]`, or in every list when it is absent.
static NSArray *remindersInScope(NSDictionary *args) {
    NSArray *want = [args[@"list_ids"] isKindOfClass:[NSArray class]] ? args[@"list_ids"] : nil;
    NSMutableSet *only = want ? [NSMutableSet set] : nil;
    for (id w in want ?: @[]) if ([w isKindOfClass:[NSString class]]) [only addObject:[w lowercaseString]];
    NSMutableArray *out = [NSMutableArray array];
    for (id list in rkAllListsAndGroups()) {
        if (rkIsGroup(list)) continue;
        if (only && ![only containsObject:[rkIdOf(list) lowercaseString]]) continue;
        if (![list respondsToSelector:@selector(fetchRemindersWithError:)]) continue;
        NSError *e = nil;
        NSArray *rs = [list fetchRemindersWithError:&e];
        if (!rs && e) rkFail(@"read_failed", [@"A list's reminders could not be read: " stringByAppendingString:rkErrText(e)]);
        for (id r in rs ?: @[]) [out addObject:@{ @"list" : list, @"reminder" : r }];
    }
    return out;
}

/// What ReminderKit adds to each reminder in `args[@"ids"]`. `fields` limits the work to some of
/// tags, links, flags, section, parent, subtasks; without it every field is read.
/// A reminder that can't be fetched comes back with found false.
NSDictionary *rkActionRecords(NSDictionary *args) {
    NSArray *ids = [args[@"ids"] isKindOfClass:[NSArray class]] ? args[@"ids"] : @[];
    NSSet *fields = [args[@"fields"] isKindOfClass:[NSArray class]] ? [NSSet setWithArray:args[@"fields"]] : [NSSet set];
    id sectionView = nil;
    if (wants(fields, @"section")) {
        Class dv = NSClassFromString(@"REMListSectionsDataView");
        sectionView = dv ? [[dv alloc] initWithStore:rkTheStore()] : nil;
        if (![sectionView respondsToSelector:@selector(fetchListSectionWithReminderID:error:)]) sectionView = nil;
    }
    NSMutableArray *records = [NSMutableArray array];
    for (id raw in ids) {
        if (![raw isKindOfClass:[NSString class]]) continue;
        id reminder = nil;
        @try { reminder = rkFetchReminder(raw); } @catch (NSException *ex) {
            if (![ex.name isEqualToString:rkFailName]) @throw;
        }
        if (!reminder) { [records addObject:@{ @"id" : raw, @"found" : @NO }]; continue; }
        NSMutableDictionary *d = [@{ @"id" : rkIdOf(reminder), @"found" : @YES } mutableCopy];
        if (wants(fields, @"tags")) d[@"tags"] = rkTagNames(reminder);
        if (wants(fields, @"links")) d[@"links"] = rkLinkURLs(reminder);
        if (wants(fields, @"flags")) {
            d[@"flagged"] = @(rkIsFlagged(reminder));
            d[@"urgent"] = @(rkIsUrgent(reminder));
        }
        if (wants(fields, @"parent")) d[@"parentId"] = rkParentIDOf(reminder) ?: [NSNull null];
        if (wants(fields, @"section")) {
            id s = sectionView ? [sectionView fetchListSectionWithReminderID:[reminder remObjectID] error:nil] : nil;
            d[@"section"] = s ? @{ @"id" : rkIdOf(s) ?: [NSNull null], @"name" : rkNameOf(s) } : [NSNull null];
        }
        if (wants(fields, @"subtasks")) d[@"subtaskIds"] = subtaskIDsOf(reminder);
        [records addObject:d];
    }
    return @{ @"records" : records };
}

/// The incomplete reminders that are flagged, or with `kind` urgent, urgent. Ids only: the caller reads
/// the rest from EventKit and from `rkActionRecords`.
NSDictionary *rkActionFlaggedIDs(NSDictionary *args) {
    BOOL urgent = [args[@"kind"] isEqualToString:@"urgent"];
    NSMutableArray *ids = [NSMutableArray array];
    for (NSDictionary *entry in remindersInScope(args)) {
        id r = entry[@"reminder"];
        id done = rkSafeValue(r, @"completed");
        if ([done respondsToSelector:@selector(boolValue)] && [done boolValue]) continue;
        if (urgent ? rkIsUrgent(r) : rkIsFlagged(r)) [ids addObject:rkIdOf(r)];
    }
    return @{ @"ids" : ids, @"kind" : urgent ? @"urgent" : @"flagged" };
}

/// The rich links of every reminder that has some, by reminder id, for searching them.
NSDictionary *rkActionLinksIndex(NSDictionary *args) {
    NSMutableDictionary *byID = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in remindersInScope(args)) {
        id r = entry[@"reminder"];
        NSArray *urls = rkLinkURLs(r);
        if (urls.count) byID[rkIdOf(r)] = urls;
    }
    return @{ @"links" : byID };
}

/// The tags in use in each list, so the caller can total them across the lists it may show.
NSDictionary *rkActionAllTags(NSDictionary *args) {
    NSMutableDictionary *perList = [NSMutableDictionary dictionary];
    NSMutableDictionary *names = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in remindersInScope(args)) {
        id list = entry[@"list"];
        NSString *lid = rkIdOf(list);
        names[lid] = rkNameOf(list);
        NSMutableDictionary *counts = perList[lid] ?: [NSMutableDictionary dictionary];
        perList[lid] = counts;
        for (NSString *t in rkTagNames(entry[@"reminder"])) counts[t] = @([counts[t] integerValue] + 1);
    }
    NSMutableArray *lists = [NSMutableArray array];
    for (NSString *lid in perList) {
        NSMutableArray *tags = [NSMutableArray array];
        NSDictionary *counts = perList[lid];
        for (NSString *k in [counts.allKeys sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)]) {
            [tags addObject:@{ @"tag" : k, @"reminders" : counts[k] }];
        }
        [lists addObject:@{ @"id" : lid, @"name" : names[lid], @"tags" : tags }];
    }
    return @{ @"lists" : lists };
}

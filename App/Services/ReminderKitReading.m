// Reading reminders, lists, groups, smart lists, and templates into plain dictionaries.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
#import "ReminderKitBridgeInternal.h"

#pragma mark - Reading

NSArray *rkTagNames(id reminder) {
    id ctx = [reminder respondsToSelector:@selector(hashtagContext)] ? [reminder hashtagContext] : nil;
    NSMutableArray *names = [NSMutableArray array];
    for (id h in [ctx respondsToSelector:@selector(hashtags)] ? ([ctx hashtags] ?: @[]) : @[]) {
        NSString *n = rkSafeValue(h, @"name");
        if (n.length) [names addObject:n];
    }
    return [names sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
}

NSArray *rkLinkURLs(id reminder) {
    id ctx = [reminder respondsToSelector:@selector(attachmentContext)] ? [reminder attachmentContext] : nil;
    NSMutableArray *urls = [NSMutableArray array];
    for (id a in [ctx respondsToSelector:@selector(urlAttachments)] ? ([ctx urlAttachments] ?: @[]) : @[]) {
        id u = rkSafeValue(a, @"url");
        NSString *s = [u isKindOfClass:[NSURL class]] ? [u absoluteString] : ([u isKindOfClass:[NSString class]] ? u : nil);
        if (s) [urls addObject:s];
    }
    return urls;
}

BOOL rkIsFlagged(id reminder) {
    id ctx = [reminder respondsToSelector:@selector(flaggedContext)] ? [reminder flaggedContext] : nil;
    return [ctx respondsToSelector:@selector(flagged)] ? [ctx flagged] != 0 : NO;
}

BOOL rkIsUrgent(id reminder) {
    id ctx = [reminder respondsToSelector:@selector(urgentAlarmContext)] ? [reminder urgentAlarmContext] : nil;
    return [ctx respondsToSelector:@selector(isUrgentStateEnabledForCurrentUser)] ? [ctx isUrgentStateEnabledForCurrentUser] : NO;
}

NSString *rkParentIDOf(id reminder) {
    id pid = rkSafeValue(reminder, @"parentReminderID");
    if (pid) return rkUuidString(pid);
    id p = [reminder respondsToSelector:@selector(parentReminder)] ? [reminder parentReminder] : nil;
    return p ? rkIdOf(p) : nil;
}

NSString *rkListIDOfReminder(id reminder) {
    id lid = rkSafeValue(reminder, @"listID");
    if (lid) return rkUuidString(lid);
    id l = [reminder respondsToSelector:@selector(list)] ? [reminder list] : nil;
    return l ? rkIdOf(l) : nil;
}

NSDictionary *rkSectionOf(id reminder) {
    id store = rkTheStore();
    Class dv = NSClassFromString(@"REMListSectionsDataView");
    if (!dv) return nil;
    id view = [[dv alloc] initWithStore:store];
    if (![view respondsToSelector:@selector(fetchListSectionWithReminderID:error:)]) return nil;
    NSError *e = nil;
    id s = [view fetchListSectionWithReminderID:[reminder remObjectID] error:&e];
    if (!s) return nil;
    return @{ @"id" : rkIdOf(s) ?: [NSNull null], @"name" : rkNameOf(s) };
}

/// The deep link that Reminders opens for the reminder with this id; the same UUID the other Reminders tools return.
NSString *rkReminderDeepLink(NSString *uuid) {
    return uuid.length ? [@"x-apple-reminderkit://REMCDReminder/" stringByAppendingString:uuid] : nil;
}

NSDictionary *rkReminderSummary(id r) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"id"] = rkIdOf(r);
    d[@"deepLink"] = rkReminderDeepLink(rkIdOf(r)) ?: [NSNull null];
    d[@"title"] = rkNameOf(r);
    d[@"listId"] = rkListIDOfReminder(r) ?: [NSNull null];
    d[@"tags"] = rkTagNames(r);
    d[@"links"] = rkLinkURLs(r);
    d[@"flagged"] = @(rkIsFlagged(r));
    d[@"urgent"] = @(rkIsUrgent(r));
    NSString *p = rkParentIDOf(r);
    d[@"parentId"] = p ?: [NSNull null];
    NSDictionary *s = rkSectionOf(r);
    d[@"section"] = s ?: [NSNull null];
    return d;
}

NSArray *rkSectionsOfList(id list) {
    id store = rkTheStore();
    NEED(store, fetchListSectionsWithListObjectID:error:);
    NSError *e = nil;
    NSArray *s = [store fetchListSectionsWithListObjectID:[list remObjectID] error:&e];
    if (!s) rkFail(@"read_failed", [@"Sections could not be read: " stringByAppendingString:rkErrText(e)]);
    NSMutableArray *out = [NSMutableArray array];
    for (id sec in s) [out addObject:@{ @"id" : rkIdOf(sec), @"name" : rkNameOf(sec) }];
    return out;
}

id rkFindSection(id list, NSDictionary *args, NSString *label) {
    NSString *sid = args[@"section_id"];
    NSString *sname = args[@"section"];
    id store = rkTheStore();
    NEED(store, fetchListSectionsWithListObjectID:error:);
    NSError *e = nil;
    NSArray *all = [store fetchListSectionsWithListObjectID:[list remObjectID] error:&e] ?: @[];
    NSMutableArray *matches = [NSMutableArray array];
    for (id s in all) {
        if ([sid isKindOfClass:[NSString class]]) {
            if ([[rkIdOf(s) lowercaseString] isEqualToString:[sid lowercaseString]]) return s;
        } else if ([sname isKindOfClass:[NSString class]] && [rkNameOf(s) caseInsensitiveCompare:sname] == NSOrderedSame) {
            [matches addObject:s];
        }
    }
    if ([sid isKindOfClass:[NSString class]]) rkFail(@"not_found", [NSString stringWithFormat:@"No section with id %@ in that list.", sid]);
    if (![sname isKindOfClass:[NSString class]]) rkFail(@"invalid_arguments", [NSString stringWithFormat:@"Pass %@ (name) or %@_id.", label, label]);
    if (matches.count == 0) rkFail(@"not_found", [NSString stringWithFormat:@"No section named '%@' in that list.", sname]);
    if (matches.count > 1) {
        NSMutableArray *ids = [NSMutableArray array];
        for (id m in matches) [ids addObject:rkIdOf(m)];
        rkFail(@"ambiguous", [NSString stringWithFormat:@"%lu sections are named '%@'. Pass section_id with one of: %@", (unsigned long)matches.count, sname, [ids componentsJoinedByString:@", "]]);
    }
    return matches[0];
}

NSDictionary *rkBadgeInfo(id list) {
    id b = rkSafeValue(list, @"badgeEmblem");
    if (!b) b = rkSafeValue(list, @"badge");
    NSString *emblem = nil, *emoji = nil;
    if ([b isKindOfClass:[NSString class]]) {
        // Reminders stores an emoji badge as JSON text, {"Emoji" : "x"}; anything else is an emblem name.
        id parsed = [(NSString *)b hasPrefix:@"{"] ? [NSJSONSerialization JSONObjectWithData:[b dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
        if ([parsed isKindOfClass:[NSDictionary class]] && [parsed[@"Emoji"] isKindOfClass:[NSString class]]) emoji = parsed[@"Emoji"];
        else emblem = b;
    } else if (b) {
        id e1 = rkSafeValue(b, @"emblem"), e2 = rkSafeValue(b, @"emoji");
        if ([e1 isKindOfClass:[NSString class]]) emblem = e1;
        if ([e2 isKindOfClass:[NSString class]]) emoji = e2;
    }
    return @{ @"icon" : emblem ?: [NSNull null], @"emoji" : emoji ?: [NSNull null] };
}

NSDictionary *rkListSummary(id l) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"id"] = rkIdOf(l);
    d[@"name"] = rkNameOf(l);
    d[@"badge"] = rkBadgeInfo(l);
    id pl = rkSafeValue(l, @"parentListID");
    d[@"groupId"] = pl ? rkUuidString(pl) : [NSNull null];
    id pinned = rkSafeValue(l, @"isPinned");
    d[@"pinned"] = @((BOOL)([pinned respondsToSelector:@selector(boolValue)] && [pinned boolValue]));
    return d;
}

/// The reminders in a list by status, counting top-level reminders only, as Reminders' own counts do.
/// Reminders that ReminderKit can't read count as nothing, so the numbers can be low but never invented.
NSDictionary *rkListCounts(id list) {
    NSInteger active = 0, completed = 0;
    if ([list respondsToSelector:@selector(fetchRemindersWithError:)]) {
        NSError *e = nil;
        for (id r in [list fetchRemindersWithError:&e] ?: @[]) {
            if (rkParentIDOf(r)) continue;
            id done = rkSafeValue(r, @"completed");
            if ([done respondsToSelector:@selector(boolValue)] && [done boolValue]) completed++;
            else active++;
        }
    }
    return @{ @"active" : @(active), @"completed" : @(completed), @"total" : @(active + completed) };
}

/// The lists inside a group, in the order ReminderKit returns them, each with its position.
/// That order has not been compared with the order Reminders shows, so callers say so.
NSArray *rkChildListsDetailed(id group, BOOL withCounts) {
    id sub = [group respondsToSelector:@selector(sublistContext)] ? [group sublistContext] : nil;
    NSMutableArray *out = [NSMutableArray array];
    if (sub && [sub respondsToSelector:@selector(fetchListsWithError:)]) {
        NSError *e = nil;
        NSInteger position = 0;
        for (id c in [sub fetchListsWithError:&e] ?: @[]) {
            NSMutableDictionary *row = [@{ @"id" : rkIdOf(c), @"name" : rkNameOf(c), @"position" : @(position++) } mutableCopy];
            if (withCounts) row[@"counts"] = rkListCounts(c);
            [out addObject:row];
        }
    }
    return out;
}

NSArray *rkChildLists(id group) {
    return rkChildListsDetailed(group, NO);
}

/// The list objects inside a group. Unlike `childLists`, this fails when the selectors are gone or
/// the fetch errors, because a caller that moves lists on the strength of an empty answer would
/// delete lists it never saw.
NSArray *rkFetchChildListObjects(id group) {
    if (![group respondsToSelector:@selector(sublistContext)]) rkNeed(group, @selector(sublistContext));
    id sub = [group sublistContext];
    NEED(sub, fetchListsWithError:);
    NSError *e = nil;
    NSArray *lists = [sub fetchListsWithError:&e];
    if (!lists) rkFail(@"reminderkit_changed", [@"The group's lists could not be read: " stringByAppendingString:rkErrText(e)]);
    return lists;
}

NSDictionary *rkGroupSummary(id g) {
    return @{ @"id" : rkIdOf(g), @"name" : rkNameOf(g), @"lists" : rkChildLists(g) };
}

id rkDecodeJSONData(id data) {
    if (![data isKindOfClass:[NSData class]]) return [NSNull null];
    id o = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return o ?: [NSNull null];
}

NSDictionary *rkSmartSummary(id s) {
    id pinned = rkSafeValue(s, @"isPinned");
    return @{
        @"id" : rkIdOf(s),
        @"name" : rkNameOf(s),
        @"filter" : rkDecodeJSONData(rkSafeValue(s, @"filterData")),
        @"badge" : rkBadgeInfo(s),
        @"pinned" : @((BOOL)([pinned respondsToSelector:@selector(boolValue)] && [pinned boolValue])),
    };
}

NSArray *rkCustomSmartLists(void) {
    id account = rkPrimaryAccount();
    NEED(account, fetchCustomSmartListsWithError:);
    NSError *e = nil;
    NSArray *a = [account fetchCustomSmartListsWithError:&e];
    if (!a) rkFail(@"read_failed", [@"Smart lists could not be read: " stringByAppendingString:rkErrText(e)]);
    return a;
}

NSArray *rkTemplates(void) {
    id account = rkPrimaryAccount();
    id ctx = [account respondsToSelector:@selector(templatesContext)] ? [account templatesContext] : nil;
    NEED(ctx, fetchTemplatesWithError:);
    NSError *e = nil;
    NSArray *a = [ctx fetchTemplatesWithError:&e];
    if (!a) rkFail(@"read_failed", [@"Templates could not be read: " stringByAppendingString:rkErrText(e)]);
    return a;
}

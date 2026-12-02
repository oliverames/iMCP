// List details, appearance, Groceries, pinning, and sharing.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
//
// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec.
// See THIRD-PARTY-NOTICES.md. They are the order of ReminderKit calls for pinning a list and for
// changing its Groceries settings (remctl-private.m, "set_list_pinned" and "applyListGroceryMetadata").
#import "ReminderKitBridgeInternal.h"

#pragma mark - Helpers

/// A BOOL property as a number, or nil when the object has no such property.
static NSNumber *flag(id obj, NSString *key) {
    id v = rkSafeValue(obj, key);
    return [v respondsToSelector:@selector(boolValue)] ? @([v boolValue]) : nil;
}

static id orNull(id value) {
    return value ?: [NSNull null];
}

/// Sets a list's badge, as an emblem name or an emoji, on its change item.
static void applyBadge(id listChange, NSString *icon, NSString *emoji) {
    id ap = [listChange appearanceContext];
    if (icon) {
        NEED(ap, setBadgeEmblem:);
        [ap setBadgeEmblem:icon];
    } else {
        NEED(ap, setBadge:);
        id badge = [[rkCls(@"REMListBadge") alloc] initWithEmoji:emoji];
        if (!badge) rkFail(@"invalid_arguments", @"Reminders did not accept that emoji.");
        [ap setBadge:badge];
    }
}

static NSDictionary *groceryInfo(id list) {
    if (![list respondsToSelector:@selector(groceryContext)]) return nil;
    id ctx = [list groceryContext];
    if (!ctx) return nil;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if ([ctx respondsToSelector:@selector(shouldCategorizeGroceryItems)]) d[@"enabled"] = @([ctx shouldCategorizeGroceryItems]);
    if ([ctx respondsToSelector:@selector(groceryLocaleID)]) d[@"locale"] = orNull([ctx groceryLocaleID]);
    if ([ctx respondsToSelector:@selector(shouldSuggestConversionToGroceryList)]) d[@"suggestConversion"] = @([ctx shouldSuggestConversionToGroceryList]);
    return d;
}

static NSDictionary *sharingInfo(id list) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"isShared"] = orNull(flag(list, @"isShared"));
    d[@"isSharedToMe"] = orNull(flag(list, @"isSharedToMe"));
    d[@"isOwnedByMe"] = orNull(flag(list, @"isOwnedByMe"));
    id text = rkSafeValue(list, @"sharingStatusText");
    d[@"statusText"] = [text isKindOfClass:[NSString class]] && [text length] ? text : [NSNull null];
    id ctx = [list respondsToSelector:@selector(shareeContext)] ? [list shareeContext] : nil;
    if ([ctx respondsToSelector:@selector(shareesExcludingOwner)]) d[@"shareeCount"] = @([[ctx shareesExcludingOwner] count]);
    return d;
}

static NSString *groupIDOfList(id list) {
    id pl = rkSafeValue(list, @"parentListID");
    return pl ? rkUuidString(pl) : nil;
}

#pragma mark - Details

/// Every list, or one list with `list_id`, with what EventKit can't say: its badge, group, pin,
/// Groceries settings, and sharing. `counts` adds the number of reminders by status.
NSDictionary *rkActionListInfo(NSDictionary *args) {
    NSString *only = args[@"list_id"];
    BOOL counts = [args[@"counts"] boolValue];
    NSArray *all = rkAllListsAndGroups();
    NSMutableDictionary *groupNames = [NSMutableDictionary dictionary];
    for (id g in all) if (rkIsGroup(g)) groupNames[[rkIdOf(g) lowercaseString]] = rkNameOf(g);
    NSMutableArray *out = [NSMutableArray array];
    for (id l in all) {
        if (rkIsGroup(l)) continue;
        NSString *lid = rkIdOf(l);
        if ([only isKindOfClass:[NSString class]] && [lid caseInsensitiveCompare:only] != NSOrderedSame) continue;
        NSDictionary *grocery = groceryInfo(l);
        NSString *gid = groupIDOfList(l);
        NSMutableDictionary *row = [@{
            @"id" : lid,
            @"name" : rkNameOf(l),
            @"listType" : [grocery[@"enabled"] boolValue] ? @"groceries" : @"standard",
            @"badge" : rkBadgeInfo(l),
            @"groupId" : orNull(gid),
            @"groupName" : orNull(gid ? groupNames[[gid lowercaseString]] : nil),
            @"pinned" : orNull(flag(l, @"isPinned")),
            @"grocery" : orNull(grocery),
            @"sharing" : sharingInfo(l),
        } mutableCopy];
        if (counts) row[@"counts"] = rkListCounts(l);
        [out addObject:row];
    }
    if ([only isKindOfClass:[NSString class]] && out.count == 0) {
        rkFail(@"not_found", [NSString stringWithFormat:@"No list with id %@.", only]);
    }
    return @{ @"lists" : out };
}

#pragma mark - Appearance

NSDictionary *rkActionAppearance(NSDictionary *args) {
    id list = rkFindList(args);
    NSString *icon = args[@"icon"], *emoji = args[@"emoji"];
    id save = rkNewSave();
    id lc = [save updateList:list];
    applyBadge(lc, icon, emoji);
    rkCommit(save);
    id after = [rkTheStore() fetchListWithObjectID:[list remObjectID] error:nil];
    NSDictionary *b = rkBadgeInfo(after);
    BOOL verified = icon ? [b[@"icon"] isEqual:icon] : [b[@"emoji"] isEqual:emoji];
    return @{ @"list" : @{ @"id" : rkIdOf(list), @"name" : rkNameOf(list) }, @"badge" : b, @"verified" : @(verified) };
}

#pragma mark - Configure

/// A list that EventKit just created can take a moment to show up in ReminderKit, so look again for a few seconds.
id rkWaitForList(NSDictionary *args) {
    for (int attempt = 0;; attempt++) {
        @try {
            return rkFindList(args);
        } @catch (NSException *ex) {
            BOOL notFound = [ex.name isEqualToString:rkFailName] && [ex.userInfo[@"code"] isEqual:@"not_found"];
            if (!notFound || attempt >= 12) @throw;
        }
        [NSThread sleepForTimeInterval:0.25];
    }
}

/// Changes a list's badge, Groceries settings, and group in one save, then reads each back.
/// The list is named by `list_id`. Pass `icon` or `emoji`, `groceries` and `grocery_locale`,
/// and `group` or `group_id`, or `ungroup` to take the list out of its group.
NSDictionary *rkActionListConfigure(NSDictionary *args) {
    id list = rkWaitForList(args);
    NSString *icon = args[@"icon"], *emoji = args[@"emoji"];
    NSNumber *groceries = [args[@"groceries"] isKindOfClass:[NSNumber class]] ? args[@"groceries"] : nil;
    NSString *locale = [args[@"grocery_locale"] isKindOfClass:[NSString class]] ? args[@"grocery_locale"] : nil;
    BOOL wantsGroup = args[@"group"] || args[@"group_id"];
    BOOL ungroup = [args[@"ungroup"] boolValue];
    BOOL wantsBadge = icon || emoji;
    BOOL wantsGrocery = groceries || locale;
    if (!wantsBadge && !wantsGrocery && !wantsGroup && !ungroup) rkFail(@"invalid_arguments", @"Nothing to change.");
    // Everything is looked up before anything is saved.
    id group = wantsGroup ? rkFindContainer(args, @"group_id", @"group", YES, @"group") : nil;

    id save = rkNewSave();
    id lc = [save updateList:list];
    if (wantsBadge) applyBadge(lc, icon, emoji);
    if (wantsGrocery) {
        NEED(lc, groceryContextChangeItem);
        id ctx = [lc groceryContextChangeItem];
        if (!ctx) rkFail(@"reminderkit_changed", @"ReminderKit gave no Groceries settings for this list.");
        if (groceries) {
            NEED(ctx, setShouldCategorizeGroceryItems:);
            [ctx setShouldCategorizeGroceryItems:[groceries boolValue]];
        }
        if (locale) {
            NEED(ctx, setGroceryLocaleID:);
            [ctx setGroceryLocaleID:locale];
        }
    }
    if (wantsGroup || ungroup) {
        id ac = [save updateAccount:rkPrimaryAccount()];
        if (group) rkQueueMoveIntoGroup(save, ac, lc, group);
        else rkQueueMoveToTopLevel(ac, lc);
    }
    rkCommit(save);

    id after = [rkTheStore() fetchListWithObjectID:[list remObjectID] error:nil];
    NSMutableArray *unconfirmed = [NSMutableArray array];
    if (!after) {
        [unconfirmed addObject:@"list"];
    } else {
        NSDictionary *badge = rkBadgeInfo(after);
        if (icon && ![badge[@"icon"] isEqual:icon]) [unconfirmed addObject:@"icon"];
        if (emoji && ![badge[@"emoji"] isEqual:emoji]) [unconfirmed addObject:@"emoji"];
        NSDictionary *grocery = groceryInfo(after);
        if (groceries && [grocery[@"enabled"] boolValue] != [groceries boolValue]) [unconfirmed addObject:@"groceries"];
        if (locale) {
            NSString *got = [grocery[@"locale"] isKindOfClass:[NSString class]] ? grocery[@"locale"] : nil;
            if (!got || [got caseInsensitiveCompare:locale] != NSOrderedSame) [unconfirmed addObject:@"grocery_locale"];
        }
        NSString *gid = groupIDOfList(after);
        if (group && !(gid && [gid caseInsensitiveCompare:rkIdOf(group)] == NSOrderedSame)) [unconfirmed addObject:@"group"];
        if (ungroup && gid) [unconfirmed addObject:@"group"];
    }
    NSDictionary *grocery = after ? groceryInfo(after) : nil;
    NSString *gid = after ? groupIDOfList(after) : nil;
    return @{
        @"id" : rkIdOf(list),
        @"badge" : after ? rkBadgeInfo(after) : [NSNull null],
        @"groupId" : orNull(gid),
        @"grocery" : orNull(grocery),
        @"unconfirmed" : unconfirmed,
        @"verified" : @(unconfirmed.count == 0),
    };
}

#pragma mark - Pinning

static id findCustomSmartList(NSDictionary *args) {
    NSString *wantID = args[@"smart_list_id"], *wantName = args[@"smart_list"];
    NSMutableArray *matches = [NSMutableArray array];
    for (id s in rkCustomSmartLists()) {
        if ([wantID isKindOfClass:[NSString class]]) {
            if ([rkIdOf(s) caseInsensitiveCompare:wantID] == NSOrderedSame) return s;
        } else if ([wantName isKindOfClass:[NSString class]] && [rkNameOf(s) caseInsensitiveCompare:wantName] == NSOrderedSame) {
            [matches addObject:s];
        }
    }
    if ([wantID isKindOfClass:[NSString class]]) rkFail(@"not_found", [NSString stringWithFormat:@"No custom smart list with id %@.", wantID]);
    if (matches.count > 1) rkFail(@"ambiguous", @"More than one smart list has that name. Pass smart_list_id.");
    if (matches.count == 0) rkFail(@"not_found", @"No custom smart list matches. Built-in smart lists can't be pinned here.");
    return matches[0];
}

/// Pins or unpins a list, or a custom smart list. A list already in the asked-for state is left alone.
NSDictionary *rkActionListPin(NSDictionary *args) {
    BOOL pinned = [args[@"pinned"] boolValue];
    id store = rkTheStore();
    if (args[@"smart_list"] || args[@"smart_list_id"]) {
        id target = findCustomSmartList(args);
        NSString *sid = rkIdOf(target);
        BOOL current = [flag(target, @"isPinned") boolValue];
        NSDictionary *who = @{ @"id" : sid, @"name" : rkNameOf(target), @"kind" : @"smart list" };
        if (current == pinned) return @{ @"target" : who, @"pinned" : @(pinned), @"changed" : @NO, @"verified" : @YES };
        id save = rkNewSave();
        id change = [save updateSmartList:target];
        NEED(change, setIsPinned:);
        [change setIsPinned:pinned];
        rkCommit(save);
        BOOL now = NO;
        for (id s in rkCustomSmartLists()) if ([rkIdOf(s) isEqual:sid]) now = [flag(s, @"isPinned") boolValue];
        return @{ @"target" : who, @"pinned" : @(now), @"changed" : @YES, @"verified" : @(now == pinned) };
    }
    id list = rkFindList(args);
    BOOL current = [flag(list, @"isPinned") boolValue];
    NSDictionary *who = @{ @"id" : rkIdOf(list), @"name" : rkNameOf(list), @"kind" : @"list" };
    if (current == pinned) return @{ @"target" : who, @"pinned" : @(pinned), @"changed" : @NO, @"verified" : @YES };
    id save = rkNewSave();
    id lc = [save updateList:list];
    NEED(lc, setIsPinned:);
    [lc setIsPinned:pinned];
    rkCommit(save);
    id after = [store fetchListWithObjectID:[list remObjectID] error:nil];
    BOOL now = [flag(after, @"isPinned") boolValue];
    return @{ @"target" : who, @"pinned" : @(now), @"changed" : @YES, @"verified" : @(after != nil && now == pinned) };
}

#pragma mark - Sharees

static NSString *shareeName(id s) {
    for (NSString *key in @[ @"displayName" ]) {
        id v = rkSafeValue(s, key);
        if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    }
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *key in @[ @"firstName", @"lastName" ]) {
        id v = rkSafeValue(s, key);
        if ([v isKindOfClass:[NSString class]] && [v length]) [parts addObject:v];
    }
    if (parts.count) return [parts componentsJoinedByString:@" "];
    id address = rkSafeValue(s, @"address");
    return [address isKindOfClass:[NSString class]] ? address : @"";
}

/// The people a list is shared with, and its owner, as ReminderKit names them.
/// The ids are ReminderKit's own. Whether they equal the ids that the Reminders engine reports is not established.
NSDictionary *rkActionSharees(NSDictionary *args) {
    id list = rkFindList(args);
    NEED(list, shareeContext);
    id ctx = [list shareeContext];
    NEED(ctx, sharees);
    id owner = [ctx respondsToSelector:@selector(sharedOwner)] ? [ctx sharedOwner] : nil;
    NSString *ownerID = owner && [owner respondsToSelector:@selector(remObjectID)] ? rkUuidString([owner remObjectID]) : nil;
    NSMutableArray *rows = [NSMutableArray array];
    for (id s in [ctx sharees] ?: @[]) {
        NSString *sid = [s respondsToSelector:@selector(remObjectID)] ? rkUuidString([s remObjectID]) : nil;
        NSMutableDictionary *row = [@{
            @"id" : orNull(sid),
            @"name" : shareeName(s),
            @"isOwner" : @(sid && ownerID && [sid caseInsensitiveCompare:ownerID] == NSOrderedSame),
        } mutableCopy];
        for (NSArray *pair in @[ @[ @"displayName", @"displayName" ], @[ @"firstName", @"firstName" ], @[ @"lastName", @"lastName" ], @[ @"address", @"address" ] ]) {
            id v = rkSafeValue(s, pair[0]);
            if ([v isKindOfClass:[NSString class]] && [v length]) row[pair[1]] = v;
        }
        id status = rkSafeValue(s, @"status"), level = rkSafeValue(s, @"accessLevel");
        if ([status isKindOfClass:[NSNumber class]]) row[@"status"] = status;
        if ([level isKindOfClass:[NSNumber class]]) row[@"accessLevel"] = level;
        [rows addObject:row];
    }
    return @{
        @"list" : @{ @"id" : rkIdOf(list), @"name" : rkNameOf(list) },
        @"sharedOwnerId" : orNull(ownerID),
        @"sharees" : rows,
    };
}

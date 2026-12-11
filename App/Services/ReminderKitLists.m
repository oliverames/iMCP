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
/// Groceries settings, and sharing.
NSDictionary *rkActionListInfo(NSDictionary *args) {
    NSString *only = args[@"list_id"];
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
        NSDictionary *row = @{
            @"id" : lid,
            @"name" : rkNameOf(l),
            @"listType" : [grocery[@"enabled"] boolValue] ? @"groceries" : @"standard",
            @"badge" : rkBadgeInfo(l),
            @"groupId" : orNull(gid),
            @"groupName" : orNull(gid ? groupNames[[gid lowercaseString]] : nil),
            @"pinned" : orNull(flag(l, @"isPinned")),
            @"grocery" : orNull(grocery),
            @"sharing" : sharingInfo(l),
        };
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
        rkBridgeWithoutLock(^{
            [NSThread sleepForTimeInterval:0.25];
        });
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
        id listAccount = ([list respondsToSelector:@selector(account)] ? [list account] : nil) ?: rkPrimaryAccount();
        id ac = [save updateAccount:listAccount];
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
/// The ids are ReminderKit's. The Reminders engine reports the same UUID as a sharee's objectUUID (its ZCKIDENTIFIER),
/// since it builds ReminderKit sharee ids from that column when it assigns a reminder; its numeric id is a database row.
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

#pragma mark - Inviting and removing people

// An iCloud list is shared through a CloudKit share that Reminders keeps for it. ReminderKit
// fetches or creates that share (-[REMStore fetchShareForListWithID:error:] and
// createShareForListWithID:appIconData:error:), and remindd saves a changed one
// (updateShare:accountID:queue:completion:), as Reminders' own sharing does when people are added
// or removed. A list's sharee records can be changed directly only in CalDAV and Exchange accounts
// (REMAccountCapabilities.supportsListShareesMutation is NO for iCloud on macOS 27.3);
// iMCP doesn't share lists in those accounts.

/// CKShareParticipantPermissionReadWrite, CKShareParticipantRolePrivateUser and
/// CKShareParticipantRoleOwner, from CloudKit's public headers.
static const NSInteger rkReadWritePermission = 3;
static const NSInteger rkPrivateUserRole = 3;
static const NSInteger rkOwnerRole = 1;

static BOOL isEmailAddress(NSString *address) {
    return [address rangeOfString:@"@"].location != NSNotFound;
}

static NSString *digitsOf(NSString *text) {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c >= '0' && c <= '9') [out appendFormat:@"%C", c];
    }
    return out;
}

/// Whether two addresses name the same person: email addresses without regard to case,
/// phone numbers by their digits (the last ten when both have that many, so a country code may be left off).
static BOOL sameAddress(NSString *a, NSString *b) {
    if (![a isKindOfClass:[NSString class]] || ![b isKindOfClass:[NSString class]] || !a.length || !b.length) return NO;
    NSCharacterSet *space = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    a = [a stringByTrimmingCharactersInSet:space];
    b = [b stringByTrimmingCharactersInSet:space];
    if ([a.lowercaseString hasPrefix:@"mailto:"]) a = [a substringFromIndex:7];
    if ([b.lowercaseString hasPrefix:@"mailto:"]) b = [b substringFromIndex:7];
    if (isEmailAddress(a) || isEmailAddress(b)) return [a caseInsensitiveCompare:b] == NSOrderedSame;
    NSString *da = digitsOf(a), *db = digitsOf(b);
    if (da.length < 7 || db.length < 7) return NO;
    if ([da isEqualToString:db]) return YES;
    if (da.length >= 10 && db.length >= 10) {
        return [[da substringFromIndex:da.length - 10] isEqualToString:[db substringFromIndex:db.length - 10]];
    }
    return NO;
}

/// The email address or phone number that a share participant was invited by.
static NSString *participantAddress(id participant) {
    id lookup = rkSafeValue(rkSafeValue(participant, @"userIdentity"), @"lookupInfo");
    for (NSString *key in @[ @"emailAddress", @"phoneNumber" ]) {
        id v = rkSafeValue(lookup, key);
        if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    }
    return nil;
}

static NSString *participantName(id participant) {
    id components = rkSafeValue(rkSafeValue(participant, @"userIdentity"), @"nameComponents");
    if (![components isKindOfClass:[NSPersonNameComponents class]]) return nil;
    NSString *name = [NSPersonNameComponentsFormatter localizedStringFromPersonNameComponents:components
                                                                                       style:NSPersonNameComponentsFormatterStyleDefault
                                                                                     options:0];
    return name.length ? name : nil;
}

static NSArray *participantsOf(id share) {
    id all = rkSafeValue(share, @"participants");
    return [all isKindOfClass:[NSArray class]] ? all : @[];
}

static NSDictionary *participantSummary(id participant) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"address"] = orNull(participantAddress(participant));
    d[@"name"] = orNull(participantName(participant));
    for (NSString *key in @[ @"role", @"permission", @"acceptanceStatus" ]) {
        id v = rkSafeValue(participant, key);
        if ([v isKindOfClass:[NSNumber class]]) d[key] = v;
    }
    NSNumber *me = flag(participant, @"isCurrentUser");
    if (me) d[@"isCurrentUser"] = me;
    return d;
}

static NSArray *participantSummaries(id share) {
    NSMutableArray *out = [NSMutableArray array];
    for (id p in participantsOf(share)) [out addObject:participantSummary(p)];
    return out;
}

static NSArray *participantsMatching(id share, NSString *address) {
    NSMutableArray *out = [NSMutableArray array];
    for (id p in participantsOf(share)) {
        if (sameAddress(participantAddress(p), address)) [out addObject:p];
    }
    return out;
}

/// The list to share or unshare: an iCloud list that the person owns.
static id ownedICloudList(NSDictionary *args) {
    id list = rkFindList(args);
    NEED(list, account);
    id account = [list account];
    id caps = [account respondsToSelector:@selector(capabilities)] ? [account capabilities] : nil;
    if (!caps) rkFail(@"reminderkit_changed", @"ReminderKit didn't say what the list's account supports.");
    if (![flag(caps, @"supportsCloudKitSync") boolValue] || ![flag(caps, @"supportsListSharees") boolValue]) {
        rkFail(@"unsupported_account", @"Only lists in an iCloud account can be shared from iMCP.");
    }
    if ([flag(list, @"isSharedToMe") boolValue]) {
        rkFail(@"not_owner", @"Someone else shared this list with you. Only its owner can invite or remove people.");
    }
    NSNumber *canShare = flag(list, @"canBeShared");
    if (canShare && ![canShare boolValue]) rkFail(@"cannot_share", @"Reminders says this list can't be shared.");
    return list;
}

/// The list's share, or nil when it has none and `create` is NO.
static id shareOfList(id list, BOOL create) {
    id store = rkTheStore();
    NEED(store, fetchShareForListWithID:error:);
    NSError *e = nil;
    id share = [store fetchShareForListWithID:[list remObjectID] error:&e];
    if (share || !create) return share;
    NEED(store, createShareForListWithID:appIconData:error:);
    e = nil;
    share = [store createShareForListWithID:[list remObjectID] appIconData:nil error:&e];
    if (!share) rkFail(@"share_failed", [@"Reminders couldn't start sharing the list: " stringByAppendingString:rkErrText(e)]);
    return share;
}

/// Saves a changed share through remindd and waits up to a minute for it.
/// The completion's one NSError argument is from the block signature that ReminderKit declares.
static void saveShare(id share, id list) {
    id store = rkTheStore();
    NEED(store, updateShare:accountID:queue:completion:);
    NSString *accountID = rkIdOf([list account]);
    if (!accountID) rkFail(@"reminderkit_changed", @"ReminderKit didn't say which account the list is in.");
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSError *failure = nil;
    [store updateShare:share
             accountID:accountID
                 queue:dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)
            completion:^(NSError *error) {
                failure = [error isKindOfClass:[NSError class]] ? error : nil;
                dispatch_semaphore_signal(done);
            }];
    __block long timedOut = 0;
    // Release the bridge lock during the 60s CloudKit wait; no shared mutable state is held across it.
    rkBridgeWithoutLock(^{
        timedOut = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)));
    });
    if (timedOut != 0) {
        rkFail(@"share_timeout", @"Reminders didn't answer within a minute. The change may still be saved: read the list's sharees before trying again.");
    }
    if (failure) rkFail(@"save_failed", [@"Reminders refused the change to the list's sharing: " stringByAppendingString:rkErrText(failure)]);
}

/// A participant for a person invited by email address or phone number, who may change the list.
static id newParticipant(NSString *address) {
    id lookup = [rkCls(@"CKUserIdentityLookupInfo") alloc];
    if (isEmailAddress(address)) {
        NEED(lookup, initWithEmailAddress:);
        lookup = [lookup initWithEmailAddress:address];
    } else {
        NEED(lookup, initWithPhoneNumber:);
        lookup = [lookup initWithPhoneNumber:address];
    }
    id identity = [rkCls(@"CKUserIdentity") alloc];
    NEED(identity, initInternal);
    identity = [identity initInternal];
    NEED(identity, setLookupInfo:);
    [identity setLookupInfo:lookup];
    id participant = [rkCls(@"CKShareParticipant") alloc];
    NEED(participant, _initWithUserIdentity:);
    participant = [participant _initWithUserIdentity:identity];
    if (!participant) rkFail(@"reminderkit_changed", @"CloudKit didn't create a share participant.");
    NEED(participant, setPermission:);
    NEED(participant, setRole:);
    [participant setPermission:rkReadWritePermission];
    [participant setRole:rkPrivateUserRole];
    return participant;
}

/// The address and name of a person that `reminders_sharees` listed, by their id.
static NSDictionary *shareeByID(id list, NSString *shareeID) {
    id ctx = [list respondsToSelector:@selector(shareeContext)] ? [list shareeContext] : nil;
    NEED(ctx, sharees);
    for (id s in [ctx sharees] ?: @[]) {
        NSString *sid = [s respondsToSelector:@selector(remObjectID)] ? rkUuidString([s remObjectID]) : nil;
        if (!sid || [sid caseInsensitiveCompare:shareeID] != NSOrderedSame) continue;
        id address = rkSafeValue(s, @"address");
        if (![address isKindOfClass:[NSString class]] || ![address length]) {
            rkFail(@"no_address", @"Reminders has no address for that person, so iMCP can't find them in the list's share. Pass their address instead.");
        }
        return @{ @"address" : address, @"name" : shareeName(s) };
    }
    rkFail(@"not_found", [NSString stringWithFormat:@"No one with id %@ shares this list. reminders_sharees lists the ids.", shareeID]);
}

/// Invites a person to a list, or removes one, through the list's CloudKit share.
/// With `apply` NO it changes nothing: it checks the request and says what would happen, for the confirmation.
NSDictionary *rkActionSharing(NSDictionary *args, BOOL apply) {
    NSString *mode = args[@"mode"];
    BOOL invite = [mode isEqual:@"invite"];
    if (!invite && ![mode isEqual:@"remove"]) rkFail(@"invalid_arguments", @"mode must be invite or remove.");
    id list = ownedICloudList(args);
    NSString *address = [args[@"address"] isKindOfClass:[NSString class]] ? args[@"address"] : nil;
    NSString *personName = nil;
    if (!invite && [args[@"sharee_id"] isKindOfClass:[NSString class]]) {
        NSDictionary *sharee = shareeByID(list, args[@"sharee_id"]);
        address = sharee[@"address"];
        personName = [sharee[@"name"] length] ? sharee[@"name"] : nil;
    }
    if (!address.length) rkFail(@"invalid_arguments", @"An address is required.");

    id share = shareOfList(list, invite && apply);
    NSArray *matches = share ? participantsMatching(share, address) : @[];
    NSMutableDictionary *out = [@{
        @"action" : mode,
        @"list" : @{ @"id" : rkIdOf(list), @"name" : rkNameOf(list) },
        @"address" : address,
        @"listWasShared" : @(share != nil),
    } mutableCopy];
    out[@"name"] = orNull(personName ?: (matches.count ? participantName(matches.firstObject) : nil));

    if (invite) {
        if (matches.count) {
            out[@"alreadyDone"] = @YES;
            out[@"changed"] = @NO;
            out[@"verified"] = @YES;
            out[@"note"] = @"That person is already in the list's share.";
            out[@"participants"] = participantSummaries(share);
            return out;
        }
        if (!apply) return out;
        NEED(share, addParticipant:);
        [share addParticipant:newParticipant(address)];
    } else {
        if (!share) rkFail(@"not_shared", @"The list isn't shared, so there is no one to remove.");
        if (matches.count == 0) rkFail(@"not_found", [NSString stringWithFormat:@"No one in the list's share has the address %@.", address]);
        if (matches.count > 1) rkFail(@"ambiguous", @"More than one person in the list's share has that address.");
        id p = matches.firstObject;
        if ([rkSafeValue(p, @"role") integerValue] == rkOwnerRole || [flag(p, @"isCurrentUser") boolValue]) {
            rkFail(@"invalid_target", @"That is the list's owner. Removing the owner would stop sharing the list, which iMCP doesn't do.");
        }
        if (!apply) return out;
        NEED(share, removeParticipant:);
        [share removeParticipant:p];
    }
    saveShare(share, list);

    id after = shareOfList(list, NO);
    BOOL present = after && participantsMatching(after, address).count > 0;
    out[@"changed"] = @YES;
    out[@"verified"] = @(invite ? present : (after != nil && !present));
    out[@"participants"] = after ? participantSummaries(after) : @[];
    id url = rkSafeValue(after ?: share, @"URL");
    if ([url isKindOfClass:[NSURL class]]) out[@"shareURL"] = [url absoluteString];
    return out;
}

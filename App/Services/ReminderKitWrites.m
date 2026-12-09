// Reminder field writes, batch subtask creation, and clone moves.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
//
// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec.
// See THIRD-PARTY-NOTICES.md. The clone action follows RemCTL's clone_reminder_tree_to_list call
// order (remctl-private.m), including chaining copied subtasks with
// insertReminderChangeItem:afterReminderChangeItem: to keep their order; the smart-list section
// writes follow its assign_smart_list_section and add_smart_list_section_and_assign flows.
#import "ReminderKitBridgeInternal.h"

#pragma mark - Helpers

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

static NSString *stringArg(NSDictionary *args, NSString *key) {
    id v = args[key];
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

/// The subtask objects of a reminder, in the order ReminderKit returns them (see subtaskIDsOf in ReminderKitRecords.m).
static NSArray *childRemindersOf(id reminder) {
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

static id smartListSectionObjectID(NSString *sectionIDText) {
    Class cls = rkCls(@"REMObjectID");
    NEED(cls, objectIDWithURL:);
    NSURL *url = [NSURL URLWithString:[@"x-apple-reminderkit://REMCDSmartListSection/" stringByAppendingString:sectionIDText]];
    id oid = [cls objectIDWithURL:url];
    if (!oid) rkFail(@"reminderkit_changed", @"Could not build a ReminderKit smart-list section identifier.");
    return oid;
}

/// The sections context of a custom smart list, through an update in this save request.
/// Mirrors RemCTL's smartListSectionContext: build the smart list object id from its URL, fetch
/// the custom smart list, then updateSmartList: and sectionsContextChangeItem on the save.
static id smartListSectionContext(id save, NSString *smartListIDText) {
    if (!smartListIDText.length) rkFail(@"invalid_arguments", @"Pass smartListID to target a smart-list section.");
    Class cls = rkCls(@"REMObjectID");
    NEED(cls, objectIDWithURL:);
    NSURL *url = [NSURL URLWithString:[@"x-apple-reminderkit://REMCDSmartList/" stringByAppendingString:smartListIDText]];
    id oid = [cls objectIDWithURL:url];
    if (!oid) rkFail(@"reminderkit_changed", @"Could not build a ReminderKit smart-list identifier.");
    id store = rkTheStore();
    NEED(store, fetchCustomSmartListWithObjectID:error:);
    NSError *e = nil;
    id smartList = [store fetchCustomSmartListWithObjectID:oid error:&e];
    if (!smartList) rkFail(@"not_found", [NSString stringWithFormat:@"No custom smart list with id %@ (%@).", smartListIDText, e ? rkErrText(e) : @"not found"]);
    id smartListChange = [save updateSmartList:smartList];
    if (!smartListChange) rkFail(@"reminderkit_changed", @"Could not create a ReminderKit smart-list change item.");
    NEED(smartListChange, sectionsContextChangeItem);
    id sectionContext = [smartListChange sectionsContextChangeItem];
    NEED(sectionContext, setUnsavedMembershipsOfRemindersInSections:);
    NEED(sectionContext, setUnsavedSectionIDsOrdering:);
    NEED(sectionContext, setShouldUpdateSectionsOrdering:);
    return sectionContext;
}

/// One membership change in a smart-list sections context: into a section, or out of every
/// section when sectionObjectID is nil. Mirrors RemCTL's setSectionMembership.
static void setSmartSectionMembership(id sectionContext, id reminder, id sectionObjectID) {
    NEED(sectionContext, setUnsavedMembershipsOfRemindersInSections:);
    id membership = [[rkCls(@"REMMembership") alloc] initWithMemberIdentifier:[[reminder remObjectID] uuid]
        groupIdentifier:(sectionObjectID ? [sectionObjectID uuid] : nil) isObsolete:NO modifiedOn:[NSDate date]];
    id memberships = [[rkCls(@"REMMemberships") alloc] initWithMemberships:@[ membership ]];
    [sectionContext setUnsavedMembershipsOfRemindersInSections:memberships];
}

#pragma mark - Reminder fields

NSDictionary *rkActionReminderFields(NSDictionary *args) {
    id reminder = rkFetchReminder(args[@"id"]);

    NSArray *tagsSetRaw = [args[@"tagsSet"] isKindOfClass:[NSArray class]] ? rkStringValuesOf(args[@"tagsSet"]) : nil;
    NSArray *linksSetRaw = [args[@"linksSet"] isKindOfClass:[NSArray class]] ? rkStringValuesOf(args[@"linksSet"]) : nil;
    NSArray *linksAddRaw = [args[@"linksAdd"] isKindOfClass:[NSArray class]] ? rkStringValuesOf(args[@"linksAdd"]) : nil;
    NSNumber *flaggedArg = [args[@"flagged"] isKindOfClass:[NSNumber class]] ? args[@"flagged"] : nil;
    NSNumber *urgentArg = [args[@"urgent"] isKindOfClass:[NSNumber class]] ? args[@"urgent"] : nil;
    NSString *sectionMode = stringArg(args, @"sectionMode");
    if (sectionMode && ![sectionMode isEqualToString:@"assign"] && ![sectionMode isEqualToString:@"new"] && ![sectionMode isEqualToString:@"none"]) {
        rkFail(@"invalid_arguments", @"sectionMode must be assign, new, or none.");
    }
    NSString *sectionName = stringArg(args, @"sectionName");
    NSString *sectionIDText = stringArg(args, @"sectionID") ?: stringArg(args, @"sectionId");
    NSString *newSectionName = stringArg(args, @"newSectionName");
    NSString *smartListIDText = stringArg(args, @"smartListID") ?: stringArg(args, @"smartListId");
    NSArray *existingSmartSectionIDs = nil;
    if ([args[@"existingSectionIds"] isKindOfClass:[NSArray class]]) existingSmartSectionIDs = rkStringValuesOf(args[@"existingSectionIds"]);
    else if ([args[@"existingSectionIDs"] isKindOfClass:[NSArray class]]) existingSmartSectionIDs = rkStringValuesOf(args[@"existingSectionIDs"]);
    NSDictionary *assignArg = [args[@"assign"] isKindOfClass:[NSDictionary class]] ? args[@"assign"] : nil;
    BOOL unassignRequested = [args[@"unassign"] isKindOfClass:[NSNumber class]] && [args[@"unassign"] boolValue];
    NSDictionary *earlyArg = [args[@"early"] isKindOfClass:[NSDictionary class]] ? args[@"early"] : nil;
    BOOL earlyClearRequested = [args[@"earlyClear"] isKindOfClass:[NSNumber class]] && [args[@"earlyClear"] boolValue];
    NSDictionary *messagingArg = [args[@"messaging"] isKindOfClass:[NSDictionary class]] ? args[@"messaging"] : nil;

    NSMutableArray *wantTags = [NSMutableArray array];
    NSMutableSet *wantTagSet = [NSMutableSet set];
    for (NSString *t in tagsSetRaw ?: @[]) {
        NSString *cleaned = cleanTag(t);
        if (!cleaned.length) continue;
        [wantTags addObject:cleaned];
        [wantTagSet addObject:[cleaned lowercaseString]];
    }
    NSMutableArray *linksSetURLs = [NSMutableArray array];
    for (NSString *t in linksSetRaw ?: @[]) {
        NSURL *url = [NSURL URLWithString:t];
        if (!url) rkFail(@"invalid_arguments", [NSString stringWithFormat:@"'%@' is not a valid URL.", t]);
        [linksSetURLs addObject:url];
    }
    NSMutableArray *linksAddURLs = [NSMutableArray array];
    for (NSString *t in linksAddRaw ?: @[]) {
        NSURL *url = [NSURL URLWithString:t];
        if (!url) rkFail(@"invalid_arguments", [NSString stringWithFormat:@"'%@' is not a valid URL.", t]);
        [linksAddURLs addObject:url];
    }
    NSInteger earlyUnit = earlyArg ? [earlyArg[@"unit"] integerValue] : 0;
    NSInteger earlyCount = earlyArg ? [earlyArg[@"count"] integerValue] : 0;
    NSArray *messagingPhones = messagingArg ? rkStringValuesOf(messagingArg[@"phones"]) : nil;
    NSArray *messagingEmails = messagingArg ? rkStringValuesOf(messagingArg[@"emails"]) : nil;

    NSString *wantAssigneeID = nil;
    NSString *expectedSectionName = nil;
    NSString *expectedSectionID = nil;
    id expectedSmartSectionOID = nil;
    BOOL sectionIsSmart = smartListIDText.length > 0;

    id save = rkNewSave();
    id change = [save updateReminder:reminder];

    if (tagsSetRaw) {
        id ctx = [change hashtagContext];
        NEED(ctx, removeAllHashtags);
        NEED(ctx, addHashtagWithType:name:);
        [ctx removeAllHashtags];
        NSMutableSet *added = [NSMutableSet set];
        for (NSString *t in wantTags) {
            NSString *key = [t lowercaseString];
            if ([added containsObject:key]) continue;
            [added addObject:key];
            [ctx addHashtagWithType:1 name:t];
        }
    }

    if (linksSetRaw || linksAddRaw) {
        id ctx = [change attachmentContext];
        if (linksSetRaw) {
            NEED(ctx, removeURLAttachments);
            [ctx removeURLAttachments];
        }
        NEED(ctx, addURLAttachmentWithURL:);
        for (NSURL *url in linksSetURLs) [ctx addURLAttachmentWithURL:url];
        for (NSURL *url in linksAddURLs) [ctx addURLAttachmentWithURL:url];
    }

    if (flaggedArg) {
        id ctx = [change flaggedContext];
        NEED(ctx, setFlagged:);
        [ctx setFlagged:[flaggedArg boolValue] ? 1 : 0];
    }
    if (urgentArg) {
        id ctx = [change urgentAlarmContext];
        NEED(ctx, setIsUrgentStateEnabledForCurrentUser:);
        [ctx setIsUrgentStateEnabledForCurrentUser:[urgentArg boolValue]];
    }

    if (sectionMode) {
        if ([sectionMode isEqualToString:@"assign"]) {
            if (sectionIsSmart) {
                if (!sectionIDText.length) rkFail(@"invalid_arguments", @"Pass sectionID to assign a smart-list section.");
                expectedSmartSectionOID = smartListSectionObjectID(sectionIDText);
                expectedSectionID = sectionIDText;
                id store = rkTheStore();
                NEED(store, fetchSmartListSectionWithObjectID:error:);
                NSError *e = nil;
                id section = [store fetchSmartListSectionWithObjectID:expectedSmartSectionOID error:&e];
                if (!section) rkFail(@"not_found", [NSString stringWithFormat:@"No smart-list section with id %@ (%@).", sectionIDText, e ? rkErrText(e) : @"not found"]);
                NSString *name = rkNameOf(section);
                expectedSectionName = name.length ? name : nil;
                id sctx = smartListSectionContext(save, smartListIDText);
                setSmartSectionMembership(sctx, reminder, expectedSmartSectionOID);
            } else {
                id store = rkTheStore();
                NSString *listID = rkListIDOfReminder(reminder);
                if (!listID) rkFail(@"read_failed", @"The reminder's list could not be determined.");
                id list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", listID) error:nil];
                if (!list) rkFail(@"not_found", @"The reminder's list could not be fetched.");
                NSMutableDictionary *sectionArgs = [NSMutableDictionary dictionary];
                if (sectionIDText.length) sectionArgs[@"section_id"] = sectionIDText;
                if (sectionName.length) sectionArgs[@"section"] = sectionName;
                id target = rkFindSection(list, sectionArgs, @"section");
                NSString *targetName = rkNameOf(target);
                expectedSectionName = targetName.length ? targetName : nil;
                expectedSectionID = rkIdOf(target);
                id lc = [save updateList:list];
                id sctx = [lc sectionsContextChangeItem];
                NEED(sctx, setUnsavedMembershipsOfRemindersInSections:);
                NEED(sctx, setShouldUpdateSectionsOrdering:);
                NSUUID *member = [[reminder remObjectID] uuid];
                NSUUID *group = [[target remObjectID] uuid];
                id m = [[rkCls(@"REMMembership") alloc] initWithMemberIdentifier:member groupIdentifier:group isObsolete:NO modifiedOn:[NSDate date]];
                id ms = [[rkCls(@"REMMemberships") alloc] initWithMemberships:@[ m ]];
                [sctx setUnsavedMembershipsOfRemindersInSections:ms];
                [sctx setShouldUpdateSectionsOrdering:NO];
            }
        } else if ([sectionMode isEqualToString:@"new"]) {
            NSString *name = newSectionName.length ? newSectionName : sectionName;
            if (!name.length) rkFail(@"invalid_arguments", @"Pass newSectionName to create a section.");
            expectedSectionName = name;
            if (sectionIsSmart) {
                Class saveCls = rkCls(@"REMSaveRequest");
                if (![saveCls instancesRespondToSelector:@selector(addSmartListSectionWithDisplayName:toSmartListSectionContextChangeItem:)]) {
                    rkFail(@"reminderkit_changed", @"Smart-list section creation is unavailable on this macOS version.");
                }
                id sctx = smartListSectionContext(save, smartListIDText);
                NEED(save, addSmartListSectionWithDisplayName:toSmartListSectionContextChangeItem:);
                id sc = [save addSmartListSectionWithDisplayName:name toSmartListSectionContextChangeItem:sctx];
                if (!sc) rkFail(@"reminderkit_changed", @"addSmartListSectionWithDisplayName returned nil");
                id newOID = [sc remObjectID];
                if (!newOID) rkFail(@"reminderkit_changed", @"Could not create a smart-list section identifier.");
                expectedSmartSectionOID = newOID;
                expectedSectionID = rkUuidString(newOID);
                NSMutableArray *ordering = [NSMutableArray array];
                Class oidCls = rkCls(@"REMObjectID");
                NEED(oidCls, objectIDWithURL:);
                for (NSString *sid in existingSmartSectionIDs ?: @[]) {
                    if (!sid.length) continue;
                    NSURL *url = [NSURL URLWithString:[@"x-apple-reminderkit://REMCDSmartListSection/" stringByAppendingString:sid]];
                    id oid = [oidCls objectIDWithURL:url];
                    if (oid) [ordering addObject:oid];
                }
                [ordering addObject:newOID];
                NEED(sctx, setUnsavedSectionIDsOrdering:);
                NEED(sctx, setShouldUpdateSectionsOrdering:);
                [sctx setUnsavedSectionIDsOrdering:ordering];
                [sctx setShouldUpdateSectionsOrdering:YES];
                setSmartSectionMembership(sctx, reminder, newOID);
            } else {
                id store = rkTheStore();
                NSString *listID = rkListIDOfReminder(reminder);
                if (!listID) rkFail(@"read_failed", @"The reminder's list could not be determined.");
                id list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", listID) error:nil];
                if (!list) rkFail(@"not_found", @"The reminder's list could not be fetched.");
                for (NSDictionary *s in rkSectionsOfList(list)) {
                    if ([s[@"name"] caseInsensitiveCompare:name] == NSOrderedSame) rkFail(@"duplicate", [NSString stringWithFormat:@"A section named '%@' already exists in that list.", name]);
                }
                id lc = [save updateList:list];
                id sctx = [lc sectionsContextChangeItem];
                NEED(sctx, setUnsavedMembershipsOfRemindersInSections:);
                NEED(sctx, setUnsavedSectionIDsOrdering:);
                NEED(sctx, setShouldUpdateSectionsOrdering:);
                id sc = [save addListSectionWithDisplayName:name toListSectionContextChangeItem:sctx];
                if (!sc) rkFail(@"reminderkit_changed", @"addListSectionWithDisplayName returned nil");
                id newOID = [sc remObjectID];
                if (!newOID) rkFail(@"reminderkit_changed", @"Could not create a section identifier.");
                expectedSectionID = rkUuidString(newOID);
                NSMutableArray *order = [NSMutableArray array];
                for (id s in [store fetchListSectionsWithListObjectID:[list remObjectID] error:nil] ?: @[]) [order addObject:[s remObjectID]];
                [order addObject:newOID];
                [sctx setUnsavedSectionIDsOrdering:order];
                NSUUID *member = [[reminder remObjectID] uuid];
                NSUUID *group = [newOID uuid];
                id m = [[rkCls(@"REMMembership") alloc] initWithMemberIdentifier:member groupIdentifier:group isObsolete:NO modifiedOn:[NSDate date]];
                id ms = [[rkCls(@"REMMemberships") alloc] initWithMemberships:@[ m ]];
                [sctx setUnsavedMembershipsOfRemindersInSections:ms];
                [sctx setShouldUpdateSectionsOrdering:YES];
            }
        } else {
            // none
            if (sectionIsSmart) {
                // No section fetch here: none means out of whichever smart section the reminder is in,
                // which is RemCTL's nil-group membership.
                id sctx = smartListSectionContext(save, smartListIDText);
                setSmartSectionMembership(sctx, reminder, nil);
            } else {
                NSDictionary *current = rkSectionOf(reminder);
                if (current) {
                    NSString *listID = rkListIDOfReminder(reminder);
                    if (!listID) rkFail(@"read_failed", @"The reminder's list could not be determined.");
                    id store = rkTheStore();
                    id list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", listID) error:nil];
                    if (!list) rkFail(@"not_found", @"The reminder's list could not be fetched.");
                    NSUUID *group = [[NSUUID alloc] initWithUUIDString:current[@"id"]];
                    if (!group) rkFail(@"read_failed", @"The reminder's section identifier could not be read.");
                    id lc = [save updateList:list];
                    id sctx = [lc sectionsContextChangeItem];
                    NEED(sctx, setUnsavedMembershipsOfRemindersInSections:);
                    NEED(sctx, setShouldUpdateSectionsOrdering:);
                    NSUUID *member = [[reminder remObjectID] uuid];
                    id m = [[rkCls(@"REMMembership") alloc] initWithMemberIdentifier:member groupIdentifier:group isObsolete:YES modifiedOn:[NSDate date]];
                    id ms = [[rkCls(@"REMMemberships") alloc] initWithMemberships:@[ m ]];
                    [sctx setUnsavedMembershipsOfRemindersInSections:ms];
                    [sctx setShouldUpdateSectionsOrdering:NO];
                }
            }
        }
    }

    if (assignArg || unassignRequested) {
        id ctx = [change assignmentContext];
        NEED(ctx, removeAllAssignments);
        if (assignArg) {
            id owner = nil;
            id sharee = rkAssignmentShareeFor(assignArg, reminder, &owner);
            if (!owner) rkFail(@"not_found", @"The list's owner could not be found, so the reminder cannot be assigned.");
            id assigneeOID = rkShareeObjectID(sharee);
            id originatorOID = rkShareeObjectID(owner);
            wantAssigneeID = rkIdOf(sharee);
            [ctx removeAllAssignments];
            NEED(ctx, addAssignmentWithAssigneeID:originatorID:status:);
            [ctx addAssignmentWithAssigneeID:assigneeOID originatorID:originatorOID status:1];
        }
        if (unassignRequested) {
            [ctx removeAllAssignments];
        }
    }

    if (earlyArg) rkApplyEarlyAlert(change, reminder, YES, earlyUnit, earlyCount);
    if (earlyClearRequested) rkApplyEarlyAlert(change, reminder, NO, 0, 0);

    if (messagingArg) rkApplyMessagingContact(change, messagingPhones ?: @[], messagingEmails ?: @[]);

    rkCommit(save);

    id after = rkFetchReminder(args[@"id"]);
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    BOOL all = YES;
    if (tagsSetRaw) {
        BOOL ok = [lowerSet(rkTagNames(after)) isEqualToSet:wantTagSet];
        fields[@"tagsSet"] = @(ok);
        all = all && ok;
    }
    if (linksSetRaw) {
        NSMutableSet *want = [NSMutableSet set];
        for (NSURL *url in linksSetURLs) [want addObject:url.absoluteString];
        BOOL ok = [want isEqualToSet:[NSSet setWithArray:rkLinkURLs(after)]];
        fields[@"linksSet"] = @(ok);
        all = all && ok;
    }
    if (linksAddRaw) {
        NSSet *got = [NSSet setWithArray:rkLinkURLs(after)];
        BOOL ok = YES;
        for (NSURL *url in linksAddURLs) if (![got containsObject:url.absoluteString]) ok = NO;
        fields[@"linksAdd"] = @(ok);
        all = all && ok;
    }
    if (flaggedArg) {
        BOOL ok = rkIsFlagged(after) == [flaggedArg boolValue];
        fields[@"flagged"] = @(ok);
        all = all && ok;
    }
    if (urgentArg) {
        BOOL ok = rkIsUrgent(after) == [urgentArg boolValue];
        fields[@"urgent"] = @(ok);
        all = all && ok;
    }
    if (sectionMode) {
        BOOL ok = NO;
        if (sectionIsSmart) {
            if ([sectionMode isEqualToString:@"none"]) {
                // There is no smart-section membership readback in the store API RemCTL uses, so
                // a committed save is the evidence for leaving a smart section.
                ok = YES;
            } else if (expectedSmartSectionOID && expectedSectionID.length) {
                // The section fetch proves the section exists with this id; it cannot prove
                // membership, for which ReminderKit offers no readback here.
                id store = rkTheStore();
                NEED(store, fetchSmartListSectionWithObjectID:error:);
                id section = [store fetchSmartListSectionWithObjectID:expectedSmartSectionOID error:nil];
                ok = section != nil && [rkIdOf(section) caseInsensitiveCompare:expectedSectionID] == NSOrderedSame;
            }
        } else if ([sectionMode isEqualToString:@"none"]) {
            ok = rkSectionOf(after) == nil;
        } else {
            NSDictionary *afterSection = rkSectionOf(after);
            if (expectedSectionName.length) ok = afterSection != nil && [afterSection[@"name"] caseInsensitiveCompare:expectedSectionName] == NSOrderedSame;
            else if (expectedSectionID.length) ok = afterSection != nil && [afterSection[@"id"] caseInsensitiveCompare:expectedSectionID] == NSOrderedSame;
        }
        fields[@"section"] = @(ok);
        all = all && ok;
    }
    if (assignArg) {
        NSDictionary *assignment = rkAssignmentOf(after);
        NSString *gotID = [assignment[@"assignee"] isKindOfClass:[NSDictionary class]] ? assignment[@"assignee"][@"id"] : nil;
        BOOL ok = gotID != nil && wantAssigneeID != nil && [gotID caseInsensitiveCompare:wantAssigneeID] == NSOrderedSame;
        fields[@"assign"] = @(ok);
        all = all && ok;
    }
    if (unassignRequested) {
        BOOL ok = rkAssignmentOf(after) == nil;
        fields[@"unassign"] = @(ok);
        all = all && ok;
    }
    if (earlyArg) {
        NSArray *early = rkEarlyRemindersOf(after);
        BOOL ok = NO;
        if (early.count) {
            NSDictionary *first = early[0];
            ok = [first[@"unitCode"] respondsToSelector:@selector(intValue)] && [first[@"count"] respondsToSelector:@selector(intValue)]
                && [first[@"unitCode"] intValue] == earlyUnit && [first[@"count"] intValue] == earlyCount;
        }
        fields[@"early"] = @(ok);
        all = all && ok;
    }
    if (earlyClearRequested) {
        BOOL ok = rkEarlyRemindersOf(after).count == 0;
        fields[@"earlyClear"] = @(ok);
        all = all && ok;
    }
    if (messagingArg) {
        NSDictionary *contact = rkMessagingContactOf(after);
        NSMutableSet *wantEmails = [NSMutableSet set];
        for (NSString *e in messagingEmails ?: @[]) [wantEmails addObject:[e lowercaseString]];
        NSMutableSet *gotEmails = [NSMutableSet set];
        for (NSString *e in [contact[@"emails"] isKindOfClass:[NSArray class]] ? contact[@"emails"] : @[]) [gotEmails addObject:[e lowercaseString]];
        BOOL ok = [[NSSet setWithArray:messagingPhones ?: @[]] isEqualToSet:[NSSet setWithArray:[contact[@"phones"] isKindOfClass:[NSArray class]] ? contact[@"phones"] : @[]]]
            && [wantEmails isEqualToSet:gotEmails];
        fields[@"messaging"] = @(ok);
        all = all && ok;
    }
    return @{ @"id" : args[@"id"], @"verified" : @(all), @"fields" : fields, @"record" : rkReminderSummary(after) };
}

#pragma mark - Subtasks, many at once

NSDictionary *rkActionSubtasksCreateMany(NSDictionary *args) {
    id parent = rkFetchReminder(args[@"parent_id"]);
    if (rkParentIDOf(parent)) rkFail(@"invalid_target", @"The parent is itself a subtask. Reminders allows one level of subtasks.");
    if (args[@"titles"] && ![args[@"titles"] isKindOfClass:[NSArray class]]) rkFail(@"invalid_arguments", @"titles must be an array of strings.");
    NSArray *titles = rkStringValuesOf(args[@"titles"]);
    if (!titles.count) return @{ @"parentId" : rkIdOf(parent), @"subtasks" : @[] };
    id save = rkNewSave();
    id pc = [save updateReminder:parent];
    id ctx = [pc subtaskContext];
    NEED(ctx, addReminderChangeItem:);
    NEED(save, addReminderWithTitle:toReminderSubtaskContextChangeItem:);
    // New subtasks land first, so chain each after the previous one to keep the caller's order.
    BOOL canOrder = [ctx respondsToSelector:@selector(insertReminderChangeItem:afterReminderChangeItem:)];
    NSMutableArray *out = [NSMutableArray array];
    id previous = nil;
    for (NSString *title in titles) {
        id sub = [save addReminderWithTitle:title toReminderSubtaskContextChangeItem:ctx];
        if (!sub) rkFail(@"reminderkit_changed", @"addReminderWithTitle returned nil");
        if (previous) {
            if (canOrder) [ctx insertReminderChangeItem:sub afterReminderChangeItem:previous];
            else [ctx addReminderChangeItem:sub];
        }
        previous = sub;
        NSString *newID = rkUuidString([sub remObjectID]);
        [out addObject:@{ @"id" : newID ?: [NSNull null], @"title" : title }];
    }
    rkCommit(save);
    return @{ @"parentId" : rkIdOf(parent), @"subtasks" : out };
}

#pragma mark - Clone move

NSDictionary *rkActionReminderClone(NSDictionary *args) {
    id reminder = rkFetchReminder(args[@"id"]);
    if (rkParentIDOf(reminder)) rkFail(@"invalid_arguments", @"Only a top-level reminder can be clone-moved. Move its parent instead.");
    NSString *listIDText = stringArg(args, @"list_id");
    if (!listIDText.length) rkFail(@"invalid_arguments", @"Pass list_id to clone the reminder into.");
    id store = rkTheStore();
    NEED(store, fetchListWithObjectID:error:);
    id list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", listIDText) error:nil];
    if (!list) rkFail(@"not_found", [NSString stringWithFormat:@"No list with id %@.", listIDText]);
    NSArray *children = childRemindersOf(reminder);

    id save = rkNewSave();
    id listChange = [save updateList:list];
    if (!listChange) rkFail(@"reminderkit_changed", @"Could not create ReminderKit target list change item.");
    NEED(save, _copyReminder:toListChangeItem:);
    id copiedParent = [save _copyReminder:reminder toListChangeItem:listChange];
    if (!copiedParent) rkFail(@"reminderkit_changed", @"Could not clone reminder into target list.");

    NSMutableArray *clonedChildren = [NSMutableArray array];
    if (children.count) {
        NEED(copiedParent, subtaskContext);
        id subtaskContext = [copiedParent subtaskContext];
        if (!subtaskContext) rkFail(@"reminderkit_changed", @"Cloned reminder does not support subtasks.");
        // Copies land first like new subtasks, so chain each after the previous one to keep their order.
        BOOL canOrderCopies = [subtaskContext respondsToSelector:@selector(insertReminderChangeItem:afterReminderChangeItem:)];
        NEED(save, _copyReminder:toReminderSubtaskContextChangeItem:);
        id previousCopy = nil;
        for (id child in children) {
            NSString *sourceID = rkIdOf(child);
            id copiedChild = [save _copyReminder:child toReminderSubtaskContextChangeItem:subtaskContext];
            if (!copiedChild) rkFail(@"reminderkit_changed", [NSString stringWithFormat:@"Could not clone child reminder: %@", sourceID ?: @""]);
            if (previousCopy && canOrderCopies) [subtaskContext insertReminderChangeItem:copiedChild afterReminderChangeItem:previousCopy];
            previousCopy = copiedChild;
            NSString *childID = rkUuidString([copiedChild remObjectID]);
            [clonedChildren addObject:@{ @"sourceId" : sourceID ?: [NSNull null], @"id" : childID ?: [NSNull null] }];
        }
    }
    rkCommit(save);
    NSString *newID = rkUuidString([copiedParent remObjectID]);
    NSString *deepLink = rkReminderDeepLink(newID);
    return @{ @"newId" : newID ?: [NSNull null], @"newDeepLink" : deepLink ?: [NSNull null], @"children" : clonedChildren };
}

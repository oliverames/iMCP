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

    if (assignArg && unassignRequested) {
        rkFail(@"invalid_arguments", @"Pass either assign or unassign, not both.");
    }
    if (earlyArg && earlyClearRequested) {
        rkFail(@"invalid_arguments", @"Pass either early_reminder or clear_early_reminder, not both.");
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

/// The last existing subtask of `parent` in Reminders display order, or nil if none exists.
static id lastExistingSubtaskOf(id parent) {
    if (![parent respondsToSelector:@selector(subtaskContext)]) return nil;
    id subCtx = [parent subtaskContext];
    if (![subCtx respondsToSelector:@selector(fetchRemindersWithError:)]) return nil;
    NSArray *existing = [subCtx fetchRemindersWithError:nil];
    if (![existing isKindOfClass:[NSArray class]] || existing.count == 0) return nil;
    NSMutableDictionary<NSString *, id> *byUUID = [NSMutableDictionary dictionaryWithCapacity:existing.count];
    for (id sub in existing) {
        NSString *uuid = [rkIdOf(sub) uppercaseString];
        if (uuid.length) byUUID[uuid] = sub;
    }
    if (byUUID.count == 0) return nil;
    id list = [parent respondsToSelector:@selector(list)] ? [parent list] : nil;
    if ([list respondsToSelector:@selector(reminderIDsOrdering)]) {
        id ordering = [list reminderIDsOrdering];
        NSArray *ordered = [ordering respondsToSelector:@selector(array)] ? [ordering array] : nil;
        for (id candidateOID in [ordered reverseObjectEnumerator]) {
            NSString *uuid = [rkUuidString(candidateOID) uppercaseString];
            if (uuid.length && byUUID[uuid]) return byUUID[uuid];
        }
    }
    return existing.lastObject;
}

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
    // New subtasks land first, so chain after the last existing subtask (if any) to append in the caller's order.
    BOOL canOrder = [ctx respondsToSelector:@selector(insertReminderChangeItem:afterReminderChangeItem:)];
    NSMutableArray *out = [NSMutableArray array];
    id previous = nil;
    if (canOrder) {
        id lastExisting = lastExistingSubtaskOf(parent);
        if (lastExisting) previous = [save updateReminder:lastExisting];
    }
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

#pragma mark - Reorder

// The call order below follows RemCTL's move_reminder_in_list, move_reminder_in_hierarchy
// (subtask reorder), and set_smart_list_manual_order in remctl-private.m.

static NSString *uuidStringOfOID(id oid) {
    if (!oid || ![oid respondsToSelector:@selector(uuid)]) return nil;
    id u = [oid uuid];
    return [u isKindOfClass:[NSUUID class]] ? [u UUIDString] : nil;
}

static NSInteger indexOfID(NSArray *ids, NSString *want) {
    if (!want.length) return -1;
    for (NSUInteger i = 0; i < ids.count; i++) {
        id v = ids[i];
        if ([v isKindOfClass:[NSString class]] && [v caseInsensitiveCompare:want] == NSOrderedSame) return (NSInteger)i;
    }
    return -1;
}

static NSString *sectionIDOfReminder(id reminder) {
    id v = rkSectionOf(reminder)[@"id"];
    return [v isKindOfClass:[NSString class]] && [v length] ? v : nil;
}

static BOOL sameSectionID(NSString *a, NSString *b) {
    if (!a || !b) return a == nil && b == nil;
    return [a caseInsensitiveCompare:b] == NSOrderedSame;
}

/// Whether `candidate` sits in the same sibling group as the moving reminder: the same parent
/// for a subtask, otherwise the same list, top level, and section.
static BOOL isSiblingReminder(id candidate, NSString *parentID, NSString *listID, NSString *sectionID) {
    NSString *candidateParent = rkParentIDOf(candidate);
    if (parentID) return candidateParent && [candidateParent caseInsensitiveCompare:parentID] == NSOrderedSame;
    if (candidateParent) return NO;
    NSString *candidateList = rkListIDOfReminder(candidate);
    if (!candidateList || !listID || [candidateList caseInsensitiveCompare:listID] != NSOrderedSame) return NO;
    return sameSectionID(sectionIDOfReminder(candidate), sectionID);
}

/// The list's current reminder order, as fetched object ids (RemCTL reads REMList.reminderIDsOrdering).
static NSArray *listOrderedIDs(id list) {
    NEED(list, reminderIDsOrdering);
    id ordering = [list reminderIDsOrdering];
    if (!ordering) return @[];
    if ([ordering isKindOfClass:[NSArray class]]) return ordering;
    NEED(ordering, array);
    id ids = [ordering array];
    return [ids isKindOfClass:[NSArray class]] ? ids : @[];
}

/// The sibling ids of a list in display order, read back from a fresh list fetch.
static NSArray *siblingOrderIDs(id list, NSString *parentID, NSString *listID, NSString *sectionID) {
    id store = rkTheStore();
    NEED(store, fetchReminderWithObjectID:error:);
    NSMutableArray *out = [NSMutableArray array];
    for (id oid in listOrderedIDs(list)) {
        NSString *candidateID = uuidStringOfOID(oid);
        if (!candidateID.length) continue;
        id candidate = [store fetchReminderWithObjectID:oid error:nil];
        if (!candidate) continue;
        if (isSiblingReminder(candidate, parentID, listID, sectionID)) [out addObject:candidateID];
    }
    return out;
}

static BOOL moveVerified(NSArray *order, NSString *selfID, NSString *mode, NSString *targetID) {
    NSInteger idx = indexOfID(order, selfID);
    if (idx < 0) return NO;
    if ([mode isEqualToString:@"first"]) return idx == 0;
    if ([mode isEqualToString:@"last"]) return idx == (NSInteger)order.count - 1;
    NSInteger targetIdx = indexOfID(order, targetID);
    if (targetIdx < 0) return NO;
    return [mode isEqualToString:@"before"] ? idx == targetIdx - 1 : idx == targetIdx + 1;
}

static id fetchCustomSmartListOrNil(NSString *smartListIDText) {
    Class cls = rkCls(@"REMObjectID");
    NEED(cls, objectIDWithURL:);
    NSURL *url = [NSURL URLWithString:[@"x-apple-reminderkit://REMCDSmartList/" stringByAppendingString:smartListIDText]];
    id oid = [cls objectIDWithURL:url];
    if (!oid) rkFail(@"reminderkit_changed", @"Could not build a ReminderKit smart-list identifier.");
    id store = rkTheStore();
    NEED(store, fetchCustomSmartListWithObjectID:error:);
    return [store fetchCustomSmartListWithObjectID:oid error:nil];
}

/// The manual ordering of a custom smart list, through its storage (RemCTL reads the same
/// REMManualOrdering from the hint record; ReminderKit exposes it here).
static id manualOrderingOfSmartList(id smartList) {
    NEED(smartList, storage);
    id storage = [smartList storage];
    NEED(storage, manualOrdering);
    return [storage manualOrdering];
}

static NSArray *topLevelIDStrings(id manualOrdering) {
    NEED(manualOrdering, topLevelElementIDs);
    NSMutableArray *out = [NSMutableArray array];
    for (id oid in [manualOrdering topLevelElementIDs] ?: @[]) {
        NSString *uuid = [oid isKindOfClass:[NSString class]] ? oid : uuidStringOfOID(oid);
        if (uuid.length) [out addObject:uuid];
    }
    return out;
}

static id reminderOIDFromURLString(NSString *uuidText) {
    Class cls = rkCls(@"REMObjectID");
    NEED(cls, objectIDWithURL:);
    NSURL *url = [NSURL URLWithString:[@"x-apple-reminderkit://REMCDReminder/" stringByAppendingString:uuidText]];
    id oid = [cls objectIDWithURL:url];
    if (!oid) rkFail(@"reminderkit_changed", @"Could not build a ReminderKit reminder identifier.");
    return oid;
}

static NSDictionary *moveOrderInSmartList(id reminder, NSString *idText, NSString *mode, NSString *targetIDText, NSString *smartListIDText) {
    (void)reminder;
    id smartList = fetchCustomSmartListOrNil(smartListIDText);
    if (!smartList) rkFail(@"not_found", [NSString stringWithFormat:@"No custom smart list with id %@.", smartListIDText]);
    id manualOrdering = manualOrderingOfSmartList(smartList);
    if (!manualOrdering) rkFail(@"invalid_arguments", @"This smart list has no manual order yet. Reorder one reminder in Reminders.app once, then retry.");
    NEED(manualOrdering, secondaryLevelElementIDsByTopLevelElementID);
    NSArray *currentOrder = topLevelIDStrings(manualOrdering);
    NSInteger selfIdx = indexOfID(currentOrder, idText);
    if (selfIdx < 0) rkFail(@"invalid_arguments", [NSString stringWithFormat:@"%@ has no persisted position in that smart list.", idText]);
    BOOL anchored = [mode isEqualToString:@"before"] || [mode isEqualToString:@"after"];
    if (anchored && indexOfID(currentOrder, targetIDText) < 0) {
        rkFail(@"invalid_arguments", [NSString stringWithFormat:@"%@ has no persisted position in that smart list to move relative to.", targetIDText]);
    }
    id listType = rkSafeValue(manualOrdering, @"listType");
    if ([listType respondsToSelector:@selector(intValue)] && [listType intValue] != 2) {
        rkFail(@"invalid_arguments", @"Only custom smart-list manual ordering is supported.");
    }
    NEED(smartList, account);
    id account = [smartList account];
    if (!account) account = rkPrimaryAccount();
    NEED(account, remObjectID);

    NSMutableArray *newOrder = [currentOrder mutableCopy];
    NSString *selfID = newOrder[selfIdx];
    [newOrder removeObjectAtIndex:(NSUInteger)selfIdx];
    NSUInteger insertIdx;
    if ([mode isEqualToString:@"first"]) insertIdx = 0;
    else if ([mode isEqualToString:@"last"]) insertIdx = newOrder.count;
    else {
        NSInteger targetIdx = indexOfID(newOrder, targetIDText);
        insertIdx = (NSUInteger)(targetIdx + ([mode isEqualToString:@"after"] ? 1 : 0));
    }
    [newOrder insertObject:selfID atIndex:insertIdx];

    NSMutableArray *newOrderOIDs = [NSMutableArray array];
    for (NSString *uuid in newOrder) [newOrderOIDs addObject:reminderOIDFromURLString(uuid)];
    id secondary = [manualOrdering secondaryLevelElementIDsByTopLevelElementID];
    if (![secondary isKindOfClass:[NSDictionary class]]) secondary = @{};

    NEED(manualOrdering, remObjectID);
    Class manualOrderingClass = rkCls(@"REMManualOrdering");
    id manualOrderingAlloc = [manualOrderingClass alloc];
    NEED(manualOrderingAlloc, initWithObjectID:listType:listID:topLevelElementIDs:secondaryLevelElementIDsByTopLevelElementID:uncommitedElementsAccountID:modifiedDate:);
    id newManualOrdering = [manualOrderingAlloc initWithObjectID:[manualOrdering remObjectID]
        listType:(short)2
        listID:smartListIDText
        topLevelElementIDs:newOrderOIDs
        secondaryLevelElementIDsByTopLevelElementID:secondary
        uncommitedElementsAccountID:[account remObjectID]
        modifiedDate:[NSDate date]];
    if (!newManualOrdering) rkFail(@"reminderkit_changed", @"Could not create ReminderKit manual ordering.");

    id save = rkNewSave();
    id change = [save updateSmartList:smartList];
    if (!change) rkFail(@"reminderkit_changed", @"Could not create a ReminderKit smart-list change item.");
    NEED(change, updateManualOrdering:);
    [change updateManualOrdering:newManualOrdering];
    rkCommit(save);

    id smartAfter = fetchCustomSmartListOrNil(smartListIDText);
    NSArray *order = smartAfter ? topLevelIDStrings(manualOrderingOfSmartList(smartAfter)) : @[];
    return @{ @"id" : idText, @"verified" : @(moveVerified(order, idText, mode, targetIDText)), @"order" : order };
}

NSDictionary *rkActionReminderMoveOrder(NSDictionary *args) {
    NSString *idText = stringArg(args, @"id");
    NSString *mode = stringArg(args, @"mode");
    NSString *targetIDText = stringArg(args, @"target_id");
    NSString *smartListIDText = stringArg(args, @"smart_list_id") ?: stringArg(args, @"smartListID") ?: stringArg(args, @"smartListId");
    if (!idText.length) rkFail(@"invalid_arguments", @"Pass id to reorder.");
    if (![mode isEqualToString:@"first"] && ![mode isEqualToString:@"last"] && ![mode isEqualToString:@"before"] && ![mode isEqualToString:@"after"]) {
        rkFail(@"invalid_arguments", @"mode must be first, last, before, or after.");
    }
    BOOL anchored = [mode isEqualToString:@"before"] || [mode isEqualToString:@"after"];
    if (anchored) {
        if (!targetIDText.length) rkFail(@"invalid_arguments", @"Pass target_id for before or after.");
        if ([targetIDText caseInsensitiveCompare:idText] == NSOrderedSame) rkFail(@"invalid_arguments", @"A reminder cannot be positioned relative to itself.");
    }
    id reminder = rkFetchReminder(idText);
    if (smartListIDText.length) return moveOrderInSmartList(reminder, idText, mode, targetIDText, smartListIDText);

    NSString *parentID = rkParentIDOf(reminder);
    NSString *listID = rkListIDOfReminder(reminder);
    if (!listID) rkFail(@"read_failed", @"The reminder's list could not be determined.");
    id store = rkTheStore();
    NEED(store, fetchListWithObjectID:error:);
    id list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", listID) error:nil];
    if (!list) rkFail(@"not_found", @"The reminder's list could not be fetched.");
    NSString *sectionID = sectionIDOfReminder(reminder);
    NSArray *orderedIDs = listOrderedIDs(list);
    NEED(store, fetchReminderWithObjectID:error:);

    id anchor = nil;
    if (anchored) {
        anchor = rkFetchReminder(targetIDText);
        if (!isSiblingReminder(anchor, parentID, listID, sectionID)) {
            rkFail(@"invalid_arguments", @"target_id must be a sibling: in the same list and section, or a subtask of the same parent.");
        }
    } else {
        NSEnumerator *enumerator = [mode isEqualToString:@"first"] ? [orderedIDs objectEnumerator] : [orderedIDs reverseObjectEnumerator];
        for (id oid in enumerator) {
            NSString *candidateID = uuidStringOfOID(oid);
            if (!candidateID.length || [candidateID caseInsensitiveCompare:idText] == NSOrderedSame) continue;
            id candidate = [store fetchReminderWithObjectID:oid error:nil];
            if (!candidate) continue;
            if (!isSiblingReminder(candidate, parentID, listID, sectionID)) continue;
            anchor = candidate;
            break;
        }
    }

    if (anchor) {
        BOOL isAfter = [mode isEqualToString:@"after"] || [mode isEqualToString:@"last"];
        id save = rkNewSave();
        if (parentID) {
            // A subtask reorders among its parent's subtasks, in its subtask context.
            id movingChange = [save updateReminder:reminder];
            id siblingChange = [save updateReminder:anchor];
            id parent = rkFetchReminder(parentID);
            id parentChange = [save updateReminder:parent];
            if (!movingChange || !siblingChange || !parentChange) rkFail(@"reminderkit_changed", @"Could not create ReminderKit ordering change items.");
            NEED(parentChange, subtaskContext);
            id subtaskContext = [parentChange subtaskContext];
            if (!subtaskContext) rkFail(@"reminderkit_changed", @"Could not create ReminderKit subtask ordering context.");
            if (isAfter) {
                NEED(subtaskContext, insertReminderChangeItem:afterReminderChangeItem:);
                [subtaskContext insertReminderChangeItem:movingChange afterReminderChangeItem:siblingChange];
            } else {
                NEED(subtaskContext, insertReminderChangeItem:beforeReminderChangeItem:);
                [subtaskContext insertReminderChangeItem:movingChange beforeReminderChangeItem:siblingChange];
            }
        } else {
            id listChange = [save updateList:list];
            id movingChange = [save updateReminder:reminder];
            id siblingChange = [save updateReminder:anchor];
            if (!listChange || !movingChange || !siblingChange) rkFail(@"reminderkit_changed", @"Could not create ReminderKit ordering change items.");
            if (isAfter) {
                NEED(listChange, insertReminderChangeItem:afterReminderChangeItem:);
                [listChange insertReminderChangeItem:movingChange afterReminderChangeItem:siblingChange];
            } else {
                NEED(listChange, insertReminderChangeItem:beforeReminderChangeItem:);
                [listChange insertReminderChangeItem:movingChange beforeReminderChangeItem:siblingChange];
            }
        }
        rkCommit(save);
    }

    id after = rkFetchReminder(idText);
    id freshList = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", listID) error:nil] ?: list;
    NSArray *order = siblingOrderIDs(freshList, rkParentIDOf(after), listID, sectionIDOfReminder(after));
    return @{ @"id" : idText, @"verified" : @(moveVerified(order, idText, mode, targetIDText)), @"order" : order };
}

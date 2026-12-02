// List sections and section membership.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
#import "ReminderKitBridgeInternal.h"

#pragma mark - Sections

NSDictionary *rkActionSections(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    id store = rkTheStore();
    if ([mode isEqualToString:@"assign"]) {
        id reminder = rkFetchReminder(args[@"id"]);
        NSString *listID = rkListIDOfReminder(reminder);
        if (!listID) rkFail(@"read_failed", @"The reminder's list could not be determined.");
        id list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", listID) error:nil];
        if (!list) rkFail(@"not_found", @"The reminder's list could not be fetched.");
        id target = rkFindSection(list, args, @"section");
        id save = rkNewSave();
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
        rkCommit(save);
        NSDictionary *after = rkSectionOf(rkFetchReminder(args[@"id"]));
        BOOL verified = [after[@"id"] isEqual:rkIdOf(target)];
        return @{ @"id" : args[@"id"], @"section" : after ?: [NSNull null], @"verified" : @(verified) };
    }

    if ([mode isEqualToString:@"unassign"]) {
        id reminder = rkFetchReminder(args[@"id"]);
        NSDictionary *current = rkSectionOf(reminder);
        // Not in a section: nothing to take it out of, and nothing is saved.
        if (!current) return @{ @"id" : args[@"id"], @"section" : [NSNull null], @"changed" : @NO, @"verified" : @YES };
        NSString *listID = rkListIDOfReminder(reminder);
        if (!listID) rkFail(@"read_failed", @"The reminder's list could not be determined.");
        id list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", listID) error:nil];
        if (!list) rkFail(@"not_found", @"The reminder's list could not be fetched.");
        NSUUID *group = [[NSUUID alloc] initWithUUIDString:current[@"id"]];
        if (!group) rkFail(@"read_failed", @"The reminder's section identifier could not be read.");
        id save = rkNewSave();
        id lc = [save updateList:list];
        id sctx = [lc sectionsContextChangeItem];
        NEED(sctx, setUnsavedMembershipsOfRemindersInSections:);
        NEED(sctx, setShouldUpdateSectionsOrdering:);
        NSUUID *member = [[reminder remObjectID] uuid];
        // An obsolete membership is how ReminderKit records that a reminder left a section.
        id m = [[rkCls(@"REMMembership") alloc] initWithMemberIdentifier:member groupIdentifier:group isObsolete:YES modifiedOn:[NSDate date]];
        id ms = [[rkCls(@"REMMemberships") alloc] initWithMemberships:@[ m ]];
        [sctx setUnsavedMembershipsOfRemindersInSections:ms];
        [sctx setShouldUpdateSectionsOrdering:NO];
        rkCommit(save);
        BOOL verified = rkSectionOf(rkFetchReminder(args[@"id"])) == nil;
        return @{ @"id" : args[@"id"], @"section" : [NSNull null], @"changed" : @YES, @"previousSection" : current, @"verified" : @(verified) };
    }

    id list = rkFindList(args);
    if ([mode isEqualToString:@"list"]) {
        return @{ @"list" : @{ @"id" : rkIdOf(list), @"name" : rkNameOf(list) }, @"sections" : rkSectionsOfList(list) };
    }
    if ([mode isEqualToString:@"create"]) {
        NSString *name = args[@"name"];
        for (NSDictionary *s in rkSectionsOfList(list)) {
            if ([s[@"name"] caseInsensitiveCompare:name] == NSOrderedSame) rkFail(@"duplicate", [NSString stringWithFormat:@"A section named '%@' already exists in that list.", name]);
        }
        id save = rkNewSave();
        id lc = [save updateList:list];
        id sctx = [lc sectionsContextChangeItem];
        NEED(sctx, setUnsavedSectionIDsOrdering:);
        id sc = [save addListSectionWithDisplayName:name toListSectionContextChangeItem:sctx];
        if (!sc) rkFail(@"reminderkit_changed", @"addListSectionWithDisplayName returned nil");
        id newID = [sc remObjectID];
        NSMutableArray *order = [NSMutableArray array];
        for (id s in [store fetchListSectionsWithListObjectID:[list remObjectID] error:nil] ?: @[]) [order addObject:[s remObjectID]];
        [order addObject:newID];
        [sctx setUnsavedSectionIDsOrdering:order];
        [sctx setShouldUpdateSectionsOrdering:YES];
        rkCommit(save);
        NSString *newUUID = rkUuidString(newID);
        BOOL verified = NO;
        for (NSDictionary *s in rkSectionsOfList(rkFindList(@{ @"list_id" : rkIdOf(list) }))) if ([s[@"id"] isEqual:newUUID]) verified = YES;
        return @{ @"sectionId" : newUUID, @"name" : name, @"verified" : @(verified) };
    }
    id section = rkFindSection(list, args, @"section");
    NSString *sid = rkIdOf(section);
    if ([mode isEqualToString:@"rename"]) {
        NSString *name = args[@"name"];
        id save = rkNewSave();
        id sc = [save updateListSection:section];
        NEED(sc, setDisplayName:);
        [sc setDisplayName:name];
        rkCommit(save);
        BOOL verified = NO;
        for (NSDictionary *s in rkSectionsOfList(list)) if ([s[@"id"] isEqual:sid] && [s[@"name"] isEqual:name]) verified = YES;
        return @{ @"sectionId" : sid, @"name" : name, @"verified" : @(verified) };
    }
    if ([mode isEqualToString:@"delete"]) {
        id save = rkNewSave();
        id sc = [save updateListSection:section];
        NEED(sc, removeFromList);
        [sc removeFromList];
        rkCommit(save);
        BOOL gone = YES;
        for (NSDictionary *s in rkSectionsOfList(list)) if ([s[@"id"] isEqual:sid]) gone = NO;
        return @{ @"sectionId" : sid, @"deleted" : @(gone), @"verified" : @(gone) };
    }
    rkFail(@"invalid_arguments", @"Unknown sections mode.");
    return nil;
}

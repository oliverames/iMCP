// List groups.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
#import "ReminderKitBridgeInternal.h"

#pragma mark - Groups

NSDictionary *rkActionGroups(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    id store = rkTheStore();
    if ([mode isEqualToString:@"list"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id l in rkAllListsAndGroups()) if (rkIsGroup(l)) [out addObject:rkGroupSummary(l)];
        return @{ @"groups" : out };
    }
    id account = rkPrimaryAccount();
    if ([mode isEqualToString:@"create"]) {
        NSString *name = args[@"name"];
        for (id l in rkAllListsAndGroups()) if (rkIsGroup(l) && [rkNameOf(l) caseInsensitiveCompare:name] == NSOrderedSame) rkFail(@"duplicate", [NSString stringWithFormat:@"A group named '%@' already exists.", name]);
        NSMutableArray *members = [NSMutableArray array];
        for (NSString *ln in args[@"add_lists"] ?: @[]) [members addObject:rkFindList(@{ @"list" : ln })];
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        NEED(ac, groupContext);
        id gctx = [ac groupContext];
        id g = [save addGroupWithName:name toAccountGroupContextChangeItem:gctx groupObjectID:nil];
        if (!g) rkFail(@"reminderkit_changed", @"addGroupWithName returned nil");
        [g setParentOwnerID:[account remObjectID]];
        NSString *gid = rkUuidString([g remObjectID]);
        id sub = [g sublistContext];
        for (id m in members) {
            id mc = [save updateList:m];
            [mc removeFromParentWithAccountChangeItem:ac];
            NEED(sub, addListChangeItem:);
            [sub addListChangeItem:mc];
        }
        rkCommit(save);
        id after = rkFindContainer(@{ @"list_id" : gid }, @"list_id", @"list", YES, @"group");
        NSArray *kids = rkChildLists(after);
        BOOL verified = (kids.count == members.count);
        return @{ @"group" : rkGroupSummary(after), @"verified" : @(verified) };
    }
    id group = rkFindContainer(args, @"group_id", @"group", YES, @"group");
    if ([mode isEqualToString:@"rename"]) {
        NSString *name = args[@"name"];
        id save = rkNewSave();
        id gc = [save updateList:group];
        NEED(gc, setName:);
        [gc setName:name];
        rkCommit(save);
        id after = [store fetchListWithObjectID:[group remObjectID] error:nil];
        return @{ @"group" : rkGroupSummary(after ?: group), @"verified" : @([rkNameOf(after) isEqual:name]) };
    }
    if ([mode isEqualToString:@"add_list"] || [mode isEqualToString:@"remove_list"]) {
        id list = rkFindList(args);
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        id lc = [save updateList:list];
        [lc removeFromParentWithAccountChangeItem:ac];
        if ([mode isEqualToString:@"add_list"]) {
            id gc = [save updateList:group];
            id sub = [gc sublistContext];
            NEED(sub, addListChangeItem:);
            [sub addListChangeItem:lc];
        } else {
            [ac addListChangeItem:lc];
        }
        rkCommit(save);
        BOOL inGroup = NO;
        for (NSDictionary *c in rkChildLists([store fetchListWithObjectID:[group remObjectID] error:nil] ?: group)) if ([c[@"id"] isEqual:rkIdOf(list)]) inGroup = YES;
        BOOL verified = [mode isEqualToString:@"add_list"] ? inGroup : !inGroup;
        return @{ @"group" : rkGroupSummary([store fetchListWithObjectID:[group remObjectID] error:nil] ?: group), @"verified" : @(verified) };
    }
    if ([mode isEqualToString:@"delete"]) {
        // The child lists are moved out and checked in a save of their own. The group is removed
        // only after they read back at the top level, so a failure here never deletes their group.
        NSArray *kids = rkFetchChildListObjects(group);
        if (kids.count > 0) {
            id moveSave = rkNewSave();
            id moveAccount = [moveSave updateAccount:account];
            for (id child in kids) {
                id cc = [moveSave updateList:child];
                NEED(cc, removeFromParentWithAccountChangeItem:);
                [cc removeFromParentWithAccountChangeItem:moveAccount];
                [moveAccount addListChangeItem:cc];
            }
            rkCommit(moveSave);
            NEED(store, fetchListWithObjectID:error:);
            for (id child in kids) {
                id moved = [store fetchListWithObjectID:[child remObjectID] error:nil];
                if (!moved || rkSafeValue(moved, @"parentListID") != nil) {
                    rkFail(@"delete_refused", [NSString stringWithFormat:@"The list '%@' could not be confirmed at the top level after being moved out of the group, so the group was not deleted.", rkNameOf(child)]);
                }
            }
            id regroup = [store fetchListWithObjectID:[group remObjectID] error:nil] ?: group;
            if (rkFetchChildListObjects(regroup).count > 0) {
                rkFail(@"delete_refused", @"The group still holds lists after they were moved out, so it was not deleted.");
            }
        }
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        id gc = [save updateList:group];
        [gc removeFromParentWithAccountChangeItem:ac];
        rkCommit(save);
        BOOL gone = YES;
        for (id l in rkAllListsAndGroups()) if ([rkIdOf(l) isEqual:rkIdOf(group)]) gone = NO;
        return @{ @"deleted" : @(gone), @"verified" : @(gone), @"note" : @"Child lists were moved to the top level." };
    }
    rkFail(@"invalid_arguments", @"Unknown groups mode.");
    return nil;
}

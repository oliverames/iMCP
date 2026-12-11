// List groups.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
//
// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec.
// See THIRD-PARTY-NOTICES.md. They are the group membership changes (remctl-private.m, "set_list_parent_group").
#import "ReminderKitBridgeInternal.h"

#pragma mark - Moving a list into or out of a group

/// Queues taking a list out of whatever holds it and putting it in a group, in the caller's save.
void rkQueueMoveIntoGroup(id save, id accountChange, id listChange, id group) {
    NEED(listChange, removeFromParentWithAccountChangeItem:);
    [listChange removeFromParentWithAccountChangeItem:accountChange];
    id gc = [save updateList:group];
    id sub = [gc sublistContext];
    NEED(sub, addListChangeItem:);
    [sub addListChangeItem:listChange];
}

/// Queues taking a list out of its group and back to the top level, in the caller's save.
void rkQueueMoveToTopLevel(id accountChange, id listChange) {
    NEED(listChange, removeFromParentWithAccountChangeItem:);
    [listChange removeFromParentWithAccountChangeItem:accountChange];
    NEED(accountChange, addListChangeItem:);
    [accountChange addListChangeItem:listChange];
}

static NSArray *idsOf(NSArray *rows) {
    NSMutableArray *ids = [NSMutableArray array];
    for (NSDictionary *r in rows) [ids addObject:[r[@"id"] lowercaseString]];
    return ids;
}

#pragma mark - Groups

NSDictionary *rkActionGroups(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    id store = rkTheStore();
    if ([mode isEqualToString:@"list"]) {
        BOOL counts = [args[@"counts"] boolValue];
        NSMutableArray *out = [NSMutableArray array];
        for (id l in rkAllListsAndGroups()) {
            if (!rkIsGroup(l)) continue;
            [out addObject:@{ @"id" : rkIdOf(l), @"name" : rkNameOf(l), @"lists" : rkChildListsDetailed(l, counts) }];
        }
        return @{ @"groups" : out };
    }
    if ([mode isEqualToString:@"get"]) {
        id g = rkFindContainer(args, @"group_id", @"group", YES, @"group");
        return @{ @"group" : @{ @"id" : rkIdOf(g), @"name" : rkNameOf(g), @"lists" : rkChildListsDetailed(g, YES) } };
    }
    if ([mode isEqualToString:@"create"]) {
        id account = rkPrimaryAccount();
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
    id account = ([group respondsToSelector:@selector(account)] ? [group account] : nil) ?: rkPrimaryAccount();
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
        if ([mode isEqualToString:@"add_list"]) rkQueueMoveIntoGroup(save, ac, lc, group);
        else rkQueueMoveToTopLevel(ac, lc);
        rkCommit(save);
        BOOL inGroup = NO;
        for (NSDictionary *c in rkChildLists([store fetchListWithObjectID:[group remObjectID] error:nil] ?: group)) if ([c[@"id"] isEqual:rkIdOf(list)]) inGroup = YES;
        BOOL verified = [mode isEqualToString:@"add_list"] ? inGroup : !inGroup;
        return @{ @"group" : rkGroupSummary([store fetchListWithObjectID:[group remObjectID] error:nil] ?: group), @"verified" : @(verified) };
    }
    if ([mode isEqualToString:@"move_list"]) {
        // Reorders the group's lists with ReminderKit's own insert-before and insert-after on the group's
        // sublist context. RemCTL takes every list out and puts them back instead; that moves lists in and out of
        // the group, so this doesn't. `verified` says whether the new order read back as asked.
        NSArray *kids = rkFetchChildListObjects(group);
        NSString *movedID = rkIdOf(rkFindList(args));
        id moved = nil;
        NSMutableArray *others = [NSMutableArray array];
        for (id k in kids) {
            if ([rkIdOf(k) caseInsensitiveCompare:movedID] == NSOrderedSame) moved = k;
            else [others addObject:k];
        }
        if (!moved) rkFail(@"not_in_group", @"That list is not in the group. Add it with add_list first.");
        NSString *position = args[@"position"];
        id sibling = nil;
        BOOL placeAfter = NO;
        if ([position isEqualToString:@"first"]) {
            sibling = others.firstObject;
        } else if ([position isEqualToString:@"last"]) {
            sibling = others.lastObject;
            placeAfter = YES;
        } else if ([position isEqualToString:@"before"] || [position isEqualToString:@"after"]) {
            placeAfter = [position isEqualToString:@"after"];
            id named = rkFindContainer(args, @"sibling_id", @"sibling", NO, @"list");
            for (id o in others) if ([rkIdOf(o) caseInsensitiveCompare:rkIdOf(named)] == NSOrderedSame) sibling = o;
            if (!sibling) rkFail(@"invalid_arguments", @"The sibling must be a different list in the same group.");
        } else {
            rkFail(@"invalid_arguments", @"position must be first, last, before, or after.");
        }
        NSMutableArray *expected = [NSMutableArray array];
        for (id o in others) [expected addObject:[rkIdOf(o) lowercaseString]];
        if (sibling) {
            NSUInteger at = [expected indexOfObject:[rkIdOf(sibling) lowercaseString]];
            [expected insertObject:[movedID lowercaseString] atIndex:placeAfter ? at + 1 : at];
        } else {
            [expected addObject:[movedID lowercaseString]];
        }
        NSArray *current = idsOf(rkChildListsDetailed(group, NO));
        if ([current isEqualToArray:expected]) {
            return @{ @"group" : rkGroupSummary(group), @"changed" : @NO, @"verified" : @YES };
        }
        id save = rkNewSave();
        id gc = [save updateList:group];
        id sub = [gc sublistContext];
        id mc = [save updateList:moved];
        id sc = [save updateList:sibling];
        if (placeAfter) {
            NEED(sub, insertListChangeItem:afterListChangeItem:);
            [sub insertListChangeItem:mc afterListChangeItem:sc];
        } else {
            NEED(sub, insertListChangeItem:beforeListChangeItem:);
            [sub insertListChangeItem:mc beforeListChangeItem:sc];
        }
        rkCommit(save);
        id regroup = [store fetchListWithObjectID:[group remObjectID] error:nil] ?: group;
        BOOL verified = [idsOf(rkChildListsDetailed(regroup, NO)) isEqualToArray:expected];
        return @{ @"group" : rkGroupSummary(regroup), @"changed" : @YES, @"verified" : @(verified) };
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

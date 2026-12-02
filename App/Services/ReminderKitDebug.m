// DEBUG helpers for the live self-test only.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
#import "ReminderKitBridgeInternal.h"
#if DEBUG
#import <EventKit/EventKit.h>


#pragma mark - DEBUG helpers for the self-test only

NSDictionary *rkActionDebug(NSString *action, NSDictionary *args) {
    id store = rkTheStore();
    if ([action isEqualToString:@"debug.accounts"] || [action isEqualToString:@"debug.eventkit_has_reminder"]) goto skipAccount;
    skipAccount:;
    id account = [action isEqualToString:@"debug.accounts"] ? nil : rkPrimaryAccount();
    if ([action isEqualToString:@"debug.create_list"]) {
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        id change = [save addListWithName:args[@"name"] toAccountChangeItem:ac listObjectID:nil];
        [change setParentOwnerID:[account remObjectID]];
        [ac addListChangeItem:change];
        rkCommit(save);
        return @{ @"id" : rkUuidString([change remObjectID]) };
    }
    if ([action isEqualToString:@"debug.create_reminder"]) {
        id list = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", args[@"list_id"]) error:nil];
        id save = rkNewSave();
        id lc = [save updateList:list];
        id rc = [save addReminderWithTitle:args[@"title"] toListChangeItem:lc];
        NSString *rid = rkUuidString([rc remObjectID]);
        rkCommit(save);
        return @{ @"id" : rid };
    }
    if ([action isEqualToString:@"debug.delete_reminder"]) {
        // Delete the way iMCP's own reminders_delete does: through EventKit, which sends it to Recently Deleted.
        EKEventStore *es = [EKEventStore new];
        EKReminder *item = (EKReminder *)[es calendarItemWithIdentifier:args[@"id"]];
        if (!item) rkFail(@"not_found", @"EventKit does not know that reminder.");
        NSError *e = nil;
        if (![es removeReminder:item commit:YES error:&e]) rkFail(@"delete_failed", rkErrText(e));
        return @{};
    }
    if ([action isEqualToString:@"debug.delete_list"]) {
        id l = [store fetchListWithObjectID:rkObjectIDFor(@"REMList", args[@"list_id"]) error:nil];
        if (!l) return @{ @"gone" : @YES };
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        id c = [save updateList:l];
        [c removeFromParentWithAccountChangeItem:ac];
        rkCommit(save);
        return @{ @"gone" : @YES };
    }
    if ([action isEqualToString:@"debug.leftovers"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id l in rkAllListsAndGroups()) if ([rkNameOf(l) hasPrefix:@"iMCP test"]) [out addObject:@{ @"kind" : rkIsGroup(l) ? @"group" : @"list", @"name" : rkNameOf(l), @"id" : rkIdOf(l) }];
        for (id l in rkCustomSmartLists()) if ([rkNameOf(l) hasPrefix:@"iMCP test"]) [out addObject:@{ @"kind" : @"smart", @"name" : rkNameOf(l), @"id" : rkIdOf(l) }];
        for (id l in rkTemplates()) if ([rkNameOf(l) hasPrefix:@"iMCP test"]) [out addObject:@{ @"kind" : @"template", @"name" : rkNameOf(l), @"id" : rkIdOf(l) }];
        return @{ @"leftovers" : out };
    }
    if ([action isEqualToString:@"debug.accounts"]) {
        NSMutableArray *out = [NSMutableArray array];
        NSError *e = nil;
        NSArray *all = [store fetchAccountsWithError:&e];
        for (id a in all ?: @[]) [out addObject:@{ @"id" : rkIdOf(a), @"type" : [NSString stringWithFormat:@"%@", rkSafeValue(a, @"type") ?: @"?"], @"name" : rkNameOf(a), @"inactive" : [NSString stringWithFormat:@"%@", rkSafeValue(a, @"inactive") ?: @"?"] }];
        NSError *e2 = nil;
        id prim = [store fetchPrimaryActiveCloudKitAccountWithError:&e2];
        return @{ @"auth" : @([EKEventStore authorizationStatusForEntityType:EKEntityTypeReminder]), @"accounts" : out, @"accountsErr" : e ? rkErrText(e) : [NSNull null], @"primary" : prim ? rkIdOf(prim) : [NSNull null], @"primaryErr" : e2 ? rkErrText(e2) : [NSNull null] };
    }
    if ([action isEqualToString:@"debug.describe_deleted"]) {
        id r = [store fetchReminderIncludingMarkedForDeleteWithObjectID:rkObjectIDFor(@"REMReminder", args[@"id"]) error:nil];
        id st = rkSafeValue(r, @"storage");
        return @{ @"found" : @(r != nil), @"class" : r ? NSStringFromClass([r class]) : @"", @"desc" : [r description] ?: @"", @"listID" : [NSString stringWithFormat:@"%@", rkSafeValue(st, @"listID")], @"listKey" : [NSString stringWithFormat:@"%@", rkSafeValue(r, @"listID")], @"list" : [NSString stringWithFormat:@"%@", rkSafeValue(r, @"list")] };
    }
    if ([action isEqualToString:@"debug.eventkit_has_reminder"]) {
        EKEventStore *es = [EKEventStore new];
        EKCalendarItem *item = [es calendarItemWithIdentifier:args[@"id"]];
        return @{ @"found" : @(item != nil), @"title" : item.title ?: [NSNull null] };
    }
    rkFail(@"unknown_action", action);
    return nil;
}

#endif

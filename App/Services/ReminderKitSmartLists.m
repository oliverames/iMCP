// Custom smart lists and templates.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
#import "ReminderKitBridgeInternal.h"

#pragma mark - Smart lists

NSDictionary *rkActionSmartLists(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    if ([mode isEqualToString:@"list"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id s in rkCustomSmartLists()) [out addObject:rkSmartSummary(s)];
        return @{ @"smartLists" : out };
    }
    id account = rkPrimaryAccount();
    if ([mode isEqualToString:@"create"]) {
        NSString *name = args[@"name"];
        for (id s in rkCustomSmartLists()) if ([rkNameOf(s) caseInsensitiveCompare:name] == NSOrderedSame) rkFail(@"duplicate", [NSString stringWithFormat:@"A smart list named '%@' already exists.", name]);
        id caps = [account capabilities];
        if (![caps respondsToSelector:@selector(supportsCustomSmartLists)] || ![caps supportsCustomSmartLists]) rkFail(@"unsupported", @"The active account does not support custom smart lists.");
        NSData *filter = [NSJSONSerialization dataWithJSONObject:args[@"filter"] options:0 error:nil];
        if (!filter) rkFail(@"invalid_arguments", @"filter is not valid JSON.");
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        id sl = [save addCustomSmartListWithName:name toAccountChangeItem:ac smartListObjectID:nil];
        if (!sl) rkFail(@"reminderkit_changed", @"addCustomSmartListWithName returned nil");
        [sl setParentOwnerID:[account remObjectID]];
        [ac addSmartListChangeItem:sl];
        @try {
            [sl setValue:@(20220430) forKey:@"minimumSupportedVersion"];
            [sl setValue:@(20220430) forKey:@"effectiveMinimumSupportedVersion"];
        } @catch (NSException *ex) { /* optional metadata */ }
        NEED(sl, setSmartListType:);
        NEED(sl, setFilterData:);
        [sl setSmartListType:@"com.apple.reminders.smartlist.custom"];
        [sl setFilterData:filter];
        NSString *sid = rkUuidString([sl remObjectID]);
        rkCommit(save);
        BOOL found = NO;
        id got = nil;
        for (id s in rkCustomSmartLists()) if ([rkIdOf(s) isEqual:sid]) { found = YES; got = s; }
        BOOL verified = found && [rkDecodeJSONData(rkSafeValue(got, @"filterData")) isEqual:args[@"filter"]];
        return @{ @"smartList" : found ? rkSmartSummary(got) : [NSNull null], @"verified" : @(verified) };
    }
    if ([mode isEqualToString:@"delete"]) {
        id target = nil;
        NSMutableArray *matches = [NSMutableArray array];
        for (id s in rkCustomSmartLists()) {
            if (args[@"smart_list_id"]) { if ([rkIdOf(s) caseInsensitiveCompare:args[@"smart_list_id"]] == NSOrderedSame) target = s; }
            else if ([rkNameOf(s) isEqualToString:args[@"smart_list"]]) [matches addObject:s];
        }
        if (!target && matches.count == 1) target = matches[0];
        if (matches.count > 1) rkFail(@"ambiguous", @"More than one smart list has that name. Pass smart_list_id.");
        if (!target) rkFail(@"not_found", @"No custom smart list matches. Built-in smart lists are never deleted.");
        NSString *sid = rkIdOf(target);
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        id sc = [save updateSmartList:target];
        NEED(sc, removeFromParentWithAccountChangeItem:);
        [sc removeFromParentWithAccountChangeItem:ac];
        rkCommit(save);
        BOOL gone = YES;
        for (id s in rkCustomSmartLists()) if ([rkIdOf(s) isEqual:sid]) gone = NO;
        return @{ @"deletedId" : sid, @"verified" : @(gone) };
    }
    rkFail(@"invalid_arguments", @"Unknown smart_lists mode.");
    return nil;
}

#pragma mark - Templates

/// The list a template was saved from, when ReminderKit still records it (REMTemplate.storage.configuration).
static id templateSourceListID(id t) {
    id lid = rkSafeValue(rkSafeValue(rkSafeValue(t, @"storage"), @"configuration"), @"sourceListID");
    NSString *text = [lid respondsToSelector:@selector(uuid)] ? rkUuidString(lid) : nil;
    return text ?: (id)[NSNull null];
}

static NSDictionary *templateSummary(id t) {
    return @{ @"id" : rkIdOf(t), @"name" : rkNameOf(t), @"badge" : rkBadgeInfo(t), @"sourceListId" : templateSourceListID(t) };
}

NSDictionary *rkActionTemplates(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    id store = rkTheStore();
    if ([mode isEqualToString:@"list"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id t in rkTemplates()) [out addObject:templateSummary(t)];
        return @{ @"templates" : out };
    }
    id account = rkPrimaryAccount();
    id caps = [account capabilities];
    if ([caps respondsToSelector:@selector(supportsTemplates)] && ![caps supportsTemplates]) rkFail(@"unsupported", @"The active account does not support templates.");
    if ([mode isEqualToString:@"create"]) {
        NSString *name = args[@"name"];
        for (id t in rkTemplates()) if ([rkNameOf(t) caseInsensitiveCompare:name] == NSOrderedSame) rkFail(@"duplicate", [NSString stringWithFormat:@"A template named '%@' already exists.", name]);
        id list = rkFindList(args);
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        id cfg = [[rkCls(@"REMTemplateConfiguration") alloc] initWithSourceListID:[list remObjectID] shouldSaveCompleted:[args[@"include_completed"] boolValue]];
        id t = [save addTemplateWithName:name configuration:cfg toAccountChangeItem:ac];
        if (!t) rkFail(@"reminderkit_changed", @"addTemplateWithName returned nil");
        NSString *tid = rkUuidString([t remObjectID]);
        rkCommit(save);
        id got = nil;
        for (id x in rkTemplates()) if ([rkIdOf(x) isEqual:tid]) got = x;
        return @{ @"template" : got ? templateSummary(got) : [NSNull null], @"verified" : @(got != nil) };
    }
    id target = nil;
    NSMutableArray *matches = [NSMutableArray array];
    for (id t in rkTemplates()) {
        if (args[@"template_id"]) { if ([rkIdOf(t) caseInsensitiveCompare:args[@"template_id"]] == NSOrderedSame) target = t; }
        else if ([rkNameOf(t) caseInsensitiveCompare:args[@"template"]] == NSOrderedSame) [matches addObject:t];
    }
    if (!target && matches.count == 1) target = matches[0];
    if (matches.count > 1) rkFail(@"ambiguous", @"More than one template has that name. Pass template_id.");
    if (!target) rkFail(@"not_found", @"No template matches.");
    if ([mode isEqualToString:@"apply"]) {
        NSMutableSet *before = [NSMutableSet set];
        for (id l in rkAllListsAndGroups()) [before addObject:rkIdOf(l)];
        id save = rkNewSave();
        id ac = [save updateAccount:account];
        NEED(save, addListUsingTemplate:toAccountChangeItem:);
        id nl = [save addListUsingTemplate:target toAccountChangeItem:ac];
        if (!nl) rkFail(@"reminderkit_changed", @"addListUsingTemplate returned nil");
        rkCommit(save);
        NSMutableArray *created = [NSMutableArray array];
        for (id l in rkAllListsAndGroups()) if (![before containsObject:rkIdOf(l)]) [created addObject:rkListSummary(l)];
        return @{ @"createdLists" : created, @"verified" : @((BOOL)(created.count == 1)) };
    }
    if ([mode isEqualToString:@"delete"]) {
        NSString *tid = rkIdOf(target);
        id save = rkNewSave();
        id tc = [save updateTemplate:target];
        NEED(tc, removeFromParentAccount);
        [tc removeFromParentAccount];
        rkCommit(save);
        BOOL gone = YES;
        for (id t in rkTemplates()) if ([rkIdOf(t) isEqual:tid]) gone = NO;
        (void)store;
        return @{ @"deletedId" : tid, @"verified" : @(gone) };
    }
    rkFail(@"invalid_arguments", @"Unknown templates mode.");
    return nil;
}

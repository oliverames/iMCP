// The status and probe actions, which read no reminder data.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
#import "ReminderKitBridgeInternal.h"

#pragma mark - Status

NSDictionary *rkActionStatus(NSDictionary *args) {
    rkTheStore();
    NSDictionary *classes = @{
        @"store" : @"REMStore", @"saveRequest" : @"REMSaveRequest", @"hashtags" : @"REMReminderHashtagContextChangeItem",
        @"flags" : @"REMReminderFlaggedContextChangeItem", @"urgent" : @"REMReminderUrgentAlarmContextChangeItem",
        @"links" : @"REMReminderAttachmentContextChangeItem", @"subtasks" : @"REMReminderSubtaskContextChangeItem",
        @"sections" : @"REMListSectionContextChangeItem", @"appearance" : @"REMListAppearanceContextChangeItem",
        @"badge" : @"REMListBadge", @"smartLists" : @"REMSmartListChangeItem", @"templates" : @"REMTemplateConfiguration",
    };
    NSMutableDictionary *present = [NSMutableDictionary dictionary];
    for (NSString *k in classes) present[k] = @(NSClassFromString(classes[k]) != nil);
    return @{ @"loaded" : @YES, @"os" : [NSProcessInfo processInfo].operatingSystemVersionString, @"classes" : present };
}

#pragma mark - Probe

/// Whether everything the code above calls exists on this Mac, without a store and without reading any data.
/// Each row is a class, whether its selectors are instance ("i") or class ("c") methods, and the selectors.
/// The rows name the class that implements each selector today, as found by listing the runtime.
static NSArray *probeTable(void) {
    return @[
        @[ @"REMStore", @"i", @[ @"fetchAccountsWithError:", @"fetchPrimaryActiveCloudKitAccountWithError:", @"fetchReminderWithObjectID:error:", @"fetchListWithObjectID:error:", @"fetchListSectionsWithListObjectID:error:", @"fetchReminderIncludingMarkedForDeleteWithObjectID:error:", @"fetchCustomSmartListsWithError:" ] ],
        @[ @"REMSaveRequest", @"i", @[ @"initWithStore:", @"updateList:", @"updateReminder:", @"updateListSection:", @"addListSectionWithDisplayName:toListSectionContextChangeItem:", @"addReminderWithTitle:toListChangeItem:", @"updateAccount:", @"updateSmartList:", @"saveSynchronouslyWithError:" ] ],
        @[ @"REMListChangeItem", @"i", @[ @"sectionsContextChangeItem", @"appearanceContext", @"undeleteReminderWithID:usingUndo:", @"setIsPinned:", @"groceryContextChangeItem", @"sublistContext", @"removeFromParentWithAccountChangeItem:" ] ],
        @[ @"REMListGroceryContextChangeItem", @"i", @[ @"setShouldCategorizeGroceryItems:", @"setGroceryLocaleID:" ] ],
        @[ @"REMListGroceryContext", @"i", @[ @"shouldCategorizeGroceryItems", @"groceryLocaleID", @"shouldSuggestConversionToGroceryList" ] ],
        @[ @"REMListShareeContext", @"i", @[ @"sharees", @"sharedOwner", @"shareesExcludingOwner" ] ],
        @[ @"REMSharee", @"i", @[ @"remObjectID", @"displayName", @"firstName", @"lastName", @"address", @"status", @"accessLevel" ] ],
        @[ @"REMListSublistContext", @"i", @[ @"fetchListsWithError:" ] ],
        @[ @"REMListSublistContextChangeItem", @"i", @[ @"addListChangeItem:", @"insertListChangeItem:beforeListChangeItem:", @"insertListChangeItem:afterListChangeItem:" ] ],
        @[ @"REMReminderChangeItem", @"i", @[ @"hashtagContext", @"flaggedContext", @"urgentAlarmContext", @"attachmentContext", @"subtaskContext", @"removeFromList" ] ],
        @[ @"REMListSectionChangeItem", @"i", @[ @"removeFromList" ] ],
        @[ @"REMListSectionContextChangeItem", @"i", @[ @"setUnsavedMembershipsOfRemindersInSections:", @"setShouldUpdateSectionsOrdering:", @"setUnsavedSectionIDsOrdering:" ] ],
        @[ @"REMReminderHashtagContextChangeItem", @"i", @[ @"addHashtagWithType:name:", @"removeHashtag:", @"removeAllHashtags" ] ],
        @[ @"REMReminderFlaggedContextChangeItem", @"i", @[ @"setFlagged:" ] ],
        @[ @"REMReminderUrgentAlarmContextChangeItem", @"i", @[ @"setIsUrgentStateEnabledForCurrentUser:" ] ],
        @[ @"REMReminderAttachmentContextChangeItem", @"i", @[ @"addURLAttachmentWithURL:" ] ],
        @[ @"REMReminderSubtaskContextChangeItem", @"i", @[ @"addReminderChangeItem:" ] ],
        @[ @"REMListAppearanceContextChangeItem", @"i", @[ @"setBadgeEmblem:", @"setBadge:" ] ],
        @[ @"REMMembership", @"i", @[ @"initWithMemberIdentifier:groupIdentifier:isObsolete:modifiedOn:" ] ],
        @[ @"REMMemberships", @"i", @[ @"initWithMemberships:" ] ],
        @[ @"REMAccountChangeItem", @"i", @[ @"groupContext", @"addListChangeItem:" ] ],
        @[ @"REMAccount", @"i", @[ @"fetchListsAndSublistsWithError:", @"templatesContext", @"remObjectID" ] ],
        @[ @"REMList", @"i", @[ @"fetchRemindersWithError:", @"remObjectID", @"isPinned", @"isShared", @"isSharedToMe", @"isOwnedByMe", @"shareeContext", @"groceryContext", @"sublistContext" ] ],
        @[ @"REMReminder", @"i", @[ @"remObjectID" ] ],
        @[ @"REMList", @"c", @[ @"objectIDWithUUID:" ] ],
        @[ @"REMReminder", @"c", @[ @"objectIDWithUUID:" ] ],
        @[ @"REMListBadge", @"i", @[] ],
        @[ @"REMTemplateConfiguration", @"i", @[] ],
        @[ @"REMSmartListChangeItem", @"i", @[ @"setIsPinned:" ] ],
        // Inviting and removing people on a shared list.
        @[ @"REMStore", @"i", @[ @"fetchShareForListWithID:error:", @"createShareForListWithID:appIconData:error:", @"updateShare:accountID:queue:completion:" ] ],
        @[ @"REMList", @"i", @[ @"account", @"canBeShared" ] ],
        @[ @"REMAccount", @"i", @[ @"capabilities" ] ],
        @[ @"REMAccountCapabilities", @"i", @[ @"supportsCloudKitSync", @"supportsListSharees" ] ],
        @[ @"CKShare", @"i", @[ @"participants", @"addParticipant:", @"removeParticipant:", @"URL" ] ],
        @[ @"CKShareParticipant", @"i", @[ @"_initWithUserIdentity:", @"setPermission:", @"setRole:", @"role", @"isCurrentUser", @"userIdentity" ] ],
        @[ @"CKUserIdentity", @"i", @[ @"initInternal", @"setLookupInfo:", @"lookupInfo", @"nameComponents" ] ],
        @[ @"CKUserIdentityLookupInfo", @"i", @[ @"initWithEmailAddress:", @"initWithPhoneNumber:", @"emailAddress", @"phoneNumber" ] ],
        // Listing Recently Deleted.
        @[ @"REMStore", @"i", @[ @"resultFromPerformingSwiftInvocation:parametersData:storages:error:", @"fetchListIncludingMarkedForDeleteWithObjectID:error:" ] ],
        @[ @"REMRemindersListDataView_RecentlyDeletedInvocation", @"i", @[ @"initWithFetchResultTokenToDiffAgainst:" ] ],
        @[ @"REMStoreSwiftInvocationResult", @"i", @[ @"resultData" ] ],
        @[ @"REMAccountCapabilities", @"i", @[ @"supportsRecentlyDeletedList" ] ],
        @[ @"REMObjectID", @"i", @[ @"entityName", @"uuid" ] ],
        // Assignment, early reminders, messaging contacts, and image attachments (M3).
        @[ @"REMReminder", @"i", @[ @"assignmentContext", @"dueDateDeltaAlertContext", @"contactHandles" ] ],
        @[ @"REMReminderChangeItem", @"i", @[ @"assignmentContext", @"dueDateDeltaAlertContext", @"setContactHandles:" ] ],
        @[ @"REMReminderAssignmentContextChangeItem", @"i", @[ @"removeAllAssignments", @"addAssignmentWithAssigneeID:originatorID:status:" ] ],
        @[ @"REMReminderDueDateDeltaAlertContextChangeItem", @"i", @[ @"addDueDateDeltaAlertWithDueDateDelta:", @"removeAllFetchedDueDateDeltaAlerts" ] ],
        @[ @"REMDueDateDeltaInterval", @"i", @[ @"initWithUnit:count:" ] ],
        @[ @"REMContactRepresentation", @"i", @[ @"initWithPhones:emails:" ] ],
        @[ @"REMReminderAttachmentContextChangeItem", @"i", @[ @"addImageAttachmentWithURL:width:height:error:" ] ],
        @[ @"REMObjectID", @"c", @[ @"objectIDWithURL:" ] ],
        // Reminder field writes, batch subtasks, smart-list sections, and clone moves (M4).
        @[ @"REMReminderAttachmentContextChangeItem", @"i", @[ @"removeURLAttachments" ] ],
        @[ @"REMReminderSubtaskContextChangeItem", @"i", @[ @"insertReminderChangeItem:afterReminderChangeItem:" ] ],
        @[ @"REMSaveRequest", @"i", @[ @"_copyReminder:toListChangeItem:", @"_copyReminder:toReminderSubtaskContextChangeItem:", @"addReminderWithTitle:toReminderSubtaskContextChangeItem:", @"addSmartListSectionWithDisplayName:toSmartListSectionContextChangeItem:" ] ],
        @[ @"REMReminderChangeItem", @"i", @[ @"subtaskContext" ] ],
        @[ @"REMStore", @"i", @[ @"fetchSmartListSectionWithObjectID:error:", @"fetchRemindersWithParentReminderIDs:error:" ] ],
        // Reordering reminders (M5).
        @[ @"REMList", @"i", @[ @"reminderIDsOrdering" ] ],
        @[ @"REMListChangeItem", @"i", @[ @"insertReminderChangeItem:beforeReminderChangeItem:", @"insertReminderChangeItem:afterReminderChangeItem:" ] ],
        @[ @"REMReminderSubtaskContextChangeItem", @"i", @[ @"insertReminderChangeItem:beforeReminderChangeItem:" ] ],
        @[ @"REMStore", @"i", @[ @"fetchCustomSmartListWithObjectID:error:" ] ],
        @[ @"REMSmartList", @"i", @[ @"storage", @"account" ] ],
        @[ @"REMSmartListStorage", @"i", @[ @"manualOrdering" ] ],
        @[ @"REMManualOrdering", @"i", @[ @"initWithObjectID:listType:listID:topLevelElementIDs:secondaryLevelElementIDsByTopLevelElementID:uncommitedElementsAccountID:modifiedDate:", @"topLevelElementIDs", @"secondaryLevelElementIDsByTopLevelElementID", @"remObjectID" ] ],
        @[ @"REMSmartListChangeItem", @"i", @[ @"updateManualOrdering:" ] ],
        @[ @"REMReminderChangeItem", @"i", @[ @"setListID:" ] ],
        // Smart list contents and sections (M6). The smart-list change item's
        // setSmartListType:/setFilterData: and the smart list's smartListType are
        // dynamic (forwarded to storage), so they have no method for the runtime
        // listing to find there; REMSmartListStorage implements them for real.
        @[ @"REMSmartListsDataView", @"i", @[ @"initWithStore:", @"fetchNonCustomSmartListWithSmartListType:createIfNeeded:error:" ] ],
        @[ @"REMSmartListSectionsDataView", @"i", @[ @"initWithStore:", @"fetchSmartListSectionsInSmartList:error:" ] ],
        @[ @"REMStore", @"i", @[ @"fetchSmartListSectionsWithObjectIDs:error:" ] ],
        @[ @"REMSmartListStorage", @"i", @[ @"smartListType", @"setSmartListType:", @"setFilterData:", @"unsavedSectionIDsOrdering" ] ],
        @[ @"REMSmartListSection", @"i", @[ @"remObjectID" ] ],
        // Template contents (M7). The contents candidates are probe-read via
        // rkSafeValue in templateContents; listing the runtime on this Mac
        // finds no reminders/templateReminders/storedReminders/contents method
        // on REMTemplate and no savedReminders/reminderIDs method on its
        // storage or configuration, so those rows report what is missing
        // there, while storage/configuration/sourceListID are the real reads.
        @[ @"REMTemplate", @"i", @[ @"storage" ] ],
        @[ @"REMTemplateStorage", @"i", @[ @"configuration" ] ],
        @[ @"REMTemplateConfiguration", @"i", @[ @"sourceListID" ] ],
    ];
}

NSDictionary *rkActionProbe(NSDictionary *args) {
    NSString *os = [NSProcessInfo processInfo].operatingSystemVersionString;
    if (!rkLoadFrameworks()) {
        return @{ @"loaded" : @NO, @"os" : os, @"checked" : @0, @"missingClasses" : @[], @"missingSelectors" : @[], @"ok" : @NO };
    }
    NSMutableArray *missingClasses = [NSMutableArray array];
    NSMutableArray *missingSelectors = [NSMutableArray array];
    NSInteger checked = 0;
    for (NSArray *row in probeTable()) {
        NSString *name = row[0];
        BOOL classMethods = [row[1] isEqualToString:@"c"];
        Class c = NSClassFromString(name);
        if (!c) {
            if (![missingClasses containsObject:name]) [missingClasses addObject:name];
            continue;
        }
        if (((NSArray *)row[2]).count == 0) checked++;
        for (NSString *selName in row[2]) {
            checked++;
            SEL sel = NSSelectorFromString(selName);
            Method m = classMethods ? class_getClassMethod(c, sel) : class_getInstanceMethod(c, sel);
            if (!m) [missingSelectors addObject:[NSString stringWithFormat:@"%@[%@ %@]", classMethods ? @"+" : @"-", name, selName]];
        }
    }
    BOOL ok = missingClasses.count == 0 && missingSelectors.count == 0;
    return @{ @"loaded" : @YES, @"os" : os, @"checked" : @(checked), @"missingClasses" : missingClasses, @"missingSelectors" : missingSelectors, @"ok" : @(ok) };
}

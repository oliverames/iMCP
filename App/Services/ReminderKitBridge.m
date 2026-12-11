// The ReminderKit bridge: the only code in iMCP that touches Apple's private ReminderKit framework.
//
// ReminderKit is not public API. Apple can change it in any macOS update, so the bridge:
//   - loads the framework lazily with dlopen, only when a private Reminders tool is first used;
//   - resolves every class by name at runtime (nothing links against the framework);
//   - checks every selector with respondsToSelector: before calling it, and fails with a
//     "reminderkit_changed" error that names the missing selector;
//   - catches every Objective-C exception, so none ever reaches Swift;
//   - answers "probe" without creating a store: it only looks up classes and selectors;
//   - never opens or writes the Reminders database. Writes go through REMSaveRequest, which asks
//     remindd to save, the same path Reminders.app uses.
//
// The interface is one class method taking and returning JSON text:
//   +[IMCPReminderKitBridge perform:]  {"action": "...", "args": {...}}
//   ->  {"ok": true, "result": {...}}  or  {"ok": false, "error": {"code": "...", "message": "..."}}
// Swift looks the class up by name, so the app target needs no bridging header.
//
// The bridge is split by area, and every private call stays inside these files:
//   ReminderKitBridge.m          this file: the entry point and the action table
//   ReminderKitBridgeInternal.h  selector declarations and the helpers the files share
//   ReminderKitCore.m            errors, framework loading, the store, lookup helpers
//   ReminderKitReading.m         reminders, lists, groups, smart lists, templates as dictionaries
//   ReminderKitReminders.m       tags, links, flags, subtasks, Recently Deleted, restore, assignment,
//                                early reminders, messaging contacts, attachments
//   ReminderKitRecords.m         many reminders at once: private fields, flagged, links, account tags,
//                                assignment, early reminders, messaging contact, attachments
//   ReminderKitSections.m        list sections
//   ReminderKitWrites.m          reminder private-field writes, subtask creation, clone moves
//   ReminderKitLists.m           list details, appearance, Groceries, pinning, sharees, sharing
//   ReminderKitGroups.m          list groups
//   ReminderKitSmartLists.m      custom smart lists and templates
//   ReminderKitProbe.m           status and probe
//   ReminderKitDebug.m           DEBUG helpers for the live self-test
//
// Portions ported from viticci/remctl (MIT), Copyright (c) 2026 RemCTL contributors, commit 7361bbec:
// the order of ReminderKit calls for list pinning, Groceries settings, and group membership, and the
// assignment, early-reminder, messaging-contact, and image-attachment call order, ported from RemCTL.
// See THIRD-PARTY-NOTICES.md. Every ReminderKit change stays on the fork (AGENTS.md).
#import "ReminderKitBridgeInternal.h"

#pragma mark - Entry point

@interface IMCPReminderKitBridge : NSObject
+ (NSString *)perform:(NSString *)requestJSON;
@end

@implementation IMCPReminderKitBridge

+ (NSDictionary *)dispatch:(NSString *)action args:(NSDictionary *)args {
    if ([action isEqualToString:@"probe"]) return rkActionProbe(args);
    if ([action isEqualToString:@"status"]) return rkActionStatus(args);
    if ([action isEqualToString:@"reminder.info"]) return rkReminderSummary(rkFetchReminder(args[@"id"]));
    if ([action isEqualToString:@"reminder.list"]) return rkActionReminderList(args);
    if ([action isEqualToString:@"tags"]) return rkActionTags(args);
    if ([action isEqualToString:@"tags.list"]) {
        id list = rkFindList(args);
        NSMutableDictionary *counts = [NSMutableDictionary dictionary];
        NEED(list, fetchRemindersWithError:);
        NSError *e = nil;
        NSArray *items = [list fetchRemindersWithError:&e];
        if (!items && e) rkFail(@"fetch_failed", rkErrText(e));
        for (id r in items ?: @[]) for (NSString *t in rkTagNames(r)) counts[t] = @([counts[t] integerValue] + 1);
        NSMutableArray *out = [NSMutableArray array];
        for (NSString *k in [counts.allKeys sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)]) [out addObject:@{ @"tag" : k, @"reminders" : counts[k] }];
        return @{ @"list" : @{ @"id" : rkIdOf(list), @"name" : rkNameOf(list) }, @"tags" : out };
    }
    if ([action isEqualToString:@"tags.all"]) return rkActionAllTags(args);
    if ([action isEqualToString:@"reminders.records"]) return rkActionRecords(args);
    if ([action isEqualToString:@"reminders.flagged"]) return rkActionFlaggedIDs(args);
    if ([action isEqualToString:@"reminders.links"]) return rkActionLinksIndex(args);
    if ([action isEqualToString:@"link.add"]) return rkActionLinkAdd(args);
    if ([action isEqualToString:@"flags"]) return rkActionFlags(args);
    if ([action isEqualToString:@"assignment"]) return rkActionAssignment(args);
    if ([action isEqualToString:@"early"]) return rkActionEarlyAlert(args);
    if ([action isEqualToString:@"messaging"]) return rkActionMessagingContact(args);
    if ([action isEqualToString:@"attachments.list"]) return rkActionAttachmentsList(args);
    if ([action isEqualToString:@"attachments.add"]) return rkActionAttachmentAdd(args);
    if ([action isEqualToString:@"attachments.data"]) return rkActionAttachmentData(args);
    if ([action isEqualToString:@"sections"]) return rkActionSections(args);
    if ([action isEqualToString:@"subtasks"]) return rkActionSubtasks(args);
    if ([action isEqualToString:@"reminder.fields"]) return rkActionReminderFields(args);
    if ([action isEqualToString:@"subtasks.create_many"]) return rkActionSubtasksCreateMany(args);
    if ([action isEqualToString:@"reminder.clone"]) return rkActionReminderClone(args);
    if ([action isEqualToString:@"reminder.move_order"]) return rkActionReminderMoveOrder(args);
    if ([action isEqualToString:@"appearance"]) return rkActionAppearance(args);
    if ([action isEqualToString:@"lists.info"]) return rkActionListInfo(args);
    if ([action isEqualToString:@"list.configure"]) return rkActionListConfigure(args);
    if ([action isEqualToString:@"list.pin"]) return rkActionListPin(args);
    if ([action isEqualToString:@"sharees"]) return rkActionSharees(args);
    if ([action isEqualToString:@"sharing.preview"]) return rkActionSharing(args, NO);
    if ([action isEqualToString:@"sharing"]) return rkActionSharing(args, YES);
    if ([action isEqualToString:@"groups"]) return rkActionGroups(args);
    if ([action isEqualToString:@"smart_lists"]) return rkActionSmartLists(args);
    if ([action isEqualToString:@"smart_sections.list"]) return rkActionSmartSectionsList(args);
    if ([action isEqualToString:@"templates"]) return rkActionTemplates(args);
    if ([action isEqualToString:@"deleted"]) return rkActionRecentlyDeleted(args);
    if ([action isEqualToString:@"restore"]) return rkActionRestore(args);
#if DEBUG
    if ([action hasPrefix:@"debug."]) return rkActionDebug(action, args);
#endif
    rkFail(@"unknown_action", [NSString stringWithFormat:@"Unknown private Reminders action '%@'.", action]);
    return nil;
}

static NSLock *bridgeLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

void rkBridgeWithoutLock(void (^block)(void)) {
    NSLock *lock = bridgeLock();
    [lock unlock];
    @try {
        block();
    } @finally {
        [lock lock];
    }
}

+ (NSString *)perform:(NSString *)requestJSON {
    NSDictionary *out;
    @autoreleasepool {
        @try {
            NSData *data = [requestJSON dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *req = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (![req isKindOfClass:[NSDictionary class]] || ![req[@"action"] isKindOfClass:[NSString class]]) rkFail(@"invalid_request", @"The request must be a JSON object with an action.");
            NSDictionary *args = [req[@"args"] isKindOfClass:[NSDictionary class]] ? req[@"args"] : @{};
            NSLock *lock = bridgeLock();
            [lock lock];
            @try {
                out = @{ @"ok" : @YES, @"result" : [self dispatch:req[@"action"] args:args] };
            } @finally {
                [lock unlock];
            }
        } @catch (NSException *ex) {
            if ([ex.name isEqualToString:rkFailName]) {
                out = @{ @"ok" : @NO, @"error" : @{ @"code" : ex.userInfo[@"code"] ?: @"error", @"message" : ex.reason ?: @"" } };
            } else {
                out = @{ @"ok" : @NO, @"error" : @{ @"code" : @"reminderkit_exception",
                    @"message" : [NSString stringWithFormat:@"ReminderKit raised %@: %@. Apple may have changed the private API.", ex.name, ex.reason ?: @""] } };
            }
        }
    }
    NSData *json = [NSJSONSerialization isValidJSONObject:out] ? [NSJSONSerialization dataWithJSONObject:out options:0 error:nil] : nil;
    if (!json) json = [@"{\"ok\":false,\"error\":{\"code\":\"encode_failed\",\"message\":\"The result could not be encoded.\"}}" dataUsingEncoding:NSUTF8StringEncoding];
    return [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
}

@end

// Errors, framework loading, the store, and lookup helpers.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
#import "ReminderKitBridgeInternal.h"
#import <dlfcn.h>

#pragma mark - Errors

NSString *const rkFailName = @"IMCPRKFail";

__attribute__((noreturn)) void rkFail(NSString *code, NSString *message) {
    @throw [NSException exceptionWithName:rkFailName reason:message userInfo:@{ @"code" : code }];
}

NSString *rkErrText(NSError *e) {
    if (!e) return @"no NSError";
    return [NSString stringWithFormat:@"%@ %ld: %@", e.domain, (long)e.code, e.localizedDescription];
}

/// Fails with a message that names the selector Apple removed or renamed.
void rkNeed(id obj, SEL sel) {
    if (!obj) rkFail(@"reminderkit_changed", [NSString stringWithFormat:@"Expected an object for %@ but got nil", NSStringFromSelector(sel)]);
    if (![obj respondsToSelector:sel]) {
        rkFail(@"reminderkit_changed",
            [NSString stringWithFormat:@"ReminderKit no longer provides -[%@ %@]. Apple probably changed it in this macOS update.",
                NSStringFromClass([obj class]), NSStringFromSelector(sel)]);
    }
}

#define NEED(obj, sel) rkNeed((obj), @selector(sel))

#pragma mark - Loading

Class rkCls(NSString *name) {
    Class c = NSClassFromString(name);
    if (!c) rkFail(@"reminderkit_changed", [NSString stringWithFormat:@"ReminderKit class %@ is missing", name]);
    return c;
}

static id gStore;

/// Loads the two frameworks once. Nothing is created and nothing is read.
BOOL rkLoadFrameworks(void) {
    static dispatch_once_t once;
    static BOOL loaded;
    dispatch_once(&once, ^{
        void *h1 = dlopen("/System/Library/PrivateFrameworks/ReminderKit.framework/ReminderKit", RTLD_NOW);
        void *h2 = dlopen("/System/Library/PrivateFrameworks/ReminderKitInternal.framework/ReminderKitInternal", RTLD_NOW);
        loaded = (h1 != NULL);
        (void)h2;
    });
    return loaded;
}

id rkTheStore(void) {
    if (gStore) return gStore;
    if (!rkLoadFrameworks()) rkFail(@"reminderkit_unavailable", @"ReminderKit could not be loaded on this Mac.");
    gStore = [rkCls(@"REMStore") new];
    if (!gStore) rkFail(@"reminderkit_unavailable", @"REMStore could not be created.");
    return gStore;
}

id rkNewSave(void) {
    id s = [[rkCls(@"REMSaveRequest") alloc] initWithStore:rkTheStore()];
    if (!s) rkFail(@"reminderkit_changed", @"REMSaveRequest could not be created.");
    return s;
}

void rkCommit(id save) {
    NEED(save, saveSynchronouslyWithError:);
    NSError *e = nil;
    if (![save saveSynchronouslyWithError:&e]) rkFail(@"save_failed", [@"Reminders refused the change: " stringByAppendingString:rkErrText(e)]);
}

#pragma mark - Lookup helpers

NSArray *rkAccounts(void) {
    id store = rkTheStore();
    NEED(store, fetchAccountsWithError:);
    NSError *e = nil;
    NSArray *a = [store fetchAccountsWithError:&e];
    if (!a) rkFail(@"store_unavailable", [@"Reminders data could not be read (is Reminders access granted?): " stringByAppendingString:rkErrText(e)]);
    return a;
}

id rkPrimaryAccount(void) {
    id store = rkTheStore();
    NEED(store, fetchPrimaryActiveCloudKitAccountWithError:);
    NSError *e = nil;
    id a = [store fetchPrimaryActiveCloudKitAccountWithError:&e];
    if (!a) rkFail(@"no_icloud_account", [@"No active iCloud Reminders account: " stringByAppendingString:rkErrText(e)]);
    return a;
}

NSString *rkUuidString(id objectID) {
    if (!objectID) return nil;
    NEED(objectID, uuid);
    return [[objectID uuid] UUIDString];
}

NSString *rkIdOf(id obj) {
    NEED(obj, remObjectID);
    return rkUuidString([obj remObjectID]);
}

id rkSafeValue(id obj, NSString *key) {
    if (!obj) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *ex) { return nil; }
}

BOOL rkIsGroup(id list) {
    id v = rkSafeValue(list, @"isGroup");
    return [v respondsToSelector:@selector(boolValue)] && [v boolValue];
}

NSString *rkNameOf(id obj) {
    for (NSString *k in @[ @"name", @"displayName", @"titleAsString", @"title" ]) {
        id v = rkSafeValue(obj, k);
        if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    }
    return @"";
}

id rkObjectIDFor(NSString *className, NSString *uuidText) {
    NSUUID *u = ([uuidText isKindOfClass:[NSString class]] && uuidText.length) ? [[NSUUID alloc] initWithUUIDString:uuidText] : nil;
    if (!u) rkFail(@"invalid_id", [NSString stringWithFormat:@"'%@' is not a valid identifier.", uuidText ?: @""]);
    Class c = rkCls(className);
    if (![c respondsToSelector:@selector(objectIDWithUUID:)]) rkFail(@"reminderkit_changed", [className stringByAppendingString:@" has no +objectIDWithUUID:"]);
    return [c objectIDWithUUID:u];
}

id rkFetchReminder(NSString *uuidText) {
    id store = rkTheStore();
    NEED(store, fetchReminderWithObjectID:error:);
    NSError *e = nil;
    id r = [store fetchReminderWithObjectID:rkObjectIDFor(@"REMReminder", uuidText) error:&e];
    if (!r) rkFail(@"not_found", [NSString stringWithFormat:@"No reminder with id %@ (%@).", uuidText, e ? rkErrText(e) : @"not found"]);
    return r;
}

/// Every list and group in every account, groups last.
NSArray *rkAllListsAndGroups(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (id account in rkAccounts()) {
        NSArray *lists = nil;
        NSError *e = nil;
        if ([account respondsToSelector:@selector(fetchListsAndSublistsWithError:)]) lists = [account fetchListsAndSublistsWithError:&e];
        if (!lists && [account respondsToSelector:@selector(fetchListsWithError:)]) lists = [account fetchListsWithError:&e];
        if (lists) [out addObjectsFromArray:lists];
        id gctx = [account respondsToSelector:@selector(groupContext)] ? [account groupContext] : nil;
        if (gctx && [gctx respondsToSelector:@selector(fetchGroupsWithError:)]) {
            for (id g in [gctx fetchGroupsWithError:&e] ?: @[]) {
                BOOL known = NO;
                for (id x in out) if ([rkIdOf(x) isEqual:rkIdOf(g)]) { known = YES; break; }
                if (!known) [out addObject:g];
            }
        }
    }
    return out;
}

id rkFindContainer(NSDictionary *args, NSString *idKey, NSString *nameKey, BOOL wantGroup, NSString *noun) {
    NSString *wantID = args[idKey];
    NSString *wantName = args[nameKey];
    if (![wantID isKindOfClass:[NSString class]] && ![wantName isKindOfClass:[NSString class]]) {
        rkFail(@"invalid_arguments", [NSString stringWithFormat:@"Pass %@ (name) or %@ (identifier).", nameKey, idKey]);
    }
    NSArray *allContainers = rkAllListsAndGroups();
    NSMutableArray *matches = [NSMutableArray array];
    for (id l in allContainers) {
        if (rkIsGroup(l) != wantGroup) continue;
        if ([wantID isKindOfClass:[NSString class]]) {
            if ([[rkIdOf(l) lowercaseString] isEqualToString:[wantID lowercaseString]]) return l;
            continue;
        }
        if ([rkNameOf(l) isEqualToString:wantName]) [matches addObject:l];
    }
    if ([wantID isKindOfClass:[NSString class]]) rkFail(@"not_found", [NSString stringWithFormat:@"No %@ with id %@.", noun, wantID]);
    if (matches.count == 0) {
        for (id l in allContainers) {
            if (rkIsGroup(l) == wantGroup && [rkNameOf(l) caseInsensitiveCompare:wantName] == NSOrderedSame) [matches addObject:l];
        }
    }
    if (matches.count == 0) rkFail(@"not_found", [NSString stringWithFormat:@"No %@ named '%@'.", noun, wantName]);
    if (matches.count > 1) {
        NSMutableArray *ids = [NSMutableArray array];
        for (id m in matches) [ids addObject:rkIdOf(m)];
        rkFail(@"ambiguous", [NSString stringWithFormat:@"%lu %@s are named '%@'. Pass %@ with one of: %@", (unsigned long)matches.count, noun, wantName, idKey, [ids componentsJoinedByString:@", "]]);
    }
    return matches[0];
}

id rkFindList(NSDictionary *args) { return rkFindContainer(args, @"list_id", @"list", NO, @"list"); }

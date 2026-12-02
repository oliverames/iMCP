// List appearance.
// Part of the ReminderKit bridge (see ReminderKitBridge.m).
#import "ReminderKitBridgeInternal.h"

#pragma mark - Appearance

NSDictionary *rkActionAppearance(NSDictionary *args) {
    id list = rkFindList(args);
    NSString *icon = args[@"icon"], *emoji = args[@"emoji"];
    id save = rkNewSave();
    id lc = [save updateList:list];
    id ap = [lc appearanceContext];
    if (icon) {
        NEED(ap, setBadgeEmblem:);
        [ap setBadgeEmblem:icon];
    } else {
        NEED(ap, setBadge:);
        id badge = [[rkCls(@"REMListBadge") alloc] initWithEmoji:emoji];
        if (!badge) rkFail(@"invalid_arguments", @"Reminders did not accept that emoji.");
        [ap setBadge:badge];
    }
    rkCommit(save);
    id after = [rkTheStore() fetchListWithObjectID:[list remObjectID] error:nil];
    NSDictionary *b = rkBadgeInfo(after);
    BOOL verified = icon ? [b[@"icon"] isEqual:icon] : [b[@"emoji"] isEqual:emoji];
    return @{ @"list" : @{ @"id" : rkIdOf(list), @"name" : rkNameOf(list) }, @"badge" : b, @"verified" : @(verified) };
}

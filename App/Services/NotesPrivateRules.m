#import "NotesPrivateRules.h"
#import <CommonCrypto/CommonDigest.h>

static NSDictionary *changed(NSString *selector) {
    return @{
        @"code" : @"notes_private_changed",
        @"message" : [NSString stringWithFormat:@"NotesShared no longer provides -%@, so iMCP cannot tell whether the note has downloaded. Nothing was changed.", selector],
    };
}

@implementation IMCPNotesRules

+ (NSArray<NSDictionary *> *)checklistItemsFromBlocks:(NSArray<NSDictionary *> *)blocks {
    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *block in blocks) {
        if (![block[@"style"] isEqualToString:@"checklist"]) continue;
        [items addObject:@{
            @"index" : @(items.count),
            @"paragraph" : block[@"index"],
            @"text" : block[@"text"],
            @"done" : block[@"done"] ?: @NO,
            @"id" : block[@"checklistItemId"] ?: [NSNull null],
        }];
    }
    return items;
}

+ (NSString *)revisionOfText:(NSString *)text modified:(NSDate *)modified blocks:(NSArray<NSDictionary *> *)blocks {
    NSDictionary *state = @{
        @"text" : text ?: @"",
        @"modified" : [NSString stringWithFormat:@"%.6f", modified.timeIntervalSinceReferenceDate],
        @"blocks" : blocks ?: @[],
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:state options:NSJSONWritingSortedKeys error:nil];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:2 * CC_SHA256_DIGEST_LENGTH];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

+ (NSDictionary<NSString *, NSString *> *)bodyProblemForNote:(id)note {
    for (NSString *name in @[ @"needsInitialFetchFromCloud", @"noteData" ]) {
        if (![note respondsToSelector:NSSelectorFromString(name)]) return changed(name);
    }
    BOOL placeholder = [[note valueForKey:@"needsInitialFetchFromCloud"] boolValue];
    id noteData = [note valueForKey:@"noteData"];
    if (noteData && ![noteData respondsToSelector:NSSelectorFromString(@"data")]) return changed(@"data");
    id data = [noteData valueForKey:@"data"];
    if (!placeholder && [data isKindOfClass:[NSData class]] && [(NSData *)data length] > 0) return nil;
    return @{
        @"code" : @"note_not_downloaded",
        @"message" : @"This Mac does not have the note's text yet, so saving it could replace what the note holds. Open the note in Notes, let it finish syncing, and try again. Nothing was changed.",
    };
}

@end

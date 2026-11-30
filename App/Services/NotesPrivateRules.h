#import <Foundation/Foundation.h>

/// The rules `NotesSharedBridge.m` applies to what it reads from NotesShared.
/// They live apart from the bridge so that the tests can run them on plain objects,
/// without the private framework or a Notes database.
@interface IMCPNotesRules : NSObject

/// A note's checklist items, from its paragraph blocks. `index` is the item's number among the
/// checklist items, counted from 0, which is what `notes_checklist set` takes. `paragraph` is the
/// index of its block.
+ (NSArray<NSDictionary *> *)checklistItemsFromBlocks:(NSArray<NSDictionary *> *)blocks;

/// Why a note must not be saved because its text may not be on this Mac,
/// as a `code` and a `message`, or nil when the text is there.
+ (NSDictionary<NSString *, NSString *> *)bodyProblemForNote:(id)note;

@end

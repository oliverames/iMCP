// The only file in iMCP that touches Apple's private NotesShared framework.
//
// NotesShared is not public API. Apple can change it in any macOS update, so this file:
//   - loads the frameworks lazily with dlopen, only when a private Notes tool is first used;
//   - resolves every class by name at runtime (nothing links against the frameworks);
//   - checks every selector with respondsToSelector: before calling it, and fails with a
//     "notes_private_changed" error that names the missing selector;
//   - catches every Objective-C exception, so none ever reaches Swift (Swift cannot catch them);
//   - never writes to the Notes database directly. Writes go through Notes' own model objects and its
//     Core Data save, the path Notes.app uses, and every write is read back through a second,
//     independent Core Data context before it is reported as verified. (Paper legacy bundle metadata
//     and fallback stroke reads open the bundle's read-only data.sqlite3 file.)
//
// The interface is one class method taking and returning JSON text:
//   +[IMCPNotesSharedBridge perform:]  {"action": "...", "args": {...}}
//   ->  {"ok": true, "result": {...}}  or  {"ok": false, "error": {"code": "...", "message": "..."}}
// Swift looks the class up by name, so the app target needs no bridging header.
//
// Store access under the App Sandbox needs the Notes folder grant the Notes service already asks
// for (a security-scoped bookmark, started here before the store is opened) and, for writes, the
// home-relative read-write exception for /Library/Group Containers/group.com.apple.notes/.
// ICNoteContext has no stop call, so once the store is open the scope stays started until iMCP quits.
#import <AppKit/AppKit.h>
#import <CoreData/CoreData.h>
#import <PencilKit/PencilKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <sqlite3.h>
#import <sys/stat.h>

#import "NotesPrivateRules.h"

// Selectors are resolved at runtime, so the compiler never needs to know the private ones.
#define SEL_(name) NSSelectorFromString(@#name)

#pragma mark - Errors

static NSString *const kFail = @"IMCPNotesFail";

__attribute__((noreturn)) static void fail(NSString *code, NSString *message) {
    @throw [NSException exceptionWithName:kFail reason:message userInfo:@{ @"code" : code }];
}

static NSString *errText(NSError *e) {
    if (!e) return @"no NSError";
    return [NSString stringWithFormat:@"%@ %ld: %@", e.domain, (long)e.code, e.localizedDescription];
}

/// Fails with a message that names the selector Apple removed or renamed.
static void need(id obj, SEL sel) {
    if (!obj) fail(@"notes_private_changed", [NSString stringWithFormat:@"Expected an object for %@ but got nil", NSStringFromSelector(sel)]);
    if (![obj respondsToSelector:sel]) {
        fail(@"notes_private_changed",
            [NSString stringWithFormat:@"NotesShared no longer provides %@[%@ %@]. Apple probably changed it in this macOS update.",
                class_isMetaClass(object_getClass(obj)) ? @"+" : @"-", NSStringFromClass(class_isMetaClass(object_getClass(obj)) ? obj : [obj class]), NSStringFromSelector(sel)]);
    }
}

#define NEED(obj, sel) need((obj), SEL_(sel))

#pragma mark - Typed message sends
// Every call goes through an explicit function type, so the compiler never guesses a signature
// from some unrelated public declaration of the same selector name.

typedef id (*F0)(id, SEL);
typedef id (*F1)(id, SEL, id);
typedef id (*F2)(id, SEL, id, id);
typedef id (*F3)(id, SEL, id, id, id);
typedef id (*F1E)(id, SEL, id, NSError **);
typedef id (*F2E)(id, SEL, id, id, NSError **);
typedef BOOL (*B0)(id, SEL);
typedef BOOL (*B1E)(id, SEL, id, NSError **);
typedef BOOL (*B1OE)(id, SEL, id, NSUInteger, NSError **);
typedef BOOL (*BReplace)(id, SEL, NSRange, id, NSUInteger, NSError **);
typedef void (*V0)(id, SEL);
typedef void (*V1)(id, SEL, id);
typedef void (*VB)(id, SEL, BOOL);
typedef void (*VU)(id, SEL, NSUInteger);
typedef unsigned (*U0)(id, SEL);
typedef NSUInteger (*UL0)(id, SEL);
typedef id (*F2B)(id, SEL, id, id, BOOL);
typedef id (*F1B)(id, SEL, id, BOOL);
typedef NSUInteger (*UL2)(id, SEL, id, id);

typedef CFTypeRef (*RF0)(id, SEL);
typedef CFTypeRef (*RF1)(id, SEL, id);
typedef CFTypeRef (*RF3)(id, SEL, id, id, id);
typedef CFTypeRef (*RF4)(id, SEL, id, id, id, id);
typedef CFTypeRef (*RF2E)(id, SEL, id, id, NSError **);

static id send0(id o, SEL s) { need(o, s); return ((F0)objc_msgSend)(o, s); }
static id send1(id o, SEL s, id a) { need(o, s); return ((F1)objc_msgSend)(o, s, a); }
static BOOL sendB0(id o, SEL s) { need(o, s); return ((B0)objc_msgSend)(o, s); }
/// For methods that return void. Sending them through `send0` or `send1` makes ARC retain whatever is left in the
/// return register, which crashes when it isn't an object.
__attribute__((unused)) static void sendV0(id o, SEL s) { need(o, s); ((void (*)(id, SEL))objc_msgSend)(o, s); }
static void sendV1(id o, SEL s, id a) { need(o, s); ((V1)objc_msgSend)(o, s, a); }

/// For selectors in the ARC retained families (`new*`, `copy*`, `mutableCopy*`) that return +1 without consuming self.
static id sendRetained0(id o, SEL s) { need(o, s); return CFBridgingRelease(((RF0)objc_msgSend)(o, s)); }
static id sendRetained1(id o, SEL s, id a) { need(o, s); return CFBridgingRelease(((RF1)objc_msgSend)(o, s, a)); }
static id sendRetained3(id o, SEL s, id a, id b, id c) { need(o, s); return CFBridgingRelease(((RF3)objc_msgSend)(o, s, a, b, c)); }
static id sendRetained4(id o, SEL s, id a, id b, id c, id d) { need(o, s); return CFBridgingRelease(((RF4)objc_msgSend)(o, s, a, b, c, d)); }
static id sendRetained2E(id o, SEL s, id a, id b, NSError **e) { need(o, s); return CFBridgingRelease(((RF2E)objc_msgSend)(o, s, a, b, e)); }

/// Allocates and initializes an instance via raw `objc_msgSend` without ARC over-retaining the +1 result
/// or double-releasing the `self` consumed by `init*`.
static void needInstance(Class c, SEL initSel) {
    if (!c || ![c instancesRespondToSelector:initSel]) {
        fail(@"notes_private_changed", [NSString stringWithFormat:@"NotesShared changed: %@ no longer responds to %@.",
                                                                  c ? NSStringFromClass(c) : @"(nil)",
                                                                  NSStringFromSelector(initSel)]);
    }
}
static id allocInit0(Class c, SEL initSel) {
    needInstance(c, initSel);
    CFTypeRef raw = ((RF0)objc_msgSend)(c, SEL_(alloc));
    return raw ? CFBridgingRelease(((CFTypeRef (*)(CFTypeRef, SEL))objc_msgSend)(raw, initSel)) : nil;
}
static id allocInit1(Class c, SEL initSel, id a) {
    needInstance(c, initSel);
    CFTypeRef raw = ((RF0)objc_msgSend)(c, SEL_(alloc));
    return raw ? CFBridgingRelease(((CFTypeRef (*)(CFTypeRef, SEL, id))objc_msgSend)(raw, initSel, a)) : nil;
}
static id allocInit1B(Class c, SEL initSel, id a, BOOL b) {
    needInstance(c, initSel);
    CFTypeRef raw = ((RF0)objc_msgSend)(c, SEL_(alloc));
    return raw ? CFBridgingRelease(((CFTypeRef (*)(CFTypeRef, SEL, id, BOOL))objc_msgSend)(raw, initSel, a, b)) : nil;
}
static id allocInit2(Class c, SEL initSel, id a, id b) {
    needInstance(c, initSel);
    CFTypeRef raw = ((RF0)objc_msgSend)(c, SEL_(alloc));
    return raw ? CFBridgingRelease(((CFTypeRef (*)(CFTypeRef, SEL, id, id))objc_msgSend)(raw, initSel, a, b)) : nil;
}

#pragma mark - Generic readers

static id safeValue(id obj, NSString *key) {
    if (!obj) return nil;
    NSString *cap = key.length ? [[[key substringToIndex:1] uppercaseString] stringByAppendingString:[key substringFromIndex:1]] : key;
    if (![obj respondsToSelector:NSSelectorFromString(key)] && ![obj respondsToSelector:NSSelectorFromString([@"is" stringByAppendingString:cap])]) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *ex) { return nil; }
}

static NSString *strVal(id obj, NSString *key) {
    id v = safeValue(obj, key);
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

static BOOL boolVal(id obj, NSString *key) {
    id v = safeValue(obj, key);
    return [v respondsToSelector:SEL_(boolValue)] && [v boolValue];
}

static id nn(id v) { return v ?: [NSNull null]; }

/// A JSON true or false, never 1 or 0.
#define YN(x) ((x) ? @YES : @NO)

static NSString *iso(NSDate *d) {
    if (![d isKindOfClass:[NSDate class]]) return nil;
    static NSISO8601DateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [NSISO8601DateFormatter new];
    });
    return [formatter stringFromDate:d];
}

#pragma mark - Loading and store access

static id gContextClass;
static NSManagedObjectContext *gMOC;
static NSURL *gScopedURL;
static BOOL gStarted;

static Class cls(NSString *name) {
    Class c = NSClassFromString(name);
    if (!c) fail(@"notes_private_changed", [NSString stringWithFormat:@"NotesShared class %@ is missing. Apple probably changed it in this macOS update.", name]);
    return c;
}

static NSString *const kBookmarkKey = @"me.mattt.iMCP.notesContainerBookmark";

/// Starts the security scope the Notes service's folder grant carries. Without it the sandbox and
/// TCC both refuse the Notes group container.
static void startScope(void) {
    if (gScopedURL) return;
    NSData *data = [[NSUserDefaults standardUserDefaults] dataForKey:kBookmarkKey];
    if (!data) {
        if (getenv("APP_SANDBOX_CONTAINER_ID")) {
            fail(@"notes_access_needed", @"iMCP has no access to the Notes folder yet. Turn on the Notes service in iMCP Settings and choose the group.com.apple.notes folder when asked.");
        }
        return;
    }
    BOOL stale = NO;
    NSError *e = nil;
    NSURL *url = [NSURL URLByResolvingBookmarkData:data options:NSURLBookmarkResolutionWithSecurityScope relativeToURL:nil bookmarkDataIsStale:&stale error:&e];
    if (!url) fail(@"notes_access_needed", [@"The saved Notes folder access could not be resolved. Turn the Notes service off and on in iMCP Settings to choose the folder again. " stringByAppendingString:errText(e)]);
    if (![url startAccessingSecurityScopedResource]) fail(@"notes_access_needed", @"macOS refused to open the saved Notes folder access. Turn the Notes service off and on in iMCP Settings to choose the folder again.");
    gScopedURL = url;
}

static NSManagedObjectContext *store(void) {
    if (gMOC) return gMOC;
    static dispatch_once_t once;
    static BOOL loaded;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/NotesShared.framework/NotesShared", RTLD_NOW);
        loaded = (h != NULL);
        for (NSString *f in @[ @"NotesSupport", @"NotesUI", @"NotesEditor", @"NotesHTML" ]) {
            dlopen([NSString stringWithFormat:@"/System/Library/PrivateFrameworks/%@.framework/%@", f, f].UTF8String, RTLD_NOW);
        }
    });
    if (!loaded) fail(@"notes_private_unavailable", @"NotesShared could not be loaded on this Mac.");
    startScope();
    Class ctx = cls(@"ICNoteContext");
    if (!gStarted) {
        need(ctx, SEL_(startSharedContextWithOptions:));
        ((VU)objc_msgSend)(ctx, SEL_(startSharedContextWithOptions:), 0);
        gStarted = YES;
    }
    id shared = send0(ctx, SEL_(sharedContext));
    if (!shared) fail(@"store_unavailable", @"Notes' shared context could not be created.");
    gContextClass = shared;
    id moc = send0(shared, SEL_(managedObjectContext));
    if (![moc isKindOfClass:[NSManagedObjectContext class]]) fail(@"notes_private_changed", @"NotesShared no longer provides a managed object context.");
    NSManagedObjectContext *m = moc;
    if (m.persistentStoreCoordinator.persistentStores.count == 0) {
        fail(@"store_unavailable", @"The Notes database did not open. iMCP needs the Notes folder grant and, for private Notes features, the Group Containers read-write entitlement (see the README).");
    }
    gMOC = m;
    return gMOC;
}

/// Runs a block on the context's queue. Exceptions are caught inside and rethrown outside, so
/// they never cross Core Data's block machinery.
static id onContext(NSManagedObjectContext *moc, id (^block)(void)) {
    __block id result = nil;
    __block NSException *thrown = nil;
    [moc performBlockAndWait:^{
        @try {
            result = block();
        } @catch (NSException *ex) {
            thrown = ex;
            // Leave nothing half done in the shared context for a later save to commit.
            if (moc.hasChanges) [moc rollback];
        }
    }];
    if (thrown) @throw thrown;
    return result;
}

/// A second context on the same coordinator, which sees only what was saved.
static NSManagedObjectContext *freshContext(void) {
    NSManagedObjectContext *f = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSPrivateQueueConcurrencyType];
    f.persistentStoreCoordinator = store().persistentStoreCoordinator;
    return f;
}

static void saveContext(NSManagedObjectContext *moc) {
    NSError *e = nil;
    if (![moc save:&e]) {
        [moc rollback];
        fail(@"save_failed", [@"Notes refused the change: " stringByAppendingString:errText(e)]);
    }
}

/// Asks Notes to upload an object it just changed, as Notes does after an edit. Skipped when the object doesn't offer it.
static void markChanged(id object, NSString *reason) {
    if (!object || ![object respondsToSelector:SEL_(updateChangeCountWithReason:)]) return;
    @try { ((V1)objc_msgSend)(object, SEL_(updateChangeCountWithReason:), reason); } @catch (NSException *e) {}
}

/// Discards unsaved edits on the shared context. The context outlives each request, so an edit
/// made before a `fail()` or an exception, and never saved, would otherwise be committed with the
/// next request's save. Does nothing when the context was never opened.
static void rollbackSharedContext(void) {
    NSManagedObjectContext *moc = gMOC;
    if (!moc) return;
    [moc performBlockAndWait:^{
        if (moc.hasChanges) [moc rollback];
    }];
}

#pragma mark - Notes, folders, identifiers

static NSString *noteURI(id note) { return [[[note objectID] URIRepresentation] absoluteString]; }

static NSString *deepLink(id note) {
    NSString *ident = strVal(note, @"identifier");
    return ident.length ? [@"notes://showNote?identifier=" stringByAppendingString:ident] : nil;
}

static BOOL looksLikeUUID(NSString *s) { return s.length && [[NSUUID alloc] initWithUUIDString:s] != nil; }

static NSString *entityName(id obj) { return [[(NSManagedObject *)obj entity] name]; }

/// Finds a note by the Notes-app id (`x-coredata://…/ICNote/pN`), by its UUID, or by a notes:// link.
static id findNoteIn(NSManagedObjectContext *moc, NSString *ident) {
    if (![ident isKindOfClass:[NSString class]] || !ident.length) fail(@"missing_id", @"A note id is required.");
    NSString *text = ident;
    if ([text hasPrefix:@"notes://"] || [text hasPrefix:@"applenotes://"]) {
        NSURLComponents *c = [NSURLComponents componentsWithString:text];
        for (NSURLQueryItem *q in c.queryItems) if ([q.name isEqualToString:@"identifier"]) text = q.value;
    }
    id found = nil;
    if ([text hasPrefix:@"x-coredata://"]) {
        NSURL *u = [NSURL URLWithString:text];
        NSManagedObjectID *oid = u ? [moc.persistentStoreCoordinator managedObjectIDForURIRepresentation:u] : nil;
        if (oid) {
            NSError *e = nil;
            @try { found = [moc existingObjectWithID:oid error:&e]; } @catch (NSException *ex) { found = nil; }
        }
    } else if (looksLikeUUID(text)) {
        NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICNote"];
        r.predicate = [NSPredicate predicateWithFormat:@"identifier ==[c] %@", text];
        r.fetchLimit = 1;
        found = [[moc executeFetchRequest:r error:nil] firstObject];
    }
    if (!found || ![entityName(found) isEqualToString:@"ICNote"]) {
        fail(@"not_found", [NSString stringWithFormat:@"No note with id %@. Use an id from notes_get, notes_fetch, or notes_create.", ident]);
    }
    return found;
}

static id findNote(NSString *ident) { return findNoteIn(store(), ident); }

static BOOL isLocked(id note) { return boolVal(note, @"isPasswordProtected") || boolVal(note, @"passwordProtected"); }

static void requireEditable(id note) {
    if (boolVal(note, @"markedForDeletion")) fail(@"note_deleted", @"That note is deleted.");
    if (isLocked(note)) fail(@"note_locked", @"That note is password protected, so it cannot be changed.");
    if ([note respondsToSelector:SEL_(isEditable)] && !sendB0(note, SEL_(isEditable))) {
        fail(@"note_not_editable", @"Notes says this note cannot be edited (it may be shared read-only or in Recently Deleted).");
    }
    if ([note respondsToSelector:SEL_(isDeletedOrInTrash)] && sendB0(note, SEL_(isDeletedOrInTrash))) {
        fail(@"note_deleted", @"That note is in Recently Deleted.");
    }
    NSDictionary *body = [IMCPNotesRules bodyProblemForNote:note];
    if (body) fail(body[@"code"], body[@"message"]);
}

static void requireReadable(id note) {
    if (isLocked(note)) fail(@"note_locked", @"That note is password protected, so its contents cannot be read.");
}

/// Refuses unless the note is still in the folder the caller named, which is the scope guard the
/// Notes engine's guarded writes take (its `folder_identifier`). The name is the folder's UUID or
/// its x-coredata:// id.
static void requireFolder(id note, id folderIdent) {
    if (![folderIdent isKindOfClass:[NSString class]] || ![folderIdent length]) return;
    id folder = safeValue(note, @"folder");
    BOOL ok = NO;
    NSString *ident = strVal(folder, @"identifier");
    if (ident && [ident caseInsensitiveCompare:folderIdent] == NSOrderedSame) ok = YES;
    if (!ok && folder && [folderIdent hasPrefix:@"x-coredata://"]) {
        NSURL *u = [NSURL URLWithString:folderIdent];
        NSManagedObjectID *oid = u ? [[folder managedObjectContext].persistentStoreCoordinator managedObjectIDForURIRepresentation:u] : nil;
        if (oid && [[folder objectID] isEqual:oid]) ok = YES;
    }
    if (!ok) fail(@"folder_changed", [NSString stringWithFormat:@"The note is no longer in folder %@.", folderIdent]);
}

static NSString *folderPath(id folder) {
    NSMutableArray *parts = [NSMutableArray array];
    id f = folder;
    int guard = 0;
    while (f && guard++ < 12) {
        NSString *t = strVal(f, @"title");
        if (t) [parts insertObject:t atIndex:0];
        f = safeValue(f, @"parent");
    }
    return [parts componentsJoinedByString:@"/"];
}

static NSString *accountName(id folderOrNote) {
    id account = safeValue(folderOrNote, @"account");
    return strVal(account, @"name") ?: @"";
}

/// A folder name without the emoji, symbols, and spaces it starts with, folded for comparison.
static NSString *looseFolderName(NSString *name) {
    NSString *t = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRange r = [t rangeOfCharacterFromSet:NSCharacterSet.alphanumericCharacterSet];
    NSString *stripped = (r.location == NSNotFound) ? t : [t substringFromIndex:r.location];
    return [stripped stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch locale:nil];
}

/// Finds a folder by path ("Personal/Tattoos"), by plain name at any depth ("Tattoos"), or without the emoji the
/// name starts with ("Links" for "🔖 Links"). The first rule that finds exactly one folder decides, in the same
/// order as NotesFolderResolver in the Swift tools: a plain name of a top-level folder, the exact name or path, the
/// loose name or path, then the end of a path. Several matches are refused with their paths.
static id findFolder(NSManagedObjectContext *moc, NSString *path, NSString *accountNameFilter) {
    // A folder identifier (its UUID, or its x-coredata:// id) names the folder directly,
    // as the engine's folder arguments take it.
    if (looksLikeUUID(path) || [path hasPrefix:@"x-coredata://"]) {
        id found = nil;
        if ([path hasPrefix:@"x-coredata://"]) {
            NSURL *u = [NSURL URLWithString:path];
            NSManagedObjectID *oid = u ? [moc.persistentStoreCoordinator managedObjectIDForURIRepresentation:u] : nil;
            if (oid) {
                @try { found = [moc existingObjectWithID:oid error:nil]; } @catch (NSException *ex) { found = nil; }
            }
        } else {
            NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICFolder"];
            r.predicate = [NSPredicate predicateWithFormat:@"identifier ==[c] %@ AND markedForDeletion == NO", path];
            r.fetchLimit = 1;
            found = [[moc executeFetchRequest:r error:nil] firstObject];
        }
        if (found && [entityName(found) isEqualToString:@"ICFolder"]
            && (!accountNameFilter.length || [[accountName(found) lowercaseString] isEqualToString:[accountNameFilter lowercaseString]])) {
            return found;
        }
        fail(@"folder_not_found", [NSString stringWithFormat:@"No folder named %@%@.", path, accountNameFilter.length ? [@" in account " stringByAppendingString:accountNameFilter] : @""]);
    }
    NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICFolder"];
    r.predicate = [NSPredicate predicateWithFormat:@"markedForDeletion == NO"];
    NSMutableArray<NSDictionary *> *all = [NSMutableArray array];
    for (id f in [moc executeFetchRequest:r error:nil] ?: @[]) {
        if (accountNameFilter.length && ![[accountName(f) lowercaseString] isEqualToString:[accountNameFilter lowercaseString]]) continue;
        NSMutableArray *parts = [NSMutableArray array];
        id g = f;
        int guard = 0;
        while (g && guard++ < 12) {
            NSString *t = strVal(g, @"title");
            if (t) [parts insertObject:t atIndex:0];
            g = safeValue(g, @"parent");
        }
        [all addObject:@{ @"folder" : f, @"parts" : parts }];
    }
    NSMutableArray<NSString *> *wanted = [NSMutableArray array];
    for (NSString *p in [path componentsSeparatedByString:@"/"]) [wanted addObject:[p stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];
    NSMutableArray<NSString *> *looseWanted = [NSMutableArray array];
    for (NSString *p in wanted) [looseWanted addObject:looseFolderName(p)];
    NSUInteger n = wanted.count;
    NSArray *(^loose)(NSArray *) = ^NSArray *(NSArray *parts) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSString *p in parts) [out addObject:looseFolderName(p)];
        return out;
    };
    NSMutableArray<BOOL (^)(NSArray *)> *rules = [NSMutableArray array];
    if (n == 1) [rules addObject:^BOOL(NSArray *parts) { return parts.count == 1 && [parts[0] caseInsensitiveCompare:wanted[0]] == NSOrderedSame; }];
    [rules addObject:^BOOL(NSArray *parts) { return [parts isEqual:wanted] || (n == 1 && [parts.lastObject isEqual:wanted[0]]); }];
    [rules addObject:^BOOL(NSArray *parts) { NSArray *l = loose(parts); return [l isEqual:looseWanted] || (n == 1 && [l.lastObject isEqual:looseWanted[0]]); }];
    if (n > 1) {
        [rules addObject:^BOOL(NSArray *parts) { return parts.count > n && [[parts subarrayWithRange:NSMakeRange(parts.count - n, n)] isEqual:wanted]; }];
        [rules addObject:^BOOL(NSArray *parts) { return parts.count > n && [loose([parts subarrayWithRange:NSMakeRange(parts.count - n, n)]) isEqual:looseWanted]; }];
    }
    for (BOOL (^rule)(NSArray *) in rules) {
        NSMutableArray *hits = [NSMutableArray array];
        for (NSDictionary *e in all) if (rule(e[@"parts"])) [hits addObject:e];
        if (hits.count == 1) return hits[0][@"folder"];
        if (hits.count > 1) {
            NSMutableArray *paths = [NSMutableArray array];
            for (NSDictionary *e in hits) [paths addObject:[e[@"parts"] componentsJoinedByString:@"/"]];
            [paths sortUsingSelector:@selector(compare:)];
            fail(@"folder_ambiguous", [NSString stringWithFormat:@"\"%@\" matches more than one folder: %@. Write the full path%@.", path, [paths componentsJoinedByString:@", "], accountNameFilter.length ? @"" : @", or pass account"]);
        }
    }
    fail(@"folder_not_found", [NSString stringWithFormat:@"No folder named %@%@.", path, accountNameFilter.length ? [@" in account " stringByAppendingString:accountNameFilter] : @""]);
    return nil;
}

#pragma mark - Reading a note's body

static const NSUInteger kStyleTitle = 0, kStyleHeading = 1, kStyleSubheading = 2, kStyleBody = 3, kStyleMono = 4, kStyleBullet = 100, kStyleDash = 101, kStyleNumber = 102, kStyleChecklist = 103;

static NSString *styleName(NSUInteger s) {
    switch (s) {
        case kStyleTitle: return @"title";
        case kStyleHeading: return @"heading";
        case kStyleSubheading: return @"subheading";
        case kStyleBody: return @"body";
        case kStyleMono: return @"monospaced";
        case kStyleBullet: return @"bulleted";
        case kStyleDash: return @"dashed";
        case kStyleNumber: return @"numbered";
        case kStyleChecklist: return @"checklist";
        default: return @"unknown";
    }
}

static NSString *paragraphStyleKey(void) {
    static NSString *key;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *p = dlsym(RTLD_DEFAULT, "ICTTAttributeNameParagraphStyle");
        if (p) key = *(NSString *__unsafe_unretained *)p;
    });
    if (!key) fail(@"notes_private_changed", @"NotesShared no longer exports ICTTAttributeNameParagraphStyle.");
    return key;
}

static NSAttributedString *bodyOf(id note) {
    id a = send0(note, SEL_(attributedString));
    return [a isKindOfClass:[NSAttributedString class]] ? a : [[NSAttributedString alloc] initWithString:@""];
}

static NSString *attachmentUTI(id att) {
    if (![att respondsToSelector:SEL_(attachmentUTI)]) return nil;
    id v = ((F0)objc_msgSend)(att, SEL_(attachmentUTI));
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

static BOOL isHashtagUTI(NSString *u) { return [u hasSuffix:@"inlinetextattachment.hashtag"]; }
static BOOL isLinkUTI(NSString *u) { return [u hasSuffix:@"inlinetextattachment.link"]; }

/// Strips the object-replacement characters that stand for attachments.
static NSString *cleanText(NSString *s) {
    return [[s stringByReplacingOccurrencesOfString:@"￼" withString:@""] stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
}

static NSString *stripHash(NSString *t) {
    NSString *s = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([s hasPrefix:@"#"]) s = [s substringFromIndex:1];
    return s;
}

/// The text the person sees for an inline attachment (a tag, a note link).
static NSString *inlineAlt(id textAttachment) {
    for (NSString *k in @[ @"altText", @"displayText" ]) {
        NSString *v = strVal(textAttachment, k);
        if (v.length) return v;
    }
    return @"";
}

/// The Core Data object behind an inline text attachment (a tag or a note link). The attachment
/// can find it itself in most contexts; where it cannot, it is matched by identifier among the
/// note's own inline attachments.
static id modelInlineAttachment(id textAttachment, id note, NSManagedObjectContext *moc) {
    if ([textAttachment respondsToSelector:SEL_(inlineAttachmentInContext:)]) {
        id m = ((F1)objc_msgSend)(textAttachment, SEL_(inlineAttachmentInContext:), moc);
        if (m) return m;
    }
    NSString *ident = nil;
    if ([textAttachment respondsToSelector:SEL_(attachmentIdentifier)]) {
        id v = ((F0)objc_msgSend)(textAttachment, SEL_(attachmentIdentifier));
        if ([v isKindOfClass:[NSString class]]) ident = v;
    }
    id set = safeValue(note, @"inlineAttachments");
    if (ident && [set respondsToSelector:@selector(allObjects)]) {
        for (id m in [set allObjects]) if ([strVal(m, @"identifier") isEqualToString:ident]) return m;
    }
    return nil;
}

static id modelAttachment(id textAttachment, NSManagedObjectContext *moc) {
    if (![textAttachment respondsToSelector:SEL_(attachmentInContext:)]) return nil;
    return ((F1)objc_msgSend)(textAttachment, SEL_(attachmentInContext:), moc);
}

/// The text of a table, row by row, or nil when the model cannot be read.
static NSArray *tableRows(id attachment) {
    id model = safeValue(attachment, @"tableModel");
    id table = safeValue(model, @"table");
    if (!table || ![table respondsToSelector:SEL_(rowCount)] || ![table respondsToSelector:SEL_(columnCount)] || ![table respondsToSelector:SEL_(stringForColumnIndex:rowIndex:)]) return nil;
    NSUInteger rows = ((UL0)objc_msgSend)(table, SEL_(rowCount));
    NSUInteger cols = ((UL0)objc_msgSend)(table, SEL_(columnCount));
    if (rows > 1000 || cols > 100) return nil;
    NSMutableArray *out = [NSMutableArray array];
    for (NSUInteger r = 0; r < rows; r++) {
        NSMutableArray *row = [NSMutableArray array];
        for (NSUInteger c = 0; c < cols; c++) {
            id s = ((id (*)(id, SEL, NSUInteger, NSUInteger))objc_msgSend)(table, SEL_(stringForColumnIndex:rowIndex:), c, r);
            NSString *t = [s isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)s string] : ([s isKindOfClass:[NSString class]] ? s : @"");
            // A copy: a cell's string can be a live view of its mergeable text, which a later edit changes in place,
            // and the rows read before an edit must keep the text they had.
            [row addObject:[NSString stringWithString:t]];
        }
        [out addObject:row];
    }
    return out;
}

/// The tag a hashtag attachment shows, without the #.
static NSString *tagText(id textAttachment, id note, NSManagedObjectContext *moc) {
    NSString *alt = inlineAlt(textAttachment);
    if (!alt.length) {
        id model = modelInlineAttachment(textAttachment, note, moc);
        if (model) alt = strVal(model, @"altText") ?: strVal(model, @"displayText") ?: @"";
    }
    return stripHash(alt);
}

/// Everything in the body that is not plain text: tags, note links, tables, other attachments.
/// `moc` is the context the note lives in.
static NSArray *bodyObjects(id note, NSManagedObjectContext *moc, BOOL withTableRows) {
    NSAttributedString *body = bodyOf(note);
    NSMutableArray *out = [NSMutableArray array];
    [body enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, body.length) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (!value) return;
        NSString *uti = attachmentUTI(value) ?: @"";
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        d[@"uti"] = uti;
        d[@"location"] = @(range.location);
        // The attachment's own identifier, which notes_edit's set_cell, delete_attachment and move_attachment take.
        id ident = [value respondsToSelector:SEL_(attachmentIdentifier)] ? ((F0)objc_msgSend)(value, SEL_(attachmentIdentifier)) : nil;
        if ([ident isKindOfClass:[NSString class]]) d[@"identifier"] = ident;
        if (isHashtagUTI(uti)) {
            d[@"kind"] = @"tag";
            d[@"tag"] = tagText(value, note, moc);
        } else if (isLinkUTI(uti)) {
            d[@"kind"] = @"note_link";
            id inline_ = modelInlineAttachment(value, note, moc);
            NSString *labelText = inlineAlt(value);
            if (!labelText.length && inline_) labelText = strVal(inline_, @"altText") ?: @"";
            d[@"label"] = labelText;
            id target = safeValue(inline_, @"linkedNote");
            if (target) {
                d[@"targetId"] = nn(noteURI(target));
                d[@"targetIdentifier"] = nn(strVal(target, @"identifier"));
                d[@"targetTitle"] = nn(strVal(target, @"title"));
                d[@"url"] = nn(deepLink(target));
            }
        } else if ([uti isEqualToString:@"com.apple.notes.table"]) {
            d[@"kind"] = @"table";
            if (withTableRows) {
                id att = modelAttachment(value, moc);
                NSArray *rows = att ? tableRows(att) : nil;
                if (rows) { d[@"rows"] = rows; d[@"rowCount"] = @(rows.count); d[@"columnCount"] = @(rows.count ? [rows[0] count] : 0); }
            }
        } else if ([uti hasPrefix:@"com.apple.drawing"]) {
            d[@"kind"] = @"drawing";
        } else if ([uti isEqualToString:@"com.apple.paper"]) {
            d[@"kind"] = @"paper";
        } else {
            d[@"kind"] = @"attachment";
        }
        [out addObject:d];
    }];
    return out;
}

static NSArray *tagsOf(NSArray *objects) {
    NSMutableArray *tags = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSDictionary *o in objects) {
        if (![o[@"kind"] isEqualToString:@"tag"]) continue;
        NSString *t = o[@"tag"];
        if (t.length && [seen member:[t lowercaseString]] == nil) { [seen addObject:[t lowercaseString]]; [tags addObject:t]; }
    }
    return tags;
}

/// One block per paragraph, in body order.
static NSArray *blocksOf(id note, NSUInteger limit) {
    NSAttributedString *body = bodyOf(note);
    NSString *s = body.string;
    NSMutableArray *blocks = [NSMutableArray array];
    NSUInteger pos = 0, index = 0;
    NSString *key = paragraphStyleKey();
    while (pos <= s.length && blocks.count < limit) {
        if (pos == s.length && index > 0) break;
        NSUInteger start, end, contentsEnd;
        [s getParagraphStart:&start end:&end contentsEnd:&contentsEnd forRange:NSMakeRange(pos, 0)];
        NSString *text = [s substringWithRange:NSMakeRange(start, contentsEnd - start)];
        NSMutableDictionary *b = [NSMutableDictionary dictionary];
        b[@"index"] = @(index);
        b[@"text"] = cleanText(text);
        id style = body.length > start ? [body attribute:key atIndex:start effectiveRange:nil] : nil;
        NSUInteger st = kStyleBody;
        if (style && [style respondsToSelector:SEL_(style)]) st = ((U0)objc_msgSend)(style, SEL_(style));
        NSMutableArray *kinds = [NSMutableArray array];
        if (contentsEnd > start) {
            [body enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(start, contentsEnd - start) options:0 usingBlock:^(id v, NSRange r, BOOL *stop) {
                if (!v) return;
                NSString *u = attachmentUTI(v) ?: @"";
                [kinds addObject:isHashtagUTI(u) ? @"tag" : isLinkUTI(u) ? @"note_link" : [u isEqualToString:@"com.apple.notes.table"] ? @"table" : @"attachment"];
            }];
        }
        if (kinds.count) b[@"objects"] = kinds;
        b[@"style"] = styleName(st);
        b[@"styleType"] = @(st);
        if (style && [style respondsToSelector:SEL_(indent)]) b[@"indent"] = @(((UL0)objc_msgSend)(style, SEL_(indent)));
        if (style && [style respondsToSelector:SEL_(isBlockQuote)] && sendB0(style, SEL_(isBlockQuote))) b[@"blockQuote"] = @YES;
        if (st == kStyleChecklist) {
            id todo = safeValue(style, @"todo");
            b[@"done"] = YN(todo && [todo respondsToSelector:SEL_(done)] && sendB0(todo, SEL_(done)));
            id uuid = safeValue(todo, @"uuid");
            if ([uuid isKindOfClass:[NSUUID class]]) b[@"checklistItemId"] = [(NSUUID *)uuid UUIDString];
        }
        [blocks addObject:b];
        index++;
        if (end >= s.length) break;
        pos = end;
    }
    return blocks;
}

static NSDictionary *noteSummary(id note) {
    id folder = safeValue(note, @"folder");
    return @{
        @"id" : nn(noteURI(note)),
        @"identifier" : nn(strVal(note, @"identifier")),
        @"title" : nn(strVal(note, @"title")),
        @"folder" : nn(folder ? folderPath(folder) : nil),
        @"account" : accountName(note),
        @"pinned" : YN(boolVal(note, @"isPinned")),
        @"locked" : YN(isLocked(note)),
        @"modified" : nn(iso(safeValue(note, @"modificationDate"))),
        @"link" : nn(deepLink(note)),
    };
}

#pragma mark - Paragraph identifiers

/// The identifier that Notes keeps on a paragraph's style, which a paragraph link names.
static NSString *paragraphIdentifier(id style) {
    id uuid = safeValue(style, @"uuid");
    return [uuid isKindOfClass:[NSUUID class]] ? [(NSUUID *)uuid UUIDString] : nil;
}

/// Every paragraph in body order, each with its text, its own identifier, and every identifier
/// that appears anywhere in it. A link can only name an identifier that no other paragraph has.
static NSArray *paragraphsOf(NSAttributedString *body, NSString *key) {
    NSString *s = body.string;
    NSMutableArray *paragraphs = [NSMutableArray array];
    NSUInteger pos = 0, index = 0;
    while (pos < s.length) {
        NSUInteger start, end, contentsEnd;
        [s getParagraphStart:&start end:&end contentsEnd:&contentsEnd forRange:NSMakeRange(pos, 0)];
        NSMutableSet *identifiers = [NSMutableSet set];
        [body enumerateAttribute:key inRange:NSMakeRange(start, end - start) options:0 usingBlock:^(id style, NSRange r, BOOL *stop) {
            NSString *identifier = paragraphIdentifier(style);
            if (identifier) [identifiers addObject:identifier];
        }];
        NSString *first = paragraphIdentifier([body attribute:key atIndex:start effectiveRange:nil]);
        [paragraphs addObject:@{
            @"index" : @(index),
            @"text" : cleanText([s substringWithRange:NSMakeRange(start, contentsEnd - start)]),
            @"identifier" : nn(first),
            @"identifiers" : identifiers.allObjects,
        }];
        index++;
        pos = end;
    }
    return paragraphs;
}

#pragma mark - Reading through an independent context

/// Runs `block` on a note re-fetched in a fresh context, so it sees only what was saved.
static id readFresh(id note, id (^block)(id freshNote, NSManagedObjectContext *fresh)) {
    NSManagedObjectID *oid = [note objectID];
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        // The coordinator's row cache keeps what this process last read. Another process, such as the Notes app or
        // a Notes engine, writes the store without telling it, so a context that trusts the cache reads old rows.
        f.stalenessInterval = 0;
        NSError *e = nil;
        id n = [f existingObjectWithID:oid error:&e];
        if (!n) fail(@"verify_failed", [@"The note could not be read back: " stringByAppendingString:errText(e)]);
        return block(n, f);
    });
}

#pragma mark - Revisions

static NSString *revisionOf(id note) {
    id modified = safeValue(note, @"modificationDate");
    return [IMCPNotesRules revisionOfText:bodyOf(note).string
                                 modified:[modified isKindOfClass:[NSDate class]] ? modified : nil
                                   blocks:blocksOf(note, NSUIntegerMax)];
}

/// The revision of the note as it is saved now, read through a new context that takes nothing from
/// what this process read earlier.
static NSString *savedRevision(id note) {
    NSManagedObjectID *oid = [note objectID];
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        NSError *e = nil;
        id n = [f existingObjectWithID:oid error:&e];
        if (!n) fail(@"verify_failed", [@"The note could not be read: " stringByAppendingString:errText(e)]);
        return revisionOf(n);
    });
}

/// Drops what the writing context holds of a note and its noteData so mutations never operate on stale cached objects.
static void reloadNoteInContext(id note, NSManagedObjectContext *m) {
    if (![note isKindOfClass:[NSManagedObject class]]) return;
    NSTimeInterval staleness = m.stalenessInterval;
    m.stalenessInterval = 0;
    @try {
        id data = safeValue(note, @"noteData");
        if ([data isKindOfClass:[NSManagedObject class]]) [m refreshObject:data mergeChanges:NO];
        [m refreshObject:note mergeChanges:NO];
    } @finally {
        m.stalenessInterval = staleness;
    }
}

/// Drops what the writing context holds of a note and returns the revision of what it then reads.
static NSString *revisionAfterReload(NSManagedObject *note, NSManagedObjectContext *m) {
    reloadNoteInContext(note, m);
    return revisionOf(note);
}

/// Whether the note still has the revision that was taken before the caller's content hash was
/// checked. `args[@"expectedRevisions"]` holds it, keyed by the note id as given; without that key
/// the caller asked for no check, but the writing context's copy is still refreshed before mutating.
/// Call it on the writing context's queue, just before the edit.
static BOOL isUnchanged(id note, id ident, NSDictionary *args, NSManagedObjectContext *m) {
    id expected = args[@"expectedRevisions"];
    if (!expected) {
        reloadNoteInContext(note, m);
        return YES;
    }
    id want = [expected isKindOfClass:[NSDictionary class]] && ident ? expected[ident] : nil;
    if (![want isKindOfClass:[NSString class]] || ![savedRevision(note) isEqualToString:want]) return NO;
    // Always refresh the writing context's copy of note and noteData so non-body fields (such as
    // isPinned or folder) and body bytes match the store before any mutation.
    return [revisionAfterReload(note, m) isEqualToString:want];
}

static NSString *const kStaleMessage = @"The note changed after it was read, so nothing was written. Read the note again with notes_get, and make the change to its current text.";

static void requireUnchanged(id note, NSDictionary *args, NSManagedObjectContext *m) {
    if (!isUnchanged(note, args[@"id"], args, m)) fail(@"stale", kStaleMessage);
}

#pragma mark - Actions: reads

/// The note's Notes-app id and the revision of its saved state, for a guarded write. Its folder's
/// identifier and id ride along, so a preview can check a folderIdentifier in either form.
static NSDictionary *actionRevision(NSDictionary *args) {
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        id note = findNoteIn(f, args[@"id"]);
        requireReadable(note);
        NSMutableDictionary *out = [NSMutableDictionary dictionaryWithDictionary:@{
            @"id" : nn(noteURI(note)),
            @"revision" : revisionOf(note),
            @"pinned" : YN(boolVal(note, @"isPinned")),
        }];
        id folder = safeValue(note, @"folder");
        if (folder) {
            out[@"folderIdentifier"] = nn(strVal(folder, @"identifier"));
            out[@"folderId"] = nn(noteURI(folder));
        }
        return out;
    });
}

static NSDictionary *actionStatus(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        NSMutableArray *missing = [NSMutableArray array];
        NSArray *checks = @[
            @[ @"ICNote", @"attributedString", @0 ], @[ @"ICNote", @"appendAttributedString:error:", @0 ], @[ @"ICNote", @"addHashtagToNoteBody:onlyIfMissing:", @0 ],
            @[ @"ICNote", @"replaceCharactersInRange:withAttributedString:options:error:", @0 ], @[ @"ICNote", @"addTableAttachmentWithText:", @0 ],
            @[ @"ICNote", @"setIsPinned:", @0 ], @[ @"ICNote", @"newNoteWithAttributedString:inFolder:error:", @1 ], @[ @"ICHashtag", @"hashtagWithDisplayText:account:createIfNecessary:", @1 ],
            @[ @"ICInlineAttachment", @"newLinkAttachmentToNote:fromNote:parentAttachment:", @1 ], @[ @"ICInlineTextAttachment", @"textAttachmentWithAttachment:", @1 ],
            @[ @"ICMarkdownRepresentation", @"attributedMarkdownStringFromPlainMarkdown:error:", @1 ], @[ @"ICTTParagraphStyle", @"defaultParagraphStyle", @1 ],
            @[ @"ICTTTodo", @"initWithIdentifier:done:", @0 ], @[ @"ICTTAttachment", @"setAttachmentIdentifier:", @0 ],
            @[ @"ICTTParagraphStyle", @"uuid", @0 ], @[ @"ICTTParagraphStyle", @"setUuid:", @0 ],
            @[ @"ICTTMergeableStringVersionedDocument", @"initWithData:replicaID:", @0 ], @[ @"ICTTMergeableStringVersionedDocument", @"mergeableString", @0 ],
            @[ @"ICTTMergeableString", @"attributedString", @0 ], @[ @"ICNote", @"setCurrentReplicaID:", @0 ],
            @[ @"ICTTMergeableString", @"setReplicaUUID:", @0 ], @[ @"ICTTFont", @"initWithName:size:hints:", @0 ],
            @[ @"ICTTFont", @"fontHints", @0 ], @[ @"ICTTParagraphStyle", @"setTodo:", @0 ], @[ @"ICTTParagraphStyle", @"setStyle:", @0 ],
        ];
        for (NSArray *c in checks) {
            Class k = NSClassFromString(c[0]);
            if (!k) { [missing addObject:[c[0] stringByAppendingString:@" (class)"]]; continue; }
            SEL s = NSSelectorFromString(c[1]);
            BOOL ok = [c[2] boolValue] ? [k respondsToSelector:s] : [k instancesRespondToSelector:s];
            if (!ok) [missing addObject:[NSString stringWithFormat:@"%@ %@", c[0], c[1]]];
        }
        NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICNote"];
        r.predicate = [NSPredicate predicateWithFormat:@"markedForDeletion == NO"];
        NSUInteger notes = [m countForFetchRequest:r error:nil];
        NSOperatingSystemVersion v = [NSProcessInfo processInfo].operatingSystemVersion;
        return @{ @"os" : [NSString stringWithFormat:@"%ld.%ld.%ld", (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion],
                  @"storeOpen" : @YES, @"notes" : @(notes), @"missingSelectors" : missing,
                  @"stores" : @(m.persistentStoreCoordinator.persistentStores.count) };
    });
}

#pragma mark - Upload state and replicas (read only)

/// A true or false from a selector, or the string "unknown" when the object does not answer it.
static id boolOrUnknown(id obj, SEL s) {
    if (!obj || ![obj respondsToSelector:s]) return @"unknown";
    @try { return YN(((B0)objc_msgSend)(obj, s)); } @catch (NSException *ex) { return @"unknown"; }
}

static BOOL isCollection(id v) {
    return [v isKindOfClass:[NSSet class]] || [v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSOrderedSet class]];
}

/// The count of a note's attachments (visible ones, plus inline ones such as tags and note links) that Notes
/// has not uploaded yet, or "unknown" when the attachments can't be listed.
static id attachmentsPendingOf(id note) {
    @try {
        if (![note respondsToSelector:SEL_(visibleAttachments)]) return @"unknown";
        NSUInteger pending = 0;
        for (NSString *name in @[ @"visibleAttachments", @"visibleInlineAttachments" ]) {
            SEL s = NSSelectorFromString(name);
            if (![note respondsToSelector:s]) continue;
            id collection = ((F0)objc_msgSend)(note, s);
            if (collection && !isCollection(collection)) {
                if ([name isEqualToString:@"visibleAttachments"]) return @"unknown";
                continue;
            }
            for (id a in collection) if ([boolOrUnknown(a, SEL_(needsToBePushedToCloud)) isEqual:@YES]) pending++;
        }
        return @(pending);
    } @catch (NSException *ex) { return @"unknown"; }
}

/// What Notes knows locally about uploading a note (never forces a sync): the note's own pending flag
/// (-[ICCloudSyncingObject needsToBePushedToCloud]), the count of its attachments still pending, whether it has a
/// server record (-[ICCloudSyncingObject serverRecord] is nil until a push or fetch has happened), and whether it is
/// in an iCloud account at all. Anything that can't be read is the string "unknown".
static NSDictionary *cloudSyncOf(id note) {
    id everPushed = @"unknown";
    @try {
        if ([note respondsToSelector:SEL_(serverRecord)]) everPushed = YN(((F0)objc_msgSend)(note, SEL_(serverRecord)) != nil);
    } @catch (NSException *ex) {}
    return @{
        @"notePending" : boolOrUnknown(note, SEL_(needsToBePushedToCloud)),
        @"attachmentsPending" : attachmentsPendingOf(note),
        @"everPushed" : everPushed,
        @"inICloudAccount" : boolOrUnknown(note, SEL_(isInICloudAccount)),
    };
}

static NSData *savedNoteData(id note);

/// The number of replica UUIDs in a mergeable string's vector timestamp, or nil.
static NSNumber *replicaCountOfMergeableString(id string) {
    if (!string || ![string respondsToSelector:SEL_(timestamp)]) return nil;
    // A note's timestamp is an ICTTVectorMultiTimestamp, which answers sortedUUIDs but not allUUIDs.
    id vector = ((F0)objc_msgSend)(string, SEL_(timestamp));
    SEL list = [vector respondsToSelector:SEL_(sortedUUIDs)] ? SEL_(sortedUUIDs)
        : [vector respondsToSelector:SEL_(allUUIDs)] ? SEL_(allUUIDs) : NULL;
    if (!list) return nil;
    id all = ((F0)objc_msgSend)(vector, list);
    return isCollection(all) ? @([all count]) : nil;
}

/// How many replica (sync identity) UUIDs the note's merge state holds. A note read in a fresh context has
/// usually not loaded its document, so its `mergeableString` has no timestamp; the saved note data is then
/// decoded with ICTTMergeableStringVersionedDocument, as the edit preview does, and read from there.
/// "unknown" when neither works.
static id replicaCountOf(id note) {
    @try {
        if ([note respondsToSelector:SEL_(hasLoadedDocument)] && sendB0(note, SEL_(hasLoadedDocument))) {
            NSNumber *count = replicaCountOfMergeableString(((F0)objc_msgSend)(note, SEL_(mergeableString)));
            if (count) return count;
        }
        NSData *data = savedNoteData(note);
        Class docClass = cls(@"ICTTMergeableStringVersionedDocument");
        if (data.length == 0 || !docClass || ![docClass instancesRespondToSelector:SEL_(initWithData:replicaID:)]) return @"unknown";
        // No replica of our own, so the count is only the replicas the saved document records.
        id doc = allocInit2(docClass, SEL_(initWithData:replicaID:), data, nil);
        NSNumber *count = doc ? replicaCountOfMergeableString(send0(doc, SEL_(mergeableString))) : nil;
        if (count) return count;
    } @catch (NSException *ex) {}
    return @"unknown";
}

/// How many notes wait to upload, per account (read only, never forces a sync). Read through a fresh context so
/// Notes' own uploads in another process show up. Notes with no folder (abandoned Quick Note drafts) and notes
/// marked for deletion are not counted. Stops after `syncStatusNoteLimit` notes and says so.
static const NSUInteger syncStatusNoteLimit = 20000;

static NSDictionary *actionSyncStatus(NSDictionary *args) {
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICNote"];
        r.predicate = [NSPredicate predicateWithFormat:@"markedForDeletion == NO"];
        r.fetchLimit = syncStatusNoteLimit + 1;
        r.fetchBatchSize = 200;
        NSError *e = nil;
        NSArray *notes = [f executeFetchRequest:r error:&e];
        if (!notes) fail(@"sync_status_failed", [@"The notes could not be listed: " stringByAppendingString:errText(e)]);
        BOOL truncated = notes.count > syncStatusNoteLimit;
        NSMutableDictionary<NSString *, NSMutableDictionary *> *byAccount = [NSMutableDictionary dictionary];
        NSUInteger seen = 0;
        for (id note in notes) {
            if (seen >= syncStatusNoteLimit) break;
            seen++;
            @autoreleasepool {
                if (!safeValue(note, @"folder")) continue;
                NSString *account = accountName(note);
                if (account.length == 0) account = @"Unknown";
                NSMutableDictionary *row = byAccount[account];
                if (!row) {
                    row = [@{ @"notes" : @0, @"uploadPending" : @0, @"notePending" : @0, @"attachmentsPending" : @0, @"unknown" : @0 } mutableCopy];
                    byAccount[account] = row;
                }
                NSDictionary *sync = cloudSyncOf(note);
                id notePending = sync[@"notePending"], attachments = sync[@"attachmentsPending"];
                BOOL noteIsPending = [notePending isEqual:@YES];
                BOOL noteUnknown = ![notePending isKindOfClass:[NSNumber class]];
                BOOL attachmentsUnknown = ![attachments isKindOfClass:[NSNumber class]];
                NSUInteger attachmentCount = attachmentsUnknown ? 0 : [attachments unsignedIntegerValue];
                row[@"notes"] = @([row[@"notes"] unsignedIntegerValue] + 1);
                if (noteIsPending) row[@"notePending"] = @([row[@"notePending"] unsignedIntegerValue] + 1);
                row[@"attachmentsPending"] = @([row[@"attachmentsPending"] unsignedIntegerValue] + attachmentCount);
                if (noteIsPending || attachmentCount > 0) row[@"uploadPending"] = @([row[@"uploadPending"] unsignedIntegerValue] + 1);
                else if (noteUnknown || attachmentsUnknown) row[@"unknown"] = @([row[@"unknown"] unsignedIntegerValue] + 1);
                // Let go of what this note loaded, so a large library stays small in memory.
                [f refreshObject:note mergeChanges:NO];
            }
        }
        NSMutableArray *accounts = [NSMutableArray array];
        for (NSString *name in [byAccount.allKeys sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)]) {
            NSMutableDictionary *row = [byAccount[name] mutableCopy];
            row[@"account"] = name;
            [accounts addObject:row];
        }
        return @{ @"accounts" : accounts, @"truncated" : YN(truncated) };
    });
}

/// Of the notes named in `ids` (store URIs or UUIDs: the notes iMCP changed), the ones whose upload waits
/// (their own change or an attachment: uploadPending as `sync.status` counts it), as store URIs that Notes'
/// scripting accepts as note ids (read only, never forces a sync). With `all` true and no `ids`, every such
/// note in the library, which is what an explicit sync nudge asks for. With neither, none. Notes that are
/// password protected, have no folder, are marked for deletion, or are in Recently Deleted are left out: a
/// scripting `move` of a note in Recently Deleted marks its attachments for deletion.
/// Stops after `syncPendingLimit` notes and says so.
static const NSUInteger syncPendingLimit = 200;

static BOOL noteIsInTrash(id note);

static NSDictionary *actionSyncPending(NSDictionary *args) {
    NSMutableArray<NSString *> *wantedItems = [NSMutableArray array];
    if ([args[@"ids"] isKindOfClass:[NSArray class]]) {
        for (id item in args[@"ids"]) if ([item isKindOfClass:[NSString class]] && [item length]) [wantedItems addObject:item];
    }
    BOOL all = [args[@"all"] boolValue];
    if (!all && wantedItems.count == 0) return @{ @"ids" : @[], @"truncated" : YN(NO) };
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        NSArray *notes = nil;
        BOOL truncated = NO;
        if (all) {
            NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICNote"];
            r.predicate = [NSPredicate predicateWithFormat:@"markedForDeletion == NO"];
            r.fetchLimit = syncStatusNoteLimit + 1;
            r.fetchBatchSize = 200;
            NSError *e = nil;
            notes = [f executeFetchRequest:r error:&e];
            if (!notes) fail(@"sync_pending_failed", [@"The notes could not be listed: " stringByAppendingString:errText(e)]);
            truncated = notes.count > syncStatusNoteLimit;
        } else {
            NSMutableArray *resolved = [NSMutableArray array];
            NSMutableSet<NSManagedObjectID *> *seenOIDs = [NSMutableSet set];
            NSMutableSet<NSString *> *uuids = [NSMutableSet set];
            for (NSString *item in wantedItems) {
                if ([[item lowercaseString] hasPrefix:@"x-coredata://"]) {
                    NSURL *u = [NSURL URLWithString:item];
                    NSManagedObjectID *oid = u ? [f.persistentStoreCoordinator managedObjectIDForURIRepresentation:u] : nil;
                    if (!oid || [seenOIDs containsObject:oid]) continue;
                    id obj = nil;
                    @try { obj = [f existingObjectWithID:oid error:nil]; } @catch (NSException *ex) { obj = nil; }
                    if (obj && [entityName(obj) isEqualToString:@"ICNote"] && !boolVal(obj, @"markedForDeletion")) {
                        [seenOIDs addObject:oid];
                        [resolved addObject:obj];
                    }
                } else if (looksLikeUUID(item)) {
                    [uuids addObject:item];
                    [uuids addObject:[item uppercaseString]];
                    [uuids addObject:[item lowercaseString]];
                }
            }
            if (uuids.count > 0) {
                NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICNote"];
                r.predicate = [NSPredicate predicateWithFormat:@"identifier IN %@ AND markedForDeletion == NO", uuids];
                NSError *e = nil;
                NSArray *byUUID = [f executeFetchRequest:r error:&e];
                if (!byUUID) fail(@"sync_pending_failed", [@"The notes could not be listed: " stringByAppendingString:errText(e)]);
                for (id note in byUUID) {
                    NSManagedObjectID *oid = [note objectID];
                    if (![seenOIDs containsObject:oid]) {
                        [seenOIDs addObject:oid];
                        [resolved addObject:note];
                    }
                }
            }
            notes = resolved;
        }
        NSUInteger seen = 0;
        NSMutableArray *ids = [NSMutableArray array];
        for (id note in notes) {
            if (all && seen >= syncStatusNoteLimit) { truncated = YES; break; }
            seen++;
            @autoreleasepool {
                NSString *uri = noteURI(note);
                if (safeValue(note, @"folder") && !isLocked(note) && !noteIsInTrash(note)) {
                    NSDictionary *sync = cloudSyncOf(note);
                    id attachments = sync[@"attachmentsPending"];
                    BOOL pending = [sync[@"notePending"] isEqual:@YES]
                        || ([attachments isKindOfClass:[NSNumber class]] && [attachments unsignedIntegerValue] > 0);
                    if (pending) {
                        if (ids.count >= syncPendingLimit) { truncated = YES; break; }
                        [ids addObject:uri];
                    }
                }
                [f refreshObject:note mergeChanges:NO];
            }
        }
        return @{ @"ids" : ids, @"truncated" : YN(truncated) };
    });
}

static NSArray *editParagraphs(NSAttributedString *body, BOOL withComponents);

static NSDictionary *actionStructure(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id found = findNote(args[@"id"]);
        // Everything is read through a fresh context. The shared context keeps the note's text and lock state from when
        // it was last loaded here, so check readability and read structure on the fresh object.
        return readFresh(found, ^id(id note, NSManagedObjectContext *f) {
            requireReadable(note);
            NSArray *objects = bodyObjects(note, f, YES);
            NSArray *blocks = blocksOf(note, 5000);
            NSArray *checklist = [IMCPNotesRules checklistItemsFromBlocks:blocks];
            NSUInteger done = 0;
            for (NSDictionary *c in checklist) if ([c[@"done"] boolValue]) done++;
            NSMutableDictionary *out = [noteSummary(note) mutableCopy];
            out[@"tags"] = tagsOf(objects);
            out[@"checklist"] = @{ @"total" : @(checklist.count), @"done" : @(done), @"items" : checklist };
            out[@"objects"] = objects;
            NSMutableArray *tables = [NSMutableArray array], *links = [NSMutableArray array];
            for (NSDictionary *o in objects) {
                if ([o[@"kind"] isEqualToString:@"table"]) [tables addObject:o];
                if ([o[@"kind"] isEqualToString:@"note_link"]) [links addObject:o];
            }
            out[@"tables"] = tables;
            out[@"links"] = links;
            if ([args[@"blocks"] boolValue]) out[@"blocks"] = blocks;
            if ([args[@"paragraphs"] boolValue]) {
                // The paragraphs as notes_edit counts them (an empty last paragraph after a final line feed is not one).
                NSArray *all = editParagraphs(bodyOf(note), NO);
                NSUInteger count = all.count > 1 && [[all.lastObject objectForKey:@"text"] length] == 0 ? all.count - 1 : all.count;
                NSMutableArray *list = [NSMutableArray array];
                for (NSUInteger i = 0; i < count; i++) {
                    NSDictionary *e = all[i];
                    NSString *t = e[@"text"];
                    NSMutableDictionary *row = [@{ @"index" : @(i), @"style" : e[@"style"], @"text" : t.length > 200 ? [[t substringToIndex:200] stringByAppendingString:@"…"] : t,
                                                   @"hasAttachment" : YN([t rangeOfString:@"\uFFFC"].location != NSNotFound), @"links" : e[@"links"] } mutableCopy];
                    if (![e[@"checked"] isKindOfClass:[NSNull class]]) row[@"checked"] = e[@"checked"];
                    [list addObject:row];
                }
                out[@"paragraphs"] = list;
            }
            out[@"blockCount"] = @(blocks.count);
            out[@"cloudSync"] = cloudSyncOf(note);
            return out;
        });
    });
}

static NSDictionary *actionChecklistGet(NSDictionary *args) {
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        id note = findNoteIn(f, args[@"id"]);
        requireReadable(note);
        NSArray *items = [IMCPNotesRules checklistItemsFromBlocks:blocksOf(note, 5000)];
        NSUInteger done = 0;
        for (NSDictionary *item in items) if ([item[@"done"] boolValue]) done++;
        return @{ @"id" : nn(noteURI(note)), @"title" : nn(strVal(note, @"title")), @"total" : @(items.count), @"done" : @(done), @"items" : items };
    });
}

static NSDictionary *actionTableGet(NSDictionary *args) {
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        id note = findNoteIn(f, args[@"id"]);
        requireReadable(note);
        NSMutableArray *tables = [NSMutableArray array];
        for (NSDictionary *o in bodyObjects(note, f, YES)) if ([o[@"kind"] isEqualToString:@"table"]) [tables addObject:o];
        return @{ @"id" : nn(noteURI(note)), @"tables" : tables };
    });
}

static NSArray *allAttachmentsOf(id note, NSManagedObjectContext *m);

/// The audio model of an attachment, through its `audioModel` or a fresh `ICAttachmentAudioModel`, or nil.
static id audioModelForAttachment(id attachment) {
    if (!attachment) return nil;
    @try {
        if ([attachment respondsToSelector:SEL_(audioModel)]) return send0(attachment, SEL_(audioModel));
        Class modelClass = NSClassFromString(@"ICAttachmentAudioModel");
        if (modelClass && [modelClass instancesRespondToSelector:SEL_(initWithAttachment:)]) {
            return allocInit1(modelClass, SEL_(initWithAttachment:), attachment);
        }
    } @catch (__unused NSException *exception) {
    }
    return nil;
}

/// The transcript Notes already stored for a note's voice recordings (or one recording by
/// attachmentIdentifier), without running speech recognition.
static NSDictionary *actionTranscriptGet(NSDictionary *args) {
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        id note = findNoteIn(f, args[@"id"]);
        requireReadable(note);
        NSString *wanted = [args[@"attachmentIdentifier"] isKindOfClass:[NSString class]] ? args[@"attachmentIdentifier"] : nil;
        NSArray *candidates = nil;
        @try {
            if ([note respondsToSelector:SEL_(attachmentsInOrder)]) {
                id ordered = ((F0)objc_msgSend)(note, SEL_(attachmentsInOrder));
                if ([ordered isKindOfClass:[NSArray class]] && [ordered count]) candidates = ordered;
            }
        } @catch (__unused NSException *exception) {
        }
        if (!candidates) {
            id visible = safeValue(note, @"visibleAttachments");
            candidates = [visible isKindOfClass:[NSArray class]] ? visible : allAttachmentsOf(note, f);
        }
        NSMutableArray *audio = [NSMutableArray array];
        for (id attachment in candidates) {
            if (boolVal(attachment, @"isAudio")) [audio addObject:attachment];
        }
        if (!audio.count) {
            for (id attachment in candidates) {
                if (audioModelForAttachment(attachment)) [audio addObject:attachment];
            }
        }
        if (wanted.length) {
            id found = nil;
            for (id attachment in audio) {
                if ([strVal(attachment, @"identifier") caseInsensitiveCompare:wanted] == NSOrderedSame) {
                    found = attachment;
                    break;
                }
            }
            if (!found) fail(@"not_found", [NSString stringWithFormat:@"No audio attachment with id %@ in this note.", wanted]);
            audio = [NSMutableArray arrayWithObject:found];
        }
        if (!audio.count) fail(@"not_found", @"No voice recordings found in this note.");
        NSMutableArray *results = [NSMutableArray array];
        for (id attachment in audio) {
            NSMutableDictionary *entry = [NSMutableDictionary dictionary];
            entry[@"attachmentIdentifier"] = nn(strVal(attachment, @"identifier"));
            id model = audioModelForAttachment(attachment);
            if (!model) {
                entry[@"status"] = @"error";
                entry[@"transcript"] = [NSNull null];
                entry[@"needsTranscription"] = @NO;
                entry[@"message"] = @"Attachment is not audio";
                [results addObject:entry];
                continue;
            }
            BOOL needs = [model respondsToSelector:SEL_(needsTranscription)]
                && ((B0)objc_msgSend)(model, SEL_(needsTranscription));
            entry[@"needsTranscription"] = YN(needs);
            id doc = safeValue(model, @"audioDocument");
            NSString *transcript = nil;
            if (doc && [doc respondsToSelector:SEL_(transcriptAsPlainText)]) {
                @try {
                    id text = ((F0)objc_msgSend)(doc, SEL_(transcriptAsPlainText));
                    if ([text isKindOfClass:[NSString class]]) transcript = text;
                } @catch (__unused NSException *exception) {
                }
            }
            if (transcript.length) {
                entry[@"status"] = @"ok";
                entry[@"transcript"] = transcript;
            } else if (needs) {
                entry[@"status"] = @"ok";
                entry[@"transcript"] = [NSNull null];
                entry[@"message"] = @"Transcript is not available yet";
            } else {
                entry[@"status"] = @"error";
                entry[@"transcript"] = [NSNull null];
                entry[@"message"] = @"Transcript is not available for this attachment";
            }
            [results addObject:entry];
        }
        return @{ @"id" : nn(noteURI(note)), @"identifier" : nn(strVal(note, @"identifier")), @"title" : nn(strVal(note, @"title")), @"transcripts" : results };
    });
}

/// Portions ported from viticci/notesctl (MIT), Copyright (c) 2026 Federico Viticci:
/// the PencilKit stroke encoding in notesctl-pencilkit.m, the Paper bundle
/// decode order in notesctl-paperkit-decode.swift, and the legacy bundle
/// Reference scan in notesctl-paper.m. See THIRD-PARTY-NOTICES.md.

/// One PKDrawing as the engine's stroke JSON: ink type, sRGB color (0 to 255,
/// alpha 0 to 1), the point path with the stroke transform applied, and the
/// average point width. Strokes with a non-finite value are dropped, as the
/// engine drops them. Returns nil past the engine's 4096-stroke and
/// 250000-point safety caps; `totalPoints` carries the count across drawings.
static NSDictionary *drawingStrokesJSON(PKDrawing *drawing, NSUInteger *totalPoints) {
    if (!drawing || drawing.strokes.count > 4096) return nil;
    NSMutableArray *strokesOut = [NSMutableArray array];
    for (PKStroke *stroke in drawing.strokes) {
        PKInk *ink = stroke.ink;
        NSColor *c = [ink.color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        PKStrokePath *path = stroke.path;
        CGAffineTransform transform = stroke.transform;
        CGFloat widthScale = sqrt(fabs(transform.a * transform.d - transform.b * transform.c));
        BOOL finite = c && isfinite(widthScale) && isfinite(c.redComponent) &&
            isfinite(c.greenComponent) && isfinite(c.blueComponent) && isfinite(c.alphaComponent);
        NSMutableArray *pts = [NSMutableArray array];
        CGFloat sumW = 0;
        NSUInteger count = path.count;
        if (count > 250000 - *totalPoints) return nil;
        for (NSUInteger i = 0; finite && i < count; i++) {
            PKStrokePoint *p = [path pointAtIndex:i];
            CGPoint location = CGPointApplyAffineTransform(p.location, transform);
            CGFloat pointWidth = p.size.width * widthScale;
            sumW += pointWidth;
            finite = isfinite(location.x) && isfinite(location.y) &&
                isfinite(pointWidth) && isfinite(p.opacity) && isfinite(p.force) && isfinite(sumW);
            [pts addObject:@{ @"x" : @(location.x), @"y" : @(location.y),
                              @"width" : @(pointWidth), @"opacity" : @(p.opacity), @"force" : @(p.force) }];
        }
        if (!finite) continue;
        *totalPoints += count;
        [strokesOut addObject:@{
            @"inkType" : ink.inkType ?: @"",
            @"color" : @{ @"red" : @((int)round(c.redComponent * 255)),
                          @"green" : @((int)round(c.greenComponent * 255)),
                          @"blue" : @((int)round(c.blueComponent * 255)),
                          @"alpha" : @(c.alphaComponent) },
            @"width" : @(count ? sumW / count : 1.0),
            @"pointCount" : @(count),
            @"points" : pts,
        }];
    }
    return @{ @"strokeCount" : @(drawing.strokes.count), @"strokes" : strokesOut };
}

/// The attachment's stored PKDrawing blob (`mergeableData`), decoded. Returns
/// the stroke JSON, or nil with `errorOut` naming why not.
static NSDictionary *drawingFromMergeableData(id att, NSString **errorOut) {
    id data = nil;
    if ([att respondsToSelector:SEL_(mergeableData)]) {
        @try { data = send0(att, SEL_(mergeableData)); } @catch (__unused NSException *exception) { data = nil; }
    }
    if (![data isKindOfClass:[NSData class]] || [(NSData *)data length] == 0) {
        *errorOut = @"This drawing has no stored strokes to read.";
        return nil;
    }
    if ([(NSData *)data length] > 67108864) {
        *errorOut = @"drawing exceeds the 67108864-byte limit";
        return nil;
    }
    NSError *error = nil;
    PKDrawing *drawing = [[PKDrawing alloc] initWithData:data error:&error];
    if (!drawing) {
        *errorOut = [@"PencilKit could not decode this drawing: " stringByAppendingString:errText(error)];
        return nil;
    }
    NSUInteger total = 0;
    NSDictionary *json = drawingStrokesJSON(drawing, &total);
    if (!json) *errorOut = @"This drawing exceeds the stroke or point safety limits.";
    return json;
}

/// Legacy Paper bundle recovery, ported from notesctl-paper.m (MIT,
/// Federico Viticci): scan the bundle's `Database/data.sqlite3` Reference
/// rows, largest first, for a blob PencilKit can read as a PKDrawing with
/// strokes. Caps are the engine's: a 16 MiB row, 32 MiB scanned in total,
/// and 4096*4+3 rows (four CRDT rows per authored stroke, plus three
/// document rows). The recovered drawing goes through the same
/// `drawingStrokesJSON` as the primary paths, so a recovered entry carries
/// the identical stroke shape; Paper shapes are not recovered, so it says
/// strokes-only with `decodePath` @"legacy-pkdrawing-reference" and
/// `bestEffort` YES, as the engine's legacy payload does.
///
/// Only a bundle Notes itself named (`paperBundleURL`) and a database that
/// is a real file inside that bundle are read, as paper.py's
/// `confined_bundle_database_path` requires: the bundle and the database
/// must not be symlinks, and the resolved database must stay under the
/// resolved bundle. Returns nil when no scan was attempted (no bundle, an
/// unconfined database, or the sqlite3 open failed); a scan that ran and
/// found nothing returns the engine's failure shape (empty strokes,
/// raster-fallback, and bundle metadata), and a recovered drawing past the
/// stroke/point caps likewise yields no strokes rather than partial ones.
#define IMCP_PAPER_MAX_REFERENCE_BYTES (16 * 1024 * 1024)
#define IMCP_PAPER_MAX_REFERENCE_TOTAL_BYTES (32 * 1024 * 1024)
#define IMCP_PAPER_MAX_REFERENCE_ROWS ((4096 * 4) + 3)

static NSString *paperLegacyDatabasePath(NSString *bundlePath) {
    if (!bundlePath.length) return nil;
    struct stat st;
    if (lstat(bundlePath.UTF8String, &st) != 0 || !S_ISDIR(st.st_mode)) return nil;
    NSString *dbPath = [bundlePath stringByAppendingPathComponent:@"Database/data.sqlite3"];
    if (lstat(dbPath.UTF8String, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    NSString *bundleRoot = [bundlePath stringByResolvingSymlinksInPath];
    NSString *resolvedDB = [dbPath stringByResolvingSymlinksInPath];
    NSString *prefix = [bundleRoot hasSuffix:@"/"] ? bundleRoot : [bundleRoot stringByAppendingString:@"/"];
    if (![resolvedDB hasPrefix:prefix]) return nil;
    return dbPath;
}

/// The engine's `BundleMeta`: row counts and the largest Reference row,
/// reading only each row's length and four-byte signature. Only the
/// metadata query runs here; no blob is materialized.
static NSDictionary *paperBundleMeta(NSString *bundlePath, NSString *dbPath) {
    NSMutableDictionary *meta = [@{
        @"bundlePath" : bundlePath ?: @"",
        @"databasePath" : dbPath ?: @"",
        @"databaseExists" : @([[NSFileManager defaultManager] fileExistsAtPath:dbPath]),
        @"referenceCount" : @0,
        @"crdtReferenceCount" : @0,
        @"largestReferenceBytes" : @0,
    } mutableCopy];
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbPath.UTF8String, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return meta;
    }
    sqlite3_busy_timeout(db, 300);
    sqlite3_stmt *stmt = NULL;
    const char *sql = "SELECT length(Data), substr(Data, 1, 4) FROM Reference LIMIT ?";
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_int(stmt, 1, IMCP_PAPER_MAX_REFERENCE_ROWS);
        NSUInteger refs = 0, crdt = 0, largest = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            refs++;
            sqlite3_int64 dataLength = sqlite3_column_int64(stmt, 0);
            if (dataLength > (sqlite3_int64)largest) largest = (NSUInteger)dataLength;
            const void *bytes = sqlite3_column_blob(stmt, 1);
            int prefixLength = sqlite3_column_bytes(stmt, 1);
            if (bytes && prefixLength >= 4 && memcmp(bytes, "crdt", 4) == 0) crdt++;
        }
        meta[@"referenceCount"] = @(refs);
        meta[@"crdtReferenceCount"] = @(crdt);
        meta[@"largestReferenceBytes"] = @(largest);
        sqlite3_finalize(stmt);
    }
    sqlite3_close(db);
    return meta;
}

static NSDictionary *paperLegacyStrokesJSON(NSString *bundlePath) {
    NSString *dbPath = paperLegacyDatabasePath(bundlePath);
    if (!dbPath) return nil;
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbPath.UTF8String, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return nil;
    }
    sqlite3_busy_timeout(db, 300);
    PKDrawing *recoveredDrawing = nil;
    sqlite3_stmt *stmt = NULL;
    const char *sql = "SELECT Data FROM Reference WHERE length(Data) <= ? ORDER BY length(Data) DESC LIMIT ?";
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_int64(stmt, 1, IMCP_PAPER_MAX_REFERENCE_BYTES);
        sqlite3_bind_int(stmt, 2, IMCP_PAPER_MAX_REFERENCE_ROWS);
        NSUInteger totalReferenceBytes = 0;
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            if (sqlite3_column_type(stmt, 0) != SQLITE_BLOB) continue;
            const void *bytes = sqlite3_column_blob(stmt, 0);
            int len = sqlite3_column_bytes(stmt, 0);
            if (!bytes || len <= 0) continue;
            if ((NSUInteger)len > IMCP_PAPER_MAX_REFERENCE_TOTAL_BYTES - totalReferenceBytes) break;
            totalReferenceBytes += (NSUInteger)len;
            @autoreleasepool {
                NSData *blob = [NSData dataWithBytes:bytes length:len];
                NSError *err = nil;
                PKDrawing *drawing = [[PKDrawing alloc] initWithData:blob error:&err];
                if (drawing && drawing.strokes.count > 0) {
                    recoveredDrawing = drawing;
                    break;
                }
            }
        }
        sqlite3_finalize(stmt);
    }
    sqlite3_close(db);
    if (recoveredDrawing) {
        NSUInteger totalPoints = 0;
        NSDictionary *json = drawingStrokesJSON(recoveredDrawing, &totalPoints);
        if (!json) {
            // Past the stroke/point caps, as the engine fails this decode:
            // no strokes are fabricated or partially returned.
            return @{ @"strokeCount" : @0, @"strokes" : @[], @"vectorDecode" : @"raster-fallback",
                      @"decodePath" : @"legacy-pkdrawing-reference", @"bestEffort" : @YES };
        }
        return @{ @"strokeCount" : json[@"strokeCount"], @"strokes" : json[@"strokes"],
                  @"vectorDecode" : recoveredDrawing.strokes.count ? @"strokes-only" : @"raster-fallback",
                  @"decodePath" : @"legacy-pkdrawing-reference", @"bestEffort" : @YES };
    }
    return @{ @"strokeCount" : @0, @"strokes" : @[], @"vectorDecode" : @"raster-fallback",
              @"decodePath" : @"legacy-pkdrawing-reference", @"bestEffort" : @YES,
              @"bundle" : paperBundleMeta(bundlePath, dbPath) };
}

/// NotesShared's fallback PDF for a Paper attachment, when it can be asked
/// for and read. The engine's macOS 27 decoder calls
/// `+[ICAttachmentPaperBundleModel generateFallbackPDFDataForAttachment:]`
/// with the attachment model and finds it empty for `com.apple.paper`
/// (it works for `com.apple.paper.doc.pdf`, which `drawing.get` does not
/// read), so this is expected to return nil here. It is wired gated
/// anyway: the class and selector must both resolve, the result must be
/// NSData of at most the engine's 16 MiB fallback cap, and it must carry
/// a `%PDF-` header before any of it is surfaced. The engine's second
/// route (`ICSystemPaperDocument` `initWithPaperAttachment:` /
/// `toFallbackPDFData`) is not ported.
static NSData *paperFallbackPDFData(id att) {
    Class cls = NSClassFromString(@"ICAttachmentPaperBundleModel");
    if (!cls || ![cls respondsToSelector:SEL_(generateFallbackPDFDataForAttachment:)]) return nil;
    id got = nil;
    @try { got = ((F1)objc_msgSend)(cls, SEL_(generateFallbackPDFDataForAttachment:), att); } @catch (__unused NSException *exception) { return nil; }
    if (![got isKindOfClass:[NSData class]]) return nil;
    NSData *data = (NSData *)got;
    if (data.length < 5 || data.length > 16 * 1024 * 1024) return nil;
    if (memcmp(data.bytes, "%PDF-", 5) != 0) return nil;
    return data;
}

/// One drawing or Paper attachment read as strokes. Paper attachments are
/// asked of NotesShared's drawings helper first, as the engine's macOS 27
/// decoder asks it; its strokes carry no Paper shapes, so the entry says
/// strokes-only. When the helper yields no strokes, the attachment's
/// stored blob is tried, then the legacy bundle Reference recovery above.
/// A Paper attachment none of those can read is raster-fallback: its
/// fallback PDF, when NotesShared generates one, rides along base64
/// (never rendered as SVG), and otherwise the entry keeps its error.
/// Nothing here returns a preview image as if it were vector.
static NSMutableDictionary *drawingEntry(id att, NSString *uti) {
    BOOL isPaper = [uti isEqualToString:@"com.apple.paper"];
    NSMutableDictionary *e = [@{
        @"attachmentIdentifier" : nn(strVal(att, @"identifier")),
        @"uti" : nn(uti),
        @"kind" : isPaper ? @"paper" : @"drawing",
        @"strokeCount" : @0,
        @"strokes" : @[],
    } mutableCopy];
    if (!isPaper) {
        NSString *error = nil;
        NSDictionary *json = drawingFromMergeableData(att, &error);
        if (json) {
            e[@"strokes"] = json[@"strokes"];
            e[@"strokeCount"] = json[@"strokeCount"];
            e[@"vectorDecode"] = @"working";
            e[@"decodePath"] = @"PKDrawing.initWithData";
        } else {
            e[@"error"] = nn(error);
            e[@"vectorDecode"] = @"raster-fallback";
        }
        return e;
    }
    NSString *paperBundlePath = nil;
    if ([att respondsToSelector:SEL_(paperBundleURL)]) {
        @try {
            id url = send0(att, SEL_(paperBundleURL));
            if ([url isKindOfClass:[NSURL class]]) {
                paperBundlePath = [(NSURL *)url path];
                e[@"bundlePath"] = nn(paperBundlePath);
            }
        } @catch (__unused NSException *exception) {
        }
    }
    Class helper = NSClassFromString(@"ICSystemPaperDrawingsHelper");
    BOOL asked = helper && [helper respondsToSelector:SEL_(drawingsForAttachment:)];
    if (asked) {
        e[@"decodePath"] = @"ICSystemPaperDrawingsHelper.drawingsForAttachment";
        id got = nil;
        @try { got = ((F1)objc_msgSend)(helper, SEL_(drawingsForAttachment:), att); } @catch (__unused NSException *exception) { got = nil; }
        NSArray *drawings = [got isKindOfClass:[NSArray class]] ? got : ([got isKindOfClass:[PKDrawing class]] ? @[got] : @[]);
        NSMutableArray *strokes = [NSMutableArray array];
        NSUInteger total = 0, strokeCount = 0;
        BOOL overLimit = NO;
        for (id one in drawings) {
            if (![one isKindOfClass:[PKDrawing class]]) continue;
            NSDictionary *json = drawingStrokesJSON(one, &total);
            if (!json) { overLimit = YES; break; }
            NSUInteger added = [json[@"strokeCount"] unsignedIntegerValue];
            if (added > 4096 - strokeCount) { overLimit = YES; break; }
            strokeCount += added;
            [strokes addObjectsFromArray:json[@"strokes"]];
        }
        if (overLimit) {
            e[@"error"] = @"This drawing exceeds the stroke or point safety limits.";
            e[@"vectorDecode"] = @"strokes-only";
            return e;
        }
        if (strokes.count) {
            e[@"strokes"] = strokes;
            e[@"strokeCount"] = @(strokeCount);
            e[@"vectorDecode"] = @"strokes-only";
            e[@"message"] = @"Paper shapes are not read on this Mac; the strokes carry ink, color, and width.";
            return e;
        }
    }
    NSString *error = nil;
    NSDictionary *json = drawingFromMergeableData(att, &error);
    if (json && [json[@"strokes"] count]) {
        e[@"strokes"] = json[@"strokes"];
        e[@"strokeCount"] = json[@"strokeCount"];
        e[@"vectorDecode"] = @"strokes-only";
        e[@"decodePath"] = @"PKDrawing.initWithData";
        e[@"bestEffort"] = @YES;
        e[@"message"] = @"Paper shapes are not read on this Mac; the strokes carry ink, color, and width.";
        return e;
    }
    NSDictionary *legacy = paperLegacyStrokesJSON(paperBundlePath);
    if (legacy) {
        e[@"decodePath"] = nn(legacy[@"decodePath"]);
        e[@"bestEffort"] = @YES;
        if (legacy[@"bundle"]) e[@"bundle"] = legacy[@"bundle"];
        if ([legacy[@"strokes"] count]) {
            e[@"strokes"] = legacy[@"strokes"];
            e[@"strokeCount"] = legacy[@"strokeCount"];
            e[@"vectorDecode"] = @"strokes-only";
            e[@"message"] = @"Paper shapes are not read on this Mac; the strokes carry ink, color, and width.";
            return e;
        }
    }
    e[@"vectorDecode"] = @"raster-fallback";
    NSData *pdf = paperFallbackPDFData(att);
    if (pdf) {
        e[@"pdfBase64"] = [pdf base64EncodedStringWithOptions:0];
        e[@"decodePath"] = @"ICAttachmentPaperBundleModel.generateFallbackPDFDataForAttachment";
        e[@"message"] = @"No vector strokes could be read for this Paper drawing; its fallback PDF is included instead of SVG.";
        return e;
    }
    e[@"error"] = @"No vector strokes could be read for this Paper drawing, and its fallback image is not returned as SVG.";
    return e;
}

/// Every classic drawing and Paper attachment of a note, in body order, read
/// as strokes (or one, by attachmentIdentifier). An attachment that cannot be
/// read keeps its place with an error, as the engine's drawing command keeps
/// one entry per attachment.
static NSDictionary *actionDrawingGet(NSDictionary *args) {
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        id note = findNoteIn(f, args[@"id"]);
        requireReadable(note);
        NSAttributedString *body = bodyOf(note);
        NSMutableArray *candidates = [NSMutableArray array];
        NSMutableSet *seen = [NSMutableSet set];
        [body enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, body.length) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
            (void)range;
            (void)stop;
            if (!value) return;
            NSString *uti = attachmentUTI(value) ?: @"";
            if (![uti hasPrefix:@"com.apple.drawing"] && ![uti isEqualToString:@"com.apple.paper"]) return;
            id model = modelAttachment(value, f);
            NSString *ident = nil;
            if ([value respondsToSelector:SEL_(attachmentIdentifier)]) {
                id v = ((F0)objc_msgSend)(value, SEL_(attachmentIdentifier));
                if ([v isKindOfClass:[NSString class]]) ident = v;
            }
            if (!model && ident.length) {
                for (id a in allAttachmentsOf(note, f)) {
                    if ([strVal(a, @"identifier") isEqualToString:ident]) { model = a; break; }
                }
            }
            if (!model) return;
            NSString *key = strVal(model, @"identifier") ?: ident;
            if (key.length) {
                if ([seen member:key]) return;
                [seen addObject:key];
            }
            [candidates addObject:@{ @"att" : model, @"uti" : uti }];
        }];
        NSString *wanted = [args[@"attachmentIdentifier"] isKindOfClass:[NSString class]] ? args[@"attachmentIdentifier"] : nil;
        NSMutableArray *entries = [NSMutableArray array];
        BOOL matched = !wanted.length;
        for (NSDictionary *c in candidates) {
            id att = c[@"att"];
            if (wanted.length && [strVal(att, @"identifier") caseInsensitiveCompare:wanted] != NSOrderedSame) continue;
            matched = YES;
            [entries addObject:drawingEntry(att, c[@"uti"])];
        }
        if (!matched) fail(@"not_found", [NSString stringWithFormat:@"No drawing or Paper attachment with id %@ in this note.", wanted]);
        if (!entries.count) fail(@"not_found", @"No drawings found in this note.");
        return @{ @"id" : nn(noteURI(note)), @"drawings" : entries };
    });
}

static NSDictionary *actionLinkGet(NSDictionary *args) {
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        id note = findNoteIn(f, args[@"id"]);
        if (isLocked(note)) fail(@"note_locked", @"A password protected note cannot be linked.");
        NSString *link = deepLink(note);
        if (!link) fail(@"no_identifier", @"Notes did not give this note an identifier.");
        NSMutableDictionary *out = [noteSummary(note) mutableCopy];
        out[@"url"] = link;
        return out;
    });
}

static NSDictionary *actionLinkList(NSDictionary *args) {
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        id note = findNoteIn(f, args[@"id"]);
        requireReadable(note);
        NSMutableArray *links = [NSMutableArray array];
        for (NSDictionary *o in bodyObjects(note, f, NO)) if ([o[@"kind"] isEqualToString:@"note_link"]) [links addObject:o];
        return @{ @"id" : nn(noteURI(note)), @"links" : links };
    });
}

/// Every hashtag in use, with how many notes use it.
static NSArray *tagInventory(NSManagedObjectContext *m) {
    NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICHashtag"];
    r.predicate = [NSPredicate predicateWithFormat:@"markedForDeletion == NO"];
    NSMutableDictionary *byKey = [NSMutableDictionary dictionary];
    Class inlineClass = NSClassFromString(@"ICInlineAttachment");
    SEL countSel = NSSelectorFromString(@"countOfVisibleInlineAttachmentsForHashtagStandardizedContent:account:");
    for (id h in [m executeFetchRequest:r error:nil] ?: @[]) {
        NSString *display = strVal(h, @"displayText") ?: @"";
        NSString *std = strVal(h, @"standardizedContent") ?: [stripHash(display) lowercaseString];
        if (!display.length) continue;
        NSNumber *count = nil;
        if (inlineClass && [inlineClass respondsToSelector:countSel]) count = @(((UL2)objc_msgSend)(inlineClass, countSel, std, safeValue(h, @"account")));
        NSMutableDictionary *e = byKey[std];
        if (!e) { e = [@{ @"tag" : stripHash(display), @"notes" : @0 } mutableCopy]; byKey[std] = e; }
        if (count) e[@"notes"] = @([e[@"notes"] integerValue] + count.integerValue);
        NSString *acct = strVal(safeValue(h, @"account"), @"name");
        if (acct) { NSMutableArray *a = e[@"accounts"] ?: [NSMutableArray array]; if (![a containsObject:acct]) [a addObject:acct]; e[@"accounts"] = a; }
    }
    return [byKey.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"tag"] caseInsensitiveCompare:b[@"tag"]]; }];
}

static NSDictionary *actionTagsList(NSDictionary *args) {
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        if (args[@"id"]) {
            id note = findNoteIn(f, args[@"id"]);
            requireReadable(note);
            return @{ @"id" : nn(noteURI(note)), @"tags" : tagsOf(bodyObjects(note, f, NO)) };
        }
        if (args[@"folder"]) {
            id folder = findFolder(f, args[@"folder"], args[@"account"]);
            NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICNote"];
            r.predicate = [NSPredicate predicateWithFormat:@"folder == %@ AND markedForDeletion == NO", folder];
            NSMutableDictionary *map = [NSMutableDictionary dictionary];
            NSMutableArray *unreadable = [NSMutableArray array];
            for (id n in [f executeFetchRequest:r error:nil] ?: @[]) {
                if (isLocked(n)) { [unreadable addObject:nn(noteURI(n))]; continue; }
                for (NSString *t in tagsOf(bodyObjects(n, f, NO))) {
                    NSMutableArray *ids = map[t] ?: [NSMutableArray array];
                    [ids addObject:noteURI(n)];
                    map[t] = ids;
                }
            }
            NSMutableArray *tags = [NSMutableArray array];
            for (NSString *t in [map.allKeys sortedArrayUsingSelector:SEL_(caseInsensitiveCompare:)]) [tags addObject:@{ @"tag" : t, @"noteIds" : map[t] }];
            return @{ @"folder" : folderPath(folder), @"tags" : tags, @"lockedNotesSkipped" : @(unreadable.count) };
        }
        return @{ @"inventory" : tagInventory(f) };
    });
}

#pragma mark - Actions: writes

/// A paragraph separator that keeps the style of the paragraph it ends, or nil when the body
/// already ends with a newline (or is empty).
static NSAttributedString *separatorFor(NSAttributedString *body) {
    if (body.length == 0) return nil;
    if ([body.string hasSuffix:@"\n"]) return nil;
    id style = [body attribute:paragraphStyleKey() atIndex:body.length - 1 effectiveRange:nil];
    return [[NSAttributedString alloc] initWithString:@"\n" attributes:style ? @{ paragraphStyleKey() : style } : @{}];
}

static void appendTo(id note, NSAttributedString *text) {
    SEL s = SEL_(appendAttributedString:error:);
    need(note, s);
    NSError *e = nil;
    if (!((B1E)objc_msgSend)(note, s, text, &e)) fail(@"edit_failed", [@"Notes refused the edit: " stringByAppendingString:errText(e)]);
}

/// Whether a request asked for web and mail addresses in its text to become links. They do unless `linkify` is false.
static BOOL wantsLinks(NSDictionary *args) {
    id v = args[@"linkify"];
    return !([v isKindOfClass:[NSNumber class]] && ![v boolValue]);
}

/// `text` with Notes' link attribute on its addresses, unless the request turned that off. `added` gets how many.
static NSAttributedString *linkedFor(NSDictionary *args, NSAttributedString *text, NSUInteger *added) {
    if (added) *added = 0;
    if (!wantsLinks(args)) return text;
    return [IMCPNotesRules linkedAttributedString:text inRange:NSMakeRange(0, text.length) added:added];
}

static NSDictionary *writeResult(NSDictionary *base, BOOL verified, NSString *detail) {
    NSMutableDictionary *o = [base mutableCopy];
    o[@"verified"] = YN(verified);
    if (!verified && detail) o[@"verifyDetail"] = detail;
    return o;
}

static id hashtagFor(NSString *tag, id account) {
    Class hc = cls(@"ICHashtag");
    SEL s = SEL_(hashtagWithDisplayText:account:createIfNecessary:);
    need(hc, s);
    id h = ((F2B)objc_msgSend)(hc, s, [@"#" stringByAppendingString:tag], account, YES);
    if (!h) fail(@"tag_failed", [NSString stringWithFormat:@"Notes would not create the tag #%@.", tag]);
    return h;
}

static BOOL hasTag(NSArray *tags, NSString *tag) {
    for (NSString *t in tags) if ([t caseInsensitiveCompare:tag] == NSOrderedSame) return YES;
    return NO;
}

/// Adds a tag to a note's body. Returns whether the tag was added (NO when already present).
static BOOL addTagTo(id note, NSString *tag, NSManagedObjectContext *m) {
    if (hasTag(tagsOf(bodyObjects(note, m, NO)), tag)) return NO;
    id h = hashtagFor(tag, safeValue(note, @"account"));
    SEL s = SEL_(addHashtagToNoteBody:onlyIfMissing:);
    need(note, s);
    ((F1B)objc_msgSend)(note, s, h, YES);
    return YES;
}

/// Removes every inline occurrence of a tag from a note's body. Returns how many were removed.
static NSUInteger removeTagFrom(id note, NSString *tag, NSManagedObjectContext *moc) {
    NSAttributedString *body = bodyOf(note);
    NSMutableArray *ranges = [NSMutableArray array];
    [body enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, body.length) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (!value || !isHashtagUTI(attachmentUTI(value) ?: @"")) return;
        if ([tagText(value, note, moc) caseInsensitiveCompare:tag] == NSOrderedSame) [ranges addObject:[NSValue valueWithRange:range]];
    }];
    SEL s = SEL_(replaceCharactersInRange:withAttributedString:options:error:);
    need(note, s);
    for (NSValue *v in [ranges reverseObjectEnumerator]) {
        NSError *e = nil;
        if (!((BReplace)objc_msgSend)(note, s, v.rangeValue, [[NSAttributedString alloc] initWithString:@""], 0, &e)) {
            fail(@"edit_failed", [@"Notes refused to remove the tag: " stringByAppendingString:errText(e)]);
        }
    }
    return ranges.count;
}

static NSArray *cleanTagArgs(NSArray *tags) {
    NSMutableArray *out = [NSMutableArray array];
    for (id t in tags) {
        NSString *s = [t isKindOfClass:[NSString class]] ? stripHash(t) : @"";
        if (!s.length || [s rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound) fail(@"invalid_tags", [NSString stringWithFormat:@"'%@' is not a valid tag. Tags are single words.", t]);
        if (!hasTag(out, s)) [out addObject:s];
    }
    return out;
}

static NSDictionary *actionTagsChange(NSDictionary *args) {
    NSString *mode = args[@"mode"];
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        NSArray *ids = [args[@"ids"] isKindOfClass:[NSArray class]] ? args[@"ids"] : (args[@"id"] ? @[ args[@"id"] ] : @[]);
        if (ids.count == 0) fail(@"missing_id", @"A note id is required.");
        NSArray *tags = [args[@"tags"] isKindOfClass:[NSArray class]] ? cleanTagArgs(args[@"tags"]) : @[];
        NSString *oldTag = args[@"old"] ? cleanTagArgs(@[ args[@"old"] ]).firstObject : nil;
        NSString *newTag = args[@"new"] ? cleanTagArgs(@[ args[@"new"] ]).firstObject : nil;
        NSMutableArray *results = [NSMutableArray array];
        BOOL allVerified = YES;
        // Check the mode and every note before changing any, so a locked or missing note later
        // in the list refuses the whole call instead of failing after earlier notes changed.
        if (![@[ @"add", @"remove", @"replace" ] containsObject:mode ?: @""]) fail(@"invalid_mode", @"Unknown tag action.");
        NSMutableArray *notes = [NSMutableArray array], *idents = [NSMutableArray array];
        for (id ident in ids) {
            id candidate = findNote(ident);
            // A note named twice is changed once.
            if ([notes containsObject:candidate]) continue;
            if (!isUnchanged(candidate, ident, args, m)) fail(@"stale", kStaleMessage);
            requireEditable(candidate);
            requireFolder(candidate, args[@"folderIdentifier"]);
            [notes addObject:candidate];
            [idents addObject:ident];
        }
        BOOL anyChanged = NO;
        for (NSUInteger i = 0; i < notes.count; i++) {
            id note = notes[i];
            // Checked again just before this note's edit, because earlier notes take time to save.
            if (!isUnchanged(note, idents[i], args, m)) {
                if (!anyChanged) fail(@"stale", kStaleMessage);
                allVerified = NO;
                [results addObject:@{ @"id" : nn(noteURI(note)), @"changed" : @NO, @"skipped" : @"The note changed after it was read, so it was not changed.", @"verified" : @NO }];
                continue;
            }
            NSArray *before = tagsOf(bodyObjects(note, m, NO));
            NSMutableArray *expectPresent = [NSMutableArray array], *expectAbsent = [NSMutableArray array];
            NSMutableArray *changed = [NSMutableArray array];
            if ([mode isEqualToString:@"add"]) {
                for (NSString *t in tags) { if (addTagTo(note, t, m)) [changed addObject:t]; [expectPresent addObject:t]; }
            } else if ([mode isEqualToString:@"remove"]) {
                for (NSString *t in tags) { if (removeTagFrom(note, t, m) > 0) [changed addObject:t]; [expectAbsent addObject:t]; }
            } else if ([mode isEqualToString:@"replace"]) {
                if (!hasTag(before, oldTag)) { [results addObject:@{ @"id" : nn(noteURI(note)), @"changed" : @NO, @"skipped" : [NSString stringWithFormat:@"The note does not have #%@.", oldTag], @"tags" : before, @"verified" : @YES }]; continue; }
                addTagTo(note, newTag, m);
                [expectPresent addObject:newTag];
                // Remove the old tag only after the new one is saved and read back.
                saveContext(m);
                anyChanged = YES;
                BOOL newOk = [readFresh(note, ^id(id fn, NSManagedObjectContext *f) { return @(hasTag(tagsOf(bodyObjects(fn, f, NO)), newTag)); }) boolValue];
                if (!newOk) { [results addObject:@{ @"id" : nn(noteURI(note)), @"changed" : @YES, @"verified" : @NO, @"verifyDetail" : @"The new tag did not read back, so the old tag was left in place." }]; allVerified = NO; break; }
                if (![oldTag isEqualToString:newTag] && [oldTag caseInsensitiveCompare:newTag] != NSOrderedSame) { removeTagFrom(note, oldTag, m); [expectAbsent addObject:oldTag]; }
                [changed addObject:newTag];
            } else {
                fail(@"invalid_mode", @"Unknown tag action.");
            }
            saveContext(m);
            if (changed.count) anyChanged = YES;
            NSArray *after = readFresh(note, ^id(id fn, NSManagedObjectContext *f) { return tagsOf(bodyObjects(fn, f, NO)); });
            BOOL ok = YES;
            for (NSString *t in expectPresent) if (!hasTag(after, t)) ok = NO;
            for (NSString *t in expectAbsent) if (hasTag(after, t)) ok = NO;
            if (!ok) allVerified = NO;
            [results addObject:@{ @"id" : nn(noteURI(note)), @"changed" : YN(changed.count > 0), @"changedTags" : changed, @"tags" : after, @"verified" : YN(ok) }];
        }
        return @{ @"results" : results, @"verified" : YN(allVerified) };
    });
}

static NSDictionary *actionParagraphList(NSDictionary *args) {
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        id note = findNoteIn(f, args[@"id"]);
        requireReadable(note);
        NSString *key = paragraphStyleKey();
        if (!key) fail(@"notes_private_changed", @"Notes' paragraph style attribute is missing.");
        NSMutableDictionary *out = [noteSummary(note) mutableCopy];
        out[@"paragraphs"] = paragraphsOf(bodyOf(note), key);
        return out;
    });
}

/// Gives one paragraph a new identifier, only while it still has the text that the caller read.
/// Its text and the rest of its style stay as they are.
static NSDictionary *actionParagraphAssign(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        reloadNoteInContext(note, m);
        requireEditable(note);
        NSString *key = paragraphStyleKey();
        if (!key) fail(@"notes_private_changed", @"Notes' paragraph style attribute is missing.");
        NSString *wanted = [args[@"identifier"] isKindOfClass:[NSString class]] ? args[@"identifier"] : @"";
        NSUUID *identifier = [[NSUUID alloc] initWithUUIDString:wanted];
        if (!identifier || ![args[@"index"] isKindOfClass:[NSNumber class]] || ![args[@"text"] isKindOfClass:[NSString class]]) {
            fail(@"invalid_request", @"A paragraph needs its index, its text, and a new identifier.");
        }
        NSAttributedString *body = bodyOf(note);
        NSString *s = body.string;
        NSUInteger target = [args[@"index"] unsignedIntegerValue];
        NSUInteger pos = 0, index = 0, start = 0, end = 0, contentsEnd = 0;
        BOOL found = NO;
        while (pos < s.length) {
            [s getParagraphStart:&start end:&end contentsEnd:&contentsEnd forRange:NSMakeRange(pos, 0)];
            if (index == target) { found = YES; break; }
            index++;
            pos = end;
        }
        if (!found || ![cleanText([s substringWithRange:NSMakeRange(start, contentsEnd - start)]) isEqualToString:args[@"text"]]) {
            fail(@"paragraph_changed", @"The paragraph changed since it was read. Nothing was written.");
        }
        NSRange range = NSMakeRange(start, end - start);
        NSMutableAttributedString *replacement = [[body attributedSubstringFromRange:range] mutableCopy];
        [body enumerateAttribute:key inRange:range options:0 usingBlock:^(id style, NSRange r, BOOL *stop) {
            id base = style ?: send0(cls(@"ICTTParagraphStyle"), SEL_(defaultParagraphStyle));
            id changed = sendRetained0(base, SEL_(mutableCopy));
            need(changed, SEL_(setUuid:));
            ((V1)objc_msgSend)(changed, SEL_(setUuid:), identifier);
            [replacement addAttribute:key value:changed range:NSMakeRange(r.location - range.location, r.length)];
        }];
        SEL sel = SEL_(replaceCharactersInRange:withAttributedString:options:error:);
        need(note, sel);
        NSError *e = nil;
        if (!((BReplace)objc_msgSend)(note, sel, range, replacement, 0, &e)) fail(@"edit_failed", [@"Notes refused the edit: " stringByAppendingString:errText(e)]);
        markChanged(note, @"Assigned paragraph identifier");
        saveContext(m);
        BOOL verified = [readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
            NSAttributedString *now = bodyOf(fn);
            if (![now.string isEqualToString:s]) return @NO;
            NSUInteger holders = 0;
            BOOL onTarget = NO;
            for (NSDictionary *p in paragraphsOf(now, key)) {
                if (![p[@"identifiers"] containsObject:identifier.UUIDString]) continue;
                holders++;
                if ([p[@"index"] unsignedIntegerValue] == target) onTarget = [p[@"identifier"] isEqual:identifier.UUIDString];
            }
            return @(holders == 1 && onTarget);
        }) boolValue];
        return writeResult(@{ @"id" : nn(noteURI(note)), @"identifier" : identifier.UUIDString }, verified, @"The new paragraph identifier did not read back as written.");
    });
}

static NSDictionary *actionPin(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        requireUnchanged(note, args, m);
        requireEditable(note);
        requireFolder(note, args[@"folderIdentifier"]);
        BOOL want = [args[@"pinned"] boolValue];
        BOOL was = boolVal(note, @"isPinned");
        if (args[@"expectedPinned"] && [args[@"expectedPinned"] boolValue] != was) fail(@"stale", [NSString stringWithFormat:@"The note is %@ now, not %@ as expected. Nothing was changed.", was ? @"pinned" : @"not pinned", [args[@"expectedPinned"] boolValue] ? @"pinned" : @"unpinned"]);
        if (was != want) {
            SEL s = SEL_(setIsPinned:);
            need(note, s);
            ((VB)objc_msgSend)(note, s, want);
            markChanged(note, @"Pinned note");
            saveContext(m);
        }
        BOOL now = [readFresh(note, ^id(id fn, NSManagedObjectContext *f) { return @(boolVal(fn, @"isPinned")); }) boolValue];
        return writeResult(@{ @"id" : nn(noteURI(note)), @"title" : nn(strVal(note, @"title")), @"pinned" : YN(now), @"changed" : YN(was != want) }, now == want, @"The pinned state did not read back as requested.");
    });
}

#pragma mark - Recovering a note from Recently Deleted
// Notes marks a note's attachments for deletion (ZMARKEDFORDELETION) when another program takes the note out of
// Recently Deleted with the scripting `move`, and removes the marked rows for good when Notes quits. The Notes app's
// own Recover keeps them. NotesShared has no single "recover" call (the one it has, +[ICNote recoverNote:intoLocalFolder:],
// copies a note into a local folder), so a recover here is made of what Notes' own code uses: set the note's folder
// (-[ICNote setFolder:]), then undelete every attachment that is marked, with +[ICAttachment undeleteAttachment:],
// -[ICAttachment unmarkForDeletion] and +[ICMedia undeleteMedia:]. The Swift side reads the rows again for a while
// afterwards and calls `attachments.unmark` if Notes marks them again.

/// Finds a folder by the Notes-app id (`x-coredata://…/ICFolder/pN`).
static id findFolderByID(NSManagedObjectContext *moc, NSString *ident) {
    id found = nil;
    NSURL *u = [ident isKindOfClass:[NSString class]] && [ident hasPrefix:@"x-coredata://"] ? [NSURL URLWithString:ident] : nil;
    NSManagedObjectID *oid = u ? [moc.persistentStoreCoordinator managedObjectIDForURIRepresentation:u] : nil;
    if (oid) {
        @try { found = [moc existingObjectWithID:oid error:nil]; } @catch (NSException *ex) { found = nil; }
    }
    if (!found || ![entityName(found) isEqualToString:@"ICFolder"]) fail(@"folder_not_found", [NSString stringWithFormat:@"No folder with id %@.", ident]);
    return found;
}

#pragma mark - Smart folders

// Create, repair, and delete of native smart folders, ported from the Notes
// engine helper's smart-folder core (notesctl-private.m: the create handler,
// the delete plan/apply pair, and the query validation behind them). The
// engine runs in its own process over its own Core Data stack; this bridge
// drives the same ICFolder factories and the same ICQueryObjC validation on
// Notes' shared context, the context every other write here uses, and
// verifies through freshContext() the way readFresh verifies notes.
//
// Validation ported: canonical JSON, the {entity,type} document shape, the
// outer deleted-wrapper stripping, the filter allowlist with its per-filter
// shape checks, tag resolution by standardized name and folder resolution by
// identifier against the destination account, and NotesShared's own
// validation on a throwaway folder (can-be-edited, a predicate, filter and
// tag selection resolution, and regeneration to the native canonical form
// the folder is stored and verified in).
//
// Intentionally not ported: the engine's generic scopeGuard snapshot (the
// destination account or parent and the title/query guards are checked in
// this call instead), its optimistic-locking save policy (the shared
// context saves as it does for every other write here), its cloud-push
// accounting fields, and its test-failure injection switches.

typedef void (*VShort)(id, SEL, short);
typedef struct {
    NSUInteger nodes;
    NSUInteger filters;
} SmartQueryState;

static const NSUInteger kSmartQueryMaxDepth = 64;
static const NSUInteger kSmartQueryMaxNodes = 512;
static const NSUInteger kSmartQueryMaxFilters = 256;

static BOOL smartIsJSONBool(id value) {
    return [value isKindOfClass:[NSNumber class]] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static BOOL smartBool0(id obj, SEL sel) { return obj && [obj respondsToSelector:sel] ? sendB0(obj, sel) : NO; }
static NSUInteger smartUInteger0(id obj, SEL sel) { return obj && [obj respondsToSelector:sel] ? ((UL0)objc_msgSend)(obj, sel) : 0; }
static id smartObj0(id obj, SEL sel) { return obj && [obj respondsToSelector:sel] ? send0(obj, sel) : nil; }

static NSArray *smartFetchAll(NSManagedObjectContext *moc, NSString *entity) {
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:entity];
    return [moc executeFetchRequest:request error:nil] ?: @[];
}

static NSString *smartObjectIdentifier(id obj) {
    if (!obj) return @"";
    NSString *ident = strVal(obj, @"identifier");
    if (ident.length) return ident;
    id uuid = smartObj0(obj, SEL_(uuid));
    if ([uuid isKindOfClass:[NSUUID class]] && [(NSUUID *)uuid UUIDString].length) return [(NSUUID *)uuid UUIDString];
    NSString *contentIdentifier = strVal(obj, @"contentIdentifier");
    return contentIdentifier.length ? contentIdentifier : @"";
}

static BOOL smartSameRecord(id left, id right) {
    if (!left || !right) return NO;
    if (left == right || [left isEqual:right]) return YES;
    if ([left isKindOfClass:[NSManagedObject class]] && [right isKindOfClass:[NSManagedObject class]]) {
        NSManagedObjectID *leftID = [(NSManagedObject *)left objectID];
        NSManagedObjectID *rightID = [(NSManagedObject *)right objectID];
        if (leftID && rightID && [leftID isEqual:rightID]) return YES;
    }
    NSString *leftIdentifier = smartObjectIdentifier(left);
    NSString *rightIdentifier = smartObjectIdentifier(right);
    return leftIdentifier.length && rightIdentifier.length && [leftIdentifier isEqualToString:rightIdentifier];
}

static BOOL smartIsMarkedForDeletion(id obj) { return boolVal(obj, @"markedForDeletion"); }

static id smartFolderAccount(id folder) { return folder ? safeValue(folder, @"account") : nil; }

static id smartFolderParent(id folder) {
    if ([folder isKindOfClass:[NSManagedObject class]]) {
        NSDictionary *relationships = [(NSManagedObject *)folder entity].relationshipsByName;
        for (NSString *key in @[ @"parent", @"parentFolder" ]) {
            if (!relationships[key]) continue;
            id parent = safeValue(folder, key);
            return parent && parent != [NSNull null] ? parent : nil;
        }
    }
    for (NSString *name in @[ @"parentFolder", @"parent" ]) {
        SEL sel = NSSelectorFromString(name);
        if ([folder respondsToSelector:sel]) {
            id parent = send0(folder, sel);
            return parent && parent != [NSNull null] ? parent : nil;
        }
    }
    fail(@"notes_private_changed", @"ICFolder parent relationship is unavailable. Apple probably changed it in this macOS update.");
    return nil;
}

static NSInteger smartFolderTypeOf(id folder) {
    if (!folder) return NSIntegerMin;
    id value = safeValue(folder, @"folderType");
    return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : NSIntegerMin;
}

static NSDate *smartFolderDateOf(id folder, NSString *key) {
    if (!folder || !key.length) return nil;
    id value = safeValue(folder, key);
    return [value isKindOfClass:[NSDate class]] ? value : nil;
}

static NSString *smartFolderQueryJSONOf(id folder) {
    if (!folder) return nil;
    @try {
        id value = [folder respondsToSelector:SEL_(smartFolderQueryJSON)] ? send0(folder, SEL_(smartFolderQueryJSON)) : safeValue(folder, @"smartFolderQueryJSON");
        return [value isKindOfClass:[NSString class]] ? value : nil;
    } @catch (NSException *ex) {
        return nil;
    }
}

/// Asks Notes to upload a changed folder, as the factories leave its change count at zero.
static void smartBumpChangeCount(id obj, NSString *reason) {
    if (!obj) return;
    @try {
        if ([obj respondsToSelector:SEL_(updateChangeCountWithReason:)]) {
            sendV1(obj, SEL_(updateChangeCountWithReason:), reason ?: @"imcp smart folder");
        } else if ([obj respondsToSelector:SEL_(updateModificationDateAndChangeCount)]) {
            sendV0(obj, SEL_(updateModificationDateAndChangeCount));
        }
    } @catch (NSException *ex) {}
}

/// Stamps the last-writer-wins timestamp -setTitle: never sets, without which a sync echo can drop the title.
static BOOL smartStampTitleModification(id folder) {
    if (![folder respondsToSelector:SEL_(setDateForLastTitleModification:)]) return NO;
    @try {
        sendV1(folder, SEL_(setDateForLastTitleModification:), [NSDate date]);
    } @catch (NSException *ex) {
        return NO;
    }
    return YES;
}

/// Stamps the parent pointer's timestamp the factory leaves nil, without which the first server echo drops the parent.
static BOOL smartStampParentReference(id folder) {
    if (![folder respondsToSelector:SEL_(setParentModificationDate:)]) return NO;
    @try {
        sendV1(folder, SEL_(setParentModificationDate:), [NSDate date]);
    } @catch (NSException *ex) {
        return NO;
    }
    return YES;
}

/// Why this macOS cannot drive smart folders here, or nil when it can. Creation needs the
/// factories and the ICQueryObjC validation the query check runs on; deletion needs only the
/// mutation and relationship surface its tombstone and read-back use.
static NSString *smartFolderCapabilityReason(NSManagedObjectContext *moc, BOOL creation) {
    if (!moc) return @"Notes context is unavailable";
    Class folderClass = NSClassFromString(@"ICFolder");
    NSEntityDescription *folderEntity = [NSEntityDescription entityForName:@"ICFolder" inManagedObjectContext:moc];
    if (!folderClass || !folderEntity) return @"ICFolder entity is unavailable";
    if (creation && (![folderClass respondsToSelector:SEL_(newFolderInAccount:)] || ![folderClass respondsToSelector:SEL_(newFolderInParentFolder:)])) {
        return @"ICFolder smart-folder factories are unavailable";
    }
    if (![folderClass instancesRespondToSelector:SEL_(setTitle:)] ||
        ![folderClass instancesRespondToSelector:SEL_(setFolderType:)] ||
        ![folderClass instancesRespondToSelector:SEL_(markForDeletion)]) {
        return @"ICFolder smart-folder mutation APIs are unavailable";
    }
    if (creation && (![folderClass instancesRespondToSelector:SEL_(setSmartFolderQueryJSON:)] ||
                     ![folderClass instancesRespondToSelector:SEL_(setSmartFolderQueryObjC:)] ||
                     ![folderClass instancesRespondToSelector:SEL_(smartFolderQueryObjC)])) {
        return @"ICFolder smart-folder mutation APIs are unavailable";
    }
    if (creation) {
        Class queryClass = NSClassFromString(@"ICQueryObjC");
        if (!queryClass ||
            ![queryClass respondsToSelector:SEL_(objc_queryForNotesMatchingFilterSelection:)] ||
            ![queryClass instancesRespondToSelector:SEL_(canBeEdited)] ||
            ![queryClass instancesRespondToSelector:SEL_(entityName)] ||
            ![queryClass instancesRespondToSelector:SEL_(predicate)] ||
            ![queryClass instancesRespondToSelector:SEL_(filterSelectionWithManagedObjectContext:account:)] ||
            ![queryClass instancesRespondToSelector:SEL_(tagSelectionWithManagedObjectContext:)]) {
            return @"ICQuery smart-folder validation APIs are unavailable";
        }
        Class hashtagClass = NSClassFromString(@"ICHashtag");
        if (!hashtagClass || ![hashtagClass respondsToSelector:SEL_(standardizedHashtagRepresentationForDisplayText:)]) {
            return @"ICHashtag smart-folder resolution APIs are unavailable";
        }
    }
    NSDictionary *attributes = folderEntity.attributesByName;
    for (NSString *key in @[ @"identifier", @"title", @"smartFolderQueryJSON", @"folderType", @"markedForDeletion" ]) {
        if (!attributes[key]) return @"ICFolder smart-folder durability fields are unavailable";
    }
    if (creation) {
        for (NSString *key in @[ @"dateForLastTitleModification", @"parentModificationDate" ]) {
            if (!attributes[key]) return @"ICFolder smart-folder durability fields are unavailable";
        }
    }
    NSDictionary *relationships = folderEntity.relationshipsByName;
    if (!relationships[@"account"] || (!relationships[@"parent"] && !relationships[@"parentFolder"])) {
        return @"ICFolder smart-folder destination relationships are unavailable";
    }
    if (creation) {
        Class noteClass = NSClassFromString(@"ICNote");
        NSEntityDescription *noteEntity = [NSEntityDescription entityForName:@"ICNote" inManagedObjectContext:moc];
        if (!noteClass || !noteEntity || !noteEntity.relationshipsByName[@"folder"]) {
            return @"ICNote smart-folder emptiness relationships are unavailable";
        }
    }
    return nil;
}

static BOOL smartAccountMatches(id account, NSString *accountRef) {
    if (!account || !accountRef.length) return NO;
    NSString *identifier = smartObjectIdentifier(account);
    if (identifier.length && [identifier caseInsensitiveCompare:accountRef] == NSOrderedSame) return YES;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSString *name = strVal(account, @"name");
    if (name.length) [names addObject:name];
    for (NSString *selName in @[ @"localizedName", @"accountName" ]) {
        id value = smartObj0(account, NSSelectorFromString(selName));
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) [names addObject:value];
    }
    for (NSString *candidate in names) if ([accountRef isEqualToString:candidate]) return YES;
    return NO;
}

/// The account a smart folder goes in: the one a reference names, or the account Notes itself
/// treats as default, as the engine resolves it.
static id smartResolveAccount(NSManagedObjectContext *moc, NSString *accountRef) {
    NSArray *accounts = smartFetchAll(moc, @"ICAccount");
    if (![accountRef isKindOfClass:[NSString class]] || accountRef.length == 0) {
        Class accountClass = NSClassFromString(@"ICAccount");
        id preferred = nil;
        @try {
            if (accountClass && [accountClass respondsToSelector:SEL_(defaultAccountInContext:)]) {
                preferred = send1(accountClass, SEL_(defaultAccountInContext:), moc);
            }
        } @catch (NSException *ex) {
            preferred = nil;
        }
        if (preferred && !smartIsMarkedForDeletion(preferred)) return preferred;
        for (id account in accounts) if (!smartIsMarkedForDeletion(account)) return account;
        return accounts.firstObject;
    }
    for (id candidate in accounts) {
        if (!smartIsMarkedForDeletion(candidate) && smartAccountMatches(candidate, accountRef)) return candidate;
    }
    return nil;
}

static NSString *smartCanonicalQueryJSON(id queryJSON, NSString **errorOut) {
    if (![queryJSON isKindOfClass:[NSString class]] || [(NSString *)queryJSON length] == 0) {
        if (errorOut) *errorOut = @"queryJSON is required";
        return nil;
    }
    NSData *input = [(NSString *)queryJSON dataUsingEncoding:NSUTF8StringEncoding];
    NSError *parseError = nil;
    id object = input ? [NSJSONSerialization JSONObjectWithData:input options:0 error:&parseError] : nil;
    if (![object isKindOfClass:[NSDictionary class]]) {
        if (errorOut) *errorOut = parseError.localizedDescription ?: @"queryJSON must encode a JSON object";
        return nil;
    }
    NSError *writeError = nil;
    NSData *canonical = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:&writeError];
    if (!canonical || writeError) {
        if (errorOut) *errorOut = writeError.localizedDescription ?: @"queryJSON could not be canonicalized";
        return nil;
    }
    return [[NSString alloc] initWithData:canonical encoding:NSUTF8StringEncoding];
}

static BOOL smartExactlyKeys(NSDictionary *dictionary, NSArray<NSString *> *keys) {
    return [dictionary isKindOfClass:[NSDictionary class]] && dictionary.count == keys.count &&
        [[NSSet setWithArray:dictionary.allKeys] isEqualToSet:[NSSet setWithArray:keys]];
}

static BOOL smartJSONInteger(id value, NSInteger minimum, NSInteger maximum) {
    if (![value isKindOfClass:[NSNumber class]] || smartIsJSONBool(value)) return NO;
    double number = [value doubleValue];
    return isfinite(number) && floor(number) == number && number >= minimum && number <= maximum;
}

static BOOL smartJSONFiniteNumber(id value) {
    return [value isKindOfClass:[NSNumber class]] && !smartIsJSONBool(value) && isfinite([value doubleValue]);
}

static NSString *smartStandardizedTag(NSString *requested) {
    Class hashtagClass = NSClassFromString(@"ICHashtag");
    if (!hashtagClass || ![hashtagClass respondsToSelector:SEL_(standardizedHashtagRepresentationForDisplayText:)]) {
        fail(@"notes_private_changed", @"ICHashtag standardizedHashtagRepresentationForDisplayText: is unavailable. Apple probably changed it in this macOS update.");
    }
    id value = send1(hashtagClass, SEL_(standardizedHashtagRepresentationForDisplayText:), requested);
    return [value isKindOfClass:[NSString class]] && [(NSString *)value length] ? value : nil;
}

static NSArray *smartTagsMatching(NSString *standardized, id account, NSManagedObjectContext *moc, BOOL inDestinationAccount, NSString **errorOut) {
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"ICHashtag"];
    NSError *fetchError = nil;
    NSArray *tags = [moc executeFetchRequest:request error:&fetchError];
    if (!tags) {
        if (errorOut) *errorOut = fetchError.localizedDescription ?: @"Could not query native hashtags";
        return nil;
    }
    NSMutableArray *matches = [NSMutableArray array];
    for (id tag in tags) {
        if (smartIsMarkedForDeletion(tag) || ![standardized isEqualToString:strVal(tag, @"standardizedContent")]) continue;
        BOOL sameAccount = smartSameRecord(safeValue(tag, @"account"), account);
        if (sameAccount == inDestinationAccount) [matches addObject:tag];
    }
    return matches;
}

static NSString *smartResolveTag(NSString *requested, id account, NSManagedObjectContext *moc, NSMutableArray<NSDictionary *> *resolvedTags, NSMutableSet<NSString *> *reportedTags) {
    if (![requested isKindOfClass:[NSString class]] || !requested.length || requested.length > 1024 ||
        ![requested isEqualToString:[requested stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]] ||
        [requested rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) {
        fail(@"invalid_request", @"Smart-folder tag filters require a non-empty tag name");
    }
    NSString *standardized = smartStandardizedTag(requested);
    if (!standardized.length) {
        fail(@"invalid_request", [NSString stringWithFormat:@"Smart-folder tag '%@' could not be standardized", requested]);
    }
    NSString *lookupError = nil;
    NSArray *matches = smartTagsMatching(standardized, account, moc, YES, &lookupError);
    if (!matches) fail(@"verification_failed", lookupError ?: @"Could not query native hashtags");
    if (matches.count > 1) {
        fail(@"conflict", [NSString stringWithFormat:@"Tag #%@ is ambiguous in the destination account", [requested hasPrefix:@"#"] ? [requested substringFromIndex:1] : requested]);
    }
    if (matches.count == 0) {
        NSArray *crossAccount = smartTagsMatching(standardized, account, moc, NO, &lookupError);
        if (!crossAccount) fail(@"verification_failed", lookupError ?: @"Could not query native hashtags");
        fail(@"invalid_request", crossAccount.count
            ? [NSString stringWithFormat:@"Tag #%@ exists only in another account", [requested hasPrefix:@"#"] ? [requested substringFromIndex:1] : requested]
            : [NSString stringWithFormat:@"Tag #%@ does not exist in the destination account", [requested hasPrefix:@"#"] ? [requested substringFromIndex:1] : requested]);
    }
    id tag = matches.firstObject;
    if (![reportedTags containsObject:standardized]) {
        NSString *identifier = smartObjectIdentifier(tag);
        NSString *displayText = strVal(tag, @"displayText");
        if (!identifier.length || !displayText.length) {
            fail(@"internal_error", @"Resolved smart-folder tag has incomplete native metadata");
        }
        [reportedTags addObject:standardized];
        [resolvedTags addObject:@{ @"requested" : requested, @"standardizedContent" : standardized, @"displayText" : displayText, @"identifier" : identifier }];
    }
    return standardized;
}

static NSString *smartResolveFolderIdentifier(NSString *requested, id account, NSManagedObjectContext *moc) {
    if (![requested isKindOfClass:[NSString class]] || !requested.length || requested.length > 1024 ||
        ![requested isEqualToString:[requested stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]] ||
        [requested rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) {
        fail(@"invalid_request", @"Smart-folder folder filters require an exact stable identifier");
    }
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:requested];
    NSString *identifier = uuid ? uuid.UUIDString.uppercaseString : requested;
    NSMutableArray *destinationMatches = [NSMutableArray array];
    NSMutableArray *otherAccountMatches = [NSMutableArray array];
    for (id folder in smartFetchAll(moc, @"ICFolder")) {
        if (smartIsMarkedForDeletion(folder) || ![identifier isEqualToString:smartObjectIdentifier(folder)]) continue;
        if (!account || smartSameRecord(smartFolderAccount(folder), account)) {
            [destinationMatches addObject:folder];
        } else {
            [otherAccountMatches addObject:folder];
        }
    }
    if (destinationMatches.count > 1) fail(@"conflict", @"Folder filter identifier is ambiguous in the destination account");
    if (destinationMatches.count == 0) {
        fail(@"invalid_request", otherAccountMatches.count ? @"Folder filter belongs to another account" : @"Folder filter identifier was not found in the destination account");
    }
    id folder = destinationMatches.firstObject;
    if (smartFolderTypeOf(folder) != 0) fail(@"invalid_request", @"Folder filters may target only active ordinary folders");
    return smartObjectIdentifier(folder);
}

static id smartNormalizeFilterNode(id node, id account, NSManagedObjectContext *moc, NSUInteger depth, SmartQueryState *state, NSMutableArray<NSDictionary *> *resolvedTags, NSMutableSet<NSString *> *reportedTags) {
    if (depth > kSmartQueryMaxDepth || ++state->nodes > kSmartQueryMaxNodes) {
        fail(@"invalid_request", @"Smart-folder query exceeds the supported complexity limit");
    }
    if (![node isKindOfClass:[NSDictionary class]] || [(NSDictionary *)node count] != 1) {
        fail(@"invalid_request", @"Every smart-folder query clause must be a one-key object");
    }
    NSDictionary *clause = (NSDictionary *)node;
    NSString *key = clause.allKeys.firstObject;
    id value = clause[key];
    if ([key isEqualToString:@"and"] || [key isEqualToString:@"or"]) {
        if (![value isKindOfClass:[NSArray class]] || [(NSArray *)value count] == 0) {
            fail(@"invalid_request", @"Smart-folder and/or operators require a non-empty clause array");
        }
        NSMutableArray *children = [NSMutableArray array];
        for (id child in (NSArray *)value) {
            [children addObject:smartNormalizeFilterNode(child, account, moc, depth + 1, state, resolvedTags, reportedTags)];
        }
        return @{ key : children };
    }
    if ([key isEqualToString:@"not"]) {
        return @{ key : smartNormalizeFilterNode(value, account, moc, depth + 1, state, resolvedTags, reportedTags) };
    }
    if (++state->filters > kSmartQueryMaxFilters) {
        fail(@"invalid_request", @"Smart-folder query has too many filters");
    }
    NSSet *booleanFilters = [NSSet setWithArray:@[
        @"checklist", @"checklistInProgress", @"checklistCompleted", @"attachment", @"pinned",
        @"systemPaper", @"passwordProtected", @"shared", @"mention", @"tagged", @"deleted",
    ]];
    if ([booleanFilters containsObject:key]) {
        if (!smartIsJSONBool(value)) {
            fail(@"invalid_request", [NSString stringWithFormat:@"Smart-folder %@ filter must be true or false", key]);
        }
        return clause;
    }
    if ([key isEqualToString:@"attachmentSection"]) {
        if (!smartJSONInteger(value, 1, 7)) {
            fail(@"invalid_request", @"Smart-folder attachmentSection must be an integer from 1 to 7");
        }
        return clause;
    }
    if ([key isEqualToString:@"tag"]) {
        return @{ key : smartResolveTag(value, account, moc, resolvedTags, reportedTags) };
    }
    if ([key isEqualToString:@"folder"]) {
        return @{ key : smartResolveFolderIdentifier(value, account, moc) };
    }
    if ([key isEqualToString:@"creationDateRelativeRange"] || [key isEqualToString:@"modificationDateRelativeRange"]) {
        BOOL builtIn = [value isKindOfClass:[NSDictionary class]] && smartExactlyKeys(value, @[ @"type" ]) && smartJSONInteger(value[@"type"], 0, 5);
        BOOL custom = [value isKindOfClass:[NSDictionary class]] && smartExactlyKeys(value, @[ @"type", @"customAmount", @"customUnit" ]) &&
            smartJSONInteger(value[@"type"], 6, 6) && smartJSONInteger(value[@"customAmount"], 1, NSIntegerMax) && smartJSONInteger(value[@"customUnit"], 0, 4);
        if (!builtIn && !custom) {
            fail(@"invalid_request", [NSString stringWithFormat:@"Smart-folder %@ requires type 0...5, or type 6 with a positive customAmount and customUnit 0...4", key]);
        }
        return clause;
    }
    if ([key isEqualToString:@"creationDateRange"] || [key isEqualToString:@"modificationDateRange"]) {
        if (![value isKindOfClass:[NSDictionary class]] || !smartExactlyKeys(value, @[ @"fromDate", @"toDate" ]) ||
            !smartJSONFiniteNumber(value[@"fromDate"]) || !smartJSONFiniteNumber(value[@"toDate"]) ||
            [value[@"fromDate"] doubleValue] > [value[@"toDate"] doubleValue]) {
            fail(@"invalid_request", [NSString stringWithFormat:@"Smart-folder %@ requires finite ordered fromDate/toDate values", key]);
        }
        return clause;
    }
    if ([key isEqualToString:@"sharedParticipant"] || [key isEqualToString:@"mentionParticipant"]) {
        if (![value isKindOfClass:[NSString class]] || ![(NSString *)value length] || [(NSString *)value length] > 1024 ||
            [(NSString *)value rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) {
            fail(@"invalid_request", [NSString stringWithFormat:@"Smart-folder %@ requires a participant identifier", key]);
        }
        return clause;
    }
    fail(@"invalid_request", [NSString stringWithFormat:@"Unsupported smart-folder query filter: %@", key ?: @"(null)"]);
    return nil;
}

static NSSet<NSString *> *smartStringValues(NSString *queryJSON, NSString *key) {
    NSData *data = [queryJSON dataUsingEncoding:NSUTF8StringEncoding];
    id object = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (!object) return nil;
    NSMutableSet<NSString *> *values = [NSMutableSet set];
    NSMutableArray *pending = [NSMutableArray arrayWithObject:object];
    NSUInteger visited = 0;
    while (pending.count) {
        id node = pending.lastObject;
        [pending removeLastObject];
        if (++visited > kSmartQueryMaxNodes) return nil;
        if ([node isKindOfClass:[NSArray class]]) {
            [pending addObjectsFromArray:node];
            continue;
        }
        if (![node isKindOfClass:[NSDictionary class]]) continue;
        for (id candidate in (NSDictionary *)node) {
            id value = ((NSDictionary *)node)[candidate];
            if ([candidate isEqual:key] && [value isKindOfClass:[NSString class]]) {
                [values addObject:value];
            } else if ([value isKindOfClass:[NSArray class]] || [value isKindOfClass:[NSDictionary class]]) {
                [pending addObject:value];
            }
        }
    }
    return values;
}

/// The one-wrapper document NotesShared itself regenerates, or nil with *errorOut set.
static NSString *smartSingleWrapperQueryJSON(NSString *queryJSON, NSString **errorOut) {
    NSString *canonical = smartCanonicalQueryJSON(queryJSON, errorOut);
    NSData *data = [canonical dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *document = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (!smartExactlyKeys(document, @[ @"entity", @"type" ]) || ![document[@"entity"] isEqualToString:@"note"] || ![document[@"type"] isKindOfClass:[NSDictionary class]]) {
        if (errorOut && !*errorOut) *errorOut = @"NotesShared generated an invalid smart-folder document";
        return nil;
    }
    id body = document[@"type"];
    BOOL hasDeletedWrapper = NO;
    BOOL includeRecentlyDeleted = NO;
    NSUInteger depth = 0;
    for (; depth < kSmartQueryMaxDepth; depth++) {
        if (![body isKindOfClass:[NSDictionary class]] || [(NSDictionary *)body count] != 1 || ![body[@"and"] isKindOfClass:[NSArray class]]) break;
        NSArray *outer = body[@"and"];
        if (outer.count == 1 && [outer[0] isKindOfClass:[NSDictionary class]]) {
            body = outer[0];
            continue;
        }
        if (outer.count != 2 || ![outer[0] isKindOfClass:[NSDictionary class]] || !smartExactlyKeys(outer[0], @[ @"deleted" ]) || !smartIsJSONBool(outer[0][@"deleted"])) break;
        BOOL candidate = [outer[0][@"deleted"] boolValue];
        if (hasDeletedWrapper && candidate != includeRecentlyDeleted) {
            if (errorOut) *errorOut = @"NotesShared regeneration changed the deleted filter";
            return nil;
        }
        hasDeletedWrapper = YES;
        includeRecentlyDeleted = candidate;
        body = outer[1];
    }
    if (depth == kSmartQueryMaxDepth || !hasDeletedWrapper || ![body isKindOfClass:[NSDictionary class]] || [(NSDictionary *)body count] != 1) {
        if (errorOut && !*errorOut) *errorOut = @"NotesShared generated an invalid smart-folder wrapper";
        return nil;
    }
    id operator = body;
    if (!body[@"and"] && !body[@"or"]) operator = @{ @"and" : @[ body ] };
    NSDictionary *singleWrapper = @{ @"entity" : @"note", @"type" : @{ @"and" : @[ @{ @"deleted" : @(includeRecentlyDeleted) }, operator ] } };
    NSData *result = [NSJSONSerialization dataWithJSONObject:singleWrapper options:NSJSONWritingSortedKeys error:nil];
    return result ? [[NSString alloc] initWithData:result encoding:NSUTF8StringEncoding] : nil;
}

/// NotesShared's own verdict on a query, proven on a throwaway folder in the destination
/// account: the query object must be editable with a predicate for notes, its filter and tag
/// selections must resolve exactly the filters the query names, and regenerating the query
/// from its selection must give back the same filters in NotesShared's canonical wrapper.
/// Everything the throwaway inserted is deleted again, unsaved.
static NSDictionary *smartValidateNativeQuery(NSString *queryJSON, id account, NSManagedObjectContext *moc) {
    Class folderClass = NSClassFromString(@"ICFolder");
    Class queryClass = NSClassFromString(@"ICQueryObjC");
    NSSet<NSString *> *expectedTags = smartStringValues(queryJSON, @"tag");
    NSSet<NSString *> *expectedFolders = smartStringValues(queryJSON, @"folder");
    NSSet<NSString *> *expectedSharedParticipants = smartStringValues(queryJSON, @"sharedParticipant");
    NSSet<NSString *> *expectedMentionParticipants = smartStringValues(queryJSON, @"mentionParticipant");
    if (!expectedTags || !expectedFolders || !expectedSharedParticipants || !expectedMentionParticipants) {
        return @{ @"error" : @"Smart-folder query exceeds the supported complexity limit" };
    }
    id destinationAccountObjectID = [account isKindOfClass:[NSManagedObject class]] ? [(NSManagedObject *)account objectID] : nil;
    if (!destinationAccountObjectID) return @{ @"error" : @"Smart-folder account has no object ID" };
    if (!folderClass || !queryClass) return @{ @"error" : @"NotesShared smart-folder validation classes are unavailable" };
    id temporaryFolder = nil;
    NSSet *insertedBeforeValidation = [moc.insertedObjects copy] ?: [NSSet set];
    @try {
        temporaryFolder = sendRetained1(folderClass, SEL_(newFolderInAccount:), account);
        if (!temporaryFolder) return @{ @"error" : @"Could not create a native query validator" };
        sendV1(temporaryFolder, SEL_(setSmartFolderQueryJSON:), queryJSON);
        need(temporaryFolder, SEL_(setFolderType:));
        ((VShort)objc_msgSend)(temporaryFolder, SEL_(setFolderType:), (short)2);
        id query = smartObj0(temporaryFolder, SEL_(smartFolderQueryObjC));
        if (!query || !smartBool0(query, SEL_(canBeEdited)) || !smartObj0(query, SEL_(predicate))) {
            return @{ @"error" : @"NotesShared rejected the smart-folder query" };
        }
        NSString *entityName = smartObj0(query, SEL_(entityName));
        if (![entityName isKindOfClass:[NSString class]] || ![entityName isEqualToString:@"ICNote"]) {
            return @{ @"error" : @"NotesShared resolved the wrong query entity" };
        }
        need(query, SEL_(filterSelectionWithManagedObjectContext:account:));
        id filterSelection = ((F2)objc_msgSend)(query, SEL_(filterSelectionWithManagedObjectContext:account:), moc, destinationAccountObjectID);
        if (!filterSelection || !smartBool0(filterSelection, SEL_(isValid)) || smartBool0(filterSelection, SEL_(isEmpty)) || smartBool0(filterSelection, SEL_(hasEmptySelection))) {
            return @{ @"error" : @"NotesShared could not resolve every smart-folder filter" };
        }
        for (NSString *selectorName in @[ @"emptyFilterTypeSelections", @"invalidFilterTypeSelectionCombinations", @"incompatibleLockedNotesFilterTypeSelections" ]) {
            id values = smartObj0(filterSelection, NSSelectorFromString(selectorName));
            if ([values respondsToSelector:@selector(count)] && [values count]) {
                return @{ @"error" : @"NotesShared reports incompatible smart-folder filters" };
            }
        }
        NSArray *filterTypes = smartObj0(filterSelection, SEL_(filterTypeSelections));
        if (![filterTypes isKindOfClass:[NSArray class]] || !filterTypes.count) {
            return @{ @"error" : @"NotesShared produced no smart-folder filter types" };
        }
        NSMutableSet<NSString *> *nativeFolderIdentifiers = [NSMutableSet set];
        NSMutableSet<NSString *> *nativeSharedParticipants = [NSMutableSet set];
        NSMutableSet<NSString *> *nativeMentionParticipants = [NSMutableSet set];
        for (id filter in filterTypes ?: @[]) {
            if (smartBool0(filter, SEL_(isEmpty))) {
                return @{ @"error" : @"NotesShared left a smart-folder filter unresolved" };
            }
            id unresolved = smartObj0(filter, SEL_(unresolvedParticipants));
            if ([unresolved respondsToSelector:@selector(count)] && [unresolved count]) {
                return @{ @"error" : @"Smart-folder participant filter is unresolved" };
            }
            NSUInteger filterType = smartUInteger0(filter, SEL_(filterType));
            if (filterType == 7) {
                id identifiers = smartObj0(filter, SEL_(folderIdentifiers));
                if ([identifiers respondsToSelector:@selector(allObjects)]) {
                    [nativeFolderIdentifiers addObjectsFromArray:[identifiers allObjects]];
                } else if ([identifiers isKindOfClass:[NSArray class]]) {
                    [nativeFolderIdentifiers addObjectsFromArray:identifiers];
                }
            }
            if (filterType == 3 || filterType == 4) {
                id filterAccountObjectID = smartObj0(filter, SEL_(accountObjectID));
                if (!filterAccountObjectID || ![filterAccountObjectID isEqual:destinationAccountObjectID]) {
                    return @{ @"error" : @"Smart-folder participant filter resolved in another account" };
                }
                id participantUserIDs = smartObj0(filter, SEL_(participantUserIDs));
                NSMutableSet *destination = filterType == 3 ? nativeSharedParticipants : nativeMentionParticipants;
                if ([participantUserIDs respondsToSelector:@selector(allObjects)]) {
                    [destination addObjectsFromArray:[participantUserIDs allObjects]];
                }
            }
        }
        if (![nativeFolderIdentifiers isEqualToSet:expectedFolders]) {
            return @{ @"error" : @"NotesShared resolved different smart-folder folders" };
        }
        if (![nativeSharedParticipants isEqualToSet:expectedSharedParticipants] || ![nativeMentionParticipants isEqualToSet:expectedMentionParticipants]) {
            return @{ @"error" : @"NotesShared resolved different smart-folder participants" };
        }
        need(query, SEL_(tagSelectionWithManagedObjectContext:));
        id tagSelection = send1(query, SEL_(tagSelectionWithManagedObjectContext:), moc);
        NSMutableSet<NSString *> *nativeTags = [NSMutableSet set];
        for (NSString *selectorName in @[ @"unresolvedTagIdentifiers", @"unresolvedIncludedTagIdentifiers", @"unresolvedExcludedTagIdentifiers" ]) {
            id unresolved = smartObj0(tagSelection, NSSelectorFromString(selectorName));
            if ([unresolved respondsToSelector:@selector(count)] && [unresolved count]) {
                return @{ @"error" : @"Smart-folder tag filter is unresolved" };
            }
        }
        for (NSString *selectorName in @[ @"includedTagIdentifiers", @"excludedTagIdentifiers" ]) {
            id identifiers = smartObj0(tagSelection, NSSelectorFromString(selectorName));
            if ([identifiers respondsToSelector:@selector(allObjects)]) {
                [nativeTags addObjectsFromArray:[identifiers allObjects]];
            } else if ([identifiers isKindOfClass:[NSArray class]]) {
                [nativeTags addObjectsFromArray:identifiers];
            }
        }
        if (![nativeTags isEqualToSet:expectedTags]) {
            return @{ @"error" : @"NotesShared resolved different smart-folder tags" };
        }
        for (NSString *standardized in expectedTags) {
            NSString *lookupError = nil;
            NSArray *matches = smartTagsMatching(standardized, account, moc, YES, &lookupError);
            if (!matches) return @{ @"error" : lookupError ?: @"Could not query native hashtags" };
            if (matches.count != 1) return @{ @"error" : @"Smart-folder tag is not unique in the destination account" };
        }
        need(queryClass, SEL_(objc_queryForNotesMatchingFilterSelection:));
        id regeneratedQuery = send1(queryClass, SEL_(objc_queryForNotesMatchingFilterSelection:), filterSelection);
        if (!regeneratedQuery || !smartBool0(regeneratedQuery, SEL_(canBeEdited)) || !smartObj0(regeneratedQuery, SEL_(predicate))) {
            return @{ @"error" : @"NotesShared could not regenerate the smart-folder query" };
        }
        sendV1(temporaryFolder, SEL_(setSmartFolderQueryObjC:), regeneratedQuery);
        NSString *regeneratedJSON = smartFolderQueryJSONOf(temporaryFolder);
        NSString *canonicalError = nil;
        NSString *nativeCanonicalJSON = smartSingleWrapperQueryJSON(regeneratedJSON, &canonicalError);
        if (!nativeCanonicalJSON.length) {
            return @{ @"error" : canonicalError ?: @"NotesShared generated invalid smart-folder JSON" };
        }
        for (NSString *key in @[ @"tag", @"folder", @"sharedParticipant", @"mentionParticipant" ]) {
            if (![smartStringValues(queryJSON, key) isEqualToSet:smartStringValues(nativeCanonicalJSON, key)]) {
                return @{ @"error" : @"NotesShared regeneration changed smart-folder semantics" };
            }
        }
        sendV1(temporaryFolder, SEL_(setSmartFolderQueryJSON:), nativeCanonicalJSON);
        id nativeQuery = smartObj0(temporaryFolder, SEL_(smartFolderQueryObjC));
        need(nativeQuery, SEL_(filterSelectionWithManagedObjectContext:account:));
        id nativeSelection = ((F2)objc_msgSend)(nativeQuery, SEL_(filterSelectionWithManagedObjectContext:account:), moc, destinationAccountObjectID);
        NSArray *nativeFilterTypes = smartObj0(nativeSelection, SEL_(filterTypeSelections));
        if (!nativeQuery || !nativeSelection || !smartBool0(nativeSelection, SEL_(isValid)) || ![nativeFilterTypes isKindOfClass:[NSArray class]] || nativeFilterTypes.count != filterTypes.count) {
            return @{ @"error" : @"NotesShared regeneration changed smart-folder filter types" };
        }
        return @{
            @"nativeQueryValidated" : @YES,
            @"nativeMinimumSupportedVersion" : @(smartUInteger0(nativeQuery, SEL_(minimumSupportedVersion))),
            @"nativeFilterTypeCount" : @(nativeFilterTypes.count),
            @"nativeCanonicalQueryJSON" : nativeCanonicalJSON,
        };
    } @catch (NSException *ex) {
        return @{ @"error" : [NSString stringWithFormat:@"NotesShared rejected the smart-folder query: %@", ex.reason ?: ex.name] };
    } @finally {
        // +newFolderInAccount: also inserts the folder's ICCloudState, and deleting the
        // unsaved folder would leave that row to be saved with no owner. Remove it all.
        for (NSManagedObject *object in moc.insertedObjects.allObjects) {
            if (![insertedBeforeValidation containsObject:object]) [moc deleteObject:object];
        }
        [moc processPendingChanges];
    }
}

/// The requested query canonicalized, normalized, resolved against the destination account,
/// and validated by NotesShared: the form to store, with the receipt fields the caller reports.
static NSDictionary *smartRequireResolvedQuery(id queryJSONValue, id account, NSManagedObjectContext *moc) {
    NSString *error = nil;
    NSString *requestedCanonical = smartCanonicalQueryJSON(queryJSONValue, &error);
    if (!requestedCanonical.length) fail(@"invalid_request", error ?: @"queryJSON is invalid");
    NSData *data = [requestedCanonical dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *document = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (!smartExactlyKeys(document, @[ @"entity", @"type" ]) || ![document[@"entity"] isKindOfClass:[NSString class]] || ![document[@"entity"] isEqualToString:@"note"] || ![document[@"type"] isKindOfClass:[NSDictionary class]]) {
        fail(@"invalid_request", @"Smart-folder query must contain only entity=note and a type object");
    }
    id body = document[@"type"];
    BOOL includeRecentlyDeleted = NO;
    BOOL hasOuterDeletedWrapper = NO;
    NSUInteger strippedDepth = 0;
    for (; strippedDepth < kSmartQueryMaxDepth; strippedDepth++) {
        if (![body isKindOfClass:[NSDictionary class]] || [(NSDictionary *)body count] != 1 || ![body[@"and"] isKindOfClass:[NSArray class]]) break;
        NSArray *outer = body[@"and"];
        if (outer.count == 1 && [outer[0] isKindOfClass:[NSDictionary class]]) {
            body = outer[0];
            continue;
        }
        if (outer.count != 2 || ![outer[0] isKindOfClass:[NSDictionary class]] || !smartExactlyKeys(outer[0], @[ @"deleted" ])) break;
        if (!smartIsJSONBool(outer[0][@"deleted"])) {
            fail(@"invalid_request", @"Smart-folder deleted wrapper must be true or false");
        }
        BOOL candidate = [outer[0][@"deleted"] boolValue];
        if (hasOuterDeletedWrapper && candidate != includeRecentlyDeleted) {
            fail(@"invalid_request", @"Smart-folder query has conflicting deleted wrappers");
        }
        hasOuterDeletedWrapper = YES;
        includeRecentlyDeleted = candidate;
        body = outer[1];
    }
    SmartQueryState state = {0, 0};
    NSMutableArray<NSDictionary *> *resolvedTags = [NSMutableArray array];
    NSMutableSet<NSString *> *reportedTags = [NSMutableSet set];
    id normalizedBody = smartNormalizeFilterNode(body, account, moc, strippedDepth, &state, resolvedTags, reportedTags);
    if (state.filters == 0) fail(@"invalid_request", @"Smart-folder query must contain at least one filter");
    id normalizedOperator = normalizedBody;
    if (![normalizedBody isKindOfClass:[NSDictionary class]] || [(NSDictionary *)normalizedBody count] != 1 || (!normalizedBody[@"and"] && !normalizedBody[@"or"])) {
        normalizedOperator = @{ @"and" : @[ normalizedBody ] };
    }
    NSDictionary *normalizedDocument = @{ @"entity" : @"note", @"type" : @{ @"and" : @[ @{ @"deleted" : @(includeRecentlyDeleted) }, normalizedOperator ] } };
    NSData *normalizedData = [NSJSONSerialization dataWithJSONObject:normalizedDocument options:NSJSONWritingSortedKeys error:nil];
    NSString *normalizedJSON = [[NSString alloc] initWithData:normalizedData encoding:NSUTF8StringEncoding];
    NSDictionary *nativeValidation = smartValidateNativeQuery(normalizedJSON, account, moc);
    NSString *nativeError = [nativeValidation[@"error"] isKindOfClass:[NSString class]] ? nativeValidation[@"error"] : nil;
    if (nativeError.length) fail(@"invalid_request", nativeError);
    NSString *nativeCanonicalJSON = [nativeValidation[@"nativeCanonicalQueryJSON"] isKindOfClass:[NSString class]] ? nativeValidation[@"nativeCanonicalQueryJSON"] : nil;
    if (!nativeCanonicalJSON.length) fail(@"invalid_request", @"NotesShared did not return canonical smart-folder JSON");
    return @{
        @"requestedQueryJSON" : requestedCanonical,
        @"queryJSON" : nativeCanonicalJSON,
        @"queryNormalized" : @(![requestedCanonical isEqualToString:nativeCanonicalJSON]),
        @"outerDeletedWrapperAdded" : @(!hasOuterDeletedWrapper),
        @"resolvedTags" : resolvedTags,
        @"filterCount" : nativeValidation[@"nativeFilterTypeCount"] ?: @0,
        @"nativeQueryValidated" : @YES,
        @"nativeMinimumSupportedVersion" : nativeValidation[@"nativeMinimumSupportedVersion"] ?: @0,
    };
}

static NSArray *smartActiveFoldersWithExactTitle(NSString *title, id account, NSString *parentIdentifier, NSManagedObjectContext *moc) {
    NSMutableArray *matches = [NSMutableArray array];
    for (id folder in smartFetchAll(moc, @"ICFolder")) {
        NSString *actualParentIdentifier = smartObjectIdentifier(smartFolderParent(folder));
        BOOL parentMatches = parentIdentifier.length ? [actualParentIdentifier isEqualToString:parentIdentifier] : !actualParentIdentifier.length;
        if (smartIsMarkedForDeletion(folder) || (account && !smartSameRecord(smartFolderAccount(folder), account)) || !parentMatches || ![title isEqualToString:strVal(folder, @"title")]) {
            continue;
        }
        [matches addObject:folder];
    }
    return matches;
}

static id smartFolderFetchByIdentifier(NSManagedObjectContext *moc, NSString *identifier) {
    if (!identifier.length) return nil;
    NSFetchRequest *request = [NSFetchRequest fetchRequestWithEntityName:@"ICFolder"];
    request.predicate = [NSPredicate predicateWithFormat:@"identifier ==[c] %@", identifier];
    request.fetchLimit = 1;
    NSArray *results = [moc executeFetchRequest:request error:nil];
    id folder = results.firstObject;
    return folder && [entityName(folder) isEqualToString:@"ICFolder"] ? folder : nil;
}

/// Reads a saved smart folder back through a fresh context: the same folder, title, account,
/// parent, type 2, a native-canonical query, an unambiguous title, and (when required) the
/// durability stamps. Returns the receipt fields, or @{error} naming the mismatch.
static NSDictionary *smartVerifyPersisted(NSString *identifier, NSString *title, NSString *canonicalQueryJSON, NSString *accountIdentifier, NSString *expectedParentIdentifier, BOOL requireDurability) {
    NSManagedObjectContext *verifyContext = freshContext();
    @try {
        return onContext(verifyContext, ^id {
            verifyContext.stalenessInterval = 0;
            id folder = smartFolderFetchByIdentifier(verifyContext, identifier);
            if (!folder || smartIsMarkedForDeletion(folder)) return @{ @"error" : @"Smart folder disappeared after save" };
            id account = smartFolderAccount(folder);
            NSString *actualAccountIdentifier = smartObjectIdentifier(account);
            if (!actualAccountIdentifier.length || ![actualAccountIdentifier isEqualToString:accountIdentifier]) {
                return @{ @"error" : @"Smart folder account changed after save" };
            }
            if (![title isEqualToString:strVal(folder, @"title")]) return @{ @"error" : @"Smart folder title changed after save" };
            NSString *parentIdentifier = smartObjectIdentifier(smartFolderParent(folder));
            BOOL parentMatches = expectedParentIdentifier.length ? [parentIdentifier isEqualToString:expectedParentIdentifier] : !parentIdentifier.length;
            if (!parentMatches) return @{ @"error" : @"Smart folder destination changed after save" };
            if (smartFolderTypeOf(folder) != 2) return @{ @"error" : @"Saved folder is not a native smart folder" };
            NSString *queryError = nil;
            NSString *actualQueryJSON = smartCanonicalQueryJSON(smartFolderQueryJSONOf(folder), &queryError);
            if (!actualQueryJSON.length || ![actualQueryJSON isEqualToString:canonicalQueryJSON]) {
                return @{ @"error" : queryError ?: @"Smart folder query changed after save" };
            }
            NSDictionary *nativeValidation = smartValidateNativeQuery(actualQueryJSON, account, verifyContext);
            NSString *nativeError = [nativeValidation[@"error"] isKindOfClass:[NSString class]] ? nativeValidation[@"error"] : nil;
            if (nativeError.length) return @{ @"error" : nativeError };
            NSString *nativeCanonicalJSON = [nativeValidation[@"nativeCanonicalQueryJSON"] isKindOfClass:[NSString class]] ? nativeValidation[@"nativeCanonicalQueryJSON"] : nil;
            if (!nativeCanonicalJSON.length || ![nativeCanonicalJSON isEqualToString:actualQueryJSON]) {
                return @{ @"error" : @"Smart folder query is not in NotesShared canonical form" };
            }
            NSArray *titleMatches = smartActiveFoldersWithExactTitle(title, account, expectedParentIdentifier, verifyContext);
            if (titleMatches.count != 1 || ![smartObjectIdentifier(titleMatches.firstObject) isEqualToString:identifier]) {
                return @{ @"error" : @"Smart folder title is ambiguous after save" };
            }
            NSDate *titleDate = smartFolderDateOf(folder, @"dateForLastTitleModification");
            NSDate *parentDate = parentIdentifier.length ? smartFolderDateOf(folder, @"parentModificationDate") : nil;
            BOOL durabilityVerified = titleDate != nil && (!parentIdentifier.length || parentDate != nil);
            if (requireDurability && !durabilityVerified) return @{ @"error" : @"Smart folder durability stamps did not persist" };
            return @{
                @"identifier" : identifier,
                @"title" : title,
                @"queryJSON" : actualQueryJSON,
                @"accountIdentifier" : actualAccountIdentifier,
                @"folderType" : @2,
                @"persisted" : @YES,
                @"titleDurability" : titleDate ? @"stamped" : @"unverified",
                @"parentIdentifier" : parentIdentifier.length ? parentIdentifier : (id)[NSNull null],
                @"parentDurability" : parentIdentifier.length ? (parentDate ? @"stamped" : @"unverified") : (id)[NSNull null],
                @"durabilityVerified" : @(durabilityVerified),
                @"nativeQueryValidated" : @YES,
                @"nativeMinimumSupportedVersion" : nativeValidation[@"nativeMinimumSupportedVersion"] ?: @0,
            };
        });
    } @catch (NSException *ex) {
        if ([ex.name isEqualToString:kFail]) @throw ex;
        return @{ @"error" : [NSString stringWithFormat:@"Smart-folder verification threw: %@", ex.reason ?: ex.name] };
    }
}

static void smartAddQueryReceipt(NSMutableDictionary *response, NSDictionary *resolution) {
    for (NSString *key in @[ @"requestedQueryJSON", @"queryNormalized", @"outerDeletedWrapperAdded", @"resolvedTags", @"filterCount", @"nativeQueryValidated", @"nativeMinimumSupportedVersion" ]) {
        if (resolution[key] != nil) response[key] = resolution[key];
    }
}

static NSString *smartDigestOfObject(id object) {
    if (!object || ![NSJSONSerialization isValidJSONObject:object]) return nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:nil];
    if (!data) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) [hex appendFormat:@"%02x", digest[index]];
    return [@"sha256:" stringByAppendingString:hex];
}

/// A folder identifier as the store writes it: trimmed, sane length, UUIDs uppercased.
static NSString *smartNormalizeIdentifier(id value, NSString *field) {
    if (![value isKindOfClass:[NSString class]] || ![(NSString *)value length]) {
        fail(@"invalid_request", [NSString stringWithFormat:@"%@ must be a non-empty folder identifier", field]);
    }
    NSString *identifier = (NSString *)value;
    if (identifier.length > 1024 ||
        ![identifier isEqualToString:[identifier stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]] ||
        [identifier rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) {
        fail(@"invalid_request", [NSString stringWithFormat:@"%@ is not a stable folder identifier", field]);
    }
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:identifier];
    return uuid ? uuid.UUIDString.uppercaseString : identifier;
}

static NSString *smartRequiredGuard(NSDictionary *args, NSString *key) {
    NSString *value = args[key];
    if (![value isKindOfClass:[NSString class]] || !value.length) {
        fail(@"invalid_request", [key stringByAppendingString:@" is required"]);
    }
    return value;
}

/// The parent guard: the key must be present, a stable identifier or null for the account root.
static NSString *smartParentGuard(NSDictionary *args) {
    if (![args.allKeys containsObject:@"ifParentIdentifier"]) {
        fail(@"invalid_request", @"ifParentIdentifier is required and must be null for an account-root smart folder");
    }
    id value = args[@"ifParentIdentifier"];
    if (value == [NSNull null]) return nil;
    if (![value isKindOfClass:[NSString class]] || ![(NSString *)value length]) {
        fail(@"invalid_request", @"ifParentIdentifier must be a stable identifier or null");
    }
    return smartNormalizeIdentifier(value, @"ifParentIdentifier");
}

static BOOL smartParentMatches(id folder, NSString *expectedParentIdentifier) {
    NSString *parentIdentifier = smartObjectIdentifier(smartFolderParent(folder));
    return expectedParentIdentifier.length ? [parentIdentifier isEqualToString:expectedParentIdentifier] : !parentIdentifier.length;
}

/// Drops what the shared context holds of the folder and reads it again, so a change Notes
/// made since it was fetched is what the guards see. Nothing here has unsaved edits to lose.
static void smartRefreshFolder(id folder) {
    if (![folder isKindOfClass:[NSManagedObject class]]) {
        fail(@"revision_conflict", @"Smart-folder delete target is unavailable in Core Data");
    }
    NSManagedObject *managed = (NSManagedObject *)folder;
    NSManagedObjectContext *moc = managed.managedObjectContext;
    if (!moc || managed.objectID.isTemporaryID || managed.isDeleted) {
        fail(@"revision_conflict", @"Smart-folder delete target left the native context");
    }
    NSTimeInterval staleness = moc.stalenessInterval;
    moc.stalenessInterval = 0;
    @try {
        [moc refreshObject:managed mergeChanges:NO];
    } @catch (NSException *ex) {
        fail(@"revision_conflict", [NSString stringWithFormat:@"Could not refresh Smart-folder delete target: %@", ex.reason ?: ex.name]);
    } @finally {
        moc.stalenessInterval = staleness;
    }
}

/// Sorted identifiers of the folders directly inside `folder`. A smart folder holds nothing,
/// so tombstoned children still count. Nil with *errorOut instead of failing.
static NSArray<NSString *> *smartFolderChildIdentifiers(id folder, NSManagedObjectContext *moc, NSString **errorOut) {
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    for (id candidate in smartFetchAll(moc, @"ICFolder")) {
        if (smartSameRecord(candidate, folder)) continue;
        if (!smartSameRecord(smartFolderParent(candidate), folder)) continue;
        NSString *identifier = smartObjectIdentifier(candidate);
        if (!identifier.length) {
            if (errorOut) *errorOut = @"A direct child folder has no stable identifier";
            return nil;
        }
        [identifiers addObject:identifier];
    }
    [identifiers sortUsingSelector:@selector(compare:)];
    return identifiers;
}

/// Sorted identifiers of the notes whose folder is `folder`, tombstoned or not.
static NSArray<NSString *> *smartFolderNoteIdentifiers(id folder, NSManagedObjectContext *moc, NSString **errorOut) {
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    for (id note in smartFetchAll(moc, @"ICNote")) {
        id noteFolder = nil;
        @try {
            if (![note respondsToSelector:SEL_(folder)]) {
                if (errorOut) *errorOut = @"ICNote folder relationships are unavailable";
                return nil;
            }
            noteFolder = send0(note, SEL_(folder));
        } @catch (NSException *ex) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"Could not inspect a physical note relationship: %@", ex.reason ?: ex.name];
            return nil;
        }
        if (!smartSameRecord(noteFolder, folder)) continue;
        NSString *identifier = smartObjectIdentifier(note);
        if (!identifier.length) {
            if (errorOut) *errorOut = @"A physically related note has no stable identifier";
            return nil;
        }
        [identifiers addObject:identifier];
    }
    [identifiers sortUsingSelector:@selector(compare:)];
    return identifiers;
}

/// The dry-run plan for an empty smart folder that passed its checks, plus the revision an
/// apply must send back. The revision also covers what the plan does not print: the row, its
/// emptiness, and the two dates a rename or a move restamps.
static NSDictionary *smartFolderDeletePlan(id folder, NSString *title, NSString *queryJSON, NSString *accountIdentifier, NSArray<NSString *> *children, NSArray<NSString *> *notes) {
    NSString *parentIdentifier = smartObjectIdentifier(smartFolderParent(folder));
    NSMutableDictionary *plan = [@{
        @"identifier" : smartObjectIdentifier(folder),
        @"title" : title,
        @"accountIdentifier" : accountIdentifier,
        @"parentIdentifier" : parentIdentifier.length ? parentIdentifier : (id)[NSNull null],
        @"folderType" : @2,
        @"queryJSON" : queryJSON,
    } mutableCopy];
    NSMutableDictionary *revisionState = [plan mutableCopy];
    revisionState[@"markedForDeletion"] = @NO;
    revisionState[@"childFolderIdentifiers"] = children;
    revisionState[@"physicalNoteIdentifiers"] = notes;
    if ([folder isKindOfClass:[NSManagedObject class]]) {
        NSURL *uri = [[(NSManagedObject *)folder objectID] URIRepresentation];
        if (uri.absoluteString.length) revisionState[@"objectURI"] = uri.absoluteString;
    }
    for (NSString *key in @[ @"dateForLastTitleModification", @"parentModificationDate" ]) {
        NSDate *date = smartFolderDateOf(folder, key);
        revisionState[key] = date ? @([date timeIntervalSinceReferenceDate]) : (id)[NSNull null];
    }
    NSString *revision = smartDigestOfObject(revisionState);
    if (!revision.length) return nil;
    plan[@"childFolderCount"] = @0;
    plan[@"physicalNoteCount"] = @0;
    plan[@"revisionBefore"] = revision;
    return plan;
}

/// Checks every exact guard against the live smart folder and returns its dry-run plan. A
/// folder that is not a smart folder is unsupported_folder, a drifted guard is
/// revision_conflict, and any child or note is unsafe_folder.
static NSDictionary *smartFolderDeleteState(id folder, NSString *expectedTitle, NSString *expectedQueryJSON, NSString *expectedAccountIdentifier, NSString *expectedParentIdentifier, NSManagedObjectContext *moc) {
    smartRefreshFolder(folder);
    if (!folder || smartIsMarkedForDeletion(folder) || smartFolderTypeOf(folder) == 1) {
        fail(@"revision_conflict", @"Smart-folder delete target is missing, deleted, or Recently Deleted");
    }
    if (!smartObjectIdentifier(folder).length) {
        fail(@"unsupported_folder", @"Smart-folder delete target has no stable identifier");
    }
    if (smartFolderTypeOf(folder) != 2) {
        fail(@"unsupported_folder", @"Refusing to delete a folder that is not a native smart folder");
    }
    NSString *title = strVal(folder, @"title");
    if (![title isEqualToString:expectedTitle]) {
        fail(@"revision_conflict", @"Smart-folder title changed after the exact guard was captured");
    }
    NSString *queryError = nil;
    NSString *queryJSON = smartCanonicalQueryJSON(smartFolderQueryJSONOf(folder), &queryError);
    if (!queryJSON.length) fail(@"unsupported_folder", queryError ?: @"Smart-folder query is unreadable");
    if (![queryJSON isEqualToString:expectedQueryJSON]) {
        fail(@"revision_conflict", @"Smart-folder query changed after the exact guard was captured");
    }
    NSString *accountIdentifier = smartObjectIdentifier(smartFolderAccount(folder));
    if (!accountIdentifier.length || ![accountIdentifier isEqualToString:expectedAccountIdentifier]) {
        fail(@"revision_conflict", @"Smart-folder account changed after the exact guard was captured");
    }
    if (!smartParentMatches(folder, expectedParentIdentifier)) {
        fail(@"revision_conflict", @"Smart-folder parent changed after the exact guard was captured");
    }
    NSString *relationshipError = nil;
    NSArray<NSString *> *children = smartFolderChildIdentifiers(folder, moc, &relationshipError);
    if (!children) fail(@"unsupported_folder", relationshipError ?: @"Could not inspect direct child folders");
    if (children.count) fail(@"unsafe_folder", @"Refusing to delete a smart folder that has direct child folders");
    NSArray<NSString *> *notes = smartFolderNoteIdentifiers(folder, moc, &relationshipError);
    if (!notes) fail(@"unsupported_folder", relationshipError ?: @"Could not inspect physical note relationships");
    if (notes.count) fail(@"unsafe_folder", @"Refusing to delete a smart folder with physical note relationships");
    if (![folder respondsToSelector:SEL_(markForDeletion)]) {
        fail(@"not_implemented", @"ICFolder smart-folder tombstone APIs are unavailable");
    }
    NSDictionary *plan = smartFolderDeletePlan(folder, title, queryJSON, accountIdentifier, children, notes);
    if (!plan) fail(@"internal_error", @"Could not compute the native smart-folder delete revision");
    return plan;
}

/// Tombstones the folder and saves. A rejected save (the folder changed since the plan)
/// fails as save_failed; the tombstone itself is verified afterwards either way.
static void smartTombstoneAndSave(id folder, NSManagedObjectContext *moc) {
    @try {
        sendV0(folder, SEL_(markForDeletion));
        if (!smartIsMarkedForDeletion(folder)) {
            [moc rollback];
            fail(@"delete_failed", @"ICFolder did not enter the tombstoned state");
        }
        smartBumpChangeCount(folder, @"imcp delete_smart_folder");
        saveContext(moc);
    } @catch (NSException *ex) {
        if ([ex.name isEqualToString:kFail]) @throw ex;
        fail(@"delete_failed", [NSString stringWithFormat:@"Could not delete smart folder: %@", ex.reason ?: ex.name]);
    }
}

/// Fresh-context proof that the tombstone reached the store with its identity intact.
static NSDictionary *smartVerifyDeleted(NSString *identifier, NSString *expectedTitle, NSString *expectedQueryJSON, NSString *expectedAccountIdentifier, NSString *expectedParentIdentifier) {
    NSManagedObjectContext *verifyContext = freshContext();
    @try {
        return onContext(verifyContext, ^id {
            verifyContext.stalenessInterval = 0;
            id folder = smartFolderFetchByIdentifier(verifyContext, identifier);
            if (!folder || !smartIsMarkedForDeletion(folder)) return @{ @"error" : @"Smart-folder tombstone did not persist" };
            if (smartFolderTypeOf(folder) != 2 || ![strVal(folder, @"title") isEqualToString:expectedTitle]) {
                return @{ @"error" : @"Tombstoned smart-folder identity changed" };
            }
            NSString *queryJSON = smartCanonicalQueryJSON(smartFolderQueryJSONOf(folder), nil);
            if (![queryJSON isEqualToString:expectedQueryJSON]) return @{ @"error" : @"Tombstoned smart-folder query changed" };
            if (![smartObjectIdentifier(smartFolderAccount(folder)) isEqualToString:expectedAccountIdentifier] || !smartParentMatches(folder, expectedParentIdentifier)) {
                return @{ @"error" : @"Tombstoned smart-folder destination changed" };
            }
            NSString *relationshipError = nil;
            NSArray<NSString *> *children = smartFolderChildIdentifiers(folder, verifyContext, &relationshipError);
            if (!children) return @{ @"error" : relationshipError ?: @"Could not inspect direct child folders after save" };
            NSArray<NSString *> *notes = smartFolderNoteIdentifiers(folder, verifyContext, &relationshipError);
            if (!notes) return @{ @"error" : relationshipError ?: @"Could not inspect physical note relationships after save" };
            if (children.count || notes.count) return @{ @"error" : @"Tombstoned smart folder gained a physical relationship" };
            return @{
                @"identifier" : identifier,
                @"title" : expectedTitle,
                @"accountIdentifier" : expectedAccountIdentifier,
                @"parentIdentifier" : expectedParentIdentifier.length ? expectedParentIdentifier : (id)[NSNull null],
                @"folderType" : @2,
                @"persisted" : @YES,
                @"tombstoneVerified" : @YES,
                @"queryJSON" : expectedQueryJSON,
            };
        });
    } @catch (NSException *ex) {
        if ([ex.name isEqualToString:kFail]) @throw ex;
        return @{ @"error" : [NSString stringWithFormat:@"Smart-folder post-save verification threw: %@", ex.reason ?: ex.name] };
    }
}

/// Creates a smart folder, returns the existing one unchanged when title, destination, and
/// query already match, or replaces its query under repairExisting guarded by
/// ifCurrentQueryJSON. The new folder is saved, stamped, bumped, and read back fresh.
static NSDictionary *actionSmartFolderCreate(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        NSString *title = args[@"title"];
        if (![title isKindOfClass:[NSString class]] || !title.length) fail(@"invalid_request", @"title is required");
        if (args[@"parent"] != nil && ![args[@"parent"] isKindOfClass:[NSString class]]) fail(@"invalid_request", @"parent must be a string");
        if (args[@"account"] != nil && ![args[@"account"] isKindOfClass:[NSString class]]) fail(@"invalid_request", @"account must be a string");
        NSString *parentRef = [args[@"parent"] isKindOfClass:[NSString class]] ? args[@"parent"] : nil;
        NSString *accountRef = [args[@"account"] isKindOfClass:[NSString class]] ? args[@"account"] : nil;
        if (parentRef.length && accountRef.length) fail(@"invalid_request", @"Specify either account or parent, not both");
        id repairValue = args[@"repairExisting"];
        if (repairValue != nil && !smartIsJSONBool(repairValue)) fail(@"invalid_request", @"repairExisting must be true or false");
        BOOL repairExisting = [repairValue boolValue];
        NSString *expectedQueryJSON = nil;
        if (args[@"ifCurrentQueryJSON"] != nil) {
            NSString *expectedError = nil;
            expectedQueryJSON = smartCanonicalQueryJSON(args[@"ifCurrentQueryJSON"], &expectedError);
            if (!expectedQueryJSON.length) fail(@"invalid_request", expectedError ?: @"ifCurrentQueryJSON is invalid");
        }
        if (repairExisting != (expectedQueryJSON.length > 0)) {
            fail(@"invalid_request", @"repairExisting and ifCurrentQueryJSON must be provided together");
        }
        NSString *capabilityReason = smartFolderCapabilityReason(m, YES);
        if (capabilityReason.length) fail(@"notes_private_changed", capabilityReason);

        Class folderClass = cls(@"ICFolder");
        id parent = nil;
        id account = nil;
        if (parentRef.length) {
            parent = findFolder(m, parentRef, nil);
            smartRefreshFolder(parent);
            if (smartFolderTypeOf(parent) == 2) fail(@"unsupported_folder", @"Smart folders cannot be physical destinations for a smart folder");
            if (smartIsMarkedForDeletion(parent)) fail(@"unsupported_folder", @"Deleted folders cannot be destinations");
            if ([parent respondsToSelector:SEL_(isTrashFolder)] && sendB0(parent, SEL_(isTrashFolder))) fail(@"unsupported_folder", @"Recently Deleted cannot be a destination");
            account = smartFolderAccount(parent);
        } else {
            account = smartResolveAccount(m, accountRef);
        }
        if (!account) fail(@"invalid_request", @"Account not found");
        NSString *accountIdentifier = smartObjectIdentifier(account);
        if (!accountIdentifier.length) fail(@"internal_error", @"Destination account has no stable identifier");
        NSDictionary *queryResolution = smartRequireResolvedQuery(args[@"queryJSON"], account, m);
        NSString *queryJSON = queryResolution[@"queryJSON"];
        NSString *expectedParentIdentifier = smartObjectIdentifier(parent);

        NSArray *matches = smartActiveFoldersWithExactTitle(title, account, expectedParentIdentifier, m);
        if (matches.count > 1) fail(@"conflict", @"Multiple active folders have this exact title in the destination account");
        if (matches.count == 1) {
            id existing = matches.firstObject;
            smartRefreshFolder(existing);
            NSString *existingQuery = smartCanonicalQueryJSON(smartFolderQueryJSONOf(existing), nil);
            if (smartFolderTypeOf(existing) != 2 || !existingQuery.length) {
                fail(@"conflict", @"An active folder with this title is not a valid smart folder");
            }
            if (repairExisting && ![existingQuery isEqualToString:expectedQueryJSON]) {
                fail(@"revision_conflict", @"Smart-folder query changed before guarded repair");
            }
            if (![existingQuery isEqualToString:queryJSON]) {
                if (!repairExisting) {
                    fail(@"conflict", @"An active smart folder with this title has a different query; use guarded repair");
                }
                BOOL parentStamped = expectedParentIdentifier.length ? smartFolderDateOf(existing, @"parentModificationDate") != nil : YES;
                BOOL titleStamped = smartFolderDateOf(existing, @"dateForLastTitleModification") != nil;
                @try {
                    sendV1(existing, SEL_(setSmartFolderQueryJSON:), queryJSON);
                    if (!titleStamped) titleStamped = smartStampTitleModification(existing);
                    if (expectedParentIdentifier.length && !parentStamped) parentStamped = smartStampParentReference(existing);
                    if (!titleStamped || !parentStamped) {
                        [m rollback];
                        fail(@"not_implemented", @"ICFolder smart-folder durability fields are unavailable");
                    }
                    smartBumpChangeCount(existing, @"imcp repair_smart_folder");
                    saveContext(m);
                } @catch (NSException *ex) {
                    if ([ex.name isEqualToString:kFail]) @throw ex;
                    fail(@"internal_error", [NSString stringWithFormat:@"Could not repair smart folder: %@", ex.reason ?: ex.name]);
                }
                NSString *existingIdentifier = smartObjectIdentifier(existing);
                NSDictionary *verified = smartVerifyPersisted(existingIdentifier, title, queryJSON, accountIdentifier, expectedParentIdentifier, YES);
                NSString *verificationError = [verified[@"error"] isKindOfClass:[NSString class]] ? verified[@"error"] : nil;
                NSMutableDictionary *response = verificationError.length
                    ? [@{ @"identifier" : existingIdentifier, @"title" : title, @"committed" : @YES } mutableCopy]
                    : [verified mutableCopy];
                if (!expectedParentIdentifier.length) {
                    [response removeObjectForKey:@"parentIdentifier"];
                    [response removeObjectForKey:@"parentDurability"];
                }
                response[@"status"] = @"updated";
                response[@"changed"] = @YES;
                response[@"existing"] = @YES;
                response[@"repaired"] = @YES;
                response[@"previousQueryJSON"] = existingQuery;
                smartAddQueryReceipt(response, queryResolution);
                return writeResult(response, !verificationError.length, verificationError ?: @"The repaired smart folder did not read back as written.");
            }
            NSString *existingIdentifier = smartObjectIdentifier(existing);
            NSDictionary *verified = smartVerifyPersisted(existingIdentifier, title, queryJSON, accountIdentifier, expectedParentIdentifier, NO);
            NSString *verificationError = [verified[@"error"] isKindOfClass:[NSString class]] ? verified[@"error"] : nil;
            if (verificationError.length) fail(@"verification_failed", verificationError);
            NSMutableDictionary *response = [verified mutableCopy];
            id verifiedParent = verified[@"parentIdentifier"];
            if (![verifiedParent isKindOfClass:[NSString class]] || ![(NSString *)verifiedParent length]) {
                [response removeObjectForKey:@"parentIdentifier"];
                [response removeObjectForKey:@"parentDurability"];
            }
            response[@"status"] = @"ok";
            response[@"changed"] = @NO;
            response[@"existing"] = @YES;
            response[@"repaired"] = @NO;
            smartAddQueryReceipt(response, queryResolution);
            return writeResult(response, YES, nil);
        }
        if (repairExisting) fail(@"revision_conflict", @"Smart-folder target no longer exists for guarded repair");

        id folder = nil;
        @try {
            folder = parent ? sendRetained1(folderClass, SEL_(newFolderInParentFolder:), parent) : sendRetained1(folderClass, SEL_(newFolderInAccount:), account);
            if (!folder) fail(@"internal_error", @"ICFolder factory returned nil");
            if ([folder respondsToSelector:SEL_(setTitle:)]) sendV1(folder, SEL_(setTitle:), title);
            if (![folder respondsToSelector:SEL_(setSmartFolderQueryJSON:)]) {
                fail(@"internal_error", @"ICFolder does not support setSmartFolderQueryJSON:");
            }
            sendV1(folder, SEL_(setSmartFolderQueryJSON:), queryJSON);
            if ([folder respondsToSelector:SEL_(setFolderType:)]) ((VShort)objc_msgSend)(folder, SEL_(setFolderType:), (short)2);
            BOOL parentStamped = parent ? smartStampParentReference(folder) : NO;
            BOOL titleStamped = smartStampTitleModification(folder);
            if (!titleStamped || (parent && !parentStamped)) {
                [m rollback];
                fail(@"not_implemented", @"ICFolder smart-folder durability fields are unavailable");
            }
            smartBumpChangeCount(folder, @"imcp create_smart_folder");
            saveContext(m);
        } @catch (NSException *ex) {
            if ([ex.name isEqualToString:kFail]) @throw ex;
            fail(@"internal_error", [NSString stringWithFormat:@"Could not create smart folder: %@", ex.reason ?: ex.name]);
        }
        NSString *folderIdentifier = smartObjectIdentifier(folder);
        NSDictionary *verified = smartVerifyPersisted(folderIdentifier, title, queryJSON, accountIdentifier, expectedParentIdentifier, YES);
        NSString *verificationError = [verified[@"error"] isKindOfClass:[NSString class]] ? verified[@"error"] : nil;
        NSMutableDictionary *response = verificationError.length
            ? [@{ @"identifier" : folderIdentifier, @"title" : title, @"committed" : @YES } mutableCopy]
            : [verified mutableCopy];
        if (!verificationError.length) {
            if (parent) {
                response[@"parentIdentifier"] = expectedParentIdentifier;
                response[@"parentDurability"] = @"stamped";
            } else {
                [response removeObjectForKey:@"parentIdentifier"];
                [response removeObjectForKey:@"parentDurability"];
            }
        }
        response[@"status"] = @"created";
        response[@"changed"] = @YES;
        response[@"existing"] = @NO;
        response[@"repaired"] = @NO;
        smartAddQueryReceipt(response, queryResolution);
        return writeResult(response, !verificationError.length, verificationError ?: @"The new smart folder did not read back as written.");
    });
}

/// Guarded plan/apply deletion of one empty smart folder: exact title, query, account, and
/// parent guards, a dry-run revision, then the tombstone read back fresh.
static NSDictionary *actionSmartFolderDelete(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        if (![args[@"identifier"] isKindOfClass:[NSString class]] || ![(NSString *)args[@"identifier"] length]) {
            fail(@"invalid_request", @"identifier must be a non-empty folder identifier");
        }
        NSString *expectedTitle = smartRequiredGuard(args, @"ifTitle");
        NSString *queryError = nil;
        NSString *expectedQueryJSON = smartCanonicalQueryJSON(args[@"ifCurrentQueryJSON"], &queryError);
        if (!expectedQueryJSON.length) {
            fail(@"invalid_request", args[@"ifCurrentQueryJSON"] ? (queryError ?: @"ifCurrentQueryJSON is invalid") : @"ifCurrentQueryJSON is required");
        }
        NSString *expectedAccountIdentifier = smartRequiredGuard(args, @"ifAccountIdentifier");
        NSString *expectedParentIdentifier = smartParentGuard(args);
        id dryRunValue = args[@"dryRun"];
        if (!smartIsJSONBool(dryRunValue)) fail(@"invalid_request", @"delete_smart_folder requires explicit dryRun true or false");
        BOOL dryRun = [dryRunValue boolValue];
        id revisionValue = args[@"ifRevision"];
        NSString *ifRevision = [revisionValue isKindOfClass:[NSString class]] ? revisionValue : nil;
        if (dryRun && revisionValue != nil) fail(@"invalid_request", @"ifRevision is apply-only; remove it from the dry-run");
        if (!dryRun && !ifRevision.length) fail(@"invalid_request", @"delete_smart_folder apply requires ifRevision from a matching dry-run");

        NSString *capabilityReason = smartFolderCapabilityReason(m, NO);
        if (capabilityReason.length) fail(@"notes_private_changed", capabilityReason);

        NSString *rawIdentifier = args[@"identifier"];
        NSString *identifier = nil;
        id folder = nil;
        if ([rawIdentifier hasPrefix:@"x-coredata://"]) {
            folder = findFolderByID(m, rawIdentifier);
            identifier = smartObjectIdentifier(folder);
            if (!identifier.length) fail(@"unsupported_folder", @"Smart-folder delete target has no stable identifier");
        } else {
            identifier = smartNormalizeIdentifier(rawIdentifier, @"identifier");
            folder = smartFolderFetchByIdentifier(m, identifier);
            if (folder) identifier = smartObjectIdentifier(folder);
        }
        if (!folder) {
            fail(dryRun ? @"invalid_request" : @"revision_conflict", @"Smart-folder delete target no longer exists");
        }
        NSDictionary *state = smartFolderDeleteState(folder, expectedTitle, expectedQueryJSON, expectedAccountIdentifier, expectedParentIdentifier, m);
        if (dryRun) {
            NSMutableDictionary *response = [state mutableCopy];
            response[@"status"] = @"planned";
            response[@"dryRun"] = @YES;
            response[@"committed"] = @NO;
            response[@"wouldDelete"] = @YES;
            return response;
        }
        if (![ifRevision isEqualToString:state[@"revisionBefore"]]) {
            fail(@"revision_conflict", @"Smart-folder revision changed after the dry-run");
        }
        smartTombstoneAndSave(folder, m);
        NSDictionary *verified = smartVerifyDeleted(identifier, expectedTitle, expectedQueryJSON, expectedAccountIdentifier, expectedParentIdentifier);
        NSString *verificationError = [verified[@"error"] isKindOfClass:[NSString class]] ? verified[@"error"] : nil;
        NSMutableDictionary *response = verificationError.length
            ? [@{
                  @"identifier" : identifier,
                  @"title" : expectedTitle,
                  @"accountIdentifier" : expectedAccountIdentifier,
                  @"parentIdentifier" : expectedParentIdentifier.length ? expectedParentIdentifier : (id)[NSNull null],
                  @"folderType" : @2,
                  @"queryJSON" : expectedQueryJSON,
                  @"committed" : @YES,
              } mutableCopy]
            : [verified mutableCopy];
        response[@"status"] = @"deleted";
        response[@"changed"] = @YES;
        response[@"dryRun"] = @NO;
        response[@"committed"] = @YES;
        response[@"revisionBefore"] = ifRevision;
        response[@"childFolderCount"] = @0;
        response[@"physicalNoteCount"] = @0;
        return writeResult(response, !verificationError.length, verificationError ?: @"The smart-folder deletion did not read back as tombstoned.");
    });
}

/// Every attachment row of a note, marked for deletion or not, inline ones included.
static NSArray *allAttachmentsOf(id note, NSManagedObjectContext *m) {
    // ICBaseAttachment is a class, not an entity in the store's model; ICAttachment is the entity.
    NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICAttachment"];
    r.predicate = [NSPredicate predicateWithFormat:@"note == %@", note];
    return [m executeFetchRequest:r error:nil] ?: @[];
}

/// Undeletes one object that Notes marked: through its class's undelete method when it has one, then
/// through `unmarkForDeletion`, then by clearing the flag.
static void undeleteObject(id object, Class owner, SEL classUndelete) {
    if (owner && [object isKindOfClass:owner] && [owner respondsToSelector:classUndelete]) ((V1)objc_msgSend)(owner, classUndelete, object);
    if (!boolVal(object, @"markedForDeletion")) return;
    if ([object respondsToSelector:SEL_(unmarkForDeletion)]) sendV0(object, SEL_(unmarkForDeletion));
    if (!boolVal(object, @"markedForDeletion") || ![object respondsToSelector:SEL_(setMarkedForDeletion:)]) return;
    ((VB)objc_msgSend)(object, SEL_(setMarkedForDeletion:), NO);
}

/// Clears the mark on each of the note's attachments (and their media) that has one. Returns how many it cleared.
static NSUInteger unmarkAttachments(id note, NSManagedObjectContext *m) {
    NSUInteger cleared = 0;
    Class attachmentClass = NSClassFromString(@"ICAttachment");
    Class mediaClass = NSClassFromString(@"ICMedia");
    for (id attachment in allAttachmentsOf(note, m)) {
        id media = safeValue(attachment, @"media");
        BOOL attachmentMarked = boolVal(attachment, @"markedForDeletion");
        BOOL mediaMarked = media && boolVal(media, @"markedForDeletion");
        if (!attachmentMarked && !mediaMarked) continue;
        if (attachmentMarked) {
            undeleteObject(attachment, attachmentClass, SEL_(undeleteAttachment:));
            if ([attachment respondsToSelector:SEL_(undeleteAttachmentPreviewImages)]) sendV0(attachment, SEL_(undeleteAttachmentPreviewImages));
            markChanged(attachment, @"Unmarked attachment");
        }
        if (mediaMarked) {
            undeleteObject(media, mediaClass, SEL_(undeleteMedia:));
            markChanged(media, @"Unmarked media");
        }
        cleared++;
    }
    return cleared;
}

static NSUInteger markedAttachmentCount(id note, NSManagedObjectContext *m) {
    NSUInteger marked = 0;
    for (id attachment in allAttachmentsOf(note, m)) {
        id media = safeValue(attachment, @"media");
        if (boolVal(attachment, @"markedForDeletion") || (media && boolVal(media, @"markedForDeletion"))) marked++;
    }
    return marked;
}

/// Drops what the context holds of a note, its folder and its attachments, so a change Notes made
/// since (a delete into Recently Deleted, marks on attachments) is what the next read sees.
static void refreshForRecover(NSManagedObject *note, NSManagedObjectContext *m) {
    NSTimeInterval staleness = m.stalenessInterval;
    m.stalenessInterval = 0;
    @try {
        [m refreshObject:note mergeChanges:NO];
        id folder = safeValue(note, @"folder");
        if ([folder isKindOfClass:[NSManagedObject class]]) [m refreshObject:folder mergeChanges:NO];
        id attachments = safeValue(note, @"attachments");
        if ([attachments conformsToProtocol:@protocol(NSFastEnumeration)]) {
            for (id a in attachments) {
                if (![a isKindOfClass:[NSManagedObject class]]) continue;
                [m refreshObject:a mergeChanges:NO];
                id media = safeValue(a, @"media");
                if ([media isKindOfClass:[NSManagedObject class]]) [m refreshObject:media mergeChanges:NO];
            }
        }
    } @finally {
        m.stalenessInterval = staleness;
    }
}

static BOOL noteIsInTrash(id note) {
    return [note respondsToSelector:SEL_(isDeletedOrInTrash)] && sendB0(note, SEL_(isDeletedOrInTrash));
}

/// Takes a note out of Recently Deleted into a folder of the same account, and clears any mark on its attachments.
static NSDictionary *actionRecover(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        // The shared context can still hold the note as it was before Notes deleted it, so read
        // the note, its folder and its attachments again before deciding anything.
        refreshForRecover(note, m);
        requireUnchanged(note, args, m);
        if (isLocked(note)) fail(@"note_locked", @"That note is password protected, so it cannot be recovered here. Recover it in the Notes app.");
        if (boolVal(note, @"markedForDeletion")) fail(@"note_deleted", @"That note is deleted for good and cannot be recovered.");
        if (!noteIsInTrash(note)) fail(@"not_in_recently_deleted", @"That note is not in Recently Deleted. Use notes_move to move it.");
        NSString *account = accountName(note);
        id folder = nil;
        if ([args[@"folderID"] isKindOfClass:[NSString class]]) {
            folder = findFolderByID(m, args[@"folderID"]);
        } else if ([args[@"folder"] isKindOfClass:[NSString class]]) {
            folder = findFolder(m, args[@"folder"], args[@"account"] ?: account);
        } else {
            folder = send0(safeValue(note, @"account"), SEL_(defaultFolder));
            if (!folder) fail(@"folder_not_found", @"The note's account has no default folder. Pass folder.");
        }
        if (([folder respondsToSelector:SEL_(isTrashFolder)] && sendB0(folder, SEL_(isTrashFolder))) || boolVal(folder, @"markedForDeletion")) {
            fail(@"invalid_folder", @"Choose a folder that is not Recently Deleted.");
        }
        if (![[accountName(folder) lowercaseString] isEqualToString:[account lowercaseString]]) {
            fail(@"cross_account", [NSString stringWithFormat:@"The note is in the %@ account and that folder is in %@. Recover it into a folder of its own account, then move it.", account, accountName(folder)]);
        }
        NSString *title = strVal(note, @"title") ?: @"";
        NSManagedObjectID *folderID = [folder objectID];
        need(note, SEL_(setFolder:));
        ((V1)objc_msgSend)(note, SEL_(setFolder:), folder);
        markChanged(note, @"Recovered note");
        NSUInteger cleared = unmarkAttachments(note, m);
        saveContext(m);
        NSDictionary *back = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
            id now = safeValue(fn, @"folder");
            return @{ @"inTrash" : YN(noteIsInTrash(fn)), @"inFolder" : YN([[now objectID] isEqual:folderID]), @"folder" : nn(folderPath(now)), @"marked" : @(markedAttachmentCount(fn, f)) };
        });
        BOOL ok = ![back[@"inTrash"] boolValue] && [back[@"inFolder"] boolValue] && [back[@"marked"] unsignedIntegerValue] == 0;
        return writeResult(@{ @"id" : nn(noteURI(note)), @"title" : title, @"folder" : back[@"folder"], @"account" : account, @"attachmentMarksCleared" : @(cleared) }, ok, @"The note did not read back in the folder with its attachments unmarked.");
    });
}

/// Clears the mark on a note's attachments again, for a note that was recovered a moment ago.
static NSDictionary *actionUnmarkAttachments(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        // Notes may have marked rows in its own process since this context last read them.
        reloadNoteInContext(note, m);
        NSTimeInterval previousStaleness = m.stalenessInterval;
        m.stalenessInterval = 0;
        @try {
            for (id attachment in allAttachmentsOf(note, m)) [m refreshObject:attachment mergeChanges:NO];
        } @finally {
            m.stalenessInterval = previousStaleness;
        }
        NSUInteger cleared = unmarkAttachments(note, m);
        if (cleared > 0) saveContext(m);
        NSUInteger left = [readFresh(note, ^id(id fn, NSManagedObjectContext *f) { return @(markedAttachmentCount(fn, f)); }) unsignedIntegerValue];
        return writeResult(@{ @"id" : nn(noteURI(note)), @"attachmentMarksCleared" : @(cleared) }, left == 0, @"An attachment is still marked for deletion.");
    });
}

static id newTodoStyle(BOOL done, NSString **uuidOut) {
    Class sc = cls(@"ICTTParagraphStyle");
    id style = sendRetained0(send0(sc, SEL_(defaultParagraphStyle)), SEL_(mutableCopy));
    need(style, SEL_(setStyle:));
    ((VU)objc_msgSend)(style, SEL_(setStyle:), kStyleChecklist);
    Class tc = cls(@"ICTTTodo");
    NSUUID *uuid = [NSUUID UUID];
    id todo = allocInit1B(tc, SEL_(initWithIdentifier:done:), uuid, done);
    if (!todo) fail(@"notes_private_changed", @"ICTTTodo could not be created.");
    need(style, SEL_(setTodo:));
    ((V1)objc_msgSend)(style, SEL_(setTodo:), todo);
    if (uuidOut) *uuidOut = uuid.UUIDString;
    return style;
}

/// Replaces text in a note through Notes' own edit. Defined with the edit machinery below.
static void replaceInNote(id note, NSRange range, NSAttributedString *with);

/// A paragraph's own style, read terminator-first: a paragraph that starts with a chip carries
/// no style on its first character, so the style on its line feed (or then its first styled
/// character) is the paragraph's.
static id paragraphStyleForParagraph(NSAttributedString *body, NSRange paragraphRange, NSRange enclosingRange) {
    NSUInteger terminator = NSMaxRange(paragraphRange);
    if (terminator < NSMaxRange(enclosingRange) && terminator < body.length) {
        id style = [body attribute:paragraphStyleKey() atIndex:terminator effectiveRange:nil];
        if (style) return style;
    }
    NSRange scan = NSIntersectionRange(enclosingRange, NSMakeRange(0, body.length));
    if (!scan.length) return nil;
    __block id found = nil;
    [body enumerateAttribute:paragraphStyleKey() inRange:scan options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (value) { found = value; *stop = YES; }
    }];
    return found;
}

static NSUInteger paragraphStyleValueOf(id style) {
    if (!style) return kStyleBody;
    return [style respondsToSelector:SEL_(style)] ? ((U0)objc_msgSend)(style, SEL_(style)) : kStyleBody;
}

/// Whole checklist paragraphs, terminator included, by the style on their terminator.
static NSArray *checklistParagraphRanges(NSAttributedString *body) {
    NSMutableArray *ranges = [NSMutableArray array];
    if (!body.length) return ranges;
    [body.string enumerateSubstringsInRange:NSMakeRange(0, body.length)
                                     options:NSStringEnumerationByParagraphs
                                  usingBlock:^(NSString *substring, NSRange paragraphRange, NSRange enclosingRange, BOOL *stop) {
        if (paragraphStyleValueOf(paragraphStyleForParagraph(body, paragraphRange, enclosingRange)) == kStyleChecklist) {
            [ranges addObject:[NSValue valueWithRange:enclosingRange]];
        }
    }];
    return ranges;
}

static NSDictionary *actionChecklistAdd(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        requireUnchanged(note, args, m);
        requireEditable(note);
        requireFolder(note, args[@"folderIdentifier"]);
        NSArray *items = args[@"items"];
        NSString *key = paragraphStyleKey();
        NSAttributedString *body = bodyOf(note);
        NSArray *beforeBlocks = blocksOf(note, 5000);
        BOOL replace = [args[@"replace"] boolValue];
        NSArray *existingRanges = replace ? checklistParagraphRanges(body) : @[];
        NSMutableArray *added = [NSMutableArray array];
        NSUInteger linksAdded = 0;
        if (replace && existingRanges.count) {
            // Replace removes every checklist paragraph whole, terminator included, and puts the
            // new list where the first one was, so other content keeps its place. An item holding
            // a tag, mention, link, or attachment is refused: deleting its glyph would leave the
            // record behind.
            NSString *text = body.string;
            NSMutableIndexSet *removal = [NSMutableIndexSet indexSet];
            for (NSValue *value in existingRanges) {
                NSRange range = value.rangeValue;
                if (range.length && [text rangeOfString:@"￼" options:NSLiteralSearch range:range].location != NSNotFound) {
                    fail(@"unsupported_note", @"Checklist replace cannot remove items that hold tags, mentions, links, or attachments; remove those first or append instead");
                }
                [removal addIndexesInRange:range];
            }
            // An unterminated item ends the note. Take the break before its run too, or the
            // paragraph above would keep an empty line after it.
            if (removal.count && removal.lastIndex + 1 == text.length && [text characterAtIndex:removal.lastIndex] != '\n') {
                __block NSUInteger runStart = removal.lastIndex;
                [removal enumerateRangesWithOptions:NSEnumerationReverse usingBlock:^(NSRange range, BOOL *stop) {
                    runStart = range.location;
                    *stop = YES;
                }];
                if (runStart > 0 && [text characterAtIndex:runStart - 1] == '\n') [removal addIndex:runStart - 1];
            }
            NSMutableArray *deletions = [NSMutableArray array];
            [removal enumerateRangesUsingBlock:^(NSRange range, BOOL *stop) { [deletions addObject:[NSValue valueWithRange:range]]; }];
            NSAttributedString *empty = [[NSAttributedString alloc] initWithString:@""];
            for (NSValue *value in [deletions reverseObjectEnumerator]) replaceInNote(note, value.rangeValue, empty);
            NSAttributedString *now = bodyOf(note);
            NSUInteger insertIndex = MIN(removal.firstIndex, now.length);
            BOOL closeLast = insertIndex < now.length;
            NSMutableAttributedString *insertion = [NSMutableAttributedString new];
            if (insertIndex > 0 && insertIndex <= now.length && [now.string characterAtIndex:insertIndex - 1] != '\n') {
                NSRange before = [now.string paragraphRangeForRange:NSMakeRange(insertIndex - 1, 0)];
                id style = paragraphStyleForParagraph(now, before, before);
                [insertion appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:style ? @{ key : style } : @{}]];
            }
            for (NSUInteger i = 0; i < items.count; i++) {
                NSString *uuid = nil;
                id style = newTodoStyle([args[@"done"] boolValue], &uuid);
                NSString *itemText = items[i];
                if (i + 1 < items.count || closeLast) itemText = [itemText stringByAppendingString:@"\n"];
                NSUInteger n = 0;
                [insertion appendAttributedString:linkedFor(args, [[NSAttributedString alloc] initWithString:itemText attributes:@{ key : style }], &n)];
                linksAdded += n;
                [added addObject:items[i]];
            }
            replaceInNote(note, NSMakeRange(insertIndex, 0), insertion);
            saveContext(m);
            NSDictionary *res = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
                NSArray *blocks = blocksOf(fn, 5000);
                NSArray *cl = [IMCPNotesRules checklistItemsFromBlocks:blocks];
                BOOL ok = cl.count == added.count;
                for (NSUInteger i = 0; ok && i < added.count; i++) {
                    ok = [cl[i][@"text"] isEqualToString:added[i]] && [cl[i][@"done"] boolValue] == [args[@"done"] boolValue];
                }
                // Everything that was not a checklist item is still there, in order.
                NSMutableArray *keptBefore = [NSMutableArray array], *keptAfter = [NSMutableArray array];
                for (NSDictionary *b in beforeBlocks) if (![b[@"style"] isEqualToString:@"checklist"]) [keptBefore addObject:b[@"text"] ?: @""];
                for (NSDictionary *b in blocks) if (![b[@"style"] isEqualToString:@"checklist"]) [keptAfter addObject:b[@"text"] ?: @""];
                ok = ok && [keptBefore isEqualToArray:keptAfter];
                return @{ @"ok" : @(ok), @"items" : cl };
            });
            return writeResult(@{ @"id" : nn(noteURI(note)), @"added" : added, @"linksAdded" : @(linksAdded), @"checklist" : res[@"items"], @"replaced" : @YES, @"removedItemCount" : @(existingRanges.count) }, [res[@"ok"] boolValue], @"The replaced checklist items did not read back as expected, or other paragraphs changed.");
        }
        NSMutableAttributedString *add = [NSMutableAttributedString new];
        NSAttributedString *sep = separatorFor(body);
        if (sep) [add appendAttributedString:sep];
        for (NSUInteger i = 0; i < items.count; i++) {
            NSString *uuid = nil;
            id style = newTodoStyle([args[@"done"] boolValue], &uuid);
            NSString *text = items[i];
            if (i + 1 < items.count) text = [text stringByAppendingString:@"\n"];
            NSUInteger n = 0;
            [add appendAttributedString:linkedFor(args, [[NSAttributedString alloc] initWithString:text attributes:@{ key : style }], &n)];
            linksAdded += n;
            [added addObject:items[i]];
        }
        appendTo(note, add);
        saveContext(m);
        NSDictionary *res = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
            NSArray *blocks = blocksOf(fn, 5000);
            NSArray *cl = [IMCPNotesRules checklistItemsFromBlocks:blocks], *clBefore = [IMCPNotesRules checklistItemsFromBlocks:beforeBlocks];
            BOOL ok = cl.count == clBefore.count + added.count;
            for (NSUInteger i = 0; ok && i < added.count; i++) ok = [cl[clBefore.count + i][@"text"] isEqualToString:added[i]];
            // The paragraphs that existed before keep their styles.
            for (NSUInteger i = 0; ok && i < beforeBlocks.count && i < blocks.count; i++) {
                if (![blocks[i][@"style"] isEqualToString:beforeBlocks[i][@"style"]]) ok = NO;
            }
            return @{ @"ok" : @(ok), @"items" : cl };
        });
        return writeResult(@{ @"id" : nn(noteURI(note)), @"added" : added, @"linksAdded" : @(linksAdded), @"checklist" : res[@"items"] }, [res[@"ok"] boolValue], @"The new checklist items, or the styles of the existing paragraphs, did not read back as expected.");
    });
}

static NSDictionary *actionChecklistSet(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        requireUnchanged(note, args, m);
        requireEditable(note);
        requireFolder(note, args[@"folderIdentifier"]);
        BOOL done = [args[@"done"] boolValue];
        NSAttributedString *body = bodyOf(note);
        NSString *s = body.string;
        NSArray *cl = [IMCPNotesRules checklistItemsFromBlocks:blocksOf(note, 5000)];
        NSDictionary *target = nil;
        if (args[@"index"]) {
            NSInteger n = [args[@"index"] integerValue];
            if (n < 0 || n >= (NSInteger)cl.count) fail(@"invalid_index", [NSString stringWithFormat:@"The note has %lu checklist items; index is zero based.", (unsigned long)cl.count]);
            target = cl[n];
        } else {
            NSMutableArray *hits = [NSMutableArray array];
            for (NSDictionary *b in cl) if ([[b[@"text"] lowercaseString] isEqualToString:[args[@"text"] lowercaseString]]) [hits addObject:b];
            if (hits.count == 0) fail(@"item_not_found", @"No checklist item has that text.");
            if (hits.count > 1) fail(@"item_ambiguous", @"More than one checklist item has that text. Use index.");
            target = hits[0];
        }
        if ([target[@"done"] boolValue] != done) {
            // Find the paragraph range of the target block.
            NSUInteger pos = 0, idx = 0, start = 0, end = 0, contentsEnd = 0;
            while (YES) {
                [s getParagraphStart:&start end:&end contentsEnd:&contentsEnd forRange:NSMakeRange(pos, 0)];
                if (idx == [target[@"paragraph"] unsignedIntegerValue]) break;
                idx++;
                if (end >= s.length) fail(@"item_not_found", @"The checklist item moved.");
                pos = end;
            }
            NSRange range = NSMakeRange(start, contentsEnd - start);
            id old = [body attribute:paragraphStyleKey() atIndex:start effectiveRange:nil];
            id oldTodo = safeValue(old, @"todo");
            NSUUID *uuid = [safeValue(oldTodo, @"uuid") isKindOfClass:[NSUUID class]] ? safeValue(oldTodo, @"uuid") : [NSUUID UUID];
            id style = sendRetained0(old, SEL_(mutableCopy));
            Class tc = cls(@"ICTTTodo");
            id todo = allocInit1B(tc, SEL_(initWithIdentifier:done:), uuid, done);
            need(style, SEL_(setTodo:));
            ((V1)objc_msgSend)(style, SEL_(setTodo:), todo);
            NSMutableAttributedString *replacement = [[body attributedSubstringFromRange:range] mutableCopy];
            [replacement addAttribute:paragraphStyleKey() value:style range:NSMakeRange(0, replacement.length)];
            SEL sel = SEL_(replaceCharactersInRange:withAttributedString:options:error:);
            need(note, sel);
            NSError *e = nil;
            if (!((BReplace)objc_msgSend)(note, sel, range, replacement, 0, &e)) fail(@"edit_failed", [@"Notes refused the edit: " stringByAppendingString:errText(e)]);
            saveContext(m);
        }
        NSDictionary *item = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
            NSArray *now = [IMCPNotesRules checklistItemsFromBlocks:blocksOf(fn, 5000)];
            NSUInteger i = [target[@"index"] unsignedIntegerValue];
            return i < now.count ? now[i] : @{};
        });
        return writeResult(@{ @"id" : nn(noteURI(note)), @"item" : item, @"changed" : YN([target[@"done"] boolValue] != done) }, item[@"done"] && [item[@"done"] boolValue] == done && [item[@"text"] isEqualToString:target[@"text"]], @"The item did not read back with the requested state.");
    });
}

static NSDictionary *actionTableCreate(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        requireUnchanged(note, args, m);
        requireEditable(note);
        requireFolder(note, args[@"folderIdentifier"]);
        NSArray *rows = args[@"rows"];
        NSMutableArray *lines = [NSMutableArray array];
        for (NSArray *r in rows) [lines addObject:[r componentsJoinedByString:@"\t"]];
        NSArray *tablesBefore = [bodyObjects(note, m, NO) filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"kind == 'table'"]];
        SEL add = SEL_(addTableAttachmentWithText:);
        need(note, add);
        NSUInteger linksAdded = 0;
        id att = ((F1)objc_msgSend)(note, add, linkedFor(args, [[NSAttributedString alloc] initWithString:[lines componentsJoinedByString:@"\n"]], &linksAdded));
        if (!att) fail(@"table_failed", @"Notes would not create the table.");
        // The attachment row exists but the body has no marker for it yet; place it at the end.
        NSString *ident = strVal(att, @"identifier");
        Class tt = cls(@"ICTTAttachment");
        id marker = allocInit0(tt, SEL_(init));
        need(marker, SEL_(setAttachmentIdentifier:));
        need(marker, SEL_(setAttachmentUTI:));
        ((V1)objc_msgSend)(marker, SEL_(setAttachmentIdentifier:), ident);
        ((V1)objc_msgSend)(marker, SEL_(setAttachmentUTI:), @"com.apple.notes.table");
        NSMutableAttributedString *addText = [NSMutableAttributedString new];
        NSAttributedString *sep = separatorFor(bodyOf(note));
        if (sep) [addText appendAttributedString:sep];
        [addText appendAttributedString:[[NSAttributedString alloc] initWithString:@"￼" attributes:@{ NSAttachmentAttributeName : marker }]];
        appendTo(note, addText);
        markChanged(att, @"Created table");
        markChanged(note, @"Created table");
        saveContext(m);
        NSDictionary *res = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
            NSArray *tables = [bodyObjects(fn, f, YES) filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"kind == 'table'"]];
            NSDictionary *last = tables.lastObject;
            BOOL ok = tables.count == tablesBefore.count + 1 && [last[@"rows"] isEqual:rows];
            return @{ @"ok" : @(ok), @"table" : nn(last), @"count" : @(tables.count) };
        });
        return writeResult(@{ @"id" : nn(noteURI(note)), @"table" : res[@"table"], @"tableCount" : res[@"count"], @"linksAdded" : @(linksAdded) }, [res[@"ok"] boolValue], @"The table did not read back with the same cells.");
    });
}

/// A paragraph as its matching reads it: attachment glyphs gone, ends trimmed.
static NSString *normalizedParagraphTextForMatch(NSString *text) {
    if (![text isKindOfClass:[NSString class]]) return @"";
    NSString *stripped = [text stringByReplacingOccurrencesOfString:@"￼" withString:@""];
    return [stripped stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/// One paragraph as it displays: each inline token glyph becomes the text it shows (a tag, a
/// chip's stored text or its target's title), every other glyph drops, then it is normalized.
static NSString *displayedParagraphTextForMatch(id note, NSAttributedString *body, NSRange paragraphRange, NSManagedObjectContext *moc) {
    NSString *string = body.string;
    NSMutableString *text = [NSMutableString string];
    __block NSUInteger cursor = paragraphRange.location;
    [body enumerateAttribute:NSAttachmentAttributeName inRange:paragraphRange options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (!value) return;
        for (NSUInteger index = range.location; index < NSMaxRange(range); index++) {
            if ([string characterAtIndex:index] != 0xFFFC) continue;
            [text appendString:[string substringWithRange:NSMakeRange(cursor, index - cursor)]];
            NSString *uti = attachmentUTI(value) ?: @"";
            if (isLinkUTI(uti) || isHashtagUTI(uti)) {
                id model = modelInlineAttachment(value, note, moc);
                NSString *alt = model ? (strVal(model, @"altText") ?: @"") : @"";
                if (!alt.length) alt = inlineAlt(value);
                if (!alt.length && model) {
                    id linked = safeValue(model, @"linkedNote");
                    if (linked) alt = strVal(linked, @"title") ?: @"";
                }
                [text appendString:alt];
            }
            cursor = index + 1;
        }
    }];
    [text appendString:[string substringWithRange:NSMakeRange(cursor, NSMaxRange(paragraphRange) - cursor)]];
    return normalizedParagraphTextForMatch(text);
}

/// The range of the one paragraph `match` names by its visible text, as
/// `insertAfterMatchingParagraph` finds it: normalized whole-paragraph equality, or the
/// displayed text of a paragraph holding an attachment glyph. No match, or several, refuses.
/// Shared by the writing call and the dry run, so a preview resolves exactly as an apply does.
static NSRange resolveAfterMatchingParagraph(id note, NSString *match) {
    NSAttributedString *body = bodyOf(note);
    if (!body.length || !match.length) fail(@"invalid_request", @"note and afterMatch are required");
    NSManagedObjectContext *moc = [(NSManagedObject *)note managedObjectContext];
    NSString *s = body.string;
    NSString *wanted = normalizedParagraphTextForMatch(match);
    __block NSRange found = NSMakeRange(NSNotFound, 0);
    __block NSUInteger matches = 0;
    NSUInteger pos = 0;
    while (pos < s.length) {
        NSUInteger start, end, contentsEnd;
        [s getParagraphStart:&start end:&end contentsEnd:&contentsEnd forRange:NSMakeRange(pos, 0)];
        NSRange paragraph = NSMakeRange(start, contentsEnd - start);
        BOOL holdsGlyph = paragraph.length && [s rangeOfString:@"￼" options:NSLiteralSearch range:paragraph].location != NSNotFound;
        if ([normalizedParagraphTextForMatch([s substringWithRange:paragraph]) isEqualToString:wanted]
            || (holdsGlyph && [displayedParagraphTextForMatch(note, body, paragraph, moc) isEqualToString:wanted])) {
            found = paragraph;
            matches++;
        }
        if (end >= s.length) break;
        pos = end;
    }
    if (matches == 0) fail(@"paragraph_not_found", @"No visible paragraph exactly matches afterMatch");
    if (matches > 1) fail(@"ambiguous_paragraph", @"More than one visible paragraph exactly matches afterMatch");
    return found;
}

/// Puts `insertion` right after the one paragraph that `match` names by its visible text, taking
/// that paragraph's style, as the engine's after-match link does. No match, or several, refuses.
static void insertAfterMatchingParagraph(id note, NSAttributedString *insertion, NSString *match) {
    NSAttributedString *body = bodyOf(note);
    if (!body.length || !insertion.length || !match.length) fail(@"invalid_request", @"note, insertion, and afterMatch are required");
    NSRange found = resolveAfterMatchingParagraph(note, match);
    NSMutableAttributedString *styled = [insertion mutableCopy];
    if (found.length && found.location < body.length) {
        id style = [body attribute:paragraphStyleKey() atIndex:found.location effectiveRange:nil];
        if (style) [styled addAttribute:paragraphStyleKey() value:style range:NSMakeRange(0, styled.length)];
    }
    replaceInNote(note, NSMakeRange(NSMaxRange(found), 0), styled);
}

static NSDictionary *actionLinkInsert(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        id target = findNote(args[@"target"]);
        requireUnchanged(note, args, m);
        reloadNoteInContext(target, m);
        requireEditable(note);
        requireFolder(note, args[@"folderIdentifier"]);
        if (isLocked(target)) fail(@"note_locked", @"A password protected note cannot be linked.");
        if ([note objectID] == [target objectID] || [noteURI(note) isEqualToString:noteURI(target)]) fail(@"invalid_target", @"A note cannot link to itself.");
        if ([args[@"dryRun"] boolValue]) {
            // A preview: the checks above and the after-match resolution, without creating
            // the link attachment or writing anything.
            NSString *dryAfterMatch = [args[@"afterMatch"] isKindOfClass:[NSString class]] ? args[@"afterMatch"] : nil;
            if (dryAfterMatch.length) (void)resolveAfterMatchingParagraph(note, dryAfterMatch);
            return @{ @"id" : nn(noteURI(note)), @"targetUrl" : nn(deepLink(target)), @"placement" : dryAfterMatch.length ? @"afterMatch" : @"end", @"afterMatch" : dryAfterMatch.length ? dryAfterMatch : (id)[NSNull null], @"dryRun" : @YES };
        }
        Class ia = cls(@"ICInlineAttachment");
        id inlineAtt = nil;
        SEL s3 = SEL_(newLinkAttachmentToNote:fromNote:parentAttachment:);
        if ([ia respondsToSelector:s3]) {
            inlineAtt = sendRetained3(ia, s3, target, note, nil);
        } else {
            SEL s4 = SEL_(newLinkAttachmentWithIdentifier:toNote:fromNote:parentAttachment:);
            inlineAtt = sendRetained4(ia, s4, [[NSUUID UUID] UUIDString], target, note, nil);
        }
        if (!inlineAtt) fail(@"link_failed", @"Notes would not create the link.");
        NSString *label = args[@"label"];
        if (label.length && [inlineAtt respondsToSelector:SEL_(setAltText:)]) ((V1)objc_msgSend)(inlineAtt, SEL_(setAltText:), label);
        id textAtt = send1(cls(@"ICInlineTextAttachment"), SEL_(textAttachmentWithAttachment:), inlineAtt);
        if (![textAtt isKindOfClass:[NSTextAttachment class]]) fail(@"notes_private_changed", @"NotesShared no longer gives an NSTextAttachment for a note link.");
        NSString *afterMatch = [args[@"afterMatch"] isKindOfClass:[NSString class]] ? args[@"afterMatch"] : nil;
        NSMutableAttributedString *add = [NSMutableAttributedString new];
        [add appendAttributedString:[NSAttributedString attributedStringWithAttachment:textAtt]];
        if (afterMatch.length) {
            insertAfterMatchingParagraph(note, add, afterMatch);
        } else {
            NSAttributedString *sep = separatorFor(bodyOf(note));
            NSMutableAttributedString *payload = [NSMutableAttributedString new];
            if (sep) [payload appendAttributedString:sep];
            [payload appendAttributedString:add];
            appendTo(note, payload);
        }
        markChanged(inlineAtt, @"Inserted note link");
        markChanged(note, @"Inserted note link");
        saveContext(m);
        NSString *targetURI = noteURI(target);
        NSDictionary *res = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
            NSArray *links = [bodyObjects(fn, f, NO) filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"kind == 'note_link'"]];
            NSDictionary *hit = nil;
            for (NSDictionary *l in links) if ([l[@"targetId"] isEqualToString:targetURI]) hit = l;
            return @{ @"ok" : @(hit != nil), @"link" : nn(hit) };
        });
        return writeResult(@{ @"id" : nn(noteURI(note)), @"link" : res[@"link"], @"targetUrl" : nn(deepLink(target)), @"placement" : afterMatch.length ? @"afterMatch" : @"end", @"afterMatch" : afterMatch.length ? afterMatch : (id)[NSNull null] }, [res[@"ok"] boolValue], @"The link to the other note did not read back.");
    });
}

static NSArray *attachmentIdentifiers(NSAttributedString *body);

static NSData *dataFromBase64(id text) {
    return [text isKindOfClass:[NSString class]] && [text length] ? [[NSData alloc] initWithBase64EncodedString:text options:0] : nil;
}

/// Adds a web address to a note, on its own paragraph at the end, or right after the paragraph
/// `afterMatch` names. With the link preview that the app fetched (`cardMetadata`), it is a link
/// card, the object Notes makes when a link is pasted. Without one, it is a line of text that
/// carries a link. The reply says which (`kind`) and where it went (`placement`).
static NSDictionary *actionLinkURL(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        requireUnchanged(note, args, m);
        requireEditable(note);
        requireFolder(note, args[@"folderIdentifier"]);
        NSURL *url = [args[@"url"] isKindOfClass:[NSString class]] ? [NSURL URLWithString:args[@"url"]] : nil;
        NSString *scheme = url.scheme.lowercaseString;
        if (!url || url.host.length == 0 || !([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"])) fail(@"invalid_url", @"A link needs an http or https address.");
        NSData *metadata = dataFromBase64(args[@"cardMetadata"]);
        BOOL card = [args[@"card"] boolValue] && metadata.length > 0;
        NSString *afterMatch = [args[@"afterMatch"] isKindOfClass:[NSString class]] ? args[@"afterMatch"] : nil;
        if ([args[@"dryRun"] boolValue]) {
            // A preview: the checks above and the after-match resolution, without creating
            // the link (or its card attachment) or writing anything.
            if (afterMatch.length) (void)resolveAfterMatchingParagraph(note, afterMatch);
            return @{ @"id" : nn(noteURI(note)), @"url" : nn(url.absoluteString), @"kind" : [args[@"card"] boolValue] ? @"card" : @"link", @"placement" : afterMatch.length ? @"afterMatch" : @"end", @"afterMatch" : afterMatch.length ? afterMatch : (id)[NSNull null], @"dryRun" : @YES };
        }
        NSMutableAttributedString *add = [NSMutableAttributedString new];
        if (!afterMatch.length) {
            NSAttributedString *sep = separatorFor(bodyOf(note));
            if (sep) [add appendAttributedString:sep];
        }
        NSString *ident = nil;
        if (card) {
            SEL create = SEL_(addURLAttachmentWithURL:);
            need(note, create);
            id att = ((F1)objc_msgSend)(note, create, url);
            if (!att) fail(@"link_failed", @"Notes would not create the link card.");
            ident = strVal(att, @"identifier");
            if (!ident.length) fail(@"notes_private_changed", @"Notes gave the link card no identifier.");
            NSString *title = [args[@"cardTitle"] isKindOfClass:[NSString class]] ? args[@"cardTitle"] : nil;
            NSString *summary = [args[@"cardSummary"] isKindOfClass:[NSString class]] ? args[@"cardSummary"] : nil;
            if (title.length && [att respondsToSelector:SEL_(setTitle:)]) ((V1)objc_msgSend)(att, SEL_(setTitle:), title);
            if (summary.length && [att respondsToSelector:SEL_(setSummary:)]) ((V1)objc_msgSend)(att, SEL_(setSummary:), summary);
            need(att, SEL_(setLinkPresentationArchivedMetadata:));
            ((V1)objc_msgSend)(att, SEL_(setLinkPresentationArchivedMetadata:), metadata);
            // iPhone draws the card's picture from a separate preview image, not from the archived metadata.
            NSData *png = dataFromBase64(args[@"cardImage"]);
            double w = [args[@"cardImageWidth"] doubleValue], h = [args[@"cardImageHeight"] doubleValue];
            SEL preview = SEL_(updateAttachmentPreviewImageWithImageData:size:scale:appearanceType:scaleWhenDrawing:metadata:sendNotification:);
            if (png.length && w >= 1 && h >= 1 && [att respondsToSelector:preview]) {
                @try {
                    id image = ((id (*)(id, SEL, id, CGSize, double, unsigned long long, BOOL, id, BOOL))objc_msgSend)(att, preview, png, CGSizeMake(w, h), 1.0, 0ULL, YES, nil, NO);
                    markChanged(image, @"link card preview");
                } @catch (NSException *e) {}
            }
            markChanged(att, @"link card");
            NSString *uti = strVal(att, @"typeUTI");
            Class tt = cls(@"ICTTAttachment");
            id marker = allocInit0(tt, SEL_(init));
            need(marker, SEL_(setAttachmentIdentifier:));
            need(marker, SEL_(setAttachmentUTI:));
            ((V1)objc_msgSend)(marker, SEL_(setAttachmentIdentifier:), ident);
            ((V1)objc_msgSend)(marker, SEL_(setAttachmentUTI:), uti.length ? uti : @"public.url");
            [add appendAttributedString:[[NSAttributedString alloc] initWithString:@"￼" attributes:@{ NSAttachmentAttributeName : marker }]];
        } else {
            NSString *label = [args[@"label"] isKindOfClass:[NSString class]] && [args[@"label"] length] ? args[@"label"] : url.absoluteString;
            [add appendAttributedString:[[NSAttributedString alloc] initWithString:label attributes:@{ NSLinkAttributeName : url }]];
        }
        if (afterMatch.length) {
            insertAfterMatchingParagraph(note, add, afterMatch);
        } else {
            appendTo(note, add);
        }
        markChanged(note, card ? @"Inserted link card" : @"Inserted link");
        saveContext(m);
        NSString *wanted = url.absoluteString;
        BOOL verified = [readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
            NSAttributedString *now = bodyOf(fn);
            if (card) return @([attachmentIdentifiers(now) containsObject:ident]);
            __block BOOL hit = NO;
            [now enumerateAttribute:NSLinkAttributeName inRange:NSMakeRange(0, now.length) options:0 usingBlock:^(id v, NSRange r, BOOL *stop) {
                if (v && [[v description] isEqualToString:wanted]) hit = YES;
            }];
            return @(hit);
        }) boolValue];
        return writeResult(@{ @"id" : nn(noteURI(note)), @"url" : wanted, @"kind" : card ? @"card" : @"link", @"placement" : afterMatch.length ? @"afterMatch" : @"end", @"afterMatch" : afterMatch.length ? afterMatch : (id)[NSNull null] }, verified, card ? @"The link card did not read back." : @"The link did not read back.");
    });
}

/// A fresh Body paragraph style, as a section-link chip carries.
static id newBodyParagraphStyle(void) {
    Class sc = cls(@"ICTTParagraphStyle");
    id style = sendRetained0(send0(sc, SEL_(defaultParagraphStyle)), SEL_(mutableCopy));
    need(style, SEL_(setStyle:));
    ((VU)objc_msgSend)(style, SEL_(setStyle:), kStyleBody);
    return style;
}

/// Whether a link token names a section: an applenotes address with a paragraphID that is a UUID.
static BOOL tokenIdentifiesSectionLink(NSString *token) {
    if (![token isKindOfClass:[NSString class]] || !token.length ||
        ![[token lowercaseString] hasPrefix:@"applenotes:"]) return NO;
    NSURLComponents *components = [NSURLComponents componentsWithString:token];
    for (NSURLQueryItem *item in components.queryItems ?: @[]) {
        if ([item.name isEqualToString:@"paragraphID"] &&
            [[NSUUID alloc] initWithUUIDString:item.value ?: @""] != nil) return YES;
    }
    return NO;
}

/// The inline attachment behind a section-link glyph at `index`, or nil when there is none there.
static id sectionLinkModelAtIndex(NSAttributedString *body, NSUInteger index, id note, NSManagedObjectContext *moc) {
    if (index >= body.length) return nil;
    id att = [body attribute:NSAttachmentAttributeName atIndex:index effectiveRange:nil];
    if (!att || !isLinkUTI(attachmentUTI(att) ?: @"")) return nil;
    id model = modelInlineAttachment(att, note, moc);
    return tokenIdentifiesSectionLink(strVal(model, @"tokenContentIdentifier")) ? model : nil;
}

static NSUInteger indexAfterTitleLine(NSAttributedString *body) {
    NSString *text = body.string ?: @"";
    NSRange nl = [text rangeOfString:@"\n"];
    return nl.location == NSNotFound ? text.length : nl.location + 1;
}

/// Where a chip below the title goes: after the title line, past any section-link chips there.
static NSUInteger indexAfterTitleAndLeadingSectionLinks(NSAttributedString *body, id note, NSManagedObjectContext *moc) {
    NSString *text = body.string ?: @"";
    NSUInteger index = indexAfterTitleLine(body);
    while (index < body.length && sectionLinkModelAtIndex(body, index, note, moc)) {
        index++;
        if (index < body.length && [text characterAtIndex:index] == '\n') index++;
    }
    return index;
}

/// The glyph ranges of the note's section-link chips, merged, and their inline attachments. A
/// chip alone on its line takes the line feed with it; a chip inside prose takes only itself.
static NSDictionary *sectionLinkDeletions(NSAttributedString *body, id note, NSManagedObjectContext *moc) {
    NSMutableArray *entries = [NSMutableArray array];
    [body enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, body.length) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (!value || !isLinkUTI(attachmentUTI(value) ?: @"")) return;
        id model = modelInlineAttachment(value, note, moc);
        if (!tokenIdentifiesSectionLink(strVal(model, @"tokenContentIdentifier"))) return;
        NSUInteger start = range.location, length = range.length;
        NSString *text = body.string;
        BOOL beginsLine = range.location == 0 || [text characterAtIndex:range.location - 1] == '\n';
        BOOL endsLine = NSMaxRange(range) == text.length || [text characterAtIndex:NSMaxRange(range)] == '\n';
        if (beginsLine && endsLine) {
            if (NSMaxRange(range) < text.length) length += 1;
            else if (range.location > 0) { start -= 1; length += 1; }
        }
        [entries addObject:@{ @"range" : [NSValue valueWithRange:NSMakeRange(start, length)], @"model" : model ?: [NSNull null] }];
    }];
    NSMutableArray *merged = [NSMutableArray array];
    NSMutableArray *models = [NSMutableArray array];
    for (NSDictionary *entry in entries) {
        id model = entry[@"model"];
        if (model != [NSNull null] && ![models containsObject:model]) [models addObject:model];
        NSRange next = [entry[@"range"] rangeValue];
        if (next.location == NSNotFound || next.length == 0) continue;
        NSUInteger count = merged.count;
        if (!count) { [merged addObject:[NSValue valueWithRange:next]]; continue; }
        NSRange last = [merged[count - 1] rangeValue];
        if (next.location <= NSMaxRange(last)) {
            NSUInteger end = MAX(NSMaxRange(last), NSMaxRange(next));
            merged[count - 1] = [NSValue valueWithRange:NSMakeRange(last.location, end - last.location)];
        } else {
            [merged addObject:[NSValue valueWithRange:next]];
        }
    }
    return @{ @"ranges" : merged, @"models" : models };
}

/// Paragraph identifiers a second, independent load of the note also reports: the ones Notes
/// actually stored. A style's fresh random UUID is in no file and would point at nothing.
static NSSet *storedParagraphIdentifiers(id note, NSString *key) {
    id result = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
        NSMutableSet *stored = [NSMutableSet set];
        for (NSDictionary *p in paragraphsOf(bodyOf(fn), key)) {
            for (NSString *ident in p[@"identifiers"]) [stored addObject:[ident uppercaseString]];
        }
        return stored;
    });
    return [result isKindOfClass:[NSSet class]] ? result : [NSSet set];
}

/// The target paragraph a section link names. A paragraph ID names any paragraph. A heading names
/// one heading or subheading: the one whose text equals it, ignoring case, else the one that
/// contains it; several candidates refuse. With neither, the first heading or subheading.
static NSRange findSectionParagraph(NSAttributedString *body, NSString *heading, NSString *paragraphId, NSString **sectionNameOut, NSRange *enclosingOut, NSRange *contentsOut) {
    NSString *wantHeading = nil;
    if (heading) {
        wantHeading = [[heading stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
        if (!wantHeading.length && !paragraphId.length) fail(@"invalid_request", @"heading must not be empty; omit it for the first heading");
    }
    NSUUID *wantUUID = nil;
    if (paragraphId.length) {
        wantUUID = [[NSUUID alloc] initWithUUIDString:paragraphId];
        if (!wantUUID) fail(@"invalid_request", @"paragraphId is not a valid UUID");
    }
    NSRange foundRange = NSMakeRange(NSNotFound, 0), foundContents = NSMakeRange(NSNotFound, 0);
    NSString *foundName = @"";
    NSMutableArray *exact = [NSMutableArray array], *containing = [NSMutableArray array];
    NSString *s = body.string;
    NSUInteger pos = 0;
    while (pos < s.length) {
        NSUInteger start, end, contentsEnd;
        [s getParagraphStart:&start end:&end contentsEnd:&contentsEnd forRange:NSMakeRange(pos, 0)];
        NSRange contents = NSMakeRange(start, contentsEnd - start);
        NSRange enclosing = NSMakeRange(start, end - start);
        NSString *text = normalizedParagraphTextForMatch([s substringWithRange:contents]);
        id style = paragraphStyleForParagraph(body, contents, enclosing);
        if (wantUUID) {
            NSString *ident = paragraphIdentifier(style);
            if (ident && [[[NSUUID alloc] initWithUUIDString:ident] isEqual:wantUUID]) {
                foundRange = enclosing;
                foundContents = contents;
                foundName = text;
                break;
            }
        } else {
            NSUInteger styleValue = paragraphStyleValueOf(style);
            BOOL isHeading = styleValue == kStyleHeading || styleValue == kStyleSubheading;
            if (isHeading && text.length) {
                NSDictionary *candidate = @{ @"range" : [NSValue valueWithRange:enclosing], @"contents" : [NSValue valueWithRange:contents], @"name" : text };
                if (!wantHeading.length) {
                    foundRange = enclosing;
                    foundContents = contents;
                    foundName = text;
                    break;
                }
                NSString *folded = [text lowercaseString];
                if ([folded isEqualToString:wantHeading]) [exact addObject:candidate];
                else if ([folded rangeOfString:wantHeading].location != NSNotFound) [containing addObject:candidate];
            }
        }
        if (end >= s.length) break;
        pos = end;
    }
    if (wantHeading.length && foundRange.location == NSNotFound) {
        NSArray *matches = exact.count ? exact : containing;
        if (matches.count > 1) fail(@"ambiguous_paragraph", [NSString stringWithFormat:@"heading '%@' matches %lu headings; use the exact heading text or a paragraph ID", heading, (unsigned long)matches.count]);
        if (matches.count == 1) {
            foundRange = [matches[0][@"range"] rangeValue];
            foundContents = [matches[0][@"contents"] rangeValue];
            foundName = matches[0][@"name"];
        }
    }
    if (foundRange.location == NSNotFound) return foundRange;
    if (sectionNameOut) *sectionNameOut = foundName ?: @"";
    if (enclosingOut) *enclosingOut = foundRange;
    if (contentsOut) *contentsOut = foundContents;
    return foundRange;
}

/// The paragraph at `enclosing` with `uuid` on every styled run, terminator included, and
/// nothing else changed. A paragraph with no styled run becomes Body with the UUID.
static NSAttributedString *paragraphWithStyleUUID(NSAttributedString *body, NSRange enclosing, NSUUID *uuid, NSString *key) {
    NSMutableAttributedString *replacement = [[body attributedSubstringFromRange:enclosing] mutableCopy];
    __block BOOL styled = NO;
    [body enumerateAttribute:key inRange:enclosing options:0 usingBlock:^(id style, NSRange r, BOOL *stop) {
        if (!style) return;
        styled = YES;
        id changed = sendRetained0(style, SEL_(mutableCopy));
        need(changed, SEL_(setUuid:));
        ((V1)objc_msgSend)(changed, SEL_(setUuid:), uuid);
        [replacement addAttribute:key value:changed range:NSMakeRange(r.location - enclosing.location, r.length)];
    }];
    if (!styled) {
        id style = newBodyParagraphStyle();
        need(style, SEL_(setUuid:));
        ((V1)objc_msgSend)(style, SEL_(setUuid:), uuid);
        [replacement addAttribute:key value:style range:NSMakeRange(0, replacement.length)];
    }
    return replacement;
}

/// The inline link attachment a section chip stands on: Notes draws the chip from its token,
/// which names the target note and the paragraph in it, and shows `altText` as its text.
static id createSectionLinkAttachment(id source, NSManagedObjectContext *moc, NSString *inlineId, NSString *altText, NSString *token) {
    NSEntityDescription *entity = [NSEntityDescription entityForName:@"ICInlineAttachment" inManagedObjectContext:moc];
    if (!entity) fail(@"notes_private_changed", @"Notes has no ICInlineAttachment entity for a section link.");
    id att = [NSEntityDescription insertNewObjectForEntityForName:@"ICInlineAttachment" inManagedObjectContext:moc];
    NSDate *now = [NSDate date];
    [att setValue:inlineId forKey:@"identifier"];
    [att setValue:@"com.apple.notes.inlinetextattachment.link" forKey:@"typeUTI"];
    [att setValue:altText forKey:@"altText"];
    [att setValue:token forKey:@"tokenContentIdentifier"];
    [att setValue:source forKey:@"note"];
    id account = safeValue(source, @"account");
    if (account) [att setValue:account forKey:@"account"];
    if (entity.attributesByName[@"creationDate"]) [att setValue:now forKey:@"creationDate"];
    if (entity.attributesByName[@"modificationDate"]) [att setValue:now forKey:@"modificationDate"];
    if (entity.attributesByName[@"markedForDeletion"]) [att setValue:@NO forKey:@"markedForDeletion"];
    if ([source respondsToSelector:SEL_(addInlineAttachmentsObject:)]) {
        ((V1)objc_msgSend)(source, SEL_(addInlineAttachmentsObject:), att);
    }
    markChanged(att, @"section link");
    return att;
}

/// The glyph a section chip stands on in the text, carrying its Body style.
static NSAttributedString *sectionLinkGlyph(NSString *inlineId, id chipStyle, NSString *key) {
    Class tt = cls(@"ICTTAttachment");
    id glyphAtt = allocInit0(tt, SEL_(init));
    need(glyphAtt, SEL_(setAttachmentIdentifier:));
    need(glyphAtt, SEL_(setAttachmentUTI:));
    ((V1)objc_msgSend)(glyphAtt, SEL_(setAttachmentIdentifier:), inlineId);
    ((V1)objc_msgSend)(glyphAtt, SEL_(setAttachmentUTI:), @"com.apple.notes.inlinetextattachment.link");
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    attrs[NSAttachmentAttributeName] = glyphAtt;
    if (chipStyle) attrs[key] = chipStyle;
    attrs[@"TTTimestamp"] = @((NSInteger)[[NSDate date] timeIntervalSince1970]);
    return [[NSAttributedString alloc] initWithString:@"￼" attributes:attrs];
}

/// Adds a section-link chip to a note, at the end or below the title, first removing the note's
/// existing section chips when asked. The chip names one heading or paragraph of the target (this
/// note by default, another with its folder), minting that paragraph's identifier in the target
/// when it has none Notes stored.
static NSDictionary *actionLinkSection(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id source = findNote(args[@"id"]);
        requireUnchanged(source, args, m);
        requireEditable(source);
        requireFolder(source, args[@"folderIdentifier"]);
        NSString *targetIdent = [args[@"target"] isKindOfClass:[NSString class]] && [args[@"target"] length] ? args[@"target"] : args[@"id"];
        id target = findNote(targetIdent);
        BOOL sameNote = [[source objectID] isEqual:[target objectID]];
        if (!sameNote) reloadNoteInContext(target, m);
        NSString *targetFolderIdent = [args[@"targetFolderIdentifier"] isKindOfClass:[NSString class]] ? args[@"targetFolderIdentifier"] : nil;
        if (sameNote) {
            if (targetFolderIdent.length) fail(@"invalid_target", @"targetFolderIdentifier goes with a target in another note.");
        } else {
            if (!targetFolderIdent.length) fail(@"invalid_target_folder", @"A section link into another note needs targetFolderIdentifier.");
            requireFolder(target, targetFolderIdent);
        }
        requireReadable(target);
        NSString *key = paragraphStyleKey();
        NSString *position = [args[@"position"] isKindOfClass:[NSString class]] && [args[@"position"] length] ? args[@"position"] : @"end";
        if (![position isEqualToString:@"end"] && ![position isEqualToString:@"belowTitle"]) fail(@"invalid_request", @"position must be end or belowTitle");
        BOOL clearExisting = [args[@"clearExistingSectionLinks"] boolValue];
        NSString *heading = [args[@"heading"] isKindOfClass:[NSString class]] ? args[@"heading"] : nil;
        NSString *paragraphId = [args[@"paragraphId"] isKindOfClass:[NSString class]] ? args[@"paragraphId"] : nil;
        if (heading.length && paragraphId.length) fail(@"invalid_request", @"Pass heading or paragraphId, not both");
        NSAttributedString *targetBody = bodyOf(target);
        if (!targetBody.length) fail(@"invalid_request", @"target note has no text to link to");
        NSString *sectionName = @"";
        NSRange enclosingRange = NSMakeRange(NSNotFound, 0), contentsRange = NSMakeRange(NSNotFound, 0);
        NSRange found = findSectionParagraph(targetBody, heading, paragraphId, &sectionName, &enclosingRange, &contentsRange);
        if (found.location == NSNotFound) {
            if (paragraphId.length) fail(@"invalid_request", [NSString stringWithFormat:@"no paragraph with id %@ in target note", paragraphId]);
            if (heading.length) fail(@"invalid_request", [NSString stringWithFormat:@"heading '%@' not found in target note", heading]);
            fail(@"invalid_request", @"no heading found in target note");
        }
        id existingStyle = paragraphStyleForParagraph(targetBody, contentsRange, enclosingRange);
        NSString *existingIdent = paragraphIdentifier(existingStyle);
        NSUUID *paraUUID = existingIdent ? [[NSUUID alloc] initWithUUIDString:existingIdent] : nil;
        BOOL minted = NO;
        if (!paraUUID || ![storedParagraphIdentifiers(target, key) containsObject:[paraUUID.UUIDString uppercaseString]]) {
            requireEditable(target);
            paraUUID = [NSUUID UUID];
            minted = YES;
        }
        NSString *targetUUID = strVal(target, @"identifier");
        if (!targetUUID.length) fail(@"link_failed", @"Notes gave the target note no identifier.");
        targetUUID = [targetUUID uppercaseString];
        NSString *paraUUIDString = [paraUUID.UUIDString uppercaseString];
        NSString *token = [NSString stringWithFormat:@"applenotes://showNote?identifier=%@&paragraphID=%@", targetUUID, paraUUIDString];
        if (!sectionName.length) sectionName = normalizedParagraphTextForMatch([[targetBody string] substringWithRange:contentsRange]);
        if (minted) {
            replaceInNote(target, enclosingRange, paragraphWithStyleUUID(targetBody, enclosingRange, paraUUID, key));
            markChanged(target, @"Assigned paragraph identifier");
        }
        NSString *inlineId = [[[NSUUID UUID] UUIDString] uppercaseString];
        createSectionLinkAttachment(source, m, inlineId, sectionName, token);
        id chipStyle = newBodyParagraphStyle();
        NSAttributedString *glyph = sectionLinkGlyph(inlineId, chipStyle, key);
        NSAttributedString *sourceBody = bodyOf(source);
        if (clearExisting) {
            NSDictionary *deletions = sectionLinkDeletions(sourceBody, source, m);
            for (id model in deletions[@"models"]) {
                if ([model respondsToSelector:SEL_(markForDeletion)]) {
                    ((void (*)(id, SEL))objc_msgSend)(model, SEL_(markForDeletion));
                } else {
                    [m deleteObject:model];
                }
            }
            for (NSValue *value in [deletions[@"ranges"] reverseObjectEnumerator]) {
                NSRange range = value.rangeValue;
                if (NSMaxRange(range) <= bodyOf(source).length) replaceInNote(source, range, [[NSAttributedString alloc] initWithString:@""]);
            }
            sourceBody = bodyOf(source);
        }
        BOOL belowTitle = [position isEqualToString:@"belowTitle"];
        if (belowTitle) {
            NSUInteger insertIndex = indexAfterTitleAndLeadingSectionLinks(sourceBody, source, m);
            if (insertIndex < sourceBody.length) {
                // The chip gets its own line, closed with the chip's own style.
                NSMutableAttributedString *payload = [NSMutableAttributedString new];
                [payload appendAttributedString:glyph];
                [payload appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:chipStyle ? @{ key : chipStyle } : @{}]];
                replaceInNote(source, NSMakeRange(insertIndex, 0), payload);
            } else {
                NSMutableAttributedString *payload = [NSMutableAttributedString new];
                NSAttributedString *sep = separatorFor(sourceBody);
                if (sep) [payload appendAttributedString:sep];
                [payload appendAttributedString:glyph];
                appendTo(source, payload);
            }
        } else {
            NSMutableAttributedString *payload = [NSMutableAttributedString new];
            NSAttributedString *sep = separatorFor(sourceBody);
            if (sep) [payload appendAttributedString:sep];
            [payload appendAttributedString:glyph];
            appendTo(source, payload);
        }
        markChanged(source, @"Inserted section link");
        saveContext(m);
        NSString *wantedToken = token;
        NSString *wantedId = inlineId;
        BOOL verified = [readFresh(source, ^id(id fn, NSManagedObjectContext *f) {
            __block BOOL hit = NO;
            NSAttributedString *now = bodyOf(fn);
            if (!now.length) return @NO;
            [now enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, now.length) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
                if (hit || !value) return;
                NSString *ident = [value respondsToSelector:SEL_(attachmentIdentifier)] ? ((F0)objc_msgSend)(value, SEL_(attachmentIdentifier)) : nil;
                if (![ident isKindOfClass:[NSString class]] || ![ident isEqualToString:wantedId]) return;
                id model = modelInlineAttachment(value, fn, f);
                hit = [strVal(model, @"tokenContentIdentifier") isEqualToString:wantedToken];
            }];
            return @(hit);
        }) boolValue];
        return writeResult(@{ @"id" : nn(noteURI(source)), @"target" : targetUUID, @"section" : sectionName ?: @"", @"paragraphId" : paraUUIDString, @"token" : token, @"uuidMinted" : YN(minted), @"position" : position, @"placement" : belowTitle ? @"belowTitle" : @"end", @"clearExistingSectionLinks" : YN(clearExisting) }, verified, @"The section link did not read back.");
    });
}

/// Markdown as the styled text Notes stores (headings, checklists, bold), ready to append.
/// The importer's own intermediate form only works as input to creating a note.
static NSAttributedString *styledFromMarkdown(NSString *content) {
    Class rep = cls(@"ICMarkdownRepresentation");
    SEL s = SEL_(attributedStringFromPossibleMarkdown:fallback:);
    need(rep, s);
    id a = ((F2)objc_msgSend)(rep, s, content, [[NSAttributedString alloc] initWithString:content]);
    if (![a isKindOfClass:[NSAttributedString class]]) fail(@"markdown_failed", @"Notes could not read that Markdown.");
    return a;
}

static NSAttributedString *attributedFrom(NSString *content, NSString *format) {
    if ([format isEqualToString:@"markdown"]) {
        Class rep = cls(@"ICMarkdownRepresentation");
        SEL s = SEL_(attributedMarkdownStringFromPlainMarkdown:error:);
        need(rep, s);
        NSError *e = nil;
        id a = ((F1E)objc_msgSend)(rep, s, content, &e);
        if (![a isKindOfClass:[NSAttributedString class]]) fail(@"markdown_failed", [@"Notes could not read that Markdown: " stringByAppendingString:errText(e)]);
        return a;
    }
    return [[NSAttributedString alloc] initWithString:content];
}

static NSDictionary *actionAppend(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        requireUnchanged(note, args, m);
        requireFolder(note, args[@"folderIdentifier"]);
        requireEditable(note);
        NSString *content = args[@"content"];
        NSUInteger linksAdded = 0;
        NSAttributedString *add = linkedFor(args, [args[@"format"] isEqualToString:@"markdown"] ? styledFromMarkdown(content) : [[NSAttributedString alloc] initWithString:content], &linksAdded);
        NSAttributedString *before = bodyOf(note);
        NSString *beforeText = [before.string copy];
        NSUInteger objectsBefore = bodyObjects(note, m, NO).count;
        BOOL prepend = [args[@"position"] isEqualToString:@"start"];
        NSString *needle = cleanText(add.string);
        NSDictionary *res;
        if (!prepend) {
            NSMutableAttributedString *full = [NSMutableAttributedString new];
            NSAttributedString *sep = separatorFor(before);
            if (sep) [full appendAttributedString:sep];
            [full appendAttributedString:add];
            appendTo(note, full);
            saveContext(m);
            res = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
                NSString *now = bodyOf(fn).string;
                BOOL kept = [now hasPrefix:beforeText];
                BOOL appended = needle.length == 0 || [[now substringFromIndex:MIN(beforeText.length, now.length)] containsString:needle];
                BOOL objects = bodyObjects(fn, f, NO).count >= objectsBefore;
                return @{ @"ok" : @(kept && appended && objects), @"length" : @(now.length) };
            });
        } else {
            // Below the title, above the existing body, as the engine's compose prepend splices:
            // at index zero the added text's first line would become the note's title. A title-only
            // note has no line feed yet, so the insertion closes the title with its own style and
            // the new text follows it; an empty note takes the text at zero.
            NSRange titleBreak = [beforeText rangeOfString:@"\n"];
            NSUInteger insertIndex;
            NSMutableAttributedString *insertion = [NSMutableAttributedString new];
            if (titleBreak.location != NSNotFound) {
                insertIndex = NSMaxRange(titleBreak);
                [insertion appendAttributedString:add];
                if (insertIndex < beforeText.length && insertion.length && ![insertion.string hasSuffix:@"\n"]) {
                    NSAttributedString *sep = separatorFor(add);
                    [insertion appendAttributedString:sep ?: [[NSAttributedString alloc] initWithString:@"\n"]];
                }
            } else if (before.length) {
                insertIndex = before.length;
                NSAttributedString *sep = separatorFor(before);
                if (sep) [insertion appendAttributedString:sep];
                [insertion appendAttributedString:add];
            } else {
                insertIndex = 0;
                [insertion appendAttributedString:add];
            }
            SEL sel = SEL_(replaceCharactersInRange:withAttributedString:options:error:);
            need(note, sel);
            NSError *e = nil;
            if (!((BReplace)objc_msgSend)(note, sel, NSMakeRange(insertIndex, 0), insertion, 0, &e)) fail(@"edit_failed", [@"Notes refused the edit: " stringByAppendingString:errText(e)]);
            saveContext(m);
            NSString *prefix = [beforeText substringToIndex:insertIndex];
            NSString *suffix = [beforeText substringFromIndex:insertIndex];
            res = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
                NSString *now = bodyOf(fn).string;
                BOOL keptPrefix = [now hasPrefix:prefix];
                BOOL keptSuffix = suffix.length == 0 || [now hasSuffix:suffix];
                NSString *middle = now.length > prefix.length + suffix.length ? [now substringWithRange:NSMakeRange(prefix.length, now.length - prefix.length - suffix.length)] : @"";
                BOOL inserted = needle.length == 0 || [middle containsString:needle];
                BOOL objects = bodyObjects(fn, f, NO).count >= objectsBefore;
                return @{ @"ok" : @(keptPrefix && keptSuffix && inserted && objects), @"length" : @(now.length) };
            });
        }
        NSMutableDictionary *result = [@{
            @"id" : nn(noteURI(note)), @"title" : nn(strVal(note, @"title")),
            @"appendedCharacters" : @(add.length), @"linksAdded" : @(linksAdded), @"length" : res[@"length"],
            @"position" : prepend ? @"start" : @"end",
        } mutableCopy];
        if ([args[@"preserveAttachments"] boolValue]) {
            // The append above never rewrites the existing body, so its attachment objects stay in
            // place and the read-back counted them. Their payloads were not snapshotted or
            // digested before or after, so nothing here vouches for their bytes.
            result[@"preserveAttachments"] = @YES;
            result[@"attachmentPayloadsVerified"] = @NO;
        }
        return writeResult(result, [res[@"ok"] boolValue], @"The existing text and objects, or the new text, did not read back as expected.");
    });
}

static NSDictionary *actionCreateMarkdown(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id folder = nil;
        if (args[@"folder"]) {
            folder = findFolder(m, args[@"folder"], args[@"account"]);
        } else {
            Class ac = cls(@"ICAccount");
            id account = nil;
            if (args[@"account"]) {
                NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICAccount"];
                for (id a in [m executeFetchRequest:r error:nil] ?: @[]) if ([[strVal(a, @"name") lowercaseString] isEqualToString:[args[@"account"] lowercaseString]]) account = a;
                if (!account) fail(@"account_not_found", [NSString stringWithFormat:@"No account named %@.", args[@"account"]]);
            } else {
                account = send1(ac, SEL_(defaultAccountInContext:), m);
            }
            folder = send0(account, SEL_(defaultFolder));
            if (!folder) fail(@"folder_not_found", @"The account has no default folder. Pass folder.");
        }
        if ([folder respondsToSelector:SEL_(isTrashFolder)] && sendB0(folder, SEL_(isTrashFolder))) fail(@"invalid_folder", @"A note cannot be created in Recently Deleted.");
        NSUInteger linksAdded = 0;
        NSAttributedString *attr = linkedFor(args, attributedFrom(args[@"markdown"], @"markdown"), &linksAdded);
        Class nc = cls(@"ICNote");
        SEL s = SEL_(newNoteWithAttributedString:inFolder:error:);
        NSError *e = nil;
        id note = sendRetained2E(nc, s, attr, folder, &e);
        if (!note) fail(@"create_failed", [@"Notes would not create the note: " stringByAppendingString:errText(e)]);
        saveContext(m);
        NSDictionary *res = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
            NSString *firstLine = [[bodyOf(fn).string componentsSeparatedByString:@"\n"] firstObject];
            return @{ @"ok" : @(bodyOf(fn).length > 0 && !boolVal(fn, @"markedForDeletion")), @"summary" : noteSummary(fn), @"firstLine" : nn(firstLine), @"blocks" : blocksOf(fn, 200) };
        });
        NSMutableDictionary *out = [res[@"summary"] mutableCopy];
        out[@"blocks"] = res[@"blocks"];
        out[@"linksAdded"] = @(linksAdded);
        return writeResult(out, [res[@"ok"] boolValue], @"The new note did not read back.");
    });
}

#pragma mark - In-place editing (notes_edit)
// TopoText plans an edit against the note's stored bytes and returns an edited document. That document is never
// stored. It is decoded here with Notes' own mergeable string, the difference from the note's current text is
// applied as range edits through -[ICNote replaceCharactersInRange:withAttributedString:options:error:], and Notes
// writes its own merge state, title, snippet and sync marks. Three actions:
//   edit_snapshot  reads the saved bytes, the revision, and the paragraphs
//   edit_decode    decodes TopoText's edited bytes into paragraphs
//   edit_apply     applies the planned hunks and formats, saves, and reads back through a fresh context

static NSString *hexOf(const unsigned char *digest) {
    NSMutableString *hex = [NSMutableString stringWithCapacity:2 * CC_SHA256_DIGEST_LENGTH];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static NSString *sha256OfData(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return hexOf(digest);
}

/// A digest of the text's UTF-16 code units, which is what NotesEdit.hash digests on the Swift side.
static NSString *sha256OfText(NSString *text) {
    NSUInteger n = text.length;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    unichar chunk[4096];
    NSUInteger offset = 0;
    while (offset < n) {
        NSUInteger count = MIN((NSUInteger)4096, n - offset);
        [text getCharacters:chunk range:NSMakeRange(offset, count)];
        CC_SHA256_Update(&ctx, chunk, (CC_LONG)(count * sizeof(unichar)));
        offset += count;
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    return hexOf(digest);
}

/// The note's stored bytes as saved, read through a context that takes nothing from what this process read before.
static NSData *savedNoteData(id note) {
    NSManagedObjectID *oid = [note objectID];
    NSManagedObjectContext *f = freshContext();
    return onContext(f, ^id {
        f.stalenessInterval = 0;
        NSError *e = nil;
        id n = [f existingObjectWithID:oid error:&e];
        if (!n) fail(@"verify_failed", [@"The note could not be read: " stringByAppendingString:errText(e)]);
        id data = safeValue(safeValue(n, @"noteData"), @"data");
        return [data isKindOfClass:[NSData class]] ? data : nil;
    });
}

/// One entry for each line-feed-separated paragraph of a body, as the edit planner compares them: the text
/// (an attachment is U+FFFC), two digests, and the style for display. A body ending in a line feed ends in an empty
/// paragraph.
///
/// `key` is what the planner compares paragraphs by: paragraph style, indent, block quote, checklist state, the
/// addresses of the links and the identifiers and types of the attachments, in order, with no offsets, so text that
/// changes ahead of a link or an attachment doesn't make the paragraph a different one. `fine` is the same with the
/// offsets, which the read-back compares. `uti` lists the paragraph's attachment types.
///
/// With `withComponents`, each entry also has `components`: what the keys are built from (style number, indent, block
/// quote, done, the NSLink ranges with their URL descriptions, the attachment offsets with identifiers and UTIs).
static NSArray *editParagraphs(NSAttributedString *body, BOOL withComponents) {
    NSString *s = body.string;
    NSString *styleKey = paragraphStyleKey();
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger start = 0;
    while (YES) {
        NSRange lf = [s rangeOfString:@"\n" options:NSLiteralSearch range:NSMakeRange(start, s.length - start)];
        NSUInteger end = lf.location == NSNotFound ? s.length : lf.location;
        NSRange range = NSMakeRange(start, end - start);
        id style = start < body.length ? [body attribute:styleKey atIndex:start effectiveRange:nil] : nil;
        NSUInteger st = kStyleBody;
        if (style && [style respondsToSelector:SEL_(style)]) st = ((U0)objc_msgSend)(style, SEL_(style));
        NSMutableString *key = [NSMutableString stringWithFormat:@"s%lu", (unsigned long)st];
        // A paragraph with no style record (an attachment's line that Notes hasn't saved yet) is body, indent 0, as Notes
        // makes it on the next save, so the key is the same before and after.
        [key appendFormat:@"i%lu", style && [style respondsToSelector:SEL_(indent)] ? (unsigned long)((UL0)objc_msgSend)(style, SEL_(indent)) : 0UL];
        if (style && [style respondsToSelector:SEL_(isBlockQuote)] && sendB0(style, SEL_(isBlockQuote))) [key appendString:@"q"];
        BOOL done = NO;
        BOOL quote = style && [style respondsToSelector:SEL_(isBlockQuote)] && sendB0(style, SEL_(isBlockQuote));
        id indentValue = style && [style respondsToSelector:SEL_(indent)] ? (id)@(((UL0)objc_msgSend)(style, SEL_(indent))) : (id)[NSNull null];
        NSMutableArray *linkList = [NSMutableArray array], *attachmentList = [NSMutableArray array], *utis = [NSMutableArray array];
        if (st == kStyleChecklist) {
            id todo = safeValue(style, @"todo");
            done = todo && [todo respondsToSelector:SEL_(done)] && sendB0(todo, SEL_(done));
            [key appendFormat:@"d%d", done];
        }
        NSMutableString *fine = [key mutableCopy];
        __block NSUInteger links = 0;
        if (range.length) {
            [body enumerateAttribute:NSLinkAttributeName inRange:range options:0 usingBlock:^(id v, NSRange r, BOOL *stop) {
                if (!v) return;
                links++;
                [key appendFormat:@"|L=%@", [v description]];
                [fine appendFormat:@"|L%lu+%lu=%@", (unsigned long)(r.location - start), (unsigned long)r.length, [v description]];
                [linkList addObject:@{ @"offset" : @(r.location - start), @"length" : @(r.length), @"url" : [v description] }];
            }];
            [body enumerateAttribute:NSAttachmentAttributeName inRange:range options:0 usingBlock:^(id v, NSRange r, BOOL *stop) {
                if (!v) return;
                id ident = [v respondsToSelector:SEL_(attachmentIdentifier)] ? ((F0)objc_msgSend)(v, SEL_(attachmentIdentifier)) : nil;
                NSString *i = [ident isKindOfClass:[NSString class]] ? ident : @"";
                [key appendFormat:@"|A=%@:%@", i, attachmentUTI(v) ?: @""];
                [fine appendFormat:@"|A%lu=%@:%@", (unsigned long)(r.location - start), i, attachmentUTI(v) ?: @""];
                [attachmentList addObject:@{ @"offset" : @(r.location - start), @"id" : i, @"uti" : attachmentUTI(v) ?: @"" }];
                for (NSUInteger k = 0; k < r.length; k++) [utis addObject:attachmentUTI(v) ?: @""];
            }];
        }
        NSMutableDictionary *entry = [@{
            @"text" : [s substringWithRange:range],
            @"key" : [sha256OfData([key dataUsingEncoding:NSUTF8StringEncoding]) substringToIndex:16],
            @"fine" : [sha256OfData([fine dataUsingEncoding:NSUTF8StringEncoding]) substringToIndex:16],
            @"style" : styleName(st),
            @"checked" : st == kStyleChecklist ? YN(done) : [NSNull null],
            @"links" : @(links),
            @"uti" : utis,
        } mutableCopy];
        if (withComponents) {
            entry[@"components"] = @{
                @"style" : @(st), @"indent" : indentValue, @"blockQuote" : YN(quote),
                @"done" : st == kStyleChecklist ? YN(done) : [NSNull null],
                @"links" : linkList, @"attachments" : attachmentList,
            };
        }
        [out addObject:entry];
        if (lf.location == NSNotFound) break;
        start = end + 1;
    }
    return out;
}

/// The identifiers of a body's attachments, in order.
static NSArray *attachmentIdentifiers(NSAttributedString *body) {
    NSMutableArray *out = [NSMutableArray array];
    [body enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, body.length) options:0 usingBlock:^(id v, NSRange r, BOOL *stop) {
        if (!v) return;
        id ident = [v respondsToSelector:SEL_(attachmentIdentifier)] ? ((F0)objc_msgSend)(v, SEL_(attachmentIdentifier)) : nil;
        [out addObject:[ident isKindOfClass:[NSString class]] ? ident : @""];
    }];
    return out;
}

/// The text and attributes of a stored document, decoded by Notes' own standalone mergeable string.
/// Notes' decoder takes the gzip bytes that ZICNOTEDATA.ZDATA holds; it reads nothing from a gunzipped copy.
static NSAttributedString *decodedBody(NSData *data) {
    if (![data isKindOfClass:[NSData class]] || data.length == 0) fail(@"edit_decode_failed", @"There is no edited document to decode.");
    Class docClass = cls(@"ICTTMergeableStringVersionedDocument");
    id doc = allocInit2(docClass, SEL_(initWithData:replicaID:), data, [NSUUID UUID]);
    if (!doc) fail(@"edit_decode_failed", @"Notes could not read the edited document.");
    id ms = send0(doc, SEL_(mergeableString));
    id as = ms ? send0(ms, SEL_(attributedString)) : nil;
    if (![as isKindOfClass:[NSAttributedString class]]) fail(@"edit_decode_failed", @"Notes could not read the edited document.");
    return as;
}

/// The note's saved bytes, revision and paragraphs, for TopoText to plan against.
static NSDictionary *actionEditSnapshot(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        NSManagedObjectID *oid = [note objectID];
        NSManagedObjectContext *f = freshContext();
        return onContext(f, ^id {
            f.stalenessInterval = 0;
            NSError *e = nil;
            id n = [f existingObjectWithID:oid error:&e];
            if (!n) fail(@"verify_failed", [@"The note could not be read: " stringByAppendingString:errText(e)]);
            requireEditable(n);
            requireFolder(n, args[@"folderIdentifier"]);
            NSString *revision = revisionOf(n);
            id expected = args[@"expectedRevisions"];
            if (expected) {
                id want = [expected isKindOfClass:[NSDictionary class]] ? expected[args[@"id"]] : nil;
                if (![want isKindOfClass:[NSString class]] || ![revision isEqualToString:want]) fail(@"stale", kStaleMessage);
            }
            id data = safeValue(safeValue(n, @"noteData"), @"data");
            if (![data isKindOfClass:[NSData class]] || [(NSData *)data length] == 0) fail(@"note_not_downloaded", @"This Mac does not have the note's text yet. Open the note in Notes, let it finish syncing, and try again. Nothing was changed.");
            NSString *identifier = strVal(n, @"identifier");
            if (!looksLikeUUID(identifier)) fail(@"notes_private_changed", @"The note has no identifier that TopoText can use.");
            NSAttributedString *body = bodyOf(n);
            return @{
                @"id" : nn(noteURI(n)),
                @"identifier" : identifier,
                @"revision" : revision,
                @"dataBase64" : [(NSData *)data base64EncodedStringWithOptions:0],
                @"dataSHA256" : sha256OfData(data),
                @"paragraphs" : editParagraphs(body, NO),
                @"replicas" : replicaCountOf(n),
            };
        });
    });
}

/// TopoText's edited document as paragraphs, for the plan and the preview. Writes nothing.
static NSDictionary *actionEditDecode(NSDictionary *args) {
    store();
    NSString *encoded = [args[@"dataBase64"] isKindOfClass:[NSString class]] ? args[@"dataBase64"] : nil;
    NSData *data = encoded ? [[NSData alloc] initWithBase64EncodedString:encoded options:0] : nil;
    return @{ @"paragraphs" : editParagraphs(decodedBody(data), NO) };
}

/// Attributes the edit to iMCP's own stable replica instead of the random one Notes would pick.
/// `-[ICNote document]` builds the note's mergeable string with `-[ICCloudSyncingObject currentReplicaID]`.
/// That reads the account's stored replica for the running app's bundle identifier, which has no entry for
/// iMCP, so it returns a new `[NSUUID UUID]` for each note object, and every one adds a replica to the
/// note's vector timestamp. Setting `currentReplicaID` before the document loads, and the string's
/// `replicaUUID` when a read has already loaded it, keeps one replica across notes and launches.
static void useEditReplica(id note, NSDictionary *args) {
    NSString *text = [args[@"replicaID"] isKindOfClass:[NSString class]] ? args[@"replicaID"] : nil;
    NSUUID *replica = text ? [[NSUUID alloc] initWithUUIDString:text] : nil;
    if (!replica) fail(@"invalid_request", @"An edit needs the replica identity to attribute it to.");
    sendV1(note, SEL_(setCurrentReplicaID:), replica);
    if (![note respondsToSelector:SEL_(hasLoadedDocument)] || !sendB0(note, SEL_(hasLoadedDocument))) return;
    id string = send0(note, SEL_(mergeableString));
    if (!string || ![string respondsToSelector:SEL_(replicaUUID)] || ![string respondsToSelector:SEL_(setReplicaUUID:)]) return;
    if ([send0(string, SEL_(replicaUUID)) isEqual:replica]) return;
    sendV1(string, SEL_(setReplicaUUID:), replica);
    // Our clocks for this replica come from the timestamp, as they do when a document loads.
    if ([string respondsToSelector:SEL_(resetLocalReplicaClocksToTimestampValues)]) ((void (*)(id, SEL))objc_msgSend)(string, SEL_(resetLocalReplicaClocksToTimestampValues));
}

/// The style number for a name that notes_edit's set_style takes, or NSNotFound.
/// The numbers are Notes' own: ICTTParagraphStyle reports title 0, heading 1, subheading 2, body 3 (its default
/// style), monospaced 4, and the lists 100 to 103, as styleName reads them back.
static NSUInteger styleNumberNamed(NSString *name) {
    NSArray *all = @[ @(kStyleTitle), @(kStyleHeading), @(kStyleSubheading), @(kStyleBody), @(kStyleMono), @(kStyleBullet), @(kStyleDash), @(kStyleNumber), @(kStyleChecklist) ];
    for (NSNumber *n in all) if ([styleName(n.unsignedIntegerValue) isEqualToString:name]) return n.unsignedIntegerValue;
    return NSNotFound;
}

/// The range of the paragraph at `index` (as editParagraphs counts them): its text, or, when it has none, its line feed.
static NSRange paragraphRangeAt(NSString *s, NSUInteger index) {
    NSUInteger start = 0, n = 0;
    while (YES) {
        NSRange lf = [s rangeOfString:@"\n" options:NSLiteralSearch range:NSMakeRange(start, s.length - start)];
        NSUInteger end = lf.location == NSNotFound ? s.length : lf.location;
        if (n == index) {
            if (end > start) return NSMakeRange(start, end - start);
            if (lf.location != NSNotFound) return NSMakeRange(start, 1);
            return NSMakeRange(NSNotFound, 0);
        }
        if (lf.location == NSNotFound) return NSMakeRange(NSNotFound, 0);
        n++;
        start = end + 1;
    }
}

static NSString *attributeKeyNamed(const char *symbol, NSString *fallback) {
    void *p = dlsym(RTLD_DEFAULT, symbol);
    return p ? *(NSString *__unsafe_unretained *)p : fallback;
}
static NSString *fontKey(void) {
    static NSString *k; static dispatch_once_t once;
    dispatch_once(&once, ^{ k = attributeKeyNamed("ICTTAttributeNameFont", @"ICTTFont"); });
    return k;
}
static NSString *underlineKey(void) {
    static NSString *k; static dispatch_once_t once;
    dispatch_once(&once, ^{ k = attributeKeyNamed("ICTTAttributeNameUnderline", @"TTUnderline"); });
    return k;
}
static NSString *strikeKey(void) {
    static NSString *k; static dispatch_once_t once;
    dispatch_once(&once, ^{ k = attributeKeyNamed("ICTTAttributeNameStrikethrough", @"TTStrikethrough"); });
    return k;
}
static NSString *emphasisKey(void) {
    static NSString *k; static dispatch_once_t once;
    dispatch_once(&once, ^{ k = attributeKeyNamed("ICTTAttributeNameEmphasis", @"TTEmphasis"); });
    return k;
}

/// The font hints of an attribute set's font (1 bold, 2 italic), or 0 when it has none.
static unsigned hintsOf(NSDictionary *attrs) {
    id font = attrs[fontKey()];
    return font && [font respondsToSelector:SEL_(fontHints)] ? ((U0)objc_msgSend)(font, SEL_(fontHints)) : 0;
}

/// A paragraph style made from the one at a paragraph's start: its style number set, and its checklist item kept,
/// made or cleared. `checked` is nil to keep the item's state.
static id restyledStyle(id old, NSUInteger want, NSNumber *checked) {
    id style = old ? sendRetained0(old, SEL_(mutableCopy)) : sendRetained0(send0(cls(@"ICTTParagraphStyle"), SEL_(defaultParagraphStyle)), SEL_(mutableCopy));
    need(style, SEL_(setStyle:));
    need(style, SEL_(setTodo:));
    if (want == kStyleChecklist) {
        BOOL wasChecklist = old && [old respondsToSelector:SEL_(style)] && ((U0)objc_msgSend)(old, SEL_(style)) == kStyleChecklist;
        id oldTodo = wasChecklist ? safeValue(old, @"todo") : nil;
        BOOL done = checked ? checked.boolValue : (oldTodo && [oldTodo respondsToSelector:SEL_(done)] && sendB0(oldTodo, SEL_(done)));
        id uuid = [safeValue(oldTodo, @"uuid") isKindOfClass:[NSUUID class]] ? safeValue(oldTodo, @"uuid") : [NSUUID UUID];
        id todo = allocInit1B(cls(@"ICTTTodo"), SEL_(initWithIdentifier:done:), uuid, done);
        if (!todo) fail(@"notes_private_changed", @"ICTTTodo could not be created.");
        ((V1)objc_msgSend)(style, SEL_(setTodo:), todo);
    } else {
        ((V1)objc_msgSend)(style, SEL_(setTodo:), nil);
    }
    ((VU)objc_msgSend)(style, SEL_(setStyle:), want);
    return style;
}

/// A new paragraph's style: all that text of a new paragraph takes.
static id newParagraphStyle(NSString *name, BOOL checked) {
    NSUInteger want = styleNumberNamed(name);
    if (want == NSNotFound) fail(@"invalid_style", @"The style is not one that Notes has.");
    return restyledStyle(nil, want, @(checked));
}

/// A font like `font` (or a new one) with other hints.
static id fontWithHints(id font, unsigned hints) {
    Class fontClass = cls(@"ICTTFont");
    needInstance(fontClass, SEL_(initWithName:size:hints:));
    id name = font ? send0(font, SEL_(fontName)) : nil;
    double size = font ? ((double (*)(id, SEL))objc_msgSend)(font, SEL_(pointSize)) : 0;
    CFTypeRef raw = ((RF0)objc_msgSend)(fontClass, SEL_(alloc));
    id made = raw
        ? CFBridgingRelease(((CFTypeRef (*)(CFTypeRef, SEL, id, double, unsigned))objc_msgSend)(
            raw, SEL_(initWithName:size:hints:), name, size, hints))
        : nil;
    if (!made) fail(@"notes_private_changed", @"ICTTFont could not be created.");
    return made;
}

/// The link a format asks for: an NSURL to set, NSNull to remove links, or nil when the format leaves links alone.
static id formatLink(NSDictionary *f) {
    id v = f[@"link"];
    if ([v isKindOfClass:[NSNull class]]) return v;
    if (![v isKindOfClass:[NSString class]]) return nil;
    NSURL *url = [NSURL URLWithString:v];
    NSString *scheme = url.scheme.lowercaseString;
    // The Swift side already checked the address; this is the same rule, so a malformed request writes nothing.
    if (!url || !([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"mailto"])) fail(@"invalid_link", @"A link must be an http, https or mailto address.");
    return url;
}

/// The attributes of one run after a format: the paragraph style (when `style` is given, whatever the run holds),
/// when `inRange` the run changes, and when `inLink` the link change (Notes' NSLinkAttributeName with an NSURL, as
/// linkify sets it). An attachment's run keeps its font, underline, strikethrough and link as they are.
static NSDictionary *formattedAttributes(NSDictionary *attrs, NSDictionary *f, id style, BOOL inRange, BOOL inLink) {
    NSMutableDictionary *out = [attrs mutableCopy];
    if (style) out[paragraphStyleKey()] = style;
    if (out[NSAttachmentAttributeName]) return out;
    id link = inLink ? formatLink(f) : nil;
    if ([link isKindOfClass:[NSURL class]]) out[NSLinkAttributeName] = link;
    else if (link) [out removeObjectForKey:NSLinkAttributeName];
    if (!inRange) return out;
    unsigned hints = hintsOf(attrs), want = hints;
    if ([f[@"clearBold"] boolValue]) want &= ~1u;
    if (f[@"bold"]) want = [f[@"bold"] boolValue] ? (want | 1u) : (want & ~1u);
    if (f[@"italic"]) want = [f[@"italic"] boolValue] ? (want | 2u) : (want & ~2u);
    if (want != hints) out[fontKey()] = fontWithHints(attrs[fontKey()], want);
    if (f[@"underline"]) { if ([f[@"underline"] boolValue]) out[underlineKey()] = @1; else [out removeObjectForKey:underlineKey()]; }
    if (f[@"strikethrough"]) { if ([f[@"strikethrough"] boolValue]) out[strikeKey()] = @1; else [out removeObjectForKey:strikeKey()]; }
    if ([f[@"highlight"] isKindOfClass:[NSNumber class]]) out[emphasisKey()] = f[@"highlight"];
    else if ([f[@"highlight"] isKindOfClass:[NSNull class]]) [out removeObjectForKey:emphasisKey()];
    return out;
}

/// Whether `at` is inside `r`.
static BOOL rangeHolds(NSRange r, NSUInteger at) { return r.length > 0 && at >= r.location && at < NSMaxRange(r); }

/// The pieces of `range`, each with the attributes it ends with: runs split where a format's run range (`inside`) or
/// link range (`linkInside`) begins or ends.
static NSArray *formattedPieces(NSAttributedString *source, NSRange range, NSRange inside, NSRange linkInside, NSDictionary *f, id style) {
    NSMutableArray *pieces = [NSMutableArray array];
    [source enumerateAttributesInRange:range options:0 usingBlock:^(NSDictionary *attrs, NSRange r, BOOL *stop) {
        NSMutableIndexSet *cuts = [NSMutableIndexSet indexSet];
        for (NSNumber *edge in @[ @(inside.location), @(NSMaxRange(inside)), @(linkInside.location), @(NSMaxRange(linkInside)) ]) {
            NSUInteger at = edge.unsignedIntegerValue;
            if (at > r.location && at < NSMaxRange(r)) [cuts addIndex:at];
        }
        [cuts addIndex:NSMaxRange(r)];
        __block NSUInteger from = r.location;
        [cuts enumerateIndexesUsingBlock:^(NSUInteger to, BOOL *s) {
            [pieces addObject:@[ [NSValue valueWithRange:NSMakeRange(from, to - from)], formattedAttributes(attrs, f, style, rangeHolds(inside, from), rangeHolds(linkInside, from)) ]];
            from = to;
        }];
    }];
    return pieces;
}

/// Applies one format to a paragraph of the note without changing its text. `source` is the note's text and attributes
/// as they are now, and is kept up to date here, so that the next format on the same paragraph starts from this one's
/// result instead of putting the paragraph's old runs back. A paragraph with no attachment goes in through the note's
/// own replace, as set_style always has. One that holds an attachment (U+FFFC) goes in through the note's text storage,
/// setting attributes only, so that no character, and so no attachment, is ever removed and put back.
static void applyFormat(id note, NSMutableAttributedString *source, NSDictionary *f) {
    NSUInteger index = [f[@"paragraph"] unsignedIntegerValue];
    NSRange para = paragraphRangeAt(source.string, index);
    if (para.location == NSNotFound) fail(@"paragraph_not_found", @"The note's empty last paragraph has no character to carry a style or a format, so it can't be changed. Add text to it first, or change another paragraph.");
    BOOL emptyParagraph = [source.string characterAtIndex:para.location] == '\n';
    // The paragraph's own line feed is part of it: bold left on the line feed shows as "**" in Markdown, and the
    // style and run changes cover it.
    NSRange full = para;
    if (!emptyParagraph && NSMaxRange(para) < source.length && [source.string characterAtIndex:NSMaxRange(para)] == '\n') full.length += 1;
    NSString *key = paragraphStyleKey();
    id style = nil;
    if (f[@"style"] || f[@"checked"]) {
        id old = [source attribute:key atIndex:para.location effectiveRange:nil];
        NSUInteger current = old && [old respondsToSelector:SEL_(style)] ? ((U0)objc_msgSend)(old, SEL_(style)) : kStyleBody;
        NSUInteger want = f[@"style"] ? styleNumberNamed(f[@"style"]) : current;
        if (want == NSNotFound) fail(@"invalid_style", @"The style is not one that Notes has.");
        style = restyledStyle(old, want, f[@"checked"]);
    }
    NSRange inside = NSMakeRange(para.location, 0), linkInside = NSMakeRange(para.location, 0);
    BOOL runChange = [f[@"clearBold"] boolValue] || f[@"bold"] || f[@"italic"] || f[@"underline"] || f[@"strikethrough"] || f[@"highlight"] != nil;
    BOOL linkChange = formatLink(f) != nil;
    if ((runChange || linkChange) && !emptyParagraph) {
        NSRange asked = NSMakeRange(para.location + [f[@"start"] unsignedIntegerValue], [f[@"length"] unsignedIntegerValue]);
        if (NSMaxRange(asked) > NSMaxRange(para)) fail(@"invalid_request", @"The text to format is outside the paragraph.");
        // A link never goes on the line feed, where it would run into the next paragraph's link.
        if (linkChange) linkInside = asked;
        // The whole paragraph's text takes its line feed with it.
        if (runChange) inside = asked.location == para.location && asked.length == para.length ? full : asked;
    }
    BOOL holdsAttachment = [[source.string substringWithRange:para] rangeOfString:@"￼"].location != NSNotFound;
    if (!holdsAttachment) {
        NSMutableAttributedString *replacement = [[source attributedSubstringFromRange:full] mutableCopy];
        [replacement removeAttribute:@"TTTimestamp" range:NSMakeRange(0, replacement.length)];
        NSRange local = NSMakeRange(inside.location - para.location, inside.length);
        NSRange localLink = NSMakeRange(linkInside.location - para.location, linkInside.length);
        for (NSArray *piece in formattedPieces(replacement, NSMakeRange(0, replacement.length), local, localLink, f, style)) {
            [replacement setAttributes:piece[1] range:[piece[0] rangeValue]];
        }
        SEL sel = SEL_(replaceCharactersInRange:withAttributedString:options:error:);
        need(note, sel);
        NSError *e = nil;
        if (!((BReplace)objc_msgSend)(note, sel, full, replacement, 0, &e)) fail(@"edit_failed", [@"Notes refused the edit: " stringByAppendingString:errText(e)]);
        [source replaceCharactersInRange:full withAttributedString:replacement];
        return;
    }
    id storage = send0(note, SEL_(textStorage));
    need(storage, SEL_(setAttributes:range:));
    need(storage, SEL_(beginEditing));
    need(storage, SEL_(endEditing));
    if (![storage isKindOfClass:[NSAttributedString class]] || ![[storage string] isEqualToString:source.string]) fail(@"stale", kStaleMessage);
    NSArray *pieces = formattedPieces(storage, full, inside, linkInside, f, style);
    sendV0(storage, SEL_(beginEditing));
    for (NSArray *piece in pieces) {
        ((void (*)(id, SEL, id, NSRange))objc_msgSend)(storage, SEL_(setAttributes:range:), piece[1], [piece[0] rangeValue]);
        [source setAttributes:piece[1] range:[piece[0] rangeValue]];
    }
    sendV0(storage, SEL_(endEditing));
}

/// What a format read back as, for one paragraph of the saved note, or nil when it is as asked.
static NSString *formatProblem(NSAttributedString *now, NSArray *got, NSDictionary *f) {
    NSUInteger index = [f[@"paragraph"] unsignedIntegerValue];
    NSRange para = paragraphRangeAt(now.string, index);
    if (para.location == NSNotFound || index >= got.count) return @"The paragraph is missing after the save.";
    if (f[@"style"] && ![got[index][@"style"] isEqualToString:f[@"style"]]) return [NSString stringWithFormat:@"Paragraph %lu read back as %@, not %@.", (unsigned long)index, got[index][@"style"], f[@"style"]];
    if (f[@"checked"] && [got[index][@"checked"] boolValue] != [f[@"checked"] boolValue]) return [NSString stringWithFormat:@"Paragraph %lu's checklist state did not read back as asked.", (unsigned long)index];
    if ([now.string characterAtIndex:para.location] == '\n') return nil;
    NSRange inside = para;
    if (f[@"start"]) inside = NSMakeRange(para.location + [f[@"start"] unsignedIntegerValue], [f[@"length"] unsignedIntegerValue]);
    if (inside.location == para.location && inside.length == para.length && NSMaxRange(para) < now.length && [now.string characterAtIndex:NSMaxRange(para)] == '\n') inside.length += 1;
    if (NSMaxRange(inside) > NSMaxRange(para) + 1) return @"The formatted text is outside the paragraph.";
    __block NSString *problem = nil;
    id link = formatLink(f);
    if (link) {
        // The link covers the asked text only, never the line feed; an attachment's run keeps its own.
        NSRange linkRange = NSMakeRange(inside.location, MIN(inside.length, NSMaxRange(para) - inside.location));
        NSString *want = [link isKindOfClass:[NSURL class]] ? [(NSURL *)link absoluteString] : nil;
        [now enumerateAttributesInRange:linkRange options:0 usingBlock:^(NSDictionary *attrs, NSRange r, BOOL *stop) {
            if (attrs[NSAttachmentAttributeName]) return;
            id v = attrs[NSLinkAttributeName];
            if (want && ![[v description] isEqualToString:want]) problem = @"The text's link did not read back as asked.";
            else if (!want && v) problem = @"The text still has a link.";
            if (problem) *stop = YES;
        }];
        if (problem) return problem;
    }
    [now enumerateAttributesInRange:inside options:0 usingBlock:^(NSDictionary *attrs, NSRange r, BOOL *stop) {
        if (attrs[NSAttachmentAttributeName]) return;
        unsigned hints = hintsOf(attrs);
        BOOL wantsBoldOff = [f[@"clearBold"] boolValue] || (f[@"bold"] && ![f[@"bold"] boolValue]);
        if (wantsBoldOff && (hints & 1)) problem = @"The text is still bold.";
        else if (f[@"bold"] && [f[@"bold"] boolValue] && !(hints & 1)) problem = @"The text did not read back as bold.";
        else if (f[@"italic"] && ([f[@"italic"] boolValue] != ((hints & 2) != 0))) problem = @"The text's italic did not read back as asked.";
        else if (f[@"underline"] && ([f[@"underline"] boolValue] != (attrs[underlineKey()] != nil))) problem = @"The text's underline did not read back as asked.";
        else if (f[@"strikethrough"] && ([f[@"strikethrough"] boolValue] != (attrs[strikeKey()] != nil))) problem = @"The text's strikethrough did not read back as asked.";
        else if ([f[@"highlight"] isKindOfClass:[NSNumber class]] && ![[attrs[emphasisKey()] description] isEqualToString:[f[@"highlight"] description]]) problem = @"The text's highlight did not read back as asked.";
        else if ([f[@"highlight"] isKindOfClass:[NSNull class]] && attrs[emphasisKey()] != nil) problem = @"The text still has a highlight.";
        if (problem) *stop = YES;
    }];
    return problem;
}

/// The text that a native plan's hunk puts in, with the attributes each piece takes: a new paragraph only its
/// paragraph style, text inside an existing paragraph the attributes of the character the plan names (never its
/// attachment, and its link only where the text replaces linked text or sits inside one link).
static NSAttributedString *nativeReplacement(NSString *text, NSArray *segments, NSAttributedString *before, NSRange removed) {
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc] init];
    NSUInteger at = 0;
    for (id item in segments) {
        if (![item isKindOfClass:[NSDictionary class]]) fail(@"invalid_request", @"A planned change is malformed.");
        NSUInteger n = [item[@"length"] unsignedIntegerValue];
        if (at + n > text.length) fail(@"edit_mismatch", @"The planned text pieces are longer than the text, so nothing was written.");
        NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
        NSString *styleNameValue = [item[@"style"] isKindOfClass:[NSString class]] ? item[@"style"] : nil;
        NSInteger source = [item[@"source"] integerValue];
        if (styleNameValue) {
            attrs[paragraphStyleKey()] = newParagraphStyle(styleNameValue, [item[@"checked"] boolValue]);
        } else if (source >= 0 && (NSUInteger)source < before.length) {
            [attrs addEntriesFromDictionary:[before attributesAtIndex:source effectiveRange:nil]];
            [attrs removeObjectForKey:NSAttachmentAttributeName];
            [attrs removeObjectForKey:@"TTTimestamp"];
            id link = attrs[NSLinkAttributeName];
            if (link && removed.length == 0) {
                id next = removed.location < before.length ? [before attribute:NSLinkAttributeName atIndex:removed.location effectiveRange:nil] : nil;
                id prev = removed.location > 0 ? [before attribute:NSLinkAttributeName atIndex:removed.location - 1 effectiveRange:nil] : nil;
                if (!(next && prev && [next isEqual:prev])) [attrs removeObjectForKey:NSLinkAttributeName];
            }
        }
        [out appendAttributedString:[[NSAttributedString alloc] initWithString:[text substringWithRange:NSMakeRange(at, n)] attributes:attrs]];
        at += n;
    }
    if (at != text.length) fail(@"edit_mismatch", @"The planned text pieces do not cover the text, so nothing was written.");
    return out;
}

/// Applies planned hunks and formats to a note, only while it is still the note that was planned against, then
/// saves and reads back. `mode` says where the edited text comes from: "topotext" (TopoText's edited document, decoded
/// by Notes), "native" (the plan's own text and attribute sources) or "none" (formats only).
static NSDictionary *actionEditApply(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        if (![args[@"expectedRevisions"] isKindOfClass:[NSDictionary class]]) fail(@"invalid_request", @"An edit needs the revision that it was planned against.");
        requireUnchanged(note, args, m);
        requireEditable(note);
        requireFolder(note, args[@"folderIdentifier"]);
        useEditReplica(note, args);
        // The edit was planned against these bytes. The note must still hold them.
        NSData *saved = savedNoteData(note);
        if (!saved || ![sha256OfData(saved) isEqualToString:args[@"baseDataSHA256"] ?: @""]) fail(@"stale", kStaleMessage);

        NSString *mode = [args[@"mode"] isKindOfClass:[NSString class]] ? args[@"mode"] : @"topotext";
        NSAttributedString *before = bodyOf(note);
        if (![sha256OfText(before.string) isEqualToString:args[@"beforeTextSHA256"] ?: @""]) fail(@"stale", kStaleMessage);
        NSArray *attachmentsBefore = attachmentIdentifiers(before);
        NSArray *hunks = [args[@"hunks"] isKindOfClass:[NSArray class]] ? args[@"hunks"] : @[];
        NSArray *formats = [args[@"formats"] isKindOfClass:[NSArray class]] ? args[@"formats"] : @[];
        if (hunks.count == 0 && formats.count == 0) fail(@"invalid_request", @"There is nothing to apply.");

        NSAttributedString *after = nil;
        if ([mode isEqualToString:@"topotext"]) {
            NSString *encoded = [args[@"dataBase64"] isKindOfClass:[NSString class]] ? args[@"dataBase64"] : nil;
            after = decodedBody(encoded ? [[NSData alloc] initWithBase64EncodedString:encoded options:0] : nil);
        } else if ([mode isEqualToString:@"native"]) {
            NSString *afterText = [args[@"afterText"] isKindOfClass:[NSString class]] ? args[@"afterText"] : nil;
            if (!afterText) fail(@"invalid_request", @"A native edit needs the text it plans to write.");
            NSMutableAttributedString *built = [before mutableCopy];
            for (id h in hunks) {
                if (![h isKindOfClass:[NSDictionary class]]) fail(@"invalid_request", @"A planned change is malformed.");
                NSRange r = NSMakeRange([h[@"location"] unsignedIntegerValue], [h[@"length"] unsignedIntegerValue]);
                NSRange a = NSMakeRange([h[@"afterLocation"] unsignedIntegerValue], [h[@"afterLength"] unsignedIntegerValue]);
                if (NSMaxRange(r) > built.length || NSMaxRange(a) > afterText.length) fail(@"edit_mismatch", @"A planned change is outside the note, so nothing was written.");
                NSArray *segments = [h[@"segments"] isKindOfClass:[NSArray class]] ? h[@"segments"] : @[];
                [built replaceCharactersInRange:r withAttributedString:nativeReplacement([afterText substringWithRange:a], segments, before, r)];
            }
            after = built;
        } else {
            after = before;
        }
        if (![sha256OfText(after.string) isEqualToString:args[@"afterTextSHA256"] ?: @""]) fail(@"edit_decode_failed", @"Notes read the edited document differently than the plan did, so nothing was written.");

        NSUInteger edge = NSUIntegerMax;
        NSMutableArray *ranges = [NSMutableArray array];
        for (id h in hunks) {
            if (![h isKindOfClass:[NSDictionary class]]) fail(@"invalid_request", @"A planned change is malformed.");
            NSRange r = NSMakeRange([h[@"location"] unsignedIntegerValue], [h[@"length"] unsignedIntegerValue]);
            NSRange a = NSMakeRange([h[@"afterLocation"] unsignedIntegerValue], [h[@"afterLength"] unsignedIntegerValue]);
            if (NSMaxRange(r) > before.length || NSMaxRange(a) > after.length || NSMaxRange(r) > edge) fail(@"edit_mismatch", @"A planned change is outside the note or overlaps another, so nothing was written.");
            edge = r.location;
            NSString *gone = [before.string substringWithRange:r], *added = [after.string substringWithRange:a];
            if ([gone rangeOfString:@"￼"].location != NSNotFound || [added rangeOfString:@"￼"].location != NSNotFound) fail(@"edit_would_touch_attachment", @"The edit would delete, add or move an attachment, a tag, or a link card. Nothing was written.");
            [ranges addObject:@[ [NSValue valueWithRange:r], [NSValue valueWithRange:a] ]];
        }
        // Text that the edit adds gets links on its addresses, as Notes gives text that someone types.
        // The read-back below then expects those links, which the plan doesn't have.
        NSAttributedString *linkedAfter = after;
        NSUInteger linksAdded = 0;
        if (wantsLinks(args)) {
            for (NSArray *pair in ranges) {
                NSUInteger n = 0;
                linkedAfter = [IMCPNotesRules linkedAttributedString:linkedAfter inRange:[pair[1] rangeValue] added:&n];
                linksAdded += n;
            }
        }
        SEL sel = SEL_(replaceCharactersInRange:withAttributedString:options:error:);
        need(note, sel);
        // From the end of the note to its start, so each range is still where it was planned.
        for (NSArray *pair in ranges) {
            NSMutableAttributedString *replacement = [[linkedAfter attributedSubstringFromRange:[pair[1] rangeValue]] mutableCopy];
            // The merge timestamps are Notes' to set, not TopoText's replica's.
            [replacement removeAttribute:@"TTTimestamp" range:NSMakeRange(0, replacement.length)];
            NSError *e = nil;
            if (!((BReplace)objc_msgSend)(note, sel, [pair[0] rangeValue], replacement, 0, &e)) fail(@"edit_failed", [@"Notes refused the edit: " stringByAppendingString:errText(e)]);
        }
        // Formats go on the note as the text edits left it, one paragraph at a time, a paragraph's formats together.
        NSMutableArray *merged = [NSMutableArray array];
        for (id f in formats) {
            if (![f isKindOfClass:[NSDictionary class]]) fail(@"invalid_request", @"A format is malformed.");
            NSMutableDictionary *into = nil;
            for (NSMutableDictionary *e in merged) if ([e[@"paragraph"] isEqual:f[@"paragraph"]] && [e[@"start"] isEqual:f[@"start"]] && [e[@"length"] isEqual:f[@"length"]]) into = e;
            if (into) [into addEntriesFromDictionary:f]; else [merged addObject:[f mutableCopy]];
        }
        if (merged.count) {
            NSAttributedString *now = bodyOf(note);
            NSMutableAttributedString *source = [([now.string isEqualToString:after.string] ? now : linkedAfter) mutableCopy];
            for (NSDictionary *f in merged) applyFormat(note, source, f);
        }
        // Nothing is saved unless the note, as it stands in memory, has the planned text and every attachment and inline
        // object it had, in order. Otherwise the unsaved edit is discarded.
        {
            NSString *wantText = after.string;
            BOOL settled = NO;
            NSMutableArray *candidates = [NSMutableArray arrayWithObject:bodyOf(note)];
            if ([note respondsToSelector:SEL_(textStorage)]) {
                id storage = send0(note, SEL_(textStorage));
                if ([storage isKindOfClass:[NSAttributedString class]]) [candidates addObject:storage];
            }
            for (NSAttributedString *c in candidates) {
                BOOL textOk = [c.string isEqualToString:wantText] || [c.string isEqualToString:[wantText stringByAppendingString:@"\n"]];
                if (textOk && [attachmentIdentifiers(c) isEqualToArray:attachmentsBefore]) { settled = YES; break; }
            }
            if (!settled) {
                rollbackSharedContext();
                fail(@"verify_failed", @"The note, as the edit left it in memory, did not hold the planned text with every attachment and inline object unchanged, so nothing was saved.");
            }
        }
        saveContext(m);

        NSArray *expected = [args[@"after"] isKindOfClass:[NSArray class]] ? args[@"after"] : @[];
        if (linksAdded > 0) {
            NSMutableArray *rebuilt = [NSMutableArray array];
            NSArray *entries = editParagraphs(linkedAfter, NO);
            for (NSDictionary *e in entries) [rebuilt addObject:@{ @"text" : e[@"text"], @"key" : e[@"key"], @"fine" : e[@"fine"] }];
            expected = rebuilt;
        }
        NSMutableSet *formatted = [NSMutableSet set];
        for (NSDictionary *f in merged) [formatted addObject:f[@"paragraph"]];
        NSDictionary *check = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
            NSAttributedString *now = bodyOf(fn);
            NSMutableArray *differing = [NSMutableArray array];
            NSArray *got = editParagraphs(now, NO);
            // Notes ends a note that ends in an attachment with a line feed when it saves. That is its own change, not the edit's.
            BOOL settledTail = got.count == expected.count + 1 && [got.lastObject[@"text"] length] == 0 && expected.count > 0
                && [expected.lastObject[@"text"] rangeOfString:@"\uFFFC"].location != NSNotFound;
            if (settledTail) got = [got subarrayWithRange:NSMakeRange(0, got.count - 1)];
            BOOL sameCount = got.count == expected.count;
            for (NSUInteger i = 0; i < MAX(got.count, expected.count) && differing.count < 20; i++) {
                if (i >= got.count || i >= expected.count || ![got[i][@"text"] isEqualToString:expected[i][@"text"]]) { [differing addObject:@(i)]; continue; }
                if ([formatted containsObject:@(i)]) continue;
                NSString *want = expected[i][@"key"];
                if ([want hasPrefix:@"new:"]) {
                    // A paragraph the edit added: its key can't be known, so its style is checked.
                    NSArray *parts = [want componentsSeparatedByString:@":"];
                    if (parts.count < 2 || ![got[i][@"style"] isEqualToString:parts[1]]) [differing addObject:@(i)];
                    continue;
                }
                NSString *fine = [expected[i][@"fine"] isKindOfClass:[NSString class]] ? expected[i][@"fine"] : @"";
                if (![got[i][@"key"] isEqualToString:want] || (fine.length && ![got[i][@"fine"] isEqualToString:fine])) [differing addObject:@(i)];
            }
            BOOL kept = [attachmentIdentifiers(now) isEqualToArray:attachmentsBefore];
            BOOL textOk = [now.string isEqualToString:after.string] || (settledTail && [now.string isEqualToString:[after.string stringByAppendingString:@"\n"]]);
            NSString *formatIssue = nil;
            for (NSDictionary *fm in merged) { formatIssue = formatProblem(now, got, fm); if (formatIssue) break; }
            NSMutableDictionary *r = [@{ @"attachmentsKept" : YN(kept), @"textMatches" : YN(textOk), @"differing" : differing, @"sameCount" : YN(sameCount), @"replicasAfter" : replicaCountOf(fn), @"cloudSync" : cloudSyncOf(fn) } mutableCopy];
            if (formatIssue) r[@"formatProblem"] = formatIssue;
            if (differing.count) {
                // What each side's key is built from, for the first few differing paragraphs, so a false difference can be told from a real one.
                NSArray *gotFull = editParagraphs(now, YES), *wantFull = editParagraphs(linkedAfter, YES);
                NSMutableArray *rows = [NSMutableArray array];
                for (NSNumber *n in differing) {
                    if (rows.count >= 5) break;
                    NSUInteger i = n.unsignedIntegerValue;
                    id g = i < gotFull.count ? gotFull[i] : nil, w = i < wantFull.count ? wantFull[i] : nil;
                    [rows addObject:@{
                        @"paragraph" : n,
                        @"textDiffers" : YN(!g || !w || ![g[@"text"] isEqualToString:w[@"text"]]),
                        @"expectedKey" : nn(w[@"key"]), @"savedKey" : nn(g[@"key"]),
                        @"expected" : nn(w[@"components"]), @"saved" : nn(g[@"components"]),
                    }];
                }
                r[@"verifyRows"] = rows;
            }
            return r;
        });
        BOOL ok = [check[@"textMatches"] boolValue] && [check[@"sameCount"] boolValue] && [check[@"attachmentsKept"] boolValue] && [check[@"differing"] count] == 0 && !check[@"formatProblem"];
        NSString *detail = ![check[@"attachmentsKept"] boolValue] ? @"The note's attachments did not read back as they were."
            : ![check[@"textMatches"] boolValue] ? @"The note's text did not read back as planned."
            : check[@"formatProblem"] ? check[@"formatProblem"]
            : [NSString stringWithFormat:@"These paragraphs did not read back as planned: %@.", [check[@"differing"] componentsJoinedByString:@", "]];
        NSMutableDictionary *result = [@{ @"id" : nn(noteURI(note)), @"changed" : @YES, @"hunks" : @(hunks.count), @"formatsApplied" : @(merged.count), @"linksAdded" : @(linksAdded) } mutableCopy];
        if (!ok) result[@"differingParagraphs"] = check[@"differing"];
        result[@"replicasAfter"] = check[@"replicasAfter"];
        result[@"cloudSync"] = check[@"cloudSync"];
        NSMutableDictionary *written = [writeResult(result, ok, detail) mutableCopy];
        // The components that build each paragraph's key, for the paragraphs that differ (at most 5).
        if (!ok) written[@"verifyDetail"] = @{ @"message" : detail, @"differingTotal" : @([check[@"differing"] count]), @"paragraphs" : check[@"verifyRows"] ?: @[] };
        return written;
    });
}

#pragma mark - Tables and attachments (notes_edit's object edits)

// notes_edit's set_cell, delete_attachment, move_attachment and insert_attachment, one per call, through Notes' own code.
// Read from the NotesShared runtime on macOS 27.3 (ObjC runtime and the selectors each method sends; no store opened):
//   set_cell           Notes' table editor saves a cell by merging its table document's archived data into the
//                      attachment (-[ICTableAttachmentViewController saveAttachmentChangesInBackground:]:
//                      updateAttachmentByMergingWithTableData:, regenerateTextContentInNote, regenerateTitle:snippet: when
//                      the table is in the title or snippet, markShareDirtyIfNeededWithReason:, updateChangeCountWithReason:,
//                      save). Here the cell is set with -[ICTable setAttributedString:columnIndex:rowIndex:] on a copy of the
//                      table's document opened for iMCP's replica, and merged in the same way.
//   delete_attachment  the attachment's character leaves the text, then +[ICAttachment deleteAttachment:], which is what
//                      -[ICAttachmentModel updateAttachmentMarkedForDeletionStateAttachmentIsInUse:NO] calls for an
//                      attachment no longer in use. It marks the row and its media; Notes removes them when it quits. The
//                      media file is copied to iMCP's backup folder first.
//   move_attachment    the same ICTTAttachment character goes in at the new place first and then leaves the old one, so
//                      the attachment is in the text throughout; a mark Notes puts on it is cleared before the save.
//   insert_attachment  -[ICNote addAttachmentWithFileURL:] (which copies the file into the note's media) and a marker in the
//                      text, as table.create does.
// Every one is checked in memory before the save and read back through a fresh context after it.

static BOOL isInlineUTI(NSString *u) { return [u hasPrefix:@"com.apple.notes.inlinetextattachment"]; }
static NSString *const kTableUTI = @"com.apple.notes.table";

/// The range in `body` that stands for the attachment `identifier`, or NSNotFound when the text doesn't hold it in one
/// place. It is usually one character; an image that Notes scripting added stands on two side by side, which count as
/// one place and move or go together.
static NSRange attachmentRangeIn(NSAttributedString *body, NSString *identifier) {
    __block NSRange found = NSMakeRange(NSNotFound, 0);
    __block NSUInteger places = 0;
    [body enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, body.length) options:0 usingBlock:^(id v, NSRange r, BOOL *stop) {
        (void)stop;
        if (!v) return;
        id ident = [v respondsToSelector:SEL_(attachmentIdentifier)] ? ((F0)objc_msgSend)(v, SEL_(attachmentIdentifier)) : nil;
        if (![ident isKindOfClass:[NSString class]] || ![ident isEqualToString:identifier]) return;
        if (places > 0 && r.location == NSMaxRange(found)) {
            found.length += r.length;
        } else {
            places += 1;
            found = r;
        }
    }];
    return places == 1 ? found : NSMakeRange(NSNotFound, 0);
}

/// One of the note's attachments, named by its identifier or its x-coredata:// id. Refuses one that isn't the note's,
/// or that is already marked for deletion.
static id noteAttachment(id note, id given, NSManagedObjectContext *m) {
    if (![given isKindOfClass:[NSString class]] || [given length] == 0) fail(@"invalid_request", @"The attachment's id is missing.");
    id att = nil;
    if ([given hasPrefix:@"x-coredata://"]) {
        NSURL *uri = [NSURL URLWithString:given];
        NSManagedObjectID *oid = uri ? [m.persistentStoreCoordinator managedObjectIDForURIRepresentation:uri] : nil;
        att = oid ? [m existingObjectWithID:oid error:nil] : nil;
        if (att && ![entityName(att) isEqualToString:@"ICAttachment"]) att = nil;
    } else {
        for (id a in allAttachmentsOf(note, m)) {
            if ([strVal(a, @"identifier") isEqualToString:given]) { att = a; break; }
        }
    }
    id owner = att ? safeValue(att, @"note") : nil;
    if (!owner || ![noteURI(owner) isEqualToString:noteURI(note)]) fail(@"attachment_not_found", @"The note has no attachment with that id. notes_structure lists each one's identifier (objects), and notes_list_attachments its x-coredata:// id.");
    if (boolVal(att, @"markedForDeletion")) fail(@"attachment_deleted", @"That attachment is already deleted.");
    return att;
}

/// The note's table at `index`, counted from 0 in the order of the text.
static id noteTableAt(id note, NSManagedObjectContext *m, NSUInteger index) {
    NSAttributedString *body = bodyOf(note);
    __block id hit = nil;
    __block NSUInteger n = 0;
    [body enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, body.length) options:0 usingBlock:^(id v, NSRange r, BOOL *stop) {
        (void)r;
        if (!v || ![attachmentUTI(v) isEqualToString:kTableUTI]) return;
        if (n++ == index) { hit = modelAttachment(v, m); *stop = YES; }
    }];
    if (!hit) fail(@"table_not_found", [NSString stringWithFormat:@"The note has %lu table%@, counted from 0.", (unsigned long)n, n == 1 ? @"" : @"s"]);
    return hit;
}

/// The text of the paragraph that holds `at`, without its line feed.
static NSRange paragraphAround(NSString *s, NSUInteger at) {
    NSUInteger start = at, end = at;
    while (start > 0 && [s characterAtIndex:start - 1] != '\n') start--;
    while (end < s.length && [s characterAtIndex:end] != '\n') end++;
    return NSMakeRange(start, end - start);
}

/// The number of the paragraph that holds `at`, counted as notes_edit counts them.
static NSUInteger paragraphNumberAt(NSString *s, NSUInteger at) {
    NSUInteger n = 0;
    for (NSUInteger i = 0; i < at && i < s.length; i++) if ([s characterAtIndex:i] == '\n') n++;
    return n;
}

/// The text of paragraph `index`, without its line feed, or NSNotFound when the note has no such paragraph.
static NSRange paragraphTextAt(NSString *s, NSUInteger index) {
    NSUInteger start = 0, n = 0;
    while (YES) {
        NSRange lf = [s rangeOfString:@"\n" options:NSLiteralSearch range:NSMakeRange(start, s.length - start)];
        NSUInteger end = lf.location == NSNotFound ? s.length : lf.location;
        if (n == index) return NSMakeRange(start, end - start);
        if (lf.location == NSNotFound) return NSMakeRange(NSNotFound, 0);
        n++;
        start = end + 1;
    }
}

/// What takes an attachment out of the text: its character, and when it is alone in its paragraph a line feed with it
/// (the one after it, or for the last paragraph the one before), so no empty paragraph is left behind.
static NSRange removalRange(NSString *s, NSRange att) {
    NSRange para = paragraphAround(s, att.location);
    if (para.location != att.location || para.length != att.length) return att;
    if (NSMaxRange(para) < s.length) return NSMakeRange(para.location, att.length + 1);
    if (para.location > 0) return NSMakeRange(para.location - 1, att.length + 1);
    return att;
}

/// Where an attachment's own paragraph goes: before paragraph `index` (at the start of its text, with the line feed
/// after the attachment), after it (at the end of its text, with the line feed before), or, for a negative index, at
/// the end of the note. `leading` says whether the line feed goes first.
static NSUInteger placeFor(NSString *s, NSInteger index, BOOL after, BOOL *leading) {
    if (index < 0) {
        *leading = s.length > 0 && ![s hasSuffix:@"\n"];
        return s.length;
    }
    NSRange para = paragraphTextAt(s, (NSUInteger)index);
    if (para.location == NSNotFound) fail(@"paragraph_not_found", @"The note has no paragraph with that index.");
    *leading = after;
    return after ? NSMaxRange(para) : para.location;
}

/// The paragraph style at `at`, or nil.
static id paragraphStyleAt(NSAttributedString *body, NSUInteger at) {
    return at < body.length ? [body attribute:paragraphStyleKey() atIndex:at effectiveRange:nil] : nil;
}

/// An attachment's own paragraph: its character with `attrs`, and a line feed before it (taking the paragraph style that
/// the paragraph it now ends has) or after it (taking the attachment's paragraph style).
static NSAttributedString *attachmentParagraph(NSDictionary *attrs, BOOL leading, id leadingStyle, NSUInteger marks) {
    NSMutableAttributedString *out = [NSMutableAttributedString new];
    id own = attrs[paragraphStyleKey()];
    NSString *chars = [@"" stringByPaddingToLength:MAX(marks, (NSUInteger)1) withString:@"￼" startingAtIndex:0];
    NSAttributedString *mark = [[NSAttributedString alloc] initWithString:chars attributes:attrs];
    if (leading) {
        [out appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:leadingStyle ? @{ paragraphStyleKey() : leadingStyle } : @{}]];
        [out appendAttributedString:mark];
    } else {
        [out appendAttributedString:mark];
        [out appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:own ? @{ paragraphStyleKey() : own } : @{}]];
    }
    return out;
}

static void replaceInNote(id note, NSRange r, NSAttributedString *with) {
    SEL sel = SEL_(replaceCharactersInRange:withAttributedString:options:error:);
    need(note, sel);
    NSError *e = nil;
    if (!((BReplace)objc_msgSend)(note, sel, r, with, 0, &e)) fail(@"edit_failed", [@"Notes refused the edit: " stringByAppendingString:errText(e)]);
}

/// Whether the note's text in memory is `want`, with the attachments `ids` in that order. Notes may end a note that ends
/// in an attachment with a line feed of its own.
static BOOL bodyIs(NSAttributedString *body, NSString *want, NSArray *ids) {
    BOOL text = [body.string isEqualToString:want] || [body.string isEqualToString:[want stringByAppendingString:@"\n"]];
    return text && [attachmentIdentifiers(body) isEqualToArray:ids];
}

/// Clears a mark Notes put on one attachment and its media. Returns whether there was one.
static BOOL unmarkAttachment(id att) {
    id media = safeValue(att, @"media");
    BOOL marked = boolVal(att, @"markedForDeletion"), mediaMarked = media && boolVal(media, @"markedForDeletion");
    if (marked) {
        undeleteObject(att, NSClassFromString(@"ICAttachment"), SEL_(undeleteAttachment:));
        if ([att respondsToSelector:SEL_(undeleteAttachmentPreviewImages)]) sendV0(att, SEL_(undeleteAttachmentPreviewImages));
    }
    if (mediaMarked) undeleteObject(media, NSClassFromString(@"ICMedia"), SEL_(undeleteMedia:));
    return marked || mediaMarked;
}

/// The note as saved: its text, the identifiers of its attachments in order, and whether `attachment` is marked.
static NSDictionary *savedState(id note, NSManagedObjectID *attachment) {
    return readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
        NSAttributedString *now = bodyOf(fn);
        id fa = attachment ? [f existingObjectWithID:attachment error:nil] : nil;
        id media = fa ? safeValue(fa, @"media") : nil;
        return @{
            @"text" : now.string, @"ids" : attachmentIdentifiers(now), @"exists" : YN(fa != nil),
            @"marked" : YN(fa && (boolVal(fa, @"markedForDeletion") || (media && boolVal(media, @"markedForDeletion")))),
            @"rows" : nn(fa && [strVal(fa, @"typeUTI") isEqualToString:kTableUTI] ? tableRows(fa) : nil),
            @"replicasAfter" : replicaCountOf(fn), @"cloudSync" : cloudSyncOf(fn),
        };
    });
}

/// Whether two tables' text is the same, cell for cell.
static BOOL isEqualRows(id rows, NSArray *expected) {
    return [rows isKindOfClass:[NSArray class]] && [rows isEqual:expected];
}

static BOOL savedTextIs(NSDictionary *saved, NSString *want) {
    return [saved[@"text"] isEqualToString:want] || [saved[@"text"] isEqualToString:[want stringByAppendingString:@"\n"]];
}

static NSDictionary *describeAttachment(id att, NSString *s, NSRange at) {
    id media = safeValue(att, @"media");
    NSString *name = strVal(att, @"title") ?: (media ? strVal(media, @"filename") : nil);
    return @{
        @"identifier" : nn(strVal(att, @"identifier")), @"id" : nn(noteURI(att)), @"uti" : nn(strVal(att, @"typeUTI")),
        @"name" : nn(name), @"paragraph" : at.location == NSNotFound ? [NSNull null] : @(paragraphNumberAt(s, at.location)),
    };
}

/// set_cell: one cell of a table, the rest of the note and the table as they were.
static NSDictionary *editTableCell(id note, NSManagedObjectContext *m, NSDictionary *args, BOOL dry) {
    id att = [args[@"attachment"] isKindOfClass:[NSString class]] ? noteAttachment(note, args[@"attachment"], m) : noteTableAt(note, m, [args[@"table"] unsignedIntegerValue]);
    if (![strVal(att, @"typeUTI") isEqualToString:kTableUTI]) fail(@"not_a_table", @"That attachment is not a table.");
    NSArray *rows = tableRows(att);
    if (!rows) fail(@"notes_private_changed", @"The table could not be read.");
    NSUInteger row = [args[@"row"] unsignedIntegerValue], column = [args[@"column"] unsignedIntegerValue];
    NSUInteger columns = rows.count ? [rows[0] count] : 0;
    if (row >= rows.count || column >= columns) fail(@"cell_not_found", [NSString stringWithFormat:@"The table has %lu rows and %lu columns, each counted from 0.", (unsigned long)rows.count, (unsigned long)columns]);
    NSString *text = [args[@"text"] isKindOfClass:[NSString class]] ? args[@"text"] : nil;
    if (!text) fail(@"invalid_request", @"set_cell needs the cell's text.");
    NSMutableArray *expected = [NSMutableArray array];
    for (NSArray *r in rows) [expected addObject:[r mutableCopy]];
    expected[row][column] = text;
    NSString *s = bodyOf(note).string;
    NSMutableDictionary *out = [@{
        @"id" : nn(noteURI(note)), @"op" : @"set_cell", @"attachment" : describeAttachment(att, s, attachmentRangeIn(bodyOf(note), strVal(att, @"identifier") ?: @"")),
        @"row" : @(row), @"column" : @(column), @"before" : rows[row][column], @"after" : text,
        @"rowCount" : @(rows.count), @"columnCount" : @(columns), @"tableBefore" : rows,
    } mutableCopy];
    if (dry) return out;

    NSString *replicaText = [args[@"replicaID"] isKindOfClass:[NSString class]] ? args[@"replicaID"] : nil;
    NSUUID *replica = replicaText ? [[NSUUID alloc] initWithUUIDString:replicaText] : nil;
    if (!replica) fail(@"invalid_request", @"An edit needs the replica identity to attribute it to.");
    if ([att respondsToSelector:SEL_(setCurrentReplicaID:)]) sendV1(att, SEL_(setCurrentReplicaID:), replica);
    id model = [att respondsToSelector:SEL_(tableModel)] ? send0(att, SEL_(tableModel)) : nil;
    need(model, SEL_(updateAttachmentByMergingWithTableData:));
    id data = send0(att, SEL_(mergeableData));
    if (![data isKindOfClass:[NSData class]] || [(NSData *)data length] == 0) fail(@"notes_private_changed", @"The table has no stored document to edit.");
    id doc = allocInit2(cls(@"ICTableVersionedDocument"), SEL_(initWithData:replicaID:), data, replica);
    id table = doc ? send0(doc, SEL_(table)) : nil;
    if (!table) fail(@"notes_private_changed", @"Notes could not open the table's document.");
    if (((UL0)objc_msgSend)(table, SEL_(rowCount)) != rows.count || ((UL0)objc_msgSend)(table, SEL_(columnCount)) != columns) fail(@"stale", kStaleMessage);
    NSUInteger linksAdded = 0;
    NSAttributedString *cell = linkedFor(args, [[NSAttributedString alloc] initWithString:text], &linksAdded);
    need(table, SEL_(setAttributedString:columnIndex:rowIndex:));
    ((void (*)(id, SEL, id, NSUInteger, NSUInteger))objc_msgSend)(table, SEL_(setAttributedString:columnIndex:rowIndex:), cell, column, row);
    id archived = send0(send0(table, SEL_(document)), SEL_(archivedData));
    if (![archived isKindOfClass:[NSData class]]) fail(@"notes_private_changed", @"Notes gave no data for the edited table.");
    sendV1(model, SEL_(updateAttachmentByMergingWithTableData:), archived);
    if ([model respondsToSelector:SEL_(regenerateTextContentInNote)]) sendV0(model, SEL_(regenerateTextContentInNote));
    if ([att respondsToSelector:SEL_(isInNoteTitleOrSnippet)] && sendB0(att, SEL_(isInNoteTitleOrSnippet)) && [note respondsToSelector:SEL_(regenerateTitle:snippet:)]) {
        ((BOOL (*)(id, SEL, BOOL, BOOL))objc_msgSend)(note, SEL_(regenerateTitle:snippet:), YES, YES);
    }
    if ([note respondsToSelector:SEL_(markShareDirtyIfNeededWithReason:)]) ((V1)objc_msgSend)(note, SEL_(markShareDirtyIfNeededWithReason:), @"Edited table");
    markChanged(note, @"Edited table");
    if (!isEqualRows(tableRows(att), expected)) {
        rollbackSharedContext();
        fail(@"verify_failed", @"The table, as the edit left it in memory, did not have the new cell with every other cell unchanged, so nothing was saved.");
    }
    saveContext(m);
    NSDictionary *saved = savedState(note, [att objectID]);
    BOOL ok = isEqualRows(saved[@"rows"], expected) && ![saved[@"marked"] boolValue] && savedTextIs(saved, s);
    [out removeObjectForKey:@"tableBefore"];
    out[@"changed"] = @YES;
    out[@"linksAdded"] = @(linksAdded);
    out[@"replicasAfter"] = saved[@"replicasAfter"];
    out[@"cloudSync"] = saved[@"cloudSync"];
    return writeResult(out, ok, @"The table did not read back with the new cell and every other cell, and the note's text, unchanged.");
}

/// insert_rows: new rows in a table, before row `at` (or after the last row when `at` is missing), with every other
/// cell, and the note's text, as they were. Rows go in with -[CRTable insertRowAtIndex:] and their cells with
/// -[ICTable setAttributedString:columnIndex:rowIndex:], on a copy of the table's document opened for iMCP's replica,
/// merged into the attachment as set_cell merges a cell.
static NSDictionary *insertTableRows(id note, NSManagedObjectContext *m, NSDictionary *args, BOOL dry) {
    id att = [args[@"attachment"] isKindOfClass:[NSString class]] ? noteAttachment(note, args[@"attachment"], m) : noteTableAt(note, m, [args[@"table"] unsignedIntegerValue]);
    if (![strVal(att, @"typeUTI") isEqualToString:kTableUTI]) fail(@"not_a_table", @"That attachment is not a table.");
    NSArray *rows = tableRows(att);
    if (!rows) fail(@"notes_private_changed", @"The table could not be read.");
    NSUInteger columns = rows.count ? [rows[0] count] : 0;
    NSArray *adding = [args[@"rows"] isKindOfClass:[NSArray class]] ? args[@"rows"] : nil;
    if (adding.count == 0) fail(@"invalid_rows", @"insert_rows needs rows.");
    for (id r in adding) {
        if (![r isKindOfClass:[NSArray class]] || [r count] != columns) fail(@"invalid_rows", [NSString stringWithFormat:@"Every new row needs %lu cells, one for each of the table's columns.", (unsigned long)columns]);
        for (id cell in r) if (![cell isKindOfClass:[NSString class]]) fail(@"invalid_rows", @"Every cell must be a string.");
    }
    if (rows.count + adding.count > 1000) fail(@"invalid_rows", @"A table can have at most 1000 rows.");
    NSUInteger at = [args[@"at"] isKindOfClass:[NSNumber class]] ? [args[@"at"] unsignedIntegerValue] : rows.count;
    if (at > rows.count) fail(@"row_not_found", [NSString stringWithFormat:@"The table has %lu rows, counted from 0; at can be 0 to %lu.", (unsigned long)rows.count, (unsigned long)rows.count]);
    NSMutableArray *expected = [rows mutableCopy];
    [expected insertObjects:adding atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(at, adding.count)]];
    NSString *s = bodyOf(note).string;
    NSMutableDictionary *out = [@{
        @"id" : nn(noteURI(note)), @"op" : @"insert_rows", @"attachment" : describeAttachment(att, s, attachmentRangeIn(bodyOf(note), strVal(att, @"identifier") ?: @"")),
        @"at" : @(at), @"rowsAdded" : @(adding.count), @"rowCountBefore" : @(rows.count), @"columnCount" : @(columns), @"tableBefore" : rows,
    } mutableCopy];
    if (dry) {
        out[@"tableAfter"] = expected;
        return out;
    }

    NSString *replicaText = [args[@"replicaID"] isKindOfClass:[NSString class]] ? args[@"replicaID"] : nil;
    NSUUID *replica = replicaText ? [[NSUUID alloc] initWithUUIDString:replicaText] : nil;
    if (!replica) fail(@"invalid_request", @"An edit needs the replica identity to attribute it to.");
    if ([att respondsToSelector:SEL_(setCurrentReplicaID:)]) sendV1(att, SEL_(setCurrentReplicaID:), replica);
    id model = [att respondsToSelector:SEL_(tableModel)] ? send0(att, SEL_(tableModel)) : nil;
    need(model, SEL_(updateAttachmentByMergingWithTableData:));
    id data = send0(att, SEL_(mergeableData));
    if (![data isKindOfClass:[NSData class]] || [(NSData *)data length] == 0) fail(@"notes_private_changed", @"The table has no stored document to edit.");
    id doc = allocInit2(cls(@"ICTableVersionedDocument"), SEL_(initWithData:replicaID:), data, replica);
    id table = doc ? send0(doc, SEL_(table)) : nil;
    if (!table) fail(@"notes_private_changed", @"Notes could not open the table's document.");
    if (((UL0)objc_msgSend)(table, SEL_(rowCount)) != rows.count || ((UL0)objc_msgSend)(table, SEL_(columnCount)) != columns) fail(@"stale", kStaleMessage);
    need(table, SEL_(insertRowAtIndex:));
    need(table, SEL_(setAttributedString:columnIndex:rowIndex:));
    NSUInteger linksAdded = 0;
    for (NSUInteger i = 0; i < adding.count; i++) {
        NSUInteger row = at + i;
        id rowID = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(table, SEL_(insertRowAtIndex:), row);
        if (!rowID || ((UL0)objc_msgSend)(table, SEL_(rowCount)) != rows.count + i + 1) fail(@"notes_private_changed", @"Notes did not add the row.");
        NSArray *cells = adding[i];
        for (NSUInteger c = 0; c < columns; c++) {
            NSString *text = cells[c];
            if (text.length == 0) continue;
            NSUInteger added = 0;
            NSAttributedString *cell = linkedFor(args, [[NSAttributedString alloc] initWithString:text], &added);
            linksAdded += added;
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger))objc_msgSend)(table, SEL_(setAttributedString:columnIndex:rowIndex:), cell, c, row);
        }
    }
    id archived = send0(send0(table, SEL_(document)), SEL_(archivedData));
    if (![archived isKindOfClass:[NSData class]]) fail(@"notes_private_changed", @"Notes gave no data for the edited table.");
    sendV1(model, SEL_(updateAttachmentByMergingWithTableData:), archived);
    if ([model respondsToSelector:SEL_(regenerateTextContentInNote)]) sendV0(model, SEL_(regenerateTextContentInNote));
    if ([att respondsToSelector:SEL_(isInNoteTitleOrSnippet)] && sendB0(att, SEL_(isInNoteTitleOrSnippet)) && [note respondsToSelector:SEL_(regenerateTitle:snippet:)]) {
        ((BOOL (*)(id, SEL, BOOL, BOOL))objc_msgSend)(note, SEL_(regenerateTitle:snippet:), YES, YES);
    }
    if ([note respondsToSelector:SEL_(markShareDirtyIfNeededWithReason:)]) ((V1)objc_msgSend)(note, SEL_(markShareDirtyIfNeededWithReason:), @"Edited table");
    markChanged(note, @"Edited table");
    if (!isEqualRows(tableRows(att), expected)) {
        rollbackSharedContext();
        fail(@"verify_failed", @"The table, as the edit left it in memory, did not have the new rows with every other cell unchanged, so nothing was saved.");
    }
    saveContext(m);
    NSDictionary *saved = savedState(note, [att objectID]);
    BOOL ok = isEqualRows(saved[@"rows"], expected) && ![saved[@"marked"] boolValue] && savedTextIs(saved, s);
    [out removeObjectForKey:@"tableBefore"];
    out[@"changed"] = @YES;
    out[@"rowCount"] = @(expected.count);
    out[@"linksAdded"] = @(linksAdded);
    out[@"replicasAfter"] = saved[@"replicasAfter"];
    out[@"cloudSync"] = saved[@"cloudSync"];
    return writeResult(out, ok, @"The table did not read back with the new rows and every other cell, and the note's text, unchanged.");
}

/// delete_row: one row out of a table, every other cell and the note's text as they were. The row goes out with
/// -[CRTable removeRowAtIndex:], on a copy of the table's document opened for iMCP's replica, merged into the
/// attachment as set_cell and insert_rows merge theirs. By key and value (the Notes engine's delete-table-row
/// form) it additionally needs a two-column table that is the note's only attachment, and exactly one row with
/// those two cells.
static NSDictionary *deleteTableRow(id note, NSManagedObjectContext *m, NSDictionary *args, BOOL dry) {
    id att = [args[@"attachment"] isKindOfClass:[NSString class]] ? noteAttachment(note, args[@"attachment"], m) : noteTableAt(note, m, [args[@"table"] unsignedIntegerValue]);
    if (![strVal(att, @"typeUTI") isEqualToString:kTableUTI]) fail(@"not_a_table", @"That attachment is not a table.");
    NSArray *rows = tableRows(att);
    if (!rows) fail(@"notes_private_changed", @"The table could not be read.");
    NSUInteger columns = rows.count ? [rows[0] count] : 0;
    NSString *s = bodyOf(note).string;
    NSUInteger row = 0;
    BOOL byKey = NO;
    if ([args[@"row"] isKindOfClass:[NSNumber class]]) {
        row = [args[@"row"] unsignedIntegerValue];
        if (row >= rows.count) fail(@"row_not_found", [NSString stringWithFormat:@"The table has %lu rows, counted from 0.", (unsigned long)rows.count]);
    } else {
        byKey = YES;
        NSString *key = [args[@"key"] isKindOfClass:[NSString class]] ? args[@"key"] : nil;
        NSString *value = [args[@"value"] isKindOfClass:[NSString class]] ? args[@"value"] : @"";
        if (!key.length) fail(@"invalid_request", @"delete_row by key needs the row's key text.");
        if (columns != 2) fail(@"selector_conflict", @"Deleting a row by key and value works only on a two-column table.");
        NSString *ident = strVal(att, @"identifier") ?: @"";
        NSArray *ids = attachmentIdentifiers(bodyOf(note));
        if (ids.count != 1 || ![ids[0] isEqualToString:ident]) fail(@"selector_conflict", @"Deleting a row by key and value works only when the table is the note's only attachment.");
        NSMutableArray *hits = [NSMutableArray array];
        for (NSUInteger i = 0; i < rows.count; i++) {
            if ([rows[i][0] isEqualToString:key] && [rows[i][1] isEqualToString:value]) [hits addObject:@(i)];
        }
        if (hits.count == 0) fail(@"row_not_found", @"No row has that key and value.");
        if (hits.count > 1) fail(@"ambiguous_row", @"More than one row has that key and value. Use row.");
        row = [hits[0] unsignedIntegerValue];
    }
    if (rows.count < 2) fail(@"invalid_rows", @"A table keeps at least one row, so its only row cannot be deleted.");
    NSMutableArray *expected = [rows mutableCopy];
    [expected removeObjectAtIndex:row];
    NSMutableDictionary *out = [@{
        @"id" : nn(noteURI(note)), @"op" : @"delete_row", @"attachment" : describeAttachment(att, s, attachmentRangeIn(bodyOf(note), strVal(att, @"identifier") ?: @"")),
        @"row" : @(row), @"rowCountBefore" : @(rows.count), @"columnCount" : @(columns), @"tableBefore" : rows,
    } mutableCopy];
    if (byKey) { out[@"key"] = args[@"key"] ?: @""; out[@"value"] = args[@"value"] ?: @""; }
    if (dry) {
        out[@"tableAfter"] = expected;
        return out;
    }

    NSString *replicaText = [args[@"replicaID"] isKindOfClass:[NSString class]] ? args[@"replicaID"] : nil;
    NSUUID *replica = replicaText ? [[NSUUID alloc] initWithUUIDString:replicaText] : nil;
    if (!replica) fail(@"invalid_request", @"An edit needs the replica identity to attribute it to.");
    if ([att respondsToSelector:SEL_(setCurrentReplicaID:)]) sendV1(att, SEL_(setCurrentReplicaID:), replica);
    id model = [att respondsToSelector:SEL_(tableModel)] ? send0(att, SEL_(tableModel)) : nil;
    need(model, SEL_(updateAttachmentByMergingWithTableData:));
    id data = send0(att, SEL_(mergeableData));
    if (![data isKindOfClass:[NSData class]] || [(NSData *)data length] == 0) fail(@"notes_private_changed", @"The table has no stored document to edit.");
    id doc = allocInit2(cls(@"ICTableVersionedDocument"), SEL_(initWithData:replicaID:), data, replica);
    id table = doc ? send0(doc, SEL_(table)) : nil;
    if (!table) fail(@"notes_private_changed", @"Notes could not open the table's document.");
    if (((UL0)objc_msgSend)(table, SEL_(rowCount)) != rows.count || ((UL0)objc_msgSend)(table, SEL_(columnCount)) != columns) fail(@"stale", kStaleMessage);
    need(table, SEL_(removeRowAtIndex:));
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(table, SEL_(removeRowAtIndex:), row);
    if (((UL0)objc_msgSend)(table, SEL_(rowCount)) != rows.count - 1) fail(@"notes_private_changed", @"Notes did not remove the row.");
    id archived = send0(send0(table, SEL_(document)), SEL_(archivedData));
    if (![archived isKindOfClass:[NSData class]]) fail(@"notes_private_changed", @"Notes gave no data for the edited table.");
    sendV1(model, SEL_(updateAttachmentByMergingWithTableData:), archived);
    if ([model respondsToSelector:SEL_(regenerateTextContentInNote)]) sendV0(model, SEL_(regenerateTextContentInNote));
    if ([att respondsToSelector:SEL_(isInNoteTitleOrSnippet)] && sendB0(att, SEL_(isInNoteTitleOrSnippet)) && [note respondsToSelector:SEL_(regenerateTitle:snippet:)]) {
        ((BOOL (*)(id, SEL, BOOL, BOOL))objc_msgSend)(note, SEL_(regenerateTitle:snippet:), YES, YES);
    }
    if ([note respondsToSelector:SEL_(markShareDirtyIfNeededWithReason:)]) ((V1)objc_msgSend)(note, SEL_(markShareDirtyIfNeededWithReason:), @"Deleted table row");
    markChanged(note, @"Deleted table row");
    if (!isEqualRows(tableRows(att), expected)) {
        rollbackSharedContext();
        fail(@"verify_failed", @"The table, as the edit left it in memory, did not have the row removed with every other cell unchanged, so nothing was saved.");
    }
    saveContext(m);
    NSDictionary *saved = savedState(note, [att objectID]);
    BOOL ok = isEqualRows(saved[@"rows"], expected) && ![saved[@"marked"] boolValue] && savedTextIs(saved, s);
    [out removeObjectForKey:@"tableBefore"];
    out[@"changed"] = @YES;
    out[@"rowCount"] = @(expected.count);
    out[@"replicasAfter"] = saved[@"replicasAfter"];
    out[@"cloudSync"] = saved[@"cloudSync"];
    return writeResult(out, ok, @"The table did not read back with the row deleted and every other cell, and the note's text, unchanged.");
}

/// delete_attachment: the attachment leaves the text and is deleted as Notes deletes one that is no longer in use.
static NSDictionary *deleteNoteAttachment(id note, NSManagedObjectContext *m, NSDictionary *args, NSAttributedString *before, BOOL dry) {
    id att = noteAttachment(note, args[@"attachment"], m);
    NSString *ident = strVal(att, @"identifier") ?: @"", *uti = strVal(att, @"typeUTI") ?: @"";
    if (isInlineUTI(uti)) fail(@"inline_attachment", @"That is a tag, mention or note link in the text, which delete_attachment doesn't remove. Use notes_native_tags for a tag.");
    NSRange at = attachmentRangeIn(before, ident);
    if (at.location == NSNotFound) fail(@"attachment_not_in_text", @"That attachment is not in the note's text exactly once (it may be part of a gallery or a scan), so it can't be deleted on its own.");
    NSRange gone = removalRange(before.string, at);
    NSMutableAttributedString *plan = [before mutableCopy];
    [plan deleteCharactersInRange:gone];
    NSMutableDictionary *out = [@{
        @"id" : nn(noteURI(note)), @"op" : @"delete_attachment", @"attachment" : describeAttachment(att, before.string, at),
        @"removesParagraph" : YN(gone.length > 1),
    } mutableCopy];
    if ([uti isEqualToString:kTableUTI]) out[@"tableRows"] = nn(tableRows(att));
    if (dry) return out;

    // Its file first, into iMCP's backup folder, so the delete can be put right by hand.
    id media = safeValue(att, @"media");
    id mediaURL = media && [media respondsToSelector:SEL_(mediaURL)] ? send0(media, SEL_(mediaURL)) : nil;
    if ([mediaURL isKindOfClass:[NSURL class]] && [mediaURL isFileURL] && [[NSFileManager defaultManager] fileExistsAtPath:[mediaURL path]]) {
        NSString *folder = [args[@"backupFolder"] isKindOfClass:[NSString class]] ? args[@"backupFolder"] : nil;
        if (!folder.length) fail(@"invalid_request", @"A delete needs the folder to back the attachment's file up to.");
        NSURL *dest = [[NSURL fileURLWithPath:folder isDirectory:YES] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@", ident, [mediaURL lastPathComponent]]];
        NSError *e = nil;
        if (![[NSFileManager defaultManager] copyItemAtURL:mediaURL toURL:dest error:&e]) fail(@"backup_failed", [@"The attachment's file could not be backed up first, so nothing was changed: " stringByAppendingString:errText(e)]);
        out[@"fileBackup"] = dest.path;
    }
    Class attachmentClass = cls(@"ICAttachment");
    need(attachmentClass, SEL_(deleteAttachment:));
    useEditReplica(note, args);
    replaceInNote(note, gone, [[NSAttributedString alloc] initWithString:@""]);
    ((V1)objc_msgSend)(attachmentClass, SEL_(deleteAttachment:), att);
    markChanged(note, @"Deleted attachment");
    if (!bodyIs(bodyOf(note), plan.string, attachmentIdentifiers(plan))) {
        rollbackSharedContext();
        fail(@"verify_failed", @"The note, as the delete left it in memory, did not have the planned text with every other attachment in place, so nothing was saved.");
    }
    saveContext(m);
    NSDictionary *saved = savedState(note, [att objectID]);
    BOOL gonePlanned = ![saved[@"exists"] boolValue] || [saved[@"marked"] boolValue];
    BOOL ok = savedTextIs(saved, plan.string) && [saved[@"ids"] isEqualToArray:attachmentIdentifiers(plan)] && gonePlanned;
    out[@"changed"] = @YES;
    out[@"markedForDeletion"] = saved[@"marked"];
    out[@"replicasAfter"] = saved[@"replicasAfter"];
    out[@"cloudSync"] = saved[@"cloudSync"];
    return writeResult(out, ok, @"The note did not read back without the attachment and with every other attachment in place.");
}

/// move_attachment: the attachment becomes its own paragraph before or after another paragraph.
static NSDictionary *moveNoteAttachment(id note, NSManagedObjectContext *m, NSDictionary *args, NSAttributedString *before, BOOL dry) {
    id att = noteAttachment(note, args[@"attachment"], m);
    NSString *ident = strVal(att, @"identifier") ?: @"", *uti = strVal(att, @"typeUTI") ?: @"";
    if (isInlineUTI(uti)) fail(@"inline_attachment", @"That is a tag, mention or note link in the text, which moves with text edits, not move_attachment.");
    NSString *s = before.string;
    NSRange at = attachmentRangeIn(before, ident);
    if (at.location == NSNotFound) fail(@"attachment_not_in_text", @"That attachment is not in the note's text exactly once (it may be part of a gallery or a scan), so it can't be moved on its own.");
    if (![args[@"paragraph"] isKindOfClass:[NSNumber class]]) fail(@"invalid_request", @"move_attachment needs the paragraph to move it next to.");
    NSInteger target = [args[@"paragraph"] integerValue];
    BOOL after = [args[@"after"] boolValue];
    NSUInteger from = paragraphNumberAt(s, at.location);
    BOOL alone = paragraphAround(s, at.location).length == at.length;
    if (alone && ((NSUInteger)target == from || (after && (NSUInteger)target + 1 == from) || (!after && (NSUInteger)target == from + 1))) {
        fail(@"nothing_to_move", @"The attachment is already there.");
    }
    BOOL leading = NO;
    NSUInteger point = placeFor(s, target, after, &leading);
    NSRange gone = removalRange(s, at);
    if (point > gone.location && point < NSMaxRange(gone)) fail(@"nothing_to_move", @"The attachment can't move inside its own place.");
    NSMutableDictionary *attrs = [[before attributesAtIndex:at.location effectiveRange:nil] mutableCopy];
    [attrs removeObjectForKey:@"TTTimestamp"];
    NSRange targetText = paragraphTextAt(s, (NSUInteger)target);
    id leadingStyle = paragraphStyleAt(before, targetText.length ? targetText.location : NSMaxRange(targetText));
    NSAttributedString *put = attachmentParagraph(attrs, leading, leadingStyle, at.length);
    NSUInteger shift = point <= gone.location ? put.length : 0;
    NSMutableAttributedString *plan = [before mutableCopy];
    [plan replaceCharactersInRange:NSMakeRange(point, 0) withAttributedString:put];
    [plan deleteCharactersInRange:NSMakeRange(gone.location + shift, gone.length)];
    NSRange landed = attachmentRangeIn(plan, ident);
    NSMutableDictionary *out = [@{
        @"id" : nn(noteURI(note)), @"op" : @"move_attachment", @"attachment" : describeAttachment(att, s, at),
        @"toParagraph" : landed.location == NSNotFound ? [NSNull null] : @(paragraphNumberAt(plan.string, landed.location)),
    } mutableCopy];
    if (plan.string.length < 4000) out[@"resultText"] = plan.string;
    if (dry) return out;

    useEditReplica(note, args);
    // In first, then out, so the attachment is in the text the whole time.
    replaceInNote(note, NSMakeRange(point, 0), put);
    replaceInNote(note, NSMakeRange(gone.location + shift, gone.length), [[NSAttributedString alloc] initWithString:@""]);
    BOOL cleared = unmarkAttachment(att);
    markChanged(note, @"Moved attachment");
    if (!bodyIs(bodyOf(note), plan.string, attachmentIdentifiers(plan))) {
        rollbackSharedContext();
        fail(@"verify_failed", @"The note, as the move left it in memory, did not have the planned text with every attachment in place, so nothing was saved.");
    }
    saveContext(m);
    NSDictionary *saved = savedState(note, [att objectID]);
    BOOL ok = savedTextIs(saved, plan.string) && [saved[@"ids"] isEqualToArray:attachmentIdentifiers(plan)] && [saved[@"exists"] boolValue] && ![saved[@"marked"] boolValue];
    out[@"changed"] = @YES;
    out[@"markCleared"] = YN(cleared);
    out[@"replicasAfter"] = saved[@"replicasAfter"];
    out[@"cloudSync"] = saved[@"cloudSync"];
    return writeResult(out, ok, @"The note did not read back with the attachment in its new place, unmarked, and every other attachment in place.");
}

/// insert_attachment: a file becomes a new attachment in its own paragraph.
static NSDictionary *insertNoteAttachment(id note, NSManagedObjectContext *m, NSDictionary *args, NSAttributedString *before, BOOL dry) {
    (void)m;
    NSString *path = [args[@"path"] isKindOfClass:[NSString class]] ? args[@"path"] : nil;
    BOOL isDirectory = NO;
    if (!path.length || ![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDirectory] || isDirectory) fail(@"invalid_request", @"The file to attach is missing.");
    NSString *s = before.string;
    NSInteger target = [args[@"paragraph"] isKindOfClass:[NSNumber class]] ? [args[@"paragraph"] integerValue] : -1;
    BOOL after = [args[@"after"] boolValue], leading = NO;
    NSUInteger point = placeFor(s, target, after, &leading);
    NSRange targetText = target >= 0 ? paragraphTextAt(s, (NSUInteger)target) : NSMakeRange(NSNotFound, 0);
    id leadingStyle = targetText.location == NSNotFound ? paragraphStyleAt(before, s.length ? s.length - 1 : 0) : paragraphStyleAt(before, targetText.length ? targetText.location : NSMaxRange(targetText));
    NSDictionary *fileAttrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    NSMutableDictionary *out = [@{
        @"id" : nn(noteURI(note)), @"op" : @"insert_attachment", @"file" : path.lastPathComponent,
        @"size" : nn(fileAttrs[NSFileSize]), @"paragraphBefore" : @(target), @"after" : YN(after),
    } mutableCopy];
    if (dry) return out;

    if ([note respondsToSelector:SEL_(canAddAttachment)] && !sendB0(note, SEL_(canAddAttachment))) fail(@"attachment_limit", @"Notes won't add another attachment to this note.");
    need(note, SEL_(addAttachmentWithFileURL:));
    useEditReplica(note, args);
    id att = send1(note, SEL_(addAttachmentWithFileURL:), [NSURL fileURLWithPath:path]);
    if (!att) fail(@"attach_failed", @"Notes would not add the file.");
    NSString *ident = strVal(att, @"identifier"), *uti = strVal(att, @"typeUTI");
    if (!ident.length) fail(@"notes_private_changed", @"Notes gave the new attachment no identifier.");
    id marker = allocInit0(cls(@"ICTTAttachment"), SEL_(init));
    need(marker, SEL_(setAttachmentIdentifier:));
    need(marker, SEL_(setAttachmentUTI:));
    ((V1)objc_msgSend)(marker, SEL_(setAttachmentIdentifier:), ident);
    ((V1)objc_msgSend)(marker, SEL_(setAttachmentUTI:), uti.length ? uti : @"public.data");
    NSAttributedString *put = attachmentParagraph(@{ NSAttachmentAttributeName : marker }, leading, leadingStyle, 1);
    // At the very end of a note that ends in a line feed, the attachment needs no line feed of its own.
    if (target < 0 && !leading) put = [[NSAttributedString alloc] initWithString:@"￼" attributes:@{ NSAttachmentAttributeName : marker }];
    NSMutableAttributedString *plan = [before mutableCopy];
    [plan replaceCharactersInRange:NSMakeRange(point, 0) withAttributedString:put];
    replaceInNote(note, NSMakeRange(point, 0), put);
    markChanged(att, @"Added attachment");
    markChanged(note, @"Added attachment");
    if (!bodyIs(bodyOf(note), plan.string, attachmentIdentifiers(plan))) {
        rollbackSharedContext();
        fail(@"verify_failed", @"The note, as the insert left it in memory, did not have the new attachment where planned with every other attachment in place, so nothing was saved.");
    }
    saveContext(m);
    NSDictionary *saved = savedState(note, [att objectID]);
    BOOL ok = savedTextIs(saved, plan.string) && [saved[@"ids"] isEqualToArray:attachmentIdentifiers(plan)] && [saved[@"exists"] boolValue] && ![saved[@"marked"] boolValue];
    NSRange landed = attachmentRangeIn(plan, ident);
    out[@"changed"] = @YES;
    out[@"attachment"] = describeAttachment(att, plan.string, landed);
    out[@"replicasAfter"] = saved[@"replicasAfter"];
    out[@"cloudSync"] = saved[@"cloudSync"];
    return writeResult(out, ok, @"The note did not read back with the new attachment in place and every other attachment kept.");
}

#pragma mark - Prune an orphan table (prune_table)

/// A canonical-JSON digest, as the engine's editCanonicalJSONObjectDigest.
static NSString *pruneCanonicalDigest(id object) {
    if (!object || ![NSJSONSerialization isValidJSONObject:object]) return nil;
    NSError *e = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:&e];
    return data && !e ? sha256OfData(data) : nil;
}

/// One attachment's fingerprint, as the engine's editTrimAttachmentFingerprint
/// builds it for a table: identity, UTI, deletion mark, parent, and digests of
/// its stored payload (a table's payload is its mergeableData; it has no media
/// file, so its asset digests are empty).
static NSDictionary *pruneAttachmentFingerprint(id att) {
    NSMutableDictionary *fp = [NSMutableDictionary dictionary];
    NSString *ident = strVal(att, @"identifier");
    if (ident.length) fp[@"identifier"] = ident;
    NSString *uti = strVal(att, @"typeUTI");
    if ([uti isKindOfClass:[NSString class]]) fp[@"typeUTI"] = uti;
    fp[@"markedForDeletion"] = @(boolVal(att, @"markedForDeletion"));
    id parent = safeValue(att, @"parentAttachment");
    fp[@"parentIdentifier"] = parent && parent != [NSNull null] ? nn(strVal(parent, @"identifier")) : [NSNull null];
    for (NSString *key in @[@"filename", @"fileSize", @"mergeableData"]) {
        id value = safeValue(att, key);
        if ([value isKindOfClass:[NSData class]]) {
            fp[[key stringByAppendingString:@"Digest"]] = nn(sha256OfData(value));
        } else if ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNumber class]]) {
            fp[key] = value;
        }
    }
    id media = safeValue(att, @"media");
    fp[@"mediaIdentifier"] = media ? nn(strVal(media, @"identifier")) : [NSNull null];
    fp[@"assetDigests"] = @[];
    return fp;
}

/// A relationship's objects in a stable order, as the engine reads them.
static NSArray *pruneStableObjects(id collection, BOOL preserveOrder, NSString **errorOut) {
    NSArray *objects = nil;
    if (!collection || collection == [NSNull null]) {
        objects = @[];
    } else if ([collection isKindOfClass:[NSArray class]]) {
        objects = collection;
    } else if ([collection isKindOfClass:[NSOrderedSet class]]) {
        objects = [(NSOrderedSet *)collection array];
    } else if ([collection respondsToSelector:SEL_(allObjects)]) {
        objects = send0(collection, SEL_(allObjects));
    }
    if (![objects isKindOfClass:[NSArray class]]) {
        if (errorOut) *errorOut = @"Could not inspect an attachment relationship";
        return nil;
    }
    for (id object in objects) {
        if (!strVal(object, @"identifier").length) {
            if (errorOut) *errorOut = @"An attachment relationship contains an object without an identifier";
            return nil;
        }
    }
    if (preserveOrder) return objects;
    return [objects sortedArrayUsingComparator:^NSComparisonResult(id left, id right) {
        return [strVal(left, @"identifier") compare:strVal(right, @"identifier")];
    }];
}

/// Every top-level relationship and fingerprint of the note, as the engine's
/// orphanFullAttachmentSnapshot builds it.
static NSDictionary *pruneFullSnapshot(id note, NSString **errorOut) {
    NSMutableDictionary *relationships = [NSMutableDictionary dictionary];
    NSMutableDictionary *unique = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"attachments", @"attachmentsInOrder", @"visibleAttachments"]) {
        id collection = nil;
        if ([name isEqualToString:@"attachments"]) {
            collection = safeValue(note, @"attachments");
        } else if ([note respondsToSelector:NSSelectorFromString(name)]) {
            @try { collection = send0(note, NSSelectorFromString(name)); } @catch (NSException *ex) { collection = nil; }
        }
        if (!collection) {
            if (errorOut) *errorOut = @"A required top-level attachment relationship is unavailable";
            return nil;
        }
        NSArray *objects = pruneStableObjects(collection, [name isEqualToString:@"attachmentsInOrder"], errorOut);
        if (!objects) return nil;
        NSMutableArray *ids = [NSMutableArray array];
        for (id att in objects) {
            NSString *ident = strVal(att, @"identifier");
            [ids addObject:ident];
            unique[ident] = att;
        }
        relationships[name] = ids;
    }
    id inlineCollection = safeValue(note, @"inlineAttachments");
    if (inlineCollection) {
        NSArray *objects = pruneStableObjects(inlineCollection, NO, errorOut);
        if (!objects) return nil;
        NSMutableArray *ids = [NSMutableArray array];
        for (id att in objects) {
            NSString *ident = strVal(att, @"identifier");
            [ids addObject:ident];
            unique[ident] = att;
        }
        relationships[@"inlineAttachments"] = ids;
    }
    NSMutableArray *fingerprints = [NSMutableArray array];
    for (NSString *ident in [[unique allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        [fingerprints addObject:pruneAttachmentFingerprint(unique[ident])];
    }
    return @{ @"relationships" : relationships, @"fingerprints" : fingerprints };
}

static NSDictionary *pruneSnapshotWithout(NSDictionary *snapshot, NSString *excluded) {
    NSMutableDictionary *relationships = [NSMutableDictionary dictionary];
    [snapshot[@"relationships"] enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSArray *values, __unused BOOL *stop) {
        NSMutableArray *filtered = [NSMutableArray array];
        for (id value in values) if (![value isEqual:excluded]) [filtered addObject:value];
        relationships[key] = filtered;
    }];
    NSMutableArray *fingerprints = [NSMutableArray array];
    for (NSDictionary *fp in snapshot[@"fingerprints"] ?: @[]) {
        if (![fp[@"identifier"] isEqual:excluded]) [fingerprints addObject:fp];
    }
    return @{ @"relationships" : relationships, @"fingerprints" : fingerprints };
}

/// The body digest for a prune: canonical JSON of the body text and its
/// attachment identifiers in order. The engine's bodyDigest also binds run
/// attributes; here the dry run's revisionBefore (revisionOf, which binds
/// styles and blocks) carries that half, and both are rechecked on apply.
static NSString *pruneBodyDigest(NSAttributedString *body) {
    return pruneCanonicalDigest(@{ @"text" : body.string ?: @"", @"attachmentIdentifiers" : attachmentIdentifiers(body) });
}

static BOOL pruneIsTable(id att) {
    return [[strVal(att, @"typeUTI") lowercaseString] isEqualToString:kTableUTI];
}

static BOOL pruneSameRecord(id a, id b) {
    if (!a || !b) return NO;
    @try { return [noteURI(a) isEqualToString:noteURI(b)]; } @catch (NSException *ex) { return NO; }
}

/// The shape proof's state: active top-level attachments and tables, and the
/// body's table glyphs, as orphanTableShape counts them.
static NSDictionary *pruneTableShape(id note, NSAttributedString *body, NSString *orphanID, NSString *visibleID, NSString **errorOut) {
    NSArray *objects = pruneStableObjects(safeValue(note, @"attachments"), NO, errorOut);
    if (!objects) return nil;
    NSMutableArray *activeIDs = [NSMutableArray array], *tableIDs = [NSMutableArray array];
    for (id att in objects) {
        id owner = safeValue(att, @"note");
        id parent = safeValue(att, @"parentAttachment");
        if (!boolVal(att, @"markedForDeletion") && pruneSameRecord(owner, note)
            && (!parent || parent == [NSNull null])) {
            NSString *ident = strVal(att, @"identifier");
            [activeIDs addObject:ident];
            if (pruneIsTable(att)) [tableIDs addObject:ident];
        }
    }
    [activeIDs sortUsingSelector:@selector(compare:)];
    [tableIDs sortUsingSelector:@selector(compare:)];
    __block NSUInteger tableGlyphs = 0, visibleGlyphs = 0, visibleRuns = 0, orphanGlyphs = 0;
    __block BOOL malformed = NO;
    __block NSRange visibleRange = NSMakeRange(NSNotFound, 0);
    if (body.length) {
        [body enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, body.length) options:0 usingBlock:^(id v, NSRange r, __unused BOOL *stop) {
            NSString *ident = [v respondsToSelector:SEL_(attachmentIdentifier)] ? ((F0)objc_msgSend)(v, SEL_(attachmentIdentifier)) : nil;
            NSString *uti = attachmentUTI(v);
            if ([ident isEqualToString:orphanID]) orphanGlyphs += 1;
            if ([ident isEqualToString:visibleID]) visibleRuns += 1;
            if ([[uti lowercaseString] isEqualToString:kTableUTI]) {
                tableGlyphs += 1;
                if ([ident isEqualToString:visibleID]) {
                    visibleGlyphs += 1;
                    visibleRange = r;
                }
                if (r.length != 1 || r.location >= body.length || [body.string characterAtIndex:r.location] != 0xFFFC) malformed = YES;
            }
        }];
    }
    return @{
        @"activeTopLevelAttachmentIdentifiers" : activeIDs,
        @"activeTopLevelTableIdentifiers" : tableIDs,
        @"activeTopLevelTableCount" : @(tableIDs.count),
        @"tableGlyphCount" : @(tableGlyphs),
        @"visibleTableGlyphCount" : @(visibleGlyphs),
        @"visibleTableAttachmentRunCount" : @(visibleRuns),
        @"orphanTableGlyphCount" : @(orphanGlyphs),
        @"malformedTableGlyph" : YN(malformed),
        @"visibleTableGlyphRange" : [NSValue valueWithRange:visibleRange],
    };
}

static BOOL pruneIDsAreExactPair(NSArray *ids, NSString *left, NSString *right) {
    return ids.count == 2 && [[NSSet setWithArray:ids] isEqual:[NSSet setWithObjects:left, right, nil]];
}

/// The prune proof (orphanTablePlanState): exactly the orphan and visible
/// tables as the note's active top-level attachments, one valid glyph for the
/// visible table and none for the orphan, both owned tables, neither the
/// title source; then the five digests the dry run binds.
static NSDictionary *pruneTablePlanState(id note, NSManagedObjectContext *m, NSAttributedString *body, NSString *orphanID, NSString *visibleID) {
    NSString *shapeError = nil;
    NSDictionary *shape = pruneTableShape(note, body, orphanID, visibleID, &shapeError);
    if (!shape) fail(@"unsupported_note", shapeError ?: @"Cannot inspect native attachment relationships");
    if (!pruneIDsAreExactPair(shape[@"activeTopLevelAttachmentIdentifiers"], orphanID, visibleID)) {
        fail(@"selector_conflict", @"The note must have exactly the orphan and visible table as its active top-level attachments.");
    }
    if (!pruneIDsAreExactPair(shape[@"activeTopLevelTableIdentifiers"], orphanID, visibleID)) {
        fail(@"selector_conflict", @"The note must have exactly two active top-level tables with the requested identifiers.");
    }
    if ([shape[@"malformedTableGlyph"] boolValue] || [shape[@"tableGlyphCount"] unsignedIntegerValue] != 1
        || [shape[@"visibleTableGlyphCount"] unsignedIntegerValue] != 1
        || [shape[@"visibleTableAttachmentRunCount"] unsignedIntegerValue] != 1
        || [shape[@"orphanTableGlyphCount"] unsignedIntegerValue] != 0) {
        fail(@"selector_conflict", @"The note must have one valid table glyph for the visible table and no orphan glyph.");
    }
    id orphan = nil, visible = nil;
    @try {
        orphan = noteAttachment(note, orphanID, m);
        visible = noteAttachment(note, visibleID, m);
    } @catch (NSException *ex) {
        fail(@"selector_conflict", @"The requested attachments are not two active top-level tables owned by the note.");
    }
    if (!pruneIsTable(orphan) || !pruneIsTable(visible)) {
        fail(@"selector_conflict", @"The requested attachments are not two active top-level tables owned by the note.");
    }
    if ([note respondsToSelector:SEL_(titleSourceAttachment)]) {
        id titleSource = send0(note, SEL_(titleSourceAttachment));
        if (pruneSameRecord(titleSource, orphan) || pruneSameRecord(titleSource, visible)) {
            fail(@"protected_attachment", @"Cannot prune a title-source table attachment.");
        }
    }
    if (![orphan respondsToSelector:SEL_(markForDeletion)]) {
        fail(@"unsupported_attachment", @"The orphan table cannot be tombstoned safely.");
    }
    if ([note respondsToSelector:SEL_(rangeForAttachment:)]) {
        NSRange orphanRange = ((NSRange (*)(id, SEL, id))objc_msgSend)(note, SEL_(rangeForAttachment:), orphan);
        NSRange visibleRange = ((NSRange (*)(id, SEL, id))objc_msgSend)(note, SEL_(rangeForAttachment:), visible);
        NSRange glyphRange = [shape[@"visibleTableGlyphRange"] rangeValue];
        if (orphanRange.location != NSNotFound || orphanRange.length != 0 || visibleRange.location == NSNotFound
            || visibleRange.length != 1 || !NSEqualRanges(visibleRange, glyphRange)) {
            fail(@"selector_conflict", @"Native attachment ranges do not match the orphan and visible glyph proof.");
        }
    }
    NSString *snapshotError = nil;
    NSDictionary *snapshot = pruneFullSnapshot(note, &snapshotError);
    NSDictionary *remaining = snapshot ? pruneSnapshotWithout(snapshot, orphanID) : nil;
    NSString *bodyDigest = pruneBodyDigest(body);
    NSString *snapshotDigest = pruneCanonicalDigest(snapshot);
    NSString *remainingDigest = pruneCanonicalDigest(remaining);
    NSString *orphanDigest = pruneCanonicalDigest(pruneAttachmentFingerprint(orphan));
    NSString *visibleDigest = pruneCanonicalDigest(pruneAttachmentFingerprint(visible));
    if (!bodyDigest.length || !snapshotDigest.length || !remainingDigest.length || !orphanDigest.length || !visibleDigest.length) {
        fail(@"unsupported_note", snapshotError ?: @"Could not compute exact orphan-table plan digests");
    }
    return @{
        @"shape" : shape, @"orphan" : orphan, @"visible" : visible,
        @"bodyDigest" : bodyDigest, @"attachmentSnapshotDigest" : snapshotDigest,
        @"remainingAttachmentSnapshotDigest" : remainingDigest,
        @"orphanTableDigest" : orphanDigest, @"visibleTableDigest" : visibleDigest,
    };
}

static NSSet *pruneDirtyAttachmentURIs(NSManagedObjectContext *m) {
    NSMutableSet *uris = [NSMutableSet set];
    for (id object in m.updatedObjects) {
        if ([object isKindOfClass:[NSManagedObject class]]
            && [[[(NSManagedObject *)object entity] name] isEqualToString:@"ICAttachment"]) {
            NSString *uri = [[[(NSManagedObject *)object objectID] URIRepresentation] absoluteString];
            if (uri.length) [uris addObject:uri];
        }
    }
    return uris;
}

/// Re-assigning the visible table's payload to itself enlists it for the
/// optimistic lock without changing its bytes, as the engine enlists it.
static void pruneEnlistVisibleTable(id visible, NSManagedObjectContext *m) {
    id payload = safeValue(visible, @"mergeableData");
    if (![payload isKindOfClass:[NSData class]] || [(NSData *)payload length] == 0) {
        fail(@"unsupported_attachment", @"Visible table has no stable mergeable payload for optimistic locking.");
    }
    @try {
        [visible setValue:payload forKey:@"mergeableData"];
        [m processPendingChanges];
    } @catch (NSException *ex) {
        fail(@"unsupported_attachment", [NSString stringWithFormat:@"Could not enlist the visible table for optimistic locking: %@", ex.reason ?: ex.name]);
    }
    if (![m.updatedObjects containsObject:visible]) {
        fail(@"unsupported_attachment", @"Core Data did not enlist the visible table for optimistic locking.");
    }
}

/// prune_table: tombstone the orphan table only while the dry run's five
/// digests still hold. The body itself never changes.
static NSDictionary *pruneOrphanTable(id note, NSManagedObjectContext *m, NSDictionary *args, NSAttributedString *before, BOOL dry) {
    NSString *orphanID = [args[@"orphanAttachment"] isKindOfClass:[NSString class]] ? args[@"orphanAttachment"] : nil;
    NSString *visibleID = [args[@"visibleTable"] isKindOfClass:[NSString class]] ? args[@"visibleTable"] : nil;
    if (!orphanID.length || !visibleID.length) fail(@"invalid_request", @"prune_table needs orphanAttachment and visibleTable.");
    if ([orphanID isEqualToString:visibleID]) fail(@"invalid_request", @"orphanAttachment and visibleTable must differ.");
    NSDictionary *state = pruneTablePlanState(note, m, before, orphanID, visibleID);
    NSDictionary *shape = state[@"shape"];
    NSString *revision = revisionOf(note);
    if (!revision.length) fail(@"internal_error", @"Could not compute native note revision");
    id orphan = state[@"orphan"], visible = state[@"visible"];
    NSMutableDictionary *out = [@{
        @"id" : nn(noteURI(note)), @"op" : @"prune_table",
        @"orphanAttachmentIdentifier" : orphanID, @"visibleTableIdentifier" : visibleID,
        @"revisionBefore" : revision,
        @"bodyDigest" : state[@"bodyDigest"], @"attachmentSnapshotDigest" : state[@"attachmentSnapshotDigest"],
        @"visibleTableDigest" : state[@"visibleTableDigest"], @"orphanTableDigest" : state[@"orphanTableDigest"],
        @"activeTopLevelTableIdentifiers" : shape[@"activeTopLevelTableIdentifiers"],
        @"activeTopLevelTableCount" : shape[@"activeTopLevelTableCount"],
        @"tableGlyphCount" : shape[@"tableGlyphCount"],
        @"visibleTableGlyphCount" : shape[@"visibleTableGlyphCount"],
        @"orphanTableGlyphCount" : shape[@"orphanTableGlyphCount"],
        @"attachment" : describeAttachment(orphan, before.string, NSMakeRange(NSNotFound, 0)),
        @"visibleAttachment" : describeAttachment(visible, before.string, [shape[@"visibleTableGlyphRange"] rangeValue]),
    } mutableCopy];
    if (dry) return out;

    NSDictionary *guards = [args[@"pruneGuards"] isKindOfClass:[NSDictionary class]] ? args[@"pruneGuards"] : nil;
    if (guards) {
        if (![guards[@"revisionBefore"] isEqualToString:revision]) fail(@"revision_conflict", @"Note revision changed after dry-run");
        for (NSArray *binding in @[
            @[@"bodyDigest", @"bodyDigest"], @[@"attachmentSnapshotDigest", @"attachmentSnapshotDigest"],
            @[@"visibleTableDigest", @"visibleTableDigest"], @[@"orphanTableDigest", @"orphanTableDigest"],
        ]) {
            if (![guards[binding[0]] isEqualToString:state[binding[1]]]) {
                fail(@"attachment_conflict", [NSString stringWithFormat:@"%@ no longer matches the dry-run plan", binding[0]]);
            }
        }
    }
    if ([pruneDirtyAttachmentURIs(m) count] != 0) {
        fail(@"attachment_conflict", @"Attachment objects were already dirty before orphan-table mutation");
    }
    pruneEnlistVisibleTable(visible, m);
    if ([orphan respondsToSelector:SEL_(updateMarkedForDeletionStateAttachmentIsInUse:)]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(orphan, SEL_(updateMarkedForDeletionStateAttachmentIsInUse:), NO);
    }
    sendV0(orphan, SEL_(markForDeletion));
    if (!boolVal(orphan, @"markedForDeletion")) {
        rollbackSharedContext();
        fail(@"attachment_cleanup_failed", @"Orphan table did not enter the tombstoned state");
    }
    [m processPendingChanges];
    NSString *bodyDigestBeforeSave = pruneBodyDigest(bodyOf(note));
    NSString *visibleDigestBeforeSave = pruneCanonicalDigest(pruneAttachmentFingerprint(visible));
    NSSet *expectedDirty = [NSSet setWithObjects:nn(noteURI(orphan)), nn(noteURI(visible)), nil];
    if (![bodyDigestBeforeSave isEqualToString:state[@"bodyDigest"]]
        || ![visibleDigestBeforeSave isEqualToString:state[@"visibleTableDigest"]]
        || ![pruneDirtyAttachmentURIs(m) isEqual:expectedDirty]) {
        rollbackSharedContext();
        fail(@"attachment_conflict", @"Orphan tombstoning changed body, visible-table payload, or unexpected attachment objects");
    }
    markChanged(note, @"Pruned orphan table");
    saveContext(m);

    NSDictionary *saved = readFresh(note, ^id(id fn, NSManagedObjectContext *f) {
        NSAttributedString *body = bodyOf(fn);
        NSString *err = nil;
        NSDictionary *postShape = pruneTableShape(fn, body, orphanID, visibleID, &err);
        NSDictionary *postRemaining = pruneSnapshotWithout(pruneFullSnapshot(fn, &err), orphanID);
        id verifiedOrphan = nil;
        NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICAttachment"];
        r.predicate = [NSPredicate predicateWithFormat:@"identifier ==[c] %@", orphanID];
        r.fetchLimit = 1;
        verifiedOrphan = [[f executeFetchRequest:r error:nil] firstObject];
        id verifiedVisible = nil;
        NSFetchRequest *r2 = [NSFetchRequest fetchRequestWithEntityName:@"ICAttachment"];
        r2.predicate = [NSPredicate predicateWithFormat:@"identifier ==[c] %@", visibleID];
        r2.fetchLimit = 1;
        verifiedVisible = [[f executeFetchRequest:r2 error:nil] firstObject];
        return @{
            @"bodyDigest" : nn(pruneBodyDigest(body)),
            @"remainingDigest" : nn(pruneCanonicalDigest(postRemaining)),
            @"visibleDigest" : nn(pruneCanonicalDigest(verifiedVisible ? pruneAttachmentFingerprint(verifiedVisible) : nil)),
            @"orphanMarked" : YN(verifiedOrphan && boolVal(verifiedOrphan, @"markedForDeletion")),
            @"shape" : nn(postShape),
            @"revisionAfter" : nn(revisionOf(fn)),
            @"replicasAfter" : replicaCountOf(fn), @"cloudSync" : cloudSyncOf(fn),
        };
    });
    NSDictionary *postShape = [saved[@"shape"] isKindOfClass:[NSDictionary class]] ? saved[@"shape"] : nil;
    BOOL verified = [saved[@"bodyDigest"] isEqualToString:state[@"bodyDigest"]]
        && [saved[@"remainingDigest"] isEqualToString:state[@"remainingAttachmentSnapshotDigest"]]
        && [saved[@"visibleDigest"] isEqualToString:state[@"visibleTableDigest"]]
        && postShape
        && [postShape[@"activeTopLevelTableCount"] unsignedIntegerValue] == 1
        && [postShape[@"activeTopLevelTableIdentifiers"] isEqual:@[visibleID]]
        && [postShape[@"tableGlyphCount"] unsignedIntegerValue] == 1
        && [postShape[@"visibleTableGlyphCount"] unsignedIntegerValue] == 1
        && [postShape[@"orphanTableGlyphCount"] unsignedIntegerValue] == 0
        && [saved[@"orphanMarked"] boolValue];
    out[@"changed"] = @YES;
    out[@"removedAttachmentIdentifier"] = orphanID;
    out[@"revisionAfter"] = saved[@"revisionAfter"];
    out[@"bodyDigestAfter"] = saved[@"bodyDigest"];
    out[@"attachmentSnapshotDigestAfter"] = saved[@"remainingDigest"];
    out[@"visibleTableDigestAfter"] = saved[@"visibleDigest"];
    if (postShape) {
        out[@"activeTopLevelTableIdentifiers"] = postShape[@"activeTopLevelTableIdentifiers"];
        out[@"activeTopLevelTableCount"] = postShape[@"activeTopLevelTableCount"];
        out[@"tableGlyphCount"] = postShape[@"tableGlyphCount"];
        out[@"visibleTableGlyphCount"] = postShape[@"visibleTableGlyphCount"];
        out[@"orphanTableGlyphCount"] = postShape[@"orphanTableGlyphCount"];
    }
    out[@"replicasAfter"] = saved[@"replicasAfter"];
    out[@"cloudSync"] = saved[@"cloudSync"];
    return writeResult(out, verified, @"The orphan table did not read back tombstoned with the visible table and body unchanged.");
}

#pragma mark - Drawings (insert_drawing)

/// The color a stroke spec carries, clamped as the engine's fallback clamps it.
static NSColor *drawingColorFromDict(NSDictionary *color) {
    double red = [color[@"red"] isKindOfClass:[NSNumber class]] ? [color[@"red"] doubleValue] / 255.0 : 0.0;
    double green = [color[@"green"] isKindOfClass:[NSNumber class]] ? [color[@"green"] doubleValue] / 255.0 : 0.0;
    double blue = [color[@"blue"] isKindOfClass:[NSNumber class]] ? [color[@"blue"] doubleValue] / 255.0 : 0.0;
    double rawAlpha = [color[@"alpha"] isKindOfClass:[NSNumber class]] ? [color[@"alpha"] doubleValue] : 1.0;
    CGFloat r = isfinite(red) ? fmin(1.0, fmax(0.0, red)) : 0.0;
    CGFloat g = isfinite(green) ? fmin(1.0, fmax(0.0, green)) : 0.0;
    CGFloat b = isfinite(blue) ? fmin(1.0, fmax(0.0, blue)) : 0.0;
    CGFloat alpha = isfinite(rawAlpha) ? fmin(1.0, fmax(0.0, rawAlpha)) : 1.0;
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:alpha];
}

static PKInkType drawingInkTypeFromName(NSString *inkName) {
    if ([inkName isEqualToString:@"com.apple.ink.marker"]) return PKInkTypeMarker;
    if ([inkName isEqualToString:@"com.apple.ink.pencil"]) return PKInkTypePencil;
    if ([inkName isEqualToString:@"com.apple.ink.monoline"]) return PKInkTypeMonoline;
    if ([inkName isEqualToString:@"com.apple.ink.fountainPen"]) return PKInkTypeFountainPen;
    if ([inkName isEqualToString:@"com.apple.ink.watercolor"]) return PKInkTypeWatercolor;
    if ([inkName isEqualToString:@"com.apple.ink.crayon"]) return PKInkTypeCrayon;
    if ([inkName isEqualToString:@"com.apple.ink.reed"]) {
        if (@available(macOS 26.0, *)) return PKInkTypeReed;
    }
    return PKInkTypePen;
}

/// Builds a PKDrawing from normalized strokes, as the engine's
/// pkDrawingFromStrokes does: bounded counts, clamped colors and opacities,
/// a default width of 2 where a stroke carries none it can use.
static PKDrawing *pkDrawingFromBridgeStrokes(NSArray *strokes, NSUInteger *pointCountOut) {
    if (![strokes isKindOfClass:[NSArray class]] || strokes.count == 0 || strokes.count > 4096) {
        fail(@"invalid_drawing", @"drawing exceeds the 4096-stroke safety limit");
    }
    NSMutableArray<PKStroke *> *pkStrokes = [NSMutableArray array];
    NSUInteger totalPoints = 0;
    NSDate *now = [NSDate date];
    for (id strokeValue in strokes) {
        if (![strokeValue isKindOfClass:[NSDictionary class]]) fail(@"invalid_drawing", @"drawing strokes must be objects");
        NSDictionary *stroke = strokeValue;
        NSArray *points = stroke[@"points"];
        if (![points isKindOfClass:[NSArray class]] || points.count < 1) fail(@"invalid_drawing", @"drawing strokes need points");
        if (points.count > 100000 - totalPoints) fail(@"invalid_drawing", @"drawing exceeds the 100000-point safety limit");
        totalPoints += points.count;
        double width = [stroke[@"width"] isKindOfClass:[NSNumber class]] ? [stroke[@"width"] doubleValue] : 2.0;
        if (!isfinite(width) || width <= 0 || width > 10000) width = 2.0;
        NSDictionary *colorValue = [stroke[@"color"] isKindOfClass:[NSDictionary class]] ? stroke[@"color"] : @{};
        NSColor *color = drawingColorFromDict(colorValue);
        NSString *inkName = [stroke[@"inkType"] isKindOfClass:[NSString class]] ? stroke[@"inkType"] : nil;
        PKInk *ink = [[PKInk alloc] initWithInkType:drawingInkTypeFromName(inkName) color:color];
        double strokeOpacity = [stroke[@"opacity"] isKindOfClass:[NSNumber class]] ? [stroke[@"opacity"] doubleValue] : color.alphaComponent;
        if (!isfinite(strokeOpacity)) strokeOpacity = color.alphaComponent;
        strokeOpacity = fmin(1.0, fmax(0.0, strokeOpacity));
        NSMutableArray<PKStrokePoint *> *controlPoints = [NSMutableArray array];
        NSUInteger count = points.count;
        for (NSUInteger i = 0; i < count; i++) {
            if (![points[i] isKindOfClass:[NSDictionary class]]) fail(@"invalid_drawing", @"drawing points must be objects");
            NSDictionary *pt = points[i];
            if (![pt[@"x"] isKindOfClass:[NSNumber class]] || ![pt[@"y"] isKindOfClass:[NSNumber class]]) {
                fail(@"invalid_drawing", @"drawing point coordinates must be numbers");
            }
            double x = [pt[@"x"] doubleValue], y = [pt[@"y"] doubleValue];
            if (!isfinite(x) || !isfinite(y) || fabs(x) > 1000000 || fabs(y) > 1000000) {
                fail(@"invalid_drawing", @"drawing coordinates are outside the supported range");
            }
            double t = count > 1 ? (double)i / (double)(count - 1) : 0.0;
            double pointWidth = [pt[@"width"] isKindOfClass:[NSNumber class]] ? [pt[@"width"] doubleValue] : width;
            double pointOpacity = [pt[@"opacity"] isKindOfClass:[NSNumber class]] ? [pt[@"opacity"] doubleValue] : strokeOpacity;
            if (!isfinite(pointWidth) || pointWidth <= 0 || pointWidth > 10000) pointWidth = width;
            if (!isfinite(pointOpacity)) pointOpacity = strokeOpacity;
            pointOpacity = fmin(1.0, fmax(0.0, pointOpacity));
            [controlPoints addObject:[[PKStrokePoint alloc] initWithLocation:CGPointMake(x, y)
                                                                 timeOffset:t
                                                                     size:CGSizeMake(pointWidth, pointWidth)
                                                                  opacity:pointOpacity
                                                                    force:1.0
                                                                  azimuth:0.0
                                                                  altitude:M_PI_2]];
        }
        if (controlPoints.count == 1) [controlPoints addObject:controlPoints[0]];
        PKStrokePath *path = [[PKStrokePath alloc] initWithControlPoints:controlPoints creationDate:now];
        [pkStrokes addObject:[[PKStroke alloc] initWithInk:ink strokePath:path transform:CGAffineTransformIdentity mask:nil]];
    }
    if (!pkStrokes.count) fail(@"invalid_drawing", @"drawing contained no strokes");
    if (pointCountOut) *pointCountOut = totalPoints;
    return [[PKDrawing alloc] initWithStrokes:pkStrokes];
}

static BOOL drawingPreviewDimensions(CGRect bounds, NSUInteger *widthOut, NSUInteger *heightOut) {
    double rawWidth = ceil(CGRectGetWidth(bounds) * 2.0);
    double rawHeight = ceil(CGRectGetHeight(bounds) * 2.0);
    if (!isfinite(rawWidth) || !isfinite(rawHeight) || rawWidth <= 0 || rawHeight <= 0
        || rawWidth > 8192 || rawHeight > 8192) return NO;
    NSUInteger width = MAX((NSUInteger)rawWidth, 64);
    NSUInteger height = MAX((NSUInteger)rawHeight, 64);
    if (height == 0 || width > 16777216 / height) return NO;
    if (widthOut) *widthOut = width;
    if (heightOut) *heightOut = height;
    return YES;
}

static BOOL drawingFallbackBounds(PKDrawing *drawing, CGRect *boundsOut) {
    if (!drawing || CGRectIsEmpty(drawing.bounds)) return NO;
    CGRect bounds = CGRectInset(drawing.bounds, -8, -8);
    if (CGRectGetWidth(bounds) < 32) {
        bounds = CGRectInset(bounds, -(32 - CGRectGetWidth(bounds)) / 2.0, 0);
    }
    if (CGRectGetHeight(bounds) < 32) {
        bounds = CGRectInset(bounds, 0, -(32 - CGRectGetHeight(bounds)) / 2.0);
    }
    if (!drawingPreviewDimensions(bounds, NULL, NULL)) return NO;
    if (boundsOut) *boundsOut = bounds;
    return YES;
}

static NSData *drawingPreviewPNG(PKDrawing *drawing, CGRect *boundsOut) {
    CGRect bounds = CGRectZero;
    if (!drawingFallbackBounds(drawing, &bounds)) return nil;
    NSUInteger expectedWidth = 0, expectedHeight = 0;
    if (!drawingPreviewDimensions(bounds, &expectedWidth, &expectedHeight)) return nil;
    NSImage *image = [drawing imageFromRect:bounds scale:2.0];
    if (!image) return nil;
    NSBitmapImageRep *rep = nil;
    for (NSImageRep *candidate in image.representations) {
        if ([candidate isKindOfClass:[NSBitmapImageRep class]]) { rep = (NSBitmapImageRep *)candidate; break; }
    }
    if (!rep) {
        NSData *tiff = image.TIFFRepresentation;
        rep = tiff.length ? [NSBitmapImageRep imageRepWithData:tiff] : nil;
    }
    if (!rep) return nil;
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    if (!png.length || png.length > 16777216 || rep.pixelsWide != (NSInteger)expectedWidth
        || rep.pixelsHigh != (NSInteger)expectedHeight) {
        // The engine's helper draws on white and checks the same dimensions;
        // a mismatch here means the preview cannot be trusted for Notes.
        return nil;
    }
    if (boundsOut) *boundsOut = bounds;
    return png;
}

static void setDrawingInkFlags(id attachment, NSArray *strokes) {
    id model = nil;
    if ([attachment respondsToSelector:SEL_(paperBundleModel)]) {
        @try { model = send0(attachment, SEL_(paperBundleModel)); } @catch (NSException *ex) { model = nil; }
    }
    if (!model && [attachment respondsToSelector:SEL_(attachmentModel)]) {
        @try { model = send0(attachment, SEL_(attachmentModel)); } @catch (NSException *ex) { model = nil; }
    }
    if (!model) return;
    BOOL needs2022 = NO, needs2023 = NO, needsSpring2024 = NO, needs2025 = NO;
    for (NSDictionary *stroke in strokes) {
        if (![stroke isKindOfClass:[NSDictionary class]]) continue;
        id rawInk = stroke[@"inkType"];
        if (![rawInk isKindOfClass:[NSString class]]) continue;
        NSString *ink = rawInk;
        if ([ink isEqualToString:@"com.apple.ink.monoline"] || [ink isEqualToString:@"com.apple.ink.fountainPen"]) needs2022 = YES;
        if ([ink isEqualToString:@"com.apple.ink.watercolor"] || [ink isEqualToString:@"com.apple.ink.crayon"]) needs2023 = YES;
        if ([ink isEqualToString:@"com.apple.ink.reed"]) { needsSpring2024 = YES; needs2025 = YES; }
    }
    if (needs2022 && [model respondsToSelector:SEL_(setPaperHasNewInks2022:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(model, SEL_(setPaperHasNewInks2022:), YES);
    if (needs2023 && [model respondsToSelector:SEL_(setPaperHasNewInks2023:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(model, SEL_(setPaperHasNewInks2023:), YES);
    if (needsSpring2024 && [model respondsToSelector:SEL_(setPaperHasNewInksSpring2024:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(model, SEL_(setPaperHasNewInksSpring2024:), YES);
    if (needs2025 && [model respondsToSelector:SEL_(setPaperHasNewInks2025:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(model, SEL_(setPaperHasNewInks2025:), YES);
}

/// The drawing attachment, as handleAddPaper makes it: the system Paper
/// attachment when Notes offers it, else a classic inline drawing carrying
/// the PKDrawing.
static id createDrawingAttachment(id note, PKDrawing *drawing, NSString **formatOut) {
    Class helperClass = NSClassFromString(@"ICPaperAttachmentCreationHelper");
    if (helperClass && [helperClass respondsToSelector:SEL_(createSystemPaperAttachmentWithPKDrawing:inNote:)]) {
        id att = ((F2)objc_msgSend)(helperClass, SEL_(createSystemPaperAttachmentWithPKDrawing:inNote:), drawing, note);
        if (att) { *formatOut = @"paper"; return att; }
    }
    if (![note respondsToSelector:SEL_(addInlineDrawingAttachmentWithAnalytics:)]) return nil;
    id att = ((id (*)(id, SEL, BOOL))objc_msgSend)(note, SEL_(addInlineDrawingAttachmentWithAnalytics:), NO);
    if (!att) return nil;
    id inlineModel = [att respondsToSelector:SEL_(inlineDrawingModel)] ? send0(att, SEL_(inlineDrawingModel)) : nil;
    if (inlineModel && [inlineModel respondsToSelector:SEL_(setHandwritingRecognitionDrawing:)]) {
        sendV1(inlineModel, SEL_(setHandwritingRecognitionDrawing:), drawing);
    } else {
        NSData *pkData = drawing.dataRepresentation;
        if (pkData.length && [att respondsToSelector:SEL_(setMergeableData:)]) {
            sendV1(att, SEL_(setMergeableData:), pkData);
        } else if (pkData.length && [att respondsToSelector:SEL_(setValue:forKey:)]) {
            @try { [att setValue:pkData forKey:@"mergeableData"]; } @catch (NSException *ex) {}
        }
    }
    *formatOut = @"drawing.2";
    return att;
}

/// insert_drawing: a Paper/PencilKit drawing at the end of the note.
static NSDictionary *insertDrawing(id note, NSManagedObjectContext *m, NSDictionary *args, NSAttributedString *before, BOOL dry) {
    NSDictionary *spec = [args[@"drawing"] isKindOfClass:[NSDictionary class]] ? args[@"drawing"] : nil;
    NSArray *strokes = [spec[@"strokes"] isKindOfClass:[NSArray class]] ? spec[@"strokes"] : nil;
    NSUInteger shapeCount = [spec[@"shapeCount"] isKindOfClass:[NSNumber class]] ? [spec[@"shapeCount"] unsignedIntegerValue] : 0;
    if (!strokes.count) fail(@"invalid_drawing", @"A drawing needs strokes.");
    NSUInteger pointCount = 0;
    PKDrawing *drawing = pkDrawingFromBridgeStrokes(strokes, &pointCount);
    NSData *pkData = drawing.dataRepresentation;
    if (!drawing || !pkData.length || pkData.length > 8388608) fail(@"paperkit_render_failed", @"PencilKit could not encode the drawing");
    CGRect previewBounds = CGRectZero;
    NSData *previewPNG = drawingPreviewPNG(drawing, &previewBounds);
    if (!previewPNG.length) fail(@"paperkit_render_failed", @"PencilKit could not render the drawing preview");
    NSMutableDictionary *out = [@{
        @"id" : nn(noteURI(note)), @"op" : @"insert_drawing",
        @"strokeCount" : @(drawing.strokes.count), @"pointCount" : @(pointCount),
        @"shapeCount" : @(shapeCount),
        @"shapePersistence" : shapeCount ? @"stroke-fallback" : @"n/a",
        @"bounds" : @{
            @"x" : @(previewBounds.origin.x), @"y" : @(previewBounds.origin.y),
            @"width" : @(previewBounds.size.width), @"height" : @(previewBounds.size.height),
        },
    } mutableCopy];
    if (dry) return out;

    if ([note respondsToSelector:SEL_(canAddAttachment)] && !sendB0(note, SEL_(canAddAttachment))) {
        fail(@"attachment_limit", @"Notes won't add another attachment to this note.");
    }
    useEditReplica(note, args);
    BOOL editing = [note respondsToSelector:SEL_(beginEditing)];
    if (editing) @try { sendV0(note, SEL_(beginEditing)); } @catch (NSException *ex) { editing = NO; }
    id att = nil;
    NSString *formatUsed = nil;
    BOOL alreadyPlaced = NO;
    NSMutableAttributedString *plan = [before mutableCopy];
    @try {
        att = createDrawingAttachment(note, drawing, &formatUsed);
        if (!att) fail(@"internal_error", @"Could not create a drawing attachment");
        setDrawingInkFlags(att, strokes);
        NSString *ident = strVal(att, @"identifier"), *uti = strVal(att, @"typeUTI");
        if (!ident.length) fail(@"notes_private_changed", @"Notes gave the new drawing attachment no identifier.");
        if ([note respondsToSelector:SEL_(rangeForAttachment:)]) {
            NSRange existing = ((NSRange (*)(id, SEL, id))objc_msgSend)(note, SEL_(rangeForAttachment:), att);
            if (existing.location != NSNotFound && existing.length > 0) alreadyPlaced = YES;
        }
        if (alreadyPlaced) {
            plan = [bodyOf(note) mutableCopy];
        } else {
            // Without its glyph the attachment is saved but never shown: it
            // goes on its own line at the end, as insert_attachment places one.
            id marker = allocInit0(cls(@"ICTTAttachment"), SEL_(init));
            need(marker, SEL_(setAttachmentIdentifier:));
            need(marker, SEL_(setAttachmentUTI:));
            ((V1)objc_msgSend)(marker, SEL_(setAttachmentIdentifier:), ident);
            ((V1)objc_msgSend)(marker, SEL_(setAttachmentUTI:), uti.length ? uti : @"public.data");
            NSString *s = before.string;
            BOOL leading = NO;
            NSUInteger point = placeFor(s, -1, YES, &leading);
            id leadingStyle = paragraphStyleAt(before, s.length ? s.length - 1 : 0);
            NSAttributedString *put = attachmentParagraph(@{ NSAttachmentAttributeName : marker }, leading, leadingStyle, 1);
            if (!leading) put = [[NSAttributedString alloc] initWithString:@"￼" attributes:@{ NSAttachmentAttributeName : marker }];
            [plan replaceCharactersInRange:NSMakeRange(point, 0) withAttributedString:put];
            replaceInNote(note, NSMakeRange(point, 0), put);
        }
        SEL previewSel = SEL_(updateAttachmentPreviewImageWithImageData:size:scale:appearanceType:scaleWhenDrawing:metadata:sendNotification:);
        if ([att respondsToSelector:previewSel]) {
            @try {
                id previewImage = ((id (*)(id, SEL, id, CGSize, double, unsigned long long, BOOL, id, BOOL))objc_msgSend)(
                    att, previewSel, previewPNG,
                    CGSizeMake(CGRectGetWidth(previewBounds), CGRectGetHeight(previewBounds)), 2.0, 0ULL, YES, nil, NO);
                if (previewImage) markChanged(previewImage, @"Added drawing preview");
            } @catch (NSException *ex) {}
        }
        if ([note respondsToSelector:SEL_(didChangeNoteText)]) sendV0(note, SEL_(didChangeNoteText));
    } @catch (NSException *ex) {
        if (editing) @try { sendV0(note, SEL_(endEditing)); } @catch (NSException *ex2) {}
        @throw;
    }
    if (editing) @try { sendV0(note, SEL_(endEditing)); } @catch (NSException *ex) {}
    if ([note respondsToSelector:SEL_(regenerateTitle:snippet:isNewNote:)]) {
        @try { ((void (*)(id, SEL, BOOL, BOOL, BOOL))objc_msgSend)(note, SEL_(regenerateTitle:snippet:isNewNote:), YES, YES, NO); } @catch (NSException *ex) {}
    }
    markChanged(att, @"Added drawing");
    markChanged(note, @"Added drawing");
    if (!bodyIs(bodyOf(note), plan.string, attachmentIdentifiers(plan))) {
        rollbackSharedContext();
        fail(@"verify_failed", @"The note, as the drawing insert left it in memory, did not have the drawing where planned with every other attachment in place, so nothing was saved.");
    }
    saveContext(m);
    NSDictionary *saved = savedState(note, [att objectID]);
    BOOL ok = savedTextIs(saved, plan.string) && [saved[@"ids"] isEqualToArray:attachmentIdentifiers(plan)]
        && [saved[@"exists"] boolValue] && ![saved[@"marked"] boolValue];
    NSString *ident = strVal(att, @"identifier") ?: @"";
    NSRange landed = attachmentRangeIn(plan, ident);
    out[@"changed"] = @YES;
    out[@"attachment"] = describeAttachment(att, plan.string, landed);
    if (formatUsed) out[@"format"] = formatUsed;
    if (shapeCount) out[@"warnings"] = @[@"Shapes were converted to PencilKit strokes for persistence."];
    out[@"replicasAfter"] = saved[@"replicasAfter"];
    out[@"cloudSync"] = saved[@"cloudSync"];
    return writeResult(out, ok, @"The note did not read back with the drawing in place and every other attachment kept.");
}

// Portions ported from viticci/notesctl (MIT), Copyright (c) 2026 Federico Viticci:
// the add_paper attachment dance (ICPaperAttachmentCreationHelper, the classic
// drawing fallback, ink flags, preview update) and the orphan-table prune proof
// and tombstone in notesctl-private.m. See THIRD-PARTY-NOTICES.md.

/// One of notes_edit's object edits (set_cell, insert_rows, delete_row, delete_attachment, move_attachment,
/// insert_attachment, insert_drawing, prune_table), held to the revision and text that it was planned against.
/// With dryRun it checks and describes the edit and writes nothing.
static NSDictionary *actionEditObject(NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        id note = findNote(args[@"id"]);
        if (![args[@"expectedRevisions"] isKindOfClass:[NSDictionary class]]) fail(@"invalid_request", @"An edit needs the revision that it was planned against.");
        requireUnchanged(note, args, m);
        requireEditable(note);
        requireFolder(note, args[@"folderIdentifier"]);
        NSAttributedString *before = bodyOf(note);
        if (![sha256OfText(before.string) isEqualToString:args[@"beforeTextSHA256"] ?: @""]) fail(@"stale", kStaleMessage);
        NSString *op = [args[@"op"] isKindOfClass:[NSString class]] ? args[@"op"] : @"";
        BOOL dry = [args[@"dryRun"] boolValue];
        if ([op isEqualToString:@"set_cell"]) return editTableCell(note, m, args, dry);
        if ([op isEqualToString:@"insert_rows"]) return insertTableRows(note, m, args, dry);
        if ([op isEqualToString:@"delete_row"]) return deleteTableRow(note, m, args, dry);
        if ([op isEqualToString:@"delete_attachment"]) return deleteNoteAttachment(note, m, args, before, dry);
        if ([op isEqualToString:@"move_attachment"]) return moveNoteAttachment(note, m, args, before, dry);
        if ([op isEqualToString:@"insert_attachment"]) return insertNoteAttachment(note, m, args, before, dry);
        if ([op isEqualToString:@"insert_drawing"]) return insertDrawing(note, m, args, before, dry);
        if ([op isEqualToString:@"prune_table"]) return pruneOrphanTable(note, m, args, before, dry);
        fail(@"invalid_request", @"Unknown object edit.");
    });
}

#pragma mark - Debug actions (self-test only)

#if DEBUG
static NSDictionary *actionDebug(NSString *action, NSDictionary *args) {
    NSManagedObjectContext *m = store();
    return onContext(m, ^id {
        if ([action isEqualToString:@"debug.create_folder"]) {
            id account = send1(cls(@"ICAccount"), SEL_(defaultAccountInContext:), m);
            id folder = sendRetained1(cls(@"ICFolder"), SEL_(newFolderInAccount:), account);
            if (!folder) fail(@"create_failed", @"newFolderInAccount: returned nil");
            [folder setValue:args[@"title"] forKey:@"title"];
            saveContext(m);
            return @{ @"title" : nn(strVal(folder, @"title")), @"account" : accountName(folder), @"id" : nn(noteURI(folder)) };
        }
        if ([action isEqualToString:@"debug.create_note"]) {
            id folder = findFolder(m, args[@"folder"], nil);
            Class nc = cls(@"ICNote");
            NSError *e = nil;
            id note = sendRetained2E(nc, SEL_(newNoteWithString:inFolder:error:), args[@"text"], folder, &e);
            if (!note) fail(@"create_failed", errText(e));
            saveContext(m);
            return noteSummary(note);
        }
        if ([action isEqualToString:@"debug.cleanup"]) {
            // Marks the folder and everything in it deleted, through Notes' own call (never deleteFromLocalDatabase).
            NSString *prefix = args[@"prefix"];
            if (![prefix hasPrefix:@"iMCP test "]) fail(@"refused", @"Cleanup only touches folders named 'iMCP test …'.");
            NSFetchRequest *r = [NSFetchRequest fetchRequestWithEntityName:@"ICFolder"];
            r.predicate = [NSPredicate predicateWithFormat:@"title == %@ AND markedForDeletion == NO", prefix];
            NSUInteger notes = 0, folders = 0;
            for (id f in [m executeFetchRequest:r error:nil] ?: @[]) {
                NSFetchRequest *nr = [NSFetchRequest fetchRequestWithEntityName:@"ICNote"];
                nr.predicate = [NSPredicate predicateWithFormat:@"folder == %@ AND markedForDeletion == NO", f];
                for (id n in [m executeFetchRequest:nr error:nil] ?: @[]) { sendV0(n, SEL_(markForDeletion)); notes++; }
                sendV0(f, SEL_(markForDeletion));
                folders++;
            }
            // The tags the self-test made (all named iMCPtest…), so none stay in Oliver's tag list.
            NSUInteger tags = 0;
            NSFetchRequest *hr = [NSFetchRequest fetchRequestWithEntityName:@"ICHashtag"];
            hr.predicate = [NSPredicate predicateWithFormat:@"markedForDeletion == NO"];
            for (id h in [m executeFetchRequest:hr error:nil] ?: @[]) {
                if ([[stripHash(strVal(h, @"displayText") ?: @"") lowercaseString] hasPrefix:@"imcptest"]) { sendV0(h, SEL_(markForDeletion)); tags++; }
            }
            saveContext(m);
            NSManagedObjectContext *f = freshContext();
            NSNumber *live = onContext(f, ^id {
                NSFetchRequest *fr = [NSFetchRequest fetchRequestWithEntityName:@"ICFolder"];
                fr.predicate = [NSPredicate predicateWithFormat:@"title == %@ AND markedForDeletion == NO", prefix];
                NSUInteger liveFolders = [f countForFetchRequest:fr error:nil];
                NSFetchRequest *nr = [NSFetchRequest fetchRequestWithEntityName:@"ICNote"];
                nr.predicate = [NSPredicate predicateWithFormat:@"folder.title == %@ AND markedForDeletion == NO", prefix];
                NSFetchRequest *tr = [NSFetchRequest fetchRequestWithEntityName:@"ICHashtag"];
                tr.predicate = [NSPredicate predicateWithFormat:@"displayText CONTAINS[c] %@ AND markedForDeletion == NO", @"iMCPtest"];
                return @(liveFolders + [f countForFetchRequest:nr error:nil] + [f countForFetchRequest:tr error:nil]);
            });
            return @{ @"notesDeleted" : @(notes), @"foldersDeleted" : @(folders), @"tagsDeleted" : @(tags), @"liveRemaining" : live };
        }
        if ([action isEqualToString:@"debug.fresh_text"]) {
            id note = findNote(args[@"id"]);
            return readFresh(note, ^id(id fn, NSManagedObjectContext *f) { return @{ @"text" : bodyOf(fn).string, @"pinned" : @(boolVal(fn, @"isPinned")) }; });
        }
        fail(@"unknown_action", action);
    });
}
#endif

#pragma mark - Entry point

@interface IMCPNotesSharedBridge : NSObject
+ (NSString *)perform:(NSString *)requestJSON;
@end

@implementation IMCPNotesSharedBridge

+ (NSDictionary *)dispatch:(NSString *)action args:(NSDictionary *)args {
    if ([action isEqualToString:@"status"]) return actionStatus(args);
    if ([action isEqualToString:@"revision"]) return actionRevision(args);
    if ([action isEqualToString:@"structure"]) return actionStructure(args);
    if ([action isEqualToString:@"sync.status"]) return actionSyncStatus(args);
    if ([action isEqualToString:@"sync.pending"]) return actionSyncPending(args);
    if ([action isEqualToString:@"tags.list"]) return actionTagsList(args);
    if ([action isEqualToString:@"tags.change"]) return actionTagsChange(args);
    if ([action isEqualToString:@"pin"]) return actionPin(args);
    if ([action isEqualToString:@"recover"]) return actionRecover(args);
    if ([action isEqualToString:@"attachments.unmark"]) return actionUnmarkAttachments(args);
    if ([action isEqualToString:@"checklist.get"]) return actionChecklistGet(args);
    if ([action isEqualToString:@"checklist.add"]) return actionChecklistAdd(args);
    if ([action isEqualToString:@"checklist.set"]) return actionChecklistSet(args);
    if ([action isEqualToString:@"table.get"]) return actionTableGet(args);
    if ([action isEqualToString:@"transcript.get"]) return actionTranscriptGet(args);
    if ([action isEqualToString:@"drawing.get"]) return actionDrawingGet(args);
    if ([action isEqualToString:@"table.create"]) return actionTableCreate(args);
    if ([action isEqualToString:@"link.get"]) return actionLinkGet(args);
    if ([action isEqualToString:@"link.list"]) return actionLinkList(args);
    if ([action isEqualToString:@"link.insert"]) return actionLinkInsert(args);
    if ([action isEqualToString:@"link.url"]) return actionLinkURL(args);
    if ([action isEqualToString:@"link.section"]) return actionLinkSection(args);
    if ([action isEqualToString:@"paragraph.list"]) return actionParagraphList(args);
    if ([action isEqualToString:@"paragraph.assign"]) return actionParagraphAssign(args);
    if ([action isEqualToString:@"edit_snapshot"]) return actionEditSnapshot(args);
    if ([action isEqualToString:@"edit_decode"]) return actionEditDecode(args);
    if ([action isEqualToString:@"edit_apply"]) return actionEditApply(args);
    if ([action isEqualToString:@"edit_object"]) return actionEditObject(args);
    if ([action isEqualToString:@"append"]) return actionAppend(args);
    if ([action isEqualToString:@"create_markdown"]) return actionCreateMarkdown(args);
    if ([action isEqualToString:@"smartfolder.create"]) return actionSmartFolderCreate(args);
    if ([action isEqualToString:@"smartfolder.delete"]) return actionSmartFolderDelete(args);
#if DEBUG
    if ([action hasPrefix:@"debug."]) return actionDebug(action, args);
#endif
    fail(@"unknown_action", [NSString stringWithFormat:@"Unknown private Notes action '%@'.", action]);
}

+ (NSString *)perform:(NSString *)requestJSON {
    NSDictionary *out;
    @autoreleasepool {
        NSData *data = [requestJSON dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *req = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![req isKindOfClass:[NSDictionary class]] || ![req[@"action"] isKindOfClass:[NSString class]]) {
            out = @{ @"ok" : @NO, @"error" : @{ @"code" : @"invalid_request", @"message" : @"The request must be a JSON object with an action." } };
        } else {
            NSDictionary *args = [req[@"args"] isKindOfClass:[NSDictionary class]] ? req[@"args"] : @{};
            @synchronized(self) {
                @try {
                    out = @{ @"ok" : @YES, @"result" : [self dispatch:req[@"action"] args:args] };
                } @catch (NSException *ex) {
                    // A request that failed part way must not leave its half edit for the next save.
                    @try { rollbackSharedContext(); } @catch (NSException *ignored) {}
                    if ([ex.name isEqualToString:kFail]) {
                        out = @{ @"ok" : @NO, @"error" : @{ @"code" : ex.userInfo[@"code"] ?: @"error", @"message" : ex.reason ?: @"" } };
                    } else {
                        out = @{ @"ok" : @NO, @"error" : @{ @"code" : @"notes_private_exception",
                            @"message" : [NSString stringWithFormat:@"NotesShared raised %@: %@. Apple may have changed the private API.", ex.name, ex.reason ?: @""] } };
                    }
                }
            }
        }
    }
    NSData *json = [NSJSONSerialization isValidJSONObject:out] ? [NSJSONSerialization dataWithJSONObject:out options:0 error:nil] : nil;
    if (!json) json = [@"{\"ok\":false,\"error\":{\"code\":\"encode_failed\",\"message\":\"The result could not be encoded.\"}}" dataUsingEncoding:NSUTF8StringEncoding];
    return [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
}

@end

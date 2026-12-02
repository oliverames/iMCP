// Shared declarations for the ReminderKit bridge. See ReminderKitBridge.m for the rules every file follows.
//
// Everything that touches Apple's private ReminderKit framework stays in the ReminderKit*.m files.
// Swift reaches it only through +[IMCPReminderKitBridge perform:].
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/runtime.h>

@interface NSObject (IMCPReminderKit)
- (id)fetchPrimaryActiveCloudKitAccountWithError:(NSError **)error;
- (NSArray *)fetchAccountsWithError:(NSError **)error;
- (id)fetchReminderWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchListWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchTemplateWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchCustomSmartListWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchReminderIncludingMarkedForDeleteWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchListIncludingMarkedForDeleteWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchListSectionsWithListObjectID:(id)objectID error:(NSError **)error;
- (id)fetchListSectionWithObjectID:(id)objectID error:(NSError **)error;
- (id)fetchListSectionWithReminderID:(id)reminderID error:(NSError **)error;
- (id)fetchRemindersWithParentReminderIDs:(id)ids error:(NSError **)error;
- (instancetype)initWithStore:(id)store;
- (id)updateAccount:(id)a;
- (id)updateList:(id)a;
- (id)updateReminder:(id)a;
- (id)updateSmartList:(id)a;
- (id)updateTemplate:(id)a;
- (id)updateListSection:(id)a;
- (id)addReminderWithTitle:(NSString *)t toListChangeItem:(id)l;
- (id)addReminderWithTitle:(NSString *)t toReminderSubtaskContextChangeItem:(id)c;
- (id)addListWithName:(NSString *)n toAccountChangeItem:(id)a listObjectID:(id)o;
- (id)addGroupWithName:(NSString *)n toAccountGroupContextChangeItem:(id)c groupObjectID:(id)o;
- (id)addListSectionWithDisplayName:(NSString *)n toListSectionContextChangeItem:(id)c;
- (id)addCustomSmartListWithName:(NSString *)n toAccountChangeItem:(id)a smartListObjectID:(id)o;
- (id)addTemplateWithName:(NSString *)n configuration:(id)c toAccountChangeItem:(id)a;
- (id)addListUsingTemplate:(id)t toAccountChangeItem:(id)a;
- (BOOL)saveSynchronouslyWithError:(NSError **)error;
- (id)remObjectID;
- (id)capabilities;
- (BOOL)supportsCustomSmartLists;
- (BOOL)supportsTemplates;
- (void)addListChangeItem:(id)l;
- (void)addSmartListChangeItem:(id)l;
- (id)groupContext;
- (id)templatesContext;
- (id)sublistContext;
- (NSArray *)fetchGroupsWithError:(NSError **)error;
- (NSArray *)fetchListsWithError:(NSError **)error;
- (NSArray *)fetchListsAndSublistsWithError:(NSError **)error;
- (NSArray *)fetchCustomSmartListsWithError:(NSError **)error;
- (NSArray *)fetchTemplatesWithError:(NSError **)error;
- (NSArray *)fetchRemindersWithError:(NSError **)error;
- (void)setParentOwnerID:(id)i;
- (id)parentOwnerID;
- (id)sectionsContextChangeItem;
- (id)appearanceContext;
- (void)setBadgeEmblem:(NSString *)e;
- (void)setBadge:(id)b;
- (void)setName:(NSString *)n;
- (void)setDisplayName:(NSString *)n;
- (void)setFilterData:(NSData *)d;
- (void)setSmartListType:(NSString *)t;
- (id)hashtagContext;
- (id)mutableHashtags;
- (NSArray *)hashtags;
- (id)addHashtagWithType:(NSInteger)type name:(NSString *)name;
- (void)removeHashtag:(id)h;
- (void)removeAllHashtags;
- (id)flaggedContext;
- (NSInteger)flagged;
- (void)setFlagged:(NSInteger)f;
- (id)urgentAlarmContext;
- (BOOL)isUrgentStateEnabledForCurrentUser;
- (void)setIsUrgentStateEnabledForCurrentUser:(BOOL)b;
- (id)subtaskContext;
- (void)addReminderChangeItem:(id)r;
- (void)removeFromParentReminder;
- (id)attachmentContext;
- (NSArray *)urlAttachments;
- (id)addURLAttachmentWithURL:(NSURL *)u;
- (void)setShouldUpdateSectionsOrdering:(BOOL)u;
- (void)setUnsavedMembershipsOfRemindersInSections:(id)m;
- (void)setUnsavedSectionIDsOrdering:(NSArray *)o;
- (instancetype)initWithMemberIdentifier:(NSUUID *)m groupIdentifier:(NSUUID *)g isObsolete:(BOOL)o modifiedOn:(NSDate *)d;
- (instancetype)initWithMemberships:(NSArray *)m;
- (instancetype)initWithEmoji:(NSString *)e;
- (instancetype)initWithSourceListID:(id)i shouldSaveCompleted:(BOOL)s;
- (void)removeFromParentWithAccountChangeItem:(id)a;
- (void)removeFromParent;
- (void)removeFromParentAccount;
- (void)removeFromList;
- (void)undeleteReminderWithID:(id)i usingUndo:(id)u;
- (NSURL *)urlRepresentation;
- (NSUUID *)uuid;
- (NSString *)name;
- (NSString *)emblem;
- (NSString *)emoji;
- (id)badge;
- (id)parentReminder;
- (id)list;
+ (id)objectIDWithUUID:(NSUUID *)uuid;
@end

/// The exception name that `rkFail` raises. The entry point turns it into a JSON error.
extern NSString *const rkFailName;

NSDictionary *rkActionAppearance(NSDictionary *args);
NSDictionary *rkActionDebug(NSString *action, NSDictionary *args);
NSDictionary *rkActionFlags(NSDictionary *args);
NSDictionary *rkActionGroups(NSDictionary *args);
NSDictionary *rkActionLinkAdd(NSDictionary *args);
NSDictionary *rkActionProbe(NSDictionary *args);
NSDictionary *rkActionRestore(NSDictionary *args);
NSDictionary *rkActionSections(NSDictionary *args);
NSDictionary *rkActionSmartLists(NSDictionary *args);
NSDictionary *rkActionStatus(NSDictionary *args);
NSDictionary *rkActionSubtasks(NSDictionary *args);
NSDictionary *rkActionTags(NSDictionary *args);
NSDictionary *rkActionTemplates(NSDictionary *args);
NSArray *rkAllListsAndGroups(void);
NSDictionary *rkBadgeInfo(id list);
NSArray *rkChildLists(id group);
Class rkCls(NSString *name);
void rkCommit(id save);
NSArray *rkCustomSmartLists(void);
id rkDecodeJSONData(id data);
NSString *rkErrText(NSError *e);
__attribute__((noreturn)) void rkFail(NSString *code, NSString *message);
NSArray *rkFetchChildListObjects(id group);
id rkFetchReminder(NSString *uuidText);
id rkFindContainer(NSDictionary *args, NSString *idKey, NSString *nameKey, BOOL wantGroup, NSString *noun);
id rkFindList(NSDictionary *args);
id rkFindSection(id list, NSDictionary *args, NSString *label);
NSDictionary *rkGroupSummary(id g);
NSString *rkIdOf(id obj);
BOOL rkIsFlagged(id reminder);
BOOL rkIsGroup(id list);
BOOL rkIsUrgent(id reminder);
NSArray *rkLinkURLs(id reminder);
NSString *rkListIDOfReminder(id reminder);
NSDictionary *rkListSummary(id l);
BOOL rkLoadFrameworks(void);
NSString *rkNameOf(id obj);
void rkNeed(id obj, SEL sel);
id rkNewSave(void);
id rkObjectIDFor(NSString *className, NSString *uuidText);
NSString *rkParentIDOf(id reminder);
id rkPrimaryAccount(void);
NSDictionary *rkReminderSummary(id r);
id rkSafeValue(id obj, NSString *key);
NSDictionary *rkSectionOf(id reminder);
NSArray *rkSectionsOfList(id list);
NSDictionary *rkSmartSummary(id s);
NSArray *rkTagNames(id reminder);
NSArray *rkTemplates(void);
id rkTheStore(void);
NSString *rkUuidString(id objectID);

/// Fails with a message that names the selector Apple removed or renamed.
#define NEED(obj, sel) rkNeed((obj), @selector(sel))

// Reading the private side of many reminders at once: tags, links, flag, urgent, section, parent, subtasks,
// the flagged and urgent reminders, and the tags in use across the account.
// Part of the ReminderKit bridge (see ReminderKitBridge.m). Everything here only reads.
#import "ReminderKitBridgeInternal.h"

static NSArray *subtaskIDsOf(id reminder) {
    id store = rkTheStore();
    if (![store respondsToSelector:@selector(fetchRemindersWithParentReminderIDs:error:)]) return @[];
    id subs = [store fetchRemindersWithParentReminderIDs:@[ [reminder remObjectID] ] error:nil];
    NSMutableArray *out = [NSMutableArray array];
    for (id s in ([subs isKindOfClass:[NSDictionary class]] ? [subs allValues] : subs) ?: @[]) {
        if ([s isKindOfClass:[NSArray class]]) { for (id x in s) [out addObject:rkIdOf(x)]; }
        else [out addObject:rkIdOf(s)];
    }
    return out;
}

static BOOL wants(NSSet *fields, NSString *name) {
    return fields.count == 0 || [fields containsObject:name];
}

/// The reminders in the lists of `args[@"list_ids"]`, or in every list when it is absent.
static NSArray *remindersInScope(NSDictionary *args) {
    NSArray *want = [args[@"list_ids"] isKindOfClass:[NSArray class]] ? args[@"list_ids"] : nil;
    NSMutableSet *only = want ? [NSMutableSet set] : nil;
    for (id w in want ?: @[]) if ([w isKindOfClass:[NSString class]]) [only addObject:[w lowercaseString]];
    NSMutableArray *out = [NSMutableArray array];
    for (id list in rkAllListsAndGroups()) {
        if (rkIsGroup(list)) continue;
        if (only && ![only containsObject:[rkIdOf(list) lowercaseString]]) continue;
        if (![list respondsToSelector:@selector(fetchRemindersWithError:)]) continue;
        NSError *e = nil;
        NSArray *rs = [list fetchRemindersWithError:&e];
        if (!rs && e) rkFail(@"read_failed", [@"A list's reminders could not be read: " stringByAppendingString:rkErrText(e)]);
        for (id r in rs ?: @[]) [out addObject:@{ @"list" : list, @"reminder" : r }];
    }
    return out;
}

static NSString *safeIDString(id value) {
    if (!value || value == [NSNull null]) return nil;
    if ([value isKindOfClass:[NSString class]]) return [value length] ? value : nil;
    if ([value isKindOfClass:[NSUUID class]]) return [(NSUUID *)value UUIDString];
    if ([value isKindOfClass:[NSURL class]]) {
        NSString *last = [(NSURL *)value lastPathComponent];
        return [last length] ? last : nil;
    }
    if ([value respondsToSelector:@selector(remObjectID)]) {
        @try {
            id oid = [value remObjectID];
            if (oid && oid != value) {
                NSString *s = safeIDString(oid);
                if (s) return s;
            }
        } @catch (NSException *ex) {
        }
    }
    if ([value respondsToSelector:@selector(uuid)]) {
        @try {
            id u = [value uuid];
            if ([u isKindOfClass:[NSUUID class]]) return [(NSUUID *)u UUIDString];
            if ([u isKindOfClass:[NSString class]] && [u length]) return u;
        } @catch (NSException *ex) {
        }
    }
    return nil;
}

static NSString *personDisplayName(id person) {
    id v = rkSafeValue(person, @"displayName");
    if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *key in @[ @"firstName", @"lastName" ]) {
        id part = rkSafeValue(person, key);
        if ([part isKindOfClass:[NSString class]] && [part length]) [parts addObject:part];
    }
    if (parts.count) return [parts componentsJoinedByString:@" "];
    id address = rkSafeValue(person, @"address");
    return [address isKindOfClass:[NSString class]] && [address length] ? address : nil;
}

static NSString *personAddress(id person) {
    id v = rkSafeValue(person, @"address");
    return [v isKindOfClass:[NSString class]] && [v length] ? v : nil;
}

static NSArray *shareesOfReminder(id reminder, NSMutableDictionary *shareeCache) {
    if (!reminder) return @[];
    NSString *lid = safeIDString(rkSafeValue(reminder, @"listID"));
    if (!lid) {
        id list = [reminder respondsToSelector:@selector(list)] ? [reminder list] : nil;
        lid = safeIDString(list);
    }
    if (!lid) return @[];
    NSString *cacheKey = [lid lowercaseString];
    if (shareeCache && shareeCache[cacheKey]) {
        return shareeCache[cacheKey];
    }
    id store = nil;
    @try { store = rkTheStore(); } @catch (NSException *ex) { return @[]; }
    if (![store respondsToSelector:@selector(fetchListWithObjectID:error:)]) return @[];
    id oid = nil;
    @try { oid = rkObjectIDFor(@"REMList", lid); } @catch (NSException *ex) { return @[]; }
    id list = [store fetchListWithObjectID:oid error:nil];
    if (!list) {
        if (shareeCache) shareeCache[cacheKey] = @[];
        return @[];
    }
    id ctx = [list respondsToSelector:@selector(shareeContext)] ? [list shareeContext] : nil;
    id sharees = rkSafeValue(ctx, @"sharees");
    NSArray *result = [sharees isKindOfClass:[NSArray class]] ? sharees : @[];
    if (shareeCache) shareeCache[cacheKey] = result;
    return result;
}

static NSDictionary *assignmentPersonDict(
    id assignment, NSArray *objectKeys, NSString *idKey, id reminder, NSMutableDictionary *shareeCache
) {
    id person = nil;
    for (NSString *key in objectKeys) {
        id v = rkSafeValue(assignment, key);
        if (v && v != [NSNull null]) { person = v; break; }
    }
    NSString *pid = nil;
    NSString *name = nil;
    NSString *address = nil;
    if (person) {
        pid = safeIDString(person);
        name = personDisplayName(person);
        address = personAddress(person);
    }
    if (!pid) pid = safeIDString(rkSafeValue(assignment, idKey));
    if (!pid) return nil;
    if (!name || !address) {
        for (id s in shareesOfReminder(reminder, shareeCache)) {
            NSString *sid = safeIDString(s);
            if (!sid || [sid caseInsensitiveCompare:pid] != NSOrderedSame) continue;
            if (!name) name = personDisplayName(s);
            if (!address) address = personAddress(s);
            break;
        }
    }
    return @{ @"id" : pid, @"name" : name ?: @"", @"address" : address ?: [NSNull null] };
}

static NSDictionary *rkAssignmentOfCached(id reminder, NSMutableDictionary *shareeCache) {
    if (!reminder) return nil;
    id ctx = [reminder respondsToSelector:@selector(assignmentContext)] ? [reminder assignmentContext] : nil;
    if (!ctx) return nil;
    id raw = rkSafeValue(ctx, @"assignments");
    NSArray *assignments = [raw isKindOfClass:[NSArray class]] ? raw : ([raw isKindOfClass:[NSDictionary class]] ? [raw allValues] : nil);
    if (!assignments.count) return nil;
    id a = assignments.firstObject;
    NSDictionary *assignee = assignmentPersonDict(a, @[ @"assignee", @"assignedTo", @"sharee" ], @"assigneeID", reminder, shareeCache);
    if (!assignee) return nil;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"assignee"] = assignee;
    d[@"originator"] = assignmentPersonDict(a, @[ @"originator" ], @"originatorID", reminder, shareeCache) ?: [NSNull null];
    id status = rkSafeValue(a, @"status");
    if ([status respondsToSelector:@selector(intValue)]) d[@"status"] = @([status intValue]);
    return d;
}

NSDictionary *rkAssignmentOf(id reminder) {
    return rkAssignmentOfCached(reminder, nil);
}

NSArray *rkEarlyRemindersOf(id reminder) {
    if (!reminder) return @[];
    id ctx = [reminder respondsToSelector:@selector(dueDateDeltaAlertContext)] ? [reminder dueDateDeltaAlertContext] : nil;
    if (!ctx) return @[];
    id raw = rkSafeValue(ctx, @"dueDateDeltaAlerts") ?: rkSafeValue(ctx, @"fetchedDueDateDeltaAlerts") ?: rkSafeValue(ctx, @"alerts");
    NSArray *alerts = [raw isKindOfClass:[NSArray class]] ? raw : ([raw isKindOfClass:[NSDictionary class]] ? [raw allValues] : @[]);
    NSMutableArray *out = [NSMutableArray array];
    for (id item in alerts) {
        id interval = rkSafeValue(item, @"dueDateDeltaInterval") ?: rkSafeValue(item, @"interval") ?: item;
        id unit = rkSafeValue(interval, @"unit") ?: rkSafeValue(item, @"dueDateDeltaUnit") ?: rkSafeValue(item, @"unitCode");
        id count = rkSafeValue(interval, @"count") ?: rkSafeValue(item, @"dueDateDeltaCount") ?: rkSafeValue(item, @"count");
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        if ([unit respondsToSelector:@selector(intValue)]) entry[@"unitCode"] = @([unit intValue]);
        if ([count respondsToSelector:@selector(intValue)]) entry[@"count"] = @([count intValue]);
        [out addObject:entry];
    }
    return out;
}

static NSArray *stringArrayValue(id value) {
    NSMutableArray *out = [NSMutableArray array];
    if ([value isKindOfClass:[NSArray class]]) {
        for (id v in value) if ([v isKindOfClass:[NSString class]]) [out addObject:v];
    }
    return out;
}

NSDictionary *rkMessagingContactOf(id reminder) {
    if (!reminder) return nil;
    id handles = rkSafeValue(reminder, @"contactHandles");
    if (!handles || handles == [NSNull null]) return nil;
    NSArray *phones = stringArrayValue(rkSafeValue(handles, @"phones"));
    NSArray *emails = stringArrayValue(rkSafeValue(handles, @"emails"));
    if (!phones.count && !emails.count) return nil;
    return @{ @"phones" : phones, @"emails" : emails };
}

static NSArray *arrayOrValues(id value) {
    if ([value isKindOfClass:[NSArray class]]) return value;
    if ([value isKindOfClass:[NSDictionary class]]) return [(NSDictionary *)value allValues];
    if ([value isKindOfClass:[NSSet class]]) return [(NSSet *)value allObjects];
    return @[];
}

static NSString *attachmentFilename(id item) {
    for (NSString *key in @[ @"name", @"filename", @"fileName" ]) {
        id v = rkSafeValue(item, key);
        if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    }
    if ([item isKindOfClass:[NSURL class]]) {
        NSString *last = [(NSURL *)item lastPathComponent];
        return [last length] ? last : nil;
    }
    if ([item isKindOfClass:[NSString class]] && [item length]) {
        NSString *last = [(NSString *)item lastPathComponent];
        return [last length] ? last : (NSString *)item;
    }
    return nil;
}

static NSURL *attachmentURL(id item) {
    id v = rkSafeValue(item, @"url") ?: rkSafeValue(item, @"fileURL");
    if ([v isKindOfClass:[NSURL class]]) return v;
    if ([v isKindOfClass:[NSString class]] && [v length]) return [NSURL fileURLWithPath:v];
    if ([item isKindOfClass:[NSURL class]]) return item;
    if ([item isKindOfClass:[NSString class]] && [(NSString *)item length]) return [NSURL fileURLWithPath:item];
    return nil;
}

static NSNumber *positiveNumber(id item, NSString *key) {
    id v = rkSafeValue(item, key);
    if ([v respondsToSelector:@selector(intValue)]) {
        NSInteger n = [v intValue];
        if (n > 0) return @(n);
    }
    return nil;
}

static NSDictionary *attachmentPair(id item, NSString *type) {
    NSString *filename = attachmentFilename(item);
    if (!filename.length) return nil;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"filename"] = filename;
    info[@"type"] = type;
    NSNumber *width = positiveNumber(item, @"width");
    if (width) info[@"width"] = width;
    NSNumber *height = positiveNumber(item, @"height");
    if (height) info[@"height"] = height;
    return @{ @"info" : info, @"url" : attachmentURL(item) ?: [NSNull null] };
}

NSArray *rkAttachmentItems(id reminder) {
    if (!reminder) return @[];
    id ctx = [reminder respondsToSelector:@selector(attachmentContext)] ? [reminder attachmentContext] : nil;
    if (!ctx) return @[];
    id imageRaw = rkSafeValue(ctx, @"imageAttachments");
    id fileRaw = rkSafeValue(ctx, @"fileAttachments");
    NSMutableArray *out = [NSMutableArray array];
    if (imageRaw || fileRaw) {
        for (id item in arrayOrValues(imageRaw)) {
            NSDictionary *pair = attachmentPair(item, @"image");
            if (pair) [out addObject:pair];
        }
        for (id item in arrayOrValues(fileRaw)) {
            NSDictionary *pair = attachmentPair(item, @"file");
            if (pair) [out addObject:pair];
        }
        return out;
    }
    for (id item in arrayOrValues(rkSafeValue(ctx, @"attachments"))) {
        if (!attachmentFilename(item).length) continue;
        NSDictionary *pair = attachmentPair(item, positiveNumber(item, @"width") ? @"image" : @"file");
        if (pair) [out addObject:pair];
    }
    return out;
}

NSArray *rkAttachmentsOf(id reminder) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *pair in rkAttachmentItems(reminder)) [out addObject:pair[@"info"]];
    return out;
}

/// What ReminderKit adds to each reminder in `args[@"ids"]`. `fields` limits the work to some of
/// tags, links, flags, section, parent, subtasks, assignment, early, messaging, and attachments;
/// without it every field is read.
/// A reminder that can't be fetched comes back with found false.
NSDictionary *rkActionRecords(NSDictionary *args) {
    NSArray *ids = [args[@"ids"] isKindOfClass:[NSArray class]] ? args[@"ids"] : @[];
    NSSet *fields = [args[@"fields"] isKindOfClass:[NSArray class]] ? [NSSet setWithArray:args[@"fields"]] : [NSSet set];
    id store = rkTheStore();

    // Batch-fetch all requested reminders in one XPC call when ReminderKit supports it.
    NSMutableDictionary *batchedReminders = nil;
    if (ids.count > 1 && [store respondsToSelector:@selector(fetchRemindersWithObjectIDs:error:)]) {
        NSMutableArray *oids = [NSMutableArray arrayWithCapacity:ids.count];
        for (id raw in ids) {
            if (![raw isKindOfClass:[NSString class]]) continue;
            @try {
                id oid = rkObjectIDFor(@"REMReminder", raw);
                if (oid) [oids addObject:oid];
            } @catch (NSException *ex) {
            }
        }
        if (oids.count > 0) {
            NSError *batchErr = nil;
            id fetched = [store fetchRemindersWithObjectIDs:oids error:&batchErr];
            if (fetched) {
                batchedReminders = [NSMutableDictionary dictionary];
                NSArray *items = [fetched isKindOfClass:[NSDictionary class]]
                    ? [(NSDictionary *)fetched allValues]
                    : ([fetched isKindOfClass:[NSArray class]] ? fetched : @[]);
                for (id r in items) {
                    NSString *rid = rkIdOf(r);
                    if (rid.length) batchedReminders[[rid lowercaseString]] = r;
                }
            }
        }
    }

    // Resolve each requested reminder once so subtask and section batching can use all fetched object IDs.
    NSMutableArray *resolved = [NSMutableArray arrayWithCapacity:ids.count];
    NSMutableArray *foundObjectIDs = [NSMutableArray array];
    for (id raw in ids) {
        if (![raw isKindOfClass:[NSString class]]) continue;
        id reminder = batchedReminders[[(NSString *)raw lowercaseString]];
        if (!reminder && !batchedReminders) {
            @try { reminder = rkFetchReminder(raw); } @catch (NSException *ex) {
                if (![ex.name isEqualToString:rkFailName] || ![ex.userInfo[@"code"] isEqualToString:@"not_found"]) @throw;
            }
        }
        [resolved addObject:@{ @"raw" : raw, @"reminder" : reminder ?: [NSNull null] }];
        if (reminder && [reminder respondsToSelector:@selector(remObjectID)]) {
            id oid = [reminder remObjectID];
            if (oid) [foundObjectIDs addObject:oid];
        }
    }

    // Batch-fetch subtasks for all found reminders in one XPC call instead of N per-reminder calls.
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *batchedSubtasks = nil;
    if (wants(fields, @"subtasks") && foundObjectIDs.count > 1 && [store respondsToSelector:@selector(fetchRemindersWithParentReminderIDs:error:)]) {
        id subs = [store fetchRemindersWithParentReminderIDs:foundObjectIDs error:nil];
        if (subs) {
            batchedSubtasks = [NSMutableDictionary dictionary];
            if ([subs isKindOfClass:[NSDictionary class]]) {
                [(NSDictionary *)subs enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
                    NSString *parentID = [safeIDString(key) lowercaseString];
                    NSArray *list = [value isKindOfClass:[NSArray class]] ? value : @[ value ];
                    for (id s in list) {
                        NSString *pid = parentID ?: [rkParentIDOf(s) lowercaseString];
                        NSString *sid = rkIdOf(s);
                        if (!pid.length || !sid.length) continue;
                        if (!batchedSubtasks[pid]) batchedSubtasks[pid] = [NSMutableArray array];
                        [batchedSubtasks[pid] addObject:sid];
                    }
                }];
            } else if ([subs isKindOfClass:[NSArray class]]) {
                for (id s in (NSArray *)subs) {
                    NSString *pid = [rkParentIDOf(s) lowercaseString];
                    NSString *sid = rkIdOf(s);
                    if (!pid.length || !sid.length) continue;
                    if (!batchedSubtasks[pid]) batchedSubtasks[pid] = [NSMutableArray array];
                    [batchedSubtasks[pid] addObject:sid];
                }
            }
        }
    }

    id sectionView = nil;
    NSMutableDictionary<NSString *, NSDictionary<NSString *, NSDictionary *> *> *listSectionCache = nil;
    if (wants(fields, @"section")) {
        listSectionCache = [NSMutableDictionary dictionary];
        Class dv = NSClassFromString(@"REMListSectionsDataView");
        sectionView = dv ? [[dv alloc] initWithStore:store] : nil;
        if (![sectionView respondsToSelector:@selector(fetchListSectionWithReminderID:error:)]) sectionView = nil;
    }
    NSMutableDictionary *shareeCache = wants(fields, @"assignment") ? [NSMutableDictionary dictionary] : nil;

    NSMutableArray *records = [NSMutableArray arrayWithCapacity:resolved.count];
    for (NSDictionary *entry in resolved) {
        NSString *raw = entry[@"raw"];
        id reminder = entry[@"reminder"] == [NSNull null] ? nil : entry[@"reminder"];
        if (!reminder) { [records addObject:@{ @"id" : raw, @"found" : @NO }]; continue; }
        NSString *rid = rkIdOf(reminder);
        NSMutableDictionary *d = [@{ @"id" : rid, @"found" : @YES } mutableCopy];
        if (wants(fields, @"tags")) d[@"tags"] = rkTagNames(reminder);
        if (wants(fields, @"links")) d[@"links"] = rkLinkURLs(reminder);
        if (wants(fields, @"flags")) {
            d[@"flagged"] = @(rkIsFlagged(reminder));
            d[@"urgent"] = @(rkIsUrgent(reminder));
        }
        if (wants(fields, @"parent")) d[@"parentId"] = rkParentIDOf(reminder) ?: [NSNull null];
        if (wants(fields, @"section")) {
            NSDictionary *secDict = nil;
            NSString *sectionID = safeIDString(rkSafeValue(reminder, @"sectionID"));
            NSString *listID = safeIDString(rkSafeValue(reminder, @"listID"));
            if (sectionID.length && listID.length && [store respondsToSelector:@selector(fetchListSectionsWithListObjectID:error:)]) {
                NSString *listKey = [listID lowercaseString];
                NSDictionary *bySecID = listSectionCache[listKey];
                if (!bySecID) {
                    NSMutableDictionary *loaded = [NSMutableDictionary dictionary];
                    @try {
                        id loid = rkObjectIDFor(@"REMList", listID);
                        for (id sec in [store fetchListSectionsWithListObjectID:loid error:nil] ?: @[]) {
                            NSString *sid = rkIdOf(sec);
                            if (sid.length) {
                                loaded[[sid lowercaseString]] = @{ @"id" : sid, @"name" : rkNameOf(sec) };
                            }
                        }
                    } @catch (NSException *ex) {
                    }
                    listSectionCache[listKey] = loaded;
                    bySecID = loaded;
                }
                secDict = bySecID[[sectionID lowercaseString]];
            }
            if (!secDict && sectionView) {
                id s = [sectionView fetchListSectionWithReminderID:[reminder remObjectID] error:nil];
                if (s) secDict = @{ @"id" : rkIdOf(s) ?: [NSNull null], @"name" : rkNameOf(s) };
            }
            d[@"section"] = secDict ?: [NSNull null];
        }
        if (wants(fields, @"subtasks")) {
            d[@"subtaskIds"] = batchedSubtasks ? (batchedSubtasks[[rid lowercaseString]] ?: @[]) : subtaskIDsOf(reminder);
        }
        if (wants(fields, @"assignment")) d[@"assignment"] = rkAssignmentOfCached(reminder, shareeCache) ?: [NSNull null];
        if (wants(fields, @"early")) d[@"early"] = rkEarlyRemindersOf(reminder);
        if (wants(fields, @"messaging")) d[@"messaging"] = rkMessagingContactOf(reminder) ?: [NSNull null];
        if (wants(fields, @"attachments")) d[@"attachments"] = rkAttachmentsOf(reminder);
        [records addObject:d];
    }
    return @{ @"records" : records };
}

/// The incomplete reminders that are flagged, or with `kind` urgent, urgent. Ids only: the caller reads
/// the rest from EventKit and from `rkActionRecords`.
NSDictionary *rkActionFlaggedIDs(NSDictionary *args) {
    BOOL urgent = [args[@"kind"] isEqualToString:@"urgent"];
    NSMutableArray *ids = [NSMutableArray array];
    for (NSDictionary *entry in remindersInScope(args)) {
        id r = entry[@"reminder"];
        id done = rkSafeValue(r, @"completed");
        if ([done respondsToSelector:@selector(boolValue)] && [done boolValue]) continue;
        if (urgent ? rkIsUrgent(r) : rkIsFlagged(r)) [ids addObject:rkIdOf(r)];
    }
    return @{ @"ids" : ids, @"kind" : urgent ? @"urgent" : @"flagged" };
}

/// The rich links of every reminder that has some, by reminder id, for searching them.
NSDictionary *rkActionLinksIndex(NSDictionary *args) {
    NSMutableDictionary *byID = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in remindersInScope(args)) {
        id r = entry[@"reminder"];
        NSArray *urls = rkLinkURLs(r);
        if (urls.count) byID[rkIdOf(r)] = urls;
    }
    return @{ @"links" : byID };
}

/// The tags in use in each list, so the caller can total them across the lists it may show.
NSDictionary *rkActionAllTags(NSDictionary *args) {
    NSMutableDictionary *perList = [NSMutableDictionary dictionary];
    NSMutableDictionary *names = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in remindersInScope(args)) {
        id list = entry[@"list"];
        NSString *lid = rkIdOf(list);
        names[lid] = rkNameOf(list);
        NSMutableDictionary *counts = perList[lid] ?: [NSMutableDictionary dictionary];
        perList[lid] = counts;
        for (NSString *t in rkTagNames(entry[@"reminder"])) counts[t] = @([counts[t] integerValue] + 1);
    }
    NSMutableArray *lists = [NSMutableArray array];
    for (NSString *lid in perList) {
        NSMutableArray *tags = [NSMutableArray array];
        NSDictionary *counts = perList[lid];
        for (NSString *k in [counts.allKeys sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)]) {
            [tags addObject:@{ @"tag" : k, @"reminders" : counts[k] }];
        }
        [lists addObject:@{ @"id" : lid, @"name" : names[lid], @"tags" : tags }];
    }
    return @{ @"lists" : lists };
}

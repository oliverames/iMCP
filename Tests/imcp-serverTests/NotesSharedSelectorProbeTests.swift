import Foundation
import XCTest

/// Selector probes for the NotesShared bridge (`App/Services/NotesSharedBridge.m`), the
/// engines#10 live-risk reduction that needs no live Notes calls: the bridge fails with
/// `notes_private_changed` the moment Apple removes or renames a private selector, and this
/// test finds that out at build time instead. It mirrors the `missingSelectors` check in
/// the bridge's `actionStatus` (a class name, a selector, and a class-vs-instance flag per
/// check) and the report `NotesPrivate.statusReport` shapes from it.
///
/// Safety: like `store()` in the bridge, this loads NotesShared (required) and NotesSupport,
/// NotesUI, NotesEditor and NotesHTML (best effort) with `dlopen`, then uses only
/// `NSClassFromString` and `respondsToSelector` (through `class_respondsToSelector`). It
/// never starts `ICNoteContext`, opens the store, instantiates a model, or reads a note.
/// When NotesShared cannot be loaded the whole suite skips, as it should on CI and other
/// Macs without the framework. If a macOS update removes a selector below, the failure
/// names the class and selector the bridge would report.
///
/// Inventory: every `SEL_(...)` in `NotesSharedBridge.m`, every `NSSelectorFromString`
/// literal and name-list send, and the string sends in `NotesPrivateRules.m`
/// (`needsInitialFetchFromCloud`, `noteData`, `data`), grouped by the class the bridge
/// sends to. Where the receiver is dynamic (`style`, `table`, `model`, `filter`, ...),
/// the class is the concrete one the bridge obtains it from: `ICTable` from
/// `ICTableVersionedDocument.table`, `ICAttachmentTableModel` from `ICAttachment.tableModel`,
/// the filter-selection subclasses from `ICFilterSelection.filterTypeSelections`, and so on.
/// Instance-based chains are probed at their head class: `transcriptAsPlainText` on
/// `ICTTAudioDocument` (reached through `ICAttachment.audioModel` then
/// `ICAttachmentAudioModel.audioDocument`), `archivedData` on `ICCRDocument` (reached through
/// `ICTable.document`), and `sortedUUIDs`/`allUUIDs` on the vector-timestamp classes (reached
/// through `ICTTMergeableString.timestamp`).
///
/// Deliberately not asserted here:
/// - Core Data model-generated accessors that exist only once the Notes model is loaded:
///   `folder` and `attachments` and `titleSourceAttachment` on `ICNote`, `parent` and the
///   `smartFolderQueryJSON` getter and `setDateForLastTitleModification:` and
///   `setParentModificationDate:` on `ICFolder`, and `needsInitialFetchFromCloud`/`noteData`
///   on `ICNote` plus `data` on `ICNoteData` (the `NotesPrivateRules` checks). A static
///   `respondsToSelector` on the class returns NO for these on macOS 27.3, yet the bridge
///   relies on them on live objects; proving them needs the store this probe must not open.
///   (`ICFolder.parentFolder` and `ICFolder.setSmartFolderQueryJSON:` do resolve statically
///   and are asserted below.) If one of these is truly absent on live objects, the bridge
///   already fails closed at its own `respondsToSelector` checks for `folder`, `parent*` and
///   the `NotesPrivateRules` reads, and degrades for `titleSourceAttachment` and the
///   smart-folder date stamps, which are guarded.
/// - The `safeValue`/`strVal`/`boolVal` KVC keys (35 distinct in the bridge): `safeValue`
///   itself checks `respondsToSelector` and returns nil, so a missing key degrades rather
///   than failing with `notes_private_changed`.
/// - Generic Foundation selectors sent on public objects (`allObjects`, `boolValue`,
///   `caseInsensitiveCompare:`, `mutableCopy` and `setValue:forKey:` on `NSObject` machinery,
///   and `alloc`/`init` except where the bridge allocates the class by name). Those are
///   public API, compiler-checked where typed, and not part of the private surface.
final class NotesSharedSelectorProbeTests: XCTestCase {
    override func setUpWithError() throws {
        let main = dlopen("/System/Library/PrivateFrameworks/NotesShared.framework/NotesShared", RTLD_NOW)
        guard main != nil else {
            throw XCTSkip(
                "NotesShared.framework is not available on this Mac, so the private selectors cannot be probed"
            )
        }
        for framework in ["NotesSupport", "NotesUI", "NotesEditor", "NotesHTML"] {
            _ = dlopen("/System/Library/PrivateFrameworks/\(framework).framework/\(framework)", RTLD_NOW)
        }
        try super.setUpWithError()
    }

    /// `[class instancesRespondToSelector:]`, the bridge's instance-method check.
    private func instanceResponds(_ cls: AnyClass, _ selector: String) -> Bool {
        class_respondsToSelector(cls, NSSelectorFromString(selector))
    }

    /// `[class respondsToSelector:]`, the bridge's class-method check.
    private func classResponds(_ cls: AnyClass, _ selector: String) -> Bool {
        class_respondsToSelector(object_getClass(cls), NSSelectorFromString(selector))
    }

    private func missing(_ probes: [String: [String]], classMethod: Bool) -> [String] {
        var problems: [String] = []
        for className in probes.keys.sorted() {
            guard let cls = NSClassFromString(className) else {
                problems.append("\(className) (class)")
                continue
            }
            for selector in probes[className] ?? [] {
                let responds = classMethod ? classResponds(cls, selector) : instanceResponds(cls, selector)
                if !responds {
                    problems.append("\(className) \(classMethod ? "+" : "-")\(selector)")
                }
            }
        }
        return problems
    }

    func testEveryBridgedSelectorExistsOnItsClass() {
        let problems = missing(instanceSelectors, classMethod: false) + missing(classSelectors, classMethod: true)
        XCTAssertTrue(
            problems.isEmpty,
            "NotesShared selectors the bridge sends are missing on this macOS (the bridge would fail with notes_private_changed):\n"
                + problems.joined(separator: "\n")
        )
    }

    /// The drawread, syncstt and smartfolder additions, probed specifically so a failure
    /// here names the addition rather than the whole inventory. All three additions gate
    /// on `respondsToSelector` in the bridge (they degrade to an error entry or a nil
    /// fallback instead of failing the call), so their presence is pinned here even though
    /// a missing one would not fail `notes_private_changed` outright.
    func testDrawReadSyncSTTSmartFolderAdditionSelectorsExist() {
        let additions: [(String, String, Bool)] = [
            // drawread: Paper drawings and the fallback PDF.
            ("ICSystemPaperDrawingsHelper", "drawingsForAttachment:", true),
            ("ICAttachmentPaperBundleModel", "generateFallbackPDFDataForAttachment:", true),
            ("ICPaperAttachmentCreationHelper", "createSystemPaperAttachmentWithPKDrawing:inNote:", true),
            ("ICAttachmentPaperBundleModel", "setPaperHasNewInks2022:", false),
            ("ICAttachmentPaperBundleModel", "setPaperHasNewInks2023:", false),
            ("ICAttachmentPaperBundleModel", "setPaperHasNewInksSpring2024:", false),
            ("ICAttachmentPaperBundleModel", "setPaperHasNewInks2025:", false),
            // syncstt: the stored transcript through the audio model chain.
            ("ICAttachment", "audioModel", false),
            ("ICAttachmentAudioModel", "audioDocument", false),
            ("ICTTAudioDocument", "transcriptAsPlainText", false),
            ("ICAttachmentAudioModel", "needsTranscription", false),
            ("ICAttachmentAudioModel", "initWithAttachment:", false),
            // smartfolder: factories, query storage, and ICQueryObjC validation.
            ("ICFolder", "newFolderInAccount:", true),
            ("ICFolder", "newFolderInParentFolder:", true),
            ("ICFolder", "setSmartFolderQueryJSON:", false),
            ("ICFolder", "setSmartFolderQueryObjC:", false),
            ("ICFolder", "smartFolderQueryObjC", false),
            ("ICQueryObjC", "objc_queryForNotesMatchingFilterSelection:", true),
            ("ICQueryObjC", "filterSelectionWithManagedObjectContext:account:", false),
            ("ICQueryObjC", "tagSelectionWithManagedObjectContext:", false),
            ("ICHashtag", "standardizedHashtagRepresentationForDisplayText:", true),
        ]
        var problems: [String] = []
        for (className, selector, isClassMethod) in additions {
            guard let cls = NSClassFromString(className) else {
                problems.append("\(className) (class)")
                continue
            }
            let responds = isClassMethod ? classResponds(cls, selector) : instanceResponds(cls, selector)
            if !responds {
                problems.append("\(className) \(isClassMethod ? "+" : "-")\(selector)")
            }
        }
        XCTAssertTrue(problems.isEmpty, "Addition selectors missing:\n" + problems.joined(separator: "\n"))
    }

    /// Instance selectors the bridge sends, by receiver class.
    private let instanceSelectors: [String: [String]] = [
        "ICAccount": [
            "defaultFolder",
            "localizedName",
            "accountName",
        ],
        "ICAttachment": [
            "audioModel",
            "tableModel",
            "paperBundleModel",
            "attachmentModel",
            "inlineDrawingModel",
            "mergeableData",
            "setMergeableData:",
            "setCurrentReplicaID:",
            "isInNoteTitleOrSnippet",
            "paperBundleURL",
            "setLinkPresentationArchivedMetadata:",
            "setSummary:",
            "setTitle:",
            "updateAttachmentPreviewImageWithImageData:size:scale:appearanceType:scaleWhenDrawing:metadata:sendNotification:",
            "undeleteAttachmentPreviewImages",
            "unmarkForDeletion",
            "setMarkedForDeletion:",
            "updateMarkedForDeletionStateAttachmentIsInUse:",
        ],
        "ICAttachmentAudioModel": [
            "initWithAttachment:",
            "needsTranscription",
            "audioDocument",
        ],
        "ICAttachmentInlineDrawingModel": [
            "setHandwritingRecognitionDrawing:"
        ],
        "ICAttachmentPaperBundleModel": [
            "setPaperHasNewInks2022:",
            "setPaperHasNewInks2023:",
            "setPaperHasNewInksSpring2024:",
            "setPaperHasNewInks2025:",
        ],
        "ICAttachmentTableModel": [
            "updateAttachmentByMergingWithTableData:",
            "regenerateTextContentInNote",
        ],
        "ICCRDocument": [
            "archivedData"
        ],
        "ICFilterSelection": [
            "isValid",
            "isEmpty",
            "hasEmptySelection",
            "filterTypeSelections",
            "emptyFilterTypeSelections",
            "invalidFilterTypeSelectionCombinations",
            "incompatibleLockedNotesFilterTypeSelections",
        ],
        "ICFilterTypeSelection": [
            "isEmpty",
            "isValid",
            "filterType",
            "accountObjectID",
        ],
        "ICFolder": [
            "setTitle:",
            "setFolderType:",
            "markForDeletion",
            "setSmartFolderQueryJSON:",
            "setSmartFolderQueryObjC:",
            "smartFolderQueryObjC",
            "isTrashFolder",
            "updateChangeCountWithReason:",
            "parentFolder",
        ],
        "ICFoldersFilterTypeSelection": [
            "folderIdentifiers"
        ],
        "ICInlineAttachment": [
            "setAltText:"
        ],
        "ICInlineTextAttachment": [
            "attachmentIdentifier",
            "attachmentUTI",
            "attachmentInContext:",
            "inlineAttachmentInContext:",
        ],
        "ICMedia": [
            "mediaURL"
        ],
        "ICMentionsFilterTypeSelection": [
            "participantUserIDs",
            "unresolvedParticipants",
            "accountObjectID",
        ],
        "ICNote": [
            "attributedString",
            "appendAttributedString:error:",
            "addHashtagToNoteBody:onlyIfMissing:",
            "replaceCharactersInRange:withAttributedString:options:error:",
            "addTableAttachmentWithText:",
            "setIsPinned:",
            "addAttachmentWithFileURL:",
            "addURLAttachmentWithURL:",
            "addInlineAttachmentsObject:",
            "addInlineDrawingAttachmentWithAnalytics:",
            "canAddAttachment",
            "attachmentsInOrder",
            "visibleAttachments",
            "visibleInlineAttachments",
            "hasLoadedDocument",
            "mergeableString",
            "setCurrentReplicaID:",
            "isEditable",
            "isDeletedOrInTrash",
            "isInICloudAccount",
            "needsToBePushedToCloud",
            "serverRecord",
            "textStorage",
            "rangeForAttachment:",
            "regenerateTitle:snippet:",
            "regenerateTitle:snippet:isNewNote:",
            "didChangeNoteText",
            "beginEditing",
            "endEditing",
            "markShareDirtyIfNeededWithReason:",
            "markForDeletion",
            "setFolder:",
            "updateModificationDateAndChangeCount",
        ],
        "ICNoteContext": [
            "managedObjectContext"
        ],
        "ICParticipantsFilterTypeSelection": [
            "participantUserIDs",
            "unresolvedParticipants",
        ],
        "ICQueryObjC": [
            "canBeEdited",
            "entityName",
            "predicate",
            "filterSelectionWithManagedObjectContext:account:",
            "tagSelectionWithManagedObjectContext:",
            "minimumSupportedVersion",
        ],
        "ICTTAttachment": [
            "init",
            "attachmentIdentifier",
            "attachmentUTI",
            "attachmentInContext:",
            "inlineAttachmentInContext:",
            "setAttachmentIdentifier:",
            "setAttachmentUTI:",
        ],
        "ICTTAudioDocument": [
            "transcriptAsPlainText"
        ],
        "ICTTFont": [
            "initWithName:size:hints:",
            "fontHints",
            "fontName",
            "pointSize",
        ],
        "ICTTMergeableString": [
            "attributedString",
            "setReplicaUUID:",
            "replicaUUID",
            "resetLocalReplicaClocksToTimestampValues",
            "timestamp",
        ],
        "ICTTMergeableStringVersionedDocument": [
            "initWithData:replicaID:",
            "mergeableString",
        ],
        "ICTTParagraphStyle": [
            "uuid",
            "setUuid:",
            "setTodo:",
            "setStyle:",
            "style",
            "indent",
            "isBlockQuote",
        ],
        "ICTTTextStorage": [
            "setAttributes:range:",
            "beginEditing",
            "endEditing",
        ],
        "ICTTTodo": [
            "initWithIdentifier:done:",
            "done",
        ],
        "ICTTVectorMultiTimestamp": [
            "sortedUUIDs"
        ],
        "ICTTVectorTimestamp": [
            "allUUIDs",
            "sortedUUIDs",
        ],
        "ICTable": [
            "rowCount",
            "columnCount",
            "stringForColumnIndex:rowIndex:",
            "setAttributedString:columnIndex:rowIndex:",
            "insertRowAtIndex:",
            "removeRowAtIndex:",
            "document",
        ],
        "ICTableVersionedDocument": [
            "initWithData:replicaID:",
            "table",
        ],
        "ICTagSelection": [
            "unresolvedTagIdentifiers",
            "unresolvedIncludedTagIdentifiers",
            "unresolvedExcludedTagIdentifiers",
            "includedTagIdentifiers",
            "excludedTagIdentifiers",
        ],
    ]

    /// Class selectors the bridge sends, by receiver class.
    private let classSelectors: [String: [String]] = [
        "ICAccount": [
            "defaultAccountInContext:"
        ],
        "ICAttachment": [
            "deleteAttachment:",
            "undeleteAttachment:",
        ],
        "ICAttachmentAudioModel": [
            "alloc"
        ],
        "ICAttachmentPaperBundleModel": [
            "generateFallbackPDFDataForAttachment:"
        ],
        "ICFolder": [
            "newFolderInAccount:",
            "newFolderInParentFolder:",
        ],
        "ICHashtag": [
            "hashtagWithDisplayText:account:createIfNecessary:",
            "standardizedHashtagRepresentationForDisplayText:",
        ],
        "ICInlineAttachment": [
            "newLinkAttachmentToNote:fromNote:parentAttachment:",
            "newLinkAttachmentWithIdentifier:toNote:fromNote:parentAttachment:",
            "countOfVisibleInlineAttachmentsForHashtagStandardizedContent:account:",
        ],
        "ICInlineTextAttachment": [
            "textAttachmentWithAttachment:"
        ],
        "ICMarkdownRepresentation": [
            "attributedMarkdownStringFromPlainMarkdown:error:",
            "attributedStringFromPossibleMarkdown:fallback:",
        ],
        "ICMedia": [
            "undeleteMedia:"
        ],
        "ICNote": [
            "newNoteWithAttributedString:inFolder:error:",
            "newNoteWithString:inFolder:error:",
        ],
        "ICNoteContext": [
            "startSharedContextWithOptions:",
            "sharedContext",
        ],
        "ICPaperAttachmentCreationHelper": [
            "createSystemPaperAttachmentWithPKDrawing:inNote:"
        ],
        "ICQueryObjC": [
            "objc_queryForNotesMatchingFilterSelection:"
        ],
        "ICSystemPaperDrawingsHelper": [
            "drawingsForAttachment:"
        ],
        "ICTTAttachment": [
            "alloc"
        ],
        "ICTTFont": [
            "alloc"
        ],
        "ICTTMergeableStringVersionedDocument": [
            "alloc"
        ],
        "ICTTParagraphStyle": [
            "defaultParagraphStyle"
        ],
        "ICTTTodo": [
            "alloc"
        ],
        "ICTableVersionedDocument": [
            "alloc"
        ],
    ]
}

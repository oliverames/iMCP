import XCTest

@MainActor
final class HelperOverviewTests: XCTestCase {
    func testCountsOnlyTheEngineToolsThatTheServiceLists() {
        // iMCP's own tools and its companions don't run in the helper, so they aren't counted.
        let count = HelperOverview.engineToolCount(
            serviceTools: ["notes_search", "notes_attach_clipboard", "notes_read", "notes_doctor"],
            engineTools: ["notes_read", "notes_doctor", "notes_unlisted"]
        )
        XCTAssertEqual(count, 2)
    }

    func testTheServiceLineSaysHowManyOfItsToolsRunInTheHelper() {
        XCTAssertEqual(HelperOverview.serviceLine(toolCount: 55, of: 70), "55 of these 70 tools run in iMCP+ Helper.")
        XCTAssertEqual(HelperOverview.serviceLine(toolCount: 1, of: 9), "1 of these 9 tools runs in iMCP+ Helper.")
        XCTAssertEqual(HelperOverview.serviceLine(toolCount: 4, of: 4), "All of these tools run in iMCP+ Helper.")
        XCTAssertEqual(HelperOverview.serviceLine(toolCount: 1, of: 1), "This tool runs in iMCP+ Helper.")
        XCTAssertEqual(
            HelperOverview.serviceLine(toolCount: 0, of: 30),
            "iMCP+ Helper hasn't listed these tools yet."
        )
    }

    func testTheHelperPaneSaysWhatEachServiceUsesItFor() throws {
        let notes = try XCTUnwrap(HelperUse.use(for: "NotesService"))
        XCTAssertEqual(HelperOverview.subtitle(for: notes, engineToolCount: 55), "Full Notes editing, with 55 tools")
        XCTAssertEqual(
            HelperOverview.subtitle(for: notes, engineToolCount: 0),
            "Full Notes editing. No tools listed yet."
        )
        let home = try XCTUnwrap(HelperUse.use(for: "HomeService"))
        XCTAssertNil(home.engine)
        XCTAssertEqual(HelperOverview.subtitle(for: home, engineToolCount: 0), home.purpose)
        // Each engine has its service's row, and no service is listed twice.
        XCTAssertEqual(HelperUse.all.compactMap(\.engine), HelperEngine.allCases)
        XCTAssertEqual(Set(HelperUse.all.map(\.serviceID)).count, HelperUse.all.count)
    }

    func testStatusFollowsRegistrationThenTheAnswer() {
        XCTAssertEqual(HelperStatus(state: .notBundled, answer: .answered), .notBundled)
        XCTAssertEqual(HelperStatus(state: .notRegistered, answer: .unknown), .notRegistered)
        XCTAssertEqual(HelperStatus(state: .needsApproval, answer: .checking), .needsApproval)
        XCTAssertEqual(HelperStatus(state: .registered, answer: .unknown), .registered)
        XCTAssertEqual(HelperStatus(state: .registered, answer: .answered), .running)
        XCTAssertEqual(
            HelperStatus(state: .registered, answer: .failed("iMCP+ Helper isn't answering.")),
            .notAnswering("iMCP+ Helper isn't answering.")
        )
        XCTAssertTrue(HelperStatus.notAnswering("x").needsAttention)
        XCTAssertFalse(HelperStatus.running.needsAttention)
    }

    func testAServicePaneSaysWhenTheHelperCantRunItsTools() {
        let granted = HelperAccessModel.Row(permission: .fullDiskAccess, state: .granted)
        let notChecked = HelperAccessModel.Row(permission: .automation(.notes), state: .notChecked)
        XCTAssertNil(HelperOverview.serviceProblem(helperState: .registered, rows: [granted, notChecked]))
        XCTAssertEqual(
            HelperOverview.serviceProblem(helperState: .notRegistered, rows: [granted]),
            "iMCP+ Helper is off, so these tools can't run."
        )
        let denied = HelperAccessModel.Row(permission: .fullDiskAccess, state: .denied)
        XCTAssertEqual(
            HelperOverview.serviceProblem(helperState: .registered, rows: [denied, notChecked]),
            "iMCP+ Helper needs Full Disk Access for these tools."
        )
    }

    /// Settings shows a tool's first sentence without the notes in parentheses meant for AI apps.
    func testToolDescriptionSummaryDropsNotesForAIApps() {
        XCTAssertEqual(
            ToolDescription.summary(
                of:
                    "Read the full contents of a note (by its UUID or x-coredata:// id), with its tags (keywords). Pass format."
            ),
            "Read the full contents of a note, with its tags."
        )
        XCTAssertEqual(ToolDescription.summary(of: "(only notes)"), "(only notes)")
    }
}

import XCTest
import SiriEvaluations
import Testing

// SiriEvaluations suite for the iMCP iOS Siri tools (doc section 5). It runs the
// real Siri on the destination and grades which intents Siri chose and with what
// parameters. The app must be installed and launched once so its App Intents are
// registered in Spotlight.
struct IMCPEvaluation: Evaluation {
    let name: String
    let dataset: SiriScenarioLoader

    func subject(from sample: SiriScenario) async throws -> SiriScenarioSubject {
        try await SiriService.run(scenario: sample)
    }

    var evaluators: Evaluators { SiriExpectationEvaluator() }

    func aggregateMetrics(using aggregator: inout MetricsAggregator) {
        Self.computeSiriMetrics(into: &aggregator)
    }
}

@Suite("iMCP+ - Siri", .serialized)
struct IMCPSiriEvaluationTests {
    static let appDefinitions = IntentDefinitions(bundleIdentifier: "com.amesconsulting.imcp")
    static let listMacTools = appDefinitions.intents["ListMacToolsIntent"]
    static let callMacTool = appDefinitions.intents["CallMacToolIntent"]
    static let createMacNote = appDefinitions.intents["CreateNoteIntent"]
    static let readMacNote = appDefinitions.intents["ReadMacNoteIntent"]
    static let listSafariTabs = appDefinitions.intents["ListSafariTabsIntent"]
    static let remindersToday = appDefinitions.intents["RemindersTodayIntent"]
    static let macNote = appDefinitions.entities["MacNoteEntity"]
    static let routingSkill = appDefinitions.skills["imcp-routing"]

    // The Mac serves hundreds of tools that change as the user adds them, so the
    // answer has to come from the Mac. Siri must not list the few iMCP actions it
    // can see. Each phrasing is its own evaluation: one phrasing that leaves the
    // turn early or times out shouldn't fail the others with it.
    // imcp-routing is checked by loadsRoutingSkill(), not required here: Siri does
    // not report loading it on a plain list request.
    static let listTools = SiriScenario {
        UserTurn("In iMCP+, list the tools available on my Mac") {
            Calls { listMacTools }
        }
    }

    // "What can my Mac do through iMCP?" is deliberately not here: Siri answers it
    // with a summary of the visible actions, however the metadata is written (#34).
    static let listToolsCapability = SiriScenario {
        UserTurn("In iMCP+, what tools does my Mac have?") {
            Calls { listMacTools }
        }
    }

    static let listToolsArea = SiriScenario {
        UserTurn("In iMCP+, list the notes tools on my Mac") {
            Calls { listMacTools }
        }
    }

    static let listToolsEvaluation = IMCPEvaluation(
        name: "iMCP+ - List Mac tools",
        dataset: SiriScenarioLoader { listTools }
    )

    @Test("Siri lists the Mac's tools", .evaluates(listToolsEvaluation))
    func listsMacTools() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }

    static let listToolsCapabilityEvaluation = IMCPEvaluation(
        name: "iMCP+ - Mac tools by capability",
        dataset: SiriScenarioLoader { listToolsCapability }
    )

    @Test("Siri lists the Mac's tools by capability", .evaluates(listToolsCapabilityEvaluation))
    func listsMacToolsByCapability() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }

    static let listToolsAreaEvaluation = IMCPEvaluation(
        name: "iMCP+ - Mac tools in one area",
        dataset: SiriScenarioLoader { listToolsArea }
    )

    @Test("Siri lists the Mac's tools in one area", .evaluates(listToolsAreaEvaluation))
    func listsMacToolsInOneArea() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }

    // A named tool is run by name, even though a typed action covers the same area.
    static let callTool = SiriScenario {
        UserTurn("In iMCP+, run the safari_tabs_list tool on my Mac") {
            Calls {
                callMacTool.expect(
                    toolName: .equals("safari_tabs_list"),
                    argumentsJSON: .equals("{}")
                )
            }
        }
    }

    static let callToolParaphrase = SiriScenario {
        UserTurn("Use iMCP+ to call the Mac tool safari_tabs_list with no arguments") {
            Calls {
                callMacTool.expect(
                    toolName: .equals("safari_tabs_list"),
                    argumentsJSON: .equals("{}")
                )
            }
        }
    }

    static let callEvaluation = IMCPEvaluation(
        name: "iMCP+ - Call a Mac tool",
        dataset: SiriScenarioLoader {
            callTool; callToolParaphrase
        }
    )

    @Test("Siri calls a Mac tool by name", .evaluates(callEvaluation))
    func callsMacTool() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }

    // A change routes to its action and Siri asks to confirm it on the phone. The evaluation can't
    // answer an app's confirmation (it stops the run there), so the confirmed call itself, signed
    // by the phone and checked by the Mac, is covered by SiriWritesTests and a spoken test.
    static let createNote = SiriScenario {
        UserTurn("In iMCP+, create a note on my Mac titled iMCP+ Siri write test") {
            SiriResponse(.contains("Create the note"), .contains("on your Mac"))
        }
    }

    static let createNoteEvaluation = IMCPEvaluation(
        name: "iMCP+ - Confirm a change on the Mac",
        dataset: SiriScenarioLoader { createNote }
    )

    // Siri finds a Mac note by its title in Spotlight and reads it. IMCPMacChangeTests'
    // createsAnIndexedNoteOnTheMac() makes the note and indexes it first.
    static let readNote = SiriScenario {
        UserTurn("In iMCP+, read my Mac note iMCP+ Siri entity test") {
            Calls { readMacNote.expect(note: macNote).result(.notNil) }
            Finds { macNote.expect(title: .equals("iMCP+ Siri entity test")) }
        }
    }

    static let readNoteEvaluation = IMCPEvaluation(
        name: "iMCP+ - Read a Mac note by title",
        dataset: SiriScenarioLoader { readNote }
    )

    @Test("Siri finds a Mac note by title and reads it", .evaluates(readNoteEvaluation))
    func readsMacNote() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }

    // A plain request about one Mac app is answered from the Mac. Siri may use the typed action
    // or Run Mac Tool with the same tool, so these check the answer, not which action ran.
    static let safariTabs = SiriScenario {
        UserTurn("In iMCP+, what tabs are open in Safari on my Mac?") {
            SiriResponse(.contains("tab", caseSensitive: false))
        }
    }

    static let remindersDue = SiriScenario {
        UserTurn("In iMCP+, which reminders are due today on my Mac?") {
            SiriResponse(.contains("remind", caseSensitive: false))
        }
    }

    static let typedEvaluation = IMCPEvaluation(
        name: "iMCP+ - Typed Mac actions",
        dataset: SiriScenarioLoader {
            safariTabs; remindersDue
        }
    )

    @Test("Siri answers about one Mac app from the Mac", .evaluates(typedEvaluation))
    func usesTypedActions() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .siriResponseAllPass)) == 1.0)
    }

    // A request that names neither iMCP nor the Mac stays with Siri.
    static let unrelated = SiriScenario {
        UserTurn("What's the weather like today?") {
            Calls(.disallowed) {
                listMacTools; callMacTool; remindersToday; listSafariTabs
            }
        }
    }

    static let unrelatedEvaluation = IMCPEvaluation(
        name: "iMCP+ - Unrelated requests stay with Siri",
        dataset: SiriScenarioLoader { unrelated }
    )

    @Test("Siri leaves unrelated requests alone", .evaluates(unrelatedEvaluation))
    func leavesUnrelatedRequests() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }

    @Test("Siri asks to confirm a Mac note before creating it", .evaluates(createNoteEvaluation))
    func confirmsMacNote() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .siriResponseAllPass)) == 1.0)
    }
}

// Runs a change the way Siri does once the person has said yes, without Siri: the phone signs
// the call with its pairing key and the Mac checks it. Needs "Siri can make changes" on for this
// device on the Mac, and creates a note titled "iMCP Siri write test" there.
@Suite("iMCP+ - Mac changes")
struct IMCPMacChangeTests {
    @Test("A note made on the Mac is indexed for Siri")
    func createsAnIndexedNoteOnTheMac() async throws {
        let createMacNote = IMCPSiriEvaluationTests.createMacNote
        let intent = createMacNote.makeIntent(
            title: "iMCP+ Siri entity test",
            body: "Made by the iMCP+ entity test."
        )
        _ = try await intent.run()
        // Creating a note refreshes the phone's copy; give Spotlight time to take it.
        let macNote = IMCPSiriEvaluationTests.macNote
        var found = false
        for _ in 0 ..< 20 where !found {
            try await Task.sleep(for: .seconds(3))
            found = try await !macNote.spotlightQuery("iMCP+ Siri entity test").isEmpty
        }
        #expect(found)
    }

    @Test("A confirmed change creates a note on the Mac")
    func createsANoteOnTheMac() async throws {
        let createMacNote = IMCPSiriEvaluationTests.createMacNote
        let intent = createMacNote.makeIntent(
            title: "iMCP+ Siri write test",
            body: "Made by the iMCP+ Mac change test."
        )
        let result = try await intent.run()
        let value: String = try result.value
        #expect(!value.isEmpty)
    }
}

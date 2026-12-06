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

@Suite("iMCP - Siri", .serialized)
struct IMCPSiriEvaluationTests {
    static let appDefinitions = IntentDefinitions(bundleIdentifier: "com.amesconsulting.imcp")
    static let listMacTools = appDefinitions.intents["ListMacToolsIntent"]
    static let callMacTool = appDefinitions.intents["CallMacToolIntent"]
    static let routingSkill = appDefinitions.skills["imcp-routing"]

    // The Mac serves hundreds of tools that change as the user adds them, so the
    // answer has to come from the Mac. Siri must not list the few iMCP actions it
    // can see. Each phrasing is a separate scenario because Siri is nondeterministic.
    static let listTools = SiriScenario {
        UserTurn("In iMCP, list the tools available on my Mac") {
            Calls { listMacTools }
        }
    }

    static let listToolsParaphrase = SiriScenario {
        UserTurn("What can my Mac do through iMCP?") {
            Calls { listMacTools }
        }
    }

    static let listToolsEvaluation = IMCPEvaluation(
        name: "iMCP - List Mac tools",
        dataset: SiriScenarioLoader {
            listTools; listToolsParaphrase
        }
    )

    @Test("Siri lists the Mac's tools", .evaluates(listToolsEvaluation))
    func listsMacTools() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }

    // The routing skill is what tells Siri to fetch the Mac's list instead of
    // answering from the actions it can see, so it is checked on its own.
    static let routing = SiriScenario {
        UserTurn("In iMCP, what tools does my Mac have for notes?") {
            Loads(.required) { routingSkill }
            Calls { listMacTools }
        }
    }

    static let routingEvaluation = IMCPEvaluation(
        name: "iMCP - Routing skill",
        dataset: SiriScenarioLoader { routing }
    )

    @Test("Siri loads the routing skill", .evaluates(routingEvaluation))
    func loadsRoutingSkill() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .skillsLoadedAllPass)) == 1.0)
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }

    // A named tool is run by name, even though a typed action covers the same area.
    static let callTool = SiriScenario {
        UserTurn("In iMCP, run the safari_tabs_list tool on my Mac") {
            Calls {
                callMacTool.expect(
                    toolName: .equals("safari_tabs_list"),
                    argumentsJSON: .equals("{}")
                )
            }
        }
    }

    static let callToolParaphrase = SiriScenario {
        UserTurn("Use iMCP to call the Mac tool safari_tabs_list with no arguments") {
            Calls {
                callMacTool.expect(
                    toolName: .equals("safari_tabs_list"),
                    argumentsJSON: .equals("{}")
                )
            }
        }
    }

    static let callEvaluation = IMCPEvaluation(
        name: "iMCP - Call a Mac tool",
        dataset: SiriScenarioLoader {
            callTool; callToolParaphrase
        }
    )

    @Test("Siri calls a Mac tool by name", .evaluates(callEvaluation))
    func callsMacTool() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }
}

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

    static let listTools = SiriScenario {
        UserTurn("In iMCP, list the tools available on my Mac") {
            Calls { listMacTools }
        }
    }

    static let evaluation = IMCPEvaluation(
        name: "iMCP - List Mac tools",
        dataset: SiriScenarioLoader { listTools }
    )

    @Test("Siri lists the Mac tools", .evaluates(evaluation))
    func listsMacTools() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }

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

    static let callEvaluation = IMCPEvaluation(
        name: "iMCP - Call a Mac tool",
        dataset: SiriScenarioLoader { callTool }
    )

    @Test("Siri calls a Mac tool by name", .evaluates(callEvaluation))
    func callsMacTool() {
        let result = EvaluationContext.current.result
        #expect(result.aggregateValue(.mean(of: .intentsAllPass)) == 1.0)
    }
}

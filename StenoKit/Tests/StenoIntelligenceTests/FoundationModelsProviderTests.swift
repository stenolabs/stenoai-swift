import FoundationModels
import StenoDomain
import Testing
@testable import StenoIntelligence

@Suite("Apple Foundation Models text provider")
struct FoundationModelsProviderTests {
    @Test("context budget reserves output and safety tokens")
    func contextBudgetReservesOutputAndSafetyTokens() {
        let window = TextModelContextWindow(
            maximumTokens: 4_096,
            reservedResponseTokens: 1_024,
            safetyTokens: 128
        )

        #expect(window.maximumInputTokens == 2_944)
    }

    @Test("system model variants are preserved in immutable report metadata")
    func systemModelVariantMetadata() {
        #expect(
            FoundationModelsProvider.engineDescriptor(for: .coreAdvanced3)
                == EngineDescriptor(
                    name: "FoundationModels",
                    version: "26.0",
                    modelVersion: "AFM 3 Core Advanced"
                )
        )
        #expect(
            FoundationModelsProvider.engineDescriptor(for: .core3)
                == EngineDescriptor(
                    name: "FoundationModels",
                    version: "26.0",
                    modelVersion: "AFM 3 Core"
                )
        )
        #expect(
            FoundationModelsProvider.engineDescriptor(for: .unknown("AFM Future"))
                .modelVersion == "AFM Future"
        )
        #expect(
            FoundationModelsProvider.engineDescriptor(for: .unknown(""))
                .modelVersion == "SystemLanguageModel"
        )
    }

    @Test("pre-26.4 token estimates are conservative for UTF-8 input")
    func conservativeTokenEstimate() {
        #expect(FoundationModelsProvider.conservativeTokenCount("abc") == 2)
        #expect(FoundationModelsProvider.conservativeTokenCount("ä") == 1)
        #expect(FoundationModelsProvider.conservativeTokenCount("") == 1)
    }

    @Test("Apple context overflow maps to the shared adaptive-rendering error")
    func contextOverflowMapping() {
        let context = LanguageModelSession.GenerationError.Context(
            debugDescription: "test overflow"
        )

        #expect(FoundationModelsProvider.isContextWindowError(
            LanguageModelSession.GenerationError.exceededContextWindowSize(context)
        ))
        #expect(!FoundationModelsProvider.isContextWindowError(
            LanguageModelSession.GenerationError.rateLimited(context)
        ))
        #expect(FoundationModelsProvider.isBackgroundLimitError(
            LanguageModelSession.GenerationError.rateLimited(context)
        ))
    }

    @Test("prompt timestamps are rounded to milliseconds")
    func promptTimestampsAreRounded() {
        #expect(FoundationModelsProvider.formattedTimestamp(3.4200000000000004) == "3.420")
        #expect(FoundationModelsProvider.formattedTimestamp(12.0) == "12.000")
    }
}

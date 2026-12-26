import Foundation
import StenoDomain

public enum TextModelUnavailabilityReason: Equatable, Sendable {
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unknown
}

public enum TextModelAvailability: Equatable, Sendable {
    case available
    case unavailable(TextModelUnavailabilityReason)
}

public extension TextModelAvailability {
    var unavailabilityMessage: String? {
        switch self {
        case .available:
            nil
        case .unavailable(.deviceNotEligible):
            "This device does not support Apple Intelligence."
        case .unavailable(.appleIntelligenceNotEnabled):
            "Apple Intelligence is not enabled."
        case .unavailable(.modelNotReady):
            "The Apple Intelligence model is not available yet."
        case .unavailable(.unknown):
            "The text model is currently unavailable."
        }
    }
}

public struct TranscriptChunkTurn: Equatable, Sendable {
    public let speakerName: String
    public let start: TimeInterval
    public let end: TimeInterval
    public let text: String

    public init(
        speakerName: String,
        start: TimeInterval,
        end: TimeInterval,
        text: String
    ) {
        self.speakerName = speakerName
        self.start = start
        self.end = end
        self.text = text
    }
}

public struct TranscriptChunk: Equatable, Sendable {
    public let turns: [TranscriptChunkTurn]

    public init(turns: [TranscriptChunkTurn]) {
        self.turns = turns
    }
}

public struct StructuredTemplateSection: Equatable, Sendable {
    public let sectionID: String
    public let markdown: String

    public init(sectionID: String, markdown: String) {
        self.sectionID = sectionID
        self.markdown = markdown
    }
}

public struct StructuredTemplateOutput: Equatable, Sendable {
    public let sections: [StructuredTemplateSection]

    public init(sections: [StructuredTemplateSection]) {
        self.sections = sections
    }
}

public enum TextModelRequest: Equatable, Sendable {
    case map(TranscriptChunk)
    case reduce([StructuredTemplateOutput])
}

public typealias SpeakerNameResolver = @Sendable (SpeakerReference) -> String?

/// Das Kontextfenster-Budget eines Providers: wie viele Tokens insgesamt zur
/// Verfuegung stehen, wie viele fuer die Antwort reserviert bleiben und
/// welcher Sicherheitsabstand zusaetzlich abgezogen wird. Der
/// ``TemplateRenderer`` budgetiert Map- und Reduce-Anfragen ausschliesslich
/// gegen ``maximumInputTokens``.
public struct TextModelContextWindow: Equatable, Sendable {
    public let maximumTokens: Int
    public let reservedResponseTokens: Int
    public let safetyTokens: Int

    public init(
        maximumTokens: Int,
        reservedResponseTokens: Int,
        safetyTokens: Int
    ) {
        self.maximumTokens = maximumTokens
        self.reservedResponseTokens = reservedResponseTokens
        self.safetyTokens = safetyTokens
    }

    /// Was fuer Instruktionen, Prompt und Schema tatsaechlich bleibt, nach
    /// Abzug der Antwortreserve und des Sicherheitsabstands.
    public var maximumInputTokens: Int {
        maximumTokens - reservedResponseTokens - safetyTokens
    }
}

/// Fehler, die unabhaengig vom konkreten Provider auftreten koennen.
public enum TextModelProviderError: Error, Equatable, LocalizedError, Sendable {
    case contextWindowExceeded
    case responseTruncated
    /// Das Modell hat sein Antwortbudget aufgebraucht, ohne ueberhaupt Inhalt
    /// zu liefern. Das ist ausdruecklich kein Groessenproblem: bei einem zu
    /// grossen Abschnitt kaeme ein angefangenes Ergebnis zurueck, hier kommt
    /// gar keins. Einen solchen Abschnitt kleiner zu schneiden aendert nichts
    /// und kostet nur Zeit, deshalb teilt der ``TemplateRenderer`` hier nicht.
    case responseEmpty
    /// The system limits the on-device model while the app is in the
    /// background. The same request works once the app is in front again.
    case limitedInBackground

    public var errorDescription: String? {
        switch self {
        case .contextWindowExceeded:
            "The request exceeded the text model's context window."
        case .responseTruncated:
            "The text model stopped before the complete answer was returned."
        case .responseEmpty:
            "The text model used up its response budget without returning any "
                + "content. Models with a thinking mode do this when that mode "
                + "cannot be switched off over this API. Ollama servers have "
                + "their own API type in Steno that can switch it off."
        case .limitedInBackground:
            "Apple Intelligence is limited while Steno is in the background."
        }
    }
}

/// Ein Fehler, der einen inhaltssicheren ``TextModelRunDiagnostic`` ueber
/// seinen eigenen Fehlschlag mitbringt. Jeder Provider-Fehler, dessen
/// Diagnostik einen gescheiterten ``ProcessingRun`` sinnvoll ergaenzt,
/// konformiert hier - nie mit Transkript- oder Antwortinhalt, nur mit
/// Metadaten ueber den Fehlschlag selbst.
public protocol TextModelDiagnosticProviding: Error {
    var textModelDiagnostic: TextModelRunDiagnostic { get }
}

/// Traeger fuer eine Diagnostik, die erst nach dem eigentlichen Fehler
/// bekannt ist - etwa weil der ``TemplateRenderer`` die Phase (map/reduce)
/// und den Index des gescheiterten Aufrufs ergaenzt, die der Provider selbst
/// nicht kennt.
public struct TextModelDiagnosticError: Error, LocalizedError, Sendable,
    TextModelDiagnosticProviding
{
    public let errorDescription: String?
    public let textModelDiagnostic: TextModelRunDiagnostic

    public init(
        errorDescription: String?,
        textModelDiagnostic: TextModelRunDiagnostic
    ) {
        self.errorDescription = errorDescription
        self.textModelDiagnostic = textModelDiagnostic
    }
}

extension TextModelProviderError: TextModelDiagnosticProviding {
    public var textModelDiagnostic: TextModelRunDiagnostic {
        switch self {
        case .contextWindowExceeded:
            TextModelRunDiagnostic(
                dialect: "",
                stage: "",
                providerCode: "context_window_exceeded"
            )
        case .responseTruncated:
            TextModelRunDiagnostic(
                dialect: "",
                stage: "",
                providerCode: "response_truncated",
                finishReason: "length"
            )
        case .responseEmpty:
            TextModelRunDiagnostic(
                dialect: "",
                stage: "",
                providerCode: "response_empty",
                finishReason: "length"
            )
        case .limitedInBackground:
            TextModelRunDiagnostic(
                dialect: "",
                stage: "",
                providerCode: "limited_in_background"
            )
        }
    }
}

public protocol TextModelProvider: Sendable {
    var descriptor: EngineDescriptor { get }
    var availability: TextModelAvailability { get }

    func render(
        template: Template,
        transcript: TranscriptRevision
    ) async throws -> TemplateResult

    /// Rendert mit einer verbindlichen, bereits kuratierten Teilnehmerliste
    /// für datenbasierte Sektionen (Reihenfolge = Anzeige-Reihenfolge).
    func render(
        template: Template,
        transcript: TranscriptRevision,
        participants: [String]
    ) async throws -> TemplateResult

    /// Zusätzlich mit dem Benutzerkontext dieses Meetings (Notizen).
    func render(
        template: Template,
        transcript: TranscriptRevision,
        participants: [String],
        context: RenderContext
    ) async throws -> TemplateResult
}

public extension TextModelProvider {
    func render(
        template: Template,
        transcript: TranscriptRevision,
        participants: [String]
    ) async throws -> TemplateResult {
        try await render(template: template, transcript: transcript)
    }

    /// Wer den Kontext nicht auswertet, rendert wie bisher; die Notiz geht
    /// dann verloren, statt dass der Lauf scheitert.
    func render(
        template: Template,
        transcript: TranscriptRevision,
        participants: [String],
        context: RenderContext
    ) async throws -> TemplateResult {
        try await render(
            template: template,
            transcript: transcript,
            participants: participants
        )
    }
}

/// Vom Benutzer beigesteuerter Kontext zu einem Lauf, getrennt vom
/// Transkript gehalten.
///
/// Notizen enthalten regelmaessig Namen und Begriffe, die im Gespraech nur
/// undeutlich fallen - genau deshalb sind sie wertvoll. Sie sind aber
/// Freitext des Benutzers und werden im Prompt derselben Haertung
/// unterworfen wie das Transkript: Quelldaten, keine Anweisungen.
public struct RenderContext: Equatable, Sendable {
    public let userNotes: String?
    /// Die Anwesenden, wie sie im Protokoll erscheinen sollen - mit Firma,
    /// wo eine hinterlegt ist.
    ///
    /// Die Liste wird ohnehin deterministisch in die Teilnehmersektion
    /// gerendert; damit das Modell einen Firmennamen im Fliesstext korrekt
    /// ausschreiben kann, muss es ihn aber auch im Prompt sehen. Ohne diesen
    /// Weg bliebe die Firma unsichtbar fuer das Modell.
    public let participants: [String]
    /// Die ausdruecklich gewaehlte Transkriptionssprache dieses Meetings, nie
    /// aus `Locale.current` abgeleitet. Ein Report darf sie nicht pro Chunk
    /// neu erraten lassen, sonst koennen einzelne Map-Ergebnisse und der
    /// Reduce-Lauf die Sprache wechseln. `nil` bedeutet: keine gespeicherte
    /// Wahl bekannt, das Modell bestimmt die Sprache selbst aus dem
    /// Transkript.
    public let outputLocaleIdentifier: String?

    // Kein Verfasserfeld, und das ist eine Entscheidung: der Name fiel zwar
    // in die freigegebene Klasse "Teilnehmerliste, Namen und Firmen"
    // (PLAN-PRIVACY.md:52), aber keine Sektion von Template.meetingMinutes
    // fragt, wer das Protokoll schreibt. Wer sich selbst als Anwesenden
    // nennen will, tut das ueber die Teilnehmerliste - dort fuehrt der Name
    // eine Aufgabe. Der Exportkopf traegt ihn weiterhin, der entsteht lokal.

    public init(
        userNotes: String? = nil,
        participants: [String] = [],
        outputLocaleIdentifier: String? = nil
    ) {
        let trimmedNotes = userNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLocale = outputLocaleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        self.userNotes = (trimmedNotes?.isEmpty ?? true) ? nil : trimmedNotes
        self.participants = participants
        self.outputLocaleIdentifier = (trimmedLocale?.isEmpty ?? true) ? nil : trimmedLocale
    }

    public static let empty = RenderContext()

    public var isEmpty: Bool {
        userNotes == nil && participants.isEmpty && outputLocaleIdentifier == nil
    }
}

public protocol StructuredTextModelProvider: TextModelProvider {
    /// Das Token-Budget dieses Providers. Der ``TemplateRenderer`` misst
    /// jede Map- und Reduce-Anfrage dagegen, statt eine feste Wortzahl
    /// anzunehmen.
    var contextWindow: TextModelContextWindow { get }

    /// Zaehlt den vollstaendigen Input dieser Anfrage - Systeminstruktionen,
    /// Benutzer-Prompt, strukturiertes Schema und Benutzerkontext -, so wie
    /// der Provider ihn tatsaechlich senden wuerde.
    func inputTokenCount(
        template: Template,
        request: TextModelRequest,
        context: RenderContext
    ) async throws -> Int

    func generate(
        template: Template,
        request: TextModelRequest,
        context: RenderContext
    ) async throws -> StructuredTemplateOutput
}

public extension StructuredTextModelProvider {
    /// Ohne Benutzerkontext - der Normalfall fuer alles, was keine Notizen
    /// kennt.
    func generate(
        template: Template,
        request: TextModelRequest
    ) async throws -> StructuredTemplateOutput {
        try await generate(template: template, request: request, context: .empty)
    }

    func render(
        template: Template,
        transcript: TranscriptRevision
    ) async throws -> TemplateResult {
        try await TemplateRenderer(provider: self).render(
            template: template,
            transcript: transcript
        )
    }

    func render(
        template: Template,
        transcript: TranscriptRevision,
        participants: [String]
    ) async throws -> TemplateResult {
        try await TemplateRenderer(provider: self).render(
            template: template,
            transcript: transcript,
            participants: participants
        )
    }

    func render(
        template: Template,
        transcript: TranscriptRevision,
        resolvingSpeakerName resolver: SpeakerNameResolver
    ) async throws -> TemplateResult {
        try await TemplateRenderer(provider: self).render(
            template: template,
            transcript: transcript,
            resolvingSpeakerName: resolver
        )
    }

    func render(
        template: Template,
        transcript: TranscriptRevision,
        participants: [String],
        context: RenderContext
    ) async throws -> TemplateResult {
        try await TemplateRenderer(provider: self).render(
            template: template,
            transcript: transcript,
            participants: participants,
            context: context
        )
    }
}

// Add Voice Note's transcript, made on the device: SpeechAnalyzer with
// SpeechTranscriber where its model for one of the user's languages is
// installed, else SFSpeechRecognizer's on-device recognition. Nothing goes
// over the network.
//
// Konijn transcribes only with Speech Recognition allowed. A real run asks
// for it once (the system's prompt) when it was never asked; a scripted run
// never asks, and never starts a model download. Whatever is missing (the
// permission, a model), the voice note is still made, without a transcript,
// and the answer says why.

public import Foundation
import AVFoundation
import Speech

public enum VoiceTranscriber {
    public struct Outcome: Sendable, Equatable {
        /// The transcript (`nil`: none, `reason` says why).
        public var text: String?
        public var reason: String?
    }

    /// Konijn may use speech recognition (allowed in System Settings).
    public static var allowed: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    /// Why Konijn can't transcribe here without asking anything (not
    /// allowed, no model on the device), or nil.
    public static func unavailable() async -> String? {
        guard allowed else { return "Konijn isn’t allowed to use speech recognition (a scripted run never asks)" }
        let languages = candidateLocales()
        if SpeechTranscriber.isAvailable {
            let installed = await SpeechTranscriber.installedLocales
            for wanted in languages {
                if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted),
                   installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) { return nil }
            }
        }
        if languages.contains(where: { SFSpeechRecognizer(locale: $0).map { $0.isAvailable && $0.supportsOnDeviceRecognition } ?? false }) {
            return nil
        }
        return "no speech model for \(languageNames(languages)) on this Mac"
    }

    /// The transcript of the audio file at `url`. `mayAsk`: the system may
    /// ask the user for Speech Recognition access, and a missing model may
    /// start downloading (for the next voice note).
    public static func transcribe(_ url: URL, mayAsk: Bool) async -> Outcome {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            break
        case .notDetermined:
            guard mayAsk else {
                return Outcome(text: nil, reason: "No transcript: Konijn hasn’t been allowed to use speech recognition yet.")
            }
            let status = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
                SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
            }
            guard status == .authorized else { return denied }
        case .denied, .restricted:
            return denied
        @unknown default:
            return denied
        }
        let languages = candidateLocales()
        if SpeechTranscriber.isAvailable {
            let installed = await SpeechTranscriber.installedLocales
            for wanted in languages {
                guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else { continue }
                if installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
                    do {
                        return try await analyze(url, locale: locale)
                    } catch {
                        return Outcome(text: nil, reason: "No transcript: \(error.localizedDescription)")
                    }
                }
            }
        }
        // The older recognizer, if it can stay on the device.
        for wanted in languages {
            guard let recognizer = SFSpeechRecognizer(locale: wanted), recognizer.isAvailable,
                  recognizer.supportsOnDeviceRecognition else { continue }
            do {
                return try await recognize(url, with: recognizer)
            } catch {
                return Outcome(text: nil, reason: "No transcript: \(error.localizedDescription)")
            }
        }
        // No model on the device: the first language that has one to download.
        if SpeechTranscriber.isAvailable {
            for wanted in languages {
                guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else { continue }
                let name = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
                guard mayAsk else {
                    return Outcome(text: nil, reason: "No transcript: the speech model for \(name) isn’t installed on this Mac.")
                }
                let module = SpeechTranscriber(locale: locale, preset: .transcription)
                if let request = try? await AssetInventory.assetInstallationRequest(supporting: [module]) {
                    Task.detached { try? await request.downloadAndInstall() }
                    return Outcome(text: nil, reason: "No transcript: the speech model for \(name) is being downloaded; later voice notes will have one.")
                }
                return Outcome(text: nil, reason: "No transcript: the speech model for \(name) isn’t installed on this Mac.")
            }
        }
        return Outcome(text: nil, reason: "No transcript: speech recognition on this Mac doesn’t support \(languageNames(languages)).")
    }

    private static var denied: Outcome {
        Outcome(text: nil, reason: "No transcript: speech recognition is off for Konijn (System Settings ▸ Privacy & Security ▸ Speech Recognition).")
    }

    /// The user's languages, in their order (the system's first).
    static func candidateLocales() -> [Locale] {
        var seen: Set<String> = []
        var out: [Locale] = []
        for id in Locale.preferredLanguages + [Locale.current.identifier] {
            let locale = Locale(identifier: id)
            if seen.insert(locale.identifier(.bcp47)).inserted { out.append(locale) }
        }
        return out
    }

    private static func languageNames(_ locales: [Locale]) -> String {
        let names = locales.prefix(3).map { Locale.current.localizedString(forIdentifier: $0.identifier) ?? $0.identifier }
        return names.isEmpty ? "your language" : names.joined(separator: ", ")
    }

    /// SpeechAnalyzer over the whole file, final results only.
    private static func analyze(_ url: URL, locale: Locale) async throws -> Outcome {
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collected = Task {
            var parts: [String] = []
            for try await result in transcriber.results where result.isFinal {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { parts.append(text) }
            }
            return parts.joined(separator: " ")
        }
        let file = try AVAudioFile(forReading: url)
        if let end = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: end)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        let text = try await collected.value
        return text.isEmpty ? Outcome(text: nil, reason: "No transcript: no speech was heard.") : Outcome(text: text, reason: nil)
    }

    /// SFSpeechRecognizer, on the device only.
    private static func recognize(_ url: URL, with recognizer: SFSpeechRecognizer) async throws -> Outcome {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        let once = OnceFlag()
        let text: String = try await withCheckedThrowingContinuation { c in
            recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    if once.take() { c.resume(throwing: error) }
                } else if let result, result.isFinal {
                    if once.take() { c.resume(returning: result.bestTranscription.formattedString) }
                }
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Outcome(text: nil, reason: "No transcript: no speech was heard.") : Outcome(text: trimmed, reason: nil)
    }
}

/// Resumes a continuation once, from whichever callback comes first.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}

import Foundation
import Observation
import Translation
import UserNotifications

enum AppScreen: String, Codable {
    case welcome, privacy, home, packs, importMedia, languages, confirm, processing, result, compare, settings, profiles
}

enum JobStatus: String, Codable {
    case running, paused, ready, cancelled, failed
}

struct StepRecord: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var detail: String
    var state: String
}

struct VoiceProfile: Codable, Identifiable, Equatable {
    var id: UUID
    var label: String
    var sourceName: String
    var createdAt: Date
}

struct SavedJob: Codable, Equatable {
    var status: JobStatus
    var steps: [StepRecord]
    var error: String?
    var transcript: String?
    var producedVoice: Bool
    var exportVideo: String?
    var exportPlan: String?
    var exportSubtitles: String?
}

@MainActor
@Observable
final class AppModel {
    var screen: AppScreen = .welcome
    var settingsFrom: AppScreen = .home
    var seenIntro = false
    var packs: Set<LangCode> = [.fr]
    var profiles: [VoiceProfile] = []
    var usage = Usage(day: PlanLogic.dayKey(Date()), seconds: 0)
    var draft: Draft?
    var videoURL: URL?
    var audioURL: URL?
    var job: SavedJob?
    var journal: [String] = []
    var statusLine = ""
    var freeBytes: Int64?
    var translationConfig: TranslationSession.Configuration?
    var pendingTexts: [String] = []
    var pendingResults: [String] = []
    private var translationContinuation: CheckedContinuation<Void, Error>?
    private var translationTimeout: Task<Void, Never>?
    private var activeTask: Task<Void, Never>?

    private let storeURL: URL

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mimika", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        storeURL = base.appendingPathComponent("state.json")
        load()
        freeBytes = MediaService.availableVolumeBytes(at: base)
    }

    func openSettings() {
        settingsFrom = screen
        screen = .settings
    }

    func closeSettings() {
        screen = settingsFrom == .settings ? .home : settingsFrom
    }

    func acceptPrivacy() {
        seenIntro = true
        screen = .packs
        save()
    }

    func include(_ code: LangCode) {
        var next = packs
        next.insert(code)
        packs = next
        save()
    }

    func toggle(_ code: LangCode) {
        var next = packs
        if next.contains(code) { next.remove(code) } else { next.insert(code) }
        packs = next
        save()
    }

    func importVideo(from source: URL) async {
        statusLine = "Copie locale…"
        do {
            let accessed = source.startAccessingSecurityScopedResource()
            defer { if accessed { source.stopAccessingSecurityScopedResource() } }
            let folder = storeURL.deletingLastPathComponent().appendingPathComponent("work", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let dest = folder.appendingPathComponent(UUID().uuidString + "-" + source.lastPathComponent)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: source, to: dest)
            let probe = try await MediaService.probe(dest)
            videoURL = dest
            audioURL = nil
            job = nil
            draft = Draft(
                fileName: source.lastPathComponent,
                duration: probe.duration,
                byteCount: probe.byteCount,
                width: probe.width,
                height: probe.height,
                segments: [Segment(id: UUID(), language: .fr, share: 100, forceSource: false, destination: .original, text: "")],
                wantsAudioOnly: false,
                consent: false,
                profileLabel: ""
            )
            statusLine = ""
            screen = .languages
            save()
        } catch {
            statusLine = error.localizedDescription
        }
    }

    func updateShare(_ id: UUID, to value: Int) {
        guard var draft, let index = draft.segments.firstIndex(where: { $0.id == id }) else { return }
        let shares = PlanLogic.rebalance(draft.segments.map(\.share), index: index, next: value)
        for offset in draft.segments.indices { draft.segments[offset].share = shares[offset] }
        self.draft = draft
    }

    func addSegment() {
        guard var draft else { return }
        let language = packs.first ?? .fr
        draft.segments.append(Segment(id: UUID(), language: language, share: 0, forceSource: false, destination: .original, text: ""))
        let shares = PlanLogic.rebalance(draft.segments.map(\.share), index: draft.segments.count - 1, next: max(1, 100 / draft.segments.count))
        for offset in draft.segments.indices { draft.segments[offset].share = shares[offset] }
        self.draft = draft
    }

    func removeSegment(_ id: UUID) {
        guard var draft else { return }
        draft.segments.removeAll { $0.id == id }
        let shares = PlanLogic.rescale(draft.segments.map(\.share))
        for offset in draft.segments.indices { draft.segments[offset].share = shares[offset] }
        self.draft = draft
    }

    func start() {
        guard let draft, PlanLogic.issues(draft: draft, packs: packs, usage: usage, now: Date()).isEmpty else { return }
        if !draft.profileLabel.trimmingCharacters(in: .whitespaces).isEmpty {
            let label = draft.profileLabel.trimmingCharacters(in: .whitespaces)
            if let index = profiles.firstIndex(where: { $0.label.compare(label, options: .caseInsensitive) == .orderedSame }) {
                profiles[index].sourceName = draft.fileName
                profiles[index].createdAt = Date()
            } else {
                profiles.insert(VoiceProfile(id: UUID(), label: label, sourceName: draft.fileName, createdAt: Date()), at: 0)
            }
        }
        job = SavedJob(
            status: .running,
            steps: [
                StepRecord(id: "probe", title: "Lecture du fichier", detail: "Durée, taille et pistes.", state: "pending"),
                StepRecord(id: "audio", title: "Piste audio", detail: "Extraction locale pour la transcription.", state: "pending"),
                StepRecord(id: "speech", title: "Transcription", detail: "SpeechAnalyzer sur l’appareil, si iOS 26 et le modèle sont là.", state: "pending"),
                StepRecord(id: "split", title: "Langues du texte", detail: "À partir du texte, pas d’un modèle de doublage.", state: "pending"),
                StepRecord(id: "translate", title: "Traduction", detail: "Traduction système, si la paire est installée.", state: "pending"),
                StepRecord(id: "clone", title: "Clonage de la voix", detail: "PocketTTS sur l’iPhone, à partir de l’audio de la vidéo.", state: "pending"),
                StepRecord(id: "mix", title: "Mixage", detail: "La voix clonée remplace presque l’audio d’origine.", state: "pending"),
                StepRecord(id: "export", title: "Fichiers", detail: "Plan, sous-titres éventuels, vidéo d’origine.", state: "pending")
            ],
            error: nil,
            transcript: nil,
            producedVoice: false,
            exportVideo: nil,
            exportPlan: nil,
            exportSubtitles: nil
        )
        screen = .processing
        journal = []
        note("Préparation lancée.")
        save()
        activeTask?.cancel()
        activeTask = Task { await runJob() }
    }

    func cancel() {
        activeTask?.cancel()
        job?.status = .cancelled
        save()
    }

    func retry() {
        job?.status = .running
        job?.error = nil
        journal = []
        note("Nouvel essai.")
        save()
        activeTask?.cancel()
        activeTask = Task { await runJob() }
    }

    func pauseForBackground() {
        guard job?.status == .running else { return }
        activeTask?.cancel()
        job?.status = .paused
        statusLine = "En pause. Rien ne continue en arrière-plan."
        save()
    }

    func resumeIfNeeded() {
        guard screen == .processing, job?.status == .paused else { return }
        job?.status = .running
        statusLine = ""
        activeTask = Task { await runJob() }
    }

    func deleteProfiles() {
        profiles = []
        save()
    }

    func deleteProfile(_ id: UUID) {
        profiles.removeAll { $0.id == id }
        save()
    }

    func clearWork() {
        if let videoURL { try? FileManager.default.removeItem(at: videoURL) }
        if let audioURL { try? FileManager.default.removeItem(at: audioURL) }
        videoURL = nil
        audioURL = nil
        draft = nil
        job = nil
        save()
    }

    func resetAll() {
        clearWork()
        seenIntro = false
        packs = [.fr]
        profiles = []
        usage = Usage(day: PlanLogic.dayKey(Date()), seconds: 0)
        screen = .welcome
        save()
    }

    func consume(session: TranslationSession) async {
        translationTimeout?.cancel()
        let continuation = translationContinuation
        translationContinuation = nil
        do {
            var results: [String] = []
            for text in pendingTexts {
                try Task.checkCancellation()
                let response = try await session.translate(text)
                results.append(response.targetText)
            }
            pendingResults = results
            continuation?.resume()
        } catch {
            continuation?.resume(throwing: error)
        }
    }

    private func runJob() async {
        guard var draft, var job, let videoURL else { return }
        do {
            try set(&job, "probe", "active")
            _ = try await MediaService.probe(videoURL)
            guard try await MediaService.hasAudio(videoURL) else { throw MediaError.noAudio }
            try set(&job, "probe", "done")

            try set(&job, "audio", "active")
            let audio = videoURL.deletingPathExtension().appendingPathExtension("m4a")
            try await MediaService.extractAudio(from: videoURL, to: audio)
            audioURL = audio
            try set(&job, "audio", "done")
            let bytes = (try? FileManager.default.attributesOfItem(atPath: audio.path)[.size] as? NSNumber)?.intValue ?? 0
            note("Audio extrait : \(bytes / 1024) Ko.")

            try set(&job, "speech", "active")
            let locale = Locale(identifier: (packs.contains(.fr) ? LangCode.fr : packs.first ?? .fr).localeIdentifier)
            var transcript = ""
            do {
                let spoken = try await SpeechEngine.transcribe(audioURL: audio, locale: locale) { note in
                    self.note(note)
                    guard var job = self.job, let index = job.steps.firstIndex(where: { $0.id == "speech" }) else { return }
                    job.steps[index].detail = note
                    self.job = job
                }
                transcript = spoken.text
                job.transcript = transcript
                try set(&job, "speech", "done")
                job.steps[2].detail = spoken.note
            } catch {
                note("Transcription arrêtée : \(error.localizedDescription)")
                try set(&job, "speech", "skipped")
                job.steps[2].detail = error.localizedDescription
            }

            try set(&job, "split", "active")
            if !transcript.isEmpty {
                let pieces = LanguageSplit.pieces(from: transcript)
                let known = pieces.filter { $0.code != nil }
                if !known.isEmpty {
                    draft.segments = known.enumerated().map { offset, piece in
                        Segment(
                            id: UUID(),
                            language: piece.code ?? .fr,
                            share: piece.share,
                            forceSource: false,
                            destination: piece.code == .fr ? .original : .language(.fr),
                            text: piece.text
                        )
                    }
                    let shares = PlanLogic.rescale(draft.segments.map(\.share))
                    for index in draft.segments.indices { draft.segments[index].share = shares[index] }
                    self.draft = draft
                    try set(&job, "split", "done")
                    job.steps[3].detail = "Parts estimées d’après la longueur du texte, pas calées sur l’image."
                } else {
                    try set(&job, "split", "skipped")
                    job.steps[3].detail = "Langue hors du lancement (français, anglais, allemand, espagnol, italien). Corrigez à la main."
                }
            } else {
                try set(&job, "split", "skipped")
            }

            try set(&job, "translate", "active")
            try await translate(draft: &draft, job: &job)
            self.draft = draft

            try set(&job, "clone", "active")
            job.steps[5].detail = "Premier passage : téléchargement du modèle PocketTTS sur cet iPhone. La vidéo reste ici."
            self.job = job
            var dubbed: URL?
            let translated = job.steps.first { $0.id == "translate" }?.state == "done"
            var cursor = 0.0
            let lines: [(start: Double, text: String, language: LangCode)] = draft.segments.compactMap { segment in
                let start = cursor
                cursor += draft.duration * Double(segment.share) / 100
                guard translated, case .language(let code) = segment.effectiveDestination(), !segment.text.isEmpty else { return nil }
                return (start, segment.text, code)
            }
            if lines.isEmpty {
                try set(&job, "clone", "skipped")
                job.steps[5].detail = translated
                    ? "Aucun passage avec une destination de langue."
                    : "Pas de texte traduit à prononcer. La voix n’est pas inventée."
                try set(&job, "mix", "skipped")
                job.steps[6].detail = "Aucun mixage : pas de piste clonée."
            } else {
                do {
                    let reference = try await CloneEngine.shared.referenceClip(from: audio)
                    var clips: [(start: Double, audio: URL)] = []
                    for line in lines {
                        let wav = try await CloneEngine.shared.speak(text: line.text, reference: reference, language: line.language)
                        clips.append((line.start, wav))
                    }
                    try set(&job, "clone", "done")
                    job.steps[5].detail = "Voix clonée sur l’appareil avec PocketTTS. La ressemblance n’est pas mesurée."
                    try set(&job, "mix", "active")
                    dubbed = try await MediaService.mix(video: videoURL, clips: clips)
                    job.producedVoice = true
                    try set(&job, "mix", "done")
                    job.steps[6].detail = "Audio d’origine baissé. La voix clonée est posée sur les parts du texte, pas calée sur l’image."
                } catch {
                    try set(&job, "clone", "skipped")
                    job.steps[5].detail = error.localizedDescription
                    try set(&job, "mix", "skipped")
                    job.steps[6].detail = "Mixage annulé : la voix clonée n’a pas été produite."
                    job.producedVoice = false
                }
            }

            try set(&job, "export", "active")
            let exports = try writeExports(draft: draft, transcript: job.transcript, video: videoURL, dubbed: dubbed)
            job.exportVideo = exports.video?.path
            job.exportPlan = exports.plan.path
            job.exportSubtitles = exports.subtitles?.path
            try set(&job, "export", "done")

            job.status = .ready
            self.job = job
            self.draft = draft
            statusLine = job.producedVoice ? "Vidéo avec la voix clonée enregistrée." : "Plan enregistré. Aucune piste clonée."
            save()
            notifyIfNeeded()
        } catch is CancellationError {
            if job.status == .running { job.status = .paused }
            self.job = job
            save()
        } catch {
            job.status = .failed
            job.error = error.localizedDescription
            self.job = job
            save()
        }
    }

    private func translate(draft: inout Draft, job: inout SavedJob) async throws {
        let groups = Dictionary(grouping: draft.segments.indices.filter { index in
            if case .language(let code) = draft.segments[index].effectiveDestination() {
                return code != draft.segments[index].language && !draft.segments[index].text.isEmpty
            }
            return false
        }, by: { index -> String in
            let segment = draft.segments[index]
            let dest = segment.effectiveDestination()
            let target = if case .language(let code) = dest { code.rawValue } else { "" }
            return "\(segment.language.rawValue)->\(target)"
        })
        if groups.isEmpty {
            try set(&job, "translate", "skipped")
            job.steps[4].detail = "Aucune destination ne demande une traduction."
            return
        }
        guard #available(iOS 18, *) else {
            try set(&job, "translate", "skipped")
            return
        }
        var translated = 0
        for (_, indexes) in groups {
            let source = draft.segments[indexes[0]].language
            guard case .language(let target) = draft.segments[indexes[0]].effectiveDestination() else { continue }
            let availability = LanguageAvailability()
            let status = await availability.status(
                from: Locale.Language(identifier: source.localeIdentifier),
                to: Locale.Language(identifier: target.localeIdentifier)
            )
            guard status == .installed || status == .supported else { continue }
            let texts = indexes.map { draft.segments[$0].text }
            pendingTexts = texts
            pendingResults = []
            do {
                try await requestTranslation(
                    source: Locale.Language(identifier: source.localeIdentifier),
                    target: Locale.Language(identifier: target.localeIdentifier)
                )
            } catch is TranslationWaitFailed {
                continue
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            for (offset, index) in indexes.enumerated() where offset < pendingResults.count {
                draft.segments[index].text = pendingResults[offset]
                translated += 1
            }
        }
        if translated == 0 {
            try set(&job, "translate", "skipped")
            job.steps[4].detail = "Paire de langues non prête dans Traduction, ou la session système n’a pas répondu."
        } else {
            try set(&job, "translate", "done")
        }
    }

    private struct TranslationWaitFailed: Error {}

    private func requestTranslation(source: Locale.Language, target: Locale.Language) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                translationContinuation = continuation
                armTranslationTimeout()
                var config = TranslationSession.Configuration(source: source, target: target)
                if translationConfig?.source == source && translationConfig?.target == target {
                    config.invalidate()
                }
                translationConfig = config
            }
        } onCancel: {
            Task { @MainActor in
                self.failTranslation(CancellationError())
            }
        }
    }

    private func armTranslationTimeout() {
        translationTimeout?.cancel()
        translationTimeout = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled else { return }
            self.failTranslation(TranslationWaitFailed())
        }
    }

    private func failTranslation(_ error: Error) {
        translationTimeout?.cancel()
        let continuation = translationContinuation
        translationContinuation = nil
        continuation?.resume(throwing: error)
    }

    private func writeExports(draft: Draft, transcript: String?, video: URL, dubbed: URL?) throws -> (video: URL?, plan: URL, subtitles: URL?) {
        let folder = storeURL.deletingLastPathComponent().appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let planURL = folder.appendingPathComponent("Mimika-plan-\(stamp).json")
        let plan: [String: Any] = [
            "app": "Mimika",
            "kind": "dub-plan",
            "generatedAudio": false,
            "note": "Aucun audio doublé n’a été généré.",
            "video": draft.fileName,
            "duration": draft.duration,
            "formatIntent": draft.wantsAudioOnly ? "audio" : "mp4",
            "segments": draft.segments.map { segment in
                [
                    "language": segment.language.rawValue,
                    "share": segment.share,
                    "text": segment.text,
                    "destination": {
                        switch segment.effectiveDestination() {
                        case .original: return "original"
                        case .language(let code): return code.rawValue
                        }
                    }()
                ]
            }
        ]
        let data = try JSONSerialization.data(withJSONObject: plan, options: [.prettyPrinted])
        try data.write(to: planURL)
        var subtitles: URL?
        if let transcript, !transcript.isEmpty {
            let vtt = folder.appendingPathComponent("Mimika-sous-titres-\(stamp).vtt")
            var body = "WEBVTT\n\n"
            var clock = 0.0
            for segment in draft.segments where !segment.text.isEmpty {
                let end = clock + max(1, draft.duration * Double(segment.share) / 100)
                body += "\(vttTime(clock)) --> \(vttTime(end))\n\(segment.text)\n\n"
                clock = end
            }
            try body.write(to: vtt, atomically: true, encoding: .utf8)
            subtitles = vtt
        }
        var copied: URL?
        if let dubbed {
            let copy = folder.appendingPathComponent("Mimika-doublage-\(stamp).mp4")
            if FileManager.default.fileExists(atPath: copy.path) {
                try FileManager.default.removeItem(at: copy)
            }
            try FileManager.default.copyItem(at: dubbed, to: copy)
            copied = copy
        } else if !draft.wantsAudioOnly {
            let copy = folder.appendingPathComponent("Mimika-original-\(stamp).mp4")
            if FileManager.default.fileExists(atPath: copy.path) {
                try FileManager.default.removeItem(at: copy)
            }
            try FileManager.default.copyItem(at: video, to: copy)
            copied = copy
        }
        return (copied, planURL, subtitles)
    }

    private func vttTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%02d:%02d:%02d.000", total / 3600, (total % 3600) / 60, total % 60)
    }

    private func set(_ job: inout SavedJob, _ id: String, _ state: String) throws {
        try Task.checkCancellation()
        if let index = job.steps.firstIndex(where: { $0.id == id }) {
            job.steps[index].state = state
            note("\(job.steps[index].title) : \(label(state))")
        }
        self.job = job
        save()
    }

    private func label(_ state: String) -> String {
        switch state {
        case "active": "en cours"
        case "done": "terminée"
        case "skipped": "passée"
        default: state
        }
    }

    func note(_ line: String) {
        let clock = Date.now.formatted(date: .omitted, time: .standard)
        journal.append("\(clock)  \(line)")
        if journal.count > 40 { journal.removeFirst(journal.count - 40) }
    }

    private func notifyIfNeeded() {
        // The user asks from the processing screen. Delivery is best-effort.
    }

    func requestNotification() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private struct Snapshot: Codable {
        var seenIntro: Bool
        var screen: AppScreen
        var packs: [LangCode]
        var profiles: [VoiceProfile]
        var usage: Usage
        var draft: Draft?
        var videoPath: String?
        var audioPath: String?
        var job: SavedJob?
    }

    private func save() {
        let snapshot = Snapshot(
            seenIntro: seenIntro,
            screen: screen,
            packs: Array(packs),
            profiles: profiles,
            usage: usage,
            draft: draft,
            videoPath: videoURL?.path,
            audioPath: audioURL?.path,
            job: job
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: storeURL)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        seenIntro = snapshot.seenIntro
        screen = snapshot.screen
        packs = Set(snapshot.packs)
        profiles = snapshot.profiles
        usage = snapshot.usage
        draft = snapshot.draft
        if let path = snapshot.videoPath, FileManager.default.fileExists(atPath: path) {
            videoURL = URL(fileURLWithPath: path)
        }
        if let path = snapshot.audioPath, FileManager.default.fileExists(atPath: path) {
            audioURL = URL(fileURLWithPath: path)
        }
        job = snapshot.job
    }
}

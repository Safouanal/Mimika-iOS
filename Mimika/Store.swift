import AVFoundation
import Foundation
import Observation
import Translation
import UserNotifications

enum AppScreen: String, Codable {
    case welcome, privacy, home, packs, importMedia, preview, languages, confirm, processing, result, compare, settings, profiles
}

struct SpeakerClash: Equatable {
    /// 1...4, or 5 when the person chose “5 or more”.
    var chosen: Int
    var detected: Int
}

enum JobStatus: String, Codable {
    case running, paused, ready, cancelled, failed
}

final class InspectFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = ""
    private var paused = false

    func set(_ line: String) {
        lock.lock()
        latest = line
        lock.unlock()
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func pause(_ value: Bool) {
        lock.lock()
        paused = value
        lock.unlock()
    }

    func isPaused() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused
    }

    func checkpoint() async throws {
        while isPaused() {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }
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
    var appLanguage: LangCode = L10n.preferred()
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
    var translationError: String?
    var downloadingLanguage: LangCode?
    var readyLanguages: Set<LangCode> = []
    var downloadableLanguages: Set<LangCode> = []
    var languagesKnown = false
    var analyzing = false
    var pendingImport: URL?
    /// 0 means “I don’t know”. 1...4 is an exact count. 5 means five or more.
    var peopleGuess: Int?
    var speakerClash: SpeakerClash?
    /// Time ranges of the voice that talks the most, when the user asked for one person.
    private var majoritySpans: [(Double, Double)] = []
    var recounting = false
    private var recountToken = 0
    var inspectPaused = false
    var inspectElapsed = 0
    var inspectLog: [String] = []
    let inspectFeed = InspectFeed()
    private var inspectStep = ""
    private var warmStarted = false
    private var inspectTask: Task<Void, Never>?
    private var translationContinuation: CheckedContinuation<Void, Error>?
    private var translationTimeout: Task<Void, Never>?
    private var activeTask: Task<Void, Never>?

    private let storeURL: URL

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mimika", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        storeURL = base.appendingPathComponent("state.json")
        L10n.language = appLanguage
        load()
        freeBytes = MediaService.availableVolumeBytes(at: base)
        if seenIntro { warmRecognition() }
    }

    func openSettings() {
        settingsFrom = screen
        screen = .settings
    }

    func closeSettings() {
        screen = settingsFrom == .settings ? .home : settingsFrom
    }

    func setAppLanguage(_ code: LangCode) {
        appLanguage = code
        L10n.language = code
        save()
    }

    func acceptPrivacy() {
        seenIntro = true
        screen = .home
        save()
        warmRecognition()
    }

    func warmRecognition() {
        guard !warmStarted else { return }
        warmStarted = true
        Task {
            await SpeakerSplit.prepareModels()
        }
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
        statusLine = text("import.copying")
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
            analyzing = true
            speakerClash = nil
            draft = Draft(
                fileName: source.lastPathComponent,
                duration: probe.duration,
                byteCount: probe.byteCount,
                width: probe.width,
                height: probe.height,
                segments: [],
                wantsAudioOnly: false,
                consent: false,
                profileLabel: ""
            )
            statusLine = text("inspect.people")
            inspectPaused = false
            inspectElapsed = 0
            inspectLog = []
            inspectFeed.pause(false)
            screen = .preview
            save()
            let video = dest
            inspectTask?.cancel()
            inspectTask = Task { await self.inspect(video: video) }
        } catch {
            analyzing = false
            statusLine = error.localizedDescription
        }
    }

    func stageImport(_ url: URL) {
        pendingImport = url
        speakerClash = nil
        majoritySpans = []
        statusLine = ""
    }

    func cancelImportChoice() {
        pendingImport = nil
    }

    func choosePeople(_ count: Int) async {
        guard let url = pendingImport else { return }
        pendingImport = nil
        peopleGuess = count
        speakerClash = nil
        await importVideo(from: url)
    }

    func keepChosenCount() async {
        guard let clash = speakerClash else { return }
        let limit = max(1, SpeakerSplit.speakerLimit())
        let target = clash.chosen >= 5 ? min(limit, max(5, clash.detected)) : clash.chosen
        guard target >= 1, limit >= target, clash.chosen < 5 || target >= 5 else {
            speakerClash = nil
            statusLine = text("people.cant")
            return
        }
        speakerClash = nil
        await setSpeakerCount(target)
    }

    func keepDetectedCount() {
        speakerClash = nil
    }

    func setSpeakerCount(_ count: Int) async {
        guard !analyzing, let audioURL, var draft else { return }
        if count == 1 {
            majoritySpans = Self.longestVoice(in: draft.turns)
        } else {
            majoritySpans = []
        }
        guard let found = SpeakerSplit.relabel(count: count), !found.isEmpty else { return }
        recountToken += 1
        let token = recountToken
        recounting = true
        statusLine = text("lang.recount")
        defer { if recountToken == token { recounting = false } }
        let previous = draft.segments
        let people = Array(Set(found.map(\.speaker))).sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }
        var cards: [Segment] = []
        for speaker in people {
            if recountToken != token { return }
            let owned = found.filter { $0.speaker == speaker }.sorted { ($0.end - $0.start) > ($1.end - $1.start) }
            guard let sample = owned.first else { continue }
            let inherited = previous.max { overlap($0, sample) < overlap($1, sample) }
            let clipEnd = min(sample.end, sample.start + 7)
            var excerpt = ""
            if let slice = try? await MediaService.slice(audio: audioURL, start: sample.start, end: clipEnd) {
                excerpt = ((try? await SpeechEngine.transcribeSlice(audioURL: slice)) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let language = LanguageSplit.code(of: excerpt) ?? inherited?.language ?? .fr
            let destination = inherited?.destination ?? Self.dubDestination(source: language, previous: cards)
            let share = max(1, Int(owned.reduce(0) { $0 + ($1.end - $1.start) } * 100))
            cards.append(Segment(
                id: UUID(),
                language: language,
                share: share,
                forceSource: inherited?.forceSource ?? false,
                destination: destination,
                text: String((excerpt.isEmpty ? inherited?.text ?? "" : excerpt).prefix(160)),
                speaker: speaker,
                start: owned.map(\.start).min() ?? sample.start,
                end: owned.map(\.end).max() ?? sample.end
            ))
        }
        guard recountToken == token, !cards.isEmpty else { return }
        let shares = PlanLogic.rescale(cards.map(\.share))
        for index in cards.indices { cards[index].share = shares.indices.contains(index) ? shares[index] : 0 }
        draft.turns = found.map { SpeechTurn(speaker: $0.speaker, start: $0.start, end: $0.end) }
        draft.segments = cards
        self.draft = draft
        statusLine = text("inspect.found", cards.count)
        save()
    }

    private func overlap(_ segment: Segment, _ turn: SpeakerSplit.Turn) -> Double {
        max(0, min(segment.end, turn.end) - max(segment.start, turn.start))
    }

    /// The voice that occupies the most time. Only those stretches are cloned.
    private static func longestVoice(in turns: [SpeechTurn]) -> [(Double, Double)] {
        let durations = Dictionary(grouping: turns, by: \.speaker).mapValues { group in
            group.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
        }
        guard let majority = durations.max(by: { $0.value < $1.value })?.key else { return [] }
        let seconds = durations[majority] ?? 0
        let others = durations.values.reduce(0, +) - seconds
        print(String(format: "[Mimika] majority voice %@ speaks %.1fs, other splits %.1fs", majority, seconds, max(0, others)))
        return turns
            .filter { $0.speaker == majority && $0.end - $0.start >= 0.4 }
            .map { ($0.start, $0.end) }
    }

    /// Fresh diarization, unless the person already forced a single speaker.
    /// A saved draft otherwise keeps the old regions, which mixed four people.
    private func resolvedVoices(audio: URL, draft: inout Draft) async throws -> [SpeakerSplit.Turn] {
        if peopleGuess == 1, !draft.turns.isEmpty {
            return draft.turns.map { SpeakerSplit.Turn(speaker: $0.speaker, start: $0.start, end: $0.end) }
        }
        let fresh: [SpeakerSplit.Turn]
        do {
            var separated = try await SpeakerSplit.separate(url: audio)
            if let guess = peopleGuess, guess > 0, let adjusted = SpeakerSplit.fit(hint: guess), !adjusted.isEmpty {
                separated = adjusted
            }
            fresh = separated
        } catch {
            if draft.turns.isEmpty { throw error }
            return draft.turns.map { SpeakerSplit.Turn(speaker: $0.speaker, start: $0.start, end: $0.end) }
        }
        if fresh.isEmpty {
            return draft.turns.map { SpeakerSplit.Turn(speaker: $0.speaker, start: $0.start, end: $0.end) }
        }
        draft.turns = fresh.map { SpeechTurn(speaker: $0.speaker, start: $0.start, end: $0.end) }
        self.draft = draft
        return fresh
    }

    private static func heardSummary(_ turns: [SpeakerSplit.Turn]) -> String {
        let durations = Dictionary(grouping: turns, by: \.speaker).mapValues { group in
            group.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
        }
        return durations.keys
            .sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }
            .map { String(format: "%@ %.1fs", $0, durations[$0] ?? 0) }
            .joined(separator: ", ")
    }

    /// One clean stretch of this person. Slices an octave away are another voice
    /// and are left out. The whole mix is used only when every slice fails.
    private func voiceReference(audio: URL, samples: [(start: Double, end: Double)], speaker: String) async throws -> URL {
        let ranked = samples
            .filter { $0.end - $0.start >= 0.4 }
            .sorted { ($0.end - $0.start) > ($1.end - $1.start) }
        if let longest = ranked.first, longest.end - longest.start >= 4 {
            let length = min(8, longest.end - longest.start)
            let begin = longest.start + max(0, (longest.end - longest.start - length) / 2)
            if let slice = try? await MediaService.slice(audio: audio, start: begin, end: begin + length) {
                let hz = MediaService.pitchHz(of: slice) ?? 0
                print(String(format: "[Mimika] voice %@ reference %.1fs at %.0f Hz", speaker, length, hz))
                return try await CloneEngine.shared.referenceClip(from: slice)
            }
        }
        var clips: [(url: URL, seconds: Double, hz: Double)] = []
        for sample in ranked.prefix(6) {
            let full = sample.end - sample.start
            let length = min(8, full)
            guard length >= 0.4 else { continue }
            let begin = sample.start + max(0, (full - length) / 2)
            guard let slice = try? await MediaService.slice(audio: audio, start: begin, end: begin + length) else { continue }
            clips.append((slice, length, MediaService.pitchHz(of: slice) ?? 0))
        }
        let measured = clips.map(\.hz).filter { $0 > 60 }.sorted()
        var kept = clips
        if !measured.isEmpty {
            let median = measured[measured.count / 2]
            let close = clips.filter { $0.hz > 60 && MediaService.pitchGap($0.hz, median) <= 180 }
            if !close.isEmpty { kept = close }
        }
        if let solo = kept.max(by: { $0.seconds < $1.seconds }), solo.seconds >= 2.8 {
            kept = [solo]
        }
        var chosen: [(url: URL, seconds: Double, hz: Double)] = []
        var gathered = 0.0
        for item in kept.sorted(by: { $0.seconds > $1.seconds }) where gathered < 10 {
            chosen.append(item)
            gathered += item.seconds
        }
        let source: URL
        let seconds: Double
        if chosen.isEmpty {
            source = audio
            seconds = 0
        } else if chosen.count == 1 {
            source = chosen[0].url
            seconds = chosen[0].seconds
        } else if let joined = try? await MediaService.join(urls: chosen.map(\.url)) {
            source = joined
            seconds = gathered
        } else {
            source = chosen[0].url
            seconds = chosen[0].seconds
        }
        let hz = MediaService.pitchHz(of: source) ?? chosen.first?.hz ?? 0
        print(String(format: "[Mimika] voice %@ reference %.1fs at %.0f Hz", speaker, seconds, hz))
        let filled = seconds >= 1.2 && seconds < 2.5
            ? ((try? await MediaService.repeatUntil(url: source, seconds: 6)) ?? source)
            : source
        return try await CloneEngine.shared.referenceClip(from: filled)
    }

    func retryInspect() {
        guard let videoURL else { return }
        analyzing = true
        inspectPaused = false
        inspectFeed.pause(false)
        inspectElapsed = 0
        inspectLog = []
        noteInspect(text("inspect.people"))
        inspectTask?.cancel()
        inspectTask = Task { await self.inspect(video: videoURL) }
    }

    func pauseInspect() {
        guard analyzing else { return }
        inspectPaused = true
        inspectFeed.pause(true)
        noteInspect(text("inspect.paused"))
    }

    func resumeInspect() {
        inspectPaused = false
        inspectFeed.pause(false)
        noteInspect(text("inspect.resumed"))
    }

    func noteInspect(_ line: String) {
        inspectFeed.set(line)
        statusLine = line
        inspectStep = line
        if inspectLog.last?.hasSuffix(line) == true { return }
        let clock = Date.now.formatted(date: .omitted, time: .standard)
        inspectLog.append("\(clock)  \(line)")
        if inspectLog.count > 24 { inspectLog.removeFirst(inspectLog.count - 24) }
    }

    func cancelInspect() {
        inspectTask?.cancel()
        analyzing = false
    }

    private func inspect(video: URL) async {
        inspectElapsed = 0
        let pulse = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                if self.inspectPaused { continue }
                self.inspectElapsed += 1
                let line = self.inspectFeed.get()
                if !line.isEmpty, line != self.inspectStep {
                    self.noteInspect(line)
                }
            }
        }
        defer {
            pulse.cancel()
            analyzing = false
            inspectPaused = false
            inspectFeed.pause(false)
        }
        do {
            try Task.checkCancellation()
            noteInspect(text("inspect.audio"))
            let audio = video.deletingPathExtension().appendingPathExtension("m4a")
            try await MediaService.extractAudio(from: video, to: audio)
            audioURL = audio
            try await inspectFeed.checkpoint()
            noteInspect(text("inspect.people"))
            var found = try await SpeakerSplit.separate(url: audio, feed: inspectFeed)
            majoritySpans = []
            if peopleGuess == 1 {
                majoritySpans = Self.longestVoice(in: found.map {
                    SpeechTurn(speaker: $0.speaker, start: $0.start, end: $0.end)
                })
            }
            if let guess = peopleGuess, guess > 0, let adjusted = SpeakerSplit.fit(hint: guess), !adjusted.isEmpty {
                let before = Set(found.map(\.speaker)).count
                let after = Set(adjusted.map(\.speaker)).count
                if after != before { noteInspect(text("people.corrected")) }
                found = adjusted
            }
            if peopleGuess == 1, Set(found.map(\.speaker)).count != 1 {
                found = found.map { turn in
                    var copy = turn
                    copy.speaker = "1"
                    return copy
                }
                noteInspect(text("people.corrected"))
            }
            try Task.checkCancellation()
            try await inspectFeed.checkpoint()
            inspectFeed.set("")
            let people = Array(Set(found.map(\.speaker))).sorted()
            if people.count > 1 {
                noteInspect(text("inspect.found", people.count))
            } else {
                noteInspect(text("inspect.one"))
            }
            var cards: [Segment] = []
            for (index, speaker) in people.enumerated() {
                try await inspectFeed.checkpoint()
                noteInspect(text("inspect.person", speaker, index + 1, people.count))
                let owned = found.filter { $0.speaker == speaker }.sorted { ($0.end - $0.start) > ($1.end - $1.start) }
                guard let sample = owned.first else { continue }
                let clipEnd = min(sample.end, sample.start + 7)
                var excerpt = ""
                if let slice = try? await MediaService.slice(audio: audio, start: sample.start, end: clipEnd) {
                    excerpt = ((try? await SpeechEngine.transcribeSlice(audioURL: slice)) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let language = LanguageSplit.code(of: excerpt) ?? .fr
                noteInspect(text("inspect.heard", speaker, language.displayName(in: appLanguage)))
                let share = max(1, Int(owned.reduce(0) { $0 + ($1.end - $1.start) } * 100))
                cards.append(Segment(
                    id: UUID(),
                    language: language,
                    share: share,
                    forceSource: false,
                    destination: Self.dubDestination(source: language, previous: cards),
                    text: String(excerpt.prefix(160)),
                    speaker: speaker,
                    start: owned.map(\.start).min() ?? sample.start,
                    end: owned.map(\.end).max() ?? sample.end
                ))
            }
            let shares = PlanLogic.rescale(cards.map(\.share))
            for index in cards.indices { cards[index].share = shares.indices.contains(index) ? shares[index] : 0 }
            noteInspect(text("apple.voices"))
            let summaries = cards.map { card in
                let passages = found.filter { $0.speaker == card.speaker }.count
                let seconds = found.filter { $0.speaker == card.speaker }.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
                return (id: card.speaker, seconds: seconds, passages: passages, excerpt: card.text)
            }
            let decision = await AppleReview.reviewVoices(people: summaries, pairs: SpeakerSplit.latestVoicePairs())
            if !decision.used {
                noteInspect(text("apple.off"))
            } else {
                let keptCount = Set(cards.map(\.speaker)).count
                if let count = decision.count, count != keptCount {
                    noteInspect(text("apple.keep", count, keptCount))
                } else if let count = decision.count {
                    noteInspect(text("apple.people", count))
                }
                let pairs = SpeakerSplit.latestVoicePairs()
                let allowed = Set(pairs.filter { $0.2 >= 0.78 }.map { Self.pairKey($0.0, $0.1) })
                let accepted = decision.merges.filter { allowed.contains(Self.pairKey($0.0, $0.1)) }
                if !accepted.isEmpty {
                    let map = Self.mergeMap(accepted)
                    found = found.map { turn in
                        var copy = turn
                        copy.speaker = Self.resolvedSpeaker(copy.speaker, map: map)
                        return copy
                    }
                    for index in cards.indices {
                        cards[index].speaker = Self.resolvedSpeaker(cards[index].speaker, map: map)
                    }
                    cards = Self.collapseSpeakers(cards)
                    noteInspect(text("apple.merged"))
                }
            }
            guard var draft else { return }
            draft.turns = found.map { SpeechTurn(speaker: $0.speaker, start: $0.start, end: $0.end) }
            draft.segments = cards
            self.draft = draft
            let detected = Set(cards.map(\.speaker)).count
            if let guess = peopleGuess, guess == 1 {
                speakerClash = nil
            } else if let guess = peopleGuess, guess > 0 {
                let differs = guess >= 5 ? detected < 5 : detected != guess
                speakerClash = differs ? SpeakerClash(chosen: guess, detected: detected) : nil
            } else {
                speakerClash = nil
            }
            statusLine = cards.isEmpty ? text("inspect.fail") : text("inspect.found", detected)
            save()
            await refreshLanguages()
        } catch is CancellationError {
            statusLine = ""
        } catch {
            statusLine = text("inspect.failDetail", error.localizedDescription)
        }
    }

    func refreshLanguages() async {
        let availability = LanguageAvailability()
        var ready: Set<LangCode> = [.fr]
        var offered: Set<LangCode> = [.fr]
        for code in LangCode.allCases where code != .fr {
            let status = await availability.status(
                from: Locale.Language(identifier: "fr"),
                to: Locale.Language(identifier: code.rawValue)
            )
            let back = await availability.status(
                from: Locale.Language(identifier: code.rawValue),
                to: Locale.Language(identifier: "fr")
            )
            if status == .installed || back == .installed { ready.insert(code) }
            if status == .installed || status == .supported || back == .installed || back == .supported {
                offered.insert(code)
            }
        }
        readyLanguages = ready
        downloadableLanguages = offered
        languagesKnown = true
    }

    func downloadLanguage(_ code: LangCode, from source: LangCode) {
        let origin = source == code ? (code == .en ? LangCode.fr : LangCode.en) : source
        guard origin != code else {
            readyLanguages.insert(code)
            include(code)
            statusLine = text("lang.ready", code.displayName(in: appLanguage))
            return
        }
        downloadingLanguage = code
        statusLine = text("lang.downloading", code.displayName(in: appLanguage))
        guard #available(iOS 18, *) else { return }
        var config = TranslationSession.Configuration(
            source: Locale.Language(identifier: origin.rawValue),
            target: Locale.Language(identifier: code.rawValue)
        )
        if translationConfig?.source == config.source && translationConfig?.target == config.target {
            config.invalidate()
        }
        translationConfig = config
    }

    func cancelDownload() {
        downloadingLanguage = nil
        translationConfig = nil
        statusLine = text("lang.cancelled")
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
        draft.segments.append(Segment(id: UUID(), language: language, share: 0, forceSource: false, destination: .language(.en), text: ""))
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
                StepRecord(id: "probe", title: text("step.probe"), detail: text("step.probe.detail"), state: "pending"),
                StepRecord(id: "audio", title: text("step.audio"), detail: text("step.audio.detail"), state: "pending"),
                StepRecord(id: "speech", title: text("step.speech"), detail: text("step.speech.detail"), state: "pending"),
                StepRecord(id: "voices", title: text("step.voices"), detail: text("step.voices.detail"), state: "pending"),
                StepRecord(id: "split", title: text("step.split"), detail: text("step.split.detail"), state: "pending"),
                StepRecord(id: "translate", title: text("step.translate"), detail: text("step.translate.detail"), state: "pending"),
                StepRecord(id: "clone", title: text("step.clone"), detail: text("step.clone.detail"), state: "pending"),
                StepRecord(id: "lips", title: text("step.lips"), detail: text("step.lips.detail"), state: "pending"),
                StepRecord(id: "mix", title: text("step.mix"), detail: text("step.mix.detail"), state: "pending"),
                StepRecord(id: "export", title: text("step.export"), detail: text("step.export.detail"), state: "pending")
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
        note(text("job.started"))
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
        note(text("job.retry"))
        save()
        activeTask?.cancel()
        activeTask = Task { await runJob() }
    }

    func pauseForBackground() {
        guard job?.status == .running else { return }
        activeTask?.cancel()
        job?.status = .paused
        statusLine = text("job.paused")
        save()
    }

    func resumeIfNeeded() {
        guard screen == .processing, job?.status == .paused else { return }
        job?.status = .running
        statusLine = ""
        activeTask = Task { await runJob() }
    }

    func clearCache() {
        let files = FileManager.default
        let temporary = files.temporaryDirectory
        if let items = try? files.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil) {
            for item in items where item.lastPathComponent.lowercased().contains("mimika") {
                try? files.removeItem(at: item)
            }
        }
        if let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first,
           let items = try? files.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil) {
            for item in items { try? files.removeItem(at: item) }
        }
        let base = storeURL.deletingLastPathComponent()
        for name in ["work", "exports"] {
            try? files.removeItem(at: base.appendingPathComponent(name, isDirectory: true))
        }
        videoURL = nil
        audioURL = nil
        draft = nil
        job = nil
        save()
        statusLine = "Cache vidé."
        note("Cache vidé.")
    }

    func forgetLanguage(_ code: LangCode) {
        packs.remove(code)
        readyLanguages.remove(code)
        save()
        note("Langue retirée de l’app : \(code.rawValue).")
    }

    func writeDebugLog() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mimika-debug-log.txt")
        let installed = readyLanguages.map(\.rawValue).sorted().joined(separator: ", ")
        let enabled = packs.map(\.rawValue).sorted().joined(separator: ", ")
        var lines = [
            "Mimika debug",
            "Version : \(AppChangelog.current.version)",
            "Voix en essai : \(VoiceTrial.current)",
            "Écran : \(screen.rawValue)",
            "Langue de l’app : \(appLanguage.rawValue)",
            "Langues activées : \(enabled)",
            "Modèles Apple vus comme installés : \(installed)",
            "Statut : \(statusLine)",
            "",
            "Journal"
        ]
        lines.append(contentsOf: journal)
        lines.append("")
        lines.append("Analyse")
        lines.append(contentsOf: inspectLog)
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func relaunch() {
        activeTask?.cancel()
        inspectTask?.cancel()
        save()
        exit(0)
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
        if downloadingLanguage != nil && translationContinuation == nil {
            let code = downloadingLanguage
            do {
                try await session.prepareTranslation()
                if let code {
                    readyLanguages.insert(code)
                    include(code)
                }
                downloadingLanguage = nil
                statusLine = code.map { text("lang.ready", $0.displayName(in: appLanguage)) } ?? ""
            } catch {
                downloadingLanguage = nil
                statusLine = error.localizedDescription
            }
            return
        }
        translationTimeout?.cancel()
        let continuation = translationContinuation
        translationContinuation = nil
        do {
            try await translateNow(session)
            continuation?.resume()
        } catch {
            translationError = error.localizedDescription
            note(text("job.trErr", error.localizedDescription))
            continuation?.resume(throwing: error)
        }
    }

    private func translateNow(_ session: TranslationSession) async throws {
        note(text("job.trAccept"))
        try await session.prepareTranslation()
        note(text("job.trReady", pendingTexts.count))
        var results: [String] = []
        for (index, line) in pendingTexts.enumerated() {
            try Task.checkCancellation()
            note(text("job.trN", index + 1, pendingTexts.count))
            do {
                let response = try await session.translate(line)
                var text = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    let again = try await session.translate(line)
                    text = again.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                results.append(text)
            } catch {
                if let again = try? await session.translate(line) {
                    let text = again.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        results.append(text)
                        continue
                    }
                }
                note(text("job.pass", index + 1, error.localizedDescription))
                results.append("")
            }
        }
        pendingResults = results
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
            note(text("job.audioSize", bytes / 1024))

            try set(&job, "speech", "active")
            let locale = Locale(identifier: (packs.contains(.fr) ? LangCode.fr : packs.first ?? .fr).localeIdentifier)
            var transcript = ""
            var heardPhrases: [SpeechEngine.TimedPhrase] = []
            do {
                let spoken = try await SpeechEngine.transcribe(audioURL: audio, locale: locale) { note in
                    self.note(note)
                    guard var job = self.job, let index = job.steps.firstIndex(where: { $0.id == "speech" }) else { return }
                    job.steps[index].detail = note
                    self.job = job
                }
                transcript = spoken.text
                heardPhrases = spoken.phrases
                job.transcript = transcript
                try set(&job, "speech", "done")
                detail(&job, "speech", spoken.note)
            } catch {
                note(text("job.speechStop", error.localizedDescription))
                try set(&job, "speech", "skipped")
                detail(&job, "speech", error.localizedDescription)
            }

            try set(&job, "voices", "active")
            var timed = false
            do {
                detail(&job, "voices", text("job.voicesWait"))
                let found = try await resolvedVoices(audio: audio, draft: &draft)
                if !found.isEmpty {
                    print("[Mimika] heard \(Self.heardSummary(found))")
                }
                if found.isEmpty {
                    detail(&job, "voices", text("job.voicesNone"))
                    try set(&job, "voices", "skipped")
                } else if !transcript.isEmpty {
                    let ordered = found.sorted { $0.start < $1.start }
                    let parts = Self.phraseTexts(phrases: heardPhrases, turns: ordered, transcript: transcript)
                        ?? SpeakerSplit.apportion(transcript, across: ordered)
                    let built = Self.timedSegments(turns: ordered, texts: parts, previous: draft.segments, fallback: draft.segments.first?.language ?? .fr)
                    if built.isEmpty {
                        note(text("job.turnEmpty"))
                        detail(&job, "voices", text("job.turnEmpty"))
                        try set(&job, "voices", "skipped")
                    } else {
                        draft.segments = built
                        timed = true
                        self.draft = draft
                        detail(&job, "voices", text("job.voicesN", Set(built.map(\.speaker)).count))
                        try set(&job, "voices", "done")
                    }
                } else {
                    var heard: [String] = []
                    for turn in found {
                        let spoken: String
                        if let slice = try? await MediaService.slice(audio: audio, start: turn.start, end: turn.end) {
                            spoken = (try? await SpeechEngine.transcribeSlice(audioURL: slice)) ?? ""
                        } else {
                            spoken = ""
                        }
                        heard.append(spoken)
                    }
                    let built = Self.timedSegments(turns: found, texts: heard, previous: draft.segments, fallback: draft.segments.first?.language ?? .fr)
                    if built.isEmpty {
                        detail(&job, "voices", text("job.voicesNone"))
                        try set(&job, "voices", "skipped")
                    } else {
                        draft.segments = built
                        timed = true
                        self.draft = draft
                        detail(&job, "voices", text("job.voicesN", Set(built.map(\.speaker)).count))
                        try set(&job, "voices", "done")
                    }
                }
            } catch {
                note(text("job.voicesFail", error.localizedDescription))
                detail(&job, "voices", text("job.voicesFail", error.localizedDescription))
                try set(&job, "voices", "skipped")
            }

            try set(&job, "split", "active")
            if timed {
                let names = Set(draft.segments.map { $0.language.displayName(in: appLanguage) }).sorted().joined(separator: ", ")
                detail(&job, "split", names)
                try set(&job, "split", "done")
            } else if !transcript.isEmpty {
                let pieces = LanguageSplit.pieces(from: transcript)
                let known = pieces.filter { $0.code != nil }
                if !known.isEmpty {
                    let previous = draft.segments
                    draft.segments = known.map { piece in
                        let source = piece.code ?? .fr
                        return Segment(
                            id: UUID(),
                            language: source,
                            share: piece.share,
                            forceSource: false,
                            destination: Self.dubDestination(source: source, previous: previous),
                            text: piece.text
                        )
                    }
                    let shares = PlanLogic.rescale(draft.segments.map(\.share))
                    for index in draft.segments.indices { draft.segments[index].share = shares[index] }
                    self.draft = draft
                    let targets = Set(draft.segments.compactMap { segment -> String? in
                        if case .language(let code) = segment.destination { return code.name }
                        return nil
                    }).sorted().joined(separator: ", ")
                    note(text("job.target", targets))
                    detail(&job, "split", text("job.splitOk"))
                    try set(&job, "split", "done")
                } else {
                    detail(&job, "split", text("job.splitUnknown"))
                    try set(&job, "split", "skipped")
                }
            } else {
                try set(&job, "split", "skipped")
            }

            try set(&job, "translate", "active")
            let originals = Dictionary(uniqueKeysWithValues: draft.segments.map { ($0.id, $0.text) })
            let didTranslate = try await translate(draft: &draft, job: &job)
            self.draft = draft

            struct SpokenLine {
                var start: Double
                var end: Double
                var text: String
                var language: LangCode
                var speaker: String
            }
            try set(&job, "clone", "active")
            var dubbed: URL?
            var cursor = 0.0
            let lines: [SpokenLine] = draft.segments.flatMap { segment in
                let timedLine = segment.end > segment.start
                let start = timedLine ? segment.start : cursor
                let window = timedLine ? segment.end - segment.start : draft.duration * Double(segment.share) / 100
                if !timedLine { cursor += window }
                let sourceText = originals[segment.id] ?? segment.text
                let translated = didTranslate && segment.text != sourceText && !segment.text.isEmpty
                let spokenLanguage: LangCode
                let spokenText: String
                if translated, case .language(let code) = segment.effectiveDestination() {
                    spokenLanguage = code
                    spokenText = segment.text
                } else {
                    spokenLanguage = segment.language
                    spokenText = sourceText
                }
                let cleaned = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { return [SpokenLine]() }
                let pieces = Self.speechPieces(cleaned)
                let speaker = segment.speaker.isEmpty ? "1" : segment.speaker
                let anchor = segment.end > segment.start ? segment.start : start
                let span = max(0.4, timedLine ? segment.end - segment.start : window)
                if let timed = Self.phraseWindows(phrases: heardPhrases, count: pieces.count, start: anchor, end: anchor + span),
                   timed.count == pieces.count {
                    return zip(pieces, timed).map { piece, window in
                        SpokenLine(start: window.start, end: window.end, text: piece, language: spokenLanguage, speaker: speaker)
                    }
                }
                let weights = pieces.map { Double(max(1, $0.count)) }
                let total = max(1, weights.reduce(0, +))
                var pieceStart = anchor
                return pieces.enumerated().map { index, piece in
                    let pieceWindow = span * weights[index] / total
                    let line = SpokenLine(
                        start: pieceStart,
                        end: pieceStart + pieceWindow,
                        text: piece,
                        language: spokenLanguage,
                        speaker: speaker
                    )
                    pieceStart += pieceWindow
                    return line
                }
            }
            if lines.isEmpty {
                try set(&job, "clone", "skipped")
                detail(&job, "clone", text("job.noText"))
                try set(&job, "lips", "skipped")
                detail(&job, "lips", text("job.lipsSkip"))
                try set(&job, "mix", "skipped")
                detail(&job, "mix", text("job.noMix"))
            } else {
                do {
                    if !didTranslate {
                        let reason = translationError ?? text("job.sameText")
                        note(text("job.speakSource", reason))
                    }
                    var references: [String: URL] = [:]
                    let speakers = Array(Set(lines.map(\.speaker))).sorted()
                    print("[Mimika] dubbing \(speakers.count) voice(s): \(speakers.joined(separator: ", "))")
                    for speaker in speakers {
                        let owned = draft.turns
                            .filter { $0.speaker == speaker && $0.end - $0.start >= 0.45 }
                            .sorted { ($0.end - $0.start) > ($1.end - $1.start) }
                        let samples: [(start: Double, end: Double)]
                        if speakers.count == 1, !majoritySpans.isEmpty {
                            samples = majoritySpans
                                .map { (start: $0.0, end: $0.1) }
                                .filter { $0.end - $0.start >= 0.4 }
                                .sorted { ($0.end - $0.start) > ($1.end - $1.start) }
                            let seconds = samples.reduce(0.0) { $0 + ($1.1 - $1.0) }
                            print(String(format: "[Mimika] cloning the majority voice, %.1fs of reference", seconds))
                        } else {
                            samples = owned.map { ($0.start, $0.end) }
                        }
                        note(text("job.refN", speaker))
                        let clip = try await voiceReference(audio: audio, samples: samples, speaker: speaker)
                        references[speaker] = await CloneEngine.shared.audition(clip)
                    }
                    await DeepFilter.shared.unload()
                    await SpeechEngine.releaseLocal()
                    detail(&job, "clone", text("job.voiceLoad"))
                    for language in Set(lines.map(\.language)) {
                        try await CloneEngine.shared.prepare(language: language) { message in
                            Task { @MainActor in
                                self.note(message)
                                guard var current = self.job,
                                      let index = current.steps.firstIndex(where: { $0.id == "clone" }) else { return }
                                current.steps[index].detail = message
                                self.job = current
                            }
                        }
                    }
                    var spokenClips: [(url: URL, line: SpokenLine)] = []
                    // Qwen fait environ 2 images par seconde sur cet iPhone.
                    // 4 minutes de voix, plus la minute déjà passée, restent sous 5.
                    let voiceDeadline = Date().addingTimeInterval(4 * 60)
                    var framesPerSecond = 2.0
                    var charsLeft = lines.reduce(0) { $0 + max(1, $1.text.count) }
                    for (index, line) in lines.enumerated() {
                        let voiceLine = text("job.voicePerson", index + 1, lines.count, line.speaker, line.language.displayName(in: appLanguage))
                        note(voiceLine)
                        detail(&job, "clone", voiceLine)
                        let reference = references[line.speaker] ?? references.values.first
                        guard let reference else { throw CloneEngineError.empty }
                        let left = voiceDeadline.timeIntervalSinceNow
                        if left < 8 {
                            note("Temps dépassé pour rester sous 5 minutes. La suite de la voix est coupée.")
                            print(String(format: "[Mimika] voice budget exhausted, %d lines left", lines.count - index))
                            break
                        }
                        let share = Double(max(1, line.text.count)) / Double(max(1, charsLeft))
                        let budget = left * share * 0.9
                        let window = max(0.8, line.end - line.start)
                        let windowTokens = Int((window * 12 * 1.1).rounded()) + 6
                        let budgetTokens = max(12, Int(budget * framesPerSecond))
                        let maxTokens = min(280, min(windowTokens, budgetTokens))
                        print(String(format: "[Mimika] voice budget %.0fs, max %d frames, window %.1fs", budget, maxTokens, window))
                        let started = Date()
                        let wav = try await CloneEngine.shared.speak(
                            text: line.text,
                            reference: reference,
                            language: line.language,
                            denoise: false,
                            maxTokens: maxTokens
                        )
                        let elapsed = Date().timeIntervalSince(started)
                        if elapsed > 0.4 {
                            let seconds = CMTimeGetSeconds(try await AVURLAsset(url: wav).load(.duration))
                            if seconds.isFinite, seconds > 0.2 {
                                let observed = seconds * 12 / elapsed
                                framesPerSecond = framesPerSecond * 0.35 + observed * 0.65
                                print(String(format: "[Mimika] voice rate %.1f frames/s", framesPerSecond))
                            }
                        }
                        charsLeft -= max(1, line.text.count)
                        spokenClips.append((wav, line))
                    }
                    try set(&job, "clone", "done")
                    detail(&job, "clone", text("job.voiceDone"))

                    let paced = await MediaService.smoothPace(spokenClips.map { item in
                        let window = item.line.end > item.line.start ? item.line.end - item.line.start : 0
                        return (item.url, window)
                    })
                    let pacedClips = spokenClips.enumerated().map { index, item in
                        (url: paced.indices.contains(index) ? paced[index] : item.url, line: item.line)
                    }
                    try set(&job, "lips", "active")
                    detail(&job, "lips", text("job.lipsVision"))
                    let lastEnd = pacedClips.map(\.line.end).max() ?? 0
                    let firstStart = pacedClips.map(\.line.start).min() ?? 0
                    let pictureEnd = max(lastEnd + 0.5, firstStart + 1)
                    let cues = await MediaService.mouthCues(
                        video: videoURL,
                        windows: [(start: 0, end: pictureEnd)]
                    )
                    print("[Mimika] mouths \(cues.count) across the picture")
                    let canLock = pacedClips.contains { $0.line.end > $0.line.start + 0.2 }
                    var clips: [(start: Double, end: Double, audio: URL)] = []
                    var proposals: [(start: Double, audio: URL, fallbackStart: Double, fallbackAudio: URL, window: Double)] = []
                    var tail = 0.0
                    for (index, item) in pacedClips.enumerated() {
                        let window = item.line.end - item.line.start
                        if window > 0.2 {
                            let line = text("job.lipsN", index + 1, spokenClips.count)
                            note(line)
                            detail(&job, "lips", line)
                            let aligned = await MediaService.alignTake(
                                original: audio,
                                windowStart: item.line.start,
                                windowEnd: item.line.end,
                                take: item.url,
                                mouthAt: MediaService.mouthOnset(cues, near: item.line.start),
                                mouths: cues
                            )
                            proposals.append((aligned.start, aligned.url, item.line.start, item.url, window))
                            tail = max(tail, item.line.end)
                        } else {
                            let at = max(item.line.start, tail)
                            clips.append((at, 0, item.url))
                            let seconds = CMTimeGetSeconds(try await AVURLAsset(url: item.url).load(.duration))
                            tail = at + max(0.2, seconds.isFinite ? seconds : 0.2)
                        }
                    }
                    if !proposals.isEmpty {
                        detail(&job, "lips", text("apple.sync"))
                        var syncLines: [AppleReview.SyncLine] = []
                        for (index, proposal) in proposals.enumerated() {
                            let seconds = CMTimeGetSeconds(try await AVURLAsset(url: proposal.audio).load(.duration))
                            let dubbed = seconds.isFinite ? seconds : proposal.window
                            syncLines.append(AppleReview.SyncLine(
                                id: index,
                                original: proposal.window,
                                dubbed: dubbed,
                                shift: proposal.start - proposal.fallbackStart
                            ))
                        }
                        let resets = await AppleReview.resetSync(syncLines)
                        let suspicious = Set(syncLines.filter { line in
                            abs(line.shift) > 0.45
                        }.map(\.id))
                        var moved = 0
                        for (index, proposal) in proposals.enumerated() {
                            if resets.contains(index), suspicious.contains(index) {
                                clips.append((proposal.fallbackStart, 0, proposal.audio))
                                moved += 1
                            } else {
                                clips.append((proposal.start, 0, proposal.audio))
                            }
                        }
                        if moved > 0 {
                            detail(&job, "lips", text("apple.reset", moved))
                        } else if !AppleReview.isReady {
                            detail(&job, "lips", text("apple.off"))
                        } else {
                            detail(&job, "lips", text("job.lipsDone"))
                        }
                    }
                    if canLock {
                        try set(&job, "lips", "done")
                    } else {
                        detail(&job, "lips", text("job.lipsSkip"))
                        try set(&job, "lips", "skipped")
                    }
                    try set(&job, "mix", "active")
                    note(text("job.mixing"))
                    dubbed = try await MediaService.mix(video: videoURL, clips: clips)
                    job.producedVoice = true
                    try set(&job, "mix", "done")
                    detail(&job, "mix", text("job.mixDone"))
                } catch {
                    note(text("job.cloneFail", error.localizedDescription))
                    try set(&job, "clone", "skipped")
                    detail(&job, "clone", error.localizedDescription)
                    try set(&job, "lips", "skipped")
                    detail(&job, "lips", text("job.lipsSkip"))
                    try set(&job, "mix", "skipped")
                    detail(&job, "mix", text("job.mixCancel"))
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
            statusLine = job.producedVoice ? text("job.savedVoice") : text("job.savedNone")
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

    private func translate(draft: inout Draft, job: inout SavedJob) async throws -> Bool {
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
            detail(&job, "translate", text("job.noDest"))
            try set(&job, "translate", "skipped")
            return false
        }
        guard #available(iOS 18, *) else {
            detail(&job, "translate", text("job.need18"))
            try set(&job, "translate", "skipped")
            return false
        }
        translationError = nil
        var translated = 0
        var paired = 0
        var pickedOther = 0
        for (_, indexes) in groups {
            let source = draft.segments[indexes[0]].language
            guard case .language(let target) = draft.segments[indexes[0]].effectiveDestination(), target != source else { continue }
            let availability = LanguageAvailability()
            let from = Locale.Language(identifier: source.rawValue)
            let to = Locale.Language(identifier: target.rawValue)
            let status = await availability.status(from: from, to: to)
            note(text("job.pair", source.displayName(in: appLanguage), target.displayName(in: appLanguage), Self.statusName(status)))
            var pieces: [(index: Int, text: String)] = []
            for index in indexes {
                pieces.append(contentsOf: Self.speechPieces(draft.segments[index].text, limit: 400).map { (index, $0) })
            }
            pendingTexts = pieces.map(\.text)
            pendingResults = []
            detail(&job, "translate", text("job.accept", source.displayName(in: appLanguage), target.displayName(in: appLanguage)))
            self.job = job
            do {
                try await requestTranslation(source: from, target: to)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                translationError = error.localizedDescription
                note(text("job.session", source.displayName(in: appLanguage), target.displayName(in: appLanguage), error.localizedDescription))
                continue
            }
            var rebuilt: [Int: [String]] = [:]
            for (offset, piece) in pieces.enumerated() where offset < pendingResults.count {
                let text = pendingResults[offset].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                rebuilt[piece.index, default: []].append(text)
            }
            for (index, parts) in rebuilt {
                let appleText = parts.joined(separator: " ")
                let sourceText = draft.segments[index].text
                let sourceName = draft.segments[index].language.displayName(in: .en)
                let sourceCode = draft.segments[index].language.rawValue
                let targetName: String
                let targetCode: String
                if case .language(let code) = draft.segments[index].effectiveDestination() {
                    targetName = code.displayName(in: .en)
                    targetCode = code.rawValue
                } else {
                    targetName = sourceName
                    targetCode = sourceCode
                }
                let spokenSeconds = draft.segments[index].end > draft.segments[index].start
                    ? draft.segments[index].end - draft.segments[index].start
                    : Double(max(4, appleText.split(whereSeparator: \.isWhitespace).count)) / 2.4
                var others: [String] = []
                if let intelligence = await AppleReview.secondTranslation(source: sourceText, from: sourceName, to: targetName) {
                    others.append(intelligence)
                }
                if let google = await GoogleTranslate.line(sourceText, from: sourceCode, to: targetCode) {
                    others.append(google)
                }
                let pick = await AppleReview.prefer(source: sourceText, apple: appleText, others: others, seconds: spokenSeconds)
                let chosen = await AppleReview.naturalize(source: sourceText, line: pick.text, to: targetName)
                print("[Mimika] translation [\(appleText)] others=\(others) -> \(chosen)")
                if !others.isEmpty {
                    paired += 1
                    if !pick.keptApple { pickedOther += 1 }
                }
                draft.segments[index].text = chosen
                translated += 1
            }
        }
        if translated == 0 {
            detail(&job, "translate", translationError ?? text("job.pairFail"))
            try set(&job, "translate", "skipped")
            return false
        }
        if paired > 0 {
            detail(&job, "translate", text("job.compared", paired, pickedOther))
        } else if AppleReview.isReady {
            detail(&job, "translate", text("job.translated"))
        } else {
            detail(&job, "translate", text("job.oneEngine"))
        }
        try set(&job, "translate", "done")
        return true
    }

    private static func statusName(_ status: LanguageAvailability.Status) -> String {
        switch status {
        case .installed: L10n.t("job.installed")
        case .supported: L10n.t("job.supported")
        case .unsupported: L10n.t("job.unsupported")
        @unknown default: L10n.t("job.unknown")
        }
    }

    /// Puts each timed line on the voice that was speaking then.
    /// A split by length mixed the interviewer's question into the woman's answer.
    /// Nil when the timed lines do not cover enough of the transcript.
    static func phraseTexts(phrases: [SpeechEngine.TimedPhrase], turns: [SpeakerSplit.Turn], transcript: String) -> [String]? {
        guard !turns.isEmpty else { return nil }
        let usable = phrases
            .map { phrase -> SpeechEngine.TimedPhrase in
                var copy = phrase
                copy.text = phrase.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return copy
            }
            .filter { !$0.text.isEmpty && $0.end > $0.start }
            .sorted { $0.start < $1.start }
        let covered = usable.reduce(0) { $0 + $1.text.count }
        guard covered > 40, covered * 2 >= max(1, transcript.count) else { return nil }
        var buckets = Array(repeating: [String](), count: turns.count)
        for phrase in usable {
            var best = 0
            var bestOverlap = 0.0
            for (index, turn) in turns.enumerated() {
                let overlap = min(phrase.end, turn.end) - max(phrase.start, turn.start)
                if overlap > bestOverlap {
                    bestOverlap = overlap
                    best = index
                }
            }
            if bestOverlap <= 0.02 {
                let middle = (phrase.start + phrase.end) / 2
                best = turns.indices.min { left, right in
                    abs((turns[left].start + turns[left].end) / 2 - middle)
                        < abs((turns[right].start + turns[right].end) / 2 - middle)
                } ?? 0
            }
            buckets[best].append(phrase.text)
        }
        let joined = buckets.map { $0.joined(separator: " ") }
        guard joined.contains(where: { !$0.isEmpty }) else { return nil }
        print("[Mimika] placed \(usable.count) timed lines on the voices, not by length")
        return joined
    }

    /// Uses SpeechAnalyzer word times when they cover this passage.
    /// Otherwise the caller keeps the even split.
    static func phraseWindows(phrases: [SpeechEngine.TimedPhrase], count: Int, start: Double, end: Double) -> [(start: Double, end: Double)]? {
        guard count > 0, end > start else { return nil }
        let inside = phrases
            .filter { $0.end > start + 0.02 && $0.start < end - 0.02 }
            .sorted { $0.start < $1.start }
        guard !inside.isEmpty else { return nil }
        var groups: [(start: Double, end: Double)] = []
        let size = Double(inside.count) / Double(count)
        for index in 0..<count {
            let lower = min(inside.count - 1, Int((Double(index) * size).rounded(.down)))
            let upper = min(inside.count, max(lower + 1, Int((Double(index + 1) * size).rounded(.down))))
            let slice = inside[lower..<upper]
            guard let first = slice.first, let last = slice.last else { return nil }
            let pieceStart = max(start, first.start)
            let pieceEnd = min(end, max(pieceStart + 0.25, last.end))
            groups.append((pieceStart, pieceEnd))
        }
        guard groups.count == count else { return nil }
        return groups
    }

    static func speechPieces(_ text: String, limit: Int = 240) -> [String] {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        var sentences: [String] = []
        var current = ""
        for character in cleaned {
            current.append(character)
            if ".!?…".contains(character) {
                let sentence = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !sentence.isEmpty { sentences.append(sentence) }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { sentences.append(tail) }
        if sentences.isEmpty { sentences = [cleaned] }
        var pieces: [String] = []
        var packed = ""
        for sentence in sentences {
            if sentence.count > limit {
                if !packed.isEmpty {
                    pieces.append(packed)
                    packed = ""
                }
                pieces.append(contentsOf: wordPieces(sentence, limit: limit))
                continue
            }
            let next = packed.isEmpty ? sentence : packed + " " + sentence
            if next.count > limit, !packed.isEmpty {
                pieces.append(packed)
                packed = sentence
            } else {
                packed = next
            }
        }
        if !packed.isEmpty { pieces.append(packed) }
        return pieces
    }

    private static func wordPieces(_ text: String, limit: Int) -> [String] {
        var pieces: [String] = []
        var current = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: true) {
            let next = current.isEmpty ? String(word) : current + " " + word
            if next.count > limit, !current.isEmpty {
                pieces.append(current)
                current = String(word)
            } else {
                current = next
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    private static func pairKey(_ left: String, _ right: String) -> String {
        left < right ? "\(left)|\(right)" : "\(right)|\(left)"
    }

    private static func mergeMap(_ pairs: [(String, String)]) -> [String: String] {
        var map: [String: String] = [:]
        for pair in pairs {
            let keep = pair.0 < pair.1 ? pair.0 : pair.1
            let drop = pair.0 < pair.1 ? pair.1 : pair.0
            map[drop] = map[keep] ?? keep
            map[keep] = map[keep] ?? keep
        }
        return map
    }

    private static func resolvedSpeaker(_ speaker: String, map: [String: String]) -> String {
        var current = speaker
        var guardCount = 0
        while let next = map[current], next != current, guardCount < 6 {
            current = next
            guardCount += 1
        }
        return current
    }

    private static func collapseSpeakers(_ cards: [Segment]) -> [Segment] {
        var order: [String] = []
        var grouped: [String: [Segment]] = [:]
        for card in cards {
            if grouped[card.speaker] == nil { order.append(card.speaker) }
            grouped[card.speaker, default: []].append(card)
        }
        return order.compactMap { speaker in
            guard var card = grouped[speaker]?.max(by: { $0.text.count < $1.text.count }) else { return nil }
            let all = grouped[speaker] ?? []
            card.start = all.map(\.start).min() ?? card.start
            card.end = all.map(\.end).max() ?? card.end
            card.share = all.reduce(0) { $0 + $1.share }
            return card
        }
    }

    static func dubDestination(source: LangCode, previous: [Segment]) -> Destination {
        let chosen = previous.compactMap { segment -> LangCode? in
            guard !segment.forceSource, case .language(let code) = segment.destination else { return nil }
            return code
        }.first
        if let chosen, chosen != source { return .language(chosen) }
        return .language(source == .en ? .fr : .en)
    }

    private struct TranslationWaitFailed: LocalizedError {
        var errorDescription: String? {
            L10n.t("job.trTimeout")
        }
    }

    private func requestTranslation(source: Locale.Language, target: Locale.Language) async throws {
        if source.maximalIdentifier == target.maximalIdentifier {
            throw TranslationWaitFailed()
        }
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
            try? await Task.sleep(nanoseconds: 45_000_000_000)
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
            "generatedAudio": dubbed != nil,
            "note": dubbed == nil ? "Aucun audio doublé n’a été généré." : "Piste clonée mixée dans la vidéo.",
            "video": draft.fileName,
            "duration": draft.duration,
            "formatIntent": draft.wantsAudioOnly ? "audio" : "mp4",
            "segments": draft.segments.map { segment in
                [
                    "language": segment.language.rawValue,
                    "share": segment.share,
                    "text": segment.text,
                    "speaker": segment.speaker,
                    "start": segment.start,
                    "end": segment.end,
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
        let captioned = draft.segments.filter { !$0.text.isEmpty }
        if !captioned.isEmpty {
            let vtt = folder.appendingPathComponent("Mimika-sous-titres-\(stamp).vtt")
            var body = "WEBVTT\n\n"
            let timed = captioned.contains { $0.end > $0.start }
            if timed {
                for segment in captioned.sorted(by: { $0.start < $1.start }) {
                    let end = max(segment.end, segment.start + 0.4)
                    body += "\(vttTime(segment.start)) --> \(vttTime(end))\n\(segment.text)\n\n"
                }
            } else {
                var clock = 0.0
                for segment in captioned {
                    let end = clock + max(1, draft.duration * Double(segment.share) / 100)
                    body += "\(vttTime(clock)) --> \(vttTime(end))\n\(segment.text)\n\n"
                    clock = end
                }
            }
            try body.write(to: vtt, atomically: true, encoding: .utf8)
            subtitles = vtt
        } else if let transcript, !transcript.isEmpty {
            let vtt = folder.appendingPathComponent("Mimika-sous-titres-\(stamp).vtt")
            let body = "WEBVTT\n\n\(vttTime(0)) --> \(vttTime(max(1, draft.duration)))\n\(transcript)\n\n"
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

    private func detail(_ job: inout SavedJob, _ id: String, _ line: String) {
        if let index = job.steps.firstIndex(where: { $0.id == id }) {
            job.steps[index].detail = line
        }
        self.job = job
    }

    static func timedSegments(turns: [SpeakerSplit.Turn], texts: [String], previous: [Segment], fallback: LangCode) -> [Segment] {
        var items: [Segment] = []
        for (turn, raw) in zip(turns, texts) {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let detected = LanguageSplit.code(of: cleaned)
            let known = previous.first { $0.speaker == turn.speaker }?.language
            let source = known ?? detected ?? fallback
            let destination = previous.first { $0.speaker == turn.speaker }?.destination
                ?? dubDestination(source: source, previous: previous)
            items.append(Segment(
                id: UUID(),
                language: source,
                share: max(1, Int((turn.end - turn.start) * 100)),
                forceSource: false,
                destination: destination,
                text: cleaned,
                speaker: turn.speaker,
                start: turn.start,
                end: turn.end
            ))
        }
        let shares = PlanLogic.rescale(items.map(\.share))
        for index in items.indices { items[index].share = shares[index] }
        return items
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
        case "active": text("mark.active")
        case "done": text("mark.done")
        case "skipped": text("mark.skipped")
        default: text("mark.pending")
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
        var appLanguage: LangCode?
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
            appLanguage: appLanguage,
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
        if let language = snapshot.appLanguage {
            appLanguage = language
        }
        L10n.language = appLanguage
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

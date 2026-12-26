import AVKit
import Photos
import PhotosUI
import SwiftUI
import Translation
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    #if DEBUG
    @State private var showDebug = false
    #endif

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            ScrollView {
                Group {
                    switch model.screen {
                    case .welcome: WelcomeScreen()
                    case .privacy: PrivacyScreen()
                    case .home: HomeScreen()
                    case .packs: PacksScreen()
                    case .importMedia: ImportScreen()
                    case .preview: PreviewScreen()
                    case .languages: LanguagesScreen()
                    case .confirm: ConfirmScreen()
                    case .processing: ProcessingScreen()
                    case .result: ResultScreen()
                    case .compare: CompareScreen()
                    case .settings: SettingsScreen()
                    case .profiles: ProfilesScreen()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity, alignment: .top)
                .foregroundStyle(Palette.ink)
            }
            .background(Palette.paper)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Palette.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.light, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if model.screen != .welcome && model.screen != .home {
                        Button(model.text("nav.back")) { goBack() }
                    } else {
                        HStack(spacing: 8) {
                            Mark()
                            Text("mimika").font(.headline)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(model.text("nav.settings")) { model.openSettings() }
                }
                #if DEBUG
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Debug") { showDebug = true }
                        .font(.caption.weight(.bold))
                }
                #endif
            }
        }
        #if DEBUG
        .sheet(isPresented: $showDebug) {
            DebugScreen()
        }
        #endif
        .tint(Palette.violet)
        .preferredColorScheme(.light)
        .translationTask(model.translationConfig) { session in
            await model.consume(session: session)
        }
        .onChange(of: model.appLanguage) { _, value in
            L10n.language = value
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.pauseForBackground() }
            if phase == .active { model.resumeIfNeeded() }
        }
    }

    private func goBack() {
        switch model.screen {
        case .privacy: model.screen = .welcome
        case .importMedia: model.screen = .home
        case .preview:
            model.cancelInspect()
            model.screen = .importMedia
        case .packs: model.screen = .settings
        case .languages: model.screen = .preview
        case .confirm: model.screen = .languages
        case .processing, .result: model.screen = .home
        case .compare: model.screen = .result
        case .profiles: model.screen = .settings
        case .settings: model.closeSettings()
        case .welcome, .home: break
        }
    }
}

#if DEBUG
private struct DebugScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmRelaunch = false
    @State private var logFile: URL?
    @State private var openVersions: Set<String> = [AppChangelog.current.version]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Debug")
                        .font(.system(size: 32, weight: .bold))
                    Text("Version \(AppChangelog.current.version)")
                        .font(.title2.weight(.bold))
                    Text("Le journal Qwen note chaque phrase, chaque code et le vocodeur.")
                        .font(.body)
                        .foregroundStyle(Palette.muted)
                    if let logFile {
                        ShareLink(item: logFile) {
                            Text("Exporter le journal")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 48)
                        }
                        .buttonStyle(.bordered)
                    }
                    QuietButton(title: "Rafraîchir le journal") {
                        logFile = model.writeDebugLog()
                    }
                    Text("Visible seulement pendant le développement.")
                        .font(.body)
                        .foregroundStyle(Palette.muted)
                    Text("Essai des voix")
                        .font(.title2.weight(.bold))
                        .padding(.top, 8)
                    Text("Un seul moteur à la fois. Les autres attendent ton retour.")
                        .font(.subheadline)
                        .foregroundStyle(Palette.muted)
                    ForEach(VoiceTrial.list) { engine in
                        trialRow(engine)
                    }
                    Text("Versions")
                        .font(.title2.weight(.bold))
                        .padding(.top, 8)
                    Text("Chaque version indique ce qui a été ajouté ou changé.")
                        .font(.subheadline)
                        .foregroundStyle(Palette.muted)
                    ForEach(AppChangelog.history) { note in
                        versionCard(note)
                    }
                    if confirmRelaunch {
                        PrimaryButton(title: "Confirmer le redémarrage") { model.relaunch() }
                    } else {
                        QuietButton(title: "Relancer l’app") { confirmRelaunch = true }
                    }
                    QuietButton(title: "Vider le cache") {
                        model.clearCache()
                        logFile = model.writeDebugLog()
                    }
                    if let logFile {
                        ShareLink(item: logFile) {
                            Text("Exporter les logs")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 48)
                        }
                        .buttonStyle(.bordered)
                    }
                    if !model.statusLine.isEmpty {
                        NoteCard(text: model.statusLine)
                    }
                    Text("Langues")
                        .font(.title2.weight(.bold))
                        .padding(.top, 8)
                    Text("Retirer enlève la langue de Mimika. iOS ne laisse pas l’app effacer le paquet système.")
                        .font(.subheadline)
                        .foregroundStyle(Palette.muted)
                    ForEach(LangCode.allCases) { code in
                        languageRow(code)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Palette.paper)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Fermer") { dismiss() }
                }
            }
        }
        .task {
            await model.refreshLanguages()
            logFile = model.writeDebugLog()
        }
    }

    private func trialRow(_ engine: VoiceTrial.Engine) -> some View {
        let tint: Color
        let label: String
        switch engine.state {
        case .testing:
            tint = Palette.violet
            label = "en essai"
        case .waiting:
            tint = Palette.muted
            label = "en attente"
        case .out:
            tint = Palette.coral
            label = "écarté"
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(engine.name)
                    .font(.headline)
                Spacer(minLength: 8)
                Text(engine.weight)
                    .font(.subheadline.weight(.semibold))
            }
            Text(label)
                .font(.caption.weight(.bold))
                .foregroundStyle(engine.state == .out ? Palette.ink : Palette.ink)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(engine.state == .testing ? Palette.mint : Palette.paper, in: Capsule())
            Text(engine.note)
                .font(.subheadline)
                .foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(tint, lineWidth: engine.state == .testing ? 1.5 : 1))
    }

    private func versionCard(_ note: AppChangelog.Note) -> some View {
        let current = note.version == AppChangelog.current.version
        return DisclosureGroup(isExpanded: Binding(
            get: { openVersions.contains(note.version) },
            set: { expanded in
                if expanded {
                    openVersions.insert(note.version)
                } else {
                    openVersions.remove(note.version)
                }
            }
        )) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(note.changes, id: \.self) { change in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle()
                            .fill(Palette.violet)
                            .frame(width: 6, height: 6)
                            .padding(.top, 2)
                        Text(change)
                            .font(.subheadline)
                            .foregroundStyle(Palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.top, 10)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(note.version)
                    .font(.headline)
                if current {
                    Text("en cours")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Palette.ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Palette.mint, in: Capsule())
                }
                Spacer(minLength: 8)
                Text(note.date)
                    .font(.subheadline)
                    .foregroundStyle(Palette.muted)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(current ? Palette.violet : Palette.line, lineWidth: current ? 1.5 : 1))
    }

    private func languageRow(_ code: LangCode) -> some View {
        let installed = model.readyLanguages.contains(code)
        let enabled = model.packs.contains(code)
        return VStack(alignment: .leading, spacing: 6) {
            Text(code.displayName(in: model.appLanguage))
                .font(.headline)
            Text(enabled ? "Activée dans l’app" : "Pas activée dans l’app")
                .font(.subheadline)
                .foregroundStyle(Palette.muted)
            Text(installed ? "Paquet Apple : installé" : "Paquet Apple : pas vu comme installé")
                .font(.subheadline)
                .foregroundStyle(Palette.muted)
            if enabled || installed {
                Button("Retirer") { model.forgetLanguage(code) }
                    .frame(minHeight: 44)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.line))
    }
}
#endif

private struct WelcomeScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.text("welcome.kicker"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.violet)
            ScreenTitle(text: model.text("welcome.title"))
            Text(model.text("welcome.body"))
                .font(.body)
                .foregroundStyle(Palette.muted)
            NoteCard(text: model.text("welcome.note"))
            PrimaryButton(title: model.text("welcome.start")) { model.screen = .privacy }
        }
    }
}

private struct PrivacyScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: model.text("privacy.title"))
            bullet(model.text("privacy.1"))
            bullet(model.text("privacy.2"))
            bullet(model.text("privacy.3"))
            PrimaryButton(title: model.text("privacy.ok")) { model.acceptPrivacy() }
        }
    }

    private func bullet(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.line))
    }
}

private struct HomeScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ScreenTitle(text: model.text("home.title"))
            Text(model.text("home.body"))
                .font(.body)
                .foregroundStyle(Palette.muted)
            if let job = model.job {
                NoteCard(text: homeStatus(job))
                QuietButton(title: job.status == .ready ? model.text("home.see") : model.text("home.resume")) {
                    model.screen = job.status == .ready ? .result : .processing
                    model.resumeIfNeeded()
                }
            }
            PrimaryButton(title: model.text("home.pick")) { model.screen = .importMedia }
        }
        .task { model.warmRecognition() }
    }

    private func homeStatus(_ job: SavedJob) -> String {
        switch job.status {
        case .ready:
            return job.producedVoice ? model.text("home.readyVoice") : model.text("home.readyNone")
        case .failed:
            return model.text("home.failed")
        case .cancelled:
            return model.text("home.cancelled")
        case .paused:
            return model.text("home.paused")
        case .running:
            return model.text("home.running")
        }
    }
}

private struct PacksScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: model.text("packs.title"))
            Text(model.text("packs.body"))
                .font(.body)
                .foregroundStyle(Palette.muted)
            ForEach(LangCode.allCases) { code in
                Toggle(isOn: Binding(
                    get: { model.packs.contains(code) },
                    set: { _ in model.toggle(code) }
                )) {
                    Text(code.displayName(in: model.appLanguage)).font(.headline)
                }
                .tint(Palette.violet)
                .frame(minHeight: 44)
            }
            if let free = model.freeBytes {
                NoteCard(text: model.text("packs.free", PlanLogic.formatBytes(free)))
            }
            PrimaryButton(title: model.text("packs.save"), disabled: model.packs.isEmpty) {
                model.screen = .settings
            }
        }
    }
}

private struct PeopleClashCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let clash = model.speakerClash {
            VStack(alignment: .leading, spacing: 10) {
                Text(clash.chosen >= 5 ? model.text("people.clashMore", clash.detected) : model.text("people.clash", clash.chosen, clash.detected))
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                PrimaryButton(title: model.text("people.keep")) {
                    Task { await model.keepChosenCount() }
                }
                QuietButton(title: model.text("people.detected", clash.detected)) {
                    model.keepDetectedCount()
                }
            }
            .padding(12)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.line))
        }
    }
}

private struct ImportScreen: View {
    @Environment(AppModel.self) private var model
    @State private var pickerItem: PhotosPickerItem?
    @State private var showFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: model.text("import.title"))
            if model.pendingImport != nil {
                peopleList
            } else {
                Text(model.text("import.body"))
                    .font(.body)
                    .foregroundStyle(Palette.muted)
                PhotosPicker(selection: $pickerItem, matching: .videos) {
                    Text(model.text("import.photos"))
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 52)
                }
                .buttonStyle(.borderedProminent)
                .tint(Palette.ink)
                QuietButton(title: model.text("import.files")) { showFiles = true }
            }
            if !model.statusLine.isEmpty {
                NoteCard(text: model.statusLine, tone: Palette.coral)
            }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task { @MainActor in
                do {
                    if let movie = try await item.loadTransferable(type: VideoTransfer.self) {
                        model.stageImport(movie.url)
                    } else {
                        model.statusLine = model.text("import.copyFail")
                    }
                } catch {
                    model.statusLine = error.localizedDescription
                }
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie]) { result in
            if case .success(let url) = result {
                model.stageImport(url)
            }
        }
    }

    @ViewBuilder
    private var peopleList: some View {
        Text(model.text("people.ask"))
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
        ForEach([1, 2, 3, 4, 5, 0], id: \.self) { count in
            Button {
                Task { await model.choosePeople(count) }
            } label: {
                Text(peopleTitle(count))
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.borderedProminent)
            .tint(count == 0 ? Palette.muted : Palette.ink)
        }
        QuietButton(title: model.text("people.cancel")) { model.cancelImportChoice() }
    }

    private func peopleTitle(_ count: Int) -> String {
        switch count {
        case 0: model.text("people.unknown")
        case 1: model.text("people.1")
        case 5: model.text("people.5")
        default: model.text("people.n", count)
        }
    }
}

private struct VideoTransfer: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { _ in
            SentTransferredFile(URL(fileURLWithPath: "/dev/null"))
        } importing: { received in
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

private struct PreviewScreen: View {
    @Environment(AppModel.self) private var model
    @State private var player: AVPlayer?

    var body: some View {
        let draft = model.draft
        let people = Set((draft?.segments ?? []).map(\.speaker).filter { !$0.isEmpty }).count
        let peopleLine = people > 1 ? model.text("inspect.found", people) : model.text("inspect.one")
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: model.text("preview.title"))
            if let player {
                VideoPlayer(player: player)
                    .frame(maxWidth: .infinity)
                    .frame(height: 280)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            if let draft {
                Text(draft.fileName)
                    .font(.headline)
                    .lineLimit(2)
                Text(model.text("preview.duration", PlanLogic.formatDuration(draft.duration)))
                    .font(.body)
                    .foregroundStyle(Palette.muted)
            }
            if model.analyzing {
                InspectStatus()
            } else if people > 0 {
                Text(peopleLine)
                    .font(.subheadline.weight(.semibold))
            }
            PeopleClashCard()
            PrimaryButton(title: model.text("preview.next"), disabled: model.speakerClash != nil) { model.screen = .languages }
        }
        .onAppear {
            guard player == nil, let url = model.videoURL else { return }
            player = AVPlayer(url: url)
        }
        .onDisappear { player?.pause() }
    }
}

private struct InspectStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !model.inspectPaused {
                ProgressView().tint(Palette.violet)
            }
            Text(model.statusLine)
                .font(.body)
                .foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.text("inspect.elapsed", model.inspectElapsed))
                .font(.caption)
                .foregroundStyle(Palette.muted)
            ForEach(Array(model.inspectLog.suffix(8).enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption)
                    .foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.inspectPaused {
                PrimaryButton(title: model.text("inspect.resume")) { model.resumeInspect() }
            } else {
                QuietButton(title: model.text("inspect.pause")) { model.pauseInspect() }
            }
        }
    }
}

private struct LanguagesScreen: View {
    @Environment(AppModel.self) private var model
    @State private var peopleChoice = 1

    var body: some View {
        @Bindable var model = model
        let people = Set((model.draft?.segments ?? []).map(\.speaker).filter { !$0.isEmpty }).count
        let peopleLine = people > 1 ? model.text("inspect.found", people) : model.text("inspect.one")
        let ceiling = max(people, SpeakerSplit.speakerLimit())
        let failed = model.text("inspect.fail")
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: model.text("lang.title"))
            if let draft = model.draft {
                Text(model.text("lang.duration", PlanLogic.formatDuration(draft.duration)))
                    .font(.headline)
                if model.analyzing {
                    InspectStatus()
                } else if draft.segments.isEmpty {
                    Text(model.statusLine.isEmpty ? failed : model.statusLine)
                        .font(.body)
                        .foregroundStyle(Palette.muted)
                    QuietButton(title: model.text("inspect.retry")) { model.retryInspect() }
                } else {
                    Text(peopleLine)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.muted)
                    PeopleClashCard()
                    if ceiling > 1, model.speakerClash == nil {
                        Stepper(value: $peopleChoice, in: 1...min(8, ceiling)) {
                            Text(model.text("lang.count"))
                                .font(.body.weight(.semibold))
                        }
                        .disabled(model.recounting)
                        .onChange(of: peopleChoice) { _, count in
                            guard count != people, !model.recounting else { return }
                            Task {
                                await model.setSpeakerCount(count)
                                let actual = Set((model.draft?.segments ?? []).map(\.speaker).filter { !$0.isEmpty }).count
                                if actual > 0, peopleChoice != actual, !model.recounting {
                                    peopleChoice = actual
                                }
                            }
                        }
                        Text(model.text("lang.countHint"))
                            .font(.caption)
                            .foregroundStyle(Palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if model.recounting {
                        ProgressView().tint(Palette.violet)
                        Text(model.text("lang.recount"))
                            .font(.subheadline)
                            .foregroundStyle(Palette.muted)
                    }
                    Text(model.text("lang.help"))
                        .font(.body)
                        .foregroundStyle(Palette.muted)
                    ForEach(draft.segments) { segment in
                        personCard(segment)
                    }
                    if !model.languagesKnown {
                        Text(model.text("lang.checking"))
                            .font(.subheadline)
                            .foregroundStyle(Palette.muted)
                    }
                    ForEach(missingLanguages(draft)) { code in
                        languageDownload(code, source: sourceLanguage(for: code, in: draft))
                    }
                    PrimaryButton(title: model.text("lang.next"), disabled: draft.segments.isEmpty || !model.languagesKnown || !missingLanguages(draft).isEmpty || model.speakerClash != nil) {
                        for code in PlanLogic.neededLanguages(draft.segments) {
                            model.include(code)
                        }
                        model.screen = .confirm
                    }
                }
            }
        }
        .task { await model.refreshLanguages() }
        .onAppear { peopleChoice = max(1, people) }
        .onChange(of: model.recounting) { _, busy in
            guard !busy else { return }
            let count = Set((model.draft?.segments ?? []).map(\.speaker).filter { !$0.isEmpty }).count
            if count > 0 { peopleChoice = count }
        }
    }

    private func personCard(_ segment: Segment) -> some View {
        let target: LangCode = if case .language(let code) = segment.destination { code } else { .en }
        return VStack(alignment: .leading, spacing: 8) {
            Text(model.text("lang.person", segment.speaker.isEmpty ? "1" : segment.speaker))
                .font(.headline)
            Text(segment.text.isEmpty ? model.text("lang.noExcerpt") : "« \(segment.text) »")
                .font(.subheadline)
                .foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            Picker(model.text("lang.spoken"), selection: Binding(
                get: { segment.language },
                set: { value in
                    guard var draft = model.draft, let index = draft.segments.firstIndex(where: { $0.id == segment.id }) else { return }
                    draft.segments[index].language = value
                    draft.segments[index].forceSource = false
                    model.draft = draft
                }
            )) {
                ForEach(LangCode.allCases) { Text($0.displayName(in: model.appLanguage)).tag($0) }
            }
            .pickerStyle(.menu)
            Picker(model.text("lang.target"), selection: Binding(
                get: { target },
                set: { value in
                    guard var draft = model.draft, let index = draft.segments.firstIndex(where: { $0.id == segment.id }) else { return }
                    draft.segments[index].destination = .language(value)
                    draft.segments[index].forceSource = false
                    model.draft = draft
                }
            )) {
                ForEach(LangCode.allCases) { code in
                    Text(code.displayName(in: model.appLanguage)).tag(code)
                }
            }
            .pickerStyle(.menu)
        }
        .padding(12)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.line))
    }

    private func missingLanguages(_ draft: Draft) -> [LangCode] {
        PlanLogic.neededLanguages(draft.segments)
            .filter { model.downloadableLanguages.contains($0) && !model.readyLanguages.contains($0) }
            .sorted { $0.rawValue < $1.rawValue }
    }

    private func sourceLanguage(for code: LangCode, in draft: Draft) -> LangCode {
        if let segment = draft.segments.first(where: { segment in
            if case .language(let target) = segment.destination { return target == code }
            return false
        }) {
            return segment.language == code ? .fr : segment.language
        }
        return draft.segments.first?.language ?? .fr
    }

    private func languageDownload(_ code: LangCode, source: LangCode) -> some View {
        let name = code.displayName(in: model.appLanguage)
        let busy = model.downloadingLanguage == code
        return VStack(alignment: .leading, spacing: 10) {
            Text(model.text("lang.need", name))
                .font(.body)
                .foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.text("lang.size", PlanLogic.formatBytes(50_000_000)))
                .font(.subheadline)
                .foregroundStyle(Palette.muted)
            if busy {
                ProgressView().tint(Palette.violet)
                QuietButton(title: model.text("lang.cancel")) { model.cancelDownload() }
            } else {
                PrimaryButton(title: model.text("lang.download", name), disabled: model.downloadingLanguage != nil) {
                    model.downloadLanguage(code, from: source == code ? .fr : source)
                }
            }
        }
        .padding(14)
        .background(Palette.coral.opacity(0.2), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct ConfirmScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        if let draft = model.draft {
            let issues = PlanLogic.issues(draft: draft, packs: model.packs, usage: model.usage, now: Date())
            let blocking = issues.filter { issue in
                if case .pack = issue { return false }
                return true
            }
            VStack(alignment: .leading, spacing: 14) {
                ScreenTitle(text: model.text("confirm.title"))
                Text(PlanLogic.uncalibratedEstimate(draft.duration))
                    .font(.body)
                    .foregroundStyle(Palette.muted)
                Text(draft.segments.map { segment in
                    let target: String = if case .language(let code) = segment.destination {
                        code.displayName(in: model.appLanguage)
                    } else {
                        LangCode.en.displayName(in: model.appLanguage)
                    }
                    return "\(segment.language.displayName(in: model.appLanguage)) → \(target)"
                }.joined(separator: " · "))
                    .font(.headline)
                Toggle(isOn: Binding(
                    get: { draft.consent },
                    set: { value in
                        var next = draft
                        next.consent = value
                        model.draft = next
                    }
                )) {
                    Text(model.text("confirm.consent"))
                        .font(.body)
                }
                TextField(model.text("confirm.name"), text: Binding(
                    get: { draft.profileLabel },
                    set: { value in
                        var next = draft
                        next.profileLabel = value
                        model.draft = next
                    }
                ))
                .textFieldStyle(.roundedBorder)
                ForEach(blocking, id: \.self) { issue in
                    NoteCard(text: issueText(issue), tone: Palette.coral)
                }
                NoteCard(text: model.text("confirm.quota", PlanLogic.formatDuration(Quota.freeDailySourceSeconds)))
                PrimaryButton(title: model.text("confirm.go"), disabled: !blocking.isEmpty) { model.start() }
            }
        }
    }

    @MainActor
    private func issueText(_ issue: PlanLogic.Issue) -> String {
        switch issue {
        case .consent: model.text("issue.consent")
        case .segments: model.text("issue.segments")
        case .shares: model.text("issue.shares")
        case .quota: model.text("issue.quota")
        case .pack(let code): model.text("issue.pack", code.displayName(in: model.appLanguage))
        }
    }
}

private struct ProcessingScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.text("proc.keep"))
                .font(.body)
                .foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let job = model.job {
                ForEach(job.steps) { step in
                    HStack(alignment: .top, spacing: 12) {
                        Text(model.text(markKey(step.state)))
                            .font(.caption.weight(.bold))
                            .foregroundStyle(markColor(step.state))
                            .padding(.horizontal, 8)
                            .frame(minWidth: 72, minHeight: 28)
                            .background(markColor(step.state).opacity(0.16), in: Capsule())
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.text("step.\(step.id)"))
                                .font(.headline)
                                .foregroundStyle(Palette.ink)
                            Text(step.detail)
                                .font(.subheadline)
                                .foregroundStyle(Palette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(Palette.card, in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Palette.line, lineWidth: 1))
                }
                if let error = job.error {
                    NoteCard(text: error, tone: Palette.coral)
                    PrimaryButton(title: model.text("proc.retry")) { model.retry() }
                }
                if job.status == .running || job.status == .paused {
                    QuietButton(title: model.text("proc.cancel")) { model.cancel() }
                }
                if job.status == .ready {
                    PrimaryButton(title: model.text("proc.see")) { model.screen = .result }
                }
                if job.status == .cancelled {
                    QuietButton(title: model.text("proc.back")) { model.screen = .confirm }
                }
            }
            if !model.journal.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.text("proc.journal"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Text(model.journal.suffix(6).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
                .background(Palette.ink, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    @MainActor
    private var title: String {
        switch model.job?.status {
        case .ready: model.text("proc.ready")
        case .failed: model.text("proc.failed")
        case .cancelled: model.text("proc.cancelled")
        case .paused: model.text("proc.paused")
        default: model.text("proc.running")
        }
    }

    private func markKey(_ state: String) -> String {
        switch state {
        case "done": "mark.done"
        case "skipped": "mark.skipped"
        case "active": "mark.active"
        default: "mark.pending"
        }
    }

    private func markColor(_ state: String) -> Color {
        switch state {
        case "done": Color(red: 0.12, green: 0.45, blue: 0.32)
        case "skipped": Palette.muted
        case "active": Palette.violet
        default: Palette.muted
        }
    }
}

private struct ResultScreen: View {
    @Environment(AppModel.self) private var model
    @State private var saveMessage = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.job?.producedVoice == true ? model.text("result.ready") : model.text("result.none"))
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.job?.producedVoice == true
                 ? model.text("result.readyBody")
                 : model.text("result.noneBody"))
                .font(.body)
                .foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let url = playbackURL {
                VideoPlayer(player: AVPlayer(url: url))
                    .frame(height: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
            }
            if let video = model.job?.exportVideo {
                ShareLink(item: URL(fileURLWithPath: video)) {
                    Text(model.job?.producedVoice == true ? model.text("result.shareDub") : model.text("result.shareOrig"))
                        .font(.headline)
                        .foregroundStyle(Palette.ink)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                QuietButton(title: model.text("result.save")) {
                    saveVideo(URL(fileURLWithPath: video), dubbed: model.job?.producedVoice == true)
                }
            }
            if let subs = model.job?.exportSubtitles {
                ShareLink(item: URL(fileURLWithPath: subs)) { Text(model.text("result.subs")).foregroundStyle(Palette.ink) }
                    .frame(minHeight: 44)
            }
            if !saveMessage.isEmpty { NoteCard(text: saveMessage) }
            QuietButton(title: model.text("result.compare")) { model.screen = .compare }
        }
    }

    private var playbackURL: URL? {
        if model.job?.producedVoice == true, let path = model.job?.exportVideo {
            return URL(fileURLWithPath: path)
        }
        return model.videoURL
    }

    private func saveVideo(_ url: URL, dubbed: Bool) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized else {
                Task { @MainActor in saveMessage = model.text("result.denied") }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { success, _ in
                Task { @MainActor in
                    saveMessage = success ? (dubbed ? model.text("result.savedDub") : model.text("result.saved")) : model.text("result.saveFail")
                }
            }
        }
    }
}

private struct CompareScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: model.text("compare.title"))
            Text(model.text("compare.original")).font(.headline)
            if let url = model.videoURL {
                VideoPlayer(player: AVPlayer(url: url))
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            Text(model.text("compare.result")).font(.headline)
            if model.job?.producedVoice == true, let path = model.job?.exportVideo {
                VideoPlayer(player: AVPlayer(url: URL(fileURLWithPath: path)))
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            } else {
                NoteCard(text: model.text("compare.empty"), tone: Palette.coral)
            }
        }
    }
}

private struct SettingsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var confirmWipe = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: model.text("nav.settings"))
            Picker(model.text("settings.language"), selection: Binding(
                get: { model.appLanguage },
                set: { model.setAppLanguage($0) }
            )) {
                ForEach(LangCode.allCases) { Text($0.nativeName).tag($0) }
            }
            .pickerStyle(.menu)
            QuietButton(title: model.text("settings.packs")) { model.screen = .packs }
            QuietButton(title: model.text("settings.profiles", model.profiles.count)) { model.screen = .profiles }
            HStack {
                Text(model.text("settings.arabic"))
                Spacer()
                Text(model.text("settings.soon"))
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Palette.line, in: Capsule())
            }
            .frame(minHeight: 44)
            NoteCard(text: model.text("settings.note"))
            QuietButton(title: confirmWipe ? model.text("settings.wipeConfirm") : model.text("settings.wipe")) {
                if confirmWipe { model.resetAll() } else { confirmWipe = true }
            }
        }
    }
}

private struct ProfilesScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: model.text("profiles.title"))
            Text(model.text("profiles.body"))
                .foregroundStyle(Palette.muted)
            if model.profiles.isEmpty {
                NoteCard(text: model.text("profiles.empty"))
            }
            ForEach(model.profiles) { profile in
                HStack {
                    VStack(alignment: .leading) {
                        Text(profile.label).font(.headline)
                        Text(profile.sourceName).font(.caption).foregroundStyle(Palette.muted)
                    }
                    Spacer()
                    Button(model.text("profiles.delete")) { model.deleteProfile(profile.id) }
                        .frame(minHeight: 44)
                }
            }
            if !model.profiles.isEmpty {
                QuietButton(title: model.text("profiles.deleteAll")) { model.deleteProfiles() }
            }
        }
    }
}

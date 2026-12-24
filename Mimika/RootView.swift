import AVKit
import Photos
import PhotosUI
import SwiftUI
import Translation
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase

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
                        Button("Retour") { goBack() }
                    } else {
                        HStack(spacing: 8) {
                            Mark()
                            Text("mimika").font(.headline)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Réglages") { model.openSettings() }
                }
            }
        }
        .tint(Palette.violet)
        .preferredColorScheme(.light)
        .translationTask(model.translationConfig) { session in
            await model.consume(session: session)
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
        case .packs: model.screen = .settings
        case .languages: model.screen = .importMedia
        case .confirm: model.screen = .languages
        case .processing, .result: model.screen = .home
        case .compare: model.screen = .result
        case .profiles: model.screen = .settings
        case .settings: model.closeSettings()
        case .welcome, .home: break
        }
    }
}

private struct WelcomeScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("VOTRE VIDÉO")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.violet)
            ScreenTitle(text: "Une autre langue, la même voix.")
            Text("Mimika écrit ce qui est dit, le traduit, puis le redit avec la voix de la vidéo. Rien n’est envoyé.")
                .font(.body)
                .foregroundStyle(Palette.muted)
            NoteCard(text: "Vous devez avoir le droit d’utiliser les voix présentes dans la vidéo.")
            PrimaryButton(title: "Commencer") { model.screen = .privacy }
        }
    }
}

private struct PrivacyScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: "Tout reste sur l’iPhone.")
            bullet("Vous choisissez une vidéo. L’app ne parcourt pas toute la photothèque.")
            bullet("La transcription, la traduction et la voix se font sur l’appareil.")
            bullet("Gardez l’app ouverte pendant le doublage. Il s’arrête si vous la quittez.")
            PrimaryButton(title: "C’est compris") { model.acceptPrivacy() }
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
            ScreenTitle(text: "Doubler une vidéo")
            Text("Choisissez une vidéo, la langue, puis lancez. Le résultat se regarde ici.")
                .font(.body)
                .foregroundStyle(Palette.muted)
            if let job = model.job {
                NoteCard(text: homeStatus(job))
                QuietButton(title: job.status == .ready ? "Voir la vidéo" : "Reprendre le doublage") {
                    model.screen = job.status == .ready ? .result : .processing
                    model.resumeIfNeeded()
                }
            }
            PrimaryButton(title: "Choisir une vidéo") { model.screen = .importMedia }
        }
    }

    private func homeStatus(_ job: SavedJob) -> String {
        switch job.status {
        case .ready:
            return job.producedVoice ? "Votre dernière vidéo est doublée." : "Le dernier passage n’a pas produit de voix."
        case .failed:
            return "Le dernier doublage s’est arrêté. Vous pouvez le reprendre."
        case .cancelled:
            return "Le dernier doublage a été annulé."
        case .paused:
            return "Le doublage est en pause."
        case .running:
            return "Un doublage est en cours."
        }
    }
}

private struct PacksScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: "Langues utilisées")
            Text("Cochez les langues que vous voulez entendre. Le français est déjà inclus.")
                .font(.body)
                .foregroundStyle(Palette.muted)
            ForEach(LangCode.allCases) { code in
                Toggle(isOn: Binding(
                    get: { model.packs.contains(code) },
                    set: { _ in model.toggle(code) }
                )) {
                    Text(code.name).font(.headline)
                }
                .tint(Palette.violet)
                .frame(minHeight: 44)
            }
            if let free = model.freeBytes {
                NoteCard(text: "Espace libre : \(PlanLogic.formatBytes(free)).")
            }
            PrimaryButton(title: "Enregistrer", disabled: model.packs.isEmpty) {
                model.screen = .settings
            }
        }
    }
}

private struct ImportScreen: View {
    @Environment(AppModel.self) private var model
    @State private var pickerItem: PhotosPickerItem?
    @State private var showFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: "Quelle vidéo ?")
            Text("Une vidéo dont vous pouvez modifier le son.")
                .font(.body)
                .foregroundStyle(Palette.muted)
            PhotosPicker(selection: $pickerItem, matching: .videos) {
                Text("Depuis Photos")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
            }
            .buttonStyle(.borderedProminent)
            .tint(Palette.ink)
            QuietButton(title: "Depuis Fichiers") { showFiles = true }
            if !model.statusLine.isEmpty {
                NoteCard(text: model.statusLine, tone: Palette.coral)
            }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task {
                do {
                    if let movie = try await item.loadTransferable(type: VideoTransfer.self) {
                        await model.importVideo(from: movie.url)
                    } else {
                        model.statusLine = "La vidéo n’a pas pu être copiée depuis Photos."
                    }
                } catch {
                    model.statusLine = error.localizedDescription
                }
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie]) { result in
            if case .success(let url) = result {
                Task { await model.importVideo(from: url) }
            }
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

private struct LanguagesScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: "Doubler en quelle langue ?")
            if let draft = model.draft {
                Text("\(draft.fileName) · \(PlanLogic.formatDuration(draft.duration))")
                    .font(.subheadline)
                    .foregroundStyle(Palette.muted)
                Text("La langue parlée est vérifiée après la transcription. Choisissez surtout la langue que vous voulez entendre.")
                    .font(.body)
                    .foregroundStyle(Palette.muted)
                ForEach(draft.segments) { segment in
                    segmentCard(segment, single: draft.segments.count == 1)
                }
                if draft.segments.count == 1 {
                    QuietButton(title: "La vidéo mélange plusieurs langues") { model.addSegment() }
                }
                PrimaryButton(title: "Continuer", disabled: draft.segments.isEmpty) {
                    model.screen = .confirm
                }
            }
        }
    }

    private func segmentCard(_ segment: Segment, single: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !single {
                Text("Passage")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.muted)
            }
            Picker("Langue parlée", selection: Binding(
                get: { segment.language },
                set: { value in
                    guard var draft = model.draft, let index = draft.segments.firstIndex(where: { $0.id == segment.id }) else { return }
                    draft.segments[index].language = value
                    draft.segments[index].forceSource = false
                    model.draft = draft
                }
            )) {
                ForEach(LangCode.allCases) { Text($0.name).tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Doubler en", selection: Binding(
                get: {
                    if case .language(let code) = segment.destination { return code }
                    return LangCode.en
                },
                set: { value in
                    guard var draft = model.draft, let index = draft.segments.firstIndex(where: { $0.id == segment.id }) else { return }
                    draft.segments[index].destination = .language(value)
                    draft.segments[index].forceSource = false
                    model.draft = draft
                }
            )) {
                ForEach(LangCode.allCases) { Text($0.name).tag($0) }
            }
            .pickerStyle(.menu)
            if !single {
                Text("Part de la vidéo · \(segment.share) %")
                    .font(.subheadline.weight(.semibold))
                Slider(value: Binding(
                    get: { Double(segment.share) },
                    set: { model.updateShare(segment.id, to: Int($0.rounded())) }
                ), in: 0...100, step: 1)
                Button("Retirer ce passage") { model.removeSegment(segment.id) }
                    .frame(minHeight: 44)
            }
        }
        .padding(12)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.line))
    }
}

private struct ConfirmScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        if let draft = model.draft {
            let issues = PlanLogic.issues(draft: draft, packs: model.packs, usage: model.usage, now: Date())
            VStack(alignment: .leading, spacing: 14) {
                ScreenTitle(text: "Lancer le doublage")
                Text(PlanLogic.uncalibratedEstimate(draft.duration))
                    .font(.body)
                    .foregroundStyle(Palette.muted)
                Text(draft.segments.map { segment in
                    let target: String = if case .language(let code) = segment.destination { code.name } else { "anglais" }
                    return "\(segment.language.name) → \(target)"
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
                    Text("J’ai le droit d’utiliser les voix de cette vidéo.")
                        .font(.body)
                }
                TextField("Nom pour vous en souvenir, facultatif", text: Binding(
                    get: { draft.profileLabel },
                    set: { value in
                        var next = draft
                        next.profileLabel = value
                        model.draft = next
                    }
                ))
                .textFieldStyle(.roundedBorder)
                ForEach(issues, id: \.self) { issue in
                    NoteCard(text: issueText(issue), tone: Palette.coral)
                    if case .pack(let code) = issue {
                        Button("Ajouter \(code.name)") { model.include(code) }
                            .frame(minHeight: 44)
                    }
                }
                NoteCard(text: "Jusqu’à \(PlanLogic.formatDuration(Quota.freeDailySourceSeconds)) de vidéo par jour. Rien n’est payant.")
                PrimaryButton(title: "Lancer", disabled: !issues.isEmpty) { model.start() }
            }
        }
    }

    private func issueText(_ issue: PlanLogic.Issue) -> String {
        switch issue {
        case .consent: "Cochez que vous avez le droit d’utiliser ces voix."
        case .segments: "Ajoutez au moins une langue."
        case .shares: "Les parts de la vidéo doivent totaliser 100 %."
        case .quota: "Cette vidéo dépasse les 10 minutes du jour."
        case .pack(let code): "Ajoutez \(code.name) dans Réglages, langues utilisées."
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
            Text("Gardez l’app ouverte. Le doublage s’arrête si vous la quittez.")
                .font(.body)
                .foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let job = model.job {
                ForEach(job.steps) { step in
                    HStack(alignment: .top, spacing: 12) {
                        Text(mark(step.state))
                            .font(.caption.weight(.bold))
                            .foregroundStyle(markColor(step.state))
                            .frame(width: 78, height: 28)
                            .background(markColor(step.state).opacity(0.16), in: Capsule())
                        VStack(alignment: .leading, spacing: 4) {
                            Text(step.title)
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
                    PrimaryButton(title: "Réessayer") { model.retry() }
                }
                if job.status == .running || job.status == .paused {
                    QuietButton(title: "Annuler") { model.cancel() }
                }
                if job.status == .ready {
                    PrimaryButton(title: "Voir le résultat") { model.screen = .result }
                }
                if job.status == .cancelled {
                    QuietButton(title: "Revenir à l’accord") { model.screen = .confirm }
                }
            }
            if !model.journal.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Journal")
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

    private var title: String {
        switch model.job?.status {
        case .ready: "C’est prêt."
        case .failed: "Étape à reprendre."
        case .cancelled: "Préparation annulée."
        case .paused: "En pause."
        default: "Préparation en cours."
        }
    }

    private func mark(_ state: String) -> String {
        switch state {
        case "done": "Fait"
        case "skipped": "Passé"
        case "active": "En cours"
        default: "Attente"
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
            Text(model.job?.producedVoice == true ? "Vidéo doublée prête." : "Pas encore doublé.")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.job?.producedVoice == true
                 ? "Seule la voix clonée est dans le fichier. L’audio d’origine a été retiré."
                 : "La voix clonée n’a pas été créée. La vidéo exportée est l’original.")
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
                    Text(model.job?.producedVoice == true ? "Partager la vidéo doublée" : "Partager la vidéo d’origine")
                        .font(.headline)
                        .foregroundStyle(Palette.ink)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                QuietButton(title: "Enregistrer dans Photos") {
                    saveVideo(URL(fileURLWithPath: video), dubbed: model.job?.producedVoice == true)
                }
            }
            if let subs = model.job?.exportSubtitles {
                ShareLink(item: URL(fileURLWithPath: subs)) { Text("Partager les sous-titres").foregroundStyle(Palette.ink) }
                    .frame(minHeight: 44)
            }
            if !saveMessage.isEmpty { NoteCard(text: saveMessage) }
            QuietButton(title: "Comparer avec l’original") { model.screen = .compare }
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
                Task { @MainActor in saveMessage = "L’enregistrement dans Photos a été refusé." }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { success, _ in
                Task { @MainActor in
                    saveMessage = success ? (dubbed ? "Vidéo doublée enregistrée dans Photos." : "Vidéo enregistrée dans Photos.") : "L’enregistrement a échoué."
                }
            }
        }
    }
}

private struct CompareScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: "Original et résultat")
            Text("Original").font(.headline)
            if let url = model.videoURL {
                VideoPlayer(player: AVPlayer(url: url))
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            Text("Résultat").font(.headline)
            if model.job?.producedVoice == true, let path = model.job?.exportVideo {
                VideoPlayer(player: AVPlayer(url: URL(fileURLWithPath: path)))
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            } else {
                NoteCard(text: "Pas encore de voix clonée pour cette vidéo.", tone: Palette.coral)
            }
        }
    }
}

private struct SettingsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var confirmWipe = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: "Réglages")
            Text("Langue de l’app : français.")
                .foregroundStyle(Palette.muted)
            QuietButton(title: "Langues utilisées") { model.screen = .packs }
            QuietButton(title: "Accords enregistrés (\(model.profiles.count))") { model.screen = .profiles }
            HStack {
                Text("Arabe")
                Spacer()
                Text("BIENTÔT")
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Palette.line, in: Capsule())
            }
            .frame(minHeight: 44)
            NoteCard(text: "La vidéo, la voix et la traduction restent sur cet iPhone. Un modèle Apple peut se télécharger la première fois.")
            QuietButton(title: confirmWipe ? "Confirmer l’effacement" : "Effacer les vidéos de l’app") {
                if confirmWipe { model.resetAll() } else { confirmWipe = true }
            }
        }
    }
}

private struct ProfilesScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScreenTitle(text: "Accords enregistrés")
            Text("Ce sont des noms, pas des extraits de voix.")
                .foregroundStyle(Palette.muted)
            if model.profiles.isEmpty {
                NoteCard(text: "Aucun accord enregistré.")
            }
            ForEach(model.profiles) { profile in
                HStack {
                    VStack(alignment: .leading) {
                        Text(profile.label).font(.headline)
                        Text(profile.sourceName).font(.caption).foregroundStyle(Palette.muted)
                    }
                    Spacer()
                    Button("Effacer") { model.deleteProfile(profile.id) }
                        .frame(minHeight: 44)
                }
            }
            if !model.profiles.isEmpty {
                QuietButton(title: "Tout effacer") { model.deleteProfiles() }
            }
        }
    }
}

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
        case .packs: model.screen = .home
        case .importMedia: model.screen = .packs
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
            Text("VOTRE VIDÉO, VOTRE LANGUE")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.violet)
            Text("Comprenez chaque histoire.")
                .font(.largeTitle.weight(.semibold))
            Text("Préparez une vidéo personnelle. La dictée et la traduction passent par les modèles Apple. La voix est ensuite clonée sur l’iPhone, à partir de l’audio de la vidéo.")
                .foregroundStyle(Palette.muted)
            NoteCard(text: "Mimika ne téléverse pas votre vidéo. Le système peut télécharger un modèle de langue Apple. Aucun outil de diagnostic n’a été ajouté.")
            PrimaryButton(title: "Commencer") { model.screen = .privacy }
        }
    }
}

private struct PrivacyScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Avant d’ouvrir une vidéo.")
                .font(.largeTitle.weight(.semibold))
            bullet("Le sélecteur Photos ou Fichiers suffit. L’accès à toute la photothèque n’est pas demandé.")
            bullet("La copie de travail reste dans l’app.")
            bullet("Le clonage n’utilise que l’audio de la vidéo importée. Il reste sur l’iPhone.")
            bullet("iOS peut suspendre le travail si vous quittez l’app. La progression est gardée.")
            PrimaryButton(title: "Choisir les langues") { model.acceptPrivacy() }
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
            Text("Une vidéo. Un plan clair.")
                .font(.largeTitle.weight(.semibold))
            Text("Pas de fil, pas de voix générique. Nom de travail.")
                .foregroundStyle(Palette.muted)
            if let job = model.job {
                NoteCard(text: job.status == .ready ? "Plan enregistré. Aucune piste doublée." : "Préparation en attente.")
                QuietButton(title: "Reprendre") {
                    model.screen = job.status == .ready ? .result : .processing
                    model.resumeIfNeeded()
                }
            }
            PrimaryButton(title: "Choisir une vidéo") {
                model.screen = model.packs.isEmpty ? .packs : .importMedia
            }
        }
    }
}

private struct PacksScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Choisissez vos langues.")
                .font(.largeTitle.weight(.semibold))
            Text("Aucun fichier de modèle n’est embarqué. La taille réelle n’est pas affichée, parce qu’elle n’est pas connue avant que le système l’installe.")
                .font(.subheadline)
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
                NoteCard(text: "Espace libre annoncé pour cette app : \(PlanLogic.formatBytes(free)).")
            } else {
                NoteCard(text: "L’espace libre n’a pas pu être lu.", tone: Palette.coral)
            }
            PrimaryButton(title: "Continuer", disabled: model.packs.isEmpty) {
                model.screen = .importMedia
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
            Text("Choisissez une vidéo.")
                .font(.largeTitle.weight(.semibold))
            Text("Uniquement une vidéo que vous êtes autorisé à modifier.")
                .foregroundStyle(Palette.muted)
            PhotosPicker(selection: $pickerItem, matching: .videos) {
                Text("Photos")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.borderedProminent)
            .tint(Palette.ink)
            QuietButton(title: "Fichiers") { showFiles = true }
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
            Text("Vérifiez les langues.")
                .font(.largeTitle.weight(.semibold))
            if let draft = model.draft {
                Text("\(draft.fileName) · \(PlanLogic.formatDuration(draft.duration)) · \(PlanLogic.formatBytes(draft.byteCount))")
                    .font(.subheadline)
                    .foregroundStyle(Palette.muted)
                NoteCard(text: "Si la transcription n’a pas encore tourné, indiquez les langues vous-même. Les parts doivent totaliser 100 %.")
                ForEach(draft.segments) { segment in
                    segmentCard(segment)
                }
                QuietButton(title: "Ajouter une langue") { model.addSegment() }
                PrimaryButton(title: "Vérifier le plan", disabled: draft.segments.isEmpty) {
                    model.screen = .confirm
                }
            }
        }
    }

    private func segmentCard(_ segment: Segment) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Langue", selection: Binding(
                get: { segment.language },
                set: { value in
                    guard var draft = model.draft, let index = draft.segments.firstIndex(where: { $0.id == segment.id }) else { return }
                    draft.segments[index].language = value
                    if draft.segments[index].forceSource { draft.segments[index].destination = .language(value) }
                    model.draft = draft
                }
            )) {
                ForEach(LangCode.allCases) { Text($0.name).tag($0) }
            }
            Text("Part \(segment.share) %")
                .font(.subheadline.weight(.semibold))
            Slider(value: Binding(
                get: { Double(segment.share) },
                set: { model.updateShare(segment.id, to: Int($0.rounded())) }
            ), in: 0...100, step: 1)
            Picker("Destination", selection: Binding(
                get: { segment.forceSource ? Destination.language(segment.language) : segment.destination },
                set: { value in
                    guard var draft = model.draft, let index = draft.segments.firstIndex(where: { $0.id == segment.id }) else { return }
                    draft.segments[index].destination = value
                    model.draft = draft
                }
            )) {
                Text("Garder l’original").tag(Destination.original)
                ForEach(LangCode.allCases) { Text($0.name).tag(Destination.language($0)) }
            }
            .disabled(segment.forceSource)
            Toggle("Forcer la langue source", isOn: Binding(
                get: { segment.forceSource },
                set: { value in
                    guard var draft = model.draft, let index = draft.segments.firstIndex(where: { $0.id == segment.id }) else { return }
                    draft.segments[index].forceSource = value
                    if value { draft.segments[index].destination = .language(draft.segments[index].language) }
                    model.draft = draft
                }
            ))
            Button("Retirer") { model.removeSegment(segment.id) }
                .frame(minHeight: 44)
        }
        .padding(12)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct ConfirmScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        if let draft = model.draft {
            let issues = PlanLogic.issues(draft: draft, packs: model.packs, usage: model.usage, now: Date())
            VStack(alignment: .leading, spacing: 14) {
                Text("Avant de préparer.")
                    .font(.largeTitle.weight(.semibold))
                Text(PlanLogic.uncalibratedEstimate(draft.duration))
                    .font(.subheadline)
                Picker("Format", selection: Binding(
                    get: { draft.wantsAudioOnly },
                    set: { value in
                        var next = draft
                        next.wantsAudioOnly = value
                        model.draft = next
                    }
                )) {
                    Text("MP4 · vidéo d’origine").tag(false)
                    Text("Sans copie vidéo").tag(true)
                }
                .pickerStyle(.segmented)
                Text("Le format est noté dans le plan. La piste voix clonée n’est pas produite.")
                    .font(.caption)
                    .foregroundStyle(Palette.muted)
                Toggle(isOn: Binding(
                    get: { draft.consent },
                    set: { value in
                        var next = draft
                        next.consent = value
                        model.draft = next
                    }
                )) {
                    Text("J’ai le droit d’utiliser les voix de cette vidéo, ou j’ai l’accord des personnes concernées. Utiliser une voix sans autorisation n’est pas permis.")
                        .font(.subheadline)
                }
                TextField("Nom du profil local, facultatif", text: Binding(
                    get: { draft.profileLabel },
                    set: { value in
                        var next = draft
                        next.profileLabel = value
                        model.draft = next
                    }
                ))
                .textFieldStyle(.roundedBorder)
                Text("Un profil est un rappel de cet accord. Aucun échantillon n’est enregistré.")
                    .font(.caption)
                    .foregroundStyle(Palette.muted)
                ForEach(issues, id: \.self) { issue in
                    NoteCard(text: issueText(issue), tone: Palette.coral)
                    if case .pack(let code) = issue {
                        Button("Inclure \(code.name)") { model.include(code) }
                            .frame(minHeight: 44)
                    }
                }
                NoteCard(text: Quota.paidPlanConfigured ? "Plan supérieur configuré." : "Quota gratuit provisoire : \(PlanLogic.formatDuration(Quota.freeDailySourceSeconds)) de vidéo source par jour. Le plan supérieur n’est pas configuré : aucun achat n’est proposé. Rien n’est décompté tant qu’aucune voix n’est produite.")
                PrimaryButton(title: "Préparer", disabled: !issues.isEmpty) { model.start() }
            }
        }
    }

    private func issueText(_ issue: PlanLogic.Issue) -> String {
        switch issue {
        case .consent: "Cochez l’accord avant de continuer."
        case .segments: "Ajoutez au moins une langue."
        case .shares: "Les parts doivent totaliser 100 %."
        case .quota: "Cette vidéo dépasse le quota gratuit provisoire. Aucun achat n’est proposé."
        case .pack(let code): "\(code.name) est dans le plan, mais pas dans les langues préparées."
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
            Text("Quitter l’app met la préparation en pause. Elle ne continue pas en tâche de fond.")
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
            Text("Original contre résultat.")
                .font(.largeTitle.weight(.semibold))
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
                NoteCard(text: "Pas de piste clonée pour cette préparation.", tone: Palette.coral)
            }
        }
    }
}

private struct SettingsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var confirmWipe = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Votre espace.")
                .font(.largeTitle.weight(.semibold))
            Text("Langue de l’app : français.")
            Text("Langues préparées : \(model.packs.map(\.name).sorted().joined(separator: " · "))")
                .font(.subheadline)
            Button("Profils vocaux (\(model.profiles.count))") { model.screen = .profiles }
                .frame(minHeight: 44)
            HStack {
                Text("Arabe")
                Spacer()
                Text("BIENTÔT")
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Palette.line, in: RoundedRectangle(cornerRadius: 8))
            }
            .frame(minHeight: 44)
            Text(Quota.paidPlanConfigured ? "Plan supérieur configuré." : "Aucun identifiant StoreKit. Aucun achat n’est proposé.")
                .font(.subheadline)
                .foregroundStyle(Palette.muted)
            NoteCard(text: "Le code n’envoie pas la vidéo. Les modèles Apple, s’ils manquent, sont téléchargés par le système. Ce n’est pas un audit d’un iPhone réel.")
            QuietButton(title: confirmWipe ? "Confirmer l’effacement" : "Effacer les données de cet iPhone") {
                if confirmWipe { model.resetAll() } else { confirmWipe = true }
            }
        }
    }
}

private struct ProfilesScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rappels d’accord.")
                .font(.largeTitle.weight(.semibold))
            Text("Aucun extrait audio n’est stocké.")
                .foregroundStyle(Palette.muted)
            if model.profiles.isEmpty {
                NoteCard(text: "Aucun profil.")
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

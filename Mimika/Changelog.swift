import Foundation

/// Versions consultables depuis le menu Debug.
/// La première entrée est la version en cours. On en ajoute une à chaque livraison,
/// avec seulement ce qui a été ajouté ou changé.
enum AppChangelog {
    struct Note: Identifiable, Equatable {
        var version: String
        var date: String
        var changes: [String]
        var id: String { version }
    }

    static let history: [Note] = [
        Note(
            version: "0.11.0",
            date: "26 déc. 2026",
            changes: [
                "Qwen est écarté : trop lent sur l’iPhone.",
                "Essai de CosyVoice3. Le vocodeur fait la voix d’un coup, l’empreinte passe par le Neural Engine."
            ]
        ),
        Note(
            version: "0.10.8",
            date: "26 déc. 2026",
            changes: [
                "Le journal Qwen note chaque phrase, chaque code et le vocodeur.",
                "Le menu Debug exporte ce journal."
            ]
        ),
        Note(
            version: "0.10.7",
            date: "26 déc. 2026",
            changes: [
                "Qwen parle comme l’ancien moteur : un calcul principal par image, plus deux de détail.",
                "Les treize autres codes, qui prenaient une minute par phrase, sont laissés."
            ]
        ),
        Note(
            version: "0.10.6",
            date: "26 déc. 2026",
            changes: [
                "Quatre personnes demandées restent quatre. Le découpage ne s’arrête plus à six.",
                "Les phrases courtes sont de nouveau regroupées, au lieu de 36 voix séparées."
            ]
        ),
        Note(
            version: "0.10.5",
            date: "26 déc. 2026",
            changes: [
                "Les phrases ne sont plus coupées.",
                "Qwen reste sur le GPU : un seul passage processeur par image de voix, au lieu de seize, et le cache n’est plus vidé.",
                "Chaque phrase est envoyée seule, pour garder le calcul court."
            ]
        ),
        Note(
            version: "0.10.4",
            date: "26 déc. 2026",
            changes: [
                "La voix s’arrête au bout de 4 minutes, pour que le doublage entier reste sous 5.",
                "Chaque phrase ne dure pas plus longtemps que sa place dans la vidéo."
            ]
        ),
        Note(
            version: "0.10.3",
            date: "26 déc. 2026",
            changes: [
                "Qwen parle plus vite : le cache GPU n’est plus vidé à chaque phrase.",
                "Une phrase d’environ 15 secondes ne devrait plus prendre une minute."
            ]
        ),
        Note(
            version: "0.10.2",
            date: "26 déc. 2026",
            changes: [
                "Qwen ne dépasse plus le palier mémoire : le cache du modèle est borné, et l’app demande la mémoire étendue de l’iPhone.",
                "La transcription locale et le débruitage sont libérés avant de charger la voix.",
                "Le modèle déjà téléchargé est réutilisé."
            ]
        ),
        Note(
            version: "0.10.1",
            date: "26 déc. 2026",
            changes: [
                "Le clonage ne ferme plus l’app : les poids de la voix étaient tournés deux fois.",
                "Le modèle déjà téléchargé est réutilisé, sans nouveau chargement."
            ]
        ),
        Note(
            version: "0.10.0",
            date: "26 déc. 2026",
            changes: [
                "Premier essai de voix : Qwen3-TTS 0.6B remplace PocketTTS.",
                "Le filtre qui recolore le spectre est coupé, pour entendre le modèle tel quel.",
                "La liste des moteurs à éliminer est dans le menu Debug."
            ]
        ),
        Note(
            version: "0.9.0",
            date: "26 déc. 2026",
            changes: [
                "Ajout de cet historique dans le menu Debug.",
                "Chaque version liste ce qui a été ajouté ou changé.",
                "Aucun changement sur le doublage : la 0.8.0 reste la version qui traite la vidéo."
            ]
        ),
        Note(
            version: "0.8.0",
            date: "26 déc. 2026",
            changes: [
                "La vidéo est séparée en une seule fois, plus en morceaux de 1,5 s.",
                "Si cette séparation ne couvre pas assez de parole, l’app réessaie en continu, puis seulement ensuite par fenêtres.",
                "Chaque personne est clonée sur un long passage de sa voix, à sa hauteur réelle.",
                "Une référence plus courte que 1,2 s n’est plus répétée en boucle.",
                "Les bouches calent le doublage sur toute la durée parlée. Elles ne décident pas qui parle."
            ]
        ),
        Note(
            version: "0.7.0",
            date: "26 déc. 2026",
            changes: [
                "Chaque réplique est posée sur la voix qui l’a dite, plus découpée selon la durée.",
                "Si une seule personne est choisie, seule la voix qui parle le plus longtemps est clonée.",
                "Une réplique qui s’éloigne de cette voix est redite.",
                "Deux tournures françaises trop littérales sont dites en anglais parlé."
            ]
        ),
        Note(
            version: "0.6.0",
            date: "26 déc. 2026",
            changes: [
                "DeepFilterNet3 nettoie la référence sur l’iPhone avant le clonage.",
                "Trois traductions sont comparées : Apple, Google et Apple Intelligence. La meilleure est gardée.",
                "À l’import, l’app demande combien de personnes parlent, puis propose de garder ce choix ou le nombre détecté."
            ]
        ),
        Note(
            version: "0.5.0",
            date: "25 déc. 2026",
            changes: [
                "Le clonage tourne sur le GPU. L’encodeur vocal ne passe plus par le Neural Engine.",
                "La hauteur et la couleur de la voix d’origine sont remises sur chaque réplique.",
                "Le débit reste proche du naturel, sans grand saut d’une réplique à l’autre.",
                "Le début de chaque réplique se cale sur les mots reconnus et sur l’ouverture des lèvres."
            ]
        ),
        Note(
            version: "0.4.0",
            date: "25 déc. 2026",
            changes: [
                "Chaque personne détectée est montrée avant le doublage, avec un extrait et sa langue.",
                "L’analyse peut être mise en pause. Une langue manquante est proposée au téléchargement.",
                "Les voix trop proches peuvent être réunies pour ne pas couper une même personne.",
                "Menu Debug, réservé au développement : cache, langues, export du journal."
            ]
        ),
        Note(
            version: "0.3.0",
            date: "25 déc. 2026",
            changes: [
                "Les voix sont séparées, et chaque réplique reste dans le temps de la personne qui parle.",
                "L’app est traduite en français, anglais, allemand, espagnol et italien."
            ]
        ),
        Note(
            version: "0.2.0",
            date: "24 déc. 2026",
            changes: [
                "Doublage sur l’iPhone d’une vidéo française vers l’anglais, avec clonage de la voix.",
                "La voix d’origine est coupée sur le résultat.",
                "Parcours raccourci, écrans en français simple."
            ]
        ),
        Note(
            version: "0.1.0",
            date: "24 déc. 2026",
            changes: [
                "Première version iPhone.",
                "Modèles sur l’appareil. FluidAudio est figé en 0.18.8."
            ]
        )
    ]

    static var current: Note { history[0] }
}

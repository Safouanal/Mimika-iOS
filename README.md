# Mimika — app iPhone (Xcode)

C’est le projet iOS. Ce n’est pas une page web.

1. Décompressez cette archive sur le Mac.
2. Ouvrez `Mimika.xcodeproj` avec Xcode 26 ou plus récent.
3. Cible **Mimika** → Signing & Capabilities → choisissez votre équipe. Aucun `DEVELOPMENT_TEAM` n’est rempli, aucun certificat n’est inclus.
4. Schéma **Mimika**, destination iPhone ou simulateur iOS 18 (la transcription longue demande iOS 26).
5. Run.

Ce projet a été écrit sans Xcode. Il n’a pas été compilé, signé, ni lancé sur un iPhone ici. Si Xcode signale un symbole dans `SpeechService.swift`, c’est que le SDK local ne correspond pas à la doc SpeechAnalyzer consultée (décembre 2026). Ne remplacez pas cet échec par une voix inventée.

## Mettre à jour

Xcode verrouille Git, ce qui obligeait à le quitter avant chaque `git pull`. Une fois ce script récupéré :

```bash
cd "$(find "$HOME" -name 'Mimika.xcodeproj' -maxdepth 5 -print -quit | xargs dirname)" && ./pull.sh
```

Xcode peut rester ouvert. Quitte-le une seule fois après le premier passage : il arrête alors de reprendre le verrou. Le contrôle de source d’Xcode est désactivé (Réglages → Source Control) pour cette raison. Le terminal suffit pour récupérer le code.

## Ce que l’app fait

- Import par le sélecteur Photos ou Fichiers, puis copie dans le dossier de l’app. Pas d’accès en lecture à toute la photothèque.
- Langues du plan : français, anglais, allemand, espagnol, italien. L’arabe est indiqué « Bientôt » et n’entre pas dans le traitement.
- Lecture réelle de la durée, de la taille et des pistes avec AVFoundation.
- Transcription via `SpeechAnalyzer` / `SpeechTranscriber` (iOS 26, sur l’appareil) si le modèle système s’installe. Sinon l’étape est ignorée et les langues se saisissent à la main.
- Découpage du texte avec `NLLanguageRecognizer`. Les parts suivent la longueur du texte, pas un calage mesuré sur l’image.
- Traduction par le framework Translation d’Apple (iOS 18) quand la paire est proposée par le système.
- Clonage vocal : PocketTTS (paquet FluidAudio, Apache 2.0) téléchargé sur l’iPhone, voix prise dans l’audio de la vidéo, texte traduit prononcé dans la langue de destination. Pas de voix système à la place. La ressemblance n’a pas été mesurée ici.
- Export : plan JSON, sous-titres WebVTT si un texte existe, copie de la vidéo d’origine. Ce fichier n’est pas un doublage.
- Quota gratuit provisoire : 10 minutes de vidéo source par jour (`Quota.freeDailySourceSeconds`). Rien n’est décompté tant qu’aucune voix n’est produite. StoreKit n’a pas d’identifiant produit : aucun achat n’est proposé, et pas au moment de l’accord, de l’effacement ou du traitement.
- La préparation s’arrête si l’app passe en arrière-plan. L’état est dans Application Support. Pas de mode audio de fond.

## Confidentialité

Le code de l’app n’envoie pas la vidéo, l’audio, le texte ni la voix à un serveur Mimika. Il n’y a pas de SDK d’analyse. Les modèles de parole et de traduction, s’ils manquent, sont téléchargés par le système Apple. Cette lecture du code n’est pas un audit sur iPhone, ni une preuve sur les diagnostics du système.

Les profils vocaux sont des noms saisis par la personne. Aucun échantillon n’est enregistré. On les efface dans Réglages.

## Tests

`MimikaTests/PlanLogicTests.swift` couvre le total des parts, le quota du jour, et le refus du clonage. Ils n’ont pas été exécutés ici.

## Non vérifié

- Compilation, tests, simulateur, appareil réel.
- Langues exactes installables par SpeechAnalyzer et Translation sur un iPhone donné.
- Taille des modèles, durée réelle, mémoire, chauffe, reprise après verrouillage.
- Qualité de la transcription ou de la traduction.
- Signature, App Store, nom de marque (Mimika est déjà utilisé ailleurs).

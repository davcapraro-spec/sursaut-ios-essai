# Sursaut iPad

Application de retouche photo pour iPad (Flutter + plugin Swift + moteur Rust), version d'essai installée sans App Store.
Le dépôt est **public et séparé** : il ne contient aucun code du Sursaut de bureau autre que le moteur copié dans `engine/`.
Sursaut est et reste **gratuit**.

Version courante : voir `pubspec.yaml` (affichée aussi dans l'application).

## Ce que fait l'application

**Développement** (`lib/features/develop`)
- Ouverture d'une photo, y compris les RAW (lecture par LibRaw, couleur RAW, développement RAW).
- Réglages de développement, courbe, HSL, histogramme, recadrage, retouche de taches, masques.
- Annuler / rétablir, historique des recettes, sauvegarde.
- **Looks** (onglet « Looks », 0.35.57) : 18 looks en grille de vignettes faites sur la photo ouverte, filtres par rubrique, favoris (étoile), « Enregistrer mon look » (réglages et courbes, gardés dans `looks.json`), intensité, avant / après. Courbes par canal pour l'étalonnage (Teal et orange, Cinéma). Valeurs à régler à l'œil.
- Masques par IA : sélection au toucher (SAM 2.1), personnes, visage, parties du corps (MediaPipe) ; précision des personnes collées en attente.
- **Supprimer (IA)** : on peint la zone au pinceau, LaMa (Core ML, embarqué dans l'app) la reconstruit ; annulable, gardé dans le fichier de retouche (`ai_patches`). **En cours d'essai sur l'iPad** : le résultat était faux en 0.35.5 (Neural Engine), corrigé en 0.35.7, à re-tester.
- **Variantes de suppression** (0.35.52 à 0.35.58) : variante 1 = LaMa ; « Autre variante » au choix : **rapide** (LaMa de nouveau avec un autre contour et un autre contexte, sans téléchargement) ou **créative** = diffusion Stable Diffusion Inpainting Core ML 6 bits (≈ 958 Mo, téléchargé à la demande, licence CreativeML Open RAIL-M), choix de la matière, marqueurs sur les zones effacées (onglet Supprimer). **Non vérifié sur l'iPad** : teinte et netteté des variantes ; un plantage Metal de la diffusion a été relevé en 0.35.55 (cause non établie).
- **Essai LaMa** et **Essai Vision** (segmentation au toucher d'Apple, iPadOS 27) : boutons de test en haut de Développement, à retirer une fois la suppression validée.

**Capturer** (`lib/features/capture`), mode connecté Sony A7 IV en USB-C
- Réglages lus sur l'appareil : mode d'exposition, ISO, ouverture, vitesse, compensation, balance des blancs, mise au point, entraînement, destination, batterie.
- ISO, ouverture, vitesse et compensation modifiables avec − / +.
- Vue directe de l'appareil, carré de mise au point déplaçable au toucher, cadre bleu en pointillés de la zone permise (règle de la demi-taille de cadre, limites mesurées aux bords, élargie si l'appareil va plus loin), bouton « Mise au point ».
- Déclenchement, réception de la photo, aperçu, ouverture dans Développement.

**Diagnostics** (bouton discret de l'accueil) : bancs d'essai de l'appareil (vue directe, collimateur, réglages).

Statut des informations de l'appareil :
- Vérifié sur l'A7 IV : vue directe, déplacement du carré de mise au point, ISO, ouverture, vitesse, mode d'exposition, batterie, Auto (balance des blancs), vue par vue, destination « iPad + carte ».
- Lu dans la référence Sony, pas encore relevé sur l'appareil : les autres noms de balance des blancs, de mise au point, d'entraînement et de destination, et le décodage de la compensation.

## Organisation du code

| Dossier | Rôle |
|---|---|
| `lib/app` | coque, accueil, thème |
| `lib/features` | écrans : `develop`, `capture`, `diagnostics` |
| `lib/domain` | logique pure sans écran (courbes, masques, recadrage, formats de l'appareil…) |
| `lib/engine` | accès au moteur Rust |
| `lib/common` | outils communs (version…) |
| `packages/pencil_bridge` | plugin iOS en Swift : Apple Pencil, appareil Sony (ImageCaptureCore / PTP), Core ML, TensorFlow Lite |
| `engine` | moteur Rust (`sursaut-core` copié du PC, pont vers l'iPad) |
| `tools` | scripts de compilation (CocoaPods, synchronisation du moteur) |
| `test` | tests Flutter |

Règle des couches (vérifiée par `test/layers_test.dart`) : les dépendances ne vont que vers le bas (app → features → engine / domain / common) ; un écran n'importe jamais un autre écran. L'accueil fournit les passages d'un écran à l'autre.

Pas de dossier `ios/` dans le dépôt : le workflow le fabrique avec `flutter create`, puis remet nos fichiers.

## Compiler pour l'iPad (GitHub Actions)

1. Pousser les modifications sur `main`.
2. Onglet **Actions** > **ios-essai** > **Run workflow**.
3. Le workflow tourne sur le runner **`xcode-27`** (arm64, Xcode 27 ; nécessaire à l'API de segmentation de Vision, iPadOS 27) et enchaîne : tests Rust, moteur Rust pour iOS, Flutter, TensorFlow Lite, modèles SAM 2.1 et LaMa (Core ML, téléchargés, vérifiés par empreinte et compilés), icône, autorisations, analyse, tests Flutter, compilation sans signature, fabrication de l'ipa.
4. **Règle du projet : tout doit être vert**, y compris « Tests Flutter (ne bloque pas) », même si cette étape ne bloque pas techniquement.
5. À la fin, télécharger l'artefact **SursautEssai-ipa** (un zip contenant `SursautEssai-non-signe.ipa`), ou passer par TestFlight (section suivante).
6. Si le workflow échoue : ouvrir le journal de l'étape en rouge et copier les dernières lignes d'erreur.

Le menu **Machine** propose `xcode-27` (normal) et des machines de secours (`macos-26`, `macos-15`, `macos-15-intel`, `macos-26-intel`). Sur une machine sans Xcode 27, le workflow remplace la segmentation Vision par une version vide : l'application compile, mais cette fonction est absente de la compilation.

## Installer sur l'iPad (TestFlight, compte Apple Developer) : méthode actuelle

Depuis le 21/12/2026, l'application passe par **TestFlight** : plus de certificat de 7 jours, plus d'AltServer, mode développeur de l'iPad non requis. L'application est créée dans App Store Connect sous le nom « Sursaut by David », identifiant de lot `com.sursaut.app`.

**Une fois (déjà fait)**
1. Compte Apple Developer payant (99 € par an) ; app créée dans App Store Connect avec l'identifiant `com.sursaut.app` (créé avant dans developer.apple.com > Certificates, Identifiers & Profiles > Identifiers).
2. Clé d'API : App Store Connect > Utilisateurs et accès > Intégrations > API App Store Connect > Clés de l'équipe > « + », accès **Admin** (le rôle « App Manager » ne suffit pas : l'export échoue avec « Cloud signing permission error »). Télécharger le `.p8` (une seule fois).
3. Trois secrets GitHub (Settings > Secrets and variables > Actions > Repository secrets) : `ASC_KEY_ID` (ID de la clé), `ASC_ISSUER_ID` (Issuer ID, le même pour toutes les clés de l'équipe), `ASC_KEY_P8` (contenu entier du `.p8`). Les trois doivent venir de la même clé ; sinon Apple répond 401 (« Communication with Apple failed »). Ne jamais les écrire dans le dépôt, public.
4. Testeur interne : TestFlight > Tests internes > « + » > groupe, ajouter son identifiant Apple et la build.

**À chaque version**
1. Actions > ios-essai > Run workflow > cocher **testflight** > Run workflow. Étapes ajoutées : « TestFlight - archive signée » (signature automatique par la clé d'API, identifiant `com.sursaut.app`, numéro de build = numéro d'exécution GitHub) puis « TestFlight - envoi vers App Store Connect ». Case décochée : comportement habituel (ipa non signé).
2. Attendre le traitement chez Apple (état « Prêt à soumettre » dans l'onglet TestFlight de l'app). Une question sur le chiffrement est posée à la première build.
3. Sur l'iPad : app **TestFlight** installée, connectée au même identifiant Apple ; ouvrir l'e-mail d'invitation **sur l'iPad** > « Afficher dans TestFlight » > Installer. Pas de code à saisir pour un testeur interne. Les builds suivantes arrivent par mise à jour de TestFlight.

**Chiffrement (France comprise)** : l'application n'embarque pas de bibliothèque de chiffrement (aucune dans `engine/Cargo.lock`, aucune dans le code Swift/Dart ; `CryptoKit` sert à vérifier l'empreinte SHA-256 des modèles téléchargés ; HTTPS par `URLSession`). Réponse recommandée au questionnaire : « Aucun des algorithmes mentionnés » (non vérifié : le code interne des bibliothèques d'images et de sélection de fichiers). Si la case « algorithmes standard » était choisie pour la France, Apple exigerait une déclaration française (ANSSI). `ITSAppUsesNonExemptEncryption` n'est pas encore dans l'`Info.plist` ; l'ajouter évite la question à chaque build (à décider).

**Limite** : `xcode-27` n'est pas toujours disponible ; la machine de secours compile sans la segmentation Vision.

## Installer sur l'iPad (AltServer, compte Apple gratuit) : ancienne méthode

À garder seulement en secours. AltServer 1.8.6.0 a échoué sur cette machine avec « Invalid anisette data » (le 18/12/2026, cause non trouvée) ; c'est ce qui a conduit à TestFlight.

L'ipa n'est pas signé : la signature se fait à l'installation avec l'identifiant Apple gratuit, **valable 7 jours**.

1. PC : lancer AltServer en administrateur (icône près de l'horloge). iTunes et iCloud doivent être les versions du site d'Apple, pas celles du Microsoft Store.
2. iPad branché en USB (ou sur le même Wi-Fi, avec la synchronisation Wi-Fi activée dans iTunes), déverrouillé.
3. Décompresser le zip téléchargé pour obtenir le `.ipa`.
4. Clic sur l'icône AltServer > **Sideload .ipa…** > choisir l'iPad puis le fichier `.ipa`, saisir l'identifiant Apple si demandé.
5. Sur l'iPad : Réglages > Général > VPN et gestion de l'appareil > faire confiance à l'identifiant Apple ; mode développeur activé (Réglages > Confidentialité et sécurité).
6. Ouvrir Sursaut et vérifier que la version affichée est celle attendue.

**Renouvellement** : le certificat gratuit expire au bout de 7 jours (dernier en date : 26/11/2026). Avant l'expiration, refaire l'étape 4 avec le même ipa (non vérifié : conservation des données de l'application lors de la réinstallation). Une fois expiré, l'application ne s'ouvre plus tant qu'on ne l'a pas réinstallée.

Pour un détail pas à pas, voir la note du projet « premier essai AltServer ».

## Mode connecté (Sony A7 IV)

1. Appareil réglé en connexion USB de contrôle à distance (intitulé exact à relever dans le menu de l'A7 IV), câble USB-C branché à l'iPad.
2. Dans Sursaut : **Capturer** > connexion. L'écran affiche les réglages, puis l'image directe.
3. Toucher l'image déplace le carré de mise au point sur l'appareil.
4. **Déclencher** : la photo reçue s'affiche en aperçu ; « Ouvrir dans Développement » la charge.

Wi-Fi Direct : pas encore testé (prévu en décembre).

## Limites connues

- **« Supprimer » par IA** (LaMa Core ML, 40 Mo, 512 x 512) : ONNX Runtime a été abandonné (certificat invalide du serveur de téléchargement, 26/11). Mesure du 27/11 en 0.35.5 : chargement 238 s, 4,9 Go de mémoire, image fausse ; calcul désormais sur processeur et carte graphique (0.35.7), à re-tester. `tools/ort_pods.sh` n'est plus utilisé.
- **Vision (segmentation au toucher)** : essai seulement ; demande iPadOS 27 ; le téléchargement du modèle par Apple n'est pas géré ; SAM 2.1 reste en place.
- **LibRaw** : version 0.21.3 embarquée ; la 0.22.x existe (les RAW « Small/Medium » de l'A7 IV pourraient ne pas être lus correctement ; non testé).
- **Masques de personnes** : en attente.
- **Compte gratuit** (ancienne méthode AltServer) : 3 applications au plus, 10 identifiants d'application ; AltStore compte pour une application.
- **Publication publique à l'App Store** : pas encore faite. Reste à fournir : captures d'écran, description, URL de politique de confidentialité, questionnaire « Confidentialité de l'app », classification d'âge, « Conformité de l'app », coordonnées pour l'examen ; renommer le projet « Sursaut Essai » pour l'affichage ; vérifier que la licence du SDK Sony et celles des modèles téléchargés autorisent la distribution (non vérifié).
- Pas de débogage en direct de l'iPad depuis Windows : on contrôle sur l'iPad lui-même.
- Jamais de service de signature tiers (certificats souvent révoqués).

## Sur le PC (facultatif)

Moteur Rust : `cd engine && cargo test --workspace`.
Les tests Flutter se lancent avec `flutter test` ; le workflow les lance de toute façon à chaque compilation.

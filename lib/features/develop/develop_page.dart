import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MissingPluginException, rootBundle;
import 'package:file_picker/file_picker.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:pencil_bridge/pencil_bridge.dart'
    show PhotoBridge, PickedPhoto, VisionBridge, VisionDiffusion, VisionFace, VisionFaces, VisionLama, VisionProgress, VisionMaskResult, VisionParts, VisionSam;
import 'package:share_plus/share_plus.dart';

import '../../engine/engine.dart';
import '../../domain/ai_masks.dart';
import '../../domain/ai_patch.dart';
import '../../domain/brush_snap.dart';
import '../../common/app_version.dart';
import '../../domain/crop_math.dart';
import '../../domain/body_parts.dart';
import '../../domain/sam_mask.dart';
import '../../domain/face_parts.dart';
import '../../domain/curves.dart';
import '../../domain/develop_params.dart';
import '../../domain/histogram.dart';
import '../../domain/lama_prep.dart';
import '../../domain/lens_profiles.dart';
import '../../domain/mask_tools.dart';
import '../../domain/masks.dart';
import '../../domain/shoot_info.dart';
import '../../domain/photo_key.dart';
import '../../domain/looks_store.dart';
import '../../domain/presets.dart';
import '../../domain/recipe_history.dart';
import '../../domain/spots.dart';
import '../../domain/sidecar.dart';
import 'crop_overlay.dart';
import 'curve_editor.dart';
import 'histogram_view.dart';
import 'mask_overlay.dart';
import 'spot_overlay.dart';

/// Écran Développement : aperçu rendu par le moteur Rust, curseurs, recadrage,
/// annuler/rétablir, sauvegarde `.sursaut.json`, ouverture (Photos, Fichiers) et export.
///
/// La photo est ramenée à 2 752 px de grand côté (taille d'aperçu de l'iPad Pro 13").
/// L'écran ne calcule aucune image : il demande le rendu au moteur. Les règles
/// (réglages, historique, fichier de retouche, calcul du cadre) sont dans `domain/`.
class DevelopPage extends StatefulWidget {
  const DevelopPage({super.key, this.openPath});

  /// Photo à ouvrir dès l'arrivée (par exemple celle qui vient d'être reçue de l'appareil).
  final String? openPath;

  @override
  State<DevelopPage> createState() => _DevelopPageState();
}

/// Compression JPEG dans un fil séparé. Fonction autonome : elle ne reçoit que les
/// pixels, pour que le fil n'emporte pas l'écran ni le moteur (non copiables).
Future<Uint8List> _encodeJpeg(Uint8List rgba, int w, int h) {
  return Isolate.run(() {
    final img.Image im = img.Image.fromBytes(
        width: w,
        height: h,
        bytes: Uint8List.fromList(rgba).buffer,
        numChannels: 4,
        order: img.ChannelOrder.rgba);
    return Uint8List.fromList(img.encodeJpg(im, quality: 92));
  });
}

/// Copie de morceaux de la photo dans un fil séparé. Fonction autonome (comme [_encodeJpeg]) : le fil ne reçoit que les pixels,
/// jamais l'écran, que Dart ne peut pas lui envoyer.
/// Texte de la diffusion pour les variantes de Supprimer (matière « Auto » de l'essai) et éléments à éviter.
const String _kDiffPrompt = 'plain continuous surface, same material, texture and lighting as the surroundings, soft shadows';
/// Matières proposées pour les variantes (texte donné à la diffusion ; LaMa, la variante 1, n'utilise pas de texte).
const Map<String, String> _kMaterials = <String, String>{
  'Auto': _kDiffPrompt,
  'Tissu': 'fabric, soft folds, same texture and lighting as the surroundings, soft shadows',
  'Peau': 'bare skin, smooth natural skin texture, same lighting as the surroundings',
  'Herbe': 'grass, natural lawn texture, same lighting as the surroundings',
  'Feuillage': 'foliage, natural leaves and branches, same colors and lighting as the surroundings',
  'Ciel': 'sky, smooth natural gradient, same colors as the surroundings',
  'Mur': 'plain wall, smooth paint, same lighting as the surroundings',
  'Sol': 'floor, ground, same material and lighting as the surroundings',
  'Bois': 'wood, natural wood grain, same lighting as the surroundings',
  'Sable': 'sand, fine natural sand texture, same lighting as the surroundings',
  'Eau': 'water surface, gentle ripples, same colors as the surroundings',
};
const String _kDiffNegative = 'person, people, face, text, watermark, blurry, object, logo, cup, feather, bowl, toy, sofa, couch, pillow, cushion, bright light';

Future<Uint8List?> _exemplarInIsolate(Uint8List crop, Uint8List mask, int side, int seed) {
  final Uint8List c = Uint8List.fromList(crop);
  final Uint8List m = Uint8List.fromList(mask);
  return Isolate.run(() => exemplarFill(c, m, side: side, seed: seed));
}

class _DevelopPageState extends State<DevelopPage> {
  late final EngineInfo _info;
  PhotoEngine? _photo;
  String? _error;

  Uint8List? _srcRgba;
  int _w = 0, _h = 0;
  ui.Image? _shown;
  bool _before = false;
  bool _split = false; // « Partagé » : photo d'origine à gauche, retouchée à droite, séparées par un curseur
  double _splitX = 0.5; // position du curseur (fraction de la largeur de la photo)
  ui.Image? _beforeImg; // photo d'origine pour le mode partagé
  Uint8List? _beforeFor; // pixels d'origine dont _beforeImg est tirée
  String _name = '';

  /// RAW ouvert (étape 3c) : gardé pour développer à pleine taille à l'export.
  RawFile? _raw;
  int _rawToken = 0;
  String _loading = '';

  final Map<String, double> _values = <String, double>{
    for (final DevelopParam p in kDevelopParams) p.key: 0,
    for (final DevelopParam p in kHslParams) p.key: 0,
    for (final DevelopParam p in kDetailParams) p.key: defaultOf(p.key),
    for (final DevelopParam p in kLensParams) p.key: defaultOf(p.key),
    kBwKey: 0,
    for (final DevelopParam p in kBwParams) p.key: 0,
    ...kCropDefaults,
  };

  /// Courbes de tonalité non neutres, par canal ('rvb', 'red', 'green', 'blue').
  Map<String, CurvePoints> _curves = <String, CurvePoints>{};
  String _tool = 'basic'; // basic | curve | color | presets | detail | lens | masks | spots

  /// Préréglage appliqué en ce moment (pour le curseur d'intensité), état de départ gardé pour revenir en arrière, intensité 0 à 1.
  String? _presetId;
  Map<String, double>? _presetBase;
  Map<String, CurvePoints> _presetBaseCurves = <String, CurvePoints>{};
  double _presetAmount = 1;
  // Looks : favoris, looks de l'utilisateur, filtre, vignettes faites sur la photo ouverte.
  Set<String> _favLooks = <String>{};
  List<DevelopPreset> _userLooks = <DevelopPreset>[];
  String _lookFilter = 'Tous';
  final Map<String, ui.Image> _lookThumbs = <String, ui.Image>{};
  Uint8List? _thumbSrc;
  bool _thumbBusy = false;

  /// Objectif lu dans le RAW (nom, focale, ouverture) et profil trouvé dans la base, s'il existe.
  String? _lensName;
  double? _lensFocal;
  double? _lensAperture;
  Map<String, dynamic>? _lensCandidate;
  Map<String, dynamic>? _lensDb;

  /// Informations de prise de vue du RAW ouvert (vide pour une image ordinaire).
  List<String> _shoot = const <String>[];
  num? _iso;
  String _curveChannel = 'rvb';
  String _hslKind = 'sat';

  /// Retouches de taches (onglet « Supprimer ») et réglages de la prochaine retouche.
  List<Spot> _spots = <Spot>[];
  int _spotSel = -1;
  bool _spotBrush = false;
  String _spotMode = 'heal';
  double _spotSize = 20; // 1..200 ; rayon = valeur × 0,0005 du grand côté
  double _spotFeather = 50;
  double _spotOpacity = 100;
  bool _spotSnap = true;
  List<Map<String, dynamic>>? _dust;
  bool _dustBusy = false;
  bool _dustShow = true;
  double _dustSens = 85;

  /// Masques locaux de la recette ; l'onglet « Supprimer » y ajoute les corrections d'yeux rouges.
  List<MaskMap> _masks = <MaskMap>[];
  bool _eyesBusy = false;
  String _eyesMsg = '';
  double _eyesStrength = 100;

  /// Onglet « Masques » : masque choisi (indice dans `_masks`), type en cours de tracé, zone teintée sur la photo.
  int _maskSel = -1;
  int _compSel = 0; // composante choisie du masque choisi
  String? _maskDraw;
  bool _maskAttach = false; // le tracé en cours s'ajoute au masque choisi au lieu d'en créer un
  bool _aiBusy = false; // un détourage (Vision) est en cours
  String? _brushTool; // pinceau actif : 'paint' (peindre), 'erase' (gommer) ou null (déplacer les poignées)
  double _brushR = kBrushDefaultR; // taille du pinceau pour un nouveau masque ou une nouvelle composante
  bool _maskPickNew = false; // la pipette sert à créer un nouveau masque de couleur (rien n'existe avant le toucher)
  bool _maskPick = false; // pipette : le prochain toucher sur la photo choisit la couleur
  List<VisionFace> _faces = <VisionFace>[]; // personnes repérées = un visage chacune (pastilles du panneau Masques)
  List<ui.Image> _faceImgs = <ui.Image>[];
  Uint8List? _facesFor; // la photo pour laquelle on les a cherchés
  bool _samOn = false; // sélection au toucher (SAM 2.1) : chaque toucher sur la photo ajoute un point
  bool _samAdd = true; // le prochain point est « dans l'objet » (sinon « en dehors »)
  List<List<double>> _samPts = <List<double>>[]; // points [x, y, 1 ou 0] (fractions de la photo)
  int _samMask = -1; // numéro du masque en cours de construction
  int _samEpoch = 0; // change quand la sélection au toucher est quittée : un calcul SAM en cours est alors abandonné
  List<double>? _samCrop; // zone [x0, y0, x1, y1] (fractions) que SAM relit en gros plan (« Affiner les bords »), sinon null
  Uint8List? _samPlaneLast; // dernier plan de la sélection (pour trouver la zone à relire)
  int _samPlaneW = 0, _samPlaneH = 0;
  Set<int> _selFaces = <int>{}; // personnes cochées (indices dans `_faces`)
  Set<String> _selParts = <String>{}; // parties cochées : person | skin | eyes | … | hair | clothes | bodyskin
  bool _maskCardOpen = true; // carte « Masque » sur la photo : dépliée ou réduite à une pastille
  bool _maskCreateOpen = false; // fenêtre « Créer un masque » ouverte
  final Set<String> _opened = <String>{}; // catégories de réglages dépliées (repliées par défaut) : « b:… » Basique, « m:… » Masques, « d:… » Détail
  bool? _maskShapeOpen; // section « Forme du masque » : ouverte ou fermée à la main (null = automatique)
  bool _maskZone = false; // « Voir la zone du masque » : la photo montre la zone en rouge, sans les réglages
  String _newOp = 'add'; // comment la prochaine composante se combine : add | subtract | intersect

  bool _cropMode = false;
  double? _aspect; // largeur/hauteur imposée ; null = cadre libre

  late RecipeHistory _history = RecipeHistory(<String, double>{});
  SidecarData _sidecar = SidecarData(<String, double>{}, <String, dynamic>{});
  String _saveInfo = '';
  String _key = '';

  bool _busy = false;
  bool _dirty = false;
  int _renderMs = -1;

  /// Histogramme de l'image affichée (petit encart sur la photo) ; choix mémorisés dans preferences.json.
  Histogram? _hist;
  bool _histVisible = true;
  bool _infoVisible = false; // bulle d'informations (appareil, réglages de prise de vue, fichier) sur la photo
  bool _histLum = false;
  int _imageMs = -1;

  @override
  void initState() {
    super.initState();
    _info = EngineInfo.probe();
    _loadPrefs();
    _loadLooks();
    final String? first = widget.openPath;
    if (first != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        try {
          await _openPicked(first, first.split('/').last);
        } catch (e) {
          if (mounted) setState(() => _loading = '');
          _say('Ouverture impossible : $e');
        }
      });
    }
  }

  Future<File> _prefsFile() async {
    final Directory base = await getApplicationDocumentsDirectory();
    return File('${base.path}/preferences.json');
  }

  Future<void> _loadPrefs() async {
    try {
      final File f = await _prefsFile();
      if (!await f.exists()) return;
      final Object? j = jsonDecode(await f.readAsString());
      if (j is Map<String, dynamic> && mounted) {
        setState(() {
          _histVisible = j['histogram_visible'] != false;
          _histLum = j['histogram_mode'] == 'lum';
          _infoVisible = j['info_visible'] == true;
        });
        if (_histVisible) _refresh();
      }
    } catch (_) {}
  }

  Future<void> _savePrefs() async {
    try {
      final File f = await _prefsFile();
      await f.writeAsString(jsonEncode(<String, dynamic>{
        'histogram_visible': _histVisible,
        'histogram_mode': _histLum ? 'lum' : 'rgb',
        'info_visible': _infoVisible,
      }));
    } catch (_) {}
  }

  void _setHistVisible(bool v) {
    setState(() {
      _histVisible = v;
      if (!v) _hist = null;
    });
    _savePrefs();
    if (v) _refresh();
  }

  void _setHistMode(bool lum) {
    setState(() => _histLum = lum);
    _savePrefs();
  }

  Future<void> _useRgba(Uint8List rgba, int w, int h, String name) async {
    _photo?.close();
    _photo = null;
    _error = null;
    if (_info.version != null) {
      try {
        _photo = PhotoEngine.open(rgba, w, h);
      } catch (e) {
        _error = e.toString();
      }
    }
    _key = photoKey(rgba, w, h);
    final SidecarData read = await _readSidecar(_key);
    final (Map<String, CurvePoints> loadedCurves, Map<String, dynamic> rest0) = splitCurves(read.extra);
    final (List<Spot> loadedSpots, Map<String, dynamic> rest1) = splitSpots(rest0);
    final (List<MaskMap> loadedMasks, Map<String, dynamic> rest2) = splitMasks(rest1);
    final (List<AiPatch> loadedPatches, Map<String, dynamic> rest) = splitAiPatches(rest2);
    final SidecarData loaded = SidecarData(read.values, rest);
    setState(() {
      _curves = loadedCurves;
      _spots = loadedSpots;
      _masks = loadedMasks;
      _patches = loadedPatches;
      _rmExit();
      _eyesMsg = '';
      _syncEyesStrength();
      _spotSel = -1;
      _samLeave();
      _maskSel = -1;
      _compSel = 0;
      _maskDraw = null;
      _maskAttach = false;
      _maskPick = false;
      _brushTool = null;
      _dust = null;
      _srcRgba = rgba;
      _w = w;
      _h = h;
      _name = name;
      _sidecar = loaded;
      for (final String k in _values.keys.toList()) {
        _values[k] = loaded.values[k] ?? defaultOf(k);
      }
      _cropMode = false;
      _aspect = null;
      _history = RecipeHistory(_values, curves: _curves, spots: _spots, masks: _masks, patches: _patches);
      _saveInfo = loaded.values.isNotEmpty || loaded.extra.isNotEmpty || loadedCurves.isNotEmpty || loadedSpots.isNotEmpty || loadedMasks.isNotEmpty || loadedPatches.isNotEmpty
          ? 'Réglages retrouvés'
          : '';
    });
    if (_patches.isNotEmpty) {
      await _reopenPhoto();
    } else {
      await _refresh();
    }
  }

  Iterable<String> get _keys => _values.keys;

  Future<File> _sidecarFile(String name) async {
    final Directory base = await getApplicationDocumentsDirectory();
    final Directory dir = Directory('${base.path}/reglages');
    if (!await dir.exists()) await dir.create(recursive: true);
    final String safe = name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return File('${dir.path}/$safe.sursaut.json');
  }

  Future<SidecarData> _readSidecar(String name) async {
    try {
      final File f = await _sidecarFile(name);
      if (await f.exists()) {
        final SidecarData? d = SidecarData.parse(await f.readAsString(), _keys);
        if (d != null) return d;
      }
    } catch (_) {}
    return SidecarData(<String, double>{}, <String, dynamic>{});
  }

  Future<void> _writeSidecar() async {
    if (_srcRgba == null) return;
    try {
      final File f = await _sidecarFile(_key);
      final SidecarData out =
          SidecarData(_sidecar.values, <String, dynamic>{
        ..._sidecar.extra,
        ...curvesToJson(_curves),
        if (_spots.isNotEmpty) 'spots': _spots,
        if (_masks.isNotEmpty) 'masks': _masks,
        if (_patches.isNotEmpty) kAiPatchKey: _patches,
      });
      await f.writeAsString(out.encode(_values, _keys, defaults: kParamDefaults));
      if (mounted) setState(() => _saveInfo = 'Réglages enregistrés');
    } catch (e) {
      if (mounted) setState(() => _saveInfo = 'Enregistrement impossible : $e');
    }
  }

  /// Valide l'état actuel : une étape d'annulation + sauvegarde du fichier.
  void _commit() {
    _history.commit(_values, curves: _curves, spots: _spots, masks: _masks, patches: _patches);
    _writeSidecar();
    setState(() {});
  }

  void _applyHistory(Map<String, double>? v) {
    if (v == null) return;
    _presetId = null;
    final List<AiPatch> before = _patches;
    final bool hadPending = _rmPending != null;
    setState(() {
      _patches = _history.currentPatches;
      _rmPending = null;
      _rmShowBefore = false;
      _rmPlane = null;
      _rmProtect = null;
      _rmProtectDone = null;
      _samProtect = false;
      _rmHas = false;
      _samPts = <List<double>>[];
      _curves = _history.currentCurves;
      _spots = _history.currentSpots;
      _masks = _history.currentMasks;
      _syncEyesStrength();
      _spotSel = -1;
      _samLeave();
      _maskSel = -1;
      _compSel = 0;
      _maskDraw = null;
      _maskAttach = false;
      _maskPick = false;
      _brushTool = null;
      for (final String k in _values.keys.toList()) {
        _values[k] = v[k] ?? defaultOf(k);
      }
      _before = false;
    });
    unawaited(_rmMakeArea());
    _writeSidecar();
    if (hadPending || !aiPatchesEqual(before, _patches)) {
      unawaited(_reopenPhoto());
    } else {
      _refresh();
    }
  }

  /// « Depuis Photos » : le sélecteur de Photos, avec le fichier d'origine (compressionQuality 0 : ni
  /// conversion ni réduction). Un RAW arrive donc tel quel et passe par LibRaw.
  Future<void> _choose() async {
    try {
      // Fichier d'origine de Photos (un RAW reste un RAW) ; le sélecteur habituel le convertirait en JPEG réduit.
      PickedPhoto? picked;
      try {
        picked = await PhotoBridge.pickOriginal();
      } on MissingPluginException {
        final FilePickerResult? res = await FilePicker.platform.pickFiles(type: FileType.media, compressionQuality: 0);
        final PlatformFile? f = res == null || res.files.isEmpty ? null : res.files.first;
        if (f?.path != null) picked = PickedPhoto(f!.path!, f.name, false);
      }
      if (picked == null) return;
      await _openPicked(picked.path, picked.name);
    } catch (e) {
      if (mounted) setState(() => _loading = '');
      _say('Ouverture impossible : $e\nPour un RAW, utilisez « Depuis Fichiers ».');
    }
  }

  /// RAW (d'après l'extension, ou l'en-tête TIFF que partagent ARW, DNG, CR2, NEF...) ou image ordinaire.
  Future<void> _openPicked(String path, String name) async {
    final bool byName = _isRaw(name);
    if (byName || await _looksLikeTiff(path)) {
      try {
        await _openRaw(path, name);
        return;
      } catch (_) {
        if (byName) rethrow;
        if (mounted) setState(() => _loading = ''); // simple TIFF : on l'ouvre comme une image
      }
    }
    await _openBytes(await File(path).readAsBytes(), name);
  }

  Future<bool> _looksLikeTiff(String path) async {
    try {
      final RandomAccessFile raf = await File(path).open();
      try {
        final Uint8List b = await raf.read(4);
        return b.length == 4 &&
            ((b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A && b[3] == 0) ||
                (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0 && b[3] == 0x2A));
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  static const Set<String> _rawExt = <String>{
    'arw', 'sr2', 'srf', 'dng', 'cr2', 'cr3', 'crw', 'nef', 'nrw', 'raf', 'orf', 'rw2', 'pef', 'srw', '3fr', 'iiq',
  };

  static bool _isRaw(String name) {
    final int i = name.lastIndexOf('.');
    return i >= 0 && _rawExt.contains(name.substring(i + 1).toLowerCase());
  }

  /// Ferme le RAW ouvert (et annule un développement en attente).
  void _dropRaw() {
    _shoot = const <String>[];
    _iso = null;
    _lensName = null;
    _lensFocal = null;
    _lensAperture = null;
    _lensCandidate = null;
    _rawToken++;
    _raw?.close();
    _raw = null;
    _loading = '';
  }

  /// Ouvre une photo depuis l'app Fichiers (iCloud Drive, clé USB, dossier de l'app...) :
  /// image ordinaire ou RAW (Sony ARW, DNG, Canon, Nikon...).
  Future<void> _chooseFile() async {
    final FilePickerResult? res = await FilePicker.platform.pickFiles(type: FileType.any);
    final String? path = res?.files.single.path;
    if (path == null) return;
    final String name = res!.files.single.name;
    try {
      await _openPicked(path, name);
    } catch (e) {
      if (mounted) setState(() => _loading = '');
      _say('Ouverture impossible : $e');
    }
  }

  /// Ouvre un RAW : aperçu rapide (demi-taille, quelques centaines de ms) puis développement
  /// complet (démosaïquage DHT) qui remplace l'aperçu. Les réglages faits entre-temps sont gardés.
  /// Couleur : rendu « Comme le JPEG de l'appareil » (identique au PC, mesuré à l'étape 3b).
  Future<void> _openRaw(String path, String name) async {
    _dropRaw();
    final int token = _rawToken;
    setState(() => _loading = 'Lecture du RAW…');
    final RawFile raw = RawFile.open(path);
    final RenderResult quick;
    try {
      quick = await raw.develop(half: true, maxSide: 2752, look: 2);
    } catch (_) {
      raw.close();
      rethrow;
    }
    if (!mounted || token != _rawToken) {
      raw.close();
      return;
    }
    _raw = raw;
    await _detectLens(raw);
    await _useRgba(quick.rgba, quick.width, quick.height, name);
    if (!mounted || token != _rawToken) return;
    setState(() => _loading = 'Développement complet en cours…');
    final RenderResult full = await raw.develop(half: false, maxSide: 2752, look: 2);
    if (!mounted || token != _rawToken) return;
    _photo?.close();
    _photo = PhotoEngine.open(_withPatches(full.rgba, full.width, full.height), full.width, full.height);
    setState(() {
      _srcRgba = full.rgba;
      _w = full.width;
      _h = full.height;
      _loading = '';
    });
    await _refresh();
  }

  /// Lit l'objectif dans le RAW et cherche son profil dans la base Lensfun embarquée.
  Future<void> _detectLens(RawFile raw) async {
    String? lens;
    double? focal, aperture;
    try {
      final Map<String, dynamic> i = raw.info();
      _shoot = shootLines(i);
      _iso = i['iso'] is num ? i['iso'] as num : null;
      lens = (i['lens'] as String?)?.trim();
      focal = (i['focal_len'] as num?)?.toDouble();
      aperture = (i['aperture'] as num?)?.toDouble();
    } catch (_) {}
    Map<String, dynamic>? candidate;
    try {
      _lensDb ??= jsonDecode(await rootBundle.loadString('assets/lens_profiles.json')) as Map<String, dynamic>;
      candidate = lensProfileFor(_lensDb!, lens, focal, aperture);
    } catch (_) {}
    _lensName = (lens == null || lens.isEmpty) ? null : lens;
    _lensFocal = focal;
    _lensAperture = aperture;
    _lensCandidate = candidate;
  }


  // -- Supprimer (IA) : l'objet touché est remplacé par un fond reconstruit par LaMa (rustine posée sur la photo avant les réglages) ------
  List<AiPatch> _patches = <AiPatch>[]; // rustines gardées (enregistrées avec la photo, annulables)
  bool _removeAi = false; // onglet Supprimer : mode « Objet (IA) »
  bool _rmBusy = false;
  AiPatch? _rmPending; // résultat calculé, pas encore gardé
  final List<AiPatch> _rmVariants = <AiPatch>[]; // variantes du résultat en cours : 1 = LaMa, puis une par « Autre variante » (diffusion)
  int _rmVarIdx = 0;
  bool _rmVarBusy = false;
  int _rmSeed = 1;
  String _rmVarKind = 'lama'; // type des prochaines variantes : 'lama' (rapide) ou 'diff' (créative)
  int _rmLamaN = 1; // variantes LaMa déjà faites (la variante 1 en est une)
  String _rmMaterial = 'Auto'; // matière des prochaines variantes (clé de _kMaterials)
  final Set<String> _rmHidden = <String>{}; // suppressions gardées masquées à l'aperçu (symbole touché), seulement dans l'onglet Supprimer
  bool _rmShowBefore = false;
  Uint8List? _rmPlane; // zone touchée (plan 255 = zone)
  Uint8List? _rmProtect; // objets à GARDER (même taille que la zone ; 255 = protégé) : jamais effacés, même s'ils touchent la zone
  Uint8List? _rmProtectDone; // protections déjà validées : le toucher en cours s'y ajoute
  bool _samProtect = false; // les touchers de SAM désignent un objet à garder, pas à retirer
  List<List<double>> _rmZonePts = <List<double>>[]; // points de la zone à retirer, mis de côté pendant qu'on protège
  int _rmPw = 0, _rmPh = 0;
  ui.Image? _rmArea; // la zone en rouge transparent, sur la photo
  int _rmMargin = 0; // marge ajoutée autour de la zone (0 à 4 crans)
  String _rmTool = 'brush'; // 'brush' : on peint la zone au doigt ou à l'Apple Pencil ; 'tap' : un toucher choisit l'objet (SAM 2.1)
  bool _rmErase = false; // le pinceau gomme
  bool _rmHas = false; // la zone contient quelque chose
  double _rmBrushR = 0.02; // rayon du pinceau, fraction du grand côté
  bool _rmSnap = false; // « Accrocher aux bords » : le trait ne garde que ce qui ressemble à la couleur sous son centre
  String _rmInfo = '';

  /// Photo montrée : l'original avec les rustines gardées (et le résultat en attente, sauf en « Avant »).
  Future<void> _reopenPhoto() async {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || _info.version == null) return;
    final List<AiPatch> list = <AiPatch>[
      for (final AiPatch p in _patches)
        if (!_rmHidden.contains('${p['id']}')) p,
      if (_rmPending != null && !_rmShowBefore) _rmPending!,
    ];
    final Uint8List shown = applyAiPatches(rgba, _w, _h, list);
    while (_busy) {
      await Future<void>.delayed(const Duration(milliseconds: 30)); // un rendu utilise encore l'ancien moteur
    }
    if (!mounted) return;
    _photo?.close();
    _photo = null;
    try {
      _photo = PhotoEngine.open(shown, _w, _h);
    } catch (e) {
      _error = e.toString();
    }
    await _refresh();
  }

  Future<void> _rmMakeArea() async {
    final Uint8List? plane = _rmPlane;
    final ui.Image? old = _rmArea;
    if (plane == null) {
      _rmArea = null;
      old?.dispose();
      return;
    }
    final Uint8List px = Uint8List(_rmPw * _rmPh * 4);
    for (int i = 0; i < _rmPw * _rmPh; i++) {
      if (plane[i] > 127) {
        px[i * 4] = 255;
        px[i * 4 + 1] = 40;
        px[i * 4 + 2] = 40;
        px[i * 4 + 3] = 120;
      }
    }
    final Uint8List? keep = _rmProtect;
    if (keep != null && keep.length == plane.length) {
      for (int i = 0; i < keep.length; i++) {
        if (keep[i] > 127) {
          px[i * 4] = 40;
          px[i * 4 + 1] = 200;
          px[i * 4 + 2] = 90;
          px[i * 4 + 3] = 140;
        }
      }
    }
    final Completer<ui.Image> c = Completer<ui.Image>();
    ui.decodeImageFromPixels(px, _rmPw, _rmPh, ui.PixelFormat.rgba8888, c.complete);
    final ui.Image img = await c.future;
    if (!mounted) {
      img.dispose();
      return;
    }
    setState(() => _rmArea = img);
    old?.dispose();
  }

  /// Entre dans le mode « Objet (IA) » : on peint la zone à retirer (comme « Suppression générative » de Lightroom).
  Future<void> _rmEnter() async {
    if (_srcRgba == null) return;
    setState(() {
      _removeAi = true;
      _rmTool = 'brush';
      _rmErase = false;
      _rmPending = null;
      _rmShowBefore = false;
      _rmPlane = null;
      _rmProtect = null;
      _rmProtectDone = null;
      _samProtect = false;
      _rmHas = false;
      _rmInfo = '';
    });
  }

  /// Plan de la zone (2048 px sur le grand côté), créé au premier trait.
  void _rmAlloc() {
    if (_rmPlane != null) return;
    final bool wide = _w >= _h;
    _rmPw = wide ? 2048 : math.max(64, (2048 * _w / _h).round());
    _rmPh = wide ? math.max(64, (2048 * _h / _w).round()) : 2048;
    _rmPlane = Uint8List(_rmPw * _rmPh);
  }

  /// Un trait du pinceau (points en fractions de la photo) : peint ou gomme la zone, avec un disque tous les demi-rayons.
  Future<void> _rmStroke(List<List<double>> pts) async {
    if (pts.isEmpty || _rmBusy) return;
    if (_rmPending != null) {
      if (_rmErase) {
        // Gomme : on retouche la zone du résultat en attente, qui est donc recalculée.
        setState(() {
          _rmPending = null;
          _rmShowBefore = false;
        });
        unawaited(_reopenPhoto());
      } else {
        // Nouvelle zone peinte : le résultat en attente est gardé comme une suppression à part, la nouvelle zone est indépendante.
        _rmKeep();
      }
    }
    _rmAlloc();
    final Uint8List plane = _rmPlane!;
    final double rad = math.max(1.5, _rmBrushR * math.max(_rmPw, _rmPh));
    final int v = _rmErase ? 0 : 255;
    final bool snap = _rmSnap && !_rmErase && _srcRgba != null;
    final Uint8List? before = snap ? Uint8List.fromList(plane) : null;
    final Uint8List? st = snap ? Uint8List(plane.length) : null;
    final Uint8List? core = snap ? Uint8List(plane.length) : null;
    final double cr = rad * 0.4;
    void stamp(double fx, double fy) {
      final double cx = fx * _rmPw, cy = fy * _rmPh;
      final int x0 = math.max(0, (cx - rad).floor()), x1 = math.min(_rmPw - 1, (cx + rad).ceil());
      final int y0 = math.max(0, (cy - rad).floor()), y1 = math.min(_rmPh - 1, (cy + rad).ceil());
      for (int y = y0; y <= y1; y++) {
        for (int x = x0; x <= x1; x++) {
          final double dx = x + 0.5 - cx, dy = y + 0.5 - cy;
          final double d2 = dx * dx + dy * dy;
          if (d2 <= rad * rad) {
            plane[y * _rmPw + x] = v;
            if (st != null) {
              st[y * _rmPw + x] = 255;
              if (d2 <= cr * cr) core![y * _rmPw + x] = 255;
            }
          }
        }
      }
    }
    List<double> prev = pts.first;
    stamp(prev[0], prev[1]);
    for (int i = 1; i < pts.length; i++) {
      final List<double> q = pts[i];
      final double dx = (q[0] - prev[0]) * _rmPw, dy = (q[1] - prev[1]) * _rmPh;
      final int n = math.max(1, (math.sqrt(dx * dx + dy * dy) / (rad * 0.5)).ceil());
      for (int k = 1; k <= n; k++) {
        stamp(prev[0] + (q[0] - prev[0]) * k / n, prev[1] + (q[1] - prev[1]) * k / n);
      }
      prev = q;
    }
    if (snap) {
      final Uint8List ok = snapStroke(rgba: _srcRgba!, w: _w, h: _h, pw: _rmPw, ph: _rmPh, stroke: st!, core: core!);
      for (int i = 0; i < plane.length; i++) {
        if (st[i] > 127 && ok[i] == 0) plane[i] = before![i];
      }
    }
    int covered = 0;
    for (final int b in plane) {
      if (b > 127) covered++;
    }
    setState(() {
      _rmHas = covered > 0;
      _rmInfo = covered > 0 ? 'Zone : ${(covered * 100 / plane.length).toStringAsFixed(1)} % de l\'image.' : '';
    });
    await _rmMakeArea();
  }

  /// Choix du mode : pinceau, ou toucher (SAM 2.1 analyse la photo la première fois).
  Future<void> _rmSetTool(String t) async {
    if (t == _rmTool) return;
    setState(() {
      _rmTool = t;
      _rmErase = false;
      _rmPlane = null;
      _rmProtect = null;
      _rmProtectDone = null;
      _samProtect = false;
      _rmHas = false;
      _rmInfo = '';
      _rmPending = null;
      _rmShowBefore = false;
      _samPts = <List<double>>[];
      _samPlaneLast = null;
    });
    unawaited(_rmMakeArea());
    unawaited(_reopenPhoto());
    if (t == 'tap' && !_samOn) await _samStart();
  }

  /// Quitte le mode (à appeler dans un setState) : sélection, zone et résultat en attente sont abandonnés.
  void _rmExit() {
    _removeAi = false;
    _rmPlane = null;
    _rmProtect = null;
    _rmProtectDone = null;
    _samProtect = false;
    _rmHas = false;
    _rmTool = 'brush';
    _rmErase = false;
    _rmPending = null;
    _rmShowBefore = false;
    _rmInfo = '';
    _rmMargin = 0;
    _rmArea?.dispose();
    _rmArea = null;
    if (_rmHidden.isNotEmpty) {
      _rmHidden.clear(); // hors de l'onglet Supprimer, toutes les suppressions gardées sont de nouveau visibles
      Future<void>.microtask(() => unawaited(_reopenPhoto()));
    }
    _samLeave();
  }

  /// Toucher le symbole d'une suppression gardée : la masque ou la montre à l'aperçu (n'efface rien et ne change pas l'export).
  Future<void> _rmToggleMarker(String id) async {
    if (_rmBusy || _rmVarBusy || _aiBusy) return;
    setState(() {
      if (!_rmHidden.remove(id)) _rmHidden.add(id);
    });
    await _reopenPhoto();
  }

  Future<void> _rmLeave() async {
    final bool hadPending = _rmPending != null;
    setState(_rmExit);
    if (hadPending) await _reopenPhoto();
  }

  /// Pendant une opération longue du pont : affiche dans [_rmInfo] l'avancement (téléchargement, étape) et le temps écoulé.
  Timer _startRmTicker(String label) {
    final Stopwatch sw = Stopwatch()..start();
    return Timer.periodic(const Duration(milliseconds: 600), (Timer _) async {
      final VisionProgress p = await VisionBridge.progress();
      if (!mounted) return;
      setState(() => _rmInfo = '${p.text.isNotEmpty ? p.text : label} · ${sw.elapsed.inSeconds} s');
    });
  }

  Future<void> _rmRun() async {
    final Uint8List? rgba = _srcRgba;
    final Uint8List? plane = _rmPlane;
    if (rgba == null || plane == null || !_rmHas || _rmBusy || _w == 0 || _h == 0) {
      if (plane == null || !_rmHas) _say('Peignez d\'abord ce qu\'il faut retirer.');
      return;
    }
    setState(() => _rmBusy = true);
    final Timer tick = _startRmTicker('LaMa reconstruit le fond…');
    try {
      if (!await VisionBridge.lamaBigPresent()) {
        _say('Téléchargement de LaMa (≈ 217 Mo, de préférence en Wi-Fi)… patientez, ne quittez pas l\'application.');
        final String? e = await VisionBridge.lamaBigDownload();
        if (e != null) {
          _say(e);
          return;
        }
      }
      final AiWindow? win = aiWindow(plane, _rmPw, _rmPh, _w, _h);
      if (win == null) {
        _say('Peignez d\'abord ce qu\'il faut retirer.');
        return;
      }
      _say('LaMa reconstruit le fond…');
      const int n = kLamaBigSide;
      // La reconstruction part de la photo avec les suppressions déjà gardées : elles s'enchaînent sans se mélanger.
      final Uint8List base = _withPatches(rgba, _w, _h);
      final Uint8List crop = lamaCrop(base, _w, _h, win.x0, win.y0, win.side, outSide: n);
      Uint8List mask = growMask(aiWindowMask(plane, _rmPw, _rmPh, _w, _h, win, side: n), 3, side: n);
      final Uint8List? keep = _rmProtect;
      if (keep != null && keep.length == _rmPw * _rmPh) {
        // Les objets protégés sortent de la zone (après l'agrandissement du bord) : LaMa les voit comme du décor à conserver.
        mask = subtractProtected(mask, growMask(aiWindowMask(keep, _rmPw, _rmPh, _w, _h, win, side: n), 2, side: n)); // +2 px de marge : le masque de SAM est précis à 256 px seulement
        if (!mask.any((int v) => v > 127)) {
          _say('Il ne reste rien à retirer : la zone est entièrement protégée.');
          return;
        }
      }
      final VisionLama r = await VisionBridge.lamaBigFill(crop, mask, units: 'cpuOnly');
      if (!mounted) return;
      final Uint8List? filled = r.rgba;
      if (r.error != null || filled == null) {
        _say(r.error ?? 'LaMa n\'a rien rendu.');
        return;
      }
      // Luminosité et contraste de la photo autour, puis recollage de la teinte et de l'éclairage d'ensemble sur le bord de la zone
      // (retour de David, 03/12/2026 : la zone se voyait plus claire ou sombre, de teinte différente et plus lisse) ; le grain vient ensuite.
      final Uint8List ringed = matchRing(crop, mask, filled, side: n);
      final Uint8List fixed = matchBoundary(crop, mask, ringed, side: n, interior: 0.8);
      final AiPatch patch = makeAiPatch(
        filled: restoreTexture(crop, mask, fixed, side: n) ?? matchGrain(crop, mask, fixed, side: n),
        alpha: featherAlpha(mask, 3, side: n),
        win: win,
        w: _w,
        h: _h,
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        side: n,
      );
      setState(() {
        _rmVariants
          ..clear()
          ..add(patch);
        _rmVarIdx = 0;
        _rmSeed = 1;
        _rmLamaN = 1;
        _rmPending = patch;
        _rmShowBefore = false;
        _rmInfo = 'Reconstruction faite en ${(r.runMs / 1000).toStringAsFixed(1)} s'
            '${win.tooBig ? ' · zone grande : le résultat peut être moins net' : ''}.';
      });
      tick.cancel();
      await _reopenPhoto();
    } finally {
      tick.cancel();
      if (mounted) setState(() => _rmBusy = false);
    }
  }

  /// Variantes (comme « Essayer des variations » de Lightroom) : la variante 1 est le résultat de LaMa ; chaque « Autre variante » ajoute
  /// un résultat par diffusion (graine suivante, fenêtre 512 x 512), calculé seulement à la demande. « Garder ce résultat » garde la variante affichée.
  Future<void> _rmVariant() => _rmVarKind == 'lama' ? _rmVariantLama() : _rmVariantDiff();

  /// Réglages des variantes rapides (contour agrandi en px, contexte x) : chacune regarde un autre contour et une autre part de photo.
  static const List<(int, double)> _kLamaVariants = <(int, double)>[
    (9, 1.0), (3, 1.5), (9, 0.75), (15, 1.5), (3, 0.75), (15, 1.0),
  ];

  /// Variante rapide : LaMa de nouveau, avec un autre contour et un autre contexte (mêmes post-traitements que la variante 1).
  Future<void> _rmVariantLama() async {
    final Uint8List? rgba = _srcRgba;
    final Uint8List? plane = _rmPlane;
    if (rgba == null || plane == null || !_rmHas || _rmBusy || _rmVarBusy || _diffBusy || _rmVariants.isEmpty || _w == 0 || _h == 0) return;
    setState(() => _rmVarBusy = true);
    final Timer tick = _startRmTicker('LaMa : nouvelle variante…');
    try {
      final AiWindow? win0 = aiWindow(plane, _rmPw, _rmPh, _w, _h);
      if (win0 == null) {
        _say('Peignez d\'abord ce qu\'il faut retirer.');
        return;
      }
      final (int, double) cfg = _kLamaVariants[(_rmLamaN - 1) % _kLamaVariants.length];
      final AiWindow win = scaleAiWindow(win0, cfg.$2, _w, _h);
      const int n = kLamaBigSide;
      final Uint8List base = _withPatches(rgba, _w, _h);
      final Uint8List crop = lamaCrop(base, _w, _h, win.x0, win.y0, win.side, outSide: n);
      Uint8List mask = growMask(aiWindowMask(plane, _rmPw, _rmPh, _w, _h, win, side: n), cfg.$1, side: n);
      final Uint8List? keep = _rmProtect;
      if (keep != null && keep.length == _rmPw * _rmPh) {
        mask = subtractProtected(mask, growMask(aiWindowMask(keep, _rmPw, _rmPh, _w, _h, win, side: n), 2, side: n));
        if (!mask.any((int v) => v > 127)) {
          _say('Il ne reste rien à retirer : la zone est entièrement protégée.');
          return;
        }
      }
      final VisionLama r = await VisionBridge.lamaBigFill(crop, mask, units: 'cpuOnly');
      if (!mounted || _rmVariants.isEmpty) return;
      final Uint8List? filled = r.rgba;
      if (r.error != null || filled == null) {
        _say(r.error ?? 'LaMa n\'a rien rendu.');
        return;
      }
      final Uint8List ringed = matchRing(crop, mask, filled, side: n);
      final Uint8List fixed = matchBoundary(crop, mask, ringed, side: n, interior: 0.8);
      final AiPatch patch = makeAiPatch(
        filled: restoreTexture(crop, mask, fixed, side: n) ?? matchGrain(crop, mask, fixed, side: n),
        alpha: featherAlpha(mask, 3, side: n),
        win: win,
        w: _w,
        h: _h,
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        side: n,
      );
      setState(() {
        _rmLamaN++;
        _rmVariants.add(patch);
        _rmVarIdx = _rmVariants.length - 1;
        _rmPending = patch;
        _rmShowBefore = false;
        _rmInfo = 'Variante ${_rmVarIdx + 1} (rapide, contour +${cfg.$1} px, contexte x${cfg.$2}) en ${(r.runMs / 1000).toStringAsFixed(1)} s.';
      });
      tick.cancel();
      await _reopenPhoto();
    } finally {
      tick.cancel();
      if (mounted) setState(() => _rmVarBusy = false);
    }
  }

  /// Variante créative : diffusion (voir ci-dessus).
  Future<void> _rmVariantDiff() async {
    final Uint8List? rgba = _srcRgba;
    final Uint8List? plane = _rmPlane;
    if (rgba == null || plane == null || !_rmHas || _rmBusy || _rmVarBusy || _diffBusy || _rmVariants.isEmpty || _w == 0 || _h == 0) return;
    if (!await VisionBridge.diffusionPresent()) {
      if (!mounted) return;
      final bool? ok = await showDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: const Text('Télécharger le modèle de variantes ?'),
          content: const Text('Les variantes utilisent un modèle de diffusion (≈ 958 Mo), téléchargé une seule fois. De préférence en Wi-Fi.'),
          actions: <Widget>[
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Annuler')),
            FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('Télécharger')),
          ],
        ),
      );
      if (ok != true) return;
    }
    if (!mounted) return;
    setState(() => _rmVarBusy = true);
    final Timer tick = _startRmTicker('Diffusion : nouvelle variante…');
    try {
      if (!await VisionBridge.diffusionPresent()) {
        _say('Téléchargement du modèle (≈ 958 Mo)… patientez, ne quittez pas l\'application.');
        final String? e = await VisionBridge.diffusionDownload();
        if (e != null) {
          _say(e);
          return;
        }
      }
      final AiWindow? win = aiWindow(plane, _rmPw, _rmPh, _w, _h);
      if (win == null) {
        _say('Peignez d\'abord ce qu\'il faut retirer.');
        return;
      }
      const int n = 512;
      final Uint8List base = _withPatches(rgba, _w, _h);
      final Uint8List crop = lamaCrop(base, _w, _h, win.x0, win.y0, win.side, outSide: n);
      Uint8List mask = growMask(aiWindowMask(plane, _rmPw, _rmPh, _w, _h, win, side: n), 2, side: n);
      final Uint8List? keep = _rmProtect;
      if (keep != null && keep.length == _rmPw * _rmPh) {
        mask = subtractProtected(mask, growMask(aiWindowMask(keep, _rmPw, _rmPh, _w, _h, win, side: n), 2, side: n));
        if (!mask.any((int v) => v > 127)) {
          _say('Il ne reste rien à retirer : la zone est entièrement protégée.');
          return;
        }
      }
      final int seed = _rmSeed;
      final VisionDiffusion r = await VisionBridge.diffusionGenerate(
        crop,
        mask,
        prompt: _kMaterials[_rmMaterial] ?? _kDiffPrompt,
        negative: _kDiffNegative,
        steps: 15,
        guidance: 5.0,
        seed: seed,
        units: 'cpuAndGPU',
        scheduler: 'dpm',
      );
      if (!mounted || _rmVariants.isEmpty) return; // résultat gardé, écarté ou zone effacée pendant le calcul
      final Uint8List? out = r.rgba;
      if (r.error != null || out == null) {
        _say(r.error ?? 'La diffusion n\'a rien rendu.');
        return;
      }
      final Uint8List ringed = matchRing(crop, mask, out, side: n);
      // Même traitement que pour LaMa (éclairage d'ensemble complet, grain de la photo à 100 %, bord resserré) : le fondu large de l'essai
      // laissait un halo adouci par l'encodeur de la diffusion et la teinte restait différente (retour de David, 22/12/2026).
      final Uint8List fixed = matchBoundary(crop, mask, ringed, side: n, interior: 1.0);
      final Uint8List filled = restoreTexture(crop, mask, fixed, side: n) ?? matchGrain(crop, mask, fixed, side: n);
      final AiPatch patch = makeAiPatch(
        filled: filled,
        alpha: featherAlpha(mask, 3, side: n),
        win: win,
        w: _w,
        h: _h,
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        side: n,
      );
      setState(() {
        _rmSeed = seed + 1;
        _rmVariants.add(patch);
        _rmVarIdx = _rmVariants.length - 1;
        _rmPending = patch;
        _rmShowBefore = false;
        _rmInfo = 'Variante ${_rmVarIdx + 1} (diffusion, $_rmMaterial, graine $seed) en ${(r.totalMs / 1000).toStringAsFixed(1)} s.';
      });
      tick.cancel();
      await _reopenPhoto();
    } finally {
      tick.cancel();
      if (mounted) setState(() => _rmVarBusy = false);
    }
  }

  /// Flèches ‹ 1/3 › : affiche une autre variante déjà calculée.
  Future<void> _rmSelectVariant(int i) async {
    if (_rmBusy || _rmVarBusy || i < 0 || i >= _rmVariants.length) return;
    setState(() {
      _rmVarIdx = i;
      _rmPending = _rmVariants[i];
      _rmShowBefore = false;
    });
    await _reopenPhoto();
  }

  /// « Garder ce résultat » : la rustine entre dans la recette (une étape d'annulation) et on peut choisir un autre objet.
  void _rmKeep() {
    final AiPatch? p = _rmPending;
    if (p == null || _rmVarBusy) return;
    setState(() {
      _patches = <AiPatch>[..._patches, p];
      _rmVariants.clear();
      _rmVarIdx = 0;
      _rmPending = null;
      _rmPlane = null;
      _rmProtect = null;
      _rmProtectDone = null;
      _samProtect = false;
      _rmHas = false;
      _rmShowBefore = false;
      _rmInfo = 'Résultat gardé. Touchez un autre objet, ou changez d\'onglet.';
      _rmMargin = 0;
      _samPts = <List<double>>[];
      _samPlaneLast = null;
    });
    unawaited(_rmMakeArea());
    _commit();
  }

  /// « Recommencer » : le résultat est écarté, la zone reste (on peut changer la marge ou les points puis relancer).
  Future<void> _rmRedo() async {
    setState(() {
      _rmVariants.clear();
      _rmVarIdx = 0;
      _rmPending = null;
      _rmShowBefore = false;
      _rmInfo = '';
    });
    await _reopenPhoto();
  }

  /// « Annuler » : résultat et zone écartés.
  Future<void> _rmCancel() async {
    final bool hadPending = _rmPending != null;
    setState(() {
      _rmVariants.clear();
      _rmVarIdx = 0;
      _rmPending = null;
      _rmPlane = null;
      _rmProtect = null;
      _rmProtectDone = null;
      _samProtect = false;
      _rmHas = false;
      _rmShowBefore = false;
      _rmInfo = '';
      _rmMargin = 0;
      _samPts = <List<double>>[];
      _samPlaneLast = null;
    });
    unawaited(_rmMakeArea());
    if (hadPending) await _reopenPhoto();
  }

  /// « Réinitialiser » de l'onglet Supprimer : retire toutes les suppressions gardées (et le résultat en attente) ; la photo redevient
  /// celle d'avant les suppressions. Une étape d'annulation : le bouton d'annulation les remet.
  Future<void> _patchesClear() async {
    if (_patches.isEmpty && _rmPending == null) return;
    setState(() {
      _patches = <AiPatch>[];
      _rmPending = null;
      _rmPlane = null;
      _rmProtect = null;
      _rmProtectDone = null;
      _samProtect = false;
      _rmHas = false;
      _rmShowBefore = false;
      _rmInfo = 'Suppressions retirées : photo d\'origine rétablie.';
      _rmMargin = 0;
      _samPts = <List<double>>[];
      _samPlaneLast = null;
    });
    unawaited(_rmMakeArea());
    _commit();
    await _reopenPhoto();
  }

  /// « Protéger un objet » : les prochains touchers désignent un objet à GARDER (barrette, jouet…) ; on revient à la zone à retirer en le décochant.
  void _rmSetProtect(bool on) {
    if (_aiBusy || _rmBusy) return;
    setState(() {
      if (on) {
        _rmZonePts = <List<double>>[for (final List<double> q in _samPts) List<double>.of(q)];
        _rmProtectDone = _rmProtect;
        _samPts = <List<double>>[];
        _samPlaneLast = null;
        _rmInfo = 'Touchez l\'objet à GARDER : il restera intact.';
      } else {
        _samPts = _rmZonePts;
        _rmZonePts = <List<double>>[];
        _samPlaneLast = _rmPlane;
        _rmInfo = '';
      }
      _samProtect = on;
      _samAdd = true;
    });
  }

  void _rmClearProtect() {
    setState(() {
      _rmProtect = null;
      _rmProtectDone = null;
      _rmInfo = 'Protections effacées.';
    });
    unawaited(_rmMakeArea());
  }

  Future<void> _rmToggleBefore(bool before) async {
    if (_rmPending == null) return;
    setState(() => _rmShowBefore = before);
    await _reopenPhoto();
  }

  bool _diffBusy = false;

  /// ESSAI diffusion (écran retiré de l'interface en 0.35.55, code gardé) : Stable Diffusion « Inpainting » (Core ML 6 bits, ≈ 958 Mo, fenêtre 512 x 512) sur la zone peinte, pour comparer
  /// avec LaMa (temps, mémoire, qualité) et voir plusieurs variantes (une graine différente à chaque génération). Ne change rien à la photo.
  Future<void> _diffusionTest() async {
    final Uint8List? rgba = _srcRgba;
    final Uint8List? plane = _rmPlane;
    if (rgba == null || plane == null || !_rmHas || _w == 0 || _h == 0) {
      _say('Peignez d\'abord la zone à remplir.');
      return;
    }
    if (_diffBusy) return;
    setState(() => _diffBusy = true);
    final List<ui.Image> shown = <ui.Image>[];
    try {
      final AiWindow? win = aiWindow(plane, _rmPw, _rmPh, _w, _h);
      if (win == null) {
        _say('Peignez d\'abord la zone à remplir.');
        return;
      }
      const int n = 512;
      final Uint8List base = _withPatches(rgba, _w, _h);
      final Uint8List crop = lamaCrop(base, _w, _h, win.x0, win.y0, win.side, outSide: n);
      final Uint8List mask = growMask(aiWindowMask(plane, _rmPw, _rmPh, _w, _h, win, side: n), 2, side: n);
      final Uint8List alphaHard = featherAlpha(mask, 2, side: n);
      final Uint8List alphaSoft = featherAlpha(growMask(mask, 12, side: n), 6, side: n);
      Future<ui.Image> toImage(Uint8List px) {
        final Completer<ui.Image> c = Completer<ui.Image>();
        ui.decodeImageFromPixels(px, n, n, ui.PixelFormat.rgba8888, c.complete);
        return c.future;
      }

      final ui.Image before = await toImage(lamaShowHole(crop, mask, side: n));
      shown.add(before);
      final List<ui.Image> results = <ui.Image>[];
      final List<String> captions = <String>[];
      // Texte automatique selon la matière touchée ; modifiable sous « Avancé ».
      const Map<String, List<String>> materials = <String, List<String>>{
        'Auto': <String>['auto', 'plain continuous surface, same material, texture and lighting as the surroundings, soft shadows'],
        'Tissu': <String>['tissu', 'fabric, soft folds, same texture and lighting as the surroundings, soft shadows'],
        'Peau': <String>['peau', 'bare skin, smooth natural skin texture, same lighting as the surroundings'],
        'Herbe': <String>['herbe', 'grass, natural lawn texture, same lighting as the surroundings'],
        'Ciel': <String>['ciel', 'sky, smooth natural gradient, same colors as the surroundings'],
        'Mur': <String>['mur', 'plain wall, smooth paint, same lighting as the surroundings'],
        'Sol': <String>['sol', 'floor, ground, same material and lighting as the surroundings'],
        'Eau': <String>['eau', 'water surface, gentle ripples, same colors as the surroundings'],
      };
      String material = 'Auto';
      bool advanced = false;
      bool copyMode = false; // false : diffusion ; true : copie de morceaux de la photo (aucun objet inventé)
      final TextEditingController promptCtl = TextEditingController(text: materials['Auto']![1]);
      final TextEditingController negCtl = TextEditingController(text: 'person, people, face, text, watermark, blurry, object, logo, cup, feather, bowl, toy, sofa, couch, pillow, cushion, bright light');
      int steps = 15;
      String scheduler = 'dpm';
      String units = 'cpuAndGPU';
      double guidance = 5.0;
      bool fix = true;
      double light = 0.8;
      double grain = 0.8;
      int seed = 1;
      bool busy = false;
      String progressText = '';
      double? progressFrac;
      int elapsedS = 0;
      String info = 'Appuyez sur « Générer » : chaque appui donne une nouvelle variante (graine suivante). Le premier appui télécharge le modèle (≈ 958 Mo).';
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (BuildContext context) => StatefulBuilder(
          builder: (BuildContext context, StateSetter setLocal) {
            Future<void> generate() async {
              if (busy) return;
              final Stopwatch sw = Stopwatch()..start();
              setLocal(() {
                busy = true;
                progressText = 'Démarrage…';
                progressFrac = null;
                elapsedS = 0;
                info = 'Diffusion en cours (graine $seed). Ne quittez pas l\'application.';
              });
              final Timer tick = Timer.periodic(const Duration(milliseconds: 500), (Timer _) async {
                final VisionProgress p = await VisionBridge.progress();
                if (!context.mounted) return;
                setLocal(() {
                  if (p.text.isNotEmpty) progressText = p.text;
                  progressFrac = p.fraction >= 0 ? p.fraction : null;
                  elapsedS = sw.elapsed.inSeconds;
                });
              });
              VisionDiffusion r;
              try {
                if (copyMode) {
                  final Uint8List? filledCopy = await _exemplarInIsolate(crop, mask, n, seed);
                  r = filledCopy == null
                      ? const VisionDiffusion(error: 'Copie de texture impossible : zone trop grande ou pas assez de photo autour.')
                      : VisionDiffusion(rgba: filledCopy, report: 'Copie de morceaux de la photo', totalMs: sw.elapsedMilliseconds.toDouble());
                } else {
                  if (!await VisionBridge.diffusionPresent()) {
                    final String? e = await VisionBridge.diffusionDownload();
                    if (e != null) {
                      tick.cancel();
                      if (context.mounted) {
                        setLocal(() {
                          busy = false;
                          info = e;
                        });
                      }
                      return;
                    }
                  }
                  r = await VisionBridge.diffusionGenerate(
                    crop,
                    mask,
                    prompt: promptCtl.text,
                    negative: negCtl.text,
                    steps: steps,
                    guidance: guidance,
                    seed: seed,
                    units: units,
                    scheduler: scheduler,
                  );
                }
              } catch (e) {
                tick.cancel();
                if (context.mounted) {
                  setLocal(() {
                    busy = false;
                    info = 'Erreur : $e';
                  });
                }
                return;
              } finally {
                tick.cancel();
              }
              ui.Image? img;
              final Uint8List? out = r.rgba;
              if (out != null) {
                final Uint8List comp = Uint8List(n * n * 4);
                // Luminosité et contraste de la photo autour d'abord, puis le recollage du bord et de l'éclairage d'ensemble.
                final Uint8List ringed = fix ? matchRing(crop, mask, out, side: n) : out;
                final Uint8List fixed = fix ? matchBoundary(crop, mask, ringed, side: n, interior: light) : ringed;
                final Uint8List src = grain > 0 && !copyMode
                    ? mixPixels(fixed, restoreTexture(crop, mask, fixed, side: n) ?? matchGrain(crop, mask, fixed, side: n), grain)
                    : fixed;
                final Uint8List alpha = fix ? alphaSoft : alphaHard;
                for (int i = 0; i < n * n; i++) {
                  final int a = alpha[i];
                  for (int c = 0; c < 3; c++) {
                    comp[i * 4 + c] = ((crop[i * 4 + c] * (255 - a) + src[i * 4 + c] * a) / 255).round();
                  }
                  comp[i * 4 + 3] = 255;
                }
                img = await toImage(comp);
              }
              if (!context.mounted) {
                img?.dispose();
                return;
              }
              setLocal(() {
                busy = false;
                if (img != null) {
                  results.add(img);
                  final String how = copyMode
                      ? 'copie de la photo'
                      : '$steps pas · ${scheduler == 'dpm' ? 'DPM++' : 'DDIM'} · échelle ${guidance.toStringAsFixed(1)}';
                  final String fixText = fix ? ' · teinte corrigée, éclairage ${(light * 100).round()} %' : '';
                  captions.add('Graine $seed · $how$fixText · grain ${(grain * 100).round()} %\n${r.report}');
                  seed++;
                  info = 'Terminé : ${(r.totalMs / 1000).toStringAsFixed(1)} s, mémoire au pic ${r.peakMB.round()} Mo.';
                } else {
                  info = r.error ?? 'La diffusion n\'a rien rendu.';
                }
              });
            }

            return AlertDialog(
              title: const Text('Essai diffusion (Stable Diffusion Inpainting)'),
              content: SizedBox(
                width: 1000,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(info, style: const TextStyle(fontSize: 12)),
                      if (busy) ...<Widget>[
                        const SizedBox(height: 6),
                        LinearProgressIndicator(value: progressFrac),
                        const SizedBox(height: 4),
                        Text('$progressText · $elapsedS s', style: const TextStyle(fontSize: 12, color: Colors.white70)),
                      ],
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          const Text('Méthode :', style: TextStyle(fontSize: 12)),
                          ChoiceChip(label: const Text('Copie de la photo'), selected: copyMode, onSelected: busy ? null : (_) => setLocal(() => copyMode = true)),
                          ChoiceChip(label: const Text('Diffusion (IA)'), selected: !copyMode, onSelected: busy ? null : (_) => setLocal(() => copyMode = false)),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          const Text('Matière :', style: TextStyle(fontSize: 12)),
                          for (final MapEntry<String, List<String>> m in materials.entries)
                            ChoiceChip(
                              label: Text(m.key),
                              selected: material == m.key,
                              onSelected: busy
                                  ? null
                                  : (_) => setLocal(() {
                                        material = m.key;
                                        promptCtl.text = m.value[1];
                                      }),
                            ),
                          FilterChip(label: const Text('Avancé'), selected: advanced, onSelected: busy ? null : (bool v) => setLocal(() => advanced = v)),
                        ],
                      ),
                      if (advanced) ...<Widget>[
                        const SizedBox(height: 6),
                        TextField(controller: promptCtl, decoration: const InputDecoration(labelText: 'Texte (anglais)', isDense: true)),
                        const SizedBox(height: 6),
                        TextField(controller: negCtl, decoration: const InputDecoration(labelText: 'À éviter (anglais)', isDense: true)),
                      ],
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          const Text('Pas :', style: TextStyle(fontSize: 12)),
                          for (final int v in <int>[15, 25, 35])
                            ChoiceChip(label: Text('$v'), selected: steps == v, onSelected: busy ? null : (_) => setLocal(() => steps = v)),
                          const Text('Échelle :', style: TextStyle(fontSize: 12)),
                          for (final double v in <double>[3.0, 5.0, 7.5])
                            ChoiceChip(label: Text('$v'), selected: guidance == v, onSelected: busy ? null : (_) => setLocal(() => guidance = v)),
                          FilledButton(onPressed: busy ? null : generate, child: Text(busy ? 'Calcul…' : 'Générer')),
                        ],
                      ),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          const Text('Planificateur :', style: TextStyle(fontSize: 12)),
                          ChoiceChip(label: const Text('DPM-Solver++'), selected: scheduler == 'dpm', onSelected: busy ? null : (_) => setLocal(() => scheduler = 'dpm')),
                          ChoiceChip(label: const Text('DDIM'), selected: scheduler == 'ddim', onSelected: busy ? null : (_) => setLocal(() => scheduler = 'ddim')),
                          FilterChip(label: const Text('Correction de teinte'), selected: fix, onSelected: busy ? null : (bool v) => setLocal(() => fix = v)),
                          Text('Éclairage d\'ensemble : ${(light * 100).round()} %', style: const TextStyle(fontSize: 12)),
                          SizedBox(
                            width: 220,
                            child: Slider(value: light, divisions: 10, onChanged: busy || !fix ? null : (double v) => setLocal(() => light = v)),
                          ),
                          Text('Grain : ${(grain * 100).round()} %', style: const TextStyle(fontSize: 12)),
                          SizedBox(
                            width: 220,
                            child: Slider(value: grain, divisions: 10, onChanged: busy ? null : (double v) => setLocal(() => grain = v)),
                          ),
                          const Text('Calcul :', style: TextStyle(fontSize: 12)),
                          ChoiceChip(label: const Text('Carte graphique + processeur'), selected: units == 'cpuAndGPU', onSelected: busy ? null : (_) => setLocal(() => units = 'cpuAndGPU')),
                          ChoiceChip(label: const Text('Neural Engine (essai)'), selected: units == 'all', onSelected: busy ? null : (_) => setLocal(() => units = 'all')),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: <Widget>[
                          SizedBox(
                            width: 300,
                            child: Column(
                              children: <Widget>[
                                const Text('Avant (zone en gris)', style: TextStyle(fontSize: 11)),
                                AspectRatio(aspectRatio: 1, child: RawImage(image: before, fit: BoxFit.contain)),
                              ],
                            ),
                          ),
                          for (int i = 0; i < results.length; i++)
                            SizedBox(
                              width: 300,
                              child: Column(
                                children: <Widget>[
                                  Text(captions[i], style: const TextStyle(fontSize: 10, color: Colors.white70)),
                                  AspectRatio(aspectRatio: 1, child: RawImage(image: results[i], fit: BoxFit.contain)),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              actions: <Widget>[TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Fermer'))],
            );
          },
        ),
      );
      shown.addAll(results);
      promptCtl.dispose();
      negCtl.dispose();
    } finally {
      for (final ui.Image i in shown) {
        i.dispose();
      }
      if (mounted) setState(() => _diffBusy = false);
    }
  }

  /// Supprimer, mode « Objet (IA) » : le panneau de gauche.
  List<Widget> _removeAiPanel(bool ready) {
    final bool hasZone = _rmHas && _rmPlane != null;
    final bool hasResult = _rmPending != null;
    final bool brush = _rmTool == 'brush';
    return <Widget>[
      _groupTitle('SUPPRIMER (IA)', ready && (_patches.isNotEmpty || _rmPending != null) ? () => unawaited(_patchesClear()) : null),
      SegmentedButton<bool>(
        showSelectedIcon: false,
        segments: const <ButtonSegment<bool>>[
          ButtonSegment<bool>(value: false, label: Text('Taches')),
          ButtonSegment<bool>(value: true, label: Text('Objet (IA)')),
        ],
        selected: const <bool>{true},
        onSelectionChanged: (Set<bool> v) {
          if (!v.first) unawaited(_rmLeave());
        },
      ),
      const SizedBox(height: 8),
      SegmentedButton<String>(
        showSelectedIcon: false,
        segments: const <ButtonSegment<String>>[
          ButtonSegment<String>(value: 'brush', label: Text('Pinceau'), icon: Icon(Icons.brush_outlined)),
          ButtonSegment<String>(value: 'tap', label: Text('Objet au toucher'), icon: Icon(Icons.touch_app_outlined)),
        ],
        selected: <String>{_rmTool},
        onSelectionChanged: (Set<String> v) => unawaited(_rmSetTool(v.first)),
      ),
      const SizedBox(height: 8),
      Text(
        hasResult
            ? 'Comparez Avant / Après, puis gardez le résultat ou recommencez.'
            : brush
                ? (hasZone ? 'Zone peinte en rouge. Complétez-la ou lancez la suppression.' : 'Peignez ce qu\'il faut retirer (doigt ou Apple Pencil).')
                : !_samOn
                    ? 'SAM 2.1 analyse la photo…'
                    : hasZone
                        ? 'Zone choisie (en rouge). Touchez encore pour l\'ajuster, puis lancez la suppression.'
                        : 'Touchez l\'objet à retirer.',
        style: const TextStyle(fontSize: 12, color: Colors.white70),
      ),
      if (_rmInfo.isNotEmpty) ...<Widget>[
        const SizedBox(height: 4),
        Text(_rmInfo, style: const TextStyle(fontSize: 11, color: Colors.white54)),
      ],
      const SizedBox(height: 8),
      if (brush) ...<Widget>[
        Wrap(
          spacing: 8,
          children: <Widget>[
            ChoiceChip(label: const Text('Peindre'), selected: !_rmErase, onSelected: (_) => setState(() => _rmErase = false)),
            ChoiceChip(label: const Text('Gommer'), selected: _rmErase, onSelected: (_) => setState(() => _rmErase = true)),
            FilterChip(
              avatar: const Icon(Icons.auto_fix_high, size: 18),
              label: const Text('Accrocher aux bords'),
              selected: _rmSnap,
              onSelected: (bool on) => setState(() => _rmSnap = on),
            ),
          ],
        ),
        _slideRow('Taille', _rmBrushR / 0.0005, 2, 200, (_rmBrushR / 0.0005).round().toString(),
            (double v) => setState(() => _rmBrushR = v * 0.0005), () {}, ready),
      ] else
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: <Widget>[
            ChoiceChip(label: const Text('+ Dans l\'objet'), selected: _samAdd, onSelected: (_) => setState(() => _samAdd = true)),
            ChoiceChip(label: const Text('− En dehors'), selected: !_samAdd, onSelected: (_) => setState(() => _samAdd = false)),
            ActionChip(label: const Text('Annuler le dernier point'), onPressed: _aiBusy || _samPts.length < 2 ? null : _samUndo),
            FilterChip(
              avatar: const Icon(Icons.shield_outlined, size: 18),
              label: const Text('Protéger un objet'),
              selected: _samProtect,
              onSelected: _aiBusy || _rmBusy || hasResult || (!hasZone && !_samProtect) ? null : _rmSetProtect,
            ),
            if (_rmProtect != null)
              ActionChip(label: const Text('Effacer les protections'), onPressed: _aiBusy || _rmBusy ? null : _rmClearProtect),
          ],
        ),
      const SizedBox(height: 8),
      if (hasResult)
        SegmentedButton<bool>(
          showSelectedIcon: false,
          segments: const <ButtonSegment<bool>>[
            ButtonSegment<bool>(value: true, label: Text('Avant')),
            ButtonSegment<bool>(value: false, label: Text('Après')),
          ],
          selected: <bool>{_rmShowBefore},
          onSelectionChanged: (Set<bool> v) => unawaited(_rmToggleBefore(v.first)),
        ),
      const SizedBox(height: 8),
      if (!hasResult)
        FilledButton.icon(
          onPressed: ready && hasZone && !_rmBusy && !_aiBusy ? _rmRun : null,
          icon: _rmBusy
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.auto_fix_high),
          label: Text(_rmBusy ? 'Reconstruction…' : 'Supprimer'),
        )
      else ...<Widget>[
        if (_rmVariants.length > 1)
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              IconButton(
                onPressed: _rmVarBusy || _rmVarIdx == 0 ? null : () => unawaited(_rmSelectVariant(_rmVarIdx - 1)),
                icon: const Icon(Icons.chevron_left),
              ),
              Text('Variante ${_rmVarIdx + 1} / ${_rmVariants.length}'),
              IconButton(
                onPressed: _rmVarBusy || _rmVarIdx >= _rmVariants.length - 1 ? null : () => unawaited(_rmSelectVariant(_rmVarIdx + 1)),
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
        FilledButton.icon(onPressed: _rmVarBusy ? null : _rmKeep, icon: const Icon(Icons.check), label: const Text('Garder ce résultat')),
        const SizedBox(height: 6),
        const SizedBox(height: 6),
        const Text('Type de variante', style: TextStyle(fontSize: 11, color: Colors.white54)),
        Row(
          children: <Widget>[
            for (final (String, String) k in const <(String, String)>[('lama', 'Rapide (LaMa)'), ('diff', 'Créative (diffusion)')])
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: SizedBox(width: double.infinity, child: Text(k.$2, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12))),
                    visualDensity: VisualDensity.compact,
                    selected: _rmVarKind == k.$1,
                    onSelected: _rmVarBusy ? null : (_) => setState(() => _rmVarKind = k.$1),
                  ),
                ),
              ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(
            _rmVarKind == 'lama'
                ? 'Rapide : quelques secondes, même netteté que la variante 1, aucun téléchargement. Chaque variante change le contour de la zone et la part de photo regardée.'
                : 'Créative : modèle de diffusion (≈ 958 Mo la première fois), plus lent, résultats plus différents.',
            style: const TextStyle(fontSize: 11, color: Colors.white54),
          ),
        ),
        Opacity(
          opacity: _rmVarKind == 'lama' ? 0.4 : 1,
          child: IgnorePointer(
            ignoring: _rmVarKind == 'lama',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
        const Text('Matière (créative seulement)', style: TextStyle(fontSize: 11, color: Colors.white54)),
        Wrap(
          spacing: 6,
          runSpacing: 2,
          children: <Widget>[
            for (final String m in _kMaterials.keys)
              ChoiceChip(
                label: Text(m, style: const TextStyle(fontSize: 12)),
                visualDensity: VisualDensity.compact,
                selected: _rmMaterial == m,
                onSelected: _rmVarBusy ? null : (_) => setState(() => _rmMaterial = m),
              ),
          ],
        ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 6),
        OutlinedButton.icon(
          onPressed: _rmVarBusy || _rmBusy || _diffBusy ? null : _rmVariant,
          icon: _rmVarBusy
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.auto_awesome),
          label: Text(_rmVarBusy ? 'Variante en cours…' : 'Autre variante'),
        ),
        const SizedBox(height: 6),
        OutlinedButton(onPressed: _rmVarBusy ? null : _rmRedo, child: const Text('Recommencer')),
      ],
      const SizedBox(height: 6),
      OutlinedButton(onPressed: hasZone || hasResult ? () => unawaited(_rmCancel()) : null, child: const Text('Effacer la zone')),
      if (_patches.isNotEmpty) ...<Widget>[
        const SizedBox(height: 10),
        Text(
          '${_patches.length} suppression${_patches.length > 1 ? 's' : ''} gardée${_patches.length > 1 ? 's' : ''} (annulable avec le bouton d\'annulation).',
          style: const TextStyle(fontSize: 11, color: Colors.white54),
        ),
      ],
    ];
  }

  void _say(String text) {
    if (!mounted) return;
    // Un seul bandeau à la fois : sans cela, chaque message se met en file d'attente et continue de s'afficher après coup.
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  final GlobalKey _exportKey = GlobalKey();
  bool _exporting = false;

  /// Développe la photo avec les réglages actuels (taille de travail), l'encode en JPEG
  /// et ouvre la feuille de partage : « Enregistrer dans Fichiers », « Enregistrer l'image »
  /// (Photos), AirDrop, Mail...
  Future<void> _export() async {
    final PhotoEngine? photo = _photo;
    if (photo == null || _exporting || _loading.isNotEmpty) return;
    final RenderBox? box = _exportKey.currentContext?.findRenderObject() as RenderBox?;
    final Rect origin =
        box != null ? box.localToGlobal(Offset.zero) & box.size : const Rect.fromLTWH(0, 0, 1, 1);
    setState(() => _exporting = true);
    try {
      final Map<String, dynamic> recipe = _recipeMap();
      final Stopwatch sw = Stopwatch()..start();
      RenderResult r;
      int devMs = 0;
      final RawFile? raw = _raw;
      if (raw != null) {
        // RAW : développement complet à pleine taille, puis rendu des réglages sur cette image.
        setState(() => _loading = 'Développement pleine taille…');
        final RenderResult big = await raw.develop(half: false, maxSide: 0, look: 2);
        devMs = sw.elapsedMilliseconds;
        final PhotoEngine bigEngine = PhotoEngine.open(_withPatches(big.rgba, big.width, big.height), big.width, big.height);
        try {
          r = await bigEngine.render(jsonEncode(_forEngine(recipe)));
        } finally {
          bigEngine.close();
        }
      } else {
        r = await photo.render(jsonEncode(_forEngine(recipe)));
      }
      final int renderMs = sw.elapsedMilliseconds;
      final Uint8List jpg = await _encodeJpeg(r.rgba, r.width, r.height);
      final int totalMs = sw.elapsedMilliseconds;
      final Directory tmp = await getTemporaryDirectory();
      String base = _name.replaceAll(RegExp(r'\.[^.]*$'), '');
      base = base.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      if (base.isEmpty) base = 'photo';
      final File out = File('${tmp.path}/${base}_sursaut.jpg');
      await out.writeAsBytes(jpg, flush: true);
      await Share.shareXFiles(<XFile>[XFile(out.path, mimeType: 'image/jpeg')],
          sharePositionOrigin: origin);
      _say('Photo développée : ${r.width}×${r.height} px, ${(jpg.length / 1e6).toStringAsFixed(1)} Mo'
          '${raw != null ? ' · RAW $devMs ms, rendu ${renderMs - devMs} ms, JPEG ${totalMs - renderMs} ms' : ''}');
    } catch (e) {
      _say('Export impossible : $e');
    } finally {
      if (mounted) {
        setState(() {
          _exporting = false;
          _loading = '';
        });
      }
    }
  }

  Future<void> _openBytes(Uint8List bytes, String name) async {
    _dropRaw();
    final ui.Codec probe = await ui.instantiateImageCodec(bytes);
    final ui.FrameInfo first = await probe.getNextFrame();
    final int srcW = first.image.width, srcH = first.image.height;
    first.image.dispose();
    probe.dispose();
    final ui.Codec codec = (srcW > 2752 || srcH > 2752)
        ? await ui.instantiateImageCodec(bytes,
            targetWidth: srcW >= srcH ? 2752 : null,
            targetHeight: srcH > srcW ? 2752 : null)
        : await ui.instantiateImageCodec(bytes);
    final ui.FrameInfo frame = await codec.getNextFrame();
    final ByteData? data =
        await frame.image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
    if (data == null || !mounted) return;
    await _useRgba(
        data.buffer.asUint8List(), frame.image.width, frame.image.height, name);
  }

  /// La photo avec les rustines gardées de « Supprimer (IA) » (positions en proportions : valable à toute taille).
  Uint8List _withPatches(Uint8List rgba, int w, int h) => applyAiPatches(rgba, w, h, _patches);

  /// Recette complète : clés inconnues du fichier, courbes, réglages.
  Map<String, dynamic> _recipeMap() => <String, dynamic>{
        ..._sidecar.extra,
        ...curvesToJson(_curves),
        if (_spots.isNotEmpty) 'spots': _spots,
        if (_masks.isNotEmpty) 'masks': _masks,
        ..._values,
        'bw': (_values['bw'] ?? 0) > 0.5, // booléen dans la recette
      };

  /// Recette pour le moteur : les images des masques d'IA (`png`) lui sont d'abord confiées sous leur clé, puis retirées du texte.
  Map<String, dynamic> _forEngine(Map<String, dynamic> recipe) {
    final Object? masks = recipe['masks'];
    if (masks is! List<dynamic>) return recipe;
    for (final Map<String, dynamic> c in bitmapComps(masks)) {
      final Object? key = c['key'], png = c['png'];
      if (key is! String || key.isEmpty || png is! String || png.isEmpty || MaskBitmaps.has(key)) continue;
      try {
        final (Uint8List, int, int)? plane = pngToPlane(base64Decode(png));
        if (plane != null) MaskBitmaps.set(key, plane.$2, plane.$3, plane.$1);
      } catch (_) {
        // image illisible : le masque reste sans effet, la photo se rend quand même
      }
    }
    return <String, dynamic>{...recipe, 'masks': withoutPngs(masks)};
  }

  String _recipeJson() => jsonEncode(_forEngine(<String, dynamic>{
        ..._recipeMap(),
        // « Voir la zone du masque » : le masque choisi est montré en rouge (jamais enregistré ni exporté).
        if (_tool == 'masks' && _maskZone && _maskSelected != null && _maskSelected!['enabled'] != false) 'zone_view': _maskSel,
        // En mode recadrage, on voit toute l'image (déjà redressée) sous le cadre.
        if (_cropMode) ...kCropDefaults,
        // Onglet « Supprimer » : photo entière et droite, pour que les positions touchées soient celles de la source.
        if (_uncropped(_tool) && !_cropMode) ...<String, double>{...kCropDefaults, 'angle': 0},
      }));

  Rect get _cropRect => Rect.fromLTRB(_values['crop_left']!, _values['crop_top']!,
      _values['crop_right']!, _values['crop_bottom']!);

  void _setCropRect(Rect r) {
    setState(() {
      _values['crop_left'] = r.left;
      _values['crop_top'] = r.top;
      _values['crop_right'] = r.right;
      _values['crop_bottom'] = r.bottom;
    });
  }

  void _enterCrop() {
    setState(() {
      _cropMode = true;
      _before = false;
      _split = false;
    });
    _refresh();
  }

  void _leaveCrop() {
    setState(() => _cropMode = false);
    _commit();
    _refresh();
  }

  void _resetCrop() {
    setState(() {
      _aspect = null;
      _values.addAll(kCropDefaults);
    });
    _commit();
  }

  /// Impose un rapport largeur/hauteur : le plus grand cadre de ce rapport
  /// contenu dans le cadre actuel, centré sur lui.
  void _setAspect(double? a) {
    setState(() => _aspect = a);
    if (a == null) return;
    final Rect cur = _cropRect;
    final CropBox box =
        fitAspect(CropBox(cur.left, cur.top, cur.right, cur.bottom), a, _w, _h);
    _setCropRect(Rect.fromLTRB(box.left, box.top, box.right, box.bottom));
    _commit();
  }

  List<Widget> _cropControls() {
    final double orig = _w / _h;
    final List<(String, double?)> choices = <(String, double?)>[
      ('Libre', null),
      ('Original', orig),
      ('1:1', 1.0),
      ('4:3', 4 / 3),
      ('3:2', 3 / 2),
      ('16:9', 16 / 9),
    ];
    bool sel(double? a) =>
        a == null ? _aspect == null : (_aspect != null && (_aspect! - a).abs() < 1e-6);
    return <Widget>[
      Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          for (final (String label, double? a) in choices)
            ChoiceChip(
              label: Text(label),
              selected: sel(a),
              onSelected: (_) => _setAspect(a),
            ),
          IconButton(
            tooltip: 'Pivoter le cadre (portrait/paysage)',
            onPressed: _aspect == null ? null : () => _setAspect(1 / _aspect!),
            icon: const Icon(Icons.screen_rotation_alt),
          ),
          TextButton(onPressed: _resetCrop, child: const Text('Réinitialiser le cadre')),
          FilledButton(onPressed: _leaveCrop, child: const Text('Terminé')),
        ],
      ),
    ];
  }

  /// Un seul rendu à la fois ; si un curseur bouge pendant le rendu, on refait
  /// un rendu avec la dernière valeur (le dernier gagne).
  Future<void> _refresh() async {
    if (_busy) {
      _dirty = true;
      return;
    }
    if (_photo == null || _srcRgba == null) return;
    _busy = true;
    try {
      do {
        _dirty = false;
        final PhotoEngine? photo = _photo;
        final Uint8List? src = _srcRgba;
        if (photo == null || src == null) break;
        if (_split && !identical(_beforeFor, src)) await _ensureBeforeImg();
        final Stopwatch sw = Stopwatch()..start();
        int w = _w, h = _h;
        Uint8List out = src;
        if (!_before) {
          final RenderResult r = await photo.render(_recipeJson());
          out = r.rgba;
          w = r.width;
          h = r.height;
        }
        final int renderMs = sw.elapsedMilliseconds;
        final Histogram? hist = _histVisible ? Histogram.of(out, w, h) : null;
        sw.reset();
        final Completer<ui.Image> done = Completer<ui.Image>();
        ui.decodeImageFromPixels(out, w, h, ui.PixelFormat.rgba8888, done.complete);
        final ui.Image img = await done.future;
        final int imageMs = sw.elapsedMilliseconds;
        if (!mounted) return;
        final ui.Image? old = _shown;
        setState(() {
          _shown = img;
          _hist = hist;
          _renderMs = renderMs;
          _imageMs = imageMs;
          _error = null;
        });
        // On libère l'ancienne image seulement après le dessin de la nouvelle.
        WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
      } while (_dirty);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      _busy = false;
    }
  }

  @override
  void dispose() {
    _dropRaw();
    _photo?.close();
    _shown?.dispose();
    _beforeImg?.dispose();
    for (final ui.Image i in _lookThumbs.values) {
      i.dispose();
    }
    _lookThumbs.clear();
    super.dispose();
  }

  String _fmt(DevelopParam p) {
    final double v = _values[p.key]!;
    if (p.min >= 0) {
      return p.key == 'sharpen_radius'
          ? v.toStringAsFixed(1).replaceAll('.', ',')
          : v.round().toString();
    }
    if (v == 0) return '0';
    final String s = p.key == 'exposure'
        ? v.toStringAsFixed(2)
        : p.key == 'angle'
            ? v.toStringAsFixed(1)
            : v.round().toString();
    return v > 0 ? '+$s' : s.replaceFirst('-', '−');
  }

  void _resetKeys(Iterable<String> keys) {
    setState(() {
      for (final String k in keys) {
        _values[k] = defaultOf(k);
      }
      _before = false;
    });
    _commit();
    _refresh();
  }

  static const List<(String, List<String>)> _basicGroups = <(String, List<String>)>[
    ('BALANCE DES BLANCS', <String>['temperature', 'tint']),
    ('TONALITÉ', <String>['exposure', 'contrast', 'highlights', 'shadows', 'whites', 'blacks']),
    ('PRÉSENCE', <String>['texture', 'clarity', 'dehaze', 'vibrance', 'saturation']),
  ];

  /// Une ligne « libellé, curseur, valeur » : double-toucher = remise à zéro.
  Widget _paramRow(DevelopParam p, bool ready, {Color? color}) {
    Widget slider = Slider(
      value: _values[p.key]!,
      min: p.min,
      max: p.max,
      onChanged: !ready
          ? null
          : (double v) {
              setState(() {
                _values[p.key] = v;
                _before = false;
              });
              _refresh();
            },
      onChangeEnd: !ready ? null : (double _) => _commit(),
    );
    if (color != null) {
      slider = SliderTheme(
        data: SliderTheme.of(context).copyWith(activeTrackColor: color, thumbColor: color),
        child: slider,
      );
    }
    return Row(
      children: <Widget>[
        SizedBox(width: 130, child: Text(p.label)),
        Expanded(
          child: GestureDetector(
            onDoubleTap: !ready
                ? null
                : () {
                    setState(() => _values[p.key] = defaultOf(p.key));
                    _commit();
                    _refresh();
                  },
            child: slider,
          ),
        ),
        SizedBox(
          width: 52,
          child: Text(_fmt(p),
              textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w600)),
        ),
      ],
    );
  }

  Widget _groupTitle(String title, VoidCallback? onReset) {
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 2),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(title,
                style: const TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.5, color: Colors.white60)),
          ),
          TextButton(onPressed: onReset, child: const Text('Réinitialiser')),
        ],
      ),
    );
  }

  /// Catégorie repliable : titre avec chevron (toucher = ouvrir / fermer), « Réinitialiser » visible quand elle est ouverte.
  List<Widget> _section(String id, String title, VoidCallback? onReset, List<Widget> children) {
    final bool open = _opened.contains(id);
    return <Widget>[
      InkWell(
        onTap: () => setState(() {
          if (open) {
            _opened.remove(id);
          } else {
            // Masques : une seule catégorie ouverte à la fois (comme Lightroom).
            if (id.startsWith('m:')) _opened.removeWhere((String o) => o.startsWith('m:'));
            _opened.add(id);
          }
        }),
        child: Padding(
          padding: const EdgeInsets.only(top: 10, bottom: 2),
          child: Row(
            children: <Widget>[
              Icon(open ? Icons.expand_more : Icons.chevron_right, size: 22, color: Colors.white60),
              const SizedBox(width: 2),
              Expanded(
                child: Text(title,
                    style: const TextStyle(
                        fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.5, color: Colors.white60)),
              ),
              if (open) TextButton(onPressed: onReset, child: const Text('Réinitialiser')),
              if (!open) const SizedBox(height: 48),
            ],
          ),
        ),
      ),
      if (open) ...children,
    ];
  }

  /// « Tout replier / Tout déplier » pour une liste de catégories.
  Widget _foldAllBar(List<String> ids) {
    final bool allFolded = ids.every((String i) => !_opened.contains(i));
    return Align(
      alignment: Alignment.centerRight,
      child: TextButton.icon(
        onPressed: () => setState(() => allFolded ? _opened.addAll(ids) : _opened.removeAll(ids)),
        icon: Icon(allFolded ? Icons.unfold_more : Icons.unfold_less, size: 18),
        label: Text(allFolded ? 'Tout déplier' : 'Tout replier'),
      ),
    );
  }

  List<Widget> _basicPanel(bool ready) {
    final Map<String, DevelopParam> byKey = <String, DevelopParam>{
      for (final DevelopParam p in kDevelopParams) p.key: p,
    };
    return <Widget>[
      _foldAllBar(<String>[for (final (String t, List<String> _) in _basicGroups) 'b:$t']),
      for (final (String title, List<String> keys) in _basicGroups)
        ..._section('b:$title', title, ready ? () => _resetKeys(keys) : null, <Widget>[
          for (final String k in keys) _paramRow(byKey[k]!, ready),
        ]),
    ];
  }

  void _applyCurvePreset(int index) {
    final CurvePoints pts = curvePresetPoints(index);
    setState(() {
      if (isIdentityCurve(pts)) {
        _curves.remove(_curveChannel);
      } else {
        _curves[_curveChannel] = pts;
      }
      _before = false;
    });
    _commit();
    _refresh();
  }

  List<Widget> _curvePanel(bool ready) {
    const Map<String, String> names = <String, String>{
      'rvb': 'RVB',
      'red': 'Rouge',
      'green': 'Vert',
      'blue': 'Bleu',
    };
    return <Widget>[
      const SizedBox(height: 8),
      SegmentedButton<String>(
        showSelectedIcon: false,
        segments: <ButtonSegment<String>>[
          for (final MapEntry<String, String> e in names.entries)
            ButtonSegment<String>(value: e.key, label: Text(e.value)),
        ],
        selected: <String>{_curveChannel},
        onSelectionChanged: (Set<String> v) => setState(() => _curveChannel = v.first),
      ),
      const SizedBox(height: 12),
      IgnorePointer(
        ignoring: !ready,
        child: CurveEditor(
          channel: _curveChannel,
          curves: _curves,
          onChanged: (CurvePoints pts) {
            setState(() {
              if (isIdentityCurve(pts)) {
                _curves.remove(_curveChannel);
              } else {
                _curves[_curveChannel] = pts;
              }
              _before = false;
            });
            _refresh();
          },
          onEnd: _commit,
        ),
      ),
      const Padding(
        padding: EdgeInsets.only(top: 8),
        child: Text(
          'Touchez la courbe pour ajouter un point, glissez-le pour le déplacer, '
          'touchez-le deux fois pour le supprimer.',
          style: TextStyle(fontSize: 12, color: Colors.white60),
        ),
      ),
      const Padding(
        padding: EdgeInsets.only(top: 10, bottom: 4),
        child: Text('COURBES PRÊTES À L\'EMPLOI',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.5, color: Colors.white60)),
      ),
      Text('Appliquées au canal ${names[_curveChannel]} ; vous pouvez ensuite les ajuster au doigt.',
          style: const TextStyle(fontSize: 12, color: Colors.white60)),
      const SizedBox(height: 6),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: <Widget>[
          for (int i = 0; i < kCurvePresets.length; i++)
            ActionChip(
              label: Text(kCurvePresets[i].$1),
              onPressed: ready ? () => _applyCurvePreset(i) : null,
            ),
        ],
      ),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: ready && _curves.containsKey(_curveChannel)
              ? () {
                  setState(() => _curves.remove(_curveChannel));
                  _commit();
                  _refresh();
                }
              : null,
          child: Text('Réinitialiser la courbe ${names[_curveChannel]}'),
        ),
      ),
    ];
  }

  /// Applique le préréglage [p] à l'intensité [amount] (0 à 1), à partir de l'état gardé au premier toucher.
  /// Ne touche qu'au « look » (tonalité, couleur, mélangeur, grain, vignetage, courbes, noir et blanc) : jamais au recadrage, aux masques ni aux suppressions.
  void _applyPreset(DevelopPreset p, double amount, {bool snapshot = false}) {
    setState(() {
      if (snapshot || _presetBase == null) {
        _presetBase = Map<String, double>.of(_values);
        _presetBaseCurves = <String, CurvePoints>{
          for (final MapEntry<String, CurvePoints> e in _curves.entries)
            e.key: <List<double>>[for (final List<double> pt in e.value) <double>[pt[0], pt[1]]],
        };
      }
      _presetId = p.id;
      final Map<String, double> base = _presetBase!;
      final Map<String, double> target = presetTargets(p);
      for (final String k in <String>{...kPresetKeys, ...p.values.keys}) {
        final double b = base[k] ?? defaultOf(k);
        final double t = target[k] ?? b;
        final double v = b + (t - b) * amount;
        _values[k] = k == 'exposure' ? (v * 100).round() / 100 : v.roundToDouble();
      }
      _values['bw'] = amount > 0 ? (target['bw'] ?? 0) : (base['bw'] ?? 0);
      _curves.clear();
      if (amount <= 0) {
        _curves.addAll(_presetBaseCurves); // retour à l'état d'avant, courbes comprises
      }
      _curves.addAll(presetCurves(p, amount));
      _presetAmount = amount;
      _before = false;
    });
    _refresh();
  }

  DevelopPreset? get _currentPreset {
    for (final DevelopPreset p in _allLooks) {
      if (p.id == _presetId) return p;
    }
    return null;
  }

  List<DevelopPreset> get _allLooks => <DevelopPreset>[...kPresets, ..._userLooks];

  Future<void> _loadLooks() async {
    final LooksData d = await loadLooks();
    if (!mounted) return;
    setState(() {
      _favLooks = d.favorites;
      _userLooks = d.userLooks;
    });
  }

  void _toggleFav(String id) {
    setState(() {
      if (!_favLooks.remove(id)) _favLooks.add(id);
    });
    saveLooks(_favLooks, _userLooks);
  }

  /// Recette d'une vignette : tout à zéro, sauf le look [p] à pleine intensité (le même résultat que le toucher sur la photo).
  String _thumbRecipe(DevelopPreset p) {
    final Map<String, double> t = presetTargets(p);
    return jsonEncode(<String, dynamic>{
      ...defaultValues(),
      ...t,
      'bw': (t['bw'] ?? 0) > 0.5,
      ...curvesToJson(presetCurves(p, 1)),
    });
  }

  /// Petite copie de la photo (côté long [maxSide]) pour les vignettes.
  (Uint8List, int, int) _thumbSource(Uint8List rgba, int w, int h, int maxSide) {
    final int longSide = math.max(w, h);
    if (longSide <= maxSide) return (rgba, w, h);
    final double k = maxSide / longSide;
    final int tw = math.max(1, (w * k).round()), th = math.max(1, (h * k).round());
    final Uint8List out = Uint8List(tw * th * 4);
    for (int y = 0; y < th; y++) {
      final int y0 = (y * h) ~/ th, y1 = math.max(y0 + 1, ((y + 1) * h) ~/ th);
      for (int x = 0; x < tw; x++) {
        final int x0 = (x * w) ~/ tw, x1 = math.max(x0 + 1, ((x + 1) * w) ~/ tw);
        int r = 0, g = 0, b = 0, n = 0;
        // moyenne de quelques points du bloc (assez pour une vignette)
        final int sy = math.max(1, (y1 - y0) ~/ 3), sx = math.max(1, (x1 - x0) ~/ 3);
        for (int yy = y0; yy < y1; yy += sy) {
          for (int xx = x0; xx < x1; xx += sx) {
            final int i = (yy * w + xx) * 4;
            r += rgba[i];
            g += rgba[i + 1];
            b += rgba[i + 2];
            n++;
          }
        }
        final int o = (y * tw + x) * 4;
        out[o] = r ~/ n;
        out[o + 1] = g ~/ n;
        out[o + 2] = b ~/ n;
        out[o + 3] = 255;
      }
    }
    return (out, tw, th);
  }

  /// Fabrique les vignettes manquantes, une par une, sur une petite copie de la photo ouverte.
  Future<void> _ensureLookThumbs() async {
    final Uint8List? src = _srcRgba;
    if (src == null || _thumbBusy) return;
    if (!identical(_thumbSrc, src)) {
      for (final ui.Image i in _lookThumbs.values) {
        i.dispose();
      }
      _lookThumbs.clear();
      _thumbSrc = src;
    }
    final List<DevelopPreset> todo = <DevelopPreset>[
      for (final DevelopPreset p in _allLooks)
        if (!_lookThumbs.containsKey(p.id)) p,
    ];
    if (todo.isEmpty) return;
    _thumbBusy = true;
    PhotoEngine? eng;
    try {
      final (Uint8List, int, int) small = _thumbSource(src, _w, _h, 240);
      eng = PhotoEngine.open(small.$1, small.$2, small.$3);
      for (final DevelopPreset p in todo) {
        if (!mounted || !identical(_thumbSrc, _srcRgba)) break;
        final RenderResult r = await eng.render(_thumbRecipe(p));
        final Completer<ui.Image> done = Completer<ui.Image>();
        ui.decodeImageFromPixels(r.rgba, r.width, r.height, ui.PixelFormat.rgba8888, done.complete);
        final ui.Image im = await done.future;
        if (!mounted || !identical(_thumbSrc, _srcRgba)) {
          im.dispose();
          break;
        }
        setState(() => _lookThumbs[p.id] = im);
      }
    } catch (_) {
      // pas de vignette : la tuile reste grise, le look s'applique quand même
    } finally {
      eng?.close();
      _thumbBusy = false;
    }
    // des looks ont pu être ajoutés pendant le travail
    if (mounted && _tool == 'presets' && _allLooks.any((DevelopPreset p) => !_lookThumbs.containsKey(p.id))) {
      _ensureLookThumbs();
    }
  }

  /// « Enregistrer mon look » : garde les réglages de look actuels et les courbes sous un nom choisi.
  Future<void> _saveUserLook() async {
    final TextEditingController c = TextEditingController(text: 'Mon look ${_userLooks.length + 1}');
    final String? name = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('Enregistrer mon look'),
        content: TextField(
          controller: c,
          autofocus: true,
          maxLength: 30,
          decoration: const InputDecoration(labelText: 'Nom du look'),
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annuler')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('Enregistrer')),
        ],
      ),
    );
    if (name == null || name.isEmpty || !mounted) return;
    final Map<String, CurvePoints> ch = <String, CurvePoints>{
      for (final MapEntry<String, CurvePoints> e in _curves.entries)
        if (!isIdentityCurve(e.value))
          e.key: <List<double>>[for (final List<double> pt in e.value) <double>[pt[0], pt[1]]],
    };
    final DevelopPreset p = DevelopPreset(
      'u${DateTime.now().millisecondsSinceEpoch}',
      kUserLookGroup,
      name,
      <String, double>{for (final String k in kPresetKeys) k: _values[k] ?? defaultOf(k)},
      channels: ch.isEmpty ? null : ch,
      user: true,
    );
    setState(() {
      _userLooks = <DevelopPreset>[..._userLooks, p];
      _lookFilter = kUserLookGroup;
    });
    await saveLooks(_favLooks, _userLooks);
  }

  Future<void> _deleteUserLook(DevelopPreset p) async {
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: Text('Supprimer « ${p.name} » ?'),
        content: const Text('Seul ce look enregistré disparaît de la liste. Vos photos ne changent pas.'),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Annuler')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Supprimer')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _userLooks = <DevelopPreset>[for (final DevelopPreset x in _userLooks) if (x.id != p.id) x];
      _favLooks.remove(p.id);
      _lookThumbs.remove(p.id)?.dispose();
      if (_lookFilter == kUserLookGroup && _userLooks.isEmpty) _lookFilter = 'Tous';
    });
    await saveLooks(_favLooks, _userLooks);
  }

  Widget _lookTile(DevelopPreset p, double width, bool ready) {
    final bool sel = p.id == _presetId;
    final bool fav = _favLooks.contains(p.id);
    final ui.Image? th = _lookThumbs[p.id];
    final double imgH = width * 0.72;
    return SizedBox(
      width: width,
      child: GestureDetector(
        onTap: ready
            ? () {
                // l'état d'origine est gardé au premier toucher et reste le même d'un look à l'autre
                if (_presetId == null) _presetBase = null;
                _applyPreset(p, 1);
                _commit();
              }
            : null,
        onLongPress: p.user ? () => _deleteUserLook(p) : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Stack(
              children: <Widget>[
                Container(
                  width: width,
                  height: imgH,
                  decoration: BoxDecoration(
                    color: Colors.white10,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: sel ? Colors.amber : Colors.white12, width: sel ? 2.5 : 1),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: th == null
                      ? const Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)))
                      : RawImage(image: th, fit: BoxFit.cover, width: width, height: imgH),
                ),
                Positioned(
                  right: 0,
                  top: 0,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _toggleFav(p.id),
                    child: Padding(
                      padding: const EdgeInsets.all(5),
                      child: Icon(fav ? Icons.star : Icons.star_border, size: 20, color: fav ? Colors.amber : Colors.white70,
                          shadows: const <Shadow>[Shadow(blurRadius: 4, color: Colors.black87)]),
                    ),
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 3, bottom: 8),
              child: Text(p.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, fontWeight: sel ? FontWeight.w700 : FontWeight.w400, color: sel ? Colors.amber : null)),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _presetsPanel(bool ready) {
    final DevelopPreset? current = _currentPreset;
    if (_srcRgba != null && (!identical(_thumbSrc, _srcRgba) || _allLooks.any((DevelopPreset p) => !_lookThumbs.containsKey(p.id)))) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _tool == 'presets') _ensureLookThumbs();
      });
    }
    final List<String> filters = <String>[
      'Tous',
      if (_favLooks.isNotEmpty) 'Favoris',
      ...kPresetGroups,
      if (_userLooks.isNotEmpty) kUserLookGroup,
    ];
    if (!filters.contains(_lookFilter)) _lookFilter = 'Tous';
    final List<DevelopPreset> shown = <DevelopPreset>[
      for (final DevelopPreset p in _allLooks)
        if (_lookFilter == 'Tous' || (_lookFilter == 'Favoris' ? _favLooks.contains(p.id) : p.group == _lookFilter)) p,
    ];
    return <Widget>[
      _groupTitle('LOOKS', ready && current != null
          ? () {
              _applyPreset(current, 0);
              setState(() => _presetId = null);
              _presetBase = null;
              _commit();
            }
          : null),
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: <Widget>[
            for (final String f in filters)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  label: Text(f, style: const TextStyle(fontSize: 12)),
                  selected: _lookFilter == f,
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) => setState(() => _lookFilter = f),
                ),
              ),
          ],
        ),
      ),
      const SizedBox(height: 10),
      if (shown.isEmpty)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 16),
          child: Text('Aucun look ici. Touchez l\u2019étoile d\u2019un look pour le mettre en favori.', style: TextStyle(fontSize: 12, color: Colors.white60)),
        )
      else
        LayoutBuilder(builder: (BuildContext ctx, BoxConstraints bc) {
          const double gap = 8;
          final double w = (bc.maxWidth - gap * 2) / 3;
          return Wrap(
            spacing: gap,
            children: <Widget>[for (final DevelopPreset p in shown) _lookTile(p, w, ready)],
          );
        }),
      if (current != null) ...<Widget>[
        const Divider(),
        _slideRow('Intensité', _presetAmount * 100, 0, 100, '${(_presetAmount * 100).round()} %',
            (double x) => _applyPreset(current, x / 100), () => _commit(), ready),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: Icon(_before ? Icons.visibility : Icons.compare, size: 18),
            label: Text(_before ? 'Revenir au résultat' : 'Voir l\u2019original (avant / après)'),
            onPressed: ready
                ? () {
                    setState(() => _before = !_before);
                    _refresh();
                  }
                : null,
          ),
        ),
      ],
      const SizedBox(height: 6),
      OutlinedButton.icon(
        icon: const Icon(Icons.bookmark_add_outlined, size: 18),
        label: const Text('Enregistrer mon look'),
        onPressed: ready ? _saveUserLook : null,
      ),
      const Padding(
        padding: EdgeInsets.only(top: 6),
        child: Text('Un look règle la tonalité, la couleur, le grain, le vignetage et les courbes. Le recadrage, les masques et les suppressions ne bougent pas. Appui long sur un de vos looks pour le supprimer.',
            style: TextStyle(fontSize: 11, color: Colors.white60)),
      ),
    ];
  }

  List<Widget> _colorPanel(bool ready) {
    final bool bwOn = (_values['bw'] ?? 0) > 0.5;
    final List<DevelopParam> rows = <DevelopParam>[
      for (final DevelopParam p in kHslParams)
        if (p.key.startsWith('hsl_${_hslKind}_')) p,
    ];
    return <Widget>[
      SwitchListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        title: const Text('Noir et blanc'),
        value: bwOn,
        onChanged: ready
            ? (bool on) {
                setState(() {
                  _values['bw'] = on ? 1 : 0;
                  _before = false;
                });
                _commit();
                _refresh();
              }
            : null,
      ),
      if (bwOn) ...<Widget>[
        _groupTitle('MÉLANGE DES CANAUX', ready ? () => _resetKeys(kBwParams.map((DevelopParam p) => p.key)) : null),
        for (final DevelopParam p in kBwParams) _paramRow(p, ready),
        const Padding(
          padding: EdgeInsets.only(top: 2),
          child: Text('En noir et blanc, le mélangeur ne règle plus que la luminance de chaque famille de couleurs.',
              style: TextStyle(fontSize: 11, color: Colors.white60)),
        ),
      ],
      _groupTitle('MÉLANGEUR DE COULEURS',
          ready ? () => _resetKeys(rows.map((DevelopParam p) => p.key)) : null),
      SegmentedButton<String>(
        showSelectedIcon: false,
        segments: <ButtonSegment<String>>[
          for (int i = 0; i < kHslKinds.length; i++)
            ButtonSegment<String>(value: kHslKinds[i], label: Text(kHslKindLabels[i])),
        ],
        selected: <String>{_hslKind},
        onSelectionChanged: (Set<String> v) => setState(() => _hslKind = v.first),
      ),
      const SizedBox(height: 6),
      for (int i = 0; i < rows.length; i++) _paramRow(rows[i], ready, color: Color(0xFF000000 | kHslColorRgb[i])),
    ];
  }

  static const List<(String, List<String>)> _detailGroups = <(String, List<String>)>[
    ('NETTETÉ', <String>['sharpen_amount', 'sharpen_radius', 'sharpen_detail', 'sharpen_masking']),
    ('RÉDUCTION DU BRUIT', <String>[
      'denoise_luma', 'denoise_luma_detail', 'denoise_luma_contrast',
      'denoise_color', 'denoise_color_detail', 'denoise_color_smooth',
    ]),
    ('GRAIN', <String>['grain_amount', 'grain_size', 'grain_roughness']),
    ('VIGNETAGE', <String>['vig_amount', 'vig_mid', 'vig_round', 'vig_feather']),
  ];

  /// Curseur unique « Quantité » (luminosité, et couleur à 80 %) + bouton Auto d'après l'ISO, comme sur le PC.
  void _setDenoiseAmount(double v, {bool end = false}) {
    setState(() {
      _values['denoise_luma'] = v;
      _values['denoise_color'] = (v * kDenoiseColorRatio).roundToDouble().clamp(0, 100);
      _before = false;
    });
    if (end) _commit();
    _refresh();
  }

  List<Widget> _denoiseMacro(bool ready) {
    final double v = _values['denoise_luma']!;
    final String? advice = noiseAdvice(_iso);
    final int? auto = suggestDenoiseAmount(_iso);
    return <Widget>[
      _slideRow('Quantité', v, 0, 100, v.round().toString(), (double x) => _setDenoiseAmount(x.roundToDouble()),
          () => _commit(), ready),
      Align(
        alignment: Alignment.centerLeft,
        child: FilledButton.tonalIcon(
          onPressed: ready && auto != null
              ? () {
                  _setDenoiseAmount(auto.toDouble(), end: true);
                  _say('Réduction du bruit proposée pour ISO ${_iso!.round()} : $auto. Ajustez à l\'œil.');
                }
              : null,
          icon: const Icon(Icons.auto_fix_high),
          label: Text(auto == null ? 'Auto (ISO inconnu)' : 'Auto d\'après l\'ISO ($auto)'),
        ),
      ),
      if (advice != null)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(advice, style: const TextStyle(fontSize: 11, color: Color(0xFFE8B04A))),
        ),
      const Padding(
        padding: EdgeInsets.only(top: 8, bottom: 2),
        child: Text('Réglages détaillés', style: TextStyle(fontSize: 11, color: Colors.white60)),
      ),
    ];
  }

  List<Widget> _detailPanel(bool ready) {
    final Map<String, DevelopParam> byKey = <String, DevelopParam>{
      for (final DevelopParam p in kDetailParams) p.key: p,
    };
    return <Widget>[
      _foldAllBar(<String>[for (final (String t, List<String> _) in _detailGroups) 'd:$t']),
      for (final (String title, List<String> keys) in _detailGroups)
        ..._section('d:$title', title, ready ? () => _resetKeys(keys) : null, <Widget>[
          if (title == 'RÉDUCTION DU BRUIT') ..._denoiseMacro(ready),
          for (final String k in keys) _paramRow(byKey[k]!, ready),
        ]),
    ];
  }

  /// Onglets qui montrent la photo entière et droite (les positions touchées sont celles de la photo d'origine).
  bool _uncropped(String t) => t == 'spots' || t == 'masks';

  void _setTool(String t) {
    final bool redo = _uncropped(t) != _uncropped(_tool) || (_maskZone && t != 'masks');
    final bool hadPending = _rmPending != null && t != 'spots';
    setState(() {
      if (t != 'spots' && _removeAi) _rmExit();
      if (t != 'presets') _presetId = null;
      _tool = t;
      if (t == 'masks' || t == 'spots') _split = false;
      _maskCreateOpen = false;
      if (t != 'masks') {
        _maskDraw = null;
        _maskAttach = false;
        _maskPick = false;
        _brushTool = null;
        _maskZone = false;
      }
    });
    if (hadPending) {
      unawaited(_reopenPhoto());
    } else if (redo) {
      _refresh();
    }
  }

  // -- Masques : dégradés linéaire et radial ---------------------------------------------------
  MaskMap? get _maskSelected =>
      _maskSel >= 0 && _maskSel < _masks.length && isManualMask(_masks[_maskSel]) ? _masks[_maskSel] : null;

  void _maskSet(int i, MaskMap m) {
    if (i < 0 || i >= _masks.length) return;
    setState(() {
      _masks = <MaskMap>[for (int k = 0; k < _masks.length; k++) k == i ? m : _masks[k]];
      _before = false;
    });
  }

  /// Un doigt a tracé un dégradé sur la photo : un nouveau masque, ou une composante de plus du masque choisi.
  void _maskDrawn(String kind, double ax, double ay, double bx, double by) {
    final double aspect = _h == 0 ? 1 : _w / _h;
    final MaskMap? base = _maskAttach ? _maskSelected : null;
    final String name = nextMaskName(_masks, kMaskKindNames[kind]!);
    final MaskMap shape = kind == kLinear
        ? linearFromDrag(name, ax, ay, bx, by, aspect)
        : radialFromDrag(name, ax, ay, bx, by, aspect);
    if (base != null) {
      final MaskMap grown = addComp(base, <String, dynamic>{...?mainComp(shape), 'op': _newOp});
      _maskSet(_maskSel, grown);
      setState(() {
        _compSel = compsOf(grown).length - 1;
        _maskDraw = null;
        _maskAttach = false;
        _maskZone = true; // la zone du masque se voit toujours quand on le crée ou qu'on y ajoute
      });
      _commit();
      _refresh();
      return;
    }
    setState(() {
      _masks = <MaskMap>[..._masks, shape];
      _maskSel = _masks.length - 1;
      _compSel = 0;
      _maskDraw = null;
      _maskAttach = false;
      _before = false;
        _maskZone = true; // la zone du masque se voit toujours quand on le crée ou qu'on y ajoute
    });
    _commit();
    _refresh();
  }

  /// Un nouveau masque : les dégradés se tracent au doigt, les plages se créent tout de suite.
  void _maskNew(String kind) {
    if (kind == kLinear || kind == kRadial) {
      setState(() {
        final bool on = _maskDraw == kind && !_maskAttach;
        _maskDraw = on ? null : kind;
        _maskAttach = false;
        _maskPick = false;
        _brushTool = null;
        _maskPickNew = false;
      });
      return;
    }
    if (kind == kBrush) {
      final MaskMap b = withCompAt(brushMask(nextMaskName(_masks, kMaskKindNames[kBrush]!)), 0, <String, dynamic>{'r': _brushR});
      setState(() {
        _masks = <MaskMap>[..._masks, b];
        _maskSel = _masks.length - 1;
        _compSel = 0;
        _maskDraw = null;
        _maskAttach = false;
        _maskPick = false;
        _maskPickNew = false;
        _brushTool = 'paint';
        _before = false;
        _maskZone = true; // la zone du masque se voit toujours quand on le crée ou qu'on y ajoute
      });
      _commit();
      return;
    }
    if (kind == kColor) {
      // le masque n'est créé qu'au toucher sur la photo : aucune zone « rouge par défaut » avant de choisir
      setState(() {
        _maskPickNew = !(_maskPick && _maskPickNew);
        _maskPick = _maskPickNew;
        _maskDraw = null;
        _maskAttach = false;
      });
      return;
    }
    final MaskMap m = rangeMask(nextMaskName(_masks, kMaskKindNames[kind]!), kind);
    setState(() {
      _masks = <MaskMap>[..._masks, m];
      _maskSel = _masks.length - 1;
      _compSel = 0;
      _maskDraw = null;
      _maskAttach = false;
      _maskPick = false;
      _brushTool = null;
      _maskPickNew = false;
      _before = false;
      _maskZone = true; // la zone du masque se voit toujours quand on le crée ou qu'on y ajoute
    });
    _commit();
  }

  /// Une composante de plus pour le masque choisi, combinée selon [_newOp].
  void _maskAddComp(String kind) {
    final MaskMap? m = _maskSelected;
    if (m == null) return;
    if (kind == kLinear || kind == kRadial) {
      setState(() {
        _maskDraw = kind;
        _maskAttach = true;
        _maskPick = false;
        _brushTool = null;
      });
      return;
    }
    final MaskMap grown = addComp(m, defaultComp(kind, op: _newOp));
    _maskSet(_maskSel, grown);
    setState(() {
      _compSel = compsOf(grown).length - 1;
      _maskDraw = null;
      _maskAttach = false;
      _maskPick = kind == kColor;
      _maskPickNew = false;
      _brushTool = kind == kBrush ? (_newOp == 'subtract' ? 'erase' : 'paint') : null;
      _maskZone = true; // la zone du masque se voit toujours quand on le crée ou qu'on y ajoute
    });
    _commit();
    _refresh();
  }

  void _maskCompOp(int i, String op) {
    final MaskMap? m = _maskSelected;
    if (m == null) return;
    _maskSet(_maskSel, withCompAt(m, i, <String, dynamic>{'op': op}));
    _commit();
    _refresh();
  }

  void _maskCompDelete(int i) {
    final MaskMap? m = _maskSelected;
    if (m == null) return;
    _maskSet(_maskSel, removeCompAt(m, i));
    setState(() {
      _compSel = 0;
      _maskPick = false;
      _brushTool = null;
    });
    _commit();
    _refresh();
  }

  /// Pipette : la teinte (et une saturation minimale) de la couleur touchée sur la photo.
  void _maskPicked(double fx, double fy) {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null) return;
    final (double hue, double sat) = hueSatAt(rgba, _w, _h, fx, fy);
    if (_maskPickNew) {
      final MaskMap made = withCompAt(rangeMask(nextMaskName(_masks, kMaskKindNames[kColor]!), kColor), 0, <String, dynamic>{
        'hue': hue,
        'sat_min': (sat * 0.5).clamp(0.02, 0.5).toDouble(),
      });
      setState(() {
        _masks = <MaskMap>[..._masks, made];
        _maskSel = _masks.length - 1;
        _compSel = 0;
        _maskPick = false;
        _brushTool = null;
        _maskPickNew = false;
        _before = false;
        _maskZone = true; // la zone du masque se voit toujours quand on le crée ou qu'on y ajoute
      });
      _commit();
      _refresh();
      return;
    }
    final MaskMap? m = _maskSelected;
    final Map<String, dynamic>? c = m == null ? null : compAt(m, _compSel);
    if (m == null || c == null || '${c['kind']}' != kColor) return;
    _maskSet(
        _maskSel,
        withCompAt(m, _compSel, <String, dynamic>{
          'hue': hue,
          'sat_min': (sat * 0.5).clamp(0.02, 0.5).toDouble(),
        }));
    setState(() {
      _maskPick = false;
      _maskZone = true;
    });
    _commit();
    _refresh();
  }

  /// « Personnes » : une pastille par personne repérée (une personne = un visage), même quand les corps se touchent.
  Future<void> _maskPersons() async {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || _aiBusy || _w == 0 || _h == 0) return;
    setState(() => _aiBusy = true);
    VisionFaces found = const VisionFaces();
    try {
      found = await VisionBridge.faceParts(rgba, _w, _h);
    } finally {
      if (mounted) setState(() => _aiBusy = false);
    }
    if (!mounted) return;
    final String? error = found.error;
    if (error != null) {
      _say(error);
      return;
    }
    // de gauche à droite
    final List<VisionFace> list = List<VisionFace>.of(found.faces);
    list.sort((VisionFace a, VisionFace b) => (a.x0 + a.x1).compareTo(b.x0 + b.x1));
    final List<ui.Image> thumbs = await _cropThumbs(
      rgba,
      <List<double>>[
        for (final VisionFace f in list) <double>[f.x0, f.y0, f.x1, f.y1],
      ],
      0.35,
    );
    if (!mounted) return;
    setState(() {
      _faces = list;
      _faceImgs = thumbs;
      _facesFor = rgba;
      _selFaces = list.length == 1 ? <int>{0} : <int>{};
      _selParts = <String>{};
    });
    _say(list.length == 1 ? '1 personne repérée.' : '${list.length} personnes repérées : touchez « Toutes » ou une pastille.');
  }

  /// Les pastilles des visages sont-elles à montrer (même photo que celle où on les a cherchés) ?
  bool get _facesShown => _faces.isNotEmpty && identical(_facesFor, _srcRgba) && _faceImgs.length == _faces.length;

  /// Centre du visage [i] : sert d'identifiant du visage dans les masques de ses parties.
  List<double> _faceCenter(int i) => <double>[(_faces[i].x0 + _faces[i].x1) / 2, (_faces[i].y0 + _faces[i].y1) / 2];

  /// La personne [i] figure-t-elle dans un masque déjà créé ?
  bool _faceHasMask(int i) {
    final List<double> c = _faceCenter(i);
    for (final MaskMap m in _masks) {
      final Map<String, dynamic>? comp = mainComp(m);
      if (comp == null || '${comp['kind']}' != kBitmap) continue;
      final Object? ai = comp['ai'];
      if (ai is! Map<String, dynamic>) continue;
      final Object? pts = ai['points'];
      if (pts is! List<dynamic>) continue;
      for (final dynamic q in pts) {
        if (q is List<dynamic> && q.length >= 2 && q[0] is num && q[1] is num && ((q[0] as num) - c[0]).abs() < 1e-4 && ((q[1] as num) - c[1]).abs() < 1e-4) {
          return true;
        }
      }
    }
    return false;
  }

  static const Map<String, String> _kSelParts = <String, String>{
    'person': 'Toute la personne',
    'skin': 'Peau du visage',
    'bodyskin': 'Peau du corps',
    'eyes': 'Yeux',
    'brows': 'Sourcils',
    'lips': 'Lèvres',
    'hair': 'Cheveux',
    'clothes': 'Vêtements',
  };

  /// Rangée de pastilles à la Lightroom : « Toutes les personnes » puis une pastille par personne (plusieurs possibles).
  List<Widget> _faceTiles(TextStyle title, TextStyle hint) {
    final bool all = _selFaces.length == _faces.length;
    const Color on = Color(0xFFF2A33A);
    Widget tile(Widget picture, String label, bool selected, VoidCallback tap) => Padding(
          padding: const EdgeInsets.only(right: 8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: _aiBusy ? null : tap,
            child: Column(
              children: <Widget>[
                Container(
                  height: 72,
                  constraints: const BoxConstraints(minWidth: 56),
                  padding: const EdgeInsets.all(2),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: selected ? on : Colors.transparent, width: 2),
                  ),
                  child: ClipRRect(borderRadius: BorderRadius.circular(8), child: picture),
                ),
                const SizedBox(height: 2),
                Text(label, style: hint),
              ],
            ),
          ),
        );
    return <Widget>[
      Padding(padding: const EdgeInsets.only(top: 10, bottom: 4), child: Text('PERSONNES', style: title)),
      SizedBox(
        height: 94,
        child: ListView(
          scrollDirection: Axis.horizontal,
          children: <Widget>[
            tile(
              const SizedBox(width: 56, child: Center(child: Icon(Icons.groups_outlined, size: 30))),
              'Toutes',
              all,
              () => setState(() => _selFaces = all ? <int>{} : <int>{for (int i = 0; i < _faces.length; i++) i}),
            ),
            for (int i = 0; i < _faces.length; i++)
              tile(
                RawImage(image: _faceImgs[i], fit: BoxFit.contain),
                'Personne ${i + 1}${_faceHasMask(i) ? ' ✓' : ''}',
                _selFaces.contains(i),
                () => setState(() {
                  final Set<int> n = <int>{..._selFaces};
                  if (!n.remove(i)) n.add(i);
                  _selFaces = n;
                }),
              ),
          ],
        ),
      ),
    ];
  }

  /// Cases à cocher (comme Lightroom) puis « Annuler » / « Créer ».
  List<Widget> _facePartChips(TextStyle title, TextStyle hint) {
    final bool ready = _selFaces.isNotEmpty && _selParts.isNotEmpty && !_aiBusy;
    if (_selFaces.isEmpty) {
      return <Widget>[
        Padding(padding: const EdgeInsets.only(top: 4), child: Text('Touchez « Toutes » ou une ou plusieurs pastilles : les cases à cocher apparaissent ensuite.', style: hint)),
      ];
    }
    return <Widget>[
      Padding(padding: const EdgeInsets.only(top: 6, bottom: 4), child: Text('CE QUE LE MASQUE COUVRE', style: title)),
      Wrap(
        children: <Widget>[
          for (final MapEntry<String, String> e in _kSelParts.entries)
            SizedBox(
              width: 170,
              child: CheckboxListTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(e.value),
                value: _selParts.contains(e.key),
                onChanged: _aiBusy
                    ? null
                    : (bool? v) => setState(() {
                          final bool on = v ?? false;
                          Set<String> n = <String>{..._selParts};
                          if (e.key == 'person') {
                            // « Toute la personne » coche (ou décoche) tout le reste
                            n = on ? <String>{..._kSelParts.keys} : <String>{};
                          } else if (on) {
                            n.add(e.key);
                            if (_kSelParts.keys.where((String k) => k != 'person').every(n.contains)) n.add('person');
                          } else {
                            n.remove(e.key);
                            n.remove('person');
                          }
                          _selParts = n;
                        }),
              ),
            ),
        ],
      ),
      Row(
        children: <Widget>[
          TextButton(onPressed: _aiBusy || _selParts.isEmpty ? null : () => setState(() => _selParts = <String>{}), child: const Text('Annuler')),
          const SizedBox(width: 8),
          FilledButton(onPressed: ready ? _createSelection : null, child: const Text('Créer')),
        ],
      ),
      Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Text(
          _selFaces.isEmpty
              ? 'Touchez « Toutes » ou une ou plusieurs pastilles.'
              : 'Un seul masque pour ${_selFaces.length == _faces.length ? 'toutes les personnes' : _selFaces.length == 1 ? 'la personne ${_selFaces.first + 1}' : '${_selFaces.length} personnes'}. Visage : iPadOS ; cheveux, vêtements, peau du corps : modèle MediaPipe (essai). Corps qui se touchent : la silhouette peut inclure le voisin.',
          style: hint,
        ),
      ),
    ];
  }

  /// Plan (pw×ph) d'une partie du visage de la personne [which], ou null si iPadOS ne l'a pas trouvée.
  Uint8List? _facePartPlaneFor(int which, String part, int pw, int ph) {
    final VisionFace face = _faces[which];
    final Map<String, List<double>> marks = <String, List<double>>{
      ...face.parts,
      'box': <double>[face.x0, face.y0, face.x1, face.y1],
    };
    final PartShape? shape = partShape(marks, part);
    if (shape == null) return null;
    return blurPlane(fillShape(pw, ph, shape), pw, ph, (math.max(pw, ph) * 0.003).round().clamp(1, 12).toInt());
  }

  /// Plan (pw×ph) cheveux / vêtements / peau du corps de la personne [which] ; message d'erreur dans [errors] si le modèle échoue.
  Future<Uint8List?> _bodyPartPlaneFor(int which, String part, int pw, int ph, Uint8List rgba, List<String> errors, {bool whole = false}) async {
    final VisionFace face = _faces[which];
    final CropSquare crop = bodyCrop(face.x0, face.y0, face.x1, face.y1, _w, _h, part: part);
    final VisionParts r = await VisionBridge.bodyParts(rgba, _w, _h, crop.x0, crop.y0, crop.side);
    final Uint8List? probs = r.probs;
    final String? error = r.error;
    if (error != null || probs == null) {
      errors.add(error ?? 'Parties du corps indisponibles.');
      return null;
    }
    return bodyPartPlane(
      probs: probs,
      size: r.size,
      cls: kBodyPartClass[part]!,
      crop: crop,
      anchor: partAnchor(part, face.x0, face.y0, face.x1, face.y1, _w, _h),
      pw: pw,
      ph: ph,
      imgW: _w,
      imgH: _h,
      guide: grayPlane(rgba, _w, _h, pw, ph),
      faces: whole
          ? null
          : <List<double>>[
              for (final VisionFace f in _faces) <double>[(f.x0 + f.x1) / 2 * _w, (f.y0 + f.y1) / 2 * _h, (f.x1 - f.x0) * _w],
            ],
      anchors: whole
          ? null
          : <List<double>>[
              for (final VisionFace f in _faces) partAnchor(part, f.x0, f.y0, f.x1, f.y1, _w, _h),
            ],
      rgba: rgba,
      self: whole ? 0 : which,
    );
  }

  /// Silhouettes SAM 2.1 de chaque personne (null si aucune n'est plausible). Deux jeux de points positifs sont essayés (colonne sous le
  /// visage ; épaules), avec des points négatifs sur les autres personnes ; une silhouette n'est gardée que si elle est plausible et ne
  /// recouvre pas celle d'une personne déjà acceptée.
  Future<List<Uint8List?>> _samSilhouettes(int pw, int ph, Uint8List rgba, List<String> errors) async {
    final List<Uint8List?> out = List<Uint8List?>.filled(_faces.length, null);
    final String? e = await VisionBridge.samEncode(rgba, _w, _h, identityHashCode(rgba));
    if (e != null) {
      errors.add(e);
      return out;
    }
    double c01(double v) => v.clamp(0.0, 1.0).toDouble();
    final Uint8List guide = grayPlane(rgba, _w, _h, pw, ph);
    final List<Uint8List> accepted = <Uint8List>[];
    for (int w = 0; w < _faces.length; w++) {
      final VisionFace f = _faces[w];
      final double fw = f.x1 - f.x0, fh = f.y1 - f.y0, cx = (f.x0 + f.x1) / 2, cy = (f.y0 + f.y1) / 2;
      final List<List<double>> neg = <List<double>>[];
      final List<List<double>> others = <List<double>>[];
      for (int k = 0; k < _faces.length; k++) {
        if (k == w) continue;
        final VisionFace g = _faces[k];
        final double gh = g.y1 - g.y0, gx = (g.x0 + g.x1) / 2;
        neg.add(<double>[gx, c01((g.y0 + g.y1) / 2), 0]);
        neg.add(<double>[gx, c01(g.y1 + 0.8 * gh), 0]);
        neg.add(<double>[gx, c01(g.y1 + 1.6 * gh), 0]);
        others.add(<double>[g.x0, g.y0, g.x1, g.y1]);
      }
      final List<List<List<double>>> tries = <List<List<double>>>[
        <List<double>>[
          <double>[cx, c01(cy), 1],
          <double>[cx, c01(f.y1 + 0.9 * fh), 1],
          <double>[cx, c01(f.y1 + 1.8 * fh), 1],
        ],
        <List<double>>[
          <double>[cx, c01(cy), 1],
          <double>[c01(cx - 1.3 * fw), c01(f.y1 + 0.8 * fh), 1],
          <double>[c01(cx + 1.5 * fw), c01(f.y1 + 0.8 * fh), 1],
          <double>[c01(cx + 1.5 * fw), c01(f.y1 + 2.5 * fh), 1],
          <double>[c01(cx + 1.2 * fw), c01(f.y1 + 4 * fh), 1],
        ],
      ];
      for (final List<List<double>> pos in tries) {
        final VisionSam r = await VisionBridge.samDecode(samLimitPoints(<List<double>>[...pos, ...neg]));
        final Float32List? logits = r.logits;
        if (r.error != null || logits == null) {
          errors.add(r.error ?? 'SAM 2.1 : pas de masque.');
          return out;
        }
        final Uint8List sam = samPlane(logits: logits, size: r.size, pw: pw, ph: ph, guide: guide);
        if (samPersonPlausible(sam, pw, ph, <double>[f.x0, f.y0, f.x1, f.y1], others, accepted: accepted)) {
          out[w] = sam;
          accepted.add(sam);
          break;
        }
      }
    }
    return out;
  }

  /// Vêtements de la personne [which] quand le modèle les fond avec ceux des autres : silhouette SAM de la personne si elle est valide ;
  /// sinon, si elle est la seule sans silhouette, la zone commune moins les silhouettes des autres. Rend null dans les autres cas.
  Future<Uint8List?> _clothesFromSil(int which, List<Uint8List?> sils, int pw, int ph, Uint8List rgba, List<String> errors) async {
    final Uint8List? blob = await _bodyPartPlaneFor(which, 'clothes', pw, ph, rgba, errors, whole: true);
    if (blob == null) return null;
    final Uint8List? mine = sils[which];
    final Uint8List out = Uint8List(pw * ph);
    final int rc = (pw * 0.006).round().clamp(2, 12).toInt();
    if (mine != null) {
      for (int i = 0; i < out.length; i++) {
        out[i] = math.min(blob[i], mine[i]);
      }
      return closePlane(out, pw, ph, rc);
    }
    int without = 0;
    for (final Uint8List? s in sils) {
      if (s == null) without++;
    }
    if (without != 1) return null; // plusieurs personnes sans silhouette : la soustraction serait ambiguë
    for (int i = 0; i < out.length; i++) {
      int other = 0;
      for (int k = 0; k < sils.length; k++) {
        final Uint8List? s = sils[k];
        if (k != which && s != null && s[i] > other) other = s[i];
      }
      out[i] = (blob[i] * (255 - other) / 255).round();
    }
    final Uint8List clean = closePlane(cleanPlane(out, pw, ph, (pw * 0.016).round().clamp(3, 40).toInt()), pw, ph, rc);
    final VisionFace f = _faces[which];
    final double faceArea = (f.x1 - f.x0) * pw * (f.y1 - f.y0) * ph;
    int covered = 0;
    for (final int v in clean) {
      if (v > 127) covered++;
    }
    return covered >= 2 * faceArea ? clean : null;
  }

  /// Silhouette de la personne [which] (Vision), rééchantillonnée en pw×ph.
  Future<Uint8List?> _personPlaneFor(int which, int pw, int ph, Uint8List rgba, List<String> errors) async {
    final List<double> c = _faceCenter(which);
    final VisionMaskResult r = await VisionBridge.instanceMask(rgba, _w, _h, person: true, fx: c[0], fy: c[1]);
    final Uint8List? mask = r.mask;
    if (!r.ok || mask == null) {
      errors.add(r.error ?? 'Détourage impossible.');
      return null;
    }
    return resamplePlane(mask, r.width, r.height, pw, ph);
  }

  /// « Créer » : UN masque, réunion des parties cochées pour les personnes cochées.
  Future<void> _createSelection() async {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || _aiBusy || _w == 0 || _h == 0 || _selFaces.isEmpty || _selParts.isEmpty) return;
    final List<int> who = (_selFaces.where((int i) => i >= 0 && i < _faces.length).toList())..sort();
    final List<String> parts = <String>[for (final String k in _kSelParts.keys) if (_selParts.contains(k)) k];
    final double aspect = _w / _h;
    final int pw = aspect >= 1 ? 1024 : (1024 * aspect).round().clamp(64, 1024).toInt();
    final int ph = aspect >= 1 ? (1024 / aspect).round().clamp(64, 1024).toInt() : 1024;
    setState(() => _aiBusy = true);
    try {
      final Uint8List plane = Uint8List(pw * ph);
      final List<String> errors = <String>[];
      final List<String> missing = <String>[];
      List<Uint8List?>? sils;
      for (final int i in who) {
        for (final String part in parts) {
          Uint8List? p;
          if (part == 'person') {
            p = await _personPlaneFor(i, pw, ph, rgba, errors);
          } else if (kFacePartNames.containsKey(part)) {
            p = _facePartPlaneFor(i, part, pw, ph);
          } else {
            p = await _bodyPartPlaneFor(i, part, pw, ph, rgba, errors);
            if (part == 'clothes' && p != null && _faces.length > 1 && !p.any((int v) => v > 127)) {
              sils ??= await _samSilhouettes(pw, ph, rgba, errors);
              p = await _clothesFromSil(i, sils, pw, ph, rgba, errors);
              if (p != null && !p.any((int v) => v > 127)) p = null;
            }
          }
          if (!mounted) return;
          if (p == null) {
            missing.add('${_kSelParts[part]!.toLowerCase()} (personne ${i + 1})');
          } else {
            unionPlanes(plane, p);
          }
        }
      }
      int covered = 0;
      for (final int v in plane) {
        if (v > 127) covered++;
      }
      if (covered == 0) {
        _say(errors.isNotEmpty ? errors.first : 'Rien trouvé pour cette sélection.');
        return;
      }
      final String who0 = who.length == _faces.length && who.length > 1 ? 'Tous' : who.length == 1 ? 'Personne ${who.first + 1}' : 'Personnes ${who.map((int i) => i + 1).join('+')}';
      final String what0 = parts.length == 1 ? _kSelParts[parts.first]! : parts.length == 2 ? parts.map((String k) => _kSelParts[k]!).join(', ') : '${parts.length} parties';
      final String key = maskKey(plane);
      MaskBitmaps.set(key, pw, ph, plane);
      final MaskMap m = bitmapMask(
        name: nextMaskName(_masks, '$who0 · $what0'),
        key: key,
        pngBase64: planeToBase64(plane, pw, ph),
        what: 'face_multi',
      );
      ((m['comps'] as List<dynamic>).first as Map<String, dynamic>)['ai']['points'] = <dynamic>[for (final int i in who) _faceCenter(i)];
      setState(() {
        _masks = <MaskMap>[..._masks, m];
        _maskSel = _masks.length - 1;
        _compSel = 0;
        _maskDraw = null;
        _maskAttach = false;
        _maskPick = false;
        _brushTool = null;
        _before = false;
        _maskZone = true;
        _selParts = <String>{};
      });
      _commit();
      _refresh();
      _say(missing.isEmpty ? 'Masque créé (${(covered * 100 / plane.length).round()} % de l\'image).' : 'Masque créé ; non trouvé : ${missing.join(', ')}.');
    } catch (e) {
      _say('Sélection impossible : $e');
    } finally {
      if (mounted) setState(() => _aiBusy = false);
    }
  }

  /// Quitte la sélection au toucher (à appeler dans un setState) : le calcul SAM en cours est abandonné et les points oubliés.
  void _samLeave() {
    _samEpoch++;
    if (mounted) ScaffoldMessenger.of(context).clearSnackBars();
    _samOn = false;
    _samMask = -1;
    _samPts = <List<double>>[];
    _samCrop = null;
    _samPlaneLast = null;
  }

  /// SAM 2.1 : analyse la photo (une fois), puis chaque toucher sur la photo ajoute un point.
  Future<void> _samStart() async {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || _aiBusy || _w == 0 || _h == 0) return;
    setState(() => _aiBusy = true);
    _say('SAM 2.1 analyse la photo…');
    try {
      final String? error = await VisionBridge.samEncode(rgba, _w, _h, identityHashCode(rgba));
      if (!mounted) return;
      if (error != null) {
        _say(error);
        return;
      }
      setState(() {
        _samOn = true;
        _samAdd = true;
        _samPts = <List<double>>[];
        _samMask = -1;
        _samCrop = null;
        _maskPick = false;
        _maskPickNew = false;
        _maskDraw = null;
        _maskAttach = false;
        _brushTool = null;
      });
      _say('Touchez l\'objet à sélectionner.');
    } catch (e) {
      _say('SAM 2.1 : $e');
    } finally {
      if (mounted) setState(() => _aiBusy = false);
    }
  }

  Future<void> _samTapped(double fx, double fy) async {
    if (_aiBusy || !_samOn || _rmBusy) return;
    if (_removeAi && _rmPending != null) {
      // Nouvel objet touché : le résultat en attente est gardé comme une suppression à part, le nouvel objet est indépendant.
      _rmKeep();
    }
    final List<double>? c = _samCrop;
    if (c != null && (fx < c[0] || fx > c[2] || fy < c[1] || fy > c[3])) {
      // le toucher est hors de la zone relue en gros plan : retour à la vue d'ensemble
      if (!await _samEncodeView(null)) return;
    }
    final int before = _samPts.length;
    _samPts = samLimitPoints(<List<double>>[..._samPts, <double>[fx, fy, _samAdd ? 1.0 : 0.0]]);
    await _samRun();
    if (before >= kSamMaxPoints && mounted) _say('SAM 2.1 accepte $kSamMaxPoints points au plus : le plus ancien est oublié.');
  }

  /// Fait relire à SAM la photo entière (crop null) ou seulement la zone [crop] en gros plan.
  Future<bool> _samEncodeView(List<double>? crop) async {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || _w == 0 || _h == 0) return false;
    setState(() => _aiBusy = true);
    try {
      final int key = crop == null ? identityHashCode(rgba) : Object.hash(identityHashCode(rgba), crop[0], crop[1], crop[2], crop[3]);
      final String? error = await VisionBridge.samEncode(rgba, _w, _h, key, crop: crop);
      if (!mounted) return false;
      if (error != null) {
        _say(error);
        return false;
      }
      _samCrop = crop;
      return true;
    } catch (e) {
      _say('SAM 2.1 : $e');
      return false;
    } finally {
      if (mounted) setState(() => _aiBusy = false);
    }
  }

  /// « Affiner les bords » : SAM relit en gros plan la zone de la sélection, puis le masque est recalculé.
  Future<void> _samRefine() async {
    final Uint8List? plane = _samPlaneLast;
    if (_aiBusy || !_samOn || plane == null || _samPts.isEmpty) return;
    final List<double>? crop = samCropOf(plane, _samPlaneW, _samPlaneH);
    if (crop == null) return;
    if (_samPointsInView(crop).every((List<double> q) => q[2] < 0.5)) {
      _say('Affiner : touchez d\'abord l\'objet (« Dans l\'objet »).');
      return;
    }
    _say('SAM 2.1 relit la zone en gros plan…');
    if (!await _samEncodeView(crop)) return;
    await _samRun();
  }

  List<List<double>> _samPointsInView(List<double>? crop) => crop == null ? _samPts : samPointsInCrop(_samPts, crop);

  Future<void> _samUndo() async {
    if (_aiBusy || _samPts.length < 2) return;
    _samPts = _samPts.sublist(0, _samPts.length - 1);
    await _samRun();
  }

  /// Calcule le masque pour tous les points et le met à la place de celui en cours (ou le crée).
  Future<void> _samRun() async {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || _samPts.isEmpty || _w == 0 || _h == 0) return;
    final int epoch = _samEpoch;
    setState(() => _aiBusy = true);
    try {
      final List<double>? crop = _samCrop;
      final VisionSam r = await VisionBridge.samDecode(_samPointsInView(crop));
      if (!mounted || epoch != _samEpoch) return; // on a quitté la sélection au toucher pendant le calcul
      final Float32List? logits = r.logits;
      final String? error = r.error;
      if (error != null || logits == null) {
        _say(error ?? 'SAM 2.1 : pas de masque.');
        return;
      }
      final double aspect = _w / _h;
      final int pw = aspect >= 1 ? 1024 : (1024 * aspect).round().clamp(64, 1024).toInt();
      final int ph = aspect >= 1 ? (1024 / aspect).round().clamp(64, 1024).toInt() : 1024;
      final Uint8List plane = samPlane(logits: logits, size: r.size, pw: pw, ph: ph, guide: grayPlane(rgba, _w, _h, pw, ph), crop: crop);
      _samPlaneLast = plane;
      _samPlaneW = pw;
      _samPlaneH = ph;
      int covered = 0;
      for (final int v in plane) {
        if (v > 127) covered++;
      }
      if (covered == 0) {
        _say('Rien n\'est sélectionné ici : touchez l\'objet.');
        return;
      }
      if (_removeAi && _samProtect) {
        // Objet à garder : s'ajoute aux protections déjà validées, la zone à retirer ne change pas.
        final Uint8List? prev = _rmProtectDone;
        final Uint8List union = prev != null && prev.length == plane.length ? Uint8List.fromList(prev) : Uint8List(plane.length);
        for (int i = 0; i < plane.length; i++) {
          if (plane[i] > 127) union[i] = 255;
        }
        setState(() {
          _rmProtect = union;
          _rmPw = pw;
          _rmPh = ph;
          _rmInfo = 'Objet protégé : ${(covered * 100 / plane.length).toStringAsFixed(1)} % de l\'image (en vert), il ne sera pas effacé.';
        });
        unawaited(_rmMakeArea());
        return;
      }
      if (_removeAi) {
        // « Supprimer (IA) » : la zone sert à la reconstruction, aucun masque n'est créé.
        setState(() {
          _rmPlane = plane;
          _rmHas = true;
          _rmPw = pw;
          _rmPh = ph;
          _rmInfo = 'Zone : ${(covered * 100 / plane.length).toStringAsFixed(1)} % de l\'image.';
        });
        unawaited(_rmMakeArea());
        return;
      }
      final String key = maskKey(plane);
      MaskBitmaps.set(key, pw, ph, plane);
      final bool existing = _samMask >= 0 && _samMask < _masks.length;
      final MaskMap old = existing ? _masks[_samMask] : <String, dynamic>{};
      MaskMap m = bitmapMask(
        name: existing ? '${old['name']}' : nextMaskName(_masks, 'Sélection'),
        key: key,
        pngBase64: planeToBase64(plane, pw, ph),
        what: 'sam',
      );
      ((m['comps'] as List<dynamic>).first as Map<String, dynamic>)['ai']['points'] = <dynamic>[
        for (final List<double> q in _samPts) List<double>.of(q),
      ];
      if (existing) {
        m = <String, dynamic>{...m, 'enabled': old['enabled'], 'invert': old['invert'], 'amount': old['amount'], 'adj': old['adj']};
      }
      setState(() {
        if (existing) {
          final int at = _samMask;
          _masks = <MaskMap>[for (int k = 0; k < _masks.length; k++) k == at ? m : _masks[k]];
        } else {
          _masks = <MaskMap>[..._masks, m];
          _samMask = _masks.length - 1;
        }
        _maskSel = _samMask;
        _compSel = 0;
        _before = false;
        _maskZone = true;
      });
      _commit();
      _refresh();
      _say('Sélection : ${(covered * 100 / plane.length).round()} % de l\'image (${_samPts.length} point${_samPts.length > 1 ? 's' : ''}).');
    } catch (e) {
      _say('SAM 2.1 : $e');
    } finally {
      if (mounted) setState(() => _aiBusy = false);
    }
  }

  /// Les points du masque choisi s'il a été fait par SAM (pour le reprendre), sinon null.
  List<List<double>>? get _samEditablePoints {
    final MaskMap? m = _maskSelected;
    final Map<String, dynamic>? c = m == null ? null : mainComp(m);
    if (c == null || '${c['kind']}' != kBitmap) return null;
    return samPointsOf(c['ai']);
  }

  /// « Modifier la sélection » : reprend un masque SAM avec ses points, pour en ajouter ou en retirer.
  Future<void> _samEdit() async {
    final Uint8List? rgba = _srcRgba;
    final List<List<double>>? pts = _samEditablePoints;
    if (rgba == null || pts == null || _aiBusy || _w == 0 || _h == 0 || _maskSel < 0) return;
    final int at = _maskSel;
    setState(() => _aiBusy = true);
    _say('SAM 2.1 prépare la photo…');
    try {
      final String? error = await VisionBridge.samEncode(rgba, _w, _h, identityHashCode(rgba));
      if (!mounted) return;
      if (error != null) {
        _say(error);
        return;
      }
      setState(() {
        _samOn = true;
        _samAdd = true;
        _samPts = <List<double>>[for (final List<double> q in pts) List<double>.of(q)];
        _samMask = at;
        _samCrop = null;
        _samPlaneLast = null;
        _maskPick = false;
        _maskPickNew = false;
        _maskDraw = null;
        _maskAttach = false;
        _brushTool = null;
        _maskZone = true;
      });
      _say('Touchez la photo pour ajouter ou retirer une zone.');
    } catch (e) {
      _say('SAM 2.1 : $e');
    } finally {
      if (mounted) setState(() => _aiBusy = false);
    }
  }

  /// Bouton « Objet au toucher », puis ses choix quand la sélection au toucher est en cours.
  List<Widget> _samBlock(TextStyle title, TextStyle hint, bool ready) {
    if (!_samOn) return const <Widget>[];
    return <Widget>[
      const SizedBox(height: 8),
      Text('OBJET AU TOUCHER', style: title),
      const SizedBox(height: 4),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: <Widget>[
          ChoiceChip(label: const Text('+ Dans l\'objet'), selected: _samAdd, onSelected: (_) => setState(() => _samAdd = true)),
          ChoiceChip(label: const Text('− En dehors'), selected: !_samAdd, onSelected: (_) => setState(() => _samAdd = false)),
          ActionChip(avatar: const Icon(Icons.center_focus_strong_outlined, size: 18), label: Text(_samCrop == null ? 'Affiner les bords' : 'Bords affinés (relire)'), onPressed: _aiBusy || _samPts.isEmpty ? null : _samRefine),
          ActionChip(label: const Text('Annuler le dernier point'), onPressed: _aiBusy || _samPts.length < 2 ? null : _samUndo),
          ActionChip(avatar: const Icon(Icons.check, size: 18), label: const Text('Terminé'), onPressed: _aiBusy ? null : () => setState(() => _samOn = false)),
        ],
      ),
      Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Text(
          _samPts.isEmpty
              ? 'Touchez l\'objet sur la photo.'
              : '${_samPts.length} point${_samPts.length > 1 ? 's' : ''}. Touchez encore pour ajouter une zone (« Dans l\'objet ») ou en retirer une (« En dehors »), puis « Terminé ».',
          style: hint,
        ),
      ),
    ];
  }

  /// Petites images (120 px de haut) de la photo recadrée sur chaque cadre [x0, y0, x1, y1] (fractions), élargi de [margin].
  Future<List<ui.Image>> _cropThumbs(Uint8List rgba, List<List<double>> boxes, double margin) async {
    const int th = 120;
    final List<ui.Image> out = <ui.Image>[];
    for (final List<double> b in boxes) {
      final double mx = (b[2] - b[0]) * margin, my = (b[3] - b[1]) * margin;
      final int sx0 = ((b[0] - mx) * _w).floor().clamp(0, _w - 1).toInt();
      final int sy0 = ((b[1] - my) * _h).floor().clamp(0, _h - 1).toInt();
      final int sx1 = ((b[2] + mx) * _w).ceil().clamp(sx0 + 1, _w).toInt();
      final int sy1 = ((b[3] + my) * _h).ceil().clamp(sy0 + 1, _h).toInt();
      final int cw = sx1 - sx0, ch = sy1 - sy0;
      final int tw = (cw * th / ch).round().clamp(24, 240).toInt();
      final Uint8List px = Uint8List(tw * th * 4);
      for (int y = 0; y < th; y++) {
        final int sy = sy0 + (y * ch ~/ th);
        for (int x = 0; x < tw; x++) {
          final int sx = sx0 + (x * cw ~/ tw);
          final int s = (sy * _w + sx) * 4, d = (y * tw + x) * 4;
          px[d] = rgba[s];
          px[d + 1] = rgba[s + 1];
          px[d + 2] = rgba[s + 2];
          px[d + 3] = 255;
        }
      }
      final Completer<ui.Image> done = Completer<ui.Image>();
      ui.decodeImageFromPixels(px, tw, th, ui.PixelFormat.rgba8888, done.complete);
      out.add(await done.future);
    }
    return out;
  }

  /// Masque d'IA par Vision (iPadOS) : le sujet, l'arrière-plan (le sujet inversé) ou les personnes.
  Future<void> _maskAi(String what, {double? fx, double? fy, String? base}) async {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || _aiBusy || _w == 0 || _h == 0) return;
    setState(() => _aiBusy = true);
    try {
      final VisionMaskResult r = await VisionBridge.instanceMask(rgba, _w, _h, person: what == 'person', fx: fx, fy: fy);
      if (!mounted) return;
      final Uint8List? mask = r.mask;
      if (!r.ok || mask == null) {
        _say(r.error ?? 'Détourage impossible.');
        return;
      }
      final (Uint8List, int, int) fit = fitPlane(mask, r.width, r.height);
      int covered = 0;
      for (final int v in fit.$1) {
        if (v > 127) covered++;
      }
      if (covered == 0) {
        _say('Aucun sujet repéré par iPadOS.');
        return;
      }
      final String key = maskKey(fit.$1);
      MaskBitmaps.set(key, fit.$2, fit.$3, fit.$1);
      final bool inEngine = MaskBitmaps.has(key);
      final int pct = (covered * 100 / fit.$1.length).round();
      _say(inEngine ? 'Zone repérée : $pct % de l\'image.' : 'Zone repérée ($pct % de l\'image) mais refusée par le moteur.');
      final MaskMap m = bitmapMask(
        name: nextMaskName(_masks, base ?? kAiNames[what]!),
        key: key,
        pngBase64: planeToBase64(fit.$1, fit.$2, fit.$3),
        what: what,
        invert: what == 'background',
      );
      if (fx != null && fy != null) {
        // on garde le point de la personne : sa pastille retrouve ainsi son masque
        final Map<String, dynamic> c0 = (m['comps'] as List<dynamic>).first as Map<String, dynamic>;
        (c0['ai'] as Map<String, dynamic>)['points'] = <dynamic>[
          <double>[fx, fy]
        ];
      }
      setState(() {
        _masks = <MaskMap>[..._masks, m];
        _maskSel = _masks.length - 1;
        _compSel = 0;
        _maskDraw = null;
        _maskAttach = false;
        _maskPick = false;
        _brushTool = null;
        _before = false;
        _maskZone = true; // la sélection s'affiche tout de suite en rouge ; l'interrupteur « Voir la zone du masque » la retire
      });
      _commit();
      _refresh();
    } catch (e) {
      _say('Détourage impossible : $e');
    } finally {
      if (mounted) setState(() => _aiBusy = false);
    }
  }

  /// Rayon du pinceau montré à l'écran : celui de la composante pinceau choisie, sinon celui de départ.
  double get _effBrushR {
    final MaskMap? m = _maskSelected;
    final Map<String, dynamic>? c = m == null ? null : compAt(m, _compSel);
    if (c != null && '${c['kind']}' == kBrush && c['r'] is num) return (c['r'] as num).toDouble();
    return _brushR;
  }

  /// Un trait de pinceau (peindre ou gommer) : va dans la composante pinceau choisie, sinon dans une nouvelle.
  void _maskStroke(List<List<double>> raw) {
    final String? tool = _brushTool;
    if (tool == null || raw.isEmpty) return;
    final bool erase = tool == 'erase';
    final String op = erase ? 'subtract' : 'add';
    final double aspect = _h == 0 ? 1 : _w / _h;
    final MaskMap? sel = _maskSelected;
    MaskMap base;
    int ci = 0;
    final bool fresh = sel == null;
    if (sel == null) {
      if (erase) {
        _say('Choisissez d\'abord le masque à gommer.');
        return;
      }
      base = withCompAt(brushMask(nextMaskName(_masks, kMaskKindNames[kBrush]!)), 0, <String, dynamic>{'r': _brushR});
    } else {
      base = sel;
      final Map<String, dynamic>? c = compAt(sel, _compSel);
      final String cop = c == null ? '' : '${c['op']}';
      final bool fits = c != null && '${c['kind']}' == kBrush && (erase ? cop == 'subtract' : (cop == 'add' || cop == 'intersect'));
      if (fits) {
        ci = _compSel;
      } else {
        // même taille que le dernier pinceau du masque
        Map<String, dynamic>? last;
        for (final Map<String, dynamic> cc in compsOf(sel)) {
          if ('${cc['kind']}' == kBrush) last = cc;
        }
        final Map<String, dynamic> nc = defaultComp(kBrush, op: op);
        nc['r'] = last != null && last['r'] is num ? last['r'] : _brushR;
        if (last != null && last['feather'] is num) nc['feather'] = last['feather'];
        base = addComp(sel, nc);
        ci = compsOf(base).length - 1;
      }
    }
    final double r = ((compAt(base, ci)?['r'] as num?) ?? _brushR).toDouble();
    final MaskMap done = addStrokePoints(base, ci, densifyStroke(raw, aspect, r));
    setState(() {
      if (fresh) {
        _masks = <MaskMap>[..._masks, done];
        _maskSel = _masks.length - 1;
      } else {
        _masks = <MaskMap>[for (int k = 0; k < _masks.length; k++) k == _maskSel ? done : _masks[k]];
      }
      _compSel = ci;
      _before = false;
    });
    _commit();
    _refresh();
  }

  /// Une poignée du masque choisi est déplacée.
  void _maskEdit(Map<String, dynamic> changes) {
    final MaskMap? m = _maskSelected;
    if (m == null) return;
    _maskSet(_maskSel, withCompAt(m, _compSel, changes));
    if (!maskIsNeutral(m) || _maskZone) _refresh();
  }

  void _maskEditEnd() {
    _commit();
    final MaskMap? m = _maskSelected;
    if (m != null && (!maskIsNeutral(m) || _maskZone)) _refresh();
  }

  void _maskAdj(String key, double v) {
    final MaskMap? m = _maskSelected;
    if (m == null) return;
    if (_maskZone) setState(() => _maskZone = false); // on règle : on veut voir l'effet, plus la zone
    _maskSet(_maskSel, withAdj(m, key, v));
    _refresh();
  }

  void _maskResetKeys(Iterable<String> keys) {
    final MaskMap? start = _maskSelected;
    if (start == null) return;
    MaskMap m = start;
    for (final String k in keys) {
      m = withAdj(m, k, 0);
    }
    _maskSet(_maskSel, m);
    _commit();
    _refresh();
  }

  void _maskField(String key, Object? v) {
    final MaskMap? m = _maskSelected;
    if (m == null) return;
    _maskSet(_maskSel, <String, dynamic>{...m, key: v});
    _refresh();
  }

  void _maskDelete() {
    final int i = _maskSel;
    if (_maskSelected == null) return;
    if (mounted) ScaffoldMessenger.of(context).clearSnackBars();
    setState(() {
      _samLeave();
      _masks = <MaskMap>[for (int k = 0; k < _masks.length; k++) if (k != i) _masks[k]];
      _maskSel = -1;
      _compSel = 0;
      _before = false;
    });
    _commit();
    _refresh();
  }

  void _maskDuplicate() {
    final MaskMap? m = _maskSelected;
    if (m == null) return;
    final int at = _maskSel + 1;
    setState(() {
      _samLeave();
      _masks = <MaskMap>[..._masks.sublist(0, at), duplicateMask(m), ..._masks.sublist(at)];
      _maskSel = at;
      _compSel = 0;
      _before = false;
    });
    _commit();
    _refresh();
  }

  Future<void> _maskRename() async {
    final MaskMap? m = _maskSelected;
    if (m == null) return;
    final int i = _maskSel;
    final TextEditingController c = TextEditingController(text: '${m['name'] ?? ''}');
    final String? name = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('Nom du masque'),
        content: TextField(controller: c, autofocus: true, onSubmitted: (String v) => Navigator.pop(ctx, v)),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annuler')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('OK')),
        ],
      ),
    );
    c.dispose();
    if (name == null || name.trim().isEmpty || !mounted || i >= _masks.length) return;
    _maskSet(i, <String, dynamic>{..._masks[i], 'name': name.trim()});
    _commit();
  }

  Widget _maskSlider(String label, double value, double min, double max, int decimals, ValueChanged<double> onChanged,
      {required VoidCallback onEnd, double reset = 0}) {
    return Row(
      children: <Widget>[
        SizedBox(width: 130, child: Text(label)),
        Expanded(
          child: GestureDetector(
            onDoubleTap: () {
              onChanged(reset);
              onEnd();
            },
            child: Slider(
              value: value.clamp(min, max).toDouble(),
              min: min,
              max: max,
              onChanged: onChanged,
              onChangeEnd: (double _) => onEnd(),
            ),
          ),
        ),
        SizedBox(
          width: 52,
          child: Text(value.toStringAsFixed(decimals),
              textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w600)),
        ),
      ],
    );
  }

  static const Map<String, String> _kindShort = <String, String>{
    kLinear: 'Linéaire',
    kRadial: 'Radial',
    kLuminance: 'Luminosité',
    kColor: 'Couleur',
    kBrush: 'Pinceau',
  };

  static IconData _kindIcon(String kind) => kind == kBitmap
      ? Icons.auto_awesome
      : kind == kBrush
      ? Icons.brush
      : kind == kRadial
      ? Icons.radio_button_unchecked
      : kind == kLuminance
          ? Icons.brightness_6_outlined
          : kind == kColor
              ? Icons.colorize
              : Icons.gradient;

  List<Widget> _masksPanel(bool ready) {
    final List<int> idx = <int>[
      for (int i = 0; i < _masks.length; i++)
        if (isManualMask(_masks[i])) i,
    ];
    final MaskMap? sel = _maskSelected;
    final List<Map<String, dynamic>> comps = sel == null ? const <Map<String, dynamic>>[] : compsOf(sel);
    final int cs = comps.isEmpty ? 0 : _compSel.clamp(0, comps.length - 1).toInt();
    final Map<String, dynamic>? comp = comps.isEmpty ? null : comps[cs];
    final String ckind = comp == null ? '' : '${comp['kind']}';
    double num0(String k, double d) => comp != null && comp[k] is num ? (comp[k] as num).toDouble() : d;
    const TextStyle hint = TextStyle(fontSize: 12, color: Colors.white60);
    const TextStyle title =
        TextStyle(fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.5, color: Colors.white60);
    final String guide = _aiBusy
        ? 'Détourage en cours par iPadOS…'
        : _brushTool != null
        ? (_brushTool == 'erase'
            ? 'Passez le doigt sur la photo pour effacer une partie du masque.'
            : 'Passez le doigt sur la photo pour peindre la zone à retoucher.')
        : _maskPick
        ? (_maskPickNew
            ? 'Touchez sur la photo la couleur à cibler : le masque sera créé à cet endroit.'
            : 'Touchez sur la photo la couleur à cibler.')
        : _maskDraw == kLinear
            ? 'Posez le doigt là où l\'effet est plein, glissez jusqu\'où il s\'arrête, puis levez le doigt.'
            : _maskDraw == kRadial
                ? 'Posez le doigt au centre, glissez jusqu\'au bord, puis levez le doigt.'
                : '';
    return <Widget>[
      if (_facesShown) ..._faceTiles(title, hint),
      if (_facesShown) ..._facePartChips(title, hint),
      if (idx.isEmpty && !_samOn)
        const Padding(
          padding: EdgeInsets.only(top: 12),
          child: Text('Pas encore de masque : touchez « Nouveau masque » sur la photo.', style: hint),
        ),
      ..._samBlock(title, hint, ready),
      if (guide.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 6), child: Text(guide, style: hint)),
      if (idx.isNotEmpty) ...<Widget>[
        const Padding(padding: EdgeInsets.only(top: 14, bottom: 2), child: Text('MASQUES', style: title)),
        for (final int i in idx)
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            selected: i == _maskSel,
            selectedColor: const Color(0xFFF2A33A),
            leading: Icon(_kindIcon(maskKind(_masks[i]))),
            title: Text('${_masks[i]['name'] ?? ''}',
                style: TextStyle(color: _masks[i]['enabled'] == false ? Colors.white38 : null)),
            trailing: IconButton(
              tooltip: _masks[i]['enabled'] == false ? 'Réactiver ce masque' : 'Désactiver ce masque',
              icon: Icon(_masks[i]['enabled'] == false ? Icons.visibility_off_outlined : Icons.visibility_outlined),
              onPressed: () {
                _maskSet(i, <String, dynamic>{..._masks[i], 'enabled': _masks[i]['enabled'] == false});
                _commit();
                _refresh();
              },
            ),
            onTap: () => setState(() {
              if (_samOn && i != _samMask) _samLeave();
              _maskSel = i;
              _compSel = 0;
              _maskDraw = null;
              _maskAttach = false;
              _maskPick = false;
              _brushTool = null;
            }),
          ),
      ],
      if (sel != null && comp != null) ...<Widget>[
        const Divider(height: 20),
        Row(
          children: <Widget>[
            Expanded(
              child: Text('${sel['name'] ?? ''}', maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            ),
            PopupMenuButton<String>(
              tooltip: 'Renommer, dupliquer, supprimer',
              icon: const Icon(Icons.more_horiz),
              onSelected: (String v) {
                if (v == 'rename') _maskRename();
                if (v == 'dup') _maskDuplicate();
                if (v == 'del') _maskDelete();
              },
              itemBuilder: (BuildContext context) => const <PopupMenuEntry<String>>[
                PopupMenuItem<String>(value: 'rename', child: Text('Renommer')),
                PopupMenuItem<String>(value: 'dup', child: Text('Dupliquer')),
                PopupMenuItem<String>(value: 'del', child: Text('Supprimer ce masque')),
              ],
            ),
          ],
        ),
        if (!_samOn && _samEditablePoints != null)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: _aiBusy ? null : _samEdit,
              icon: const Icon(Icons.touch_app_outlined, size: 18),
              label: const Text('Modifier la sélection au toucher'),
            ),
          ),
        // Peindre / Gommer : seulement pour un masque pinceau ou d'IA (les poignées d'un dégradé se déplacent toutes seules ;
        // pour peindre sur un autre masque, on ajoute une composante « Pinceau »).
        if (comps.any((Map<String, dynamic> c) => '${c['kind']}' == kBrush || '${c['kind']}' == kBitmap)) ...<Widget>[
          const SizedBox(height: 6),
          SegmentedButton<String>(
            showSelectedIcon: false,
            emptySelectionAllowed: true,
            segments: const <ButtonSegment<String>>[
              ButtonSegment<String>(value: 'paint', label: Text('Peindre'), icon: Icon(Icons.brush)),
              ButtonSegment<String>(value: 'erase', label: Text('Gommer'), icon: Icon(Icons.cleaning_services_outlined)),
            ],
            selected: <String>{if (_brushTool != null) _brushTool!},
            onSelectionChanged: (Set<String> v) => setState(() {
              _brushTool = v.isEmpty ? null : v.first;
              _maskDraw = null;
              _maskAttach = false;
              _maskPick = false;
            }),
          ),
        ],
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: const Text('Inverser le masque'),
          value: sel['invert'] == true,
          onChanged: (bool v) {
            _maskField('invert', v);
            _commit();
          },
        ),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: const Text('Voir la zone du masque'),
          subtitle: const Text('Rouge = zone touchée par le masque (la photo garde vos réglages).', style: hint),
          value: _maskZone,
          onChanged: (bool v) {
            setState(() => _maskZone = v);
            _refresh();
          },
        ),
        _maskSlider('Opacité', ((sel['amount'] as num?) ?? 100).toDouble(), 0, 100, 0,
            (double v) => _maskField('amount', v), onEnd: _commit, reset: 100),
        const Padding(padding: EdgeInsets.only(top: 14, bottom: 2), child: Text('RÉGLAGES DE LA PHOTO DANS CE MASQUE', style: title)),
        if (maskIsNeutral(sel))
          const Padding(
            padding: EdgeInsets.only(bottom: 6),
            child: Text('Tant que tous les réglages ci-dessous sont à zéro, le masque ne change rien à la photo.', style: hint),
          ),
        for (final (String gt, List<LocalParam> params) in kLocalGroups)
          ..._section('m:$gt', gt, () => _maskResetKeys(params.map((LocalParam p) => p.key)), <Widget>[
            for (final LocalParam p in params)
              _maskSlider(p.label, adjOf(sel, p.key), p.min, p.max, p.decimals, (double v) => _maskAdj(p.key, v),
                  onEnd: _commit),
          ]),
        const Divider(height: 24),
        Builder(builder: (BuildContext context) {
          final bool shapeOpen = (_maskShapeOpen ?? !comps.every((Map<String, dynamic> c) => '${c['kind']}' == kBitmap));
          return ExpansionTile(
            key: ValueKey<String>('shape-$_maskSel-$shapeOpen'),
            initiallyExpanded: shapeOpen,
            onExpansionChanged: (bool v) => _maskShapeOpen = v,
            tilePadding: EdgeInsets.zero,
            childrenPadding: EdgeInsets.zero,
            shape: const Border(),
            collapsedShape: const Border(),
            title: const Text('FORME DU MASQUE (avancé)', style: title),
            subtitle: const Text('Où le masque s\'applique : zones, ajouter / soustraire, taille, contour.', style: hint),
            children: <Widget>[
        const Padding(padding: EdgeInsets.only(top: 14, bottom: 2), child: Text('ZONES DU MASQUE (empilées)', style: title)),
        for (int i = 0; i < comps.length; i++)
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            selected: i == cs,
            selectedColor: const Color(0xFFF2A33A),
            leading: Icon(_kindIcon('${comps[i]['kind']}')),
            title: Text(kMaskKindNames['${comps[i]['kind']}'] ?? '${comps[i]['kind']}'),
            subtitle: i == 0 ? null : Text(kOpNames['${comps[i]['op']}'] ?? 'Ajouter'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (i > 0)
                  PopupMenuButton<String>(
                    tooltip: 'Façon de combiner',
                    icon: const Icon(Icons.swap_vert),
                    onSelected: (String op) => _maskCompOp(i, op),
                    itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                      for (final MapEntry<String, String> e in kOpNames.entries)
                        PopupMenuItem<String>(value: e.key, child: Text(e.value)),
                    ],
                  ),
                if (comps.length > 1)
                  IconButton(
                    tooltip: 'Retirer cette composante',
                    icon: const Icon(Icons.close),
                    onPressed: () => _maskCompDelete(i),
                  ),
              ],
            ),
            onTap: () => setState(() {
              _compSel = i;
              _maskPick = false;
              _brushTool = null;
              _maskDraw = null;
              _maskAttach = false;
            }),
          ),
        const SizedBox(height: 6),
        const Text('Ajouter une composante', style: hint),
        const SizedBox(height: 4),
        SegmentedButton<String>(
          showSelectedIcon: false,
          segments: <ButtonSegment<String>>[
            for (final MapEntry<String, String> e in kOpNames.entries)
              ButtonSegment<String>(value: e.key, label: Text(e.value)),
          ],
          selected: <String>{_newOp},
          onSelectionChanged: (Set<String> v) => setState(() => _newOp = v.first),
        ),
        Wrap(
          spacing: 8,
          children: <Widget>[
            for (final String k in <String>[kLinear, kRadial, kBrush, kLuminance, kColor])
              ActionChip(
                avatar: Icon(_kindIcon(k), size: 18),
                label: Text(_kindShort[k]!),
                onPressed: ready ? () => _maskAddComp(k) : null,
              ),
          ],
        ),
        if (ckind == kRadial) ...<Widget>[
          const SizedBox(height: 6),
          _maskSlider('Contour progressif', num0('feather', 0.5) * 100, 0, 100, 0,
              (double v) => _maskEdit(<String, dynamic>{'feather': v / 100}), onEnd: _maskEditEnd, reset: 50),
          _maskSlider('Angle', num0('angle', 0), -90, 90, 0,
              (double v) => _maskEdit(<String, dynamic>{'angle': v}), onEnd: _maskEditEnd),
        ],
        if (ckind == kBitmap) ...<Widget>[
          const SizedBox(height: 6),
          const Text('Zone calculée par iPadOS à partir de la photo.', style: hint),
          _maskSlider('Agrandir / réduire', num0('grow', 0) * 100, -100, 100, 0,
              (double v) => _maskEdit(<String, dynamic>{'grow': v / 100}), onEnd: _maskEditEnd),
        ],
        if (ckind == kBrush) ...<Widget>[
          const SizedBox(height: 6),
          _maskSlider('Taille', num0('r', kBrushDefaultR) * 1000, 1, 100, 0, (double v) {
            _brushR = v / 1000;
            _maskEdit(<String, dynamic>{'r': v / 1000});
          }, onEnd: _maskEditEnd, reset: kBrushDefaultR * 1000),
          _maskSlider('Contour progressif', num0('feather', 0.5) * 100, 0, 100, 0,
              (double v) => _maskEdit(<String, dynamic>{'feather': v / 100}), onEnd: _maskEditEnd, reset: 50),
          _maskSlider('Agrandir / réduire', num0('grow', 0) * 100, -100, 100, 0,
              (double v) => _maskEdit(<String, dynamic>{'grow': v / 100}), onEnd: _maskEditEnd),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () {
                _maskEdit(<String, dynamic>{'stroke': <List<double>>[]});
                _commit();
                _refresh();
              },
              icon: const Icon(Icons.layers_clear_outlined, size: 18),
              label: const Text('Effacer le tracé de cette composante'),
            ),
          ),
        ],
        if (ckind == kLuminance) ...<Widget>[
          const SizedBox(height: 6),
          _maskSlider('Tons les plus sombres', num0('lo', 0) * 100, 0, 100, 0,
              (double v) => _maskEdit(<String, dynamic>{'lo': v / 100}), onEnd: _maskEditEnd),
          _maskSlider('Tons les plus clairs', num0('hi', 1) * 100, 0, 100, 0,
              (double v) => _maskEdit(<String, dynamic>{'hi': v / 100}), onEnd: _maskEditEnd, reset: 100),
          _maskSlider('Lissage', num0('smooth', 0.3) * 100, 0, 100, 0,
              (double v) => _maskEdit(<String, dynamic>{'smooth': v / 100}), onEnd: _maskEditEnd, reset: 30),
        ],
        if (ckind == kColor) ...<Widget>[
          const SizedBox(height: 6),
          Row(
            children: <Widget>[
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: HSVColor.fromAHSV(1, num0('hue', 0).clamp(0, 360).toDouble(), 1, 1).toColor(),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.white24),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => setState(() {
                    _maskPick = !_maskPick;
                    _maskPickNew = false;
                    _maskDraw = null;
                    _maskAttach = false;
                  }),
                  icon: const Icon(Icons.colorize, size: 18),
                  label: Text(_maskPick ? 'Touchez la couleur sur la photo' : 'Pipette : choisir sur la photo'),
                ),
              ),
            ],
          ),
          _maskSlider('Teinte visée', num0('hue', 0), 0, 360, 0,
              (double v) => _maskEdit(<String, dynamic>{'hue': v}), onEnd: _maskEditEnd),
          _maskSlider('Étendue', num0('hue_range', 30), 5, 90, 0,
              (double v) => _maskEdit(<String, dynamic>{'hue_range': v}), onEnd: _maskEditEnd, reset: 30),
          _maskSlider('Saturation minimale', num0('sat_min', 0.1) * 100, 0, 100, 0,
              (double v) => _maskEdit(<String, dynamic>{'sat_min': v / 100}), onEnd: _maskEditEnd, reset: 10),
        ],
            ],
          );
        }),
      ],
    ];
  }

  // -- Supprimer : retouches de taches ---------------------------------------------------------
  void _spotsChanged() {
    _commit();
    _refresh();
  }

  void _addSpot(double fx, double fy) {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null) return;
    try {
      double x = fx, y = fy, r = _spotSize * 0.0005;
      if (_spotSnap) {
        final (double, double, double)? f = RetouchTools.refine(rgba, _w, _h, fx, fy, r);
        if (f != null) {
          x = f.$1;
          y = f.$2;
          r = f.$3;
        } else {
          _say('Aucune tache nette près du touché : taille réglée utilisée.');
        }
      }
      final (double sx, double sy) = RetouchTools.suggestSource(rgba, _w, _h, x, y, r);
      _spots = <Spot>[
        ..._spots,
        newSpot(x: x, y: y, r: r, sx: sx, sy: sy, mode: _spotMode, feather: _spotFeather / 100, opacity: _spotOpacity / 100),
      ];
      _spotSel = _spots.length - 1;
      _before = false;
      _spotsChanged();
    } catch (e) {
      _say('Retouche impossible : $e');
    }
  }

  void _strokeDone(List<List<double>> pts) {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || pts.isEmpty) return;
    try {
      final double r = _spotSize * 0.0005;
      final (double sx, double sy) = RetouchTools.suggestSource(rgba, _w, _h, pts.first[0], pts.first[1], r);
      _spots = <Spot>[
        ..._spots,
        newSpot(
            x: pts.first[0], y: pts.first[1], r: r, sx: sx, sy: sy, mode: _spotMode,
            feather: _spotFeather / 100, opacity: _spotOpacity / 100, stroke: pts),
      ];
      _spotSel = _spots.length - 1;
      _before = false;
      _spotsChanged();
    } catch (e) {
      _say('Retouche impossible : $e');
    }
  }

  /// Déplace la retouche (`target`, un trait se déplace d'un bloc) ou sa zone copiée (`source`) : rendu en direct,
  /// une seule étape d'annulation à la fin du geste.
  void _moveSpot(int i, String which, double fx, double fy) {
    if (i < 0 || i >= _spots.length) return;
    final Spot s = Map<String, dynamic>.of(_spots[i]);
    if (which == 'target') {
      final double dx = fx - (s['x'] as num).toDouble(), dy = fy - (s['y'] as num).toDouble();
      final List<dynamic>? stroke = s['stroke'] as List<dynamic>?;
      if (stroke != null) {
        s['stroke'] = <List<double>>[
          for (final Object? p in stroke)
            <double>[((p as List<dynamic>)[0] as num).toDouble() + dx, (p[1] as num).toDouble() + dy],
        ];
      }
      s['x'] = fx;
      s['y'] = fy;
    } else {
      s['sx'] = fx;
      s['sy'] = fy;
    }
    setState(() {
      _spots = <Spot>[for (int k = 0; k < _spots.length; k++) k == i ? s : _spots[k]];
      _before = false;
    });
    _refresh();
  }

  /// Change un réglage de la retouche choisie (sans retouche choisie : réglage de la prochaine).
  void _spotField(String field, Object value, {bool end = false}) {
    final int i = _spotSel;
    if (i < 0 || i >= _spots.length) return;
    final Spot s = Map<String, dynamic>.of(_spots[i])..[field] = value;
    setState(() {
      _spots = <Spot>[for (int k = 0; k < _spots.length; k++) k == i ? s : _spots[k]];
      _before = false;
    });
    if (end) {
      _spotsChanged();
    } else {
      _refresh();
    }
  }

  void _spotDelete() {
    if (_spotSel < 0 || _spotSel >= _spots.length) return;
    setState(() {
      _spots = <Spot>[for (int k = 0; k < _spots.length; k++) if (k != _spotSel) _spots[k]];
      _spotSel = -1;
    });
    _spotsChanged();
  }

  void _spotsClear() {
    if (_spots.isEmpty) return;
    setState(() {
      _spots = <Spot>[];
      _spotSel = -1;
    });
    _spotsChanged();
  }

  Future<void> _dustFind() async {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || _dustBusy) return;
    final int token = _rawToken;
    final String key = _key;
    setState(() => _dustBusy = true);
    try {
      final List<Map<String, dynamic>> found = await RetouchTools.detectDust(rgba, _w, _h);
      if (!mounted || key != _key || token != _rawToken) return;
      setState(() => _dust = found);
    } catch (e) {
      _say('La recherche a échoué : $e');
    } finally {
      if (mounted) setState(() => _dustBusy = false);
    }
  }

  void _dustApply() {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || _dust == null) return;
    final List<Map<String, dynamic>> kept = keptDust(_dust!, _spots, _dustSens.round(), _w, _h);
    if (kept.isEmpty) return;
    try {
      final List<Spot> added = <Spot>[];
      for (final Map<String, dynamic> d in kept) {
        final double x = (d['x'] as num).toDouble(), y = (d['y'] as num).toDouble(), r = (d['r'] as num).toDouble();
        final (double sx, double sy) = RetouchTools.suggestSource(rgba, _w, _h, x, y, r);
        added.add(<String, dynamic>{...newSpot(x: x, y: y, r: r, sx: sx, sy: sy), 'auto': true});
      }
      setState(() {
        _spots = <Spot>[..._spots, ...added];
        _spotSel = -1;
        _before = false;
      });
      _spotsChanged();
    } catch (e) {
      _say('Correction impossible : $e');
    }
  }

  void _dustRemove() {
    if (!_spots.any((Spot s) => s['auto'] == true)) return;
    setState(() {
      _spots = <Spot>[for (final Spot s in _spots) if (s['auto'] != true) s];
      _spotSel = -1;
    });
    _spotsChanged();
  }

  // -- Supprimer : yeux rouges et reflets d'animaux ---------------------------------------------
  /// Le curseur « Force » reprend l'opacité des corrections d'yeux présentes (fichier ouvert, annuler/rétablir).
  void _syncEyesStrength() {
    final List<MaskMap> eyes = _eyeMasks;
    _eyesStrength = eyes.isEmpty ? 100 : ((eyes.first['amount'] as num?)?.toDouble() ?? 100);
  }

  List<MaskMap> get _eyeMasks => <MaskMap>[
        for (final MaskMap m in _masks)
          if (isEyeMask(m)) m,
      ];

  Future<void> _eyesFix() async {
    final Uint8List? rgba = _srcRgba;
    if (rgba == null || _eyesBusy) return;
    final int token = _rawToken;
    final String key = _key;
    setState(() {
      _eyesBusy = true;
      _eyesMsg = '';
    });
    try {
      final List<Map<String, dynamic>> seen = await RetouchTools.detectEyes(rgba, _w, _h);
      if (!mounted || key != _key || token != _rawToken) return;
      final (List<Map<String, dynamic>> fresh, int weak) = freshEyes(seen, _masks);
      if (fresh.isEmpty) {
        final String pale = weak > 0 ? ' ($weak reflet${weak > 1 ? 's' : ''} trop pâle${weak > 1 ? 's' : ''} ignoré${weak > 1 ? 's' : ''})' : '';
        setState(() {
          _eyesMsg = seen.length > weak
              ? 'Les yeux trouvés sont déjà corrigés.'
              : weak > 0
                  ? 'Aucune pupille nettement colorée trouvée$pale.'
                  : 'Aucune pupille colorée trouvée.';
        });
        return;
      }
      final List<MaskMap> added = <MaskMap>[];
      final int base = _eyeMasks.length;
      for (final Map<String, dynamic> e in fresh) {
        added.add(eyeMask(e, _eyesStrength / 100, '$kEyeMaskPrefix${e['hue']} ${base + added.length + 1}'));
      }
      final int n = added.length;
      setState(() {
        _masks = <MaskMap>[..._masks, ...added];
        _before = false;
        _eyesMsg = '$n œil${n > 1 ? 's' : ''} corrigé${n > 1 ? 's' : ''} : vérifiez sur la photo.';
      });
      _commit();
      _refresh();
    } catch (e) {
      _say('La recherche des yeux a échoué : $e');
    } finally {
      if (mounted) setState(() => _eyesBusy = false);
    }
  }

  /// Le curseur « Force » règle l'opacité de toutes les corrections d'yeux déjà faites.
  void _eyesStrengthChanged(double v) {
    setState(() {
      _eyesStrength = v;
      _masks = <MaskMap>[
        for (final MaskMap m in _masks)
          if (isEyeMask(m)) <String, dynamic>{...m, 'amount': v} else m,
      ];
      _before = false;
    });
    if (_eyeMasks.isNotEmpty) _refresh();
  }

  void _eyesStrengthEnd() {
    if (_eyeMasks.isEmpty) return;
    _commit();
    _refresh();
  }

  void _eyesRemove() {
    if (_eyeMasks.isEmpty) return;
    setState(() {
      _masks = <MaskMap>[
        for (final MaskMap m in _masks)
          if (!isEyeMask(m)) m,
      ];
      _eyesMsg = 'Corrections retirées.';
      _samLeave();
      _maskSel = -1; // les indices des masques ont pu changer
      _before = false;
    });
    _commit();
    _refresh();
  }

  Widget _slideRow(String label, double value, double min, double max, String shown,
      ValueChanged<double> onChanged, VoidCallback onEnd, bool ready) {
    return Row(
      children: <Widget>[
        SizedBox(width: 112, child: Text(label, style: const TextStyle(fontSize: 13))),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            onChanged: ready ? onChanged : null,
            onChangeEnd: ready ? (double _) => onEnd() : null,
          ),
        ),
        SizedBox(width: 46, child: Text(shown, textAlign: TextAlign.end, style: const TextStyle(fontSize: 12))),
      ],
    );
  }

  List<Widget> _spotsPanel(bool ready) {
    if (_removeAi) return _removeAiPanel(ready);
    final Spot? sel = _spotSel >= 0 && _spotSel < _spots.length ? _spots[_spotSel] : null;
    final String mode = sel != null ? '${sel['mode']}' : _spotMode;
    final double size = sel != null ? (sel['r'] as num).toDouble() / 0.0005 : _spotSize;
    final double feather = sel != null ? (sel['feather'] as num).toDouble() * 100 : _spotFeather;
    final double opacity = sel != null ? (sel['opacity'] as num).toDouble() * 100 : _spotOpacity;
    final int autoCount = _spots.where((Spot s) => s['auto'] == true).length;
    final int kept = _dust == null ? 0 : keptDust(_dust!, _spots, _dustSens.round(), _w, _h).length;
    return <Widget>[
      SegmentedButton<bool>(
        showSelectedIcon: false,
        segments: const <ButtonSegment<bool>>[
          ButtonSegment<bool>(value: false, label: Text('Taches')),
          ButtonSegment<bool>(value: true, label: Text('Objet (IA)')),
        ],
        selected: const <bool>{false},
        onSelectionChanged: (Set<bool> v) {
          if (v.first && ready) unawaited(_rmEnter());
        },
      ),
      const SizedBox(height: 8),
      _groupTitle('RETOUCHE DE TACHES', ready && _spots.isNotEmpty ? _spotsClear : null),
      Text(
        _spots.isEmpty
            ? 'Touchez une tache pour la retirer.'
            : '${_spots.length} retouche${_spots.length > 1 ? 's' : ''}'
                '${sel != null ? ' · une est choisie : glissez le cercle ou la zone copiée' : ''}',
        style: const TextStyle(fontSize: 12, color: Colors.white70),
      ),
      const SizedBox(height: 4),
      const Text(
        'Pincez avec deux doigts pour zoomer et déplacer la photo (ou boutons + / − sur la photo).',
        style: TextStyle(fontSize: 11, color: Colors.white54),
      ),
      const SizedBox(height: 8),
      SegmentedButton<bool>(
        showSelectedIcon: false,
        segments: const <ButtonSegment<bool>>[
          ButtonSegment<bool>(value: false, label: Text('Toucher'), icon: Icon(Icons.touch_app_outlined)),
          ButtonSegment<bool>(value: true, label: Text('Pinceau'), icon: Icon(Icons.brush_outlined)),
        ],
        selected: <bool>{_spotBrush},
        onSelectionChanged: (Set<bool> v) => setState(() => _spotBrush = v.first),
      ),
      const SizedBox(height: 8),
      SegmentedButton<String>(
        showSelectedIcon: false,
        segments: const <ButtonSegment<String>>[
          ButtonSegment<String>(value: 'heal', label: Text('Corriger')),
          ButtonSegment<String>(value: 'clone', label: Text('Cloner')),
        ],
        selected: <String>{mode == 'clone' ? 'clone' : 'heal'},
        onSelectionChanged: (Set<String> v) {
          if (sel != null) {
            _spotField('mode', v.first, end: true);
          } else {
            setState(() => _spotMode = v.first);
          }
        },
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        dense: true,
        title: const Text('Ajuster sur la tache'),
        subtitle: const Text('Centre et dimensionne la retouche sur la tache touchée', style: TextStyle(fontSize: 11)),
        value: _spotSnap,
        onChanged: (bool v) => setState(() => _spotSnap = v),
      ),
      _slideRow('Taille', size, 1, 200, size.round().toString(), (double v) {
        if (sel != null) {
          _spotField('r', v * 0.0005);
        } else {
          setState(() => _spotSize = v);
        }
      }, () {
        if (sel != null) _spotsChanged();
      }, ready),
      _slideRow('Bord progressif', feather, 0, 100, feather.round().toString(), (double v) {
        if (sel != null) {
          _spotField('feather', v / 100);
        } else {
          setState(() => _spotFeather = v);
        }
      }, () {
        if (sel != null) _spotsChanged();
      }, ready),
      _slideRow('Opacité', opacity, 0, 100, opacity.round().toString(), (double v) {
        if (sel != null) {
          _spotField('opacity', v / 100);
        } else {
          setState(() => _spotOpacity = v);
        }
      }, () {
        if (sel != null) _spotsChanged();
      }, ready),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: ready && sel != null ? _spotDelete : null,
          icon: const Icon(Icons.delete_outline),
          label: const Text('Supprimer la retouche choisie'),
        ),
      ),
      _groupTitle('POUSSIÈRE AUTOMATIQUE', null),
      FilledButton.tonalIcon(
        onPressed: ready && !_dustBusy ? _dustFind : null,
        icon: _dustBusy
            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.search),
        label: Text(_dustBusy ? 'Recherche en cours…' : 'Chercher la poussière'),
      ),
      if (_dust != null) ...<Widget>[
        const SizedBox(height: 6),
        Text(
          _dust!.isEmpty
              ? 'Aucune poussière trouvée.'
              : '${_dust!.length} trouvée${_dust!.length > 1 ? 's' : ''} · $kept à corriger avec cette sensibilité'
                  '${autoCount > 0 ? ' · $autoCount déjà corrigée${autoCount > 1 ? 's' : ''}' : ''}',
          style: const TextStyle(fontSize: 12, color: Colors.white70),
        ),
        _slideRow('Sensibilité', _dustSens, 0, 100, _dustSens.round().toString(),
            (double v) => setState(() => _dustSens = v), () {}, ready),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text('Afficher les repères bleus'),
          value: _dustShow,
          onChanged: (bool v) => setState(() => _dustShow = v),
        ),
        Row(
          children: <Widget>[
            Expanded(
              child: FilledButton(
                onPressed: ready && kept > 0 ? _dustApply : null,
                child: Text(kept > 0 ? 'Corriger $kept tache${kept > 1 ? 's' : ''}' : 'Rien à corriger'),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(onPressed: ready && autoCount > 0 ? _dustRemove : null, child: const Text('Retirer')),
          ],
        ),
      ],
      _groupTitle('YEUX ROUGES ET REFLETS D\'ANIMAUX', null),
      const Text(
        'Cherche les pupilles colorées (rouges chez les personnes, vertes, jaunes ou bleues chez les animaux) et leur retire la couleur ; le petit reflet blanc reste.',
        style: TextStyle(fontSize: 12, color: Colors.white70),
      ),
      const SizedBox(height: 6),
      FilledButton.tonalIcon(
        onPressed: ready && !_eyesBusy ? _eyesFix : null,
        icon: _eyesBusy
            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.remove_red_eye_outlined),
        label: Text(_eyesBusy ? 'Recherche en cours…' : 'Corriger les yeux'),
      ),
      if (_eyesMsg.isNotEmpty) ...<Widget>[
        const SizedBox(height: 6),
        Text(_eyesMsg, style: const TextStyle(fontSize: 12, color: Colors.white70)),
      ],
      if (_eyeMasks.isNotEmpty) ...<Widget>[
        _slideRow('Force', _eyesStrength, 0, 100, _eyesStrength.round().toString(), _eyesStrengthChanged, _eyesStrengthEnd, ready),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: ready ? _eyesRemove : null,
            icon: const Icon(Icons.delete_outline),
            label: Text('Retirer les ${_eyeMasks.length} correction${_eyeMasks.length > 1 ? 's' : ''}'),
          ),
        ),
      ],
    ];
  }

  bool get _lensOn => _sidecar.extra['lens_profile'] is Map;

  void _setLensProfile(bool on) {
    final Map<String, dynamic> extra = Map<String, dynamic>.of(_sidecar.extra);
    if (on && _lensCandidate != null) {
      extra['lens_profile'] = _lensCandidate;
    } else {
      extra.remove('lens_profile');
    }
    setState(() {
      _sidecar = SidecarData(_sidecar.values, extra);
      _before = false;
    });
    _commit();
    _refresh();
  }

  List<Widget> _lensPanel(bool ready) {
    final String detected = _raw == null
        ? 'Ouvrez un fichier RAW : l\'objectif est lu dans la photo.'
        : _lensName == null
            ? 'Objectif non indiqué dans la photo : aucun profil possible.'
            : 'Objectif détecté : $_lensName'
                '${_lensFocal != null ? ' (${_lensFocal!.round()} mm' : ''}'
                '${_lensAperture != null && _lensAperture! > 0 ? ' · f/${_lensAperture!.toStringAsFixed(1)}' : ''}'
                '${_lensFocal != null ? ')' : ''}.';
    final String found = _raw == null || _lensName == null
        ? ''
        : _lensCandidate != null
            ? 'Profil trouvé : ${describeLensProfile(_lensCandidate!)}.'
            : 'Aucun profil pour « $_lensName ».';
    final List<String> manual = <String>[for (final DevelopParam p in kLensParams) p.key];
    return <Widget>[
      _groupTitle('PROFIL AUTOMATIQUE', null),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Appliquer le profil de l\'objectif'),
        subtitle: Text('$detected\n$found', style: const TextStyle(fontSize: 12)),
        value: _lensOn,
        onChanged: ready && _lensCandidate != null ? _setLensProfile : null,
      ),
      _groupTitle('CORRECTIONS MANUELLES', ready ? () => _resetKeys(manual) : null),
      for (final DevelopParam p in kLensParams) _paramRow(p, ready),
    ];
  }

  Widget _toolButton(String id, IconData icon, String label, {required VoidCallback? onTap}) {
    final bool on = _tool == id && !_cropMode;
    final Color fg = on ? const Color(0xFFF2A33A) : Colors.white70;
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Container(
        width: 68,
        height: 68,
        decoration: BoxDecoration(
          color: on ? const Color(0xFF33291A) : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Icon(icon, color: fg, size: 26),
            const SizedBox(height: 4),
            Text(label, style: TextStyle(color: fg, fontSize: 11, fontWeight: FontWeight.w600)),
          ],
        ),
      ),
    );
  }

  List<Widget> _tools(bool ready) => <Widget>[
        _toolButton('basic', Icons.tune, 'Basique', onTap: _cropMode ? null : () => _setTool('basic')),
        _toolButton('curve', Icons.show_chart, 'Courbe', onTap: _cropMode ? null : () => _setTool('curve')),
        _toolButton('color', Icons.palette_outlined, 'Couleur', onTap: _cropMode ? null : () => _setTool('color')),
        _toolButton('presets', Icons.filter_vintage_outlined, 'Looks', onTap: _cropMode ? null : () => _setTool('presets')),
        _toolButton('detail', Icons.change_history_outlined, 'Détail', onTap: _cropMode ? null : () => _setTool('detail')),
        _toolButton('lens', Icons.lens_outlined, 'Objectif', onTap: _cropMode ? null : () => _setTool('lens')),
        _toolButton('masks', Icons.gradient, 'Masques', onTap: _cropMode ? null : () => _setTool('masks')),
        _toolButton('spots', Icons.healing, 'Supprimer', onTap: _cropMode ? null : () => _setTool('spots')),
        _toolButton('crop', Icons.crop, 'Recadrer', onTap: ready && !_cropMode ? _enterCrop : null),
      ];

  // -- Carte « Masque » sur la photo : Nouveau masque, Ajouter, Soustraire ------------------------
  List<PopupMenuEntry<String>> _cardItems({required bool withAi}) {
    PopupMenuItem<String> it(String v, IconData icon, String label) => PopupMenuItem<String>(
          value: v,
          child: Row(children: <Widget>[Icon(icon, size: 20), const SizedBox(width: 10), Text(label)]),
        );
    return <PopupMenuEntry<String>>[
      it('sam', Icons.touch_app_outlined, 'Au toucher (IA)'),
      if (withAi) ...<PopupMenuEntry<String>>[
        it('subject', Icons.person_outline, kAiNames['subject']!),
        it('background', Icons.landscape_outlined, kAiNames['background']!),
        it('person', Icons.groups_outlined, kAiNames['person']!),
      ],
      it(kBrush, _kindIcon(kBrush), _kindShort[kBrush]!),
      it(kLinear, _kindIcon(kLinear), _kindShort[kLinear]!),
      it(kRadial, _kindIcon(kRadial), _kindShort[kRadial]!),
      it(kLuminance, _kindIcon(kLuminance), _kindShort[kLuminance]!),
      it(kColor, _kindIcon(kColor), _kindShort[kColor]!),
    ];
  }

  void _cardNew(String v) {
    if (v == 'sam') {
      _samStart();
    } else if (v == 'subject' || v == 'background') {
      _maskAi(v);
    } else if (v == 'person') {
      _maskPersons();
    } else {
      _maskNew(v);
    }
  }

  /// « Ajouter à la zone » ou « Soustraire » : une composante de plus pour le masque choisi.
  void _cardCombine(String op, String v) {
    setState(() => _newOp = op);
    if (v == 'sam') {
      _samEdit().then((_) {
        if (mounted) setState(() => _samAdd = op == 'add');
      });
      return;
    }
    _maskAddComp(v);
  }

  Widget _cardButton(String label, IconData icon, {bool primary = false}) => Container(
        padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 6),
        decoration: BoxDecoration(
          color: primary ? const Color(0xFF33291A) : null,
          border: Border.all(color: primary ? const Color(0xFFF2A33A) : Colors.white24),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Icon(icon, size: 18, color: primary ? const Color(0xFFF2A33A) : null),
            const SizedBox(width: 6),
            Flexible(child: Text(label, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: primary ? const Color(0xFFF2A33A) : null))),
          ],
        ),
      );

  /// Fenêtre « Créer un masque » (comme Lightroom) : une ligne par façon de créer un masque ; la pastille ambre marque celles qui utilisent l'IA.
  Widget _createMaskPanel() {
    Widget row(String v, IconData icon, String label, {bool ai = false}) => Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Material(
            color: Colors.white10,
            borderRadius: BorderRadius.circular(8),
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: _aiBusy
                  ? null
                  : () {
                      setState(() => _maskCreateOpen = false);
                      _cardNew(v);
                    },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
                child: Row(
                  children: <Widget>[
                    Icon(icon, size: 20, color: Colors.white70),
                    const SizedBox(width: 12),
                    Expanded(child: Text(label, style: const TextStyle(fontSize: 15))),
                    if (ai)
                      const Icon(Icons.circle, size: 8, color: Color(0xFFF2A33A), semanticLabel: 'Utilise l\'IA'),
                  ],
                ),
              ),
            ),
          ),
        );
    return Container(
      width: 290,
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
      decoration: BoxDecoration(
        color: const Color(0xF21E1E21),
        border: Border.all(color: Colors.white24),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Padding(
            padding: EdgeInsets.only(left: 4, bottom: 2),
            child: Text('Créer un masque', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          ),
          row('sam', Icons.touch_app_outlined, 'Objet au toucher', ai: true),
          row('subject', Icons.person_outline, kAiNames['subject']!, ai: true),
          row('background', Icons.landscape_outlined, kAiNames['background']!, ai: true),
          row('person', Icons.groups_outlined, kAiNames['person']!, ai: true),
          const SizedBox(height: 8),
          row(kBrush, _kindIcon(kBrush), _kindShort[kBrush]!),
          row(kLinear, _kindIcon(kLinear), _kindShort[kLinear]!),
          row(kRadial, _kindIcon(kRadial), _kindShort[kRadial]!),
          const SizedBox(height: 8),
          row(kColor, _kindIcon(kColor), _kindShort[kColor]!),
          row(kLuminance, _kindIcon(kLuminance), _kindShort[kLuminance]!),
        ],
      ),
    );
  }

  Widget _maskCard() {
    if (!_maskCardOpen) {
      return Material(
        color: const Color(0xE61C1C1E),
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: () => setState(() => _maskCardOpen = true),
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: <Widget>[Icon(Icons.gradient, size: 18), SizedBox(width: 6), Text('Masque', style: TextStyle(fontSize: 13))]),
          ),
        ),
      );
    }
    final MaskMap? sel = _maskSelected;
    final bool canSam = sel != null && _samEditablePoints != null && !_samOn;
    return Container(
      width: 168,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: const Color(0xE61C1C1E),
        border: Border.all(color: Colors.white24),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Expanded(child: Text('Masque', style: TextStyle(fontSize: 12, color: Colors.white60))),
              InkWell(
                onTap: () => setState(() => _maskCardOpen = false),
                child: const Padding(padding: EdgeInsets.all(2), child: Icon(Icons.expand_less, size: 20, color: Colors.white60)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: _aiBusy ? null : () => setState(() => _maskCreateOpen = !_maskCreateOpen),
            child: _cardButton('Nouveau masque', _maskCreateOpen ? Icons.close : Icons.add, primary: true),
          ),
          if (sel != null) ...<Widget>[
            const SizedBox(height: 6),
            PopupMenuButton<String>(
              tooltip: 'Ajouter à la zone',
              enabled: !_aiBusy,
              onSelected: (String v) => _cardCombine('add', v),
              itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                for (final PopupMenuEntry<String> e in _cardItems(withAi: false))
                  if (!(e is PopupMenuItem<String> && e.value == 'sam' && !canSam)) e,
              ],
              child: _cardButton('Ajouter à la zone', Icons.add),
            ),
            const SizedBox(height: 6),
            PopupMenuButton<String>(
              tooltip: 'Soustraire de la zone',
              enabled: !_aiBusy,
              onSelected: (String v) => _cardCombine('subtract', v),
              itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                for (final PopupMenuEntry<String> e in _cardItems(withAi: false))
                  if (!(e is PopupMenuItem<String> && e.value == 'sam' && !canSam)) e,
              ],
              child: _cardButton('Soustraire', Icons.remove),
            ),
            const SizedBox(height: 4),
            Text('Masque : ${sel['name'] ?? ''}', maxLines: 1, overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center, style: const TextStyle(fontSize: 11, color: Colors.white60)),
          ],
        ],
      ),
    );
  }

  /// La photo, avec l'histogramme en haut à droite (ou sa pastille quand il est masqué).
  Widget _photoStack() {
    final bool splitting = _split && _beforeImg != null && identical(_beforeFor, _srcRgba) && _shown != null && !_cropMode;
    final Widget area = splitting ? _splitView() : _photoArea();
    if (_shown == null || _cropMode) return area;
    return Stack(
      children: <Widget>[
        Positioned.fill(child: area),
        Positioned(top: 12, left: 12, child: _infoBubble()),
        Positioned(
          top: 12,
          right: 12,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _histVisible
                  ? HistogramView(data: _hist, luminosity: _histLum, onMode: _setHistMode, onHide: () => _setHistVisible(false))
                  : HistogramChip(onShow: () => _setHistVisible(true)),
              if (_tool == 'masks') ...<Widget>[const SizedBox(height: 8), _maskCard()],
              if (_tool == 'masks' && _maskCardOpen && _maskCreateOpen) ...<Widget>[const SizedBox(height: 8), _createMaskPanel()],
            ],
          ),
        ),
      ],
    );
  }

  Widget _photoArea() {
    if (_shown == null) {
      return const Center(child: Text('Touchez « Ouvrir » pour choisir une photo.'));
    }
    if (_cropMode) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: CropOverlay(
          image: _shown!,
          rect: _cropRect,
          aspect: _aspect,
          onChanged: _setCropRect,
          onEnd: _commit,
        ),
      );
    }
    if (_tool == 'masks') {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: MaskOverlay(
          image: _shown!,
          comp: _maskSelected == null ? null : compAt(_maskSelected!, _compSel),
          invert: _maskSelected?['invert'] == true,
          drawKind: _maskDraw,
          showArea: !_maskZone,
          pickMode: _maskPick || _samOn,
          onPick: _samOn ? _samTapped : _maskPicked,
          paintKind: _brushTool,
          brushR: _effBrushR,
          onStroke: _maskStroke,
          onDraw: _maskDrawn,
          onEdit: _maskEdit,
          onEditEnd: _maskEditEnd,
        ),
      );
    }
    if (_tool == 'spots' && _removeAi) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: MaskOverlay(
          image: _shown!,
          area: _rmPending == null ? _rmArea : null,
          markers: <MaskMarker>[
            for (final AiPatch p in _patches)
              if (p['x0'] is num && p['y0'] is num && p['s'] is num && _w > 0 && _h > 0)
                MaskMarker(
                  id: '${p['id']}',
                  fx: ((p['x0'] as num) + (p['s'] as num) / 2).clamp(0.02, 0.98).toDouble(),
                  fy: ((p['y0'] as num) + (p['s'] as num) * _w / _h / 2).clamp(0.02, 0.98).toDouble(),
                  hidden: _rmHidden.contains('${p['id']}'),
                ),
          ],
          onMarkerTap: (String id) => unawaited(_rmToggleMarker(id)),
          comp: null,
          invert: false,
          drawKind: null,
          showArea: false,
          pickMode: _rmTool == 'tap' && _samOn,
          onPick: _samTapped,
          paintKind: _rmTool == 'brush' ? (_rmErase ? 'erase' : 'paint') : null,
          brushR: _rmBrushR,
          onStroke: (List<List<double>> pts) => unawaited(_rmStroke(pts)),
          onDraw: (String a, double b, double c, double d, double e) {},
          onEdit: (Map<String, dynamic> _) {},
          onEditEnd: () {},
        ),
      );
    }
    if (_tool == 'spots') {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: SpotOverlay(
          image: _shown!,
          spots: _spots,
          selected: _spotSel,
          brush: _spotBrush,
          brushRadius: _spotSize * 0.0005,
          dust: _dustShow && _dust != null ? keptDust(_dust!, _spots, _dustSens.round(), _w, _h) : const <Map<String, dynamic>>[],
          onAdd: _addSpot,
          onSelect: (int i) => setState(() => _spotSel = i),
          onMove: _moveSpot,
          onMoveEnd: _spotsChanged,
          onStroke: _strokeDone,
        ),
      );
    }
    return InteractiveViewer(
      maxScale: 8,
      child: Center(child: RawImage(image: _shown, fit: BoxFit.contain)),
    );
  }

  Widget _banner() {
    final bool bad = _error != null || _info.version == null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          _error != null
              ? 'Erreur : $_error'
              : _info.version == null
                  ? 'Moteur Rust ABSENT : ${_info.error}'
                  : _loading.isNotEmpty
                      ? _loading
                      : 'Version $kAppVersion · Moteur Rust chargé : ${_info.version}',
          style: TextStyle(color: bad ? Colors.redAccent : Colors.greenAccent),
        ),
      ),
    );
  }

  Future<void> _ensureBeforeImg() async {
    final Uint8List? src = _srcRgba;
    if (src == null || _w == 0 || _h == 0) return;
    if (identical(_beforeFor, src) && _beforeImg != null) return;
    final Completer<ui.Image> done = Completer<ui.Image>();
    ui.decodeImageFromPixels(src, _w, _h, ui.PixelFormat.rgba8888, done.complete);
    final ui.Image img = await done.future;
    final ui.Image? old = _beforeImg;
    _beforeImg = img;
    _beforeFor = src;
    WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
  }

  Future<void> _setCompare(String mode) async {
    if (mode == 'split') await _ensureBeforeImg();
    if (!mounted) return;
    setState(() {
      _before = mode == 'before';
      _split = mode == 'split' && _beforeImg != null;
      if (mode == 'split') _splitX = 0.5;
    });
    _refresh();
  }

  /// Sous la photo : Avant, Après, ou Partagé (curseur au milieu).
  Widget _beforeAfterBar(bool ready) {
    if (_shown == null || _cropMode) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Center(
        child: SegmentedButton<String>(
          showSelectedIcon: false,
          segments: const <ButtonSegment<String>>[
            ButtonSegment<String>(value: 'before', label: Text('Avant')),
            ButtonSegment<String>(value: 'after', label: Text('Après')),
            ButtonSegment<String>(value: 'split', label: Text('Partagé'), icon: Icon(Icons.view_column_outlined, size: 18)),
          ],
          selected: <String>{_split ? 'split' : (_before ? 'before' : 'after')},
          onSelectionChanged: !ready ? null : (Set<String> v) => _setCompare(v.first),
        ),
      ),
    );
  }

  /// Mode « Partagé » : la photo d'origine à gauche du curseur, la photo retouchée à droite. Se déplace au doigt (sans zoom).
  Widget _splitView() {
    final ui.Image a = _shown!;
    final ui.Image b = _beforeImg!;
    return LayoutBuilder(builder: (BuildContext context, BoxConstraints c) {
      final double aspect = a.width / a.height;
      double iw = c.maxWidth, ih = c.maxWidth / aspect;
      if (ih > c.maxHeight) {
        ih = c.maxHeight;
        iw = c.maxHeight * aspect;
      }
      final double ox = (c.maxWidth - iw) / 2, oy = (c.maxHeight - ih) / 2;
      final double lx = ox + iw * _splitX;
      void moveTo(double dx) => setState(() => _splitX = ((dx - ox) / iw).clamp(0.0, 1.0).toDouble());
      Widget label(String t, {double? left, double? right}) => Positioned(
            left: left,
            right: right,
            bottom: oy + 10,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              decoration: BoxDecoration(color: const Color(0xD91C1C1E), borderRadius: BorderRadius.circular(10)),
              child: Text(t, style: const TextStyle(fontSize: 12)),
            ),
          );
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (TapDownDetails d) => moveTo(d.localPosition.dx),
        onHorizontalDragUpdate: (DragUpdateDetails d) => moveTo(d.localPosition.dx),
        child: Stack(
          children: <Widget>[
            Positioned(left: ox, top: oy, width: iw, height: ih, child: RawImage(image: a, fit: BoxFit.fill)),
            Positioned(
              left: ox,
              top: oy,
              width: iw * _splitX,
              height: ih,
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.centerLeft,
                  minWidth: iw,
                  maxWidth: iw,
                  minHeight: ih,
                  maxHeight: ih,
                  child: RawImage(image: b, fit: BoxFit.fill),
                ),
              ),
            ),
            Positioned(left: lx - 1, top: oy, width: 2, height: ih, child: const ColoredBox(color: Colors.white)),
            Positioned(
              left: lx - 17,
              top: oy + ih / 2 - 17,
              child: Container(
                width: 34,
                height: 34,
                decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle),
                child: const Icon(Icons.swap_horiz, color: Color(0xFF1C1C1E), size: 22),
              ),
            ),
            label('Avant', left: ox + 10),
            label('Après', right: c.maxWidth - ox - iw + 10),
          ],
        ),
      );
    });
  }

  void _setInfoVisible(bool v) {
    setState(() => _infoVisible = v);
    _savePrefs();
  }

  /// Bulle en haut à gauche de la photo : appareil, réglages de prise de vue, fichier. Se montre ou se cache.
  Widget _infoBubble() {
    if (!_infoVisible) {
      return Material(
        color: const Color(0xE61C1C1E),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: () => _setInfoVisible(true),
          child: const Padding(padding: EdgeInsets.all(8), child: Icon(Icons.info_outline, size: 20)),
        ),
      );
    }
    final List<String> shoot = <String>[for (final String l in _shoot) if (l.isNotEmpty) l];
    return Container(
      constraints: const BoxConstraints(maxWidth: 360),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: const Color(0xE61C1C1E),
        border: Border.all(color: Colors.white24),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (shoot.isNotEmpty)
                  Text(shoot.join('\n'),
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFFF2A33A))),
                if (_srcRgba != null)
                  Text('$_name · $_w×$_h px · rendu $_renderMs ms · conversion $_imageMs ms · $_saveInfo',
                      style: const TextStyle(fontSize: 12, color: Colors.white70)),
              ],
            ),
          ),
          InkWell(
            onTap: () => _setInfoVisible(false),
            child: const Padding(padding: EdgeInsets.all(4), child: Icon(Icons.close, size: 18, color: Colors.white60)),
          ),
        ],
      ),
    );
  }

  List<Widget> _panelBody(bool ready) {
    if (_cropMode) {
      return <Widget>[
        ..._cropControls(),
        _paramRow(kDevelopParams.firstWhere((DevelopParam p) => p.key == 'angle'), ready),
      ];
    }
    switch (_tool) {
      case 'curve':
        return _curvePanel(ready);
      case 'color':
        return _colorPanel(ready);
      case 'presets':
        return _presetsPanel(ready);
      case 'detail':
        return _detailPanel(ready);
      case 'lens':
        return _lensPanel(ready);
      case 'masks':
        return _masksPanel(ready);
      case 'spots':
        return _spotsPanel(ready);
      default:
        return _basicPanel(ready);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool ready = _srcRgba != null && _photo != null;
    final bool wide = MediaQuery.of(context).size.width >= 1000;
    final Widget content = wide
        ? Row(
            children: <Widget>[
              Container(
                width: 84,
                color: Theme.of(context).colorScheme.surface,
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Column(children: _tools(ready)),
              ),
              Expanded(
                child: Column(
                  children: <Widget>[
                    _banner(),
                    Expanded(child: _photoStack()),
                    _beforeAfterBar(ready),
                  ],
                ),
              ),
              Container(
                width: 396,
                color: Theme.of(context).colorScheme.surface,
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
                child: Column(
                  children: <Widget>[
                    Expanded(child: SingleChildScrollView(
                        child: Material(type: MaterialType.transparency, child: Column(children: _panelBody(ready))))),
                  ],
                ),
              ),
            ],
          )
        : Column(
            children: <Widget>[
              _banner(),
              Expanded(child: _photoStack()),
              _beforeAfterBar(ready),
              Container(
                color: Theme.of(context).colorScheme.surface,
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
                constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.5),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(children: _tools(ready)),
                    ),
                    Flexible(child: SingleChildScrollView(
                        child: Material(type: MaterialType.transparency, child: Column(children: _panelBody(ready))))),
                  ],
                ),
              ),
            ],
          );
    return Scaffold(
      appBar: AppBar(
        title: const Text('Développement'),
        actions: <Widget>[
          TextButton(
              onPressed: ready && !_cropMode ? _enterCrop : null, child: const Text('Recadrer')),
          IconButton(
              tooltip: 'Annuler',
              onPressed: ready && _history.canUndo ? () => _applyHistory(_history.undo()) : null,
              icon: const Icon(Icons.undo)),
          IconButton(
              tooltip: 'Rétablir',
              onPressed: ready && _history.canRedo ? () => _applyHistory(_history.redo()) : null,
              icon: const Icon(Icons.redo)),
          PopupMenuButton<String>(
            tooltip: 'Ouvrir une photo',
            onSelected: (String v) => v == 'photos' ? _choose() : _chooseFile(),
            itemBuilder: (BuildContext context) => const <PopupMenuEntry<String>>[
              PopupMenuItem<String>(value: 'photos', child: Text('Depuis Photos')),
              PopupMenuItem<String>(value: 'files', child: Text('Depuis Fichiers')),
            ],
            child: const Padding(
              padding: EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Text('Ouvrir'),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton(
              key: _exportKey,
              style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
              onPressed: ready && !_cropMode && !_exporting && _loading.isEmpty ? _export : null,
              child: Text(_exporting ? 'Export…' : 'Exporter'),
            ),
          ),
        ],
      ),
      body: SafeArea(child: content),
    );
  }
}

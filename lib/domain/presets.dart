import 'curves.dart';
import 'develop_params.dart';

/// Un préréglage (« look ») : un nom, une rubrique, des réglages (mêmes clés que la recette) et des courbes toutes faites.
/// Valeurs de départ (adaptées des presets du PC), à régler à l'œil sur de vraies photos.
class DevelopPreset {
  const DevelopPreset(this.id, this.group, this.name, this.values, {this.curve, this.channels, this.user = false});
  final String id;
  final String group;
  final String name;
  final Map<String, double> values;

  /// Nom d'une courbe de [kCurvePresets] (appliquée au canal RVB), ou null.
  final String? curve;

  /// Courbes par canal ('rvb', 'red', 'green', 'blue') : l'étalonnage des couleurs (ombres et hautes lumières de teintes différentes).
  final Map<String, CurvePoints>? channels;

  /// Look enregistré par l'utilisateur (rubrique « Mes looks »).
  final bool user;
}

/// Réglages remis à zéro quand un préréglage est appliqué (le « look » : tonalité, couleur, mélangeur, grain, vignetage, noir et blanc).
/// Le recadrage, l'objectif, la netteté, les masques et les suppressions ne sont jamais touchés. Un préréglage peut aussi poser d'autres
/// réglages (par exemple la réduction du bruit) : ceux-là sont seulement posés, sans remise à zéro des autres.
final List<String> kPresetKeys = <String>[
  'exposure', 'contrast', 'highlights', 'shadows', 'whites', 'blacks',
  'temperature', 'tint', 'vibrance', 'saturation', 'texture', 'clarity', 'dehaze',
  for (final DevelopParam p in kHslParams) p.key,
  'grain_amount', 'grain_size', 'grain_roughness',
  'vig_amount', 'vig_mid', 'vig_round', 'vig_feather',
  'bw', 'bw_red', 'bw_green', 'bw_blue',
];

const List<String> kPresetGroups = <String>['Neutre', 'Portrait', 'Paysage', 'Ambiance', 'Noir et blanc', 'Soirée'];

/// Rubrique des looks enregistrés par l'utilisateur.
const String kUserLookGroup = 'Mes looks';

String _sat(String c) => hslKey('sat', c);
String _hue(String c) => hslKey('hue', c);
String _lum(String c) => hslKey('lum', c);

final List<DevelopPreset> kPresets = <DevelopPreset>[
  // ---- Neutre
  const DevelopPreset('neutre', 'Neutre', 'Original', <String, double>{}),
  const DevelopPreset('naturel', 'Neutre', 'Naturel', <String, double>{
    'exposure': 0.2, 'contrast': 6, 'highlights': -12, 'shadows': 12, 'whites': 6, 'blacks': -6,
    'vibrance': 8, 'clarity': 6, 'texture': 6,
  }, curve: 'Contraste doux'),
  const DevelopPreset('eclat', 'Neutre', 'Éclat', <String, double>{
    'exposure': 0.25, 'contrast': 12, 'highlights': -20, 'shadows': 18, 'whites': 12, 'blacks': -10,
    'vibrance': 14, 'saturation': 4, 'clarity': 8, 'texture': 8, 'dehaze': 4,
  }, curve: 'Contraste doux'),
  // ---- Portrait
  DevelopPreset('portrait_lumineux', 'Portrait', 'Portrait lumineux', <String, double>{
    'exposure': 0.5, 'contrast': -10, 'highlights': -30, 'shadows': 30, 'whites': 10, 'blacks': 5,
    'temperature': 8, 'tint': 3, 'clarity': -10, 'texture': -5,
    _sat('green'): -20, _sat('blue'): -15, _sat('orange'): 10,
    _lum('orange'): 15, _lum('green'): 10, _lum('blue'): 5,
    _hue('green'): -10, _hue('orange'): 5,
    'grain_amount': 10, 'vig_amount': 10,
  }, curve: 'Ombres ouvertes'),
  DevelopPreset('portrait_pastel', 'Portrait', 'Portrait doux pastel', <String, double>{
    'exposure': 0.2, 'contrast': -10, 'highlights': -20, 'shadows': 20, 'whites': 5, 'blacks': 15,
    'temperature': 12, 'tint': 5, 'vibrance': -15, 'saturation': -15, 'clarity': -10,
    _sat('blue'): -20, _sat('green'): -25, _sat('purple'): 10, _sat('aqua'): 10,
    'grain_amount': 20, 'grain_size': 30, 'grain_roughness': 60, 'vig_amount': -10,
  }, curve: 'Mat (noirs relevés)'),
  DevelopPreset('peau_naturelle', 'Portrait', 'Peau naturelle', <String, double>{
    'exposure': 0.15, 'contrast': -4, 'highlights': -15, 'shadows': 12, 'temperature': 3,
    'clarity': -8, 'texture': -8,
    _sat('red'): -8, _sat('orange'): -4,
    _lum('orange'): 8, _lum('red'): 4,
  }, curve: 'Contraste doux'),
  // ---- Paysage
  DevelopPreset('paysage_naturel', 'Paysage', 'Paysage naturel', <String, double>{
    'contrast': 10, 'highlights': -25, 'shadows': 20, 'whites': 8, 'blacks': -8,
    'vibrance': 18, 'clarity': 10, 'texture': 10, 'dehaze': 8,
    _sat('green'): 8, _sat('blue'): 10, _lum('blue'): -12,
  }, curve: 'Contraste doux'),
  DevelopPreset('ciel_dramatique', 'Paysage', 'Ciel dramatique', <String, double>{
    'contrast': 15, 'highlights': -25, 'dehaze': 15, 'clarity': 15, 'vibrance': 10,
    _sat('blue'): 20, _sat('aqua'): 10,
    _lum('blue'): -25, _lum('aqua'): -15,
  }, curve: 'Contraste moyen'),
  DevelopPreset('vibrant', 'Paysage', 'Vibrant', <String, double>{
    'exposure': 0.3, 'contrast': 20, 'shadows': 10, 'whites': 10, 'blacks': -10,
    'vibrance': 30, 'saturation': 10, 'clarity': 20, 'texture': 10,
    _sat('blue'): 20, _sat('red'): 15, _sat('orange'): -5, _sat('green'): -10,
    _hue('green'): -5,
    'grain_amount': 8, 'vig_amount': -5,
  }, curve: 'Contraste fort'),
  DevelopPreset('heure_doree', 'Paysage', 'Heure dorée', <String, double>{
    'exposure': 0.1, 'contrast': 8, 'highlights': -22, 'shadows': 15, 'temperature': 18, 'tint': 4,
    'vibrance': 12,
    _sat('orange'): 10, _sat('yellow'): 8, _lum('orange'): 8, _lum('blue'): -10,
    'vig_amount': -8,
  }, curve: 'Hautes lumières douces'),
  // ---- Ambiance
  DevelopPreset('dark_moody', 'Ambiance', 'Dark et moody', <String, double>{
    'exposure': -0.4, 'contrast': 10, 'highlights': -20, 'shadows': -10, 'blacks': -25, 'tint': 5,
    'clarity': 15, 'dehaze': 10,
    _sat('green'): -25, _sat('blue'): -20, _sat('orange'): 5,
    _hue('green'): -15, _hue('blue'): 10,
    _lum('orange'): 10, _lum('red'): 5,
    'grain_amount': 25, 'grain_size': 20, 'grain_roughness': 40, 'vig_amount': -15,
  }, curve: 'Contraste moyen'),
  DevelopPreset('film_chaud', 'Ambiance', 'Film chaud', <String, double>{
    'exposure': 0.2, 'contrast': 5, 'highlights': -15, 'shadows': 15, 'whites': 5, 'blacks': 10,
    'temperature': 10, 'vibrance': -10, 'clarity': -5,
    _sat('green'): -15, _sat('blue'): -10, _sat('orange'): 5,
    _hue('green'): 5, _hue('blue'): -5,
    _lum('orange'): 10, _lum('red'): 5,
    'grain_amount': 25, 'grain_size': 25, 'grain_roughness': 50, 'vig_amount': -10,
  }, curve: 'Film'),
  DevelopPreset('teal_orange', 'Ambiance', 'Teal et orange', <String, double>{
    'contrast': 10, 'highlights': -15, 'shadows': 10, 'vibrance': 5,
    _sat('orange'): 10, _lum('orange'): 6, _hue('aqua'): -8, _sat('aqua'): 10, _lum('blue'): -8,
    'vig_amount': -8,
  }, curve: 'Contraste doux', channels: const <String, CurvePoints>{
    'red': <List<double>>[<double>[0, 0], <double>[0.25, 0.21], <double>[0.75, 0.8], <double>[1, 1]],
    'blue': <List<double>>[<double>[0, 0.07], <double>[0.3, 0.33], <double>[0.7, 0.66], <double>[1, 0.92]],
  }),
  DevelopPreset('cinema', 'Ambiance', 'Cinéma', <String, double>{
    'contrast': 8, 'highlights': -12, 'blacks': 6, 'vibrance': -10, 'saturation': -8,
    _sat('blue'): -10, _sat('green'): -12,
    'grain_amount': 12, 'grain_size': 25, 'grain_roughness': 50, 'vig_amount': -12,
  }, curve: 'Film', channels: const <String, CurvePoints>{
    'blue': <List<double>>[<double>[0, 0.05], <double>[0.5, 0.5], <double>[1, 0.96]],
    'red': <List<double>>[<double>[0, 0], <double>[0.5, 0.5], <double>[1, 1]],
  }),
  // ---- Noir et blanc
  const DevelopPreset('nb_naturel', 'Noir et blanc', 'N&B naturel', <String, double>{
    'bw': 1, 'contrast': 10, 'clarity': 6,
  }, curve: 'Contraste doux'),
  const DevelopPreset('nb_contraste', 'Noir et blanc', 'N&B contrasté', <String, double>{
    'bw': 1, 'contrast': 22, 'clarity': 14, 'blacks': -15, 'whites': 8,
    'grain_amount': 15, 'grain_size': 25, 'vig_amount': -10,
  }, curve: 'Contraste fort'),
  const DevelopPreset('nb_filtre_rouge', 'Noir et blanc', 'N&B filtre rouge', <String, double>{
    'bw': 1, 'contrast': 15, 'clarity': 8, 'bw_red': 45, 'bw_blue': -55,
  }, curve: 'Contraste moyen'),
  // ---- Soirée
  const DevelopPreset('soiree_chaude', 'Soirée', 'Soirée chaude', <String, double>{
    'exposure': 0.3, 'highlights': -40, 'shadows': 25, 'blacks': -5, 'temperature': -8,
    'vibrance': 10, 'clarity': 5, 'denoise_luma': 25, 'denoise_color': 30,
  }),
];

/// Points d'une courbe toute faite, d'après son nom (null si le nom est inconnu).
CurvePoints? curveByName(String name) {
  for (int i = 0; i < kCurvePresets.length; i++) {
    if (kCurvePresets[i].$1 == name) return curvePresetPoints(i);
  }
  return null;
}

/// Rapproche une courbe de la ligne droite : [t] = 1 la courbe entière, 0 la ligne droite.
CurvePoints scaleCurve(CurvePoints pts, double t) => <List<double>>[
      for (final List<double> p in pts) <double>[p[0], p[0] + (p[1] - p[0]) * t],
    ];

/// Valeur visée pour chaque réglage touché par [p] : la sienne, ou la valeur par défaut pour les réglages remis à zéro.
Map<String, double> presetTargets(DevelopPreset p) => <String, double>{
      for (final String k in kPresetKeys) k: defaultOf(k),
      ...p.values,
    };

/// Courbes posées par [p] à l'intensité [amount] (0 à 1) : la courbe toute faite sur RVB, puis les courbes par canal (qui l'emportent).
Map<String, CurvePoints> presetCurves(DevelopPreset p, double amount) {
  final Map<String, CurvePoints> out = <String, CurvePoints>{};
  if (amount <= 0) return out;
  final CurvePoints? c = p.curve == null ? null : curveByName(p.curve!);
  if (c != null) out['rvb'] = scaleCurve(c, amount);
  p.channels?.forEach((String ch, CurvePoints pts) {
    out[ch] = scaleCurve(pts, amount);
  });
  out.removeWhere((String _, CurvePoints v) => isIdentityCurve(v));
  return out;
}

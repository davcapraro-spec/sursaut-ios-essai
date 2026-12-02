import 'curves.dart';
import 'develop_params.dart';

/// Un préréglage : un nom, une rubrique, des réglages (mêmes clés que la recette) et éventuellement une courbe RVB toute faite.
/// Valeurs de départ (adaptées des presets du PC), à régler à l'œil sur de vraies photos.
class DevelopPreset {
  const DevelopPreset(this.id, this.group, this.name, this.values, {this.curve});
  final String id;
  final String group;
  final String name;
  final Map<String, double> values;

  /// Nom d'une courbe de [kCurvePresets] (appliquée au canal RVB), ou null.
  final String? curve;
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

const List<String> kPresetGroups = <String>['Neutre', 'Portrait', 'Ambiance', 'Paysage', 'Soirée'];

String _sat(String c) => hslKey('sat', c);
String _hue(String c) => hslKey('hue', c);
String _lum(String c) => hslKey('lum', c);

final List<DevelopPreset> kPresets = <DevelopPreset>[
  const DevelopPreset('neutre', 'Neutre', 'Point de départ neutre', <String, double>{}),
  const DevelopPreset('naturel', 'Neutre', 'Naturel consistant', <String, double>{
    'exposure': 0.3, 'contrast': 5, 'highlights': -10, 'shadows': 10, 'whites': 5, 'blacks': -5,
    'vibrance': 5, 'clarity': 5, 'texture': 5,
  }, curve: 'Contraste doux'),
  DevelopPreset('portrait_lumineux', 'Portrait', 'Portrait lumineux', <String, double>{
    'exposure': 0.5, 'contrast': -10, 'highlights': -30, 'shadows': 30, 'whites': 10, 'blacks': 5,
    'temperature': 8, 'tint': 3, 'clarity': -10, 'texture': -5,
    _sat('green'): -20, _sat('blue'): -15, _sat('orange'): 10,
    _lum('orange'): 15, _lum('green'): 10, _lum('blue'): 5,
    _hue('green'): -10, _hue('orange'): 5,
    'grain_amount': 15, 'vig_amount': 10,
  }, curve: 'Ombres ouvertes'),
  DevelopPreset('portrait_pastel', 'Portrait', 'Portrait doux pastel', <String, double>{
    'exposure': 0.2, 'contrast': -10, 'highlights': -20, 'shadows': 20, 'whites': 5, 'blacks': 15,
    'temperature': 12, 'tint': 5, 'vibrance': -15, 'saturation': -15, 'clarity': -10,
    _sat('blue'): -20, _sat('green'): -25, _sat('purple'): 10, _sat('aqua'): 10,
    'grain_amount': 20, 'grain_size': 30, 'grain_roughness': 60, 'vig_amount': -10,
  }, curve: 'Mat (noirs relevés)'),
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

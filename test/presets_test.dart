import 'package:flutter_test/flutter_test.dart';
import 'package:sursaut_essai/domain/curves.dart';
import 'package:sursaut_essai/domain/develop_params.dart';
import 'package:sursaut_essai/domain/looks_store.dart';
import 'package:sursaut_essai/domain/presets.dart';
import 'package:sursaut_essai/domain/sidecar.dart';

void main() {
  test('préréglages : 18, identifiants uniques, rubriques connues', () {
    expect(kPresets.length, 18);
    expect(kPresets.map((DevelopPreset p) => p.id).toSet().length, 18);
    for (final DevelopPreset p in kPresets) {
      expect(kPresetGroups.contains(p.group), isTrue, reason: p.name);
    }
  });

  test('préréglages : chaque réglage existe et reste dans ses bornes ; chaque courbe existe', () {
    final Map<String, DevelopParam> all = <String, DevelopParam>{
      for (final DevelopParam p in kDevelopParams) p.key: p,
      for (final DevelopParam p in kHslParams) p.key: p,
      for (final DevelopParam p in kDetailParams) p.key: p,
      for (final DevelopParam p in kBwParams) p.key: p,
    };
    for (final DevelopPreset p in kPresets) {
      p.values.forEach((String k, double v) {
        expect(all.containsKey(k), isTrue, reason: '${p.name} : clé inconnue $k');
        expect(v >= all[k]!.min && v <= all[k]!.max, isTrue, reason: '${p.name} : $k = $v hors bornes');
      });
      if (p.curve != null) expect(curveByName(p.curve!), isNotNull, reason: '${p.name} : courbe ${p.curve}');
      p.channels?.forEach((String ch, CurvePoints pts) {
        expect(kCurveKeys.containsKey(ch), isTrue, reason: '${p.name} : canal $ch');
        expect(normalizeCurve(pts).length >= 2, isTrue, reason: '${p.name} : courbe $ch');
      });
    }
    for (final String k in kPresetKeys) {
      expect(all.containsKey(k) || k == kBwKey, isTrue, reason: k);
    }
  });

  test('préréglages : cible = valeurs du préréglage, le reste à zéro ; courbe réduite vers la droite', () {
    final DevelopPreset naturel = kPresets.firstWhere((DevelopPreset p) => p.id == 'naturel');
    final Map<String, double> t = presetTargets(naturel);
    expect(t['exposure'], 0.2);
    expect(t['saturation'], 0);
    expect(t['grain_size'], defaultOf('grain_size'));
    final CurvePoints half = scaleCurve(curveByName('Contraste doux')!, 0.5);
    expect(half[1][1], closeTo(0.25 + (0.21 - 0.25) * 0.5, 1e-9));
    expect(isIdentityCurve(scaleCurve(curveByName('Contraste doux')!, 0)), isTrue);
  });

  test('noir et blanc : booléen dans le fichier, 0 ou 1 dans l\'écran', () {
    final Set<String> keys = <String>{kBwKey, 'exposure'};
    final SidecarData d = SidecarData.parse('{"bw": true, "exposure": 0.5}', keys)!;
    expect(d.values['bw'], 1.0);
    expect(d.extra.containsKey('bw'), isFalse);
    expect(d.recipe(<String, double>{'bw': 1, 'exposure': 0.5})['bw'], true);
    expect(d.recipe(<String, double>{'bw': 0})['bw'], false);
    expect(d.encode(<String, double>{'bw': 1, 'exposure': 0.5}, keys).contains('"bw": true'), isTrue);
    expect(d.encode(<String, double>{'bw': 0, 'exposure': 0.5}, keys).contains('bw'), isFalse);
  });

  test('looks : les courbes par canal l\'emportent, intensité 0 = aucune courbe', () {
    final DevelopPreset t = kPresets.firstWhere((DevelopPreset p) => p.id == 'teal_orange');
    final Map<String, CurvePoints> full = presetCurves(t, 1);
    expect(full.containsKey('red') && full.containsKey('blue'), isTrue);
    expect(presetCurves(t, 0).isEmpty, isTrue);
  });

  test('looks enregistrés : aller-retour JSON', () {
    final DevelopPreset p = DevelopPreset('u1', kUserLookGroup, 'Mon look', <String, double>{'exposure': 0.5, 'bw': 1},
        channels: <String, CurvePoints>{
          'red': <List<double>>[<double>[0, 0], <double>[0.5, 0.6], <double>[1, 1]],
        },
        user: true);
    final DevelopPreset? q = userLookFromJson(userLookToJson(p));
    expect(q, isNotNull);
    expect(q!.name, 'Mon look');
    expect(q.values['exposure'], 0.5);
    expect(q.channels!['red']![1][1], 0.6);
    expect(q.user, isTrue);
    expect(userLookFromJson(<String, dynamic>{'id': 'x'}), isNull);
  });
}

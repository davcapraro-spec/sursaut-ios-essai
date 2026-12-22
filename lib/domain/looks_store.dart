import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'curves.dart';
import 'presets.dart';

/// Les looks de l'utilisateur et ses favoris, gardés dans un petit fichier JSON de l'application.
class LooksData {
  LooksData(this.favorites, this.userLooks);
  final Set<String> favorites;
  final List<DevelopPreset> userLooks;
}

/// Look enregistré → texte JSON.
Map<String, dynamic> userLookToJson(DevelopPreset p) => <String, dynamic>{
      'id': p.id,
      'name': p.name,
      'values': p.values,
      if (p.curve != null) 'curve': p.curve,
      if (p.channels != null)
        'channels': <String, dynamic>{
          for (final MapEntry<String, CurvePoints> e in p.channels!.entries)
            e.key: <List<double>>[for (final List<double> pt in e.value) <double>[pt[0], pt[1]]],
        },
    };

/// Texte JSON → look enregistré (null si le texte est inutilisable).
DevelopPreset? userLookFromJson(Object? j) {
  if (j is! Map<String, dynamic>) return null;
  final Object? id = j['id'], name = j['name'], vals = j['values'];
  if (id is! String || id.isEmpty || name is! String || vals is! Map<String, dynamic>) return null;
  final Map<String, double> values = <String, double>{
    for (final MapEntry<String, dynamic> e in vals.entries)
      if (e.value is num) e.key: (e.value as num).toDouble(),
  };
  Map<String, CurvePoints>? channels;
  final Object? ch = j['channels'];
  if (ch is Map<String, dynamic>) {
    channels = <String, CurvePoints>{};
    ch.forEach((String k, dynamic v) {
      if (v is! List) return;
      final CurvePoints pts = <List<double>>[];
      for (final Object? pt in v) {
        if (pt is List && pt.length >= 2 && pt[0] is num && pt[1] is num) {
          pts.add(<double>[(pt[0] as num).toDouble(), (pt[1] as num).toDouble()]);
        }
      }
      if (pts.length >= 2) channels![k] = pts;
    });
  }
  return DevelopPreset(id, kUserLookGroup, name, values,
      curve: j['curve'] is String ? j['curve'] as String : null, channels: channels, user: true);
}

Future<File> _looksFile() async {
  final Directory base = await getApplicationDocumentsDirectory();
  return File('${base.path}/looks.json');
}

Future<LooksData> loadLooks() async {
  final LooksData out = LooksData(<String>{}, <DevelopPreset>[]);
  try {
    final File f = await _looksFile();
    if (!await f.exists()) return out;
    final Object? j = jsonDecode(await f.readAsString());
    if (j is! Map<String, dynamic>) return out;
    final Object? fav = j['favorites'];
    if (fav is List) out.favorites.addAll(fav.whereType<String>());
    final Object? us = j['user'];
    if (us is List) {
      for (final Object? e in us) {
        final DevelopPreset? p = userLookFromJson(e);
        if (p != null) out.userLooks.add(p);
      }
    }
  } catch (_) {
    // fichier illisible : on repart de zéro, la retouche n'en souffre pas
  }
  return out;
}

Future<void> saveLooks(Set<String> favorites, List<DevelopPreset> userLooks) async {
  try {
    final File f = await _looksFile();
    await f.writeAsString(jsonEncode(<String, dynamic>{
      'favorites': favorites.toList(),
      'user': <Map<String, dynamic>>[for (final DevelopPreset p in userLooks) userLookToJson(p)],
    }));
  } catch (_) {
    // l'écriture ne doit jamais bloquer la retouche
  }
}

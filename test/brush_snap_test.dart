import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sursaut_essai/domain/brush_snap.dart';

void main() {
  test('snapStroke écarte une couleur différente touchée par le bord du trait', () {
    const int n = 40;
    final Uint8List rgba = Uint8List(n * n * 4);
    for (int y = 0; y < n; y++) {
      for (int x = 0; x < n; x++) {
        final int i = (y * n + x) * 4;
        final bool yellow = x >= 28;
        rgba[i] = yellow ? 230 : 200;
        rgba[i + 1] = yellow ? 200 : 200;
        rgba[i + 2] = yellow ? 30 : 200;
        rgba[i + 3] = 255;
      }
    }
    final Uint8List stroke = Uint8List(n * n), core = Uint8List(n * n);
    for (int y = 10; y < 30; y++) {
      for (int x = 5; x < 36; x++) {
        stroke[y * n + x] = 255;
        if (x < 20 && y >= 15 && y < 25) core[y * n + x] = 255;
      }
    }
    final Uint8List out = snapStroke(rgba: rgba, w: n, h: n, pw: n, ph: n, stroke: stroke, core: core);
    expect(out[20 * n + 10], 255); // gris : gardé
    expect(out[20 * n + 33], 0); // jaune : écarté
  });
}

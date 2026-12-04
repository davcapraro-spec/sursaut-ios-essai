import 'dart:math' as math;
import 'dart:typed_data';

/// « Accrocher aux bords » : parmi les pixels d'un trait de pinceau (stroke, 255 = peint), ne garde que ceux
/// qui ressemblent à la couleur sous le cœur du trait (core) et qui lui sont reliés. Un objet d'une autre couleur
/// touché par le bord du pinceau (la barrette jaune près des cartes) n'est donc pas pris.
/// Les plans stroke/core/résultat font pw × ph ; rgba est la photo (w × h), lue à l'échelle.
Uint8List snapStroke({
  required Uint8List rgba,
  required int w,
  required int h,
  required int pw,
  required int ph,
  required Uint8List stroke,
  required Uint8List core,
}) {
  final Uint8List out = Uint8List(pw * ph);
  int x0 = pw, y0 = ph, x1 = -1, y1 = -1;
  for (int y = 0; y < ph; y++) {
    for (int x = 0; x < pw; x++) {
      if (stroke[y * pw + x] > 127) {
        if (x < x0) x0 = x;
        if (x > x1) x1 = x;
        if (y < y0) y0 = y;
        if (y > y1) y1 = y;
      }
    }
  }
  if (x1 < 0) return out;
  final int bw = x1 - x0 + 1, bh = y1 - y0 + 1;
  // Couleur moyenne d'un bloc de la photo (le grain d'un pixel isolé fausserait la comparaison).
  final double sx = w / pw, sy = h / ph;
  final int step = math.max(1, (sx / 3).round());
  final Int16List cr = Int16List(bw * bh), cg = Int16List(bw * bh), cb = Int16List(bw * bh);
  for (int y = 0; y < bh; y++) {
    for (int x = 0; x < bw; x++) {
      if (stroke[(y + y0) * pw + x + x0] <= 127) continue;
      final int px = ((x + x0 + 0.5) * sx).floor(), py = ((y + y0 + 0.5) * sy).floor();
      int r = 0, g = 0, b = 0, n = 0;
      for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
          final int qx = (px + dx * step).clamp(0, w - 1).toInt(), qy = (py + dy * step).clamp(0, h - 1).toInt();
          final int i = (qy * w + qx) * 4;
          r += rgba[i];
          g += rgba[i + 1];
          b += rgba[i + 2];
          n++;
        }
      }
      final int k = y * bw + x;
      cr[k] = r ~/ n;
      cg[k] = g ~/ n;
      cb[k] = b ~/ n;
    }
  }
  double mr = 0, mg = 0, mb = 0;
  int nc = 0;
  for (int y = 0; y < bh; y++) {
    for (int x = 0; x < bw; x++) {
      if (core[(y + y0) * pw + x + x0] > 127 && stroke[(y + y0) * pw + x + x0] > 127) {
        final int k = y * bw + x;
        mr += cr[k];
        mg += cg[k];
        mb += cb[k];
        nc++;
      }
    }
  }
  if (nc == 0) return Uint8List.fromList(stroke);
  mr /= nc;
  mg /= nc;
  mb /= nc;
  double v = 0;
  for (int y = 0; y < bh; y++) {
    for (int x = 0; x < bw; x++) {
      if (core[(y + y0) * pw + x + x0] > 127 && stroke[(y + y0) * pw + x + x0] > 127) {
        final int k = y * bw + x;
        final double dr = cr[k] - mr, dg = cg[k] - mg, db = cb[k] - mb;
        v += dr * dr + dg * dg + db * db;
      }
    }
  }
  final double std = math.sqrt(v / nc);
  final double tol = (2.5 * std + 14).clamp(20.0, 80.0).toDouble();
  final double tol2 = tol * tol;
  final Uint8List acc = Uint8List(bw * bh);
  final Int32List queue = Int32List(bw * bh);
  int qh = 0, qt = 0;
  for (int y = 0; y < bh; y++) {
    for (int x = 0; x < bw; x++) {
      final int g = (y + y0) * pw + x + x0;
      if (core[g] > 127 && stroke[g] > 127) {
        acc[y * bw + x] = 1;
        queue[qt++] = y * bw + x;
      }
    }
  }
  while (qh < qt) {
    final int k = queue[qh++];
    final int x = k % bw, y = k ~/ bw;
    for (int d = 0; d < 4; d++) {
      final int nx = x + (d == 0 ? 1 : d == 1 ? -1 : 0), ny = y + (d == 2 ? 1 : d == 3 ? -1 : 0);
      if (nx < 0 || ny < 0 || nx >= bw || ny >= bh) continue;
      final int nk = ny * bw + nx;
      if (acc[nk] != 0 || stroke[(ny + y0) * pw + nx + x0] <= 127) continue;
      final double dr = cr[nk] - mr, dg = cg[nk] - mg, db = cb[nk] - mb;
      if (dr * dr + dg * dg + db * db <= tol2) {
        acc[nk] = 1;
        queue[qt++] = nk;
      }
    }
  }
  // Ferme les petits trous (texte sur une carte, grain) : un pixel du trait entouré en majorité de pixels retenus est retenu.
  for (int pass = 0; pass < 2; pass++) {
    final Uint8List add = Uint8List(bw * bh);
    for (int y = 1; y < bh - 1; y++) {
      for (int x = 1; x < bw - 1; x++) {
        final int k = y * bw + x;
        if (acc[k] != 0 || stroke[(y + y0) * pw + x + x0] <= 127) continue;
        int c = 0;
        for (int dy = -1; dy <= 1; dy++) {
          for (int dx = -1; dx <= 1; dx++) {
            if ((dx != 0 || dy != 0) && acc[k + dy * bw + dx] != 0) c++;
          }
        }
        if (c >= 5) add[k] = 1;
      }
    }
    for (int k = 0; k < add.length; k++) {
      if (add[k] != 0) acc[k] = 1;
    }
  }
  for (int y = 0; y < bh; y++) {
    for (int x = 0; x < bw; x++) {
      if (acc[y * bw + x] != 0) out[(y + y0) * pw + x + x0] = 255;
    }
  }
  return out;
}

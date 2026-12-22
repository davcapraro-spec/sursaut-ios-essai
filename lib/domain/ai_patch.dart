import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'lama_prep.dart';

/// Rustine de « Supprimer (IA) » : une fenêtre carrée de la photo, reconstruite par LaMa (512 ou 800 de côté), posée sur la photo AVANT les réglages.
///
/// Une rustine est enregistrée en proportions de l'image (elle s'applique donc à la taille d'aperçu comme à la pleine résolution) :
/// `id`, `x0` et `y0` (coin haut gauche, parts de la largeur et de la hauteur), `s` (côté, part de la largeur), `z` (image RVBA 512 x 512,
/// l'alpha étant le fondu du bord de la zone, en PNG puis en base64).
typedef AiPatch = Map<String, dynamic>;

/// Fenêtre carrée autour de la zone, en pixels de la photo. [tooBig] : la zone dépasse ce que LaMa peut traiter d'un coup.
class AiWindow {
  const AiWindow(this.x0, this.y0, this.side, this.tooBig);
  final int x0;
  final int y0;
  final int side;
  final bool tooBig;
}

/// Contexte donné à LaMa autour de la zone (fenêtre = 1,8 fois la zone) ; la fenêtre fait au moins [kAiMinWindow] pixels.
const double kAiContext = 1.8;
const int kAiMinWindow = 160;

/// Fenêtre de LaMa pour la zone [plane] (255 = zone, taille [pw] x [ph]) d'une photo [w] x [h] ; null si la zone est vide.
AiWindow? aiWindow(Uint8List plane, int pw, int ph, int w, int h) {
  int minX = pw, minY = ph, maxX = -1, maxY = -1;
  for (int y = 0; y < ph; y++) {
    for (int x = 0; x < pw; x++) {
      if (plane[y * pw + x] > 127) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
      }
    }
  }
  if (maxX < 0) return null;
  final double bw = (maxX - minX + 1) / pw * w;
  final double bh = (maxY - minY + 1) / ph * h;
  final int limit = math.min(w, h);
  final double wanted = math.max(bw, bh) * kAiContext;
  final int side = math.max(math.min(kAiMinWindow, limit), math.min(limit, wanted.round()));
  final double cx = (minX + maxX + 1) / 2 / pw * w;
  final double cy = (minY + maxY + 1) / 2 / ph * h;
  final int x0 = (cx - side / 2).round().clamp(0, w - side).toInt();
  final int y0 = (cy - side / 2).round().clamp(0, h - side).toInt();
  return AiWindow(x0, y0, side, wanted > limit * 1.02);
}

/// Même centre que [win], contexte multiplié par [k] (variantes rapides de LaMa) ; borné à la photo [w] x [h].
AiWindow scaleAiWindow(AiWindow win, double k, int w, int h) {
  final int limit = math.min(w, h);
  final int side = math.max(math.min(kAiMinWindow, limit), math.min(limit, (win.side * k).round()));
  final double cx = win.x0 + win.side / 2, cy = win.y0 + win.side / 2;
  final int x0 = (cx - side / 2).round().clamp(0, w - side).toInt();
  final int y0 = (cy - side / 2).round().clamp(0, h - side).toInt();
  return AiWindow(x0, y0, side, win.tooBig || side >= limit);
}

/// Masque [side] x [side] de la fenêtre (255 = à remplir), pris dans le plan de la zone.
Uint8List aiWindowMask(Uint8List plane, int pw, int ph, int w, int h, AiWindow win, {int side = kLamaSide}) {
  final Uint8List m = Uint8List(side * side);
  for (int oy = 0; oy < side; oy++) {
    final int py = ((win.y0 + (oy + 0.5) * win.side / side) / h * ph).floor().clamp(0, ph - 1).toInt();
    for (int ox = 0; ox < side; ox++) {
      final int px = ((win.x0 + (ox + 0.5) * win.side / side) / w * pw).floor().clamp(0, pw - 1).toInt();
      if (plane[py * pw + px] > 127) m[oy * side + ox] = 255;
    }
  }
  return m;
}

/// Retire de [mask] (255 = à remplir) tout ce qui est protégé dans [protect] (même taille ; 255 = à garder). Rend une copie.
Uint8List subtractProtected(Uint8List mask, Uint8List protect) {
  final Uint8List out = Uint8List.fromList(mask);
  final int n = math.min(mask.length, protect.length);
  for (int i = 0; i < n; i++) {
    if (protect[i] > 127) out[i] = 0;
  }
  return out;
}

/// Agrandit la zone de [r] pixels (le halo et le bord de l'objet partent avec lui).
Uint8List growMask(Uint8List mask, int r, {int side = kLamaSide}) {
  if (r <= 0) return Uint8List.fromList(mask);
  final int n = side;
  final Uint8List tmp = Uint8List(n * n);
  final Uint8List out = Uint8List(n * n);
  for (int y = 0; y < n; y++) {
    for (int x = 0; x < n; x++) {
      int v = 0;
      for (int k = math.max(0, x - r); k <= math.min(n - 1, x + r); k++) {
        if (mask[y * n + k] > 127) {
          v = 255;
          break;
        }
      }
      tmp[y * n + x] = v;
    }
  }
  for (int y = 0; y < n; y++) {
    for (int x = 0; x < n; x++) {
      int v = 0;
      for (int k = math.max(0, y - r); k <= math.min(n - 1, y + r); k++) {
        if (tmp[k * n + x] > 0) {
          v = 255;
          break;
        }
      }
      out[y * n + x] = v;
    }
  }
  return out;
}

/// Fondu du bord : le masque flouté de [r] pixels (deux passages de moyenne), 0..255.
Uint8List featherAlpha(Uint8List mask, int r, {int side = kLamaSide}) {
  final int n = side;
  List<double> cur = <double>[for (int i = 0; i < n * n; i++) mask[i] > 127 ? 255.0 : 0.0];
  for (int pass = 0; pass < 2; pass++) {
    final List<double> a = List<double>.filled(n * n, 0);
    final List<double> b = List<double>.filled(n * n, 0);
    for (int y = 0; y < n; y++) {
      for (int x = 0; x < n; x++) {
        double s = 0;
        int c = 0;
        for (int k = math.max(0, x - r); k <= math.min(n - 1, x + r); k++) {
          s += cur[y * n + k];
          c++;
        }
        a[y * n + x] = s / c;
      }
    }
    for (int y = 0; y < n; y++) {
      for (int x = 0; x < n; x++) {
        double s = 0;
        int c = 0;
        for (int k = math.max(0, y - r); k <= math.min(n - 1, y + r); k++) {
          s += a[k * n + x];
          c++;
        }
        b[y * n + x] = s / c;
      }
    }
    cur = b;
  }
  return Uint8List.fromList(<int>[for (final double v in cur) v.round().clamp(0, 255).toInt()]);
}

/// Écart de couleur maximal (en niveaux) que [matchColor] corrige.
const double kColorMax = 24;

/// Recale la couleur moyenne de la zone remplie sur celle de la couronne de la photo autour de la zone (le remplissage de LaMa tire
/// parfois vers le sombre ou le froid). La couronne commence un peu après le bord de la zone, pour ne pas prendre le bord de l'objet
/// ni son ombre. Écart plafonné à [kColorMax] niveaux par couleur ; rend une copie de [filled] (inchangée si la couronne est trop petite).
Uint8List matchColor(Uint8List orig, Uint8List mask, Uint8List filled, {int side = kLamaSide}) {
  final double sc = side / kLamaSide;
  final Uint8List near = growMask(mask, (30 * sc).round(), side: side);
  final Uint8List tight = growMask(mask, (6 * sc).round(), side: side);
  final Uint8List ring = Uint8List(side * side);
  int count = 0;
  for (int i = 0; i < side * side; i++) {
    if (near[i] > 0 && tight[i] == 0) {
      ring[i] = 255;
      count++;
    }
  }
  final Uint8List out = Uint8List.fromList(filled);
  if (count < 200) return out;
  final List<double> want = lamaMeanColor(orig, ring, side: side);
  final List<double> have = lamaMeanColor(filled, mask, side: side);
  final List<double> d = <double>[
    for (int c = 0; c < 3; c++) (want[c] - have[c]).clamp(-kColorMax, kColorMax).toDouble(),
  ];
  for (int i = 0; i < side * side; i++) {
    if (mask[i] <= 127) continue;
    for (int c = 0; c < 3; c++) {
      out[i * 4 + c] = (out[i * 4 + c] + d[c]).round().clamp(0, 255).toInt();
    }
  }
  return out;
}

/// Recale le remplissage sur le bord de la zone (recollage « sans couture » de la couleur) : sur une grille grossière, l'écart entre la photo
/// juste autour de la zone et le remplissage juste à l'intérieur du bord est calculé, puis étalé dans toute la zone (moyenne des voisins, comme une
/// membrane tendue sur le bord). Le remplissage rejoint ainsi la couleur et la luminosité de la photo à chaque endroit du contour, sans toucher
/// au contraste ni à la texture. Écart plafonné à [maxShift] niveaux par couleur ; rend une copie de [filled] (inchangée sans bord exploitable).
/// [interior] (0 à 1) : force l'éclairage d'ensemble de l'intérieur de la zone à suivre celui du contour (couleur de la photo autour, étalée
/// dans la zone) ; le détail fin du remplissage (plis) est gardé. 0 : seulement le bord. Écart intérieur plafonné à [maxInterior] niveaux.
Uint8List matchBoundary(Uint8List orig, Uint8List mask, Uint8List filled,
    {int side = kLamaSide, double maxShift = 30, double interior = 0, double maxInterior = 60}) {
  const int s = 8;
  final int g = side ~/ s;
  final Uint8List out = Uint8List.fromList(filled);
  final Float64List hole = Float64List(g * g);
  final List<Float64List> origOut = <Float64List>[for (int c = 0; c < 3; c++) Float64List(g * g)];
  final List<Float64List> fillIn = <Float64List>[for (int c = 0; c < 3; c++) Float64List(g * g)];
  final Uint8List hasOut = Uint8List(g * g);
  for (int gy = 0; gy < g; gy++) {
    for (int gx = 0; gx < g; gx++) {
      int nIn = 0, nOut = 0;
      final List<double> so = <double>[0, 0, 0], sf = <double>[0, 0, 0];
      for (int y = gy * s; y < (gy + 1) * s; y++) {
        for (int x = gx * s; x < (gx + 1) * s; x++) {
          final int i = y * side + x;
          if (mask[i] > 127) {
            nIn++;
            for (int c = 0; c < 3; c++) {
              sf[c] += filled[i * 4 + c];
            }
          } else {
            nOut++;
            for (int c = 0; c < 3; c++) {
              so[c] += orig[i * 4 + c];
            }
          }
        }
      }
      final int k = gy * g + gx;
      if (nIn * 2 >= s * s) {
        hole[k] = 1;
        for (int c = 0; c < 3; c++) {
          fillIn[c][k] = sf[c] / nIn * 1.0;
        }
      }
      if (nOut > 0) {
        hasOut[k] = 1;
        for (int c = 0; c < 3; c++) {
          origOut[c][k] = so[c] / nOut;
        }
      }
    }
  }
  // Couleur du remplissage « juste à l'intérieur du bord », prolongée de quelques cases vers l'extérieur (moyenne normalisée).
  final Float64List den = _boxBlur(hole, g, 3);
  final List<Float64List> numer = <Float64List>[
    for (int c = 0; c < 3; c++)
      _boxBlur(Float64List.fromList(<double>[for (int k = 0; k < g * g; k++) fillIn[c][k] * hole[k]]), g, 3),
  ];
  // 0 : hors champ, 1 : case de la zone (libre), 2 : case de bord (valeur imposée).
  final Uint8List kind = Uint8List(g * g);
  final List<Float64List> field = <Float64List>[for (int c = 0; c < 3; c++) Float64List(g * g)];
  final List<double> meanB = <double>[0, 0, 0];
  int bandCount = 0;
  for (int k = 0; k < g * g; k++) {
    if (hole[k] > 0) {
      kind[k] = 1;
    } else if (hasOut[k] == 1 && den[k] > 0.03) {
      kind[k] = 2;
      bandCount++;
      for (int c = 0; c < 3; c++) {
        final double b = (origOut[c][k] - numer[c][k] / den[k]).clamp(-maxShift, maxShift).toDouble();
        field[c][k] = b;
        meanB[c] += b;
      }
    }
  }
  if (bandCount < 8) return out;
  for (int k = 0; k < g * g; k++) {
    if (kind[k] == 1) {
      for (int c = 0; c < 3; c++) {
        field[c][k] = meanB[c] / bandCount;
      }
    }
  }
  // Relaxation : l'écart du bord se répartit dans toute la zone.
  _relax(kind, field, g, 400);
  if (interior > 0) {
    // Éclairage d'ensemble : la couleur de la photo autour du contour, étalée dans la zone, remplace la lumière d'ensemble du remplissage
    // (sa moyenne locale sur ≈ 7 cases) ; le détail fin du remplissage reste.
    final List<Float64List> tgt = <Float64List>[for (int c = 0; c < 3; c++) Float64List(g * g)];
    final List<double> meanO = <double>[0, 0, 0];
    for (int k = 0; k < g * g; k++) {
      if (kind[k] == 2) {
        for (int c = 0; c < 3; c++) {
          tgt[c][k] = origOut[c][k];
          meanO[c] += origOut[c][k];
        }
      }
    }
    for (int k = 0; k < g * g; k++) {
      if (kind[k] == 1) {
        for (int c = 0; c < 3; c++) {
          tgt[c][k] = meanO[c] / bandCount;
        }
      }
    }
    _relax(kind, tgt, g, 400);
    for (int k = 0; k < g * g; k++) {
      if (kind[k] != 1) continue;
      for (int c = 0; c < 3; c++) {
        final double d = (tgt[c][k] - numer[c][k] / den[k]).clamp(-maxInterior, maxInterior).toDouble();
        field[c][k] = (1 - interior) * field[c][k] + interior * d;
      }
    }
  }
  // Agrandissement (interpolation entre les centres de cases) et application.
  double at(int c, int gx, int gy) {
    final int x = gx.clamp(0, g - 1).toInt(), y = gy.clamp(0, g - 1).toInt();
    final int k = y * g + x;
    return kind[k] > 0 ? field[c][k] : 0.0;
  }

  for (int y = 0; y < side; y++) {
    final double v = (y + 0.5) / s - 0.5;
    final int y0 = v.floor();
    final double ty = v - y0;
    for (int x = 0; x < side; x++) {
      final double u = (x + 0.5) / s - 0.5;
      final int x0 = u.floor();
      final double tx = u - x0;
      for (int c = 0; c < 3; c++) {
        final double d = (at(c, x0, y0) * (1 - tx) + at(c, x0 + 1, y0) * tx) * (1 - ty) +
            (at(c, x0, y0 + 1) * (1 - tx) + at(c, x0 + 1, y0 + 1) * tx) * ty;
        if (d.abs() < 0.5) continue;
        out[(y * side + x) * 4 + c] = (filled[(y * side + x) * 4 + c] + d).round().clamp(0, 255).toInt();
      }
    }
  }
  return out;
}

/// Relaxation (moyenne des voisins, légèrement surrelaxée) sur la grille [g] x [g] : les cases libres (1) prennent la moyenne de leurs voisines, les
/// cases imposées (2) ne bougent pas.
void _relax(Uint8List kind, List<Float64List> field, int g, int iterations) {
  for (int it = 0; it < iterations; it++) {
    for (int gy = 0; gy < g; gy++) {
      for (int gx = 0; gx < g; gx++) {
        final int k = gy * g + gx;
        if (kind[k] != 1) continue;
        final int l = gx > 0 && kind[k - 1] > 0 ? k - 1 : -1;
        final int r = gx < g - 1 && kind[k + 1] > 0 ? k + 1 : -1;
        final int u = gy > 0 && kind[k - g] > 0 ? k - g : -1;
        final int d = gy < g - 1 && kind[k + g] > 0 ? k + g : -1;
        final int cnt = (l >= 0 ? 1 : 0) + (r >= 0 ? 1 : 0) + (u >= 0 ? 1 : 0) + (d >= 0 ? 1 : 0);
        if (cnt == 0) continue;
        for (int c = 0; c < 3; c++) {
          final Float64List f = field[c];
          final double sum = (l >= 0 ? f[l] : 0) + (r >= 0 ? f[r] : 0) + (u >= 0 ? f[u] : 0) + (d >= 0 ? f[d] : 0);
          f[k] += 1.7 * (sum / cnt - f[k]);
        }
      }
    }
  }
}

Float64List _integral(int n, double Function(int) f) {
  final int m = n + 1;
  final Float64List s = Float64List(m * m);
  for (int y = 0; y < n; y++) {
    double row = 0;
    for (int x = 0; x < n; x++) {
      row += f(y * n + x);
      s[(y + 1) * m + x + 1] = s[y * m + x + 1] + row;
    }
  }
  return s;
}

double _boxSum(Float64List s, int n, int x, int y, int w, int h) {
  final int m = n + 1;
  return s[(y + h) * m + x + w] - s[y * m + x + w] - s[(y + h) * m + x] + s[y * m + x];
}

/// Moyenne (flou en boîte, rayon [r]) d'un plan carré [n] x [n].
Float64List _boxBlur(Float64List src, int n, int r) {
  final Float64List tmp = Float64List(n * n);
  final Float64List out = Float64List(n * n);
  for (int y = 0; y < n; y++) {
    for (int x = 0; x < n; x++) {
      double sum = 0;
      final int a = math.max(0, x - r), b = math.min(n - 1, x + r);
      for (int k = a; k <= b; k++) {
        sum += src[y * n + k];
      }
      tmp[y * n + x] = sum / (b - a + 1);
    }
  }
  for (int y = 0; y < n; y++) {
    final int a = math.max(0, y - r), b = math.min(n - 1, y + r);
    for (int x = 0; x < n; x++) {
      double sum = 0;
      for (int k = a; k <= b; k++) {
        sum += tmp[k * n + x];
      }
      out[y * n + x] = sum / (b - a + 1);
    }
  }
  return out;
}

/// Remet de la vraie texture (le détail fin : luminance moins sa moyenne locale) dans la zone remplie, qui est trop lisse : des petits blocs de
/// détail sont repris ailleurs dans la photo, hors de la zone, là où la couleur moyenne ressemble le plus à celle du bloc rempli, puis fondus
/// entre eux. Même résultat à chaque calcul. Rend null s'il n'y a pas assez de photo autour pour en reprendre.
Uint8List? restoreTexture(Uint8List orig, Uint8List mask, Uint8List filled, {int side = kLamaSide}) {
  final int n = side;
  final double sc = n / kLamaSide;
  final int bs = (16 * sc).round().clamp(8, 32).toInt();
  final int step = bs ~/ 2;
  if (n < bs * 3) return null;
  final Float64List luma = Float64List(n * n);
  for (int i = 0; i < n * n; i++) {
    luma[i] = 0.299 * orig[i * 4] + 0.587 * orig[i * 4 + 1] + 0.114 * orig[i * 4 + 2];
  }
  final Float64List low = _boxBlur(luma, n, math.max(2, (4 * sc).round()));
  final Uint8List grown = growMask(mask, (10 * sc).round(), side: n);
  final Float64List inMask = _integral(n, (int i) => mask[i] > 127 ? 1.0 : 0.0);
  final Float64List inGrown = _integral(n, (int i) => grown[i] > 127 ? 1.0 : 0.0);
  final List<Float64List> o = <Float64List>[
    for (int c = 0; c < 3; c++) _integral(n, (int i) => orig[i * 4 + c].toDouble()),
  ];
  final List<Float64List> f = <Float64List>[
    for (int c = 0; c < 3; c++) _integral(n, (int i) => filled[i * 4 + c].toDouble()),
  ];
  // Boîte de la zone : la texture est d'abord cherchée dans une bande autour d'elle (le tissu voisin ressemble au tissu manquant) ;
  // si la bande offre trop peu de blocs, on élargit à toute la fenêtre.
  int zx0 = n, zy0 = n, zx1 = -1, zy1 = -1;
  for (int y = 0; y < n; y++) {
    for (int x = 0; x < n; x++) {
      if (mask[y * n + x] > 127) {
        if (x < zx0) zx0 = x;
        if (x > zx1) zx1 = x;
        if (y < zy0) zy0 = y;
        if (y > zy1) zy1 = y;
      }
    }
  }
  final List<int> all = <int>[];
  final List<int> near = <int>[];
  final int margin = math.max(bs * 4, ((zx1 - zx0 + 1 > zy1 - zy0 + 1 ? zx1 - zx0 + 1 : zy1 - zy0 + 1) * 0.6).round());
  for (int y = 0; y + bs <= n; y += 4) {
    for (int x = 0; x + bs <= n; x += 4) {
      if (_boxSum(inGrown, n, x, y, bs, bs) != 0) continue;
      all.add(y * n + x);
      if (x + bs > zx0 - margin && x < zx1 + 1 + margin && y + bs > zy0 - margin && y < zy1 + 1 + margin) near.add(y * n + x);
    }
  }
  final List<int> cands = near.length >= 50 ? near : all;
  if (cands.length < 50) return null;
  int seed = 54321;
  int rnd(int k) {
    seed = (seed * 1103515245 + 12345) & 0x7fffffff;
    return seed % k;
  }
  final List<double> win = <double>[for (int i = 0; i < bs; i++) math.pow(math.sin(math.pi * (i + 0.5) / bs), 2).toDouble()];
  final Float64List acc = Float64List(n * n);
  final Float64List wsum = Float64List(n * n);
  final double area = (bs * bs).toDouble();
  final Map<int, int> used = <int, int>{};
  for (int ty = 0; ty + bs <= n; ty += step) {
    for (int tx = 0; tx + bs <= n; tx += step) {
      if (_boxSum(inMask, n, tx, ty, bs, bs) == 0) continue;
      final List<double> want = <double>[for (int c = 0; c < 3; c++) _boxSum(f[c], n, tx, ty, bs, bs) / area];
      int best = -1;
      double bestScore = 1e9;
      double bestD = 1e9;
      for (int t = 0; t < 120; t++) {
        final int cand = cands[rnd(cands.length)];
        final int cx = cand % n, cy = cand ~/ n;
        double d = 0;
        for (int c = 0; c < 3; c++) {
          d += (_boxSum(o[c], n, cx, cy, bs, bs) / area - want[c]).abs();
        }
        // Un bloc source déjà beaucoup repris est pénalisé : sinon les mêmes petits motifs se répètent dans la zone.
        final double score = d + 30.0 * (used[(cy ~/ bs) * 100000 + cx ~/ bs] ?? 0);
        if (score < bestScore) {
          bestScore = score;
          bestD = d;
          best = cand;
        }
      }
      if (best < 0 || bestD > 150) continue;
      final int cx = best % n, cy = best ~/ n;
      final int usedKey = (cy ~/ bs) * 100000 + cx ~/ bs;
      used[usedKey] = (used[usedKey] ?? 0) + 1;
      for (int yy = 0; yy < bs; yy++) {
        for (int xx = 0; xx < bs; xx++) {
          final double w = win[yy] * win[xx];
          final int si = (cy + yy) * n + cx + xx;
          final int ti = (ty + yy) * n + tx + xx;
          acc[ti] += (luma[si] - low[si]) * w;
          wsum[ti] += w;
        }
      }
    }
  }
  // Le fondu des blocs qui se recouvrent moyenne des textures différentes : le détail perd de l'amplitude et la zone paraît plus lisse que la
  // photo. On le remet à l'amplitude mesurée sur la couronne autour de la zone (gain limité entre 1 et 1,5).
  double zoneSq = 0, ringSq = 0;
  int zoneN = 0, ringN = 0;
  for (int i = 0; i < n * n; i++) {
    if (mask[i] > 127) {
      if (wsum[i] < 0.05) continue;
      final double d = acc[i] / wsum[i];
      zoneSq += d * d;
      zoneN++;
    } else if (grown[i] > 127) {
      final double d = luma[i] - low[i];
      ringSq += d * d;
      ringN++;
    }
  }
  double gain = 1;
  double ringStd = 0;
  if (ringN > 50) ringStd = math.sqrt(ringSq / ringN);
  if (zoneN > 50 && ringN > 50) {
    final double sz = math.sqrt(zoneSq / zoneN);
    if (sz > 0.3) gain = (ringStd / sz).clamp(1.0, 1.5).toDouble();
  }
  // Les blocs sans bon candidat laissaient des zones lisses aux bords droits : elles reçoivent au moins du grain à l'amplitude de la couronne.
  final double fillStd = math.min(8.0, ringStd * 0.8);
  int gseed = 4242;
  double grnd() {
    gseed = (gseed * 1103515245 + 12345) & 0x7fffffff;
    return gseed / 0x7fffffff;
  }
  final Uint8List out = Uint8List.fromList(filled);
  for (int i = 0; i < n * n; i++) {
    if (mask[i] <= 127) continue;
    if (wsum[i] < 0.05) {
      if (fillStd < 0.4) continue;
      final double g = (grnd() + grnd() + grnd() + grnd() - 2) * 1.7 * fillStd;
      for (int c = 0; c < 3; c++) {
        out[i * 4 + c] = (out[i * 4 + c] + g).round().clamp(0, 255).toInt();
      }
      continue;
    }
    final double d = (acc[i] / wsum[i] * gain).clamp(-40.0, 40.0).toDouble();
    for (int c = 0; c < 3; c++) {
      out[i * 4 + c] = (out[i * 4 + c] + d).round().clamp(0, 255).toInt();
    }
  }
  return out;
}

/// Remet le grain de la photo dans la zone remplie : écart-type du détail fin (luminance moins sa moyenne 3 x 3) mesuré sur la couronne
/// autour de la zone, bruit à graine fixe (même résultat à chaque calcul), plafonné à [kGrainMax] niveaux.
const double kGrainMax = 6;
Uint8List matchGrain(Uint8List orig, Uint8List mask, Uint8List filled, {int side = kLamaSide}) {
  final int n = side;
  final double sc = side / kLamaSide;
  final Uint8List near = growMask(mask, (14 * sc).round(), side: side);
  final Uint8List tight = growMask(mask, (3 * sc).round(), side: side);
  double luma(int i) => 0.299 * orig[i * 4] + 0.587 * orig[i * 4 + 1] + 0.114 * orig[i * 4 + 2];
  double sum = 0;
  int count = 0;
  for (int y = 1; y < n - 1; y += 2) {
    for (int x = 1; x < n - 1; x += 2) {
      final int i = y * n + x;
      if (near[i] == 0 || tight[i] > 0) continue;
      double mean = 0;
      for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
          mean += luma(i + dy * n + dx);
        }
      }
      final double d = luma(i) - mean / 9;
      sum += d * d;
      count++;
    }
  }
  final Uint8List out = Uint8List.fromList(filled);
  if (count < 200) return out;
  final double std = math.min(kGrainMax, math.sqrt(sum / count) * 1.2);
  if (std < 0.4) return out;
  int seed = 12345;
  double rnd() {
    seed = (seed * 1103515245 + 12345) & 0x7fffffff;
    return seed / 0x7fffffff;
  }
  for (int i = 0; i < n * n; i++) {
    if (mask[i] <= 127) continue;
    final double g = (rnd() + rnd() + rnd() + rnd() - 2) * 1.7 * std; // ≈ gaussien d'écart-type std
    for (int c = 0; c < 3; c++) {
      out[i * 4 + c] = (out[i * 4 + c] + g).round().clamp(0, 255).toInt();
    }
  }
  return out;
}

/// Mélange deux images RVBA de même taille : [a] x (1 - t) + [b] x t, sur les trois couleurs (le canal alpha de [a] est gardé).
Uint8List mixPixels(Uint8List a, Uint8List b, double t) {
  final double k = t.clamp(0.0, 1.0).toDouble();
  final Uint8List out = Uint8List.fromList(a);
  for (int i = 0; i < a.length; i += 4) {
    for (int c = 0; c < 3; c++) {
      out[i + c] = (a[i + c] * (1 - k) + b[i + c] * k).round().clamp(0, 255).toInt();
    }
  }
  return out;
}

/// Construit la rustine : [filled] (RVBA [side] x [side], après remise du grain), [alpha] (fondu), fenêtre [win] sur la photo [w] x [h].
AiPatch makeAiPatch({required Uint8List filled, required Uint8List alpha, required AiWindow win, required int w, required int h, required String id, int side = kLamaSide}) {
  final Uint8List rgba = Uint8List.fromList(filled);
  for (int i = 0; i < side * side; i++) {
    rgba[i * 4 + 3] = alpha[i];
  }
  return <String, dynamic>{
    'id': id,
    'x0': win.x0 / w,
    'y0': win.y0 / h,
    's': win.side / w,
    'z': base64Encode(img.encodePng(img.Image.fromBytes(width: side, height: side, bytes: rgba.buffer, numChannels: 4))),
  };
}

/// Image RVBA carrée de la rustine (512 ou 800 de côté ; null si elle est illisible).
Uint8List? patchPixels(AiPatch p) {
  try {
    final img.Image? im = img.decodePng(base64Decode('${p['z']}'));
    if (im == null || im.width != im.height || (im.width != kLamaSide && im.width != kLamaBigSide)) return null;
    final int n = im.width;
    final Uint8List px = Uint8List(n * n * 4);
    int i = 0;
    for (int y = 0; y < n; y++) {
      for (int x = 0; x < n; x++) {
        final img.Pixel q = im.getPixel(x, y);
        px[i++] = q.r.toInt();
        px[i++] = q.g.toInt();
        px[i++] = q.b.toInt();
        px[i++] = im.numChannels >= 4 ? q.a.toInt() : 255;
      }
    }
    return px;
  } catch (_) {
    return null;
  }
}

/// Pose les rustines sur une copie de [rgba] (photo [w] x [h]) ; rend [rgba] lui-même s'il n'y en a pas.
Uint8List applyAiPatches(Uint8List rgba, int w, int h, List<AiPatch> patches) {
  if (patches.isEmpty) return rgba;
  final Uint8List out = Uint8List.fromList(rgba);
  for (final AiPatch p in patches) {
    final Uint8List? px = patchPixels(p);
    final num? fx = p['x0'] as num?, fy = p['y0'] as num?, fs = p['s'] as num?;
    if (px == null || fx == null || fy == null || fs == null) continue;
    final int x0 = (fx * w).round(), y0 = (fy * h).round(), side = (fs * w).round();
    if (side < 8) continue;
    final int ps = math.sqrt(px.length / 4).round();
    final double k = ps / side;
    for (int y = math.max(0, y0); y < math.min(h, y0 + side); y++) {
      final double v = (y - y0 + 0.5) * k - 0.5;
      final int iy = v.floor().clamp(0, ps - 2).toInt();
      final double ty = (v - iy).clamp(0.0, 1.0).toDouble();
      for (int x = math.max(0, x0); x < math.min(w, x0 + side); x++) {
        final double u = (x - x0 + 0.5) * k - 0.5;
        final int ix = u.floor().clamp(0, ps - 2).toInt();
        final double tx = (u - ix).clamp(0.0, 1.0).toDouble();
        final int a00 = (iy * ps + ix) * 4, a10 = a00 + 4, a01 = a00 + ps * 4, a11 = a01 + 4;
        double s(int c) =>
            (px[a00 + c] * (1 - tx) + px[a10 + c] * tx) * (1 - ty) + (px[a01 + c] * (1 - tx) + px[a11 + c] * tx) * ty;
        final double alpha = s(3) / 255;
        if (alpha <= 0.002) continue;
        final int o = (y * w + x) * 4;
        for (int c = 0; c < 3; c++) {
          out[o + c] = (out[o + c] * (1 - alpha) + s(c) * alpha).round().clamp(0, 255).toInt();
        }
      }
    }
  }
  return out;
}

const String kAiPatchKey = 'ai_patches';

/// Sépare les rustines du reste d'un fichier de retouche.
(List<AiPatch>, Map<String, dynamic>) splitAiPatches(Map<String, dynamic> extra) {
  final Object? raw = extra[kAiPatchKey];
  final Map<String, dynamic> rest = Map<String, dynamic>.of(extra)..remove(kAiPatchKey);
  if (raw is! List<dynamic>) return (<AiPatch>[], rest);
  return (<AiPatch>[for (final Object? p in raw) if (p is Map<String, dynamic> && p['z'] is String) Map<String, dynamic>.of(p)], rest);
}

bool aiPatchesEqual(List<AiPatch> a, List<AiPatch> b) {
  if (a.length != b.length) return false;
  for (int i = 0; i < a.length; i++) {
    if (a[i]['id'] != b[i]['id']) return false;
  }
  return true;
}

List<AiPatch> copyAiPatches(List<AiPatch> l) => <AiPatch>[for (final AiPatch p in l) p];

/// Recale la luminosité moyenne ET le contraste du remplissage sur ceux de la photo juste autour de la zone (couronne comme [matchColor]).
/// Sur la luminance seulement : la teinte du remplissage n'est pas touchée. Le gain de contraste est limité à [0,6 ; 1,6] et l'écart de moyenne à
/// [maxShift] niveaux. [amount] (0 à 1) : part de la correction appliquée. Rend une copie de [filled] (inchangée si la couronne ou la zone est trop petite).
Uint8List matchRing(Uint8List orig, Uint8List mask, Uint8List filled, {int side = kLamaSide, double amount = 1.0, double maxShift = 50}) {
  final double sc = side / kLamaSide;
  final Uint8List near = growMask(mask, (30 * sc).round(), side: side);
  final Uint8List tight = growMask(mask, (6 * sc).round(), side: side);
  final Uint8List out = Uint8List.fromList(filled);
  double sr = 0, sr2 = 0, sf = 0, sf2 = 0;
  int cr = 0, cf = 0;
  for (int i = 0; i < side * side; i++) {
    if (near[i] > 0 && tight[i] == 0) {
      final double y = 0.2126 * orig[i * 4] + 0.7152 * orig[i * 4 + 1] + 0.0722 * orig[i * 4 + 2];
      sr += y;
      sr2 += y * y;
      cr++;
    } else if (mask[i] > 127) {
      final double y = 0.2126 * filled[i * 4] + 0.7152 * filled[i * 4 + 1] + 0.0722 * filled[i * 4 + 2];
      sf += y;
      sf2 += y * y;
      cf++;
    }
  }
  if (cr < 200 || cf < 50) return out;
  final double mr = sr / cr, mf = sf / cf;
  final double dr = math.sqrt(math.max(0, sr2 / cr - mr * mr));
  final double df = math.sqrt(math.max(0, sf2 / cf - mf * mf));
  final double k = df < 1e-3 ? 1.0 : (dr / df).clamp(0.6, 1.6).toDouble();
  final double a = amount.clamp(0.0, 1.0).toDouble();
  for (int i = 0; i < side * side; i++) {
    if (mask[i] <= 127) continue;
    final double y = 0.2126 * filled[i * 4] + 0.7152 * filled[i * 4 + 1] + 0.0722 * filled[i * 4 + 2];
    final double target = mr + (y - mf) * k;
    final double d = ((target - y) * a).clamp(-maxShift, maxShift).toDouble();
    for (int c = 0; c < 3; c++) {
      out[i * 4 + c] = (out[i * 4 + c] + d).round().clamp(0, 255).toInt();
    }
  }
  return out;
}

/// Remplissage par copie de morceaux de la photo (méthode « exemplar », comme Criminisi) : la zone est comblée du bord vers le centre ; pour chaque
/// morceau de [half] x 2 + 1 pixels de côté, on cherche dans la photo (hors zone) le morceau qui ressemble le plus à ce qui est déjà connu autour,
/// et on le recopie. La texture, les plis et la lumière viennent donc de la photo elle-même : aucun objet inventé. [seed] change les tirages
/// (une autre variante). [candidates] : nombre de morceaux essayés par endroit. Rend une image RVBA de même taille que [orig]
/// (null si la zone est vide, trop grande ou sans assez de photo autour).
Uint8List? exemplarFill(Uint8List orig, Uint8List mask, {int side = kLamaSide, int half = 5, int candidates = 600, int seed = 1}) {
  final int n = side;
  final Uint8List known = Uint8List(n * n);
  int holes = 0;
  for (int i = 0; i < n * n; i++) {
    if (mask[i] > 127) {
      holes++;
    } else {
      known[i] = 1;
    }
  }
  if (holes == 0 || holes > (n * n * 0.6).round()) return null;
  // Somme cumulée des pixels de la zone, pour savoir si un morceau touche la zone.
  final Int32List ps = Int32List((n + 1) * (n + 1));
  for (int y = 0; y < n; y++) {
    for (int x = 0; x < n; x++) {
      ps[(y + 1) * (n + 1) + x + 1] = (mask[y * n + x] > 127 ? 1 : 0) + ps[y * (n + 1) + x + 1] + ps[(y + 1) * (n + 1) + x] - ps[y * (n + 1) + x];
    }
  }
  int holeIn(int x0, int y0, int x1, int y1) =>
      ps[(y1 + 1) * (n + 1) + x1 + 1] - ps[y0 * (n + 1) + x1 + 1] - ps[(y1 + 1) * (n + 1) + x0] + ps[y0 * (n + 1) + x0];
  final List<int> sources = <int>[];
  for (int y = half; y < n - half; y++) {
    for (int x = half; x < n - half; x++) {
      if (holeIn(x - half, y - half, x + half, y + half) == 0) sources.add(y * n + x);
    }
  }
  if (sources.length < 100) return null;
  final Uint8List out = Uint8List.fromList(orig);
  final Float32List conf = Float32List(n * n);
  for (int i = 0; i < n * n; i++) {
    conf[i] = known[i].toDouble();
  }
  int state = (seed * 2654435761 + 12345) & 0x7fffffff;
  int rnd(int bound) {
    state = (state * 1103515245 + 12345) & 0x7fffffff;
    return (state >> 8) % bound;
  }

  final int reach = (n * 0.3).round(); // les morceaux sont cherchés près de l'endroit à remplir (même lumière, même texture)
  int remaining = holes;
  final List<int> offs = <int>[];
  for (int round = 0; round < 400 && remaining > 0; round++) {
    final List<int> front = <int>[];
    final List<double> prio = <double>[];
    for (int y = 0; y < n; y++) {
      for (int x = 0; x < n; x++) {
        final int i = y * n + x;
        if (known[i] == 1) continue;
        if (!((x > 0 && known[i - 1] == 1) || (x < n - 1 && known[i + 1] == 1) || (y > 0 && known[i - n] == 1) || (y < n - 1 && known[i + n] == 1))) continue;
        double s = 0;
        int c = 0;
        for (int dy = -half; dy <= half; dy++) {
          final int yy = y + dy;
          if (yy < 0 || yy >= n) continue;
          for (int dx = -half; dx <= half; dx++) {
            final int xx = x + dx;
            if (xx < 0 || xx >= n) continue;
            s += conf[yy * n + xx];
            c++;
          }
        }
        front.add(i);
        prio.add(s / c);
      }
    }
    if (front.isEmpty) break;
    final List<int> order = List<int>.generate(front.length, (int k) => k)..sort((int a, int b) => prio[b].compareTo(prio[a]));
    for (final int k in order) {
      final int p = front[k];
      if (known[p] == 1) continue;
      final int px = p % n, py = p ~/ n;
      // Les pixels connus du morceau à remplir : ce que le morceau copié doit ressembler.
      offs.clear();
      for (int dy = -half; dy <= half; dy++) {
        final int yy = py + dy;
        if (yy < 0 || yy >= n) continue;
        for (int dx = -half; dx <= half; dx++) {
          final int xx = px + dx;
          if (xx < 0 || xx >= n) continue;
          if (known[yy * n + xx] == 1) offs.add(dy * n + dx);
        }
      }
      int best = -1;
      double bestCost = double.infinity;
      int tries = 0, tested = 0;
      while (tested < candidates && tries < candidates * 6) {
        tries++;
        final int s = sources[rnd(sources.length)];
        final int sx = s % n, sy = s ~/ n;
        if ((sx - px).abs() > reach || (sy - py).abs() > reach) continue;
        tested++;
        double cost = 0;
        for (final int o in offs) {
          final int a = (p + o) * 4, b = (s + o) * 4;
          final double dr = (out[a] - orig[b]).toDouble(), dg = (out[a + 1] - orig[b + 1]).toDouble(), db = (out[a + 2] - orig[b + 2]).toDouble();
          cost += dr * dr + dg * dg + db * db;
          if (cost >= bestCost) break;
        }
        if (cost < bestCost) {
          bestCost = cost;
          best = s;
        }
      }
      if (best < 0) continue;
      final double c0 = prio[k];
      for (int dy = -half; dy <= half; dy++) {
        final int yy = py + dy;
        if (yy < 0 || yy >= n) continue;
        for (int dx = -half; dx <= half; dx++) {
          final int xx = px + dx;
          if (xx < 0 || xx >= n) continue;
          final int q = yy * n + xx;
          if (known[q] == 1) continue;
          final int a = q * 4, b = (best + dy * n + dx) * 4;
          out[a] = orig[b];
          out[a + 1] = orig[b + 1];
          out[a + 2] = orig[b + 2];
          out[a + 3] = 255;
          known[q] = 1;
          conf[q] = c0;
          remaining--;
        }
      }
    }
  }
  // Pixels restés vides (aucun morceau trouvé) : on étale la couleur voisine, de proche en proche.
  for (int pass = 0; pass < n && remaining > 0; pass++) {
    final List<int> todo = <int>[];
    for (int i = 0; i < n * n; i++) {
      if (known[i] == 1) continue;
      final int x = i % n, y = i ~/ n;
      final int from = (x > 0 && known[i - 1] == 1)
          ? i - 1
          : (x < n - 1 && known[i + 1] == 1)
              ? i + 1
              : (y > 0 && known[i - n] == 1)
                  ? i - n
                  : (y < n - 1 && known[i + n] == 1)
                      ? i + n
                      : -1;
      if (from < 0) continue;
      out[i * 4] = out[from * 4];
      out[i * 4 + 1] = out[from * 4 + 1];
      out[i * 4 + 2] = out[from * 4 + 2];
      out[i * 4 + 3] = 255;
      todo.add(i);
    }
    for (final int i in todo) {
      known[i] = 1;
      remaining--;
    }
    if (todo.isEmpty) break;
  }
  return out;
}

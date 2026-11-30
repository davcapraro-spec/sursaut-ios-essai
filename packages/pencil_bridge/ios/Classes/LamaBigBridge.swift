import CoreGraphics
import CoreML
import CoreVideo
import CryptoKit
import Flutter
import Foundation

/// ESSAI : LaMa Core ML non compressé (dépôt Hugging Face `mlboydaisuke/LaMa-CoreML`, Apache 2.0, ≈ 217 Mo, fenêtre 800 x 800).
/// Sert à savoir si les remplissages violets du LaMa compressé (6 bits, `LamaBridge`) viennent de sa compression. Ce pont est séparé
/// de `LamaBridge` : rien n'est changé dans la suppression par IA actuelle.
///
/// D'après la fiche du dépôt (non vérifié sur l'iPad) : une image couleur 800 x 800 et une image en niveaux de gris 800 x 800 en entrée,
/// une image couleur 800 x 800 en sortie. Les noms des entrées ne sont pas connus : ils sont lus dans la description du modèle
/// (entrée en niveaux de gris = masque), et rendus dans `info` pour vérification.
final class LamaBigBridge {
  static let side = 800
  private static let repo = "https://huggingface.co/mlboydaisuke/LaMa-CoreML/resolve/main/LaMa.mlpackage/"
  /// Fichiers du paquet : chemin, empreinte SHA-256 attendue (« lfs.oid » du dépôt, relevée le 30/11/2026 ; aucune pour le petit
  /// Manifest.json), taille minimale.
  private static let parts: [(path: String, sha256: String?, minBytes: Int)] = [
    ("Manifest.json", nil, 300),
    ("Data/com.apple.CoreML/model.mlmodel", "06a100ef99e0fd16326a3a8c4a687d13f7b26f544ea906a75338932d8554f953", 1_000_000),
    ("Data/com.apple.CoreML/weights/weight.bin", "d0541f6044a94cd4982bfdac074fc1ccfe11d8f1f590c299d6b5071b501fc184", 200_000_000),
  ]
  private static let lock = NSLock()
  private static var model: MLModel?
  private static var loadedUnits: MLComputeUnits = .cpuAndGPU
  private static var loadMs: Double = 0

  private static func fail(_ text: String) -> [String: Any] { return ["error": text] }

  private static func compiledURL() throws -> URL {
    let base = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let dir = base.appendingPathComponent("models", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("LaMaBig.mlmodelc", isDirectory: true)
  }

  private static func sha256(of url: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
      let chunk = autoreleasepool { handle.readData(ofLength: 4 * 1024 * 1024) }
      if chunk.isEmpty { break }
      hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private static func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576.0 : -1
  }

  /// Le modèle compilé est-il là ?
  static func status() -> [String: Any] {
    guard let url = try? compiledURL() else { return ["present": false] }
    var isDir: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
    return ["present": exists && isDir.boolValue]
  }

  /// Télécharge un fichier (bloquant) vers [dest] et le vérifie. Rend un message d'erreur, ou nil.
  private static func fetch(_ path: String, sha256 expected: String?, minBytes: Int, to dest: URL) -> String? {
    guard let url = URL(string: repo + path) else { return "Adresse de téléchargement invalide." }
    let sem = DispatchSemaphore(value: 0)
    var tmp: URL?
    var problem: String?
    let task = URLSession.shared.downloadTask(with: url) { location, response, error in
      if let error = error {
        problem = "Téléchargement impossible : \(error.localizedDescription)"
      } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
        problem = "Téléchargement refusé (code \(http.statusCode))."
      } else if let location = location {
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent("lamabig_part_\(UUID().uuidString)")
        do {
          try FileManager.default.moveItem(at: location, to: keep)
          tmp = keep
        } catch {
          problem = "Fichier téléchargé introuvable : \(error.localizedDescription)"
        }
      } else {
        problem = "Téléchargement vide."
      }
      sem.signal()
    }
    let observation = task.progress.observe(\.fractionCompleted, options: [.new]) { p, _ in
      ProgressBoard.set(String(format: "Téléchargement de LaMa : %@ %.0f %%", (path as NSString).lastPathComponent, p.fractionCompleted * 100), p.fractionCompleted)
    }
    task.resume()
    sem.wait()
    observation.invalidate()
    if let problem = problem { return problem }
    guard let file = tmp else { return "Téléchargement vide." }
    defer { try? FileManager.default.removeItem(at: file) }
    let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.intValue ?? 0
    if size < minBytes { return "Fichier téléchargé trop petit (\(size) octets) : refusé." }
    if let expected = expected {
      guard let got = sha256(of: file) else { return "Empreinte du fichier téléchargé illisible." }
      if got != expected { return "Le fichier téléchargé n'a pas la bonne empreinte (reçu \(got.prefix(12))…). Il a été refusé." }
    }
    do {
      try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? FileManager.default.removeItem(at: dest)
      try FileManager.default.copyItem(at: file, to: dest)
    } catch {
      return "Rangement du modèle impossible : \(error.localizedDescription)"
    }
    return nil
  }

  /// Télécharge le modèle (bloquant : hors du fil principal), vérifie les empreintes, compile et range.
  static func download() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    defer { ProgressBoard.clear() }
    guard let compiled = try? compiledURL() else { return fail("Dossier des modèles introuvable.") }
    if FileManager.default.fileExists(atPath: compiled.path) { return ["ok": true, "already": true] }
    let pkg = FileManager.default.temporaryDirectory.appendingPathComponent("LaMaBig.mlpackage", isDirectory: true)
    try? FileManager.default.removeItem(at: pkg)
    defer { try? FileManager.default.removeItem(at: pkg) }
    for part in parts {
      if let problem = fetch(part.path, sha256: part.sha256, minBytes: part.minBytes, to: pkg.appendingPathComponent(part.path)) {
        return fail(problem)
      }
    }
    ProgressBoard.set("LaMa : préparation du modèle sur l'iPad (compilation)…", -1)
    do {
      let built = try MLModel.compileModel(at: pkg)
      try? FileManager.default.removeItem(at: compiled)
      try FileManager.default.moveItem(at: built, to: compiled)
    } catch {
      return fail("Compilation du modèle impossible : \(error.localizedDescription)")
    }
    model = nil
    return ["ok": true, "already": false]
  }

  private static func unitsFrom(_ name: String) -> MLComputeUnits {
    switch name {
    case "all": return .all
    case "cpuOnly": return .cpuOnly
    default: return .cpuAndGPU
    }
  }

  private static func loadModel(units: MLComputeUnits) throws -> MLModel {
    if let m = model, loadedUnits == units { return m }
    let url = try compiledURL()
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw NSError(domain: "LamaBig", code: 1, userInfo: [NSLocalizedDescriptionKey: "Le modèle LaMa 800 n'est pas encore téléchargé."])
    }
    model = nil
    let started = Date()
    let config = MLModelConfiguration()
    config.computeUnits = units
    let m = try MLModel(contentsOf: url, configuration: config)
    model = m
    loadedUnits = units
    loadMs = Date().timeIntervalSince(started) * 1000
    return m
  }

  private static func colorImage(_ rgba: Data) -> CGImage? {
    guard let provider = CGDataProvider(data: rgba as CFData) else { return nil }
    return CGImage(
      width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }

  private static func grayImage(_ mask: Data) -> CGImage? {
    guard let provider = CGDataProvider(data: mask as CFData) else { return nil }
    return CGImage(
      width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: side,
      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }

  /// Description des entrées et sorties du modèle (pour l'afficher à l'essai).
  private static func describe(_ m: MLModel) -> String {
    var parts: [String] = []
    for (name, d) in m.modelDescription.inputDescriptionsByName.sorted(by: { $0.key < $1.key }) {
      if d.type == .image, let c = d.imageConstraint {
        parts.append("entrée « \(name) » image \(c.pixelsWide)x\(c.pixelsHigh) format \(c.pixelFormatType)")
      } else {
        parts.append("entrée « \(name) » type \(d.type.rawValue)")
      }
    }
    for (name, d) in m.modelDescription.outputDescriptionsByName.sorted(by: { $0.key < $1.key }) {
      if d.type == .image, let c = d.imageConstraint {
        parts.append("sortie « \(name) » image \(c.pixelsWide)x\(c.pixelsHigh) format \(c.pixelFormatType)")
      } else {
        parts.append("sortie « \(name) » type \(d.type.rawValue)")
      }
    }
    return parts.joined(separator: " ; ")
  }

  /// Remplit la zone du masque. `rgba` : 800 x 800 x 4 octets ; `mask` : 800 x 800 octets (255 = blanc = zone à remplir, supposé).
  /// `units` : « all », « cpuAndGPU » ou « cpuOnly ». Réponse : `rgba` (800 x 800 x 4), `loadMs`, `runMs`, `memBeforeMB`, `memAfterMB`,
  /// `units`, `info`, ou `error`.
  static func fill(rgba: Data, mask: Data, units: String) -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    let n = side * side
    guard rgba.count >= n * 4, mask.count >= n else { return fail("Image ou masque de la mauvaise taille (800 x 800 attendu).") }
    let wanted = unitsFrom(units)
    let memBefore = footprintMB()
    let hadModel = model != nil && loadedUnits == wanted
    do {
      let m = try loadModel(units: wanted)
      let info = describe(m)
      var colorName: String?
      var grayName: String?
      for (name, d) in m.modelDescription.inputDescriptionsByName {
        guard d.type == .image, let c = d.imageConstraint else { continue }
        if c.pixelFormatType == kCVPixelFormatType_OneComponent8 { grayName = name } else { colorName = name }
      }
      guard let cName = colorName, let gName = grayName,
        let cc = m.modelDescription.inputDescriptionsByName[cName]?.imageConstraint,
        let gc = m.modelDescription.inputDescriptionsByName[gName]?.imageConstraint
      else {
        return fail("Entrées du modèle inattendues : \(info)")
      }
      guard cc.pixelsWide == side, cc.pixelsHigh == side, gc.pixelsWide == side, gc.pixelsHigh == side else {
        return fail("Taille d'entrée inattendue (800 x 800 attendu) : \(info)")
      }
      guard let cg = colorImage(rgba), let gg = grayImage(mask) else { return fail("Images d'entrée impossibles à créer.") }
      let inputs = try MLDictionaryFeatureProvider(dictionary: [
        cName: try MLFeatureValue(cgImage: cg, constraint: cc, options: nil),
        gName: try MLFeatureValue(cgImage: gg, constraint: gc, options: nil),
      ])
      let started = Date()
      let out = try m.prediction(from: inputs)
      let ms = Date().timeIntervalSince(started) * 1000
      var buffer: CVPixelBuffer?
      for name in out.featureNames {
        if let pb = out.featureValue(for: name)?.imageBufferValue { buffer = pb; break }
      }
      guard let pb = buffer else { return fail("Le modèle n'a pas rendu d'image. \(info)") }
      CVPixelBufferLockBaseAddress(pb, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
      guard let addr = CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetWidth(pb) >= side, CVPixelBufferGetHeight(pb) >= side else {
        return fail("Image de sortie de taille inattendue. \(info)")
      }
      let format = CVPixelBufferGetPixelFormatType(pb)
      var ro = 0
      var go = 1
      var bo = 2
      if format == kCVPixelFormatType_32BGRA {
        ro = 2; go = 1; bo = 0
      } else if format == kCVPixelFormatType_32ARGB {
        ro = 1; go = 2; bo = 3
      } else if format == kCVPixelFormatType_32RGBA {
        ro = 0; go = 1; bo = 2
      } else {
        return fail("Format de l'image de sortie non géré (\(format)). \(info)")
      }
      let base = addr.assumingMemoryBound(to: UInt8.self)
      let stride = CVPixelBufferGetBytesPerRow(pb)
      var result = Data(count: n * 4)
      result.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
        let d = dst.bindMemory(to: UInt8.self)
        for y in 0..<side {
          for x in 0..<side {
            let s = y * stride + x * 4
            let o = (y * side + x) * 4
            d[o] = base[s + ro]
            d[o + 1] = base[s + go]
            d[o + 2] = base[s + bo]
            d[o + 3] = 255
          }
        }
      }
      return [
        "rgba": FlutterStandardTypedData(bytes: result),
        "loadMs": hadModel ? 0.0 : loadMs,
        "runMs": ms,
        "memBeforeMB": memBefore,
        "memAfterMB": footprintMB(),
        "units": units,
        "info": info,
      ]
    } catch {
      return fail("LaMa 800 : \(error.localizedDescription)")
    }
  }
}

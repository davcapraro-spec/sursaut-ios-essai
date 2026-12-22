import CoreGraphics
import CoreML
import CryptoKit
import Flutter
import Foundation

/// ESSAI : suppression par diffusion (Stable Diffusion 1.5 « Inpainting », Core ML 6 bits, dépôt Hugging Face
/// `LocalMuseAI/coreml-cyberrealistic-v8-inpaint-6bit`, licence CreativeML Open RAIL-M, ≈ 958 Mo, fenêtre fixe 512 x 512).
/// Ce pont est séparé de LaMa : rien n'est changé dans la suppression par IA actuelle.
///
/// Entrées / sorties lues dans les `metadata.json` du dépôt (le 30/11/2026) :
///  - TextEncoder : `input_ids` Float32 [1,77] -> `last_hidden_state` Float32 [1,77,768]
///  - Unet : `sample` Float16 [2,9,64,64], `timestep` Float16 [2], `encoder_hidden_states` Float16 [2,768,1,77] -> `noise_pred` Float32 [2,4,64,64]
///  - VAEEncoder : `x` Float16 [1,3,512,512] (valeurs -1..1) -> `latent` Float32 [1,8,64,64]
///  - VAEDecoder : `z` Float16 [1,4,64,64] -> `image` Float32 [1,3,512,512]
/// Non vérifié : l'ordre des canaux de `sample` (image, masque, image masquée : celui de diffusers) et le contenu des 8 canaux du VAEEncoder
/// (moyenne puis écart : on prend les 4 premiers).
@available(iOS 16.0, *)
final class DiffusionBridge {
  static let side = 512
  private static let repo = "https://huggingface.co/LocalMuseAI/coreml-cyberrealistic-v8-inpaint-6bit/resolve/main/"

  private struct Part {
    let path: String
    let sha256: String?
    let exactBytes: Int?
    let minBytes: Int
  }

  private static let parts: [Part] = [
    Part(path: "vocab.json", sha256: nil, exactBytes: 1_059_962, minBytes: 1000),
    Part(path: "merges.txt", sha256: nil, exactBytes: 524_619, minBytes: 1000),
  ] + component("TextEncoder", weightSHA: "09ea7dcc9c2e5271b28d58fac8313b909da1184b390e68d2766e4c674794fbf7", weightBytes: 139_910_080,
                milSHA: "fe60f633f0c7bae3e85c0d0d54c6597876ade3392fb3f16bf0ad7e35e3adad89", milBytes: 187_497)
    + component("Unet", weightSHA: "18f982bf2e0c9bbeec2c88b55dcf90bded702bcf05bc54d4386fff81bab2f102", weightBytes: 645_336_256,
                milSHA: "2e5cce74fe437455e9e4a599f4ce85f821d907b7f7f731885bee3e00848a3a97", milBytes: 3_136_987)
    + component("VAEEncoder", weightSHA: "71bf826e5ee1b455462aff0b34e3a469f5f58955ae715708962b1d81db92dc64", weightBytes: 68_338_112,
                milSHA: "7f8d3b5c549bb5ddc0892415cf23dc66810d99bd530c5de4691d8c11ea736f80", milBytes: 149_284)
    + component("VAEDecoder", weightSHA: "893c556b0ccba26958598518ad22c6060326d31806d93651b2a6aef47b13db94", weightBytes: 98_993_280,
                milSHA: "eba8be8432ef47bfb0dd1edaea5e67a1a90396f9f1a12440c72944cb677123ae", milBytes: 194_902)

  private static func component(_ name: String, weightSHA: String, weightBytes: Int, milSHA: String, milBytes: Int) -> [Part] {
    return [
      Part(path: "\(name).mlmodelc/weights/weight.bin", sha256: weightSHA, exactBytes: weightBytes, minBytes: weightBytes),
      Part(path: "\(name).mlmodelc/model.mil", sha256: milSHA, exactBytes: milBytes, minBytes: milBytes),
      Part(path: "\(name).mlmodelc/metadata.json", sha256: nil, exactBytes: nil, minBytes: 100),
      Part(path: "\(name).mlmodelc/coremldata.bin", sha256: nil, exactBytes: nil, minBytes: 8),
      Part(path: "\(name).mlmodelc/analytics/coremldata.bin", sha256: nil, exactBytes: nil, minBytes: 8),
    ]
  }

  private static let lock = NSLock()
  private static var tokenizer: ClipTokenizer?

  private static func fail(_ text: String) -> [String: Any] { return ["error": text] }

  private static func baseURL() throws -> URL {
    let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let dir = base.appendingPathComponent("models/diffusion", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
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

  static func status() -> [String: Any] {
    guard let dir = try? baseURL() else { return ["present": false] }
    return ["present": FileManager.default.fileExists(atPath: dir.appendingPathComponent("complete.txt").path)]
  }

  private static func fileSize(_ url: URL) -> Int {
    return ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? -1
  }

  private static func fetch(_ part: Part, to dest: URL, doneBytes: Double, totalBytes: Double, index: Int, count: Int) -> String? {
    if let exact = part.exactBytes, fileSize(dest) == exact { return nil }  // déjà là
    guard let url = URL(string: repo + part.path) else { return "Adresse invalide : \(part.path)" }
    let sem = DispatchSemaphore(value: 0)
    var tmp: URL?
    var problem: String?
    let task = URLSession.shared.downloadTask(with: url) { location, response, error in
      if let error = error {
        problem = "Téléchargement impossible (\(part.path)) : \(error.localizedDescription)"
      } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
        problem = "Téléchargement refusé (code \(http.statusCode)) pour \(part.path)."
      } else if let location = location {
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent("diff_part_\(UUID().uuidString)")
        do {
          try FileManager.default.moveItem(at: location, to: keep)
          tmp = keep
        } catch {
          problem = "Fichier téléchargé introuvable : \(error.localizedDescription)"
        }
      } else {
        problem = "Téléchargement vide (\(part.path))."
      }
      sem.signal()
    }
    let partSize = Double(part.exactBytes ?? part.minBytes)
    let observation = task.progress.observe(\.fractionCompleted, options: [.new]) { p, _ in
      let got = doneBytes + p.fractionCompleted * partSize
      let f = totalBytes > 0 ? min(1, got / totalBytes) : -1
      ProgressBoard.set(String(format: "Téléchargement du modèle : %.0f / %.0f Mo (fichier %d sur %d)", got / 1_048_576, totalBytes / 1_048_576, index, count), f)
    }
    task.resume()
    sem.wait()
    observation.invalidate()
    if let problem = problem { return problem }
    guard let file = tmp else { return "Téléchargement vide (\(part.path))." }
    defer { try? FileManager.default.removeItem(at: file) }
    let size = fileSize(file)
    if size < part.minBytes { return "Fichier trop petit (\(size) octets) : \(part.path) refusé." }
    if let exact = part.exactBytes, size != exact { return "Taille inattendue pour \(part.path) : \(size) octets au lieu de \(exact)." }
    if let expected = part.sha256 {
      guard let got = sha256(of: file) else { return "Empreinte illisible : \(part.path)." }
      if got != expected { return "Mauvaise empreinte pour \(part.path) (reçu \(got.prefix(12))…). Fichier refusé." }
    }
    do {
      try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? FileManager.default.removeItem(at: dest)
      try FileManager.default.copyItem(at: file, to: dest)
    } catch {
      return "Rangement impossible : \(error.localizedDescription)"
    }
    return nil
  }

  /// Télécharge les 4 modèles et le dictionnaire (≈ 958 Mo), vérifie tailles et empreintes. Bloquant : hors du fil principal.
  static func download() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    guard let dir = try? baseURL() else { return fail("Dossier des modèles introuvable.") }
    let marker = dir.appendingPathComponent("complete.txt")
    if FileManager.default.fileExists(atPath: marker.path) { return ["ok": true, "already": true] }
    defer { ProgressBoard.clear() }
    let totalBytes = parts.reduce(0.0) { $0 + Double($1.exactBytes ?? $1.minBytes) }
    var done = 0.0
    for (i, part) in parts.enumerated() {
      ProgressBoard.set("Téléchargement du modèle : fichier \(i + 1) sur \(parts.count)", totalBytes > 0 ? done / totalBytes : -1)
      if let problem = fetch(part, to: dir.appendingPathComponent(part.path), doneBytes: done, totalBytes: totalBytes, index: i + 1, count: parts.count) { return fail(problem) }
      done += Double(part.exactBytes ?? part.minBytes)
    }
    try? "ok".write(to: marker, atomically: true, encoding: .utf8)
    return ["ok": true, "already": false]
  }

  // MARK: - MLMultiArray

  private static func makeArray(_ shape: [Int], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
    return try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
  }

  private static func element(_ a: MLMultiArray, _ off: Int) -> Float {
    switch a.dataType {
    case .float32: return a.dataPointer.assumingMemoryBound(to: Float.self)[off]
    case .float16: return Float(a.dataPointer.assumingMemoryBound(to: Float16.self)[off])
    case .double: return Float(a.dataPointer.assumingMemoryBound(to: Double.self)[off])
    default: return a[off].floatValue
    }
  }

  /// Tout le tableau, à plat, dans l'ordre (en tenant compte des pas de l'objet : sa mémoire n'est pas forcément contiguë).
  private static func readAll(_ a: MLMultiArray) -> [Float] {
    let shape = a.shape.map { $0.intValue }
    let strides = a.strides.map { $0.intValue }
    let total = shape.reduce(1, *)
    var out = [Float](repeating: 0, count: total)
    var idx = [Int](repeating: 0, count: shape.count)
    for i in 0..<total {
      var off = 0
      for d in 0..<shape.count { off += idx[d] * strides[d] }
      out[i] = element(a, off)
      var d = shape.count - 1
      while d >= 0 {
        idx[d] += 1
        if idx[d] < shape[d] { break }
        idx[d] = 0
        d -= 1
      }
    }
    return out
  }

  private static func firstArray(_ out: MLFeatureProvider, preferred: String) -> MLMultiArray? {
    if let v = out.featureValue(for: preferred)?.multiArrayValue { return v }
    for name in out.featureNames.sorted() {
      if let v = out.featureValue(for: name)?.multiArrayValue { return v }
    }
    return nil
  }

  // Modèles gardés en mémoire d'une génération à l'autre (rechargés seulement si le réglage de calcul change).
  private static var cachedModels: [String: MLModel] = [:]
  private static var cachedUnits: MLComputeUnits?
  private static var generationsSinceLoad = 0

  private static func loadModel(_ name: String, units: MLComputeUnits) throws -> MLModel {
    if cachedUnits != units {
      cachedModels.removeAll()
      cachedUnits = units
    }
    if let m = cachedModels[name] { return m }
    let url = try baseURL().appendingPathComponent("\(name).mlmodelc", isDirectory: true)
    let config = MLModelConfiguration()
    config.computeUnits = units
    let m = try MLModel(contentsOf: url, configuration: config)
    cachedModels[name] = m
    return m
  }

  /// Prédiction qui attrape les exceptions Objective-C de Core ML : l'application ne plante plus, le texte de l'erreur s'affiche.
  private static func predict(_ model: MLModel, _ input: MLFeatureProvider) throws -> MLFeatureProvider {
    var result: MLFeatureProvider?
    var inner: Error?
    do {
      try SursautObjCTry.run {
        do { result = try model.prediction(from: input) } catch { inner = error }
      }
    } catch {
      cachedModels.removeAll()  // état incertain après une exception : on rechargera tout à la prochaine génération
      cachedUnits = nil
      throw error
    }
    if let e = inner { throw e }
    guard let r = result else { throw NSError(domain: "Diffusion", code: 10, userInfo: [NSLocalizedDescriptionKey: "Core ML n'a rien rendu."]) }
    return r
  }

  private static func unitsFrom(_ name: String) -> MLComputeUnits {
    switch name {
    case "all": return .all
    case "cpuOnly": return .cpuOnly
    default: return .cpuAndGPU
    }
  }

  // MARK: - Nombres au hasard (graine) et planification

  private struct SplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
      state = state &+ 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { return (Double(next() >> 11) + 0.5) / 9_007_199_254_740_992.0 }
    mutating func normal() -> Float {
      let u1 = uniform()
      let u2 = uniform()
      return Float((-2.0 * log(u1)).squareRoot() * cos(2.0 * Double.pi * u2))
    }
  }

  /// Produits cumulés des alphas (planification de Stable Diffusion : bêtas « scaled_linear » 0,00085 -> 0,012 sur 1000 pas).
  private static func alphasCumprod() -> [Double] {
    var acp = [Double](repeating: 0, count: 1000)
    let b0 = (0.00085 as Double).squareRoot()
    let b1 = (0.012 as Double).squareRoot()
    var prod = 1.0
    for i in 0..<1000 {
      let b = b0 + (b1 - b0) * Double(i) / 999.0
      prod *= 1.0 - b * b
      acp[i] = prod
    }
    return acp
  }

  // MARK: - Génération

  /// `rgba` : 512 x 512 x 4 ; `mask` : 512 x 512 (255 = zone à remplir). Rend `rgba` (512 x 512 x 4) et un `report` lisible.
  static func generate(rgba: Data, mask: Data, prompt: String, negative: String, steps: Int, guidance: Double, seed: Int, units: String, scheduler: String) -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    let n = side
    guard rgba.count >= n * n * 4, mask.count >= n * n else { return fail("Image ou masque de la mauvaise taille (512 x 512 attendu).") }
    // Témoin de plantage : s'il existe au départ, la génération précédente a fermé l'app (assertion de Metal, non rattrapable) :
    // le calcul passe alors sur processeur seul tant que le fichier « gpu_desactive.flag » existe.
    let fm = FileManager.default
    let flagDir = try? baseURL()
    let inflight = flagDir?.appendingPathComponent("generation_en_cours.flag")
    let gpuOff = flagDir?.appendingPathComponent("gpu_desactive.flag")
    if let f = inflight, let g = gpuOff, fm.fileExists(atPath: f.path) {
      fm.createFile(atPath: g.path, contents: Data())
      try? fm.removeItem(at: f)
    }
    var wanted = unitsFrom(units)
    var forcedCpu = false
    if let g = gpuOff, fm.fileExists(atPath: g.path), wanted != .cpuOnly {
      wanted = .cpuOnly
      forcedCpu = true
    }
    if let f = inflight { fm.createFile(atPath: f.path, contents: Data()) }
    defer { if let f = inflight { try? fm.removeItem(at: f) } }
    // Mémoire graphique : les modèles sont rechargés toutes les 3 générations (plantage Metal observé après plusieurs générations).
    generationsSinceLoad += 1
    if generationsSinceLoad > 3 {
      cachedModels.removeAll()
      cachedUnits = nil
      generationsSinceLoad = 1
    }
    let nSteps = max(5, min(50, steps))
    var peak = footprintMB()
    let memStart = peak
    var lines: [String] = []
    let startAll = Date()
    func ms(_ d: Date) -> Int { return Int(Date().timeIntervalSince(d) * 1000) }
    func samplePeak() { peak = max(peak, footprintMB()) }

    defer { ProgressBoard.clear() }
    do {
      // 1. Texte
      ProgressBoard.set("Texte : chargement du codeur (la première fois, l'iPad prépare le modèle : cela peut être long)…", 0.02)
      let dir = try baseURL()
      if tokenizer == nil {
        tokenizer = ClipTokenizer(vocabURL: dir.appendingPathComponent("vocab.json"), mergesURL: dir.appendingPathComponent("merges.txt"))
      }
      guard let tok = tokenizer else { return fail("Dictionnaire du texte illisible (vocab.json / merges.txt).") }
      var t0 = Date()
      var hidden = [Float](repeating: 0, count: 2 * 77 * 768)  // [0] = sans texte (négatif), [1] = texte
      var loadTextMs = 0
      try autoreleasepool {
        let te = try loadModel("TextEncoder", units: wanted)
        loadTextMs = ms(t0)
        samplePeak()
        for (b, text) in [negative, prompt].enumerated() {
          let ids = tok.encode(text)
          let arr = try makeArray([1, 77], .float32)
          let p = arr.dataPointer.assumingMemoryBound(to: Float.self)
          for i in 0..<77 { p[i] = Float(ids[i]) }
          let out = try predict(te, MLDictionaryFeatureProvider(dictionary: ["input_ids": MLFeatureValue(multiArray: arr)]))
          guard let h = firstArray(out, preferred: "last_hidden_state") else { throw NSError(domain: "Diffusion", code: 2, userInfo: [NSLocalizedDescriptionKey: "Le codeur de texte n'a rien rendu."]) }
          let flat = readAll(h)  // [77 * 768]
          if flat.count < 77 * 768 { throw NSError(domain: "Diffusion", code: 3, userInfo: [NSLocalizedDescriptionKey: "Sortie du codeur de texte de taille inattendue (\(flat.count))."]) }
          for i in 0..<(77 * 768) { hidden[b * 77 * 768 + i] = flat[i] }
        }
      }
      lines.append("Texte : chargement \(loadTextMs) ms, calcul \(ms(t0) - loadTextMs) ms")
      samplePeak()

      // 2. Image masquée -> latents
      ProgressBoard.set("Image : chargement et calcul du codeur d'image…", 0.06)
      t0 = Date()
      let imageArr = try makeArray([1, 3, n, n], .float16)
      let ip = imageArr.dataPointer.assumingMemoryBound(to: Float16.self)
      rgba.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let px = raw.bindMemory(to: UInt8.self)
        mask.withUnsafeBytes { (mraw: UnsafeRawBufferPointer) in
          let mk = mraw.bindMemory(to: UInt8.self)
          for i in 0..<(n * n) {
            let hole = mk[i] > 127
            for c in 0..<3 {
              let v: Float = hole ? 0 : Float(px[i * 4 + c]) / 127.5 - 1.0
              ip[c * n * n + i] = Float16(v)
            }
          }
        }
      }
      var maskedLatents = [Float](repeating: 0, count: 4 * 64 * 64)
      var loadEncMs = 0
      try autoreleasepool {
        let enc = try loadModel("VAEEncoder", units: wanted)
        loadEncMs = ms(t0)
        samplePeak()
        let out = try predict(enc, MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: imageArr)]))
        guard let l = firstArray(out, preferred: "latent") else { throw NSError(domain: "Diffusion", code: 4, userInfo: [NSLocalizedDescriptionKey: "Le codeur d'image n'a rien rendu."]) }
        let flat = readAll(l)  // [8 * 64 * 64] : moyenne (4 canaux) puis écart
        if flat.count < 4 * 64 * 64 { throw NSError(domain: "Diffusion", code: 5, userInfo: [NSLocalizedDescriptionKey: "Sortie du codeur d'image de taille inattendue (\(flat.count))."]) }
        for i in 0..<(4 * 64 * 64) { maskedLatents[i] = flat[i] * 0.18215 }
      }
      lines.append("Codeur d'image : chargement \(loadEncMs) ms, calcul \(ms(t0) - loadEncMs) ms")
      samplePeak()

      // Masque en 64 x 64 : un bloc de 8 x 8 est « à remplir » dès qu'un de ses pixels l'est.
      var maskLatent = [Float](repeating: 0, count: 64 * 64)
      mask.withUnsafeBytes { (mraw: UnsafeRawBufferPointer) in
        let mk = mraw.bindMemory(to: UInt8.self)
        for by in 0..<64 {
          for bx in 0..<64 {
            var any = false
            for y in 0..<8 where !any {
              for x in 0..<8 where mk[(by * 8 + y) * n + bx * 8 + x] > 127 {
                any = true
                break
              }
            }
            maskLatent[by * 64 + bx] = any ? 1 : 0
          }
        }
      }

      // 3. Boucle de diffusion (DDIM, sans hasard ajouté)
      ProgressBoard.set("Réseau principal : chargement (la première fois, l'iPad prépare le modèle : cela peut être long)…", 0.08)
      t0 = Date()
      let unet = try loadModel("Unet", units: wanted)
      let loadUnetMs = ms(t0)
      samplePeak()
      let acp = alphasCumprod()
      let ratio = 1000 / nSteps
      let useDpm = scheduler == "dpm"
      var timesteps: [Int] = []
      if useDpm {
        for j in 0..<nSteps {
          let frac = Double(nSteps - j) / Double(nSteps)
          timesteps.append(Int((frac * 999.0).rounded()))
        }
      } else {
        for j in 0..<nSteps { timesteps.append((nSteps - 1 - j) * ratio + 1) }
      }
      var prevX0 = [Float](repeating: 0, count: 4 * 64 * 64)
      var prevLam = 0.0
      var rng = SplitMix(state: UInt64(truncatingIfNeeded: seed) &* 0x2545_F491_4F6C_DD1D &+ 12345)
      let plane = 64 * 64
      var latents = [Float](repeating: 0, count: 4 * plane)
      for i in 0..<latents.count { latents[i] = rng.normal() }

      let sample = try makeArray([2, 9, 64, 64], .float16)
      let sp = sample.dataPointer.assumingMemoryBound(to: Float16.self)
      for b in 0..<2 {
        let base = b * 9 * plane
        for i in 0..<plane { sp[base + 4 * plane + i] = Float16(maskLatent[i]) }
        for i in 0..<(4 * plane) { sp[base + 5 * plane + i] = Float16(maskedLatents[i]) }
      }
      let hiddenArr = try makeArray([2, 768, 1, 77], .float16)
      let hp = hiddenArr.dataPointer.assumingMemoryBound(to: Float16.self)
      for b in 0..<2 {
        for s in 0..<77 {
          for c in 0..<768 { hp[(b * 768 + c) * 77 + s] = Float16(hidden[b * 77 * 768 + s * 768 + c]) }
        }
      }
      let tsArr = try makeArray([2], .float16)
      let tp = tsArr.dataPointer.assumingMemoryBound(to: Float16.self)
      let g = Float(guidance)
      var firstStepMs = 0
      for (k, t) in timesteps.enumerated() {
        let stepStart = Date()
        ProgressBoard.set("Diffusion : pas \(k + 1) sur \(nSteps) (\(Int(Date().timeIntervalSince(t0) * 1000) / 1000) s depuis le début de la boucle)", 0.10 + 0.80 * Double(k) / Double(nSteps))
        for b in 0..<2 {
          let base = b * 9 * plane
          for i in 0..<(4 * plane) { sp[base + i] = Float16(latents[i]) }
        }
        tp[0] = Float16(Float(t))
        tp[1] = Float16(Float(t))
        let eps: [Float] = try autoreleasepool {
          let out = try predict(unet, MLDictionaryFeatureProvider(dictionary: [
            "sample": MLFeatureValue(multiArray: sample),
            "timestep": MLFeatureValue(multiArray: tsArr),
            "encoder_hidden_states": MLFeatureValue(multiArray: hiddenArr),
          ]))
          guard let np = firstArray(out, preferred: "noise_pred") else { throw NSError(domain: "Diffusion", code: 6, userInfo: [NSLocalizedDescriptionKey: "Le réseau principal n'a rien rendu."]) }
          return readAll(np)  // [2 * 4 * 64 * 64]
        }
        if eps.count < 2 * 4 * plane { throw NSError(domain: "Diffusion", code: 7, userInfo: [NSLocalizedDescriptionKey: "Sortie du réseau principal de taille inattendue (\(eps.count))."]) }
        let aT = acp[t]
        if useDpm {
          // DPM-Solver++ (2M), sans pas de Karras : x0 estimé, puis pas d'ordre 1 (premier pas) ou 2.
          let alphaT = aT.squareRoot()
          let sigmaT = (1 - aT).squareRoot()
          let lamT = log(alphaT) - log(sigmaT)
          var x0 = [Float](repeating: 0, count: 4 * plane)
          for i in 0..<(4 * plane) {
            let e = eps[i] + g * (eps[4 * plane + i] - eps[i])
            x0[i] = (latents[i] - Float(sigmaT) * e) / Float(alphaT)
          }
          if k == nSteps - 1 {
            latents = x0
          } else {
            let aN = acp[timesteps[k + 1]]
            let alphaN = aN.squareRoot()
            let sigmaN = (1 - aN).squareRoot()
            let lamN = log(alphaN) - log(sigmaN)
            let h = lamN - lamT
            let coefX = Float(sigmaN / sigmaT)
            let phi = Float(alphaN * (exp(-h) - 1))
            if k == 0 {
              for i in 0..<(4 * plane) { latents[i] = coefX * latents[i] - phi * x0[i] }
            } else {
              let r = Float((lamT - prevLam) / h)
              for i in 0..<(4 * plane) {
                let d1 = (x0[i] - prevX0[i]) / r
                latents[i] = coefX * latents[i] - phi * x0[i] - 0.5 * phi * d1
              }
            }
          }
          prevX0 = x0
          prevLam = lamT
        } else {
          let prevT = t - ratio
          let aPrev = prevT >= 0 ? acp[prevT] : acp[0]
          let sqrtA = Float(aT.squareRoot())
          let sqrt1A = Float((1 - aT).squareRoot())
          let sqrtAP = Float(aPrev.squareRoot())
          let sqrt1AP = Float((1 - aPrev).squareRoot())
          for i in 0..<(4 * plane) {
            let e = eps[i] + g * (eps[4 * plane + i] - eps[i])  // sans texte + échelle * (avec texte - sans texte)
            let x0 = (latents[i] - sqrt1A * e) / sqrtA
            latents[i] = sqrtAP * x0 + sqrt1AP * e
          }
        }
        if k == 0 { firstStepMs = ms(stepStart) }
        samplePeak()
      }
      lines.append("Réseau principal : chargement \(loadUnetMs) ms, premier pas \(firstStepMs) ms, \(nSteps) pas en \(ms(t0) - loadUnetMs) ms")

      // 4. Image finale
      ProgressBoard.set("Image finale : décodage…", 0.92)
      t0 = Date()
      let zArr = try makeArray([1, 4, 64, 64], .float16)
      let zp = zArr.dataPointer.assumingMemoryBound(to: Float16.self)
      for i in 0..<(4 * plane) { zp[i] = Float16(latents[i] / 0.18215) }
      var result = Data(count: n * n * 4)
      var loadDecMs = 0
      try autoreleasepool {
        let dec = try loadModel("VAEDecoder", units: wanted)
        loadDecMs = ms(t0)
        samplePeak()
        let out = try predict(dec, MLDictionaryFeatureProvider(dictionary: ["z": MLFeatureValue(multiArray: zArr)]))
        guard let im = firstArray(out, preferred: "image") else { throw NSError(domain: "Diffusion", code: 8, userInfo: [NSLocalizedDescriptionKey: "Le décodeur d'image n'a rien rendu."]) }
        let flat = readAll(im)  // [3 * 512 * 512]
        if flat.count < 3 * n * n { throw NSError(domain: "Diffusion", code: 9, userInfo: [NSLocalizedDescriptionKey: "Image de sortie de taille inattendue (\(flat.count))."]) }
        result.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
          let d = dst.bindMemory(to: UInt8.self)
          for i in 0..<(n * n) {
            for c in 0..<3 {
              let v = (flat[c * n * n + i] / 2 + 0.5) * 255
              d[i * 4 + c] = UInt8(max(0, min(255, v.rounded())))
            }
            d[i * 4 + 3] = 255
          }
        }
      }
      lines.append("Décodeur d'image : chargement \(loadDecMs) ms, calcul \(ms(t0) - loadDecMs) ms")
      samplePeak()
      let total = ms(startAll)
      if forcedCpu { lines.append("Calcul forcé sur processeur seul : la génération précédente avait fait fermer l'application (mémoire graphique).") }
      lines.append("Total \(total) ms · mémoire \(Int(memStart)) Mo au départ, pic \(Int(peak)) Mo, fin \(Int(footprintMB())) Mo · \(units) · \(useDpm ? "DPM-Solver++" : "DDIM") · \(nSteps) pas · échelle \(guidance) · graine \(seed)")
      return [
        "rgba": FlutterStandardTypedData(bytes: result),
        "report": lines.joined(separator: "\n"),
        "totalMs": Double(total),
        "peakMB": peak,
      ]
    } catch {
      return fail("Diffusion : \(error.localizedDescription)")
    }
  }
}

/// Découpe du texte en jetons, comme CLIP (BPE d'après `vocab.json` et `merges.txt`). Ne gère bien que le texte simple.
private final class ClipTokenizer {
  private var vocab: [String: Int] = [:]
  private var ranks: [String: Int] = [:]
  private var byteMap: [UInt8: String] = [:]
  private var cache: [String: [String]] = [:]
  private let regex: NSRegularExpression?

  init?(vocabURL: URL, mergesURL: URL) {
    guard let vdata = try? Data(contentsOf: vocabURL),
      let obj = try? JSONSerialization.jsonObject(with: vdata) as? [String: Any],
      let mtext = try? String(contentsOf: mergesURL, encoding: .utf8)
    else { return nil }
    for (k, v) in obj {
      if let i = v as? Int { vocab[k] = i }
    }
    var rank = 0
    for (i, line) in mtext.split(separator: "\n", omittingEmptySubsequences: true).enumerated() {
      if i == 0 && line.hasPrefix("#") { continue }
      ranks[String(line)] = rank
      rank += 1
    }
    var bs: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
    var cs = bs
    var extra = 0
    for b in 0..<256 where !bs.contains(b) {
      bs.append(b)
      cs.append(256 + extra)
      extra += 1
    }
    for (b, c) in zip(bs, cs) {
      if let scalar = UnicodeScalar(c) { byteMap[UInt8(b)] = String(Character(scalar)) }
    }
    regex = try? NSRegularExpression(
      pattern: #"<\|startoftext\|>|<\|endoftext\|>|'s|'t|'re|'ve|'m|'ll|'d|[\p{L}]+|[\p{N}]|[^\s\p{L}\p{N}]+"#, options: [.caseInsensitive])
    if vocab.isEmpty || ranks.isEmpty || regex == nil { return nil }
  }

  private func bpe(_ token: String) -> [String] {
    if let c = cache[token] { return c }
    var word: [String] = token.map { String($0) }
    if word.isEmpty { return [] }
    word[word.count - 1] += "</w>"
    while word.count > 1 {
      var best = Int.max
      var bestPair: (String, String)?
      for i in 0..<(word.count - 1) {
        if let r = ranks[word[i] + " " + word[i + 1]], r < best {
          best = r
          bestPair = (word[i], word[i + 1])
        }
      }
      guard let pair = bestPair else { break }
      var merged: [String] = []
      var i = 0
      while i < word.count {
        if i < word.count - 1, word[i] == pair.0, word[i + 1] == pair.1 {
          merged.append(pair.0 + pair.1)
          i += 2
        } else {
          merged.append(word[i])
          i += 1
        }
      }
      word = merged
    }
    cache[token] = word
    return word
  }

  /// 77 identifiants : début (49406), jetons, fin (49407), puis fin en bourrage.
  func encode(_ text: String) -> [Int] {
    let clean = text.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    var ids: [Int] = [49406]
    if let regex = regex {
      let ns = clean as NSString
      for m in regex.matches(in: clean, options: [], range: NSRange(location: 0, length: ns.length)) {
        let piece = ns.substring(with: m.range)
        let mapped = piece.utf8.compactMap { byteMap[$0] }.joined()
        for sub in bpe(mapped) {
          if let id = vocab[sub] { ids.append(id) }
        }
      }
    }
    if ids.count > 76 { ids = Array(ids.prefix(76)) }
    ids.append(49407)
    while ids.count < 77 { ids.append(49407) }
    return ids
  }
}

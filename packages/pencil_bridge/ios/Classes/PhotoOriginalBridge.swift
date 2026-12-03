import Flutter
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// « Depuis Photos » : rend le fichier d'ORIGINE de la photo choisie (un RAW reste un RAW : ARW, DNG...),
/// sans passer par la conversion en JPEG du sélecteur habituel.
@available(iOS 14.0, *)
final class PhotoOriginalBridge: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
  static let shared = PhotoOriginalBridge()
  private var pending: FlutterResult?

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "sursaut/photos/methods",
      binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      guard call.method == "pickOriginal" else {
        result(FlutterMethodNotImplemented)
        return
      }
      DispatchQueue.main.async { shared.pick(result) }
    }
  }

  private func topController() -> UIViewController? {
    for scene in UIApplication.shared.connectedScenes {
      guard let ws = scene as? UIWindowScene else { continue }
      for window in ws.windows where window.isKeyWindow {
        var top = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
      }
    }
    return nil
  }

  private func pick(_ result: @escaping FlutterResult) {
    // Un appel resté sans réponse (sélecteur fermé par glissement) ne doit pas bloquer les suivants.
    if let old = pending {
      pending = nil
      old(nil)
    }
    guard let top = topController() else {
      result(FlutterError(code: "no_view", message: "Impossible d'ouvrir le sélecteur de Photos.", details: nil))
      return
    }
    var config = PHPickerConfiguration(photoLibrary: PHPhotoLibrary.shared())
    config.filter = .images
    config.selectionLimit = 1
    config.preferredAssetRepresentationMode = .current
    let picker = PHPickerViewController(configuration: config)
    picker.delegate = self
    picker.presentationController?.delegate = self
    pending = result
    top.present(picker, animated: true)
  }

  /// Sélecteur fermé en le faisant glisser vers le bas : annulation.
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    guard let reply = pending else { return }
    pending = nil
    reply(nil)
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let reply = pending else { return }
    pending = nil
    guard let first = results.first else {
      reply(nil)
      return
    }
    // Voie principale : la ressource d'origine de la photo (le RAW lui-même). Le sélecteur ne fournit
    // souvent que le rendu JPEG d'un RAW ; si la ressource est introuvable, on retombe sur lui.
    if let id = first.assetIdentifier {
      PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
        if status == .authorized || status == .limited, let out = Self.exportOriginal(id) {
          DispatchQueue.main.async { reply(out) }
        } else {
          DispatchQueue.main.async { self.fallback(first, reply) }
        }
      }
      return
    }
    fallback(first, reply)
  }

  /// Écrit la ressource d'origine (RAW de préférence) dans un dossier temporaire. Nil si impossible.
  private static func exportOriginal(_ localId: String) -> [String: Any]? {
    let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: nil)
    guard let asset = assets.firstObject else { return nil }
    let resources = PHAssetResource.assetResources(for: asset)
    func isRaw(_ r: PHAssetResource) -> Bool {
      UTType(r.uniformTypeIdentifier)?.conforms(to: UTType.rawImage) == true
    }
    guard let res = resources.first(where: { isRaw($0) })
      ?? resources.first(where: { $0.type == .photo })
      ?? resources.first(where: { $0.type == .fullSizePhoto })
    else { return nil }
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sursaut_pick", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    } catch { return nil }
    let dest = dir.appendingPathComponent(res.originalFilename)
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = true
    let sem = DispatchSemaphore(value: 0)
    var failed = false
    PHAssetResourceManager.default().writeData(for: res, toFile: dest, options: options) { error in
      if error != nil { failed = true }
      sem.signal()
    }
    sem.wait()
    if failed { return nil }
    return ["path": dest.path, "name": dest.lastPathComponent, "type": res.uniformTypeIdentifier, "raw": isRaw(res)]
  }

  /// Ancienne voie : le fichier que le sélecteur fournit (souvent un JPEG pour un RAW).
  private func fallback(_ first: PHPickerResult, _ reply: @escaping FlutterResult) {
    let provider = first.itemProvider
    let ids = provider.registeredTypeIdentifiers
    // Le RAW d'abord (public.camera-raw-image et ses variantes), sinon la première image.
    let chosen =
      ids.first(where: { UTType($0)?.conforms(to: UTType.rawImage) == true })
      ?? ids.first(where: { UTType($0)?.conforms(to: UTType.image) == true })
      ?? ids.first
    guard let typeId = chosen else {
      reply(FlutterError(code: "no_type", message: "Photos n'a donné aucun format pour cette photo.", details: nil))
      return
    }
    provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, error in
      // Le fichier fourni est supprimé à la fin de ce bloc : on le copie tout de suite.
      guard let url = url else {
        DispatchQueue.main.async {
          reply(FlutterError(code: "load", message: error?.localizedDescription ?? "Lecture de la photo impossible.", details: nil))
        }
        return
      }
      do {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sursaut_pick", isDirectory: true)
          .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: dest)
        let isRaw = UTType(typeId)?.conforms(to: UTType.rawImage) == true
        DispatchQueue.main.async {
          reply(["path": dest.path, "name": dest.lastPathComponent, "type": typeId, "raw": isRaw])
        }
      } catch {
        DispatchQueue.main.async {
          reply(FlutterError(code: "copy", message: error.localizedDescription, details: nil))
        }
      }
    }
  }
}

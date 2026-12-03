import Flutter
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// « Depuis Photos » : rend le fichier d'ORIGINE de la photo choisie (un RAW reste un RAW : ARW, DNG...),
/// sans passer par la conversion en JPEG du sélecteur habituel.
@available(iOS 14.0, *)
final class PhotoOriginalBridge: NSObject, PHPickerViewControllerDelegate {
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
    if pending != nil {
      result(FlutterError(code: "busy", message: "Le sélecteur de Photos est déjà ouvert.", details: nil))
      return
    }
    guard let top = topController() else {
      result(FlutterError(code: "no_view", message: "Impossible d'ouvrir le sélecteur de Photos.", details: nil))
      return
    }
    var config = PHPickerConfiguration()
    config.filter = .images
    config.selectionLimit = 1
    config.preferredAssetRepresentationMode = .current
    let picker = PHPickerViewController(configuration: config)
    picker.delegate = self
    pending = result
    top.present(picker, animated: true)
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let reply = pending else { return }
    pending = nil
    guard let first = results.first else {
      reply(nil)
      return
    }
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

import Foundation

/// Suivi en direct (texte et avancement de 0 à 1, -1 = inconnu) lu par Dart toutes les demi-secondes pendant un téléchargement ou un calcul.
final class ProgressBoard {
  private static let lock = NSLock()
  private static var text = ""
  private static var fraction = -1.0
  static func set(_ t: String, _ f: Double = -1) {
    lock.lock()
    text = t
    fraction = f
    lock.unlock()
  }
  static func clear() { set("", -1) }
  static func snapshot() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    return ["text": text, "fraction": fraction]
  }
}


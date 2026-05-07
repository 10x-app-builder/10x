import Foundation
import AppKit

/// Helpers for safely handing URLs to `NSWorkspace.shared.open`.
///
/// `NSWorkspace.shared.open(URL)` will happily open `file:///Applications/...`
/// (launches the app), `.terminal` files (which execute the embedded shell),
/// and any third-party URL scheme registered on the system (`zoommtg://`,
/// `slack://`, `ms-msdt://`, …). For URLs sourced from server responses,
/// Sparkle appcast metadata, or stored state, the only scheme we want to
/// open is plain web traffic — http(s).
extension URL {
    /// True if the URL is safe to hand to `NSWorkspace.shared.open` without
    /// risk of launching a local app or invoking a third-party scheme handler.
    var isSafeWebURL: Bool {
        guard let scheme = scheme?.lowercased() else { return false }
        return scheme == "https" || scheme == "http"
    }
}

extension NSWorkspace {
    /// Opens the URL only if it uses an http(s) scheme. Returns `false`
    /// without opening for any other scheme. Use this everywhere the URL
    /// originates from a network response, persisted state, deep link,
    /// or other untrusted source.
    @discardableResult
    func openIfSafeWebURL(_ url: URL) -> Bool {
        guard url.isSafeWebURL else { return false }
        return self.open(url)
    }
}

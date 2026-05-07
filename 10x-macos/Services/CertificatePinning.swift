import Foundation
import CryptoKit

/// Certificate-pinning scaffolding for the API and Supabase endpoints.
///
/// This file is intentionally **off by default** — `pinnedKeyHashes` is
/// empty, so every request still uses the system trust store. Wiring up
/// pinning safely requires:
///
///   1. Generating the SubjectPublicKeyInfo SHA-256 hashes for the
///      production CDN / API certificate (and at least one backup pin
///      so a rotation doesn't brick the app).
///   2. Replacing `URLSessionConfiguration.default` / `.ephemeral` users
///      with a session created from `pinningSession()` for the auth
///      and main-API hosts only.
///   3. Documenting the rotation procedure: when a cert is replaced,
///      the new SPKI hash must be shipped in the next app version
///      *before* the old cert expires; otherwise users on the old
///      version lose service.
///
/// SPKI pin (not whole-cert pin) is the right choice here — cert
/// rotation that keeps the same key pair (or rotates between a small
/// set of pinned keys) lets ops swap certificates without ship-and-wait.
///
/// Until the pins are populated and the call sites are migrated, this
/// scaffolding is a no-op and TLS validation is identical to the system
/// default.
///
/// Tracked in #23.
enum CertificatePinning {
    /// SubjectPublicKeyInfo SHA-256 hashes (base64) of the pinned public
    /// keys. Populate with at least one primary pin and one backup pin
    /// per host before flipping `enforce` on.
    static let pinnedKeyHashes: [String: Set<String>] = [:]
    // Populate per-host once primary + backup SPKI SHA-256 (base64) values
    // are available, e.g.:
    //   "api.10x.app": [
    //       "PRIMARY_BASE64_SPKI_SHA256_HERE",
    //       "BACKUP_BASE64_SPKI_SHA256_HERE",
    //   ],
    //   "<supabase-host>": [ "..." ],

    /// Set to `true` only after `pinnedKeyHashes` is populated AND every
    /// auth-bearing call site has been migrated to a pinning session.
    /// Until then the delegate is a no-op.
    static let enforce: Bool = false

    /// Build a URLSession that enforces SPKI pinning for hosts in
    /// `pinnedKeyHashes`. Use this for auth + main-API traffic.
    static func pinningSession(
        configuration: URLSessionConfiguration = .ephemeral
    ) -> URLSession {
        URLSession(
            configuration: configuration,
            delegate: PinningDelegate(),
            delegateQueue: nil
        )
    }

    private final class PinningDelegate: NSObject, URLSessionDelegate {
        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            guard
                challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                let serverTrust = challenge.protectionSpace.serverTrust
            else {
                completionHandler(.performDefaultHandling, nil)
                return
            }

            guard CertificatePinning.enforce,
                  let pins = CertificatePinning.pinnedKeyHashes[challenge.protectionSpace.host],
                  !pins.isEmpty else {
                // Pinning not yet active for this host — fall back to
                // system trust evaluation. Same security as before this
                // file landed.
                completionHandler(.performDefaultHandling, nil)
                return
            }

            // Walk the leaf certificate's public key, hash its SPKI,
            // compare against the pin set.
            guard let leaf = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
                  let cert = leaf.first,
                  let key = SecCertificateCopyKey(cert),
                  let externalRepresentation = SecKeyCopyExternalRepresentation(key, nil) as Data?
            else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }

            // SecKeyCopyExternalRepresentation returns the raw key, not
            // an SPKI DER. For an actual implementation, prepend the
            // appropriate ASN.1 algorithm-identifier prefix before
            // hashing — this stub leaves the prefix step as a TODO so
            // reviewers can't accidentally enable a half-implemented pin.
            let digest = SHA256.hash(data: externalRepresentation)
            let hashB64 = Data(digest).base64EncodedString()

            if pins.contains(hashB64) {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }
}

import Foundation

/// UPLINK-IOS: the one LinkUp cloud backend, and the one place that decides whether this phone may talk to it.
///
/// The host itself is **not** in Swift. `ios/project.yml` sets `LINKUP_CLOUD_BASE_URL` once in `settings.base`
/// (so Debug and Release get the same value) and the generated `Info.plist` expands it into the
/// `LinkUpNetLocBaseURL` key. Every online feature — NET-LOC (`docs/spec/RADAR-3.md` §NET) and the crowd
/// heatmap (`docs/spec/HEAT.md` §3/§6) — resolves its base URL through `baseURL(...)`, so there is exactly one
/// host in the product and changing it is a one-line build-setting change.
///
/// Both online features are **opt-in and OFF by default**: the gates below stay false until the user turns the
/// matching privacy switch on, and they stay false on a build that has no host. Foundation-only on purpose, so
/// these rules are unit-testable without any network, UIKit or CryptoKit.
enum CloudBackend {
    /// Info.plist key expanded from `LINKUP_CLOUD_BASE_URL` (`ios/project.yml`). Kept as
    /// `NetLocClient.baseURLInfoKey` too, for the §NET docs and existing call sites.
    static let baseURLInfoKey = "LinkUpNetLocBaseURL"

    /// Base URL of the build this code is running in; nil when the build has no (valid) host.
    static func baseURL(bundle: Bundle = .main) -> URL? {
        baseURL(infoValue: bundle.object(forInfoDictionaryKey: baseURLInfoKey) as? String)
    }

    /// Pure resolver. Trims, requires an absolute URL with a host, and normalises it to a **directory** URL
    /// (trailing `/`) so `URL(string: "/loc/…", relativeTo: base)` keeps the whole base path.
    ///
    /// `https` is required because every byte on this wire is user data (`RADAR-3.md` §NET.2, `HEAT.md` §7).
    /// Loopback over plain `http` is allowed in DEBUG only, for the local reference server in `server/`; the
    /// XCTest bundle is a Debug build, so tests can point a client at `http://127.0.0.1:<port>`.
    static func baseURL(infoValue: String?, allowInsecureLoopback: Bool = debugBuild) -> URL? {
        let trimmed = infoValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host,
              !host.isEmpty,
              scheme == "https" || (allowInsecureLoopback && scheme == "http" && isLoopback(host))
        else { return nil }
        let absolute = url.absoluteString
        return URL(string: absolute.hasSuffix("/") ? absolute : absolute + "/")
    }

    static func isLoopback(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower == "[::1]"
    }

    #if DEBUG
    static let debugBuild = true
    #else
    static let debugBuild = false
    #endif

    /// RADAR-3 §NET + §3: NET-LOC may only run while the user shares their position with friends nearby
    /// ("Share my position with friends nearby", OFF by default) **and** separately agreed to the internet
    /// transport ("Friend location over internet", OFF by default — Android parity, UplinkOptIn.KEY_NET_LOCATION;
    /// uploading to a server is its own consent even though the payload is end-to-end encrypted), and only in a
    /// build that has a host. Any of the three missing → the transport is inert: no PUT, no GET, no path monitor.
    static func netLocEnabled(shareLocationNearby: Bool, netLocationOptIn: Bool, baseURL: URL?) -> Bool {
        shareLocationNearby && netLocationOptIn && baseURL != nil
    }

    /// HEAT.md §2 rule 1 + §8.2: `POST /crowd` and `GET /heatmap` may only run after the user turned
    /// "Share crowd data" on (OFF by default), and only when this build has a crowd server.
    static func crowdSyncEnabled(shareCrowdData: Bool, isConfigured: Bool) -> Bool {
        shareCrowdData && isConfigured
    }
}

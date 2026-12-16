import AppKit
import CryptoKit
import Foundation
import Security

/// Keeps the app up to date, silently. It reads latest.json from the newest GitHub release, and when the
/// build there is newer than this one it downloads the zip, checks it thoroughly, and swaps the new app in
/// when Spotify is not paused or lowered by us. Adapted from the MATES Time Tracker updater.
///
/// The app only installs a build signed with the pinned MATES Claude Duck certificate, so a copy of the
/// zip from anywhere else is refused. The same certificate keeps the Spotify and system audio permissions
/// across updates, because macOS ties permissions to the signing identity.
final class Updater {
    enum Outcome {
        case upToDate(String)          // nothing newer, with this app's version
        case installing(String)        // the update is being installed now and the app will restart
        case readyWhenClosed(String)   // downloaded and checked, installs once the window is closed
        case cannotInstall(String)     // this copy of the app cannot update itself, with the reason
        case failed(String)
    }

    private struct Manifest: Decodable {
        let version: String
        let build: Int
        let sha256: String
        let size: Int
        let url: String
        let notes: String?
        let publishedAt: String?
    }

    private struct Pending {
        let version: String
        let build: Int
        let app: URL
    }

    private struct UpdateError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// SHA-256 fingerprint of the MATES Claude Duck Signing certificate (also in signing-cert.pem).
    private static let pinnedCertificate = "F8E5660973F0BCD2D6E39B7C921625DF6C6282099B342C75E188AA3BFB721F47"
    private static let bundleIdentifier = "work.mates.claudeduck"
    /// Releases live on the public GitHub repository; "latest" always points at the newest one.
    static let feed = URL(string: "https://github.com/matesinc/claude-duck/releases/latest/download/")!
    private static let downloadPrefix = "/matesinc/claude-duck/releases/download/"
    private static let appName = "Claude Duck.app"
    private static let firstCheckDelay: TimeInterval = 30
    private static let checkEvery: TimeInterval = 4 * 60 * 60
    private static let retryEvery: TimeInterval = 10 * 60
    private static let maxZipBytes = 50 * 1024 * 1024

    private let log: (String) -> Void
    private let canInstall: () -> Bool
    private let stopCapture: (@escaping () -> Void) -> Void
    private let resumeCapture: () -> Void
    private let session: URLSession

    // Main thread only.
    private var pending: Pending?
    private var busy = false
    private var installing = false
    private var checkTimer: Timer?
    private var retryTimer: Timer?

    /// The version waiting to be installed, or nil.
    var pendingVersion: String? { pending?.version }

    /// - log: writes a line to the diagnostics log.
    /// - canInstall: true when Spotify is not paused or lowered by us.
    /// - stopCapture: puts Spotify back, then calls its completion.
    /// - resumeCapture: called when an install was abandoned.
    init(log: @escaping (String) -> Void,
         canInstall: @escaping () -> Bool,
         stopCapture: @escaping (@escaping () -> Void) -> Void,
         resumeCapture: @escaping () -> Void) {
        self.log = log
        self.canInstall = canInstall
        self.stopCapture = stopCapture
        self.resumeCapture = resumeCapture
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    static var ownVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
    }

    static var ownBuild: Int {
        Int((Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "") ?? 0
    }

    // MARK: schedule

    /// First check 30 seconds after launch, then every 4 hours and after the Mac wakes.
    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Updater.firstCheckDelay) { [weak self] in
            self?.check(manual: false)
        }
        checkTimer = Timer.scheduledTimer(withTimeInterval: Updater.checkEvery, repeats: true) { [weak self] _ in
            self?.check(manual: false)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Give the network a moment to come back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { self?.check(manual: false) }
        }
    }

    /// Call when Spotify has just been put back, so a waiting update installs without the long wait.
    func windowClosed() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, self.pending != nil else { return }
            _ = self.attemptInstall()
        }
    }

    // MARK: checking

    /// Looks for a newer build. A manual check reports back through `completion`; an automatic one stays quiet.
    func check(manual: Bool, completion: ((Outcome) -> Void)? = nil) {
        if busy || installing {
            completion?(.failed("An update is already in progress. Try again in a moment."))
            return
        }
        if let reason = installBlocker() {
            log("update: skipped, \(reason)")
            completion?(.cannotInstall(reason))
            return
        }
        if pending != nil {
            // Already downloaded and checked: only the install is left.
            let outcome = attemptInstall()
            completion?(outcome)
            return
        }
        busy = true
        fetchManifest { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                self.busy = false
                self.log("update: check failed, \(error.message)")
                completion?(.failed(error.message))
            case .success(let manifest):
                guard manifest.build > Updater.ownBuild else {
                    self.busy = false
                    if manual { self.log("update: up to date, own build \(Updater.ownBuild), latest \(manifest.build)") }
                    completion?(.upToDate(Updater.ownVersion))
                    return
                }
                self.log("update: found \(manifest.version) (build \(manifest.build)), own build \(Updater.ownBuild)")
                self.download(manifest) { [weak self] result in
                    guard let self = self else { return }
                    self.busy = false
                    switch result {
                    case .failure(let error):
                        self.log("update: refused \(manifest.version), \(error.message)")
                        completion?(.failed(error.message))
                    case .success(let app):
                        self.pending = Pending(version: manifest.version, build: manifest.build, app: app)
                        self.log("update: \(manifest.version) downloaded and verified")
                        completion?(self.attemptInstall())
                    }
                }
            }
        }
    }

    /// A reason this copy of the app cannot replace itself, or nil.
    private func installBlocker() -> String? {
        let path = Bundle.main.bundlePath
        guard path.hasSuffix(".app") else { return "not running from an app bundle (\(path))" }
        if path.contains("/AppTranslocation/") {
            return "the app is running from a translocated location, so move Claude Duck to Applications and open it from there"
        }
        let parent = (path as NSString).deletingLastPathComponent
        if !FileManager.default.isWritableFile(atPath: parent) {
            return "the folder \(parent) is not writable by this user"
        }
        return nil
    }

    private func serverBase() -> URL? { Updater.feed }

    private func fetchManifest(completion: @escaping (Result<Manifest, UpdateError>) -> Void) {
        guard let base = serverBase(), let url = URL(string: "latest.json", relativeTo: base)?.absoluteURL else {
            completion(.failure(UpdateError("The server address is not valid.")))
            return
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        session.dataTask(with: request) { data, response, error in
            let result: Result<Manifest, UpdateError>
            if let error = error {
                result = .failure(UpdateError("Could not reach the server (\(error.localizedDescription))."))
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                result = .failure(UpdateError("The server answered \(http.statusCode) for latest.json."))
            } else if let data = data, let manifest = try? JSONDecoder().decode(Manifest.self, from: data) {
                result = .success(manifest)
            } else {
                result = .failure(UpdateError("latest.json could not be read."))
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    // MARK: download and verification

    private func download(_ manifest: Manifest, completion: @escaping (Result<URL, UpdateError>) -> Void) {
        let fail: (String) -> Void = { message in DispatchQueue.main.async { completion(.failure(UpdateError(message))) } }

        let sha = manifest.sha256.lowercased()
        guard sha.count == 64, sha.allSatisfy({ $0.isHexDigit }), manifest.size > 0, manifest.size <= Updater.maxZipBytes else {
            fail("latest.json has an invalid checksum or size."); return
        }
        guard let base = serverBase(), let url = URL(string: manifest.url, relativeTo: base)?.absoluteURL,
              (url.host ?? "").lowercased() == "github.com", url.scheme == "https",
              url.path.hasPrefix(Updater.downloadPrefix) else {
            fail("The download address is not one of this app's GitHub releases."); return
        }

        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("work.mates.claudeduck.update", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        let work = root.appendingPathComponent("build-\(manifest.build)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true) } catch {
            fail("Could not create a temporary folder (\(error.localizedDescription))."); return
        }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        session.downloadTask(with: request) { location, response, error in
            // This runs off the main thread. `location` is deleted when this closure returns, so move it first.
            if let error = error { fail("The download failed (\(error.localizedDescription))."); return }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 { fail("The server answered \(http.statusCode) for the zip."); return }
            guard let location = location else { fail("The download produced no file."); return }
            let zip = work.appendingPathComponent("ClaudeDuck.zip")
            do { try FileManager.default.moveItem(at: location, to: zip) } catch {
                fail("Could not store the download (\(error.localizedDescription))."); return
            }
            switch Updater.verify(zip: zip, manifest: manifest, sha256: sha, into: work) {
            case .success(let app): DispatchQueue.main.async { completion(.success(app)) }
            case .failure(let error): fail(error.message)
            }
        }.resume()
    }

    private static func verify(zip: URL, manifest: Manifest, sha256 expected: String, into work: URL) -> Result<URL, UpdateError> {
        // 1. Size and checksum of the zip.
        let attributes = try? FileManager.default.attributesOfItem(atPath: zip.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? -1
        guard size == manifest.size else { return .failure(UpdateError("The zip is \(size) bytes, latest.json says \(manifest.size).")) }
        guard let actual = fileSHA256(zip), actual == expected else {
            return .failure(UpdateError("The zip's SHA-256 does not match latest.json."))
        }

        // 2. Unzip.
        let out = work.appendingPathComponent("unzipped", isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let unzip = run("/usr/bin/ditto", ["-x", "-k", zip.path, out.path])
        guard unzip.status == 0 else { return .failure(UpdateError("Could not unzip the download: \(unzip.output)")) }
        let app = out.appendingPathComponent(appName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: app.path), let bundle = Bundle(url: app) else {
            return .failure(UpdateError("The zip does not contain \(appName)."))
        }

        // 3. Identity and build number of the new app.
        guard bundle.bundleIdentifier == bundleIdentifier else {
            return .failure(UpdateError("The new app's bundle identifier is \(bundle.bundleIdentifier ?? "missing")."))
        }
        let newBuild = Int((bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "")
        guard newBuild == manifest.build else {
            return .failure(UpdateError("The new app is build \(newBuild.map(String.init) ?? "unknown"), latest.json says \(manifest.build)."))
        }

        // 4. The signature is intact.
        let verify = run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        guard verify.status == 0 else { return .failure(UpdateError("codesign does not accept the new app: \(verify.output)")) }

        // 5. It is signed with our certificate and no other.
        guard let fingerprint = signingCertificateSHA256(of: app) else {
            return .failure(UpdateError("The new app has no signing certificate (an ad hoc signature is not accepted)."))
        }
        guard fingerprint == normalised(pinnedCertificate) else {
            return .failure(UpdateError("The new app is signed with a different certificate (\(fingerprint))."))
        }
        return .success(app)
    }

    private static func normalised(_ fingerprint: String) -> String {
        fingerprint.replacingOccurrences(of: ":", with: "").uppercased()
    }

    /// SHA-256 of the leaf signing certificate (DER), as 64 upper case hex characters, or nil when unsigned or ad hoc.
    private static func signingCertificateSHA256(of app: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess, let code = staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let certificates = dictionary[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined()
    }

    private static func fileSHA256(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = autoreleasepool { handle.readData(ofLength: 1 << 20) }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func run(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus, String(text.prefix(300)))
    }

    // MARK: installing

    /// Installs now when Spotify is not held by us, otherwise waits and tries again every 10 minutes.
    private func attemptInstall() -> Outcome {
        guard let update = pending else { return .failed("No update is ready.") }
        if installing { return .installing(update.version) }
        if let reason = installBlocker() {
            log("update: not installing \(update.version), \(reason)")
            return .cannotInstall(reason)
        }
        guard canInstall() else {
            scheduleRetry()
            return .readyWhenClosed(update.version)
        }
        install(update)
        return .installing(update.version)
    }

    private func scheduleRetry() {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: Updater.retryEvery, repeats: false) { [weak self] _ in
            guard let self = self, self.pending != nil else { return }
            _ = self.attemptInstall()
        }
    }

    private func install(_ update: Pending) {
        installing = true
        retryTimer?.invalidate()
        log("update: installing \(update.version) (build \(update.build))")
        // Put Spotify back first.
        stopCapture { [weak self] in self?.swapBundles(update) }
    }

    private func swapBundles(_ update: Pending) {
        let fm = FileManager.default
        let current = URL(fileURLWithPath: Bundle.main.bundlePath)
        let parking = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("work.mates.claudeduck.old-\(UUID().uuidString)", isDirectory: true)
        let parked = parking.appendingPathComponent(Updater.appName, isDirectory: true)
        do {
            guard fm.fileExists(atPath: update.app.path) else { throw UpdateError("The downloaded app is gone.") }
            try fm.createDirectory(at: parking, withIntermediateDirectories: true)
            try fm.moveItem(at: current, to: parked)
        } catch {
            log("update: could not move the running app aside, \(error)")
            abandonInstall()
            return
        }
        do {
            try fm.moveItem(at: update.app, to: current)
        } catch {
            log("update: could not move the new app into place (\(error)), putting the old one back")
            do { try fm.moveItem(at: parked, to: current) } catch { log("update: could not put the old app back, \(error)") }
            abandonInstall()
            return
        }
        try? fm.removeItem(at: parking)
        try? fm.removeItem(at: update.app.deletingLastPathComponent().deletingLastPathComponent()) // the download folder
        log("update: installed \(update.version), restarting")

        // Open the app again a second after this one has quit.
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "sleep 1; /usr/bin/open \"$1\"", "sh", current.path]
        do { try relaunch.run() } catch { log("update: could not start the relaunch, \(error)") }
        NSApp.terminate(nil)
    }

    /// The install did not happen: forget the download and try again at the next check.
    private func abandonInstall() {
        installing = false
        pending = nil
        resumeCapture()
    }
}

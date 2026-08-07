import CryptoKit
import Foundation

/// FR-54: in-app updates check a signed feed, install only with user consent, and can
/// be disabled. With update checks disabled the app performs no update-related network
/// requests at all (FR-49's "zero analytics traffic" audit covers this path too).
///
/// The appcast is a Sparkle-compatible RSS feed whose enclosures carry an EdDSA
/// (Ed25519) signature over the downloaded file. Verification happens here, before the
/// user is ever offered the update, using the public key baked into the app.
public struct AppcastItem: Sendable, Equatable {
    public var version: String
    public var shortVersion: String
    public var downloadURL: URL
    public var lengthBytes: Int64
    public var edSignature: String?
    public var releaseNotes: String?
    public var minimumSystemVersion: String?

    public init(
        version: String,
        shortVersion: String,
        downloadURL: URL,
        lengthBytes: Int64,
        edSignature: String? = nil,
        releaseNotes: String? = nil,
        minimumSystemVersion: String? = nil
    ) {
        self.version = version
        self.shortVersion = shortVersion
        self.downloadURL = downloadURL
        self.lengthBytes = lengthBytes
        self.edSignature = edSignature
        self.releaseNotes = releaseNotes
        self.minimumSystemVersion = minimumSystemVersion
    }
}

public enum UpdateError: LocalizedError, Equatable {
    case disabled
    case network(String)
    case malformedFeed(String)
    case signatureMissing
    case signatureInvalid
    case noPublicKey

    public var errorDescription: String? {
        switch self {
        case .disabled: return "Update checks are turned off in Settings."
        case .network(let detail): return "Could not reach the update feed: \(detail)"
        case .malformedFeed(let detail): return "The update feed could not be read: \(detail)"
        case .signatureMissing: return "The update is unsigned and was rejected."
        case .signatureInvalid: return "The update's signature did not verify and was rejected."
        case .noPublicKey: return "This build has no update public key, so updates are disabled."
        }
    }
}

/// Parses the subset of the Sparkle appcast format Meetingly needs.
public enum AppcastParser {
    public static func parse(_ data: Data) throws -> [AppcastItem] {
        let delegate = AppcastXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw UpdateError.malformedFeed(parser.parserError?.localizedDescription ?? "invalid XML")
        }
        return delegate.items
    }
}

final class AppcastXMLDelegate: NSObject, XMLParserDelegate {
    var items: [AppcastItem] = []

    private var currentVersion: String?
    private var currentShortVersion: String?
    private var currentURL: URL?
    private var currentLength: Int64 = 0
    private var currentSignature: String?
    private var currentNotes: String?
    private var currentMinimumSystem: String?
    private var text = ""
    private var inItem = false

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes: [String: String]
    ) {
        text = ""
        switch elementName {
        case "item":
            inItem = true
            currentVersion = nil
            currentShortVersion = nil
            currentURL = nil
            currentLength = 0
            currentSignature = nil
            currentNotes = nil
            currentMinimumSystem = nil
        case "enclosure":
            currentURL = (attributes["url"]).flatMap(URL.init(string:))
            currentLength = Int64(attributes["length"] ?? "0") ?? 0
            currentVersion = attributes["sparkle:version"] ?? currentVersion
            currentShortVersion = attributes["sparkle:shortVersionString"] ?? currentShortVersion
            currentSignature = attributes["sparkle:edSignature"] ?? currentSignature
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(data: CDATABlock, encoding: .utf8) ?? ""
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "sparkle:version": currentVersion = value
        case "sparkle:shortVersionString": currentShortVersion = value
        case "sparkle:minimumSystemVersion": currentMinimumSystem = value
        case "description": if inItem { currentNotes = value }
        case "item":
            inItem = false
            if let currentURL, let version = currentVersion {
                items.append(
                    AppcastItem(
                        version: version,
                        shortVersion: currentShortVersion ?? version,
                        downloadURL: currentURL,
                        lengthBytes: currentLength,
                        edSignature: currentSignature,
                        releaseNotes: currentNotes,
                        minimumSystemVersion: currentMinimumSystem))
            }
        default:
            break
        }
        text = ""
    }
}

public struct UpdateChecker: Sendable {
    public let feedURL: URL
    /// Base64 Ed25519 public key. Empty disables updates entirely rather than
    /// accepting unsigned downloads.
    public let publicKeyBase64: String
    private let session: URLSession

    public init(feedURL: URL, publicKeyBase64: String, session: URLSession = .shared) {
        self.feedURL = feedURL
        self.publicKeyBase64 = publicKeyBase64
        self.session = session
    }

    /// Returns the newest item strictly newer than `currentVersion`, or nil.
    public func checkForUpdate(currentVersion: String, enabled: Bool) async throws -> AppcastItem? {
        guard enabled else { throw UpdateError.disabled }

        let data: Data
        do {
            var request = URLRequest(url: feedURL)
            request.timeoutInterval = 20
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (body, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw UpdateError.network("HTTP \(http.statusCode)")
            }
            data = body
        } catch let error as UpdateError {
            throw error
        } catch {
            throw UpdateError.network(error.localizedDescription)
        }

        let items = try AppcastParser.parse(data)
        let newer = items
            .filter { VersionCompare.isNewer($0.version, than: currentVersion) }
            .sorted { VersionCompare.isNewer($0.version, than: $1.version) }
        return newer.first
    }

    /// Downloads and verifies an update. Nothing is handed to the installer unless the
    /// EdDSA signature checks out against the baked-in public key.
    public func downloadAndVerify(_ item: AppcastItem) async throws -> URL {
        guard !publicKeyBase64.isEmpty else { throw UpdateError.noPublicKey }
        guard let signature = item.edSignature, !signature.isEmpty else {
            throw UpdateError.signatureMissing
        }

        let data: Data
        do {
            let (body, response) = try await session.data(from: item.downloadURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw UpdateError.network("HTTP \(http.statusCode)")
            }
            data = body
        } catch let error as UpdateError {
            throw error
        } catch {
            throw UpdateError.network(error.localizedDescription)
        }

        guard Self.verify(data: data, signatureBase64: signature, publicKeyBase64: publicKeyBase64) else {
            throw UpdateError.signatureInvalid
        }

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("Meetingly-\(item.version).dmg")
        try? FileManager.default.removeItem(at: destination)
        try data.write(to: destination)
        return destination
    }

    public static func verify(data: Data, signatureBase64: String, publicKeyBase64: String) -> Bool {
        guard
            let signature = Data(base64Encoded: signatureBase64),
            let keyData = Data(base64Encoded: publicKeyBase64),
            let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
        else { return false }
        return key.isValidSignature(signature, for: data)
    }
}

public enum VersionCompare {
    /// Numeric, component-wise comparison. "1.2.10" is newer than "1.2.9".
    public static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        compare(lhs, rhs) == .orderedDescending
    }

    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = components(lhs)
        let right = components(rhs)
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    private static func components(_ version: String) -> [Int] {
        version.split(separator: ".").map { Int($0.filter(\.isNumber)) ?? 0 }
    }
}

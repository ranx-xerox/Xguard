#!/bin/zsh
# Xguard Universal macOS .app & .pkg Builder (arm64 + x86_64)
# Builds a true Universal Mach-O binary via swiftc + lipo, wraps Xguard.app,
# and packages Xguard-Universal.pkg via pkgbuild + productbuild for any Mac.
set -euo pipefail

if ! command -v swiftc >/dev/null 2>&1 || ! command -v pkgbuild >/dev/null 2>&1; then
  echo "Xcode Command Line Tools are required to compile Universal binaries."
  echo "Run: xcode-select --install"
  exit 1
fi

WORK_DIR="$(mktemp -d /tmp/xguard-build.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

APP_NAME="Xguard"
BUNDLE_ID="com.sequoia.depguard"
VERSION="${SEQUOIA_BUILD_VERSION:-1.0.0}"
BUILD_NUMBER="${SEQUOIA_BUILD_NUMBER:-1}"
APP_DIR="$WORK_DIR/payload/Applications/$APP_NAME.app"
PKG_SCRIPTS="$WORK_DIR/pkg-scripts"
OUT_PKG="$HOME/Desktop/Xguard-Universal.pkg"

mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$PKG_SCRIPTS"

# 1. Native SwiftUI + AppKit GUI compiled for both Apple Silicon (arm64) and Intel (x86_64)
cat <<'EOF_SWIFT' > "$WORK_DIR/main.swift"
import AppKit
import Combine
import Foundation
import Security
import SwiftUI

struct DepItem: Identifiable, Hashable {
    let id: String
    let name: String
    let manager: String
    let installedVersion: String
    let installedBuild: String?
    let latestVersion: String
    let latestBuild: String?
    let isOutdated: Bool
    let isPinned: Bool
    let appPath: String?
    let feedUrl: String?
    let downloadUrl: String?
    let homepageUrl: String?
    let expectedSha256: String?
    let masId: String?
    let brokenReason: String?
    let archLabel: String?
}

struct VendorCatalogEntry {
    let version: String
    let build: String?
    let bundleShortVersion: String?
    let bundleVersion: String?
    let downloadUrl: String?
    let homepage: String?
    let sha256: String?
    let supportsIntel: Bool
    let supportsArm: Bool
}

final class SparkleParserDelegate: NSObject, XMLParserDelegate {
    var bestVersion: String?
    var bestBuild: String?
    var bestUrl: String?
    private var bestScore: Int = -1
    private let currentOSVersion: String
    private let allowPrerelease: Bool
    private let requireArm64IfAvailable: Bool
    private var currentElement = ""
    private var currentTextBuffer = ""
    private var currentItemShortVersion: String?
    private var currentItemBuildVersion: String?
    private var currentItemUrl: String?
    private var currentItemUrlScore: Int = -1
    private var currentItemMinOS: String?
    private var currentItemMaxOS: String?
    private var currentItemChannel: String?
    private var currentItemOS: String?

    #if arch(arm64)
    private let isArm64Host = true
    #else
    private let isArm64Host = false
    #endif

    init(currentOSVersion: String, allowPrerelease: Bool = false, requireArm64IfAvailable: Bool = false) {
        self.currentOSVersion = currentOSVersion
        self.allowPrerelease = allowPrerelease
        self.requireArm64IfAvailable = requireArm64IfAvailable
    }

    static func classifyArchKeywords(url: String, archAttr: String = "") -> (hasArm: Bool, hasIntel: Bool, hasUniversal: Bool) {
        let lowerUrl = url.lowercased()
        let lowerArch = archAttr.lowercased()
        let combined = lowerArch + " " + lowerUrl
        let hasUniversal = combined.contains("universal") || lowerArch.contains("all")
        let hasArm = combined.range(of: "(?:arm64|aarch64|apple[-_]?silicon|applesilicon|[-_/]arm(?:[._/]|$)|[-_]m[1-4](?:[._/]|$))", options: .regularExpression) != nil
        let hasIntel = combined.range(of: "(?:x86_64|x64|amd64|[-_/]intel(?:[._/]|$))", options: .regularExpression) != nil
            || lowerArch.contains("intel")
        return (hasArm, hasIntel, hasUniversal)
    }

    private func enclosureScore(url: String, archAttr: String) -> Int {
        let lower = url.lowercased()
        if lower.contains(".delta") || lower.contains("delta.") { return -10 }
        if !allowPrerelease && (
            lower.contains("-beta") || lower.contains("_beta") ||
            lower.contains("-alpha") || lower.contains("_alpha") ||
            lower.contains("-rc") || lower.contains("_rc") ||
            lower.contains("nightly") || lower.contains("canary") ||
            lower.contains("pretest") || lower.contains("snapshot")
        ) {
            return -10
        }
        let tags = Self.classifyArchKeywords(url: url, archAttr: archAttr)
        let isExplicitUniversal = tags.hasUniversal || (tags.hasArm && tags.hasIntel)

        if !isArm64Host {
            // Intel (x86_64) host: reject ARM-only builds outright
            if tags.hasArm && !isExplicitUniversal && !tags.hasIntel {
                return -10
            }
            if tags.hasIntel { return 6 }
            if isExplicitUniversal { return 5 }
            return 1
        } else {
            // Apple Silicon (arm64) host
            if tags.hasArm { return 6 }
            if isExplicitUniversal { return 5 }
            if tags.hasIntel && !isExplicitUniversal && !tags.hasArm {
                return requireArm64IfAvailable ? -10 : -5
            }
            return 1
        }
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentElement = elementName
        currentTextBuffer = ""
        if elementName == "item" {
            currentItemShortVersion = nil
            currentItemBuildVersion = nil
            currentItemUrl = nil
            currentItemUrlScore = -1
            currentItemMinOS = nil
            currentItemMaxOS = nil
            currentItemChannel = nil
            currentItemOS = nil
        } else if elementName == "enclosure" {
            let osAttr = (attributeDict["sparkle:os"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !osAttr.isEmpty && osAttr != "macos" && osAttr != "osx" {
                return
            }
            if let chAttr = attributeDict["sparkle:channel"]?.trimmingCharacters(in: .whitespacesAndNewlines), !chAttr.isEmpty {
                currentItemChannel = chAttr
            }
            let url = attributeDict["url"] ?? ""
            let shortVer = (attributeDict["sparkle:shortVersionString"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let buildVer = (attributeDict["sparkle:version"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let encMin = attributeDict["sparkle:minimumSystemVersion"], !encMin.isEmpty {
                currentItemMinOS = encMin
            }
            if let encMax = attributeDict["sparkle:maximumSystemVersion"], !encMax.isEmpty {
                currentItemMaxOS = encMax
            }
            let lowerPath = (URL(string: url)?.path ?? url).lowercased()
            let archAttr = attributeDict["sparkle:architecture"] ?? attributeDict["architecture"] ?? ""
            let score = enclosureScore(url: url, archAttr: archAttr)
            if url.hasPrefix("https://"), (lowerPath.hasSuffix(".zip") || lowerPath.hasSuffix(".dmg")), score >= 0, score >= currentItemUrlScore {
                currentItemUrl = url
                currentItemUrlScore = score
                if !osAttr.isEmpty { currentItemOS = osAttr }
                if !shortVer.isEmpty {
                    currentItemShortVersion = shortVer
                }
                if !buildVer.isEmpty {
                    currentItemBuildVersion = buildVer
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentTextBuffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = currentTextBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        currentTextBuffer = ""
        currentElement = ""

        if !trimmed.isEmpty {
            switch elementName {
            case "sparkle:shortVersionString", "shortVersionString":
                currentItemShortVersion = trimmed
            case "sparkle:version", "version":
                currentItemBuildVersion = trimmed
            case "sparkle:minimumSystemVersion", "minimumSystemVersion":
                currentItemMinOS = trimmed
            case "sparkle:maximumSystemVersion", "maximumSystemVersion":
                currentItemMaxOS = trimmed
            case "sparkle:channel", "channel":
                currentItemChannel = trimmed
            default:
                break
            }
        }

        if elementName == "item", let url = currentItemUrl {
            if let os = currentItemOS, !os.isEmpty, os != "macos" && os != "osx" {
                return
            }
            let cleanShort = currentItemShortVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanBuild = currentItemBuildVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
            let chosenVer: String?
            let chosenBuild: String?
            if let s = cleanShort, !s.isEmpty {
                chosenVer = s
                chosenBuild = (cleanBuild?.isEmpty == false && cleanBuild != s) ? cleanBuild : nil
            } else if let b = cleanBuild, !b.isEmpty {
                chosenVer = b
                chosenBuild = b
            } else {
                chosenVer = nil
                chosenBuild = nil
            }
            guard let ver = chosenVer else { return }
            if let ch = currentItemChannel?.lowercased(), !ch.isEmpty, ch != "release" && ch != "stable" && ch != "default" {
                if !allowPrerelease { return }
            }
            if !allowPrerelease && DepItemCompare.isPrereleaseVersion(ver) {
                return
            }
            if let minOs = currentItemMinOS, !minOs.isEmpty, DepItemCompare.compare(currentOSVersion, minOs) < 0 {
                return
            }
            if let maxOs = currentItemMaxOS, !maxOs.isEmpty, DepItemCompare.compare(currentOSVersion, maxOs) > 0 {
                return
            }
            var shouldReplace = false
            if let curBest = bestVersion {
                if DepItemCompare.isNewer(latest: ver, latestBuild: chosenBuild, thanInstalled: curBest, installedBuild: bestBuild, sourceIsCask: false, allowPrerelease: allowPrerelease) {
                    shouldReplace = true
                } else if DepItemCompare.compare(ver, curBest) == 0 && currentItemUrlScore > bestScore {
                    shouldReplace = true
                }
            } else {
                shouldReplace = true
            }
            if shouldReplace {
                bestVersion = ver
                bestBuild = chosenBuild
                bestUrl = url
                bestScore = currentItemUrlScore
            }
        }
    }
}

enum DepItemCompare {
    static func isPlaceholder(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.isEmpty || s == "unknown" || s == "none" || s == "n/a" || s == "(null)" || s == "latest" || s == ":latest" {
            return true
        }
        if s.contains("${") || s.contains("$(") {
            return true
        }
        let stripped = s.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
        if !stripped.isEmpty && stripped.allSatisfy({ $0 == "0" }) {
            return true
        }
        return false
    }

    static func isPrereleaseVersion(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.isEmpty { return false }
        if s.range(of: "(?:^|[._-])(alpha|beta|rc|pre|pretest|preview|canary|nightly|snapshot|dev|insider|insiders|experimental|tip|eap)(?:[0-9._-]|$)", options: .regularExpression) != nil {
            return true
        }
        if s.range(of: "^[0-9]+(?:\\.[0-9]+)+(?:a|b|rc)[0-9]+$", options: .regularExpression) != nil {
            return true
        }
        return false
    }

    static func splitVersion(_ raw: String) -> (core: String, build: String?) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("version ") {
            s = String(s.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if s.lowercased().hasPrefix("v"), s.count > 1 {
            let second = s[s.index(after: s.startIndex)]
            if second.isNumber {
                s = String(s.dropFirst())
            }
        }

        var buildPart: String? = nil

        // Extract trailing parenthesized build like "1.2.3 (4567)" or "1.2.3 (build 4567)"
        if let parenRange = s.range(of: "\\s*\\((?:build\\s*)?([0-9][0-9.]*)\\)$", options: [.regularExpression, .caseInsensitive]) {
            let matched = String(s[parenRange])
            let digits = matched.filter { $0.isNumber || $0 == "." }
            if !digits.isEmpty {
                buildPart = digits
            }
            s.removeSubrange(parenRange)
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let commaIdx = s.firstIndex(of: ",") {
            let left = String(s[..<commaIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(s[s.index(after: commaIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            s = left
            if buildPart == nil && !right.isEmpty && right.allSatisfy({ $0.isNumber || $0 == "." }) {
                buildPart = right
            }
        }

        if let plusIdx = s.firstIndex(of: "+") {
            let left = String(s[..<plusIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(s[s.index(after: plusIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            s = left
            if buildPart == nil && !right.isEmpty && right.allSatisfy({ $0.isNumber || $0 == "." }) {
                buildPart = right
            }
        }

        if let dashIdx = s.firstIndex(of: "-") {
            let left = String(s[..<dashIdx])
            let right = String(s[s.index(after: dashIdx)...])
            if left.contains(".") {
                s = left
                if buildPart == nil && !right.isEmpty && right.allSatisfy({ $0.isNumber }) {
                    buildPart = right
                }
            }
        }

        // Strip compact prerelease suffix like 162.0b3 -> 162.0 so 162.0b3 < 162.0
        if let compactPre = s.range(of: "(?:a|b|rc)[0-9]+$", options: [.regularExpression, .caseInsensitive]) {
            s.removeSubrange(compactPre)
        }

        // Strip trailing git hex hash like _abc123f if present
        if let range = s.range(of: "[-_](?:g)?[0-9a-fA-F]{6,}$", options: .regularExpression) {
            s.removeSubrange(range)
        }
        return (s, buildPart)
    }

    static func compare(_ a: String, _ b: String) -> Int {
        let ca = splitVersion(a).core
        let cb = splitVersion(b).core
        let pa = ca.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let pb = cb.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va < vb { return -1 }
            if va > vb { return 1 }
        }
        let preA = isPrereleaseVersion(a)
        let preB = isPrereleaseVersion(b)
        if preA != preB {
            return preA ? -1 : 1
        }
        return 0
    }

    static func compatibleBuilds(_ lb: String, _ ib: String, core: String) -> Bool {
        if isPlaceholder(lb) || isPlaceholder(ib) { return false }
        // Ignore generic boilerplate CFBundleVersion values ("1", "1.0") unless core itself is 1.x
        if (ib == "1" || ib == "1.0") && !core.hasPrefix("1.") && lb != "1" && lb != "2" {
            return false
        }
        // Ignore comparing identical marketing version as build ("4.2.1") against a dotless build integer ("40201")
        let lbHasDot = lb.contains(".")
        let ibHasDot = ib.contains(".")
        if lbHasDot != ibHasDot {
            return false
        }
        if !lbHasDot && !ibHasDot {
            // Avoid comparing YYYYMMDD dates (8+ digits) against short build counters (<= 4 digits)
            if (lb.count >= 8 && ib.count <= 4) || (ib.count >= 8 && lb.count <= 4) {
                return false
            }
            if let li = Int(lb), let ii = Int(ib), li > 0, ii > 0 {
                if li > ii * 50 && ii < 1000 && li > 100000 { return false }
            }
        }
        return true
    }

    static func isNewer(
        latest: String,
        latestBuild: String?,
        thanInstalled installed: String,
        installedBuild: String?,
        sourceIsCask: Bool = false,
        allowPrerelease: Bool = false
    ) -> Bool {
        if isPlaceholder(latest) || isPlaceholder(installed) {
            return false
        }
        let installedIsPre = isPrereleaseVersion(installed)
        if !allowPrerelease && !installedIsPre && isPrereleaseVersion(latest) {
            return false
        }

        let l = splitVersion(latest)
        let i = splitVersion(installed)
        let effLatestBuild = latestBuild ?? l.build
        let effInstalledBuild = installedBuild ?? i.build

        // If CFBundleVersion on disk already matches latest (e.g., short="1.73.91", build="1.73.91.104" or "104")
        if let ib = effInstalledBuild, !isPlaceholder(ib) {
            if compare(l.core, ib) == 0 {
                if let lb = effLatestBuild, !isPlaceholder(lb), compatibleBuilds(lb, ib, core: l.core) {
                    return compare(lb, ib) > 0
                }
                return false
            }
            if !i.core.isEmpty && compare(l.core, i.core + "." + ib) == 0 {
                return false
            }
        }

        // Avoid falsely comparing a dotless integer build (e.g. "50095") against a dotted marketing version ("7.0.7")
        if !l.core.contains(".") && i.core.contains(".") && l.core.allSatisfy({ $0.isNumber }) {
            if let ib = effInstalledBuild, !isPlaceholder(ib), ib.allSatisfy({ $0.isNumber }) {
                return (Int(l.core) ?? 0) > (Int(ib) ?? 0)
            }
            return false
        }

        let coreCmp = compare(latest, installed)
        if coreCmp > 0 { return true }
        if coreCmp < 0 { return false }

        // Marketing versions are identical: only compare builds for native Sparkle feeds (not Homebrew Cask comma suffixes)
        if !sourceIsCask, let lb = effLatestBuild, let ib = effInstalledBuild, compatibleBuilds(lb, ib, core: l.core) {
            return compare(lb, ib) > 0
        }
        return false
    }
}

final class UpdaterViewModel: ObservableObject {
    @Published var items: [DepItem] = []
    @Published var isScanning = false
    @Published var isUpdating = false
    @Published var updatingId: String? = nil
    @Published var failedIds: Set<String> = []
    @Published var statusMessage = "Ready to scan non-Apple apps on this Mac."
    @Published var logOutput = ""
    @Published var showLog = false
    @Published var isNightMode: Bool = UserDefaults.standard.bool(forKey: "SequoiaGuardNightMode")

    private let includeHomebrew = false
    private let includeMas = true
    private let scheduledLogRelPath = "Library/Logs/sequoiaguard.log"
    private let nightModeStorageKey = "SequoiaGuardNightMode"
    private let lsRegisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    private var dirWatcherSources: [DispatchSourceFileSystemObject] = []
    private var autoScanDebounceWorkItem: DispatchWorkItem?
    private var periodicScanTimer: Timer?
    private var autoWatchStarted = false
    private var pendingAutoRescan = false

    deinit {
        for src in dirWatcherSources {
            src.cancel()
        }
        dirWatcherSources.removeAll()
        periodicScanTimer?.invalidate()
        autoScanDebounceWorkItem?.cancel()
    }

    func clearAllCaches() {
        URLCache.shared.removeAllCachedResponses()
        cachedStableCatalog.removeAll()
        cachedPrereleaseCatalog.removeAll()
        cachedVendorCatalogAt = nil
    }

    func startAutoScanWatchers() {
        guard !autoWatchStarted else { return }
        autoWatchStarted = true

        let watchedDirs = [
            "/Applications",
            homePath("Applications"),
            "/opt/homebrew/Caskroom",
            "/usr/local/Caskroom"
        ]
        for dir in watchedDirs where FileManager.default.fileExists(atPath: dir) {
            let fd = open(dir, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .delete, .rename, .extend],
                queue: DispatchQueue.global(qos: .utility)
            )
            src.setEventHandler { [weak self] in
                self?.scheduleAutoRescan()
            }
            src.setCancelHandler {
                close(fd)
            }
            src.resume()
            dirWatcherSources.append(src)
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.periodicScanTimer?.invalidate()
            self.periodicScanTimer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in
                self?.scanDependencies(forceRefresh: true)
            }
        }
    }

    private func scheduleAutoRescan() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isScanning || self.isUpdating {
                self.pendingAutoRescan = true
                return
            }
            self.autoScanDebounceWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.scanDependencies(forceRefresh: true)
            }
            self.autoScanDebounceWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
        }
    }

    func toggleNightMode() {
        isNightMode.toggle()
        UserDefaults.standard.set(isNightMode, forKey: nightModeStorageKey)
        NSApp?.appearance = NSAppearance(named: isNightMode ? .darkAqua : .aqua)
    }

    func loadScheduledLogIfNeeded() {
        let fullPath = homePath(scheduledLogRelPath)
        guard FileManager.default.fileExists(atPath: fullPath),
              let content = try? String(contentsOfFile: fullPath, encoding: .utf8),
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let lines = content.components(separatedBy: .newlines).suffix(80).joined(separator: "\n")
        if logOutput.isEmpty {
            logOutput = "[Scheduled Log: ~/" + scheduledLogRelPath + "]\n" + lines
        }
    }

    private let envPath: String = {
        #if arch(arm64)
        return "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        #else
        return "/usr/local/bin:/usr/local/sbin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        #endif
    }()

    private func homePath(_ rel: String) -> String {
        NSHomeDirectory() + "/" + rel
    }

    private func runShell(_ command: String) -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = envPath + ":" + homePath(".local/bin") + ":" + homePath(".cargo/bin") + ":" + (env["PATH"] ?? "")
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (
                process.terminationStatus,
                String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? ""
            )
        } catch {
            return (1, "", error.localizedDescription)
        }
    }

    private func shellEscape(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func teamIdentifier(at appPath: String) -> String {
        let res = runShell("codesign -dv --verbose=4 " + shellEscape(appPath))
        for line in res.stderr.components(separatedBy: .newlines) {
            if line.hasPrefix("TeamIdentifier=") {
                return line.replacingOccurrences(of: "TeamIdentifier=", with: "").trimmingCharacters(in: .whitespaces)
            }
        }
        return ""
    }

    private let defaultPinnedApps: Set<String> = []
    private let pinnedStorageKey = "SequoiaGuardPinnedApps"

    private lazy var currentOSVersion: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }()

    private func loadPinnedSet() -> Set<String> {
        if let saved = UserDefaults.standard.stringArray(forKey: pinnedStorageKey) {
            return Set(saved.map { $0.lowercased() })
        }
        return defaultPinnedApps
    }

    func togglePin(_ item: DepItem) {
        var current = loadPinnedSet()
        let key = item.name.lowercased()
        if current.contains(key) {
            current.remove(key)
        } else {
            current.insert(key)
        }
        UserDefaults.standard.set(Array(current), forKey: pinnedStorageKey)
        items = items.map { entry in
            guard entry.id == item.id else { return entry }
            return DepItem(
                id: entry.id,
                name: entry.name,
                manager: entry.manager,
                installedVersion: entry.installedVersion,
                installedBuild: entry.installedBuild,
                latestVersion: entry.latestVersion,
                latestBuild: entry.latestBuild,
                isOutdated: entry.isOutdated,
                isPinned: current.contains(key),
                appPath: entry.appPath,
                feedUrl: entry.feedUrl,
                downloadUrl: entry.downloadUrl,
                homepageUrl: entry.homepageUrl,
                expectedSha256: entry.expectedSha256,
                masId: entry.masId,
                brokenReason: entry.brokenReason,
                archLabel: entry.archLabel
            )
        }
    }

    private var cachedStableCatalog: [String: VendorCatalogEntry] = [:]
    private var cachedPrereleaseCatalog: [String: VendorCatalogEntry] = [:]
    private var cachedVendorCatalogAt: Date? = nil

    private func macosBaseVariationKey() -> String {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        switch major {
        case 27...: return "golden_gate"
        case 26: return "tahoe"
        case 15: return "sequoia"
        case 14: return "sonoma"
        case 13: return "ventura"
        case 12: return "monterey"
        default: return "sequoia"
        }
    }

    private func macosVariationKey() -> String {
        let base = macosBaseVariationKey()
        #if arch(arm64)
        return "arm64_" + base
        #else
        return base
        #endif
    }

    private func normalizeAppKey(_ s: String) -> String {
        let lower = s.lowercased()
        let base = lower.hasSuffix(".app") ? String(lower.dropLast(4)) : lower
        return String(base.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private func plistString(_ dict: [String: Any], _ key: String) -> String {
        if let s = dict[key] as? String {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let n = dict[key] as? NSNumber {
            return n.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    private func readRawPlistDict(atPath path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path),
              !data.isEmpty,
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return dict
    }

    private func readLocalizedInfoPlistVersion(appPath: String) -> String {
        // Read directly from disk (never Foundation.Bundle, which caches stale Info.plist metadata in memory)
        let resDir = appPath + "/Contents/Resources"
        if let langs = try? FileManager.default.contentsOfDirectory(atPath: resDir) {
            for lproj in ["en.lproj", "English.lproj", "Base.lproj"] + langs.filter({ $0.hasSuffix(".lproj") }) {
                let stringsPath = resDir + "/" + lproj + "/InfoPlist.strings"
                if let dict = readRawPlistDict(atPath: stringsPath) {
                    let s1 = plistString(dict, "CFBundleShortVersionString")
                    if !DepItemCompare.isPlaceholder(s1) { return s1 }
                    let s2 = plistString(dict, "CFBundleVersion")
                    if !DepItemCompare.isPlaceholder(s2) { return s2 }
                    let infoStr = plistString(dict, "CFBundleGetInfoString")
                    if let range = infoStr.range(of: "\\d+(?:\\.\\d+)+", options: .regularExpression) {
                        let candidate = String(infoStr[range])
                        if !DepItemCompare.isPlaceholder(candidate) { return candidate }
                    }
                }
            }
        }
        return ""
    }

    private func extractInstalledVersionInfo(appPath: String, info: [String: Any], brewInstalledHint: String? = nil) -> (version: String, build: String?) {
        let shortRaw = plistString(info, "CFBundleShortVersionString")
        let buildRaw = plistString(info, "CFBundleVersion")
        let validShort = DepItemCompare.isPlaceholder(shortRaw) ? "" : shortRaw
        let validBuild = DepItemCompare.isPlaceholder(buildRaw) ? "" : buildRaw

        var ver = validShort
        if ver.isEmpty {
            ver = readLocalizedInfoPlistVersion(appPath: appPath)
        }
        if ver.isEmpty {
            for altKey in ["CFBundleLongVersionString", "Version", "ProductVersion"] {
                let alt = plistString(info, altKey)
                if !DepItemCompare.isPlaceholder(alt) {
                    ver = alt
                    break
                }
            }
        }
        if ver.isEmpty && !validBuild.isEmpty {
            ver = validBuild
        }
        if ver.isEmpty {
            let infoStr = plistString(info, "CFBundleGetInfoString")
            if let range = infoStr.range(of: "\\d+(?:\\.\\d+)+", options: .regularExpression) {
                let candidate = String(infoStr[range])
                if !DepItemCompare.isPlaceholder(candidate) {
                    ver = candidate
                }
            }
        }
        if ver.isEmpty, let hint = brewInstalledHint, !DepItemCompare.isPlaceholder(hint) {
            ver = hint
        }
        if ver.isEmpty {
            let mdRes = runShell("mdls -name kMDItemVersion -raw " + shellEscape(appPath) + " 2>/dev/null")
            let md = mdRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !DepItemCompare.isPlaceholder(md) {
                ver = md
            }
        }
        let finalVer = ver.isEmpty ? "Unknown" : ver
        let finalBuild = (!validBuild.isEmpty && validBuild != finalVer) ? validBuild : DepItemCompare.splitVersion(finalVer).build
        return (finalVer, finalBuild)
    }

    private func extractHomepageFromPlist(_ info: [String: Any]) -> String? {
        for key in ["Homepage", "VendorURL", "SUHomepageURL", "NSHumanReadableCopyright", "CFBundleGetInfoString"] {
            let raw = plistString(info, key)
            guard !raw.isEmpty else { continue }
            if let range = raw.range(of: "https?://[^\\s\"'>)\\]]+", options: .regularExpression) {
                let candidate = String(raw[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;"))
                if URL(string: candidate)?.host != nil {
                    return candidate
                }
            }
        }
        return nil
    }

    private func extractCaskArtifactTargets(_ art: [String: Any]) -> [String] {
        var targets: [String] = []
        for kind in ["app", "suite"] {
            if let arr = art[kind] as? [Any] {
                for item in arr {
                    if let s = item as? String {
                        targets.append(s)
                    } else if let d = item as? [String: Any], let target = d["target"] as? String {
                        targets.append(target)
                    }
                }
            }
        }
        return targets
    }

    private func checkCaskCompatibility(_ cask: [String: Any], variation: [String: Any]?, rawUrl: String) -> (ok: Bool, supportsIntel: Bool, supportsArm: Bool) {
        let dep = (variation?["depends_on"] as? [String: Any]) ?? (cask["depends_on"] as? [String: Any])
        if let mac = dep?["macos"] as? [String: Any] {
            if let gte = mac[">="] as? [String], let req = gte.first, DepItemCompare.compare(currentOSVersion, req) < 0 {
                return (false, false, false)
            }
            if let gt = mac[">"] as? [String], let req = gt.first, DepItemCompare.compare(currentOSVersion, req) <= 0 {
                return (false, false, false)
            }
            if let lte = mac["<="] as? [String], let req = lte.first, DepItemCompare.compare(currentOSVersion, req) > 0 {
                return (false, false, false)
            }
            if let eq = mac["=="] as? [String], !eq.isEmpty {
                let currentMajor = String(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
                let matched = eq.contains { $0 == currentMajor || DepItemCompare.compare(currentOSVersion, $0) == 0 }
                if !matched {
                    return (false, false, false)
                }
            }
        }

        var supportsIntel = true
        var supportsArm = true
        if let archList = dep?["arch"] as? [[String: Any]], !archList.isEmpty {
            let types = archList.compactMap { ($0["type"] as? String)?.lowercased() }
            if !types.isEmpty {
                supportsIntel = types.contains("intel")
                supportsArm = types.contains("arm")
            }
        }

        let tags = SparkleParserDelegate.classifyArchKeywords(url: rawUrl)
        let isExplicitUni = tags.hasUniversal || (tags.hasArm && tags.hasIntel)
        if tags.hasArm && !isExplicitUni && !tags.hasIntel {
            supportsIntel = false
        } else if tags.hasIntel && !isExplicitUni && !tags.hasArm {
            supportsArm = false
        }

        #if arch(x86_64)
        if !supportsIntel {
            return (false, false, supportsArm)
        }
        #endif
        return (true, supportsIntel, supportsArm)
    }

    private func fetchVendorCatalog(forceRefresh: Bool = false) -> (stable: [String: VendorCatalogEntry], prerelease: [String: VendorCatalogEntry]) {
        if !forceRefresh, let fetchedAt = cachedVendorCatalogAt, Date().timeIntervalSince(fetchedAt) < 600, !cachedStableCatalog.isEmpty {
            return (cachedStableCatalog, cachedPrereleaseCatalog)
        }
        guard let url = URL(string: "https://formulae.brew.sh/api/cask.json") else { return ([:], [:]) }
        var stableMap: [String: VendorCatalogEntry] = [:]
        var preMap: [String: VendorCatalogEntry] = [:]
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        req.setValue("Xguard/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data = data,
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return
            }
            let varKey = self.macosVariationKey()
            let baseVarKey = self.macosBaseVariationKey()
            for c in arr {
                if (c["deprecated"] as? Bool) == true || (c["disabled"] as? Bool) == true { continue }
                let token = (c["token"] as? String) ?? ""
                let tokenLower = token.lowercased()

                let variations = c["variations"] as? [String: [String: Any]]
                let v = variations?[varKey] ?? (baseVarKey != varKey ? variations?[baseVarKey] : nil)
                let rawUrl = (v?["url"] as? String) ?? (c["url"] as? String) ?? ""
                let compat = self.checkCaskCompatibility(c, variation: v, rawUrl: rawUrl)
                if !compat.ok { continue }

                let rawVer = (v?["version"] as? String) ?? (c["version"] as? String) ?? ""
                let split = DepItemCompare.splitVersion(rawVer)
                let cleanVer = DepItemCompare.isPlaceholder(split.core) ? "" : split.core
                let bShort = (v?["bundle_short_version"] as? String) ?? (c["bundle_short_version"] as? String)
                let bVer = (v?["bundle_version"] as? String) ?? (c["bundle_version"] as? String)

                // Treat ALL @-channel/legacy tokens (e.g. @pretest, @beta, @rc, @lts, @1..@26), prerelease suffixes, and prerelease versions as non-stable
                let isPre = tokenLower.contains("@")
                    || tokenLower.hasSuffix("-beta")
                    || tokenLower.hasSuffix("-alpha")
                    || tokenLower.hasSuffix("-rc")
                    || tokenLower.hasSuffix("-pre")
                    || tokenLower.hasSuffix("-pretest")
                    || tokenLower.hasSuffix("-preview")
                    || tokenLower.hasSuffix("-nightly")
                    || tokenLower.hasSuffix("-dev")
                    || tokenLower.hasSuffix("-canary")
                    || tokenLower.hasSuffix("-snapshot")
                    || tokenLower.hasSuffix("-insider")
                    || tokenLower.hasSuffix("-insiders")
                    || DepItemCompare.isPrereleaseVersion(rawVer)

                let rawSha = (v?["sha256"] as? String) ?? (c["sha256"] as? String)
                let sha = (rawSha?.count == 64) ? rawSha : nil
                let homepage = c["homepage"] as? String
                let dlUrl: String? = (rawUrl.hasPrefix("https://") && !rawUrl.lowercased().hasSuffix(".pkg")) ? rawUrl : nil
                if cleanVer.isEmpty && homepage == nil { continue }

                let entry = VendorCatalogEntry(
                    version: cleanVer,
                    build: split.build,
                    bundleShortVersion: bShort,
                    bundleVersion: bVer,
                    downloadUrl: dlUrl,
                    homepage: homepage,
                    sha256: sha,
                    supportsIntel: compat.supportsIntel,
                    supportsArm: compat.supportsArm
                )
                var exactAppKeys: [String] = []
                var appBaseNorms: [String] = []
                if let artifacts = c["artifacts"] as? [[String: Any]] {
                    for art in artifacts {
                        for appFile in self.extractCaskArtifactTargets(art) {
                            let base = URL(fileURLWithPath: appFile).lastPathComponent.lowercased()
                            if base.hasSuffix(".app") {
                                exactAppKeys.append("app:" + base)
                                let nk = self.normalizeAppKey(base)
                                if !nk.isEmpty { appBaseNorms.append(nk) }
                            }
                        }
                    }
                }
                var secondaryKeys: [String] = []
                for nk in appBaseNorms {
                    secondaryKeys.append("norm:" + nk)
                }
                if let names = c["name"] as? [String] {
                    for n in names {
                        secondaryKeys.append("name:" + n.lowercased())
                        let nk = self.normalizeAppKey(n)
                        if !nk.isEmpty && (appBaseNorms.isEmpty || appBaseNorms.contains(nk)) {
                            secondaryKeys.append("norm:" + nk)
                        }
                    }
                }
                if !tokenLower.isEmpty {
                    secondaryKeys.append("token:" + tokenLower)
                    let nk = self.normalizeAppKey(tokenLower)
                    if !nk.isEmpty && (appBaseNorms.isEmpty || appBaseNorms.contains(nk)) {
                        secondaryKeys.append("norm:" + nk)
                    }
                }
                let preferToken = !appBaseNorms.isEmpty && appBaseNorms.contains(self.normalizeAppKey(tokenLower))
                for key in exactAppKeys + secondaryKeys {
                    if isPre {
                        if preMap[key] == nil || preferToken { preMap[key] = entry }
                    } else {
                        if stableMap[key] == nil || preferToken { stableMap[key] = entry }
                    }
                }
            }
        }.resume()
        _ = sem.wait(timeout: .now() + 16)
        if !stableMap.isEmpty {
            cachedStableCatalog = stableMap
            cachedPrereleaseCatalog = preMap
            cachedVendorCatalogAt = Date()
        }
        return (stableMap, preMap)
    }

    private func checkSparkleFeed(_ feedUrlString: String, allowPrerelease: Bool = false, requireArm64IfAvailable: Bool = false) -> (version: String, build: String?, downloadUrl: String)? {
        guard let url = URL(string: feedUrlString), url.scheme == "https" else { return nil }
        var result: (String, String?, String)?
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 9)
        req.setValue("Xguard/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data = data else { return }
            let delegate = SparkleParserDelegate(
                currentOSVersion: self.currentOSVersion,
                allowPrerelease: allowPrerelease,
                requireArm64IfAvailable: requireArm64IfAvailable
            )
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            if parser.parse(), let ver = delegate.bestVersion, let dl = delegate.bestUrl {
                result = (ver, delegate.bestBuild, dl)
            }
        }.resume()
        _ = sem.wait(timeout: .now() + 10)
        return result
    }

    private func unregisterFromLaunchServices(_ appPath: String) {
        if FileManager.default.fileExists(atPath: lsRegisterPath) {
            _ = runShell(shellEscape(lsRegisterPath) + " -u " + shellEscape(appPath) + " >/dev/null 2>&1 || true")
        }
    }

    private func refreshLaunchServicesAndTouch(_ appPath: String) {
        _ = runShell("touch " + shellEscape(appPath) + " >/dev/null 2>&1 || true")
        if FileManager.default.fileExists(atPath: lsRegisterPath) {
            _ = runShell(shellEscape(lsRegisterPath) + " -f -R -trusted " + shellEscape(appPath) + " >/dev/null 2>&1 || true")
        }
    }

    private func hasMissingAppResources(appPath: String, info: [String: Any]) -> Bool {
        let fm = FileManager.default
        let resDir = appPath + "/Contents/Resources"
        let iconFile = plistString(info, "CFBundleIconFile")
        let iconName = plistString(info, "CFBundleIconName")
        let expectsIcon = !iconFile.isEmpty || !iconName.isEmpty
        guard expectsIcon else { return false }

        let resEntries = (try? fm.contentsOfDirectory(atPath: resDir)) ?? []
        let hasAssetsCar = fm.fileExists(atPath: resDir + "/Assets.car")
        let hasAnyIcns = resEntries.contains { $0.lowercased().hasSuffix(".icns") }
        if !hasAssetsCar && !hasAnyIcns {
            let sigDir = appPath + "/Contents/_CodeSignature"
            if fm.fileExists(atPath: sigDir) {
                let cs = runShell("codesign --verify " + shellEscape(appPath) + " >/dev/null 2>&1")
                if cs.status != 0 {
                    return true
                }
            }
            return resEntries.isEmpty
        }
        return false
    }

    private func readUInt32BE(_ d: Data, at offset: Int) -> UInt32 {
        (UInt32(d[offset]) << 24) | (UInt32(d[offset + 1]) << 16) | (UInt32(d[offset + 2]) << 8) | UInt32(d[offset + 3])
    }

    private func readUInt32LE(_ d: Data, at offset: Int) -> UInt32 {
        UInt32(d[offset]) | (UInt32(d[offset + 1]) << 8) | (UInt32(d[offset + 2]) << 16) | (UInt32(d[offset + 3]) << 24)
    }

    private func cpuName(for cpuType: UInt32) -> String? {
        switch cpuType {
        case 0x01000007: return "x86_64"
        case 0x0100000C, 0x0200000C: return "arm64"
        case 0x00000007: return "i386"
        default: return nil
        }
    }

    private func detectBinaryArchs(executablePath: String) -> Set<String> {
        let resolved = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().path
        guard let fh = FileHandle(forReadingAtPath: resolved) else { return [] }
        defer { try? fh.close() }
        let header = fh.readData(ofLength: 4096)
        if header.count >= 2 && header[0] == 0x23 && header[1] == 0x21 {
            // "#!" script launcher
            return ["x86_64", "arm64"]
        }
        guard header.count >= 8 else { return [] }
        let magicBE = readUInt32BE(header, at: 0)
        let magicLE = readUInt32LE(header, at: 0)
        var archs: Set<String> = []

        if magicBE == 0xCAFEBABE || magicBE == 0xCAFEBABF {
            let nfat = min(Int(readUInt32BE(header, at: 4)), 16)
            let stride = (magicBE == 0xCAFEBABF) ? 32 : 20
            for i in 0..<nfat {
                let off = 8 + i * stride
                guard off + 4 <= header.count else { break }
                if let name = cpuName(for: readUInt32BE(header, at: off)) {
                    archs.insert(name)
                }
            }
        } else if magicLE == 0xFEEDFACF || magicLE == 0xFEEDFACE {
            if let name = cpuName(for: readUInt32LE(header, at: 4)) {
                archs.insert(name)
            }
        } else if magicBE == 0xFEEDFACF || magicBE == 0xFEEDFACE {
            if let name = cpuName(for: readUInt32BE(header, at: 4)) {
                archs.insert(name)
            }
        }
        if archs.isEmpty {
            let res = runShell("lipo -archs " + shellEscape(resolved) + " 2>/dev/null")
            archs = Set(res.stdout.split(whereSeparator: { $0.isWhitespace }).map(String.init))
        }
        return archs
    }

    private func archDisplayLabel(for archs: Set<String>) -> String? {
        if archs.contains("arm64") && archs.contains("x86_64") { return "Universal" }
        if archs.contains("arm64") { return "Apple Silicon" }
        if archs.contains("x86_64") {
            #if arch(arm64)
            return "Intel (Rosetta)"
            #else
            return "Intel"
            #endif
        }
        return nil
    }

    private func discoverAppBundles() -> (validPaths: [String], lockedBroken: [String: String], archsByPath: [String: Set<String>], cleanedNotes: [String]) {
        let fm = FileManager.default
        let roots = ["/Applications", homePath("Applications")]
        let skipSubdirs: Set<String> = ["Trash", ".Trash", "Backups", "Previous Systems"]
        var validPaths: [String] = []
        var lockedBroken: [String: String] = [:]
        var archsByPath: [String: Set<String>] = [:]
        var seenResolved: Set<String> = []
        var cleanedNotes: [String] = []

        func handleGhostStub(path: String, reason: String) {
            do {
                try fm.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                unregisterFromLaunchServices(path)
                cleanedNotes.append("Trashed \(reason): \(URL(fileURLWithPath: path).lastPathComponent)")
            } catch {
                unregisterFromLaunchServices(path)
                lockedBroken[path] = "\(reason) — protected on disk; click Clean Up"
                cleanedNotes.append("Found locked \(reason) at \(path) (click Clean Up to remove with admin permission)")
            }
        }

        func inspectDir(_ dir: String, depth: Int) {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return }
            for entry in entries {
                if entry.hasPrefix(".") { continue }
                let fullPath = dir + "/" + entry
                if entry.hasSuffix(".app") {
                    // Check for dangling symlink (target deleted on disk)
                    if let attrs = try? fm.attributesOfItem(atPath: fullPath),
                       (attrs[.type] as? FileAttributeType) == .typeSymbolicLink,
                       !fm.fileExists(atPath: fullPath) {
                        handleGhostStub(path: fullPath, reason: "dangling app symlink")
                        continue
                    }

                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue else { continue }
                    let resolved = URL(fileURLWithPath: fullPath).resolvingSymlinksInPath().path
                    guard !seenResolved.contains(resolved) else { continue }

                    let contentsDir = fullPath + "/Contents"
                    let plistPath = fullPath + "/Contents/Info.plist"
                    let hasWrapper = fm.fileExists(atPath: fullPath + "/Wrapper") || fm.fileExists(atPath: fullPath + "/WrappedBundle")
                    let dirItems = (try? fm.contentsOfDirectory(atPath: fullPath)) ?? []

                    // Empty .app folder left behind by uninstaller or failed drag-to-trash
                    if dirItems.isEmpty || (!fm.fileExists(atPath: contentsDir) && !hasWrapper) {
                        handleGhostStub(path: fullPath, reason: "empty .app stub")
                        continue
                    }
                    if fm.fileExists(atPath: contentsDir) && !fm.fileExists(atPath: plistPath) {
                        handleGhostStub(path: fullPath, reason: "incomplete app stub (missing Info.plist)")
                        continue
                    }
                    if let info = readRawPlistDict(atPath: plistPath) {
                        let pkgType = (info["CFBundlePackageType"] as? String) ?? "APPL"
                        let execName = (info["CFBundleExecutable"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if pkgType == "APPL" {
                            if execName.isEmpty {
                                handleGhostStub(path: fullPath, reason: "missing CFBundleExecutable")
                                continue
                            }
                            let execPath = fullPath + "/Contents/MacOS/" + execName
                            if !fm.fileExists(atPath: execPath) {
                                handleGhostStub(path: fullPath, reason: "missing-binary app stub")
                                continue
                            }
                            if !fm.isExecutableFile(atPath: execPath) {
                                handleGhostStub(path: fullPath, reason: "non-executable stub binary")
                                continue
                            }
                            let resolvedExec = URL(fileURLWithPath: execPath).resolvingSymlinksInPath().path
                            if let execAttrs = try? fm.attributesOfItem(atPath: resolvedExec),
                               let execSize = execAttrs[.size] as? NSNumber,
                               execSize.int64Value < 100 {
                                handleGhostStub(path: fullPath, reason: "empty executable stub")
                                continue
                            }
                            let archs = detectBinaryArchs(executablePath: execPath)
                            if !archs.isEmpty {
                                archsByPath[fullPath] = archs
                                #if arch(x86_64)
                                if !archs.contains("x86_64") {
                                    seenResolved.insert(resolved)
                                    lockedBroken[fullPath] = "Apple Silicon (ARM64) build — incompatible with Intel Mac"
                                    validPaths.append(fullPath)
                                    continue
                                }
                                #endif
                            }
                            if hasMissingAppResources(appPath: fullPath, info: info) {
                                seenResolved.insert(resolved)
                                lockedBroken[fullPath] = "partial uninstall leftover (missing app resources/icons)"
                                validPaths.append(fullPath)
                                continue
                            }
                        }
                    } else if fm.fileExists(atPath: plistPath) {
                        handleGhostStub(path: fullPath, reason: "corrupt Info.plist stub")
                        continue
                    }
                    seenResolved.insert(resolved)
                    validPaths.append(fullPath)
                } else if depth < 2 && !skipSubdirs.contains(entry) {
                    var isSubDir: ObjCBool = false
                    if fm.fileExists(atPath: fullPath, isDirectory: &isSubDir), isSubDir.boolValue {
                        inspectDir(fullPath, depth: depth + 1)
                    }
                }
            }
        }

        for root in roots {
            inspectDir(root, depth: 0)
        }
        for lockedPath in lockedBroken.keys where !validPaths.contains(lockedPath) {
            validPaths.append(lockedPath)
        }
        return (validPaths, lockedBroken, archsByPath, cleanedNotes)
    }

    private func cleanupOrphanedCask(token: String) -> Bool {
        let res = runShell("brew uninstall --cask --force " + shellEscape(token))
        let fm = FileManager.default
        for prefix in ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"] {
            let caskDir = prefix + "/" + token
            if fm.fileExists(atPath: caskDir) {
                try? fm.trashItem(at: URL(fileURLWithPath: caskDir), resultingItemURL: nil)
            }
        }
        return res.status == 0
    }

    func revealInFinder(_ item: DepItem) {
        guard let appPath = item.appPath else { return }
        let url = URL(fileURLWithPath: appPath)
        if FileManager.default.fileExists(atPath: appPath) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    func trashApp(_ item: DepItem) {
        let fm = FileManager.default
        var removedFromDisk = false
        if let appPath = item.appPath, fm.fileExists(atPath: appPath) {
            do {
                try fm.trashItem(at: URL(fileURLWithPath: appPath), resultingItemURL: nil)
                unregisterFromLaunchServices(appPath)
                logOutput += "\n[Trash] Moved \(item.name) (\(appPath)) to Trash.\n"
                removedFromDisk = true
                statusMessage = "Moved \(item.name) to Trash."
            } catch {
                let res = replaceAppWithOsascriptTrash(name: item.name, targetAppPath: appPath)
                statusMessage = res.message
                if res.ok {
                    unregisterFromLaunchServices(appPath)
                    removedFromDisk = true
                }
            }
            if removedFromDisk && includeHomebrew, let appBase = Optional(URL(fileURLWithPath: appPath).lastPathComponent.lowercased()) {
                let brewCheck = runShell("command -v brew >/dev/null 2>&1 && brew info --json=v2 --installed || true")
                if let data = brewCheck.stdout.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let casks = json["casks"] as? [[String: Any]] {
                    for c in casks {
                        guard let token = c["token"] as? String,
                              let artifacts = c["artifacts"] as? [[String: Any]] else { continue }
                        let targets = artifacts.flatMap { extractCaskArtifactTargets($0) }
                            .map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() }
                        if targets.contains(appBase) {
                            _ = cleanupOrphanedCask(token: token)
                        }
                    }
                }
            }
            if removedFromDisk {
                items.removeAll { $0.id == item.id }
            }
        } else if item.manager == "Homebrew Cask" {
            _ = cleanupOrphanedCask(token: item.name)
            items.removeAll { $0.id == item.id }
            statusMessage = "Removed orphaned Homebrew Cask \(item.name)."
        } else {
            items.removeAll { $0.id == item.id }
            statusMessage = "Removed missing entry \(item.name) from list."
        }
    }

    private func replaceAppWithOsascriptTrash(name: String, targetAppPath: String) -> (ok: Bool, message: String) {
        let shellCmd = "rm -rf " + shellEscape(targetAppPath)
        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"" + escapedForAppleScript + "\" with administrator privileges"
        let osaProc = Process()
        osaProc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osaProc.arguments = ["-e", appleScript]
        do {
            try osaProc.run()
            osaProc.waitUntilExit()
            return osaProc.terminationStatus == 0
                ? (true, "Deleted \(name) with admin permission.")
                : (false, "Admin authorization cancelled for removing \(name).")
        } catch {
            return (false, "Failed to delete \(name): \(error.localizedDescription)")
        }
    }

    func scanDependencies(forceRefresh: Bool = true) {
        guard !isScanning && !isUpdating else { return }
        isScanning = true
        if forceRefresh {
            clearAllCaches()
            statusMessage = "Cache cleared — scanning non-Apple apps & fresh update feeds..."
        } else {
            statusMessage = "Scanning non-Apple apps & vendor update feeds..."
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var found: [DepItem] = []
            var cleanupLogs: [String] = []
            let catalogSet = self.fetchVendorCatalog(forceRefresh: forceRefresh)

            // 1. Discover valid non-Apple .app bundles directly from disk (trashing broken stubs/symlinks & updating LaunchServices)
            let fm = FileManager.default
            let discovery = self.discoverAppBundles()
            cleanupLogs.append(contentsOf: discovery.cleanedNotes)
            let validAppPaths = discovery.validPaths
            let lockedBrokenMap = discovery.lockedBroken
            let archsByPath = discovery.archsByPath
            let validAppBaseNames = Set(validAppPaths.filter { lockedBrokenMap[$0] == nil }.map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() })

            // 2. Pre-inspect Homebrew receipts so we can both cross-check installed app versions and purge orphaned casks immediately
            var brewFormulae: [[String: Any]] = []
            var brewCasks: [[String: Any]] = []
            var brewInstalledByAppBase: [String: String] = [:]

            if self.includeHomebrew {
                let brewRes = self.runShell("command -v brew >/dev/null 2>&1 && brew info --json=v2 --installed || true")
                if let data = brewRes.stdout.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    brewFormulae = (json["formulae"] as? [[String: Any]]) ?? []
                    brewCasks = (json["casks"] as? [[String: Any]]) ?? []
                    for c in brewCasks {
                        guard let installedRaw = c["installed"] as? String,
                              !DepItemCompare.isPlaceholder(installedRaw),
                              let artifacts = c["artifacts"] as? [[String: Any]] else { continue }
                        let cleanInstalled = DepItemCompare.splitVersion(installedRaw).core
                        guard !cleanInstalled.isEmpty else { continue }
                        for art in artifacts {
                            for appFile in self.extractCaskArtifactTargets(art) {
                                let base = URL(fileURLWithPath: appFile).lastPathComponent.lowercased()
                                if base.hasSuffix(".app") {
                                    brewInstalledByAppBase[base] = cleanInstalled
                                }
                            }
                        }
                    }
                }
            }

            var masOutdatedMap: [String: (id: String, latest: String)] = [:]

            if self.includeMas {
                let masRes = self.runShell("command -v mas >/dev/null 2>&1 && mas outdated || true")
                for rawLine in masRes.stdout.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespaces)
                    if line.isEmpty { continue }
                    let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
                    if parts.count == 2, let openParen = parts[1].lastIndex(of: "(") {
                        let appId = String(parts[0])
                        let name = String(parts[1][..<openParen]).trimmingCharacters(in: .whitespaces).lowercased()
                        let verSlice = String(parts[1][parts[1].index(after: openParen)...]).replacingOccurrences(of: ")", with: "")
                        let lat = verSlice.components(separatedBy: "->").last?.trimmingCharacters(in: .whitespaces) ?? "latest"
                        masOutdatedMap[name] = (appId, lat)
                    }
                }
            }

            let group = DispatchGroup()
            let lock = NSLock()

            for appPath in validAppPaths {
                guard fm.fileExists(atPath: appPath) else { continue }
                let entry = URL(fileURLWithPath: appPath).lastPathComponent
                let brokenIssue = lockedBrokenMap[appPath]
                let appArchs = archsByPath[appPath] ?? []
                let archTag = self.archDisplayLabel(for: appArchs)
                let plistPath = appPath + "/Contents/Info.plist"
                let info = self.readRawPlistDict(atPath: plistPath)
                if info == nil && brokenIssue == nil {
                    continue
                }
                let bundleId = (info?["CFBundleIdentifier"] as? String) ?? entry.lowercased()
                if bundleId.isEmpty || bundleId.hasPrefix("com.apple.") || bundleId == "com.sequoia.depguard" {
                    continue
                }
                let appName = info.flatMap { dict in
                    [self.plistString(dict, "CFBundleDisplayName"), self.plistString(dict, "CFBundleName")].first(where: { !$0.isEmpty })
                } ?? String(entry.dropLast(4))

                if let brokenIssue = brokenIssue {
                    found.append(DepItem(
                        id: "ghost:\(bundleId):\(appPath)",
                        name: appName,
                        manager: "Broken / Ghost Leftover",
                        installedVersion: "Stub",
                        installedBuild: nil,
                        latestVersion: "Stub",
                        latestBuild: nil,
                        isOutdated: false,
                        isPinned: false,
                        appPath: appPath,
                        feedUrl: nil,
                        downloadUrl: nil,
                        homepageUrl: nil,
                        expectedSha256: nil,
                        masId: nil,
                        brokenReason: brokenIssue,
                        archLabel: archTag
                    ))
                    continue
                }
                guard let info = info else { continue }

                let brewHint = brewInstalledByAppBase[entry.lowercased()]
                let verInfo = self.extractInstalledVersionInfo(appPath: appPath, info: info, brewInstalledHint: brewHint)
                let installedVer = verInfo.version
                let installedBuild = verInfo.build
                let plistFeed = self.plistString(info, "SUFeedURL")
                let feedUrl = plistFeed.isEmpty ? nil : plistFeed
                let plistHome = self.extractHomepageFromPlist(info)
                let isMas = fm.fileExists(atPath: appPath + "/Contents/_MASReceipt/receipt")

                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    var latestVer = installedVer
                    var latestBuild = installedBuild
                    var dlUrl: String? = nil
                    var homeUrl: String? = nil
                    var sha256Hex: String? = nil
                    var outdated = false
                    var managerLabel = "Standalone App"
                    var masId: String? = nil

                    let nameLower = appName.lowercased()
                    let wantsPre = nameLower.contains("beta")
                        || nameLower.contains("nightly")
                        || nameLower.contains("canary")
                        || nameLower.contains("insiders")
                        || nameLower.contains("alpha")
                        || DepItemCompare.isPrereleaseVersion(installedVer)
                    let lookupDict = wantsPre ? catalogSet.prerelease : catalogSet.stable
                    let fallbackDict = wantsPre ? catalogSet.stable : nil

                    let findInDict = { (d: [String: VendorCatalogEntry]) -> VendorCatalogEntry? in
                        d["app:" + entry.lowercased()]
                            ?? d["name:" + nameLower]
                            ?? d["token:" + nameLower.replacingOccurrences(of: " ", with: "-")]
                            ?? d["norm:" + self.normalizeAppKey(entry)]
                            ?? d["norm:" + self.normalizeAppKey(appName)]
                    }
                    let catalogMatch = findInDict(lookupDict) ?? fallbackDict.flatMap { findInDict($0) }
                    homeUrl = catalogMatch?.homepage ?? plistHome
                    if homeUrl == nil, let feed = feedUrl, let u = URL(string: feed), let host = u.host {
                        homeUrl = "https://" + host
                    }

                    let installedHasArm64 = appArchs.contains("arm64")

                    if let feed = feedUrl, feed.hasPrefix("https://") {
                        managerLabel = "Sparkle Appcast"
                        if let sparkle = self.checkSparkleFeed(feed, allowPrerelease: wantsPre, requireArm64IfAvailable: installedHasArm64) {
                            latestVer = sparkle.version
                            latestBuild = sparkle.build
                            dlUrl = sparkle.downloadUrl
                            outdated = DepItemCompare.isNewer(
                                latest: sparkle.version,
                                latestBuild: sparkle.build,
                                thanInstalled: installedVer,
                                installedBuild: installedBuild,
                                sourceIsCask: false,
                                allowPrerelease: wantsPre
                            )
                        }
                    } else if isMas {
                        managerLabel = "Mac App Store"
                        if let masInfo = masOutdatedMap[nameLower] {
                            latestVer = masInfo.latest
                            masId = masInfo.id
                            outdated = true
                        }
                    } else if let cat = catalogMatch {
                        managerLabel = "Vendor Website"
                        #if arch(arm64)
                        let caskArchAllowed = !installedHasArm64 || cat.supportsArm
                        #else
                        let caskArchAllowed = cat.supportsIntel
                        #endif
                        if caskArchAllowed && !DepItemCompare.isPlaceholder(cat.version) {
                            latestVer = cat.version
                            latestBuild = cat.build
                            dlUrl = cat.downloadUrl
                            sha256Hex = cat.sha256
                            var matchesBundleMeta = false
                            if let bs = cat.bundleShortVersion, !DepItemCompare.isPlaceholder(bs),
                               DepItemCompare.compare(bs, installedVer) == 0 {
                                matchesBundleMeta = true
                            }
                            if let bv = cat.bundleVersion, let ib = installedBuild,
                               DepItemCompare.compatibleBuilds(bv, ib, core: DepItemCompare.splitVersion(installedVer).core),
                               DepItemCompare.compare(bv, ib) == 0 {
                                matchesBundleMeta = true
                            }
                            if matchesBundleMeta {
                                outdated = false
                            } else {
                                outdated = DepItemCompare.isNewer(
                                    latest: cat.version,
                                    latestBuild: cat.build,
                                    thanInstalled: installedVer,
                                    installedBuild: installedBuild,
                                    sourceIsCask: true,
                                    allowPrerelease: wantsPre
                                )
                            }
                        } else if caskArchAllowed, let dl = cat.downloadUrl {
                            dlUrl = dl
                        }
                    } else {
                        managerLabel = "Built-in / Vendor Updater"
                    }

                    if homeUrl == nil {
                        if let dl = dlUrl {
                            homeUrl = dl
                        } else {
                            let encoded = appName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? appName
                            homeUrl = "https://www.google.com/search?q=" + encoded + "+macOS+official+website"
                        }
                    }

                    let pinnedSet = self.loadPinnedSet()
                    let item = DepItem(
                        id: "app:\(bundleId):\(appPath)",
                        name: appName,
                        manager: managerLabel,
                        installedVersion: installedVer,
                        installedBuild: installedBuild,
                        latestVersion: latestVer,
                        latestBuild: latestBuild,
                        isOutdated: outdated,
                        isPinned: pinnedSet.contains(nameLower),
                        appPath: appPath,
                        feedUrl: feedUrl,
                        downloadUrl: dlUrl,
                        homepageUrl: homeUrl,
                        expectedSha256: sha256Hex,
                        masId: masId,
                        brokenReason: nil,
                        archLabel: archTag
                    )
                    lock.lock()
                    found.append(item)
                    lock.unlock()
                    group.leave()
                }
            }
            group.wait()

            // 3. Process Homebrew formulae & clean orphaned Casks whose .app/.suite was deleted from disk
            for f in brewFormulae {
                guard let name = f["name"] as? String else { continue }
                let installedList = f["installed"] as? [[String: Any]]
                let installed = (installedList?.first?["version"] as? String) ?? "installed"
                let latest = (f["versions"] as? [String: Any])?["stable"] as? String ?? installed
                let outdated = f["outdated"] as? Bool ?? false
                let pinned = f["pinned"] as? Bool ?? false
                found.append(DepItem(
                    id: "brew-formula:\(name)",
                    name: name,
                    manager: "Homebrew Formula",
                    installedVersion: installed,
                    installedBuild: nil,
                    latestVersion: latest,
                    latestBuild: nil,
                    isOutdated: outdated,
                    isPinned: pinned,
                    appPath: nil,
                    feedUrl: nil,
                    downloadUrl: nil,
                    homepageUrl: f["homepage"] as? String,
                    expectedSha256: nil,
                    masId: nil,
                    brokenReason: nil,
                    archLabel: nil
                ))
            }

            for c in brewCasks {
                guard let token = c["token"] as? String else { continue }
                var caskAppBases: [String] = []
                if let artifacts = c["artifacts"] as? [[String: Any]] {
                    for art in artifacts {
                        for appFile in self.extractCaskArtifactTargets(art) {
                            let base = URL(fileURLWithPath: appFile).lastPathComponent.lowercased()
                            if base.hasSuffix(".app") {
                                caskAppBases.append(base)
                            }
                        }
                    }
                }
                if !caskAppBases.isEmpty {
                    let anyPresentOnDisk = caskAppBases.contains { validAppBaseNames.contains($0) }
                    if !anyPresentOnDisk {
                        _ = self.cleanupOrphanedCask(token: token)
                        cleanupLogs.append("Removed orphaned Homebrew Cask '\(token)' from hard drive (deleted app: \(caskAppBases.joined(separator: ", ")))")
                        continue
                    }
                    // Skip duplicate Homebrew Cask row since live .app bundle was already scanned directly from disk
                    continue
                }

                let installed = c["installed"] as? String ?? "installed"
                let latest = (c["version"] as? String)?.components(separatedBy: ",").first ?? installed
                let outdated = c["outdated"] as? Bool ?? false
                found.append(DepItem(
                    id: "brew-cask:\(token)",
                    name: token,
                    manager: "Homebrew Cask",
                    installedVersion: installed,
                    installedBuild: nil,
                    latestVersion: latest,
                    latestBuild: nil,
                    isOutdated: outdated,
                    isPinned: false,
                    appPath: nil,
                    feedUrl: nil,
                    downloadUrl: nil,
                    homepageUrl: c["homepage"] as? String,
                    expectedSha256: nil,
                    masId: nil,
                    brokenReason: nil,
                    archLabel: nil
                ))
            }

            found.sort {
                let b0 = $0.brokenReason != nil
                let b1 = $1.brokenReason != nil
                if b0 != b1 { return b0 && !b1 }
                if $0.isOutdated != $1.isOutdated { return $0.isOutdated && !$1.isOutdated }
                return $0.name.lowercased() < $1.name.lowercased()
            }

            let outdatedTotal = found.filter { $0.isOutdated && !$0.isPinned }.count

            DispatchQueue.main.async {
                self.items = found
                self.isScanning = false
                if !cleanupLogs.isEmpty {
                    self.logOutput += "\n[Cleanup]\n" + cleanupLogs.map { "• " + $0 }.joined(separator: "\n") + "\n"
                }
                if found.isEmpty {
                    self.statusMessage = "No non-Apple apps found in /Applications."
                } else if !cleanupLogs.isEmpty {
                    self.statusMessage = "\(found.count) apps scanned · Cleaned \(cleanupLogs.count) ghost/missing app(s)."
                } else if outdatedTotal == 0 {
                    self.statusMessage = "\(found.count) non-Apple apps scanned (cache refreshed) — all verified feeds up to date."
                } else {
                    self.statusMessage = "\(outdatedTotal) of \(found.count) non-Apple apps have updates ready."
                }
                if self.pendingAutoRescan {
                    self.pendingAutoRescan = false
                    self.scheduleAutoRescan()
                }
            }
        }
    }

    func openWebsite(_ item: DepItem) {
        if let target = item.homepageUrl ?? item.downloadUrl, let url = URL(string: target) {
            NSWorkspace.shared.open(url)
            statusMessage = "Opened official website for \(item.name)."
        }
    }

    func openApp(_ item: DepItem) {
        guard let appPath = item.appPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: appPath))
        statusMessage = "Opened \(item.name)."
    }

    func openDownload(_ item: DepItem) {
        if let target = item.downloadUrl ?? item.homepageUrl, let url = URL(string: target) {
            NSWorkspace.shared.open(url)
            statusMessage = "Opened direct download link for \(item.name) in your browser."
        }
    }

    func canAutoUpdate(_ item: DepItem) -> Bool {
        if item.isPinned { return false }
        let hasUpdater = item.downloadUrl != nil
            || item.manager == "Mac App Store"
            || item.manager == "Homebrew Formula"
            || item.manager == "Homebrew Cask"
        guard hasUpdater else { return false }
        return item.isOutdated
    }

    private func refreshUpdatedItem(id: String, targetAppPath: String?) {
        var newVer: String? = nil
        var newBuild: String? = nil
        if let appPath = targetAppPath {
            refreshLaunchServicesAndTouch(appPath)
            let plistPath = appPath + "/Contents/Info.plist"
            if let info = readRawPlistDict(atPath: plistPath) {
                let infoTuple = extractInstalledVersionInfo(appPath: appPath, info: info)
                newVer = infoTuple.version
                newBuild = infoTuple.build
            }
        }
        items = items.map { entry in
            guard entry.id == id else { return entry }
            let installed = newVer ?? entry.latestVersion
            let installedBld = newBuild ?? entry.latestBuild
            let stillOutdated = DepItemCompare.isNewer(
                latest: entry.latestVersion,
                latestBuild: entry.latestBuild,
                thanInstalled: installed,
                installedBuild: installedBld,
                sourceIsCask: entry.manager == "Vendor Website"
            )
            return DepItem(
                id: entry.id,
                name: entry.name,
                manager: entry.manager,
                installedVersion: installed,
                installedBuild: installedBld,
                latestVersion: entry.latestVersion,
                latestBuild: entry.latestBuild,
                isOutdated: stillOutdated,
                isPinned: entry.isPinned,
                appPath: entry.appPath,
                feedUrl: entry.feedUrl,
                downloadUrl: entry.downloadUrl,
                homepageUrl: entry.homepageUrl,
                expectedSha256: entry.expectedSha256,
                masId: entry.masId,
                brokenReason: entry.brokenReason,
                archLabel: entry.archLabel
            )
        }
    }

    func updateSingle(_ item: DepItem) {
        guard !isUpdating else { return }
        guard canAutoUpdate(item) else {
            statusMessage = "No automated update package for \(item.name) — use Official Website or Open."
            return
        }

        isUpdating = true
        updatingId = item.id
        failedIds.remove(item.id)
        statusMessage = "Updating only \(item.name)..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            if let dl = item.downloadUrl, let targetPath = item.appPath {
                let res = self.installSparkleUpdate(name: item.name, targetAppPath: targetPath, downloadUrl: dl, expectedSha256: item.expectedSha256)
                DispatchQueue.main.async {
                    self.logOutput += "\n[\(item.manager)] \(item.name): \(res.message)\n"
                    if res.ok {
                        self.refreshUpdatedItem(id: item.id, targetAppPath: targetPath)
                    } else {
                        self.failedIds.insert(item.id)
                    }
                    self.isUpdating = false
                    self.updatingId = nil
                    self.statusMessage = res.message
                }
                return
            }

            let cmd: String
            switch item.manager {
            case "Mac App Store":
                cmd = item.masId.map { "mas upgrade \($0)" } ?? "open macappstore://showUpdatesPage"
            case "Homebrew Formula":
                cmd = "brew upgrade " + self.shellEscape(item.name)
            case "Homebrew Cask":
                cmd = "brew upgrade --cask " + self.shellEscape(item.name)
            default:
                cmd = "echo No CLI updater available"
            }

            let res = self.runShell(cmd)
            let combined = [res.stdout, res.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
            DispatchQueue.main.async {
                self.logOutput += "\n$ \(cmd)\n\(combined)\n"
                if res.status == 0 {
                    self.refreshUpdatedItem(id: item.id, targetAppPath: item.appPath)
                    self.statusMessage = "Updated \(item.name)."
                } else {
                    self.failedIds.insert(item.id)
                    self.statusMessage = "Update notice for \(item.name) — try Official Website or Open."
                }
                self.isUpdating = false
                self.updatingId = nil
            }
        }
    }

    private func replaceAppWithOsascript(name: String, newAppPath: String, targetAppPath: String) -> (ok: Bool, message: String) {
        let fm = FileManager.default
        let bundleName = URL(fileURLWithPath: targetAppPath).lastPathComponent
        let backupDir = homePath(".config/sequoiaguard/backups")
        try? fm.createDirectory(atPath: backupDir, withIntermediateDirectories: true)
        let backupPath = backupDir + "/" + bundleName + "." + String(Int(Date().timeIntervalSince1970))
        let shellCmd = "mv " + shellEscape(targetAppPath) + " " + shellEscape(backupPath) + " && ditto " + shellEscape(newAppPath) + " " + shellEscape(targetAppPath)
        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"" + escapedForAppleScript + "\" with administrator privileges"
        let osaProc = Process()
        osaProc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osaProc.arguments = ["-e", appleScript]
        do {
            try osaProc.run()
            osaProc.waitUntilExit()
            return osaProc.terminationStatus == 0
                ? (true, "Updated \(name) with osascript admin permission (previous version backed up).")
                : (false, "Admin authorization cancelled or failed for \(name).")
        } catch {
            return (false, "Admin authorization failed for \(name): \(error.localizedDescription)")
        }
    }

    private func installSparkleUpdate(name: String, targetAppPath: String, downloadUrl: String, expectedSha256: String? = nil) -> (ok: Bool, message: String) {
        let oldTeam = teamIdentifier(at: targetAppPath)
        guard !oldTeam.isEmpty else {
            return (false, "Skipped \(name): could not read Apple Team ID signature.")
        }
        guard let url = URL(string: downloadUrl), url.scheme == "https" else {
            return (false, "Invalid download URL for \(name).")
        }

        let tmpDir = NSTemporaryDirectory() + "sg-upd-" + UUID().uuidString
        let fm = FileManager.default
        try? fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: tmpDir) }

        let archivePath = tmpDir + "/update.bin"
        let dlRes = runShell("curl -fsSL -A 'Xguard/1.0' " + shellEscape(downloadUrl) + " -o " + shellEscape(archivePath))
        guard dlRes.status == 0 else {
            return (false, "Download failed for \(name).")
        }

        if let expected = expectedSha256?.lowercased(), expected.count == 64 {
            let shaRes = runShell("shasum -a 256 " + shellEscape(archivePath) + " | awk '{print $1}'")
            let actual = shaRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard actual == expected else {
                return (false, "Rejected \(name): SHA-256 checksum mismatch.")
            }
        }

        let extractDir = tmpDir + "/extracted"
        try? fm.createDirectory(atPath: extractDir, withIntermediateDirectories: true)
        var mountedDmg = false
        defer {
            if mountedDmg {
                _ = runShell("hdiutil detach " + shellEscape(extractDir) + " -quiet")
            }
        }

        let fileType = runShell("file -b " + shellEscape(archivePath)).stdout.lowercased()
        if fileType.contains("zip") || downloadUrl.lowercased().hasSuffix(".zip") {
            let unz = runShell("ditto -xk " + shellEscape(archivePath) + " " + shellEscape(extractDir))
            guard unz.status == 0 else { return (false, "Failed extracting \(name) zip.") }
        } else {
            let dmgPath = tmpDir + "/update.dmg"
            try? fm.moveItem(atPath: archivePath, toPath: dmgPath)
            let mnt = runShell("hdiutil attach -nobrowse -quiet -mountpoint " + shellEscape(extractDir) + " " + shellEscape(dmgPath))
            if mnt.status == 0 {
                mountedDmg = true
            } else {
                let unz = runShell("ditto -xk " + shellEscape(dmgPath) + " " + shellEscape(extractDir))
                guard unz.status == 0 else { return (false, "Failed opening \(name) installer archive.") }
            }
        }

        let bundleName = URL(fileURLWithPath: targetAppPath).lastPathComponent
        let candidate = extractDir + "/" + bundleName
        let newAppPath: String
        if fm.fileExists(atPath: candidate) {
            newAppPath = candidate
        } else if let firstApp = (try? fm.contentsOfDirectory(atPath: extractDir))?.first(where: { $0.hasSuffix(".app") }) {
            newAppPath = extractDir + "/" + firstApp
        } else {
            return (false, "No .app bundle found inside \(name) archive.")
        }

        let newInfoPath = newAppPath + "/Contents/Info.plist"
        if let newPlistData = fm.contents(atPath: newInfoPath),
           let newInfo = try? PropertyListSerialization.propertyList(from: newPlistData, format: nil) as? [String: Any] {
            if let minSys = newInfo["LSMinimumSystemVersion"] as? String, !minSys.isEmpty,
               DepItemCompare.compare(currentOSVersion, minSys) < 0 {
                return (false, "Skipped \(name): update requires macOS \(minSys) (you run \(currentOSVersion)).")
            }
            if let execName = newInfo["CFBundleExecutable"] as? String {
                let execPath = newAppPath + "/Contents/MacOS/" + execName
                let newArchs = detectBinaryArchs(executablePath: execPath)
                #if arch(x86_64)
                if !newArchs.isEmpty && !newArchs.contains("x86_64") {
                    return (false, "Skipped \(name): update is Apple Silicon (arm64) only and cannot run on Intel x86_64.")
                }
                #elseif arch(arm64)
                let oldInfo = readRawPlistDict(atPath: targetAppPath + "/Contents/Info.plist")
                let oldExecName = (oldInfo?["CFBundleExecutable"] as? String) ?? execName
                let oldArchs = detectBinaryArchs(executablePath: targetAppPath + "/Contents/MacOS/" + oldExecName)
                if !newArchs.isEmpty && oldArchs.contains("arm64") && !newArchs.contains("arm64") {
                    return (false, "Skipped \(name): update lacks native Apple Silicon (arm64) support.")
                }
                #endif
            }
        }

        let verifyRes = runShell("codesign --verify --deep --strict " + shellEscape(newAppPath))
        guard verifyRes.status == 0 else {
            return (false, "Rejected \(name): code signature verification failed.")
        }
        let newTeam = teamIdentifier(at: newAppPath)
        guard newTeam == oldTeam else {
            return (false, "Rejected \(name): Apple Team ID mismatch (\(newTeam) != \(oldTeam)).")
        }

        if fm.isWritableFile(atPath: targetAppPath) {
            do {
                try fm.trashItem(at: URL(fileURLWithPath: targetAppPath), resultingItemURL: nil)
                let cpRes = runShell("ditto " + shellEscape(newAppPath) + " " + shellEscape(targetAppPath))
                if cpRes.status == 0 {
                    refreshLaunchServicesAndTouch(targetAppPath)
                    return (true, "Updated \(name) cleanly (previous app saved in Trash).")
                }
            } catch {
                // Fall back to osascript administrator privileges below
            }
        }
        let adminRes = replaceAppWithOsascript(name: name, newAppPath: newAppPath, targetAppPath: targetAppPath)
        if adminRes.ok {
            refreshLaunchServicesAndTouch(targetAppPath)
        }
        return adminRes
    }

    func updateAll() {
        guard !isUpdating else { return }
        isUpdating = true
        statusMessage = "Updating all ready non-Apple apps..."

        let targets = items.filter {
            $0.isOutdated && !$0.isPinned && ($0.manager == "Sparkle Appcast" || $0.manager == "Vendor Website" || $0.manager == "Mac App Store")
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var okCount = 0
            for item in targets {
                if (item.manager == "Sparkle Appcast" || item.manager == "Vendor Website"),
                   let dl = item.downloadUrl, let path = item.appPath {
                    let res = self.installSparkleUpdate(name: item.name, targetAppPath: path, downloadUrl: dl, expectedSha256: item.expectedSha256)
                    if res.ok { okCount += 1 }
                    DispatchQueue.main.async {
                        self.logOutput += "\n[\(item.manager)] \(res.message)"
                    }
                } else if item.manager == "Mac App Store", let masId = item.masId {
                    let res = self.runShell("mas upgrade \(masId)")
                    if res.status == 0 { okCount += 1 }
                    DispatchQueue.main.async {
                        self.logOutput += "\n[App Store] \(item.name): exit \(res.status)"
                    }
                }
            }

            if self.includeHomebrew || self.includeMas {
                for dep in self.items where (dep.manager == "Homebrew Formula" || dep.manager == "Homebrew Cask") && dep.isOutdated && !dep.isPinned {
                    let cmd = dep.manager == "Homebrew Cask" ? "brew upgrade --cask '\(dep.name)'" : "brew upgrade '\(dep.name)'"
                    let res = self.runShell(cmd)
                    if res.status == 0 { okCount += 1 }
                    DispatchQueue.main.async {
                        self.logOutput += "\n$ \(cmd)\n\(res.stdout)\n\(res.stderr)"
                    }
                }
            }

            DispatchQueue.main.async {
                self.isUpdating = false
                self.statusMessage = targets.isEmpty ? "No unpinned updates ready." : "Completed \(okCount)/\(targets.count) app updates."
                self.scanDependencies()
            }
        }
    }

    private let selfRepoStorageKey = "SequoiaGuardSelfUpdateRepo"
    private let defaultSelfUpdateRepo = "ranx-xerox/Xguard"
    private let keychainService = "com.sequoia.depguard.github"
    private let keychainAccount = "self-update-token"

    func currentSelfUpdateRepo() -> String {
        let saved = UserDefaults.standard.string(forKey: selfRepoStorageKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lower = saved.lowercased()
        if saved.isEmpty || ((lower == "ranx-xerox/sequoiaguard" || lower == "ranx-xerox/sequoiaupdate") && defaultSelfUpdateRepo.lowercased() != lower) {
            return defaultSelfUpdateRepo
        }
        return saved
    }

    func setSelfUpdateRepo(_ repo: String) {
        let cleaned = repo.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://github.com/", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        UserDefaults.standard.set(cleaned, forKey: selfRepoStorageKey)
    }

    func hasGitHubToken() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    func loadGitHubToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    @discardableResult
    func saveGitHubToken(_ rawToken: String) -> Bool {
        let token = rawToken
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(deleteQuery as CFDictionary)
        if token.isEmpty { return true }
        guard let data = token.data(using: .utf8) else { return false }
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecAttrLabel as String: "Xguard Private GitHub Token",
            kSecValueData as String: data
        ]
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    private func fetchJSONSync(
        urlString: String,
        method: String = "GET",
        body: Data? = nil,
        headers: [String: String] = [:],
        timeout: TimeInterval = 12
    ) -> (status: Int, data: Data?, error: String?) {
        guard let url = URL(string: urlString), url.scheme == "https" else { return (0, nil, "Invalid URL") }
        var status = 0
        var outData: Data? = nil
        var outError: String? = nil
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Xguard/1.0", forHTTPHeaderField: "User-Agent")
        for (field, val) in headers {
            req.setValue(val, forHTTPHeaderField: field)
        }
        if let body = body {
            req.httpBody = body
            if req.value(forHTTPHeaderField: "Content-Type") == nil {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            outData = data
            outError = err?.localizedDescription
        }.resume()
        let waited = sem.wait(timeout: .now() + timeout + 1)
        if waited == .timedOut && status == 0 && outError == nil {
            outError = "Request timed out"
        }
        return (status, outData, outError)
    }

    private func downloadReleaseArchive(urlString: String, to destinationPath: String, authToken: String?) -> (ok: Bool, error: String) {
        guard let url = URL(string: urlString), url.scheme == "https" else {
            return (false, "Invalid HTTPS release asset URL.")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        var args = ["-fsSL", "-A", "Xguard/1.0"]
        var stdinPipe: Pipe? = nil
        if let token = authToken, !token.isEmpty {
            args.append(contentsOf: ["-K", "-"])
            stdinPipe = Pipe()
            proc.standardInput = stdinPipe
        }
        args.append(contentsOf: ["-o", destinationPath, urlString])
        proc.arguments = args

        let errPipe = Pipe()
        proc.standardError = errPipe

        do {
            try proc.run()
            if let pipe = stdinPipe, let token = authToken {
                let safeTok = token
                    .replacingOccurrences(of: "\"", with: "")
                    .replacingOccurrences(of: "\n", with: "")
                    .replacingOccurrences(of: "\r", with: "")
                let cfg = "header = \"Authorization: Bearer \(safeTok)\"\nheader = \"Accept: application/octet-stream\"\nheader = \"X-GitHub-Api-Version: 2022-11-28\"\n"
                if let cfgData = cfg.data(using: .utf8) {
                    pipe.fileHandleForWriting.write(cfgData)
                }
                try? pipe.fileHandleForWriting.close()
            }
            proc.waitUntilExit()
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if proc.terminationStatus == 0 {
                return (true, "")
            }
            return (false, errText.isEmpty ? "curl exited with status \(proc.terminationStatus)" : errText)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func installSelfUpdate(downloadUrl: String, newVersion: String, usePrivateAuth: Bool, isPkg: Bool) {
        let currentAppPath = Bundle.main.bundlePath
        let expectedBundleId = Bundle.main.bundleIdentifier ?? "com.sequoia.depguard"
        let token = usePrivateAuth ? loadGitHubToken() : nil
        statusMessage = "Downloading Xguard v\(newVersion)..."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let tmpDir = NSTemporaryDirectory() + "xg-self-" + UUID().uuidString
            let fm = FileManager.default
            try? fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(atPath: tmpDir) }

            let archivePath = tmpDir + (isPkg ? "/update.pkg" : "/update.zip")
            let dlRes = self.downloadReleaseArchive(urlString: downloadUrl, to: archivePath, authToken: token)
            guard dlRes.ok else {
                DispatchQueue.main.async {
                    self.statusMessage = "Self-update download failed."
                    self.logOutput += "\n[Self-Update] Download failed: \(dlRes.error)\n"
                }
                return
            }

            let extractDir = tmpDir + "/extracted"
            try? fm.createDirectory(atPath: extractDir, withIntermediateDirectories: true)
            if isPkg {
                let exp = self.runShell("/usr/sbin/pkgutil --expand-full " + self.shellEscape(archivePath) + " " + self.shellEscape(extractDir))
                guard exp.status == 0 else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Could not expand Xguard.pkg update package."
                    }
                    return
                }
                let enumApps = (try? fm.subpathsOfDirectory(atPath: extractDir)) ?? []
                guard let relApp = enumApps.first(where: { $0.hasSuffix("/Payload/Applications/Xguard.app") || $0.hasSuffix("/Payload/Applications/SequoiaGuard.app") }) else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Could not locate Xguard.app inside package."
                    }
                    return
                }
                let stagedApp = extractDir + "/" + relApp
                let downloadedBundleId = self.readRawPlistDict(atPath: stagedApp + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String ?? ""
                guard downloadedBundleId == expectedBundleId else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Rejected self-update: unexpected bundle identifier."
                    }
                    return
                }
                let verify = self.runShell("codesign --verify --deep --strict " + self.shellEscape(stagedApp))
                guard verify.status == 0 else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Rejected self-update: code signature verification failed."
                    }
                    return
                }
                if let execName = self.readRawPlistDict(atPath: stagedApp + "/Contents/Info.plist")?["CFBundleExecutable"] as? String {
                    let archs = self.detectBinaryArchs(executablePath: stagedApp + "/Contents/MacOS/" + execName)
                    #if arch(x86_64)
                    let hostNeeded = "x86_64"
                    #else
                    let hostNeeded = "arm64"
                    #endif
                    if !archs.isEmpty && !archs.contains(hostNeeded) {
                        DispatchQueue.main.async {
                            self.statusMessage = "Rejected self-update: package lacks \(hostNeeded) binary."
                        }
                        return
                    }
                }
                let cmd = "/usr/sbin/installer -pkg " + self.shellEscape(archivePath) + " -target /"
                let escaped = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                let osa = self.runShell("/usr/bin/osascript -e " + self.shellEscape("do shell script \"\(escaped)\" with administrator privileges"))
                DispatchQueue.main.async {
                    if osa.status == 0 {
                        self.statusMessage = "Updated Xguard to v\(newVersion)."
                        self.logOutput += "\n[Self-Update] Installed Xguard-Universal.pkg v\(newVersion).\n"
                        let targetLaunch = fm.fileExists(atPath: "/Applications/Xguard.app") ? "/Applications/Xguard.app" : currentAppPath
                        let relaunch = Process()
                        relaunch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                        relaunch.arguments = ["-n", targetLaunch]
                        try? relaunch.run()
                        NSApp.terminate(nil)
                    } else {
                        self.statusMessage = "Installer cancelled or failed."
                        self.logOutput += "\n[Self-Update] Installer exited with status \(osa.status): \(osa.stderr)\n"
                    }
                }
                return
            }

            let unz = self.runShell("ditto -xk " + self.shellEscape(archivePath) + " " + self.shellEscape(extractDir))
            guard unz.status == 0,
                  let appName = (try? fm.contentsOfDirectory(atPath: extractDir))?.first(where: { $0.hasSuffix(".app") }) else {
                DispatchQueue.main.async {
                    self.statusMessage = "Could not extract Xguard.app from release archive."
                }
                return
            }

            let newAppPath = extractDir + "/" + appName
            let downloadedBundleId = self.readRawPlistDict(atPath: newAppPath + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String ?? ""
            guard downloadedBundleId == expectedBundleId else {
                DispatchQueue.main.async {
                    self.statusMessage = "Rejected self-update: unexpected bundle identifier."
                }
                return
            }

            let verify = self.runShell("codesign --verify --deep --strict " + self.shellEscape(newAppPath))
            guard verify.status == 0 else {
                DispatchQueue.main.async {
                    self.statusMessage = "Rejected self-update: code signature verification failed."
                }
                return
            }

            let targetInstallPath = "/Applications/" + appName
            let replaceResult: (ok: Bool, message: String)
            if fm.isWritableFile(atPath: currentAppPath) && currentAppPath == targetInstallPath {
                do {
                    try fm.trashItem(at: URL(fileURLWithPath: currentAppPath), resultingItemURL: nil)
                    let cp = self.runShell("ditto " + self.shellEscape(newAppPath) + " " + self.shellEscape(targetInstallPath))
                    replaceResult = cp.status == 0
                        ? (true, "Updated Xguard to v\(newVersion).")
                        : (false, "Copy failed: \(cp.stderr)")
                } catch {
                    replaceResult = self.replaceAppWithOsascript(name: "Xguard", newAppPath: newAppPath, targetAppPath: targetInstallPath)
                }
            } else {
                replaceResult = self.replaceAppWithOsascript(name: "Xguard", newAppPath: newAppPath, targetAppPath: targetInstallPath)
            }

            DispatchQueue.main.async {
                self.statusMessage = replaceResult.message
                self.logOutput += "\n[Self-Update] \(replaceResult.message)\n"
                if replaceResult.ok {
                    let relaunch = Process()
                    relaunch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    relaunch.arguments = ["-n", targetInstallPath]
                    try? relaunch.run()
                    NSApp.terminate(nil)
                }
            }
        }
    }

    func checkSelfUpdatesAndSecurity() {
        guard !isScanning && !isUpdating else { return }
        isScanning = true
        statusMessage = "Checking Xguard security, JSON sources & CVE feeds..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var report: [String] = []
            let currentAppVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

            // 1. Self bundle signature integrity
            let selfVerify = self.runShell("codesign --verify --deep --strict " + self.shellEscape(Bundle.main.bundlePath))
            let selfSignedOk = selfVerify.status == 0
            report.append("• App Integrity (codesign): " + (selfSignedOk ? "Verified (native Swift Universal binary, no Node/Electron runtime)" : "WARNING — bundle signature check failed"))

            // 2. Force-refresh JSON vendor catalog
            self.cachedVendorCatalogAt = nil
            let refreshed = self.fetchVendorCatalog()
            report.append("• Vendor JSON Catalog: Refreshed (\(refreshed.stable.count) stable entries)")

            // 3. Check macOS Sequoia security baseline via Apple GDMF feed
            var sequoiaNote = "macOS \(self.currentOSVersion) (could not reach Apple PMV feed)"
            let gdmf = self.fetchJSONSync(urlString: "https://gdmf.apple.com/v2/pmv", timeout: 8)
            if let data = gdmf.data,
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sets = root["PublicAssetSets"] as? [String: Any],
               let macList = sets["macOS"] as? [[String: Any]] {
                let currentMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
                let matching = macList.compactMap { $0["ProductVersion"] as? String }.filter {
                    $0.hasPrefix("\(currentMajor).")
                }
                if let latestMacOS = matching.max(by: { DepItemCompare.compare($0, $1) < 0 }) {
                    if DepItemCompare.compare(latestMacOS, self.currentOSVersion) > 0 {
                        sequoiaNote = "macOS \(self.currentOSVersion) -> Apple security update \(latestMacOS) available in System Settings"
                    } else {
                        sequoiaNote = "macOS \(self.currentOSVersion) (matches latest Apple \(latestMacOS))"
                    }
                }
            }
            report.append("• OS Security Baseline: " + sequoiaNote)

            // 4. Local Node.js & npm CVE audit via nodejs.org + OSV.dev
            let nodeRes = self.runShell("command -v node >/dev/null 2>&1 && node -v || true")
            let nodeVerRaw = nodeRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !nodeVerRaw.isEmpty {
                let cleanNode = nodeVerRaw.hasPrefix("v") ? String(nodeVerRaw.dropFirst()) : nodeVerRaw
                let majorPrefix = cleanNode.split(separator: ".").first.map { "v\($0)." } ?? ""
                let nodeIdx = self.fetchJSONSync(urlString: "https://nodejs.org/dist/index.json", timeout: 8)
                var nodeStatus = "Node.js \(nodeVerRaw) installed"
                if let data = nodeIdx.data,
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    let branch = arr.filter { ($0["version"] as? String ?? "").hasPrefix(majorPrefix) }
                    if let latestInBranch = branch.first?["version"] as? String {
                        let cleanLat = latestInBranch.hasPrefix("v") ? String(latestInBranch.dropFirst()) : latestInBranch
                        let hasSecPatch = branch.contains {
                            let v = ($0["version"] as? String ?? "").replacingOccurrences(of: "v", with: "")
                            return ($0["security"] as? Bool == true) && DepItemCompare.compare(v, cleanNode) > 0
                        }
                        if hasSecPatch {
                            nodeStatus = "Node.js \(nodeVerRaw) -> SECURITY CVE PATCH \(latestInBranch) available!"
                        } else if DepItemCompare.compare(cleanLat, cleanNode) > 0 {
                            nodeStatus = "Node.js \(nodeVerRaw) -> update \(latestInBranch) available"
                        } else {
                            nodeStatus = "Node.js \(nodeVerRaw) (up to date for branch)"
                        }
                    }
                }
                report.append("• Runtime CVE Check: " + nodeStatus)
            } else {
                report.append("• Runtime CVE Check: No local Node.js detected (Xguard is pure Swift)")
            }

            let npmRes = self.runShell("command -v npm >/dev/null 2>&1 && npm ls -g --json --depth=0 || true")
            if let npmData = npmRes.stdout.data(using: .utf8),
               let npmJson = try? JSONSerialization.jsonObject(with: npmData) as? [String: Any],
               let deps = npmJson["dependencies"] as? [String: [String: Any]], !deps.isEmpty {
                var queries: [[String: Any]] = []
                var pkgNames: [String] = []
                for (name, info) in deps.prefix(40) {
                    if let ver = info["version"] as? String {
                        queries.append(["version": ver, "package": ["name": name, "ecosystem": "npm"]])
                        pkgNames.append("\(name)@\(ver)")
                    }
                }
                if !queries.isEmpty, let body = try? JSONSerialization.data(withJSONObject: ["queries": queries]) {
                    let osv = self.fetchJSONSync(urlString: "https://api.osv.dev/v1/querybatch", method: "POST", body: body, timeout: 10)
                    if let osvData = osv.data,
                       let osvJson = try? JSONSerialization.jsonObject(with: osvData) as? [String: Any],
                       let results = osvJson["results"] as? [[String: Any]] {
                        var vulnHits: [String] = []
                        for (idx, r) in results.enumerated() {
                            if let vulns = r["vulns"] as? [[String: Any]], !vulns.isEmpty, idx < pkgNames.count {
                                let firstId = (vulns.first?["id"] as? String) ?? "CVE"
                                vulnHits.append("\(pkgNames[idx]) (\(firstId))")
                            }
                        }
                        if vulnHits.isEmpty {
                            report.append("• npm Global OSV CVE Scan: 0 CVEs across \(pkgNames.count) packages")
                        } else {
                            report.append("• npm Global OSV CVE Scan: \(vulnHits.count) AFFECTED — " + vulnHits.prefix(5).joined(separator: ", "))
                        }
                    }
                }
            }

            // 5. Check Private GitHub Releases for Xguard.app binary update
            let repo = self.currentSelfUpdateRepo()
            let ghToken = self.loadGitHubToken()
            var ghHeaders: [String: String] = [
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28"
            ]
            if let tok = ghToken {
                ghHeaders["Authorization"] = "Bearer " + tok
            }
            let gh = self.fetchJSONSync(urlString: "https://api.github.com/repos/\(repo)/releases/latest", headers: ghHeaders, timeout: 15)
            var foundReleaseVer: String? = nil
            var foundReleaseDownloadUrl: String? = nil
            var foundReleaseIsPkg = false
            var usePrivateAssetAuth = false
            var foundReleasePage: String = "https://github.com/\(repo)/actions"
            var ghStatusNote = ""
            var needsTokenSetup = false

            if gh.status == 200, let data = gh.data,
               let rel = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tag = rel["tag_name"] as? String {
                let cleanTag = DepItemCompare.splitVersion(tag).core
                if let htmlUrl = rel["html_url"] as? String { foundReleasePage = htmlUrl }
                if let assets = rel["assets"] as? [[String: Any]] {
                    let pkgOrZipAsset =
                        assets.first(where: { ($0["name"] as? String ?? "").lowercased() == "xguard-universal.pkg" })
                        ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased().hasSuffix(".pkg") })
                        ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased() == "xguard-universal-app.zip" })
                        ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased() == "sequoiaguard-universal-app.zip" })
                        ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased().hasSuffix(".zip") })
                    if let asset = pkgOrZipAsset {
                        foundReleaseIsPkg = (asset["name"] as? String ?? "").lowercased().hasSuffix(".pkg")
                        if ghToken != nil, let apiAssetUrl = asset["url"] as? String {
                            foundReleaseDownloadUrl = apiAssetUrl
                            usePrivateAssetAuth = true
                        } else if let browserUrl = asset["browser_download_url"] as? String {
                            foundReleaseDownloadUrl = browserUrl
                        }
                    }
                }
                if DepItemCompare.compare(cleanTag, currentAppVer) > 0 {
                    foundReleaseVer = cleanTag
                    ghStatusNote = "• Xguard Release (\(repo)): v\(cleanTag) ready for 1-click update (installed v\(currentAppVer))"
                } else {
                    ghStatusNote = "• Xguard Release (\(repo)): v\(currentAppVer) is up to date (latest v\(cleanTag))"
                }
            } else if gh.status == 0 {
                ghStatusNote = "• Xguard Release (\(repo)): Network check failed (\(gh.error ?? "no response"))"
            } else if gh.status == 401 || gh.status == 403 {
                needsTokenSetup = true
                ghStatusNote = "• Xguard Release (\(repo)): Private GitHub token rejected or expired (HTTP \(gh.status))"
            } else if ghToken == nil {
                needsTokenSetup = true
                ghStatusNote = "• Xguard Release (\(repo)): Private repo — add a Read-only Keychain token to enable 1-click self-updates"
            } else {
                needsTokenSetup = true
                let apiMsg = (gh.data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["message"] as? String) ?? "Not Found"
                ghStatusNote = "• Xguard Release (\(repo)): HTTP \(gh.status) (\(apiMsg)) — ensure token permissions are saved ('Update' clicked) with Contents: Read-only"
            }
            report.append(ghStatusNote)

            let fullReport = report.joined(separator: "\n")
            DispatchQueue.main.async {
                self.isScanning = false
                self.logOutput += "\n[Xguard Self-Update & CVE Audit]\n" + fullReport + "\n"
                self.showLog = true
                self.statusMessage = foundReleaseVer != nil
                    ? "Xguard v\(foundReleaseVer!) update available!"
                    : "Xguard security & JSON/CVE feeds refreshed."
                self.scanDependencies()

                let alert = NSAlert()
                alert.alertStyle = selfSignedOk ? .informational : .warning
                alert.messageText = foundReleaseVer != nil
                    ? "Xguard v\(foundReleaseVer!) Update Available"
                    : "Xguard Security & Source Audit"
                alert.informativeText = fullReport
                if let newVer = foundReleaseVer, let dlUrl = foundReleaseDownloadUrl {
                    alert.addButton(withTitle: "Update Xguard Now")
                    alert.addButton(withTitle: "Open GitHub")
                    alert.addButton(withTitle: "Close")
                    let resp = alert.runModal()
                    if resp == .alertFirstButtonReturn {
                        self.installSelfUpdate(downloadUrl: dlUrl, newVersion: newVer, usePrivateAuth: usePrivateAssetAuth, isPkg: foundReleaseIsPkg)
                    } else if resp == .alertSecondButtonReturn, let u = URL(string: foundReleasePage) {
                        NSWorkspace.shared.open(u)
                    }
                } else if needsTokenSetup {
                    alert.addButton(withTitle: "OK")
                    alert.addButton(withTitle: "Configure Private Token…")
                    alert.addButton(withTitle: "Open GitHub Actions")
                    let resp = alert.runModal()
                    if resp == .alertSecondButtonReturn {
                        (NSApp.delegate as? AppDelegate)?.configureSelfUpdateRepo()
                    } else if resp == .alertThirdButtonReturn, let u = URL(string: foundReleasePage) {
                        NSWorkspace.shared.open(u)
                    }
                } else {
                    alert.addButton(withTitle: "OK")
                    alert.addButton(withTitle: "Open GitHub Actions")
                    let resp = alert.runModal()
                    if resp == .alertSecondButtonReturn, let u = URL(string: foundReleasePage) {
                        NSWorkspace.shared.open(u)
                    }
                }
            }
        }
    }
}

enum SoftButtonTone {
    case lightBlue
    case lightGreen
    case lightOrange
    case neutralGrey
}

struct SoftActionButtonStyle: ButtonStyle {
    let tone: SoftButtonTone
    let isNightMode: Bool

    private func palette() -> (bg: Color, border: Color, fg: Color) {
        switch (tone, isNightMode) {
        case (.lightBlue, false):
            return (
                Color(red: 0.85, green: 0.93, blue: 1.00),
                Color(red: 0.64, green: 0.82, blue: 0.98),
                Color(red: 0.08, green: 0.35, blue: 0.72)
            )
        case (.lightBlue, true):
            return (
                Color(red: 0.16, green: 0.31, blue: 0.52),
                Color(red: 0.28, green: 0.49, blue: 0.78),
                Color(red: 0.74, green: 0.89, blue: 1.00)
            )
        case (.lightGreen, false):
            return (
                Color(red: 0.86, green: 0.96, blue: 0.89),
                Color(red: 0.60, green: 0.84, blue: 0.67),
                Color(red: 0.09, green: 0.44, blue: 0.21)
            )
        case (.lightGreen, true):
            return (
                Color(red: 0.14, green: 0.35, blue: 0.22),
                Color(red: 0.25, green: 0.56, blue: 0.36),
                Color(red: 0.70, green: 0.95, blue: 0.77)
            )
        case (.lightOrange, false):
            return (
                Color(red: 1.00, green: 0.92, blue: 0.82),
                Color(red: 0.95, green: 0.75, blue: 0.50),
                Color(red: 0.68, green: 0.33, blue: 0.04)
            )
        case (.lightOrange, true):
            return (
                Color(red: 0.42, green: 0.25, blue: 0.11),
                Color(red: 0.68, green: 0.43, blue: 0.20),
                Color(red: 1.00, green: 0.80, blue: 0.56)
            )
        case (.neutralGrey, false):
            return (
                Color(red: 0.94, green: 0.95, blue: 0.96),
                Color(red: 0.78, green: 0.80, blue: 0.84),
                Color(red: 0.22, green: 0.24, blue: 0.28)
            )
        case (.neutralGrey, true):
            return (
                Color(red: 0.22, green: 0.24, blue: 0.28),
                Color(red: 0.34, green: 0.36, blue: 0.42),
                Color(red: 0.88, green: 0.90, blue: 0.94)
            )
        }
    }

    private struct SoftButtonBody<Label: View>: View {
        let label: Label
        let isPressed: Bool
        let colors: (bg: Color, border: Color, fg: Color)
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            label
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .foregroundStyle(colors.fg)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(colors.bg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(colors.border, lineWidth: 1)
                )
                .opacity(isEnabled ? (isPressed ? 0.76 : 1.0) : 0.42)
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        SoftButtonBody(
            label: configuration.label,
            isPressed: configuration.isPressed,
            colors: palette()
        )
    }
}

struct DashboardView: View {
    @ObservedObject var vm: UpdaterViewModel

    private var headerBg: Color {
        vm.isNightMode
            ? Color(red: 0.16, green: 0.17, blue: 0.20)
            : Color(red: 0.89, green: 0.90, blue: 0.92)
    }

    private var bodyBg: Color {
        vm.isNightMode
            ? Color(red: 0.11, green: 0.12, blue: 0.14)
            : Color(red: 0.95, green: 0.96, blue: 0.97)
    }

    private var rowEvenBg: Color {
        vm.isNightMode
            ? Color(red: 0.12, green: 0.13, blue: 0.16)
            : Color(red: 0.97, green: 0.97, blue: 0.98)
    }

    private var dividerColor: Color {
        vm.isNightMode
            ? Color(white: 0.24)
            : Color(red: 0.82, green: 0.84, blue: 0.87)
    }

    private func rowSubtitle(_ item: DepItem) -> String {
        let displayPath = item.appPath.map { $0.replacingOccurrences(of: NSHomeDirectory(), with: "~") }
        let archPart = item.archLabel.map { " · \($0)" } ?? ""
        let pathPart = displayPath.map { " · \($0)" } ?? ""
        if let broken = item.brokenReason {
            return "\(broken)\(pathPart)"
        }
        return "\(item.manager)\(archPart)\(pathPart)"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let iconPath = Bundle.main.path(forResource: "AppPreviewIcon", ofType: "png"),
                   let headerIcon = NSImage(contentsOfFile: iconPath) {
                    Image(nsImage: headerIcon)
                        .resizable()
                        .frame(width: 32, height: 32)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Xguard")
                        .font(.title2.bold())
                    Text(vm.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    vm.toggleNightMode()
                } label: {
                    Label(vm.isNightMode ? "Day" : "Night", systemImage: vm.isNightMode ? "sun.max.fill" : "moon.fill")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                .help(vm.isNightMode ? "Switch to Day Mode" : "Switch to Night Mode")

                Button {
                    if !vm.showLog { vm.loadScheduledLogIfNeeded() }
                    vm.showLog.toggle()
                } label: {
                    Text(vm.showLog ? "Hide Log" : "Show Log")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                Button {
                    vm.scanDependencies(forceRefresh: true)
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                .disabled(vm.isScanning || vm.isUpdating)
                .help("Empty caches and re-scan /Applications & update feeds")

                Button {
                    vm.updateAll()
                } label: {
                    Label(vm.isUpdating ? "Updating..." : "Update All", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                .disabled(vm.isScanning || vm.isUpdating)
            }
            .padding(16)
            .background(headerBg)

            Rectangle()
                .fill(dividerColor)
                .frame(height: 1)

            if vm.isScanning && vm.items.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Scanning non-Apple apps in /Applications & checking Sparkle feeds...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "app.badge.checkmark")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("No Non-Apple Applications Found")
                        .font(.headline)
                    Text("Install third-party apps in /Applications or ~/Applications to manage them here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(vm.items.enumerated()), id: \.element.id) { index, item in
                            HStack(spacing: 10) {
                                if let path = item.appPath {
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                                        .resizable()
                                        .frame(width: 28, height: 28)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .font(.headline)
                                    Text(rowSubtitle(item))
                                        .font(.caption)
                                        .foregroundStyle(item.brokenReason != nil ? .red : .secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()

                                Group {
                                    if item.brokenReason != nil {
                                        Text("Ghost Leftover")
                                            .foregroundStyle(.red)
                                    } else if item.isPinned {
                                        Text("\(item.installedVersion) · Pinned")
                                            .foregroundStyle(.orange)
                                    } else if item.isOutdated {
                                        let sameCore = DepItemCompare.compare(item.installedVersion, item.latestVersion) == 0
                                        let leftLabel = sameCore && item.installedBuild != nil ? "\(item.installedVersion) (\(item.installedBuild!))" : item.installedVersion
                                        let rightLabel = sameCore && item.latestBuild != nil ? "\(item.latestVersion) (\(item.latestBuild!))" : item.latestVersion
                                        Text("\(leftLabel) -> \(rightLabel)")
                                            .foregroundStyle(vm.isNightMode ? Color(red: 0.52, green: 0.78, blue: 1.0) : Color(red: 0.12, green: 0.42, blue: 0.78))
                                    } else if item.installedVersion == "Unknown" && item.latestVersion != "Unknown" {
                                        Text("Unknown -> \(item.latestVersion)")
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Text(item.manager == "Built-in / Vendor Updater" ? "\(item.installedVersion) · Built-in" : "\(item.installedVersion) · Current")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)

                                if item.brokenReason != nil {
                                    Button("Clean Up") {
                                        vm.trashApp(item)
                                    }
                                    .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                                    .help("Delete leftover stub \(item.appPath ?? item.name) from hard drive")
                                } else {
                                    Button(item.isPinned ? "Unpin" : "Skip") {
                                        vm.togglePin(item)
                                    }
                                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                                }

                                Button(vm.updatingId == item.id ? "Updating..." : "Update") {
                                    vm.updateSingle(item)
                                }
                                .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                                .disabled(vm.isUpdating || item.brokenReason != nil || !vm.canAutoUpdate(item))
                                .help(item.brokenReason != nil
                                    ? "Ghost leftover — click Clean Up to remove"
                                    : (vm.canAutoUpdate(item)
                                        ? "Update \(item.name) directly via osascript / automated installer"
                                        : (item.isPinned ? "Pinned — click Unpin to enable updates" : "No automated update package ready — use Official Website or Open")))

                                Button("Official Website") {
                                    vm.openWebsite(item)
                                }
                                .buttonStyle(SoftActionButtonStyle(tone: .lightGreen, isNightMode: vm.isNightMode))
                                .disabled(item.homepageUrl == nil && item.downloadUrl == nil)
                                .help(item.homepageUrl ?? "Open official website")

                                Button("Open") {
                                    vm.openApp(item)
                                }
                                .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                                .disabled(item.appPath == nil || item.brokenReason != nil)
                                .help(item.appPath != nil ? "Open \(item.name) directly" : "CLI package without a .app bundle")
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(index % 2 == 0 ? bodyBg : rowEvenBg)
                            .contextMenu {
                                if item.appPath != nil {
                                    Button("Reveal in Finder") {
                                        vm.revealInFinder(item)
                                    }
                                }
                                if item.appPath != nil || item.manager == "Homebrew Cask" {
                                    Button("Move \(item.name) to Trash") {
                                        let confirm = NSAlert()
                                        confirm.alertStyle = .warning
                                        confirm.messageText = "Move \(item.name) to Trash?"
                                        confirm.informativeText = item.appPath != nil
                                            ? "This deletes \(item.appPath!) to Trash (using admin permission if protected) and removes it from Xguard."
                                            : "This removes orphaned Homebrew Cask '\(item.name)' from your hard drive."
                                        confirm.addButton(withTitle: "Move to Trash")
                                        confirm.addButton(withTitle: "Cancel")
                                        if confirm.runModal() == .alertFirstButtonReturn {
                                            vm.trashApp(item)
                                        }
                                    }
                                }
                            }

                            Rectangle()
                                .fill(dividerColor.opacity(0.65))
                                .frame(height: 1)
                        }
                    }
                }
            }

            if vm.showLog {
                Rectangle()
                    .fill(dividerColor)
                    .frame(height: 1)
                ScrollView {
                    Text(vm.logOutput.isEmpty ? "No update output yet." : vm.logOutput)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .textSelection(.enabled)
                }
                .frame(height: 150)
                .background(vm.isNightMode ? Color(red: 0.08, green: 0.09, blue: 0.11) : Color(red: 0.92, green: 0.93, blue: 0.95))
            }
        }
        .background(bodyBg)
        .preferredColorScheme(vm.isNightMode ? .dark : .light)
        .frame(minWidth: 840, minHeight: 480)
        .onAppear {
            vm.loadScheduledLogIfNeeded()
            vm.startAutoScanWatchers()
            vm.scanDependencies(forceRefresh: true)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    var statusItem: NSStatusItem?
    let vm = UpdaterViewModel()
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: vm.isNightMode ? .darkAqua : .aqua)
        if let previewPath = Bundle.main.path(forResource: "AppPreviewIcon", ofType: "png"),
           let dockIcon = NSImage(contentsOfFile: previewPath) {
            NSApp.applicationIconImage = dockIcon
        } else if let icnsPath = Bundle.main.path(forResource: "AppIcon", ofType: "icns"),
                  let dockIcon = NSImage(contentsOfFile: icnsPath) {
            NSApp.applicationIconImage = dockIcon
        }
        setupMainMenu()
        setupStatusBar()
        vm.startAutoScanWatchers()

        let hosting = NSHostingView(rootView: DashboardView(vm: vm))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Xguard — macOS Dependency Updater"
        win.isReleasedWhenClosed = false
        win.center()
        win.contentView = hosting
        win.makeKeyAndOrderFront(nil)
        self.window = win
        NSApp.activate(ignoringOtherApps: true)

        vm.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.rebuildStatusMenu()
                }
            }
            .store(in: &cancellables)
    }

    private func makeMenuItem(_ title: String, action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let m = NSMenuItem(title: title, action: action, keyEquivalent: key)
        m.target = target ?? self
        return m
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        appMenu.addItem(makeMenuItem("About Xguard", action: #selector(showAbout)))
        appMenu.addItem(makeMenuItem("Check for Xguard Updates & CVEs…", action: #selector(checkSelfUpdates), key: "u"))
        appMenu.addItem(makeMenuItem("Configure Private GitHub Repo & Token…", action: #selector(configureSelfUpdateRepo)))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(makeMenuItem("Open Dashboard", action: #selector(openDashboard)))
        appMenu.addItem(makeMenuItem("Scan Installed Apps", action: #selector(refreshUpdates), key: "r"))
        appMenu.addItem(makeMenuItem("View Update Log…", action: #selector(openUpdateLog), key: "l"))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Xguard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        rebuildStatusMenu()
    }

    private func rebuildStatusMenu() {
        guard let item = statusItem else { return }
        let outdated = vm.items.filter { $0.isOutdated && !$0.isPinned }
        let actionable = outdated.filter { $0.manager == "Sparkle Appcast" || $0.manager == "Vendor Website" || $0.manager == "Mac App Store" }

        if let button = item.button {
            if let trayPath = Bundle.main.path(forResource: "TrayIcon", ofType: "png"),
               let trayImg = NSImage(contentsOfFile: trayPath) {
                trayImg.size = NSSize(width: 18, height: 18)
                trayImg.isTemplate = false
                button.image = trayImg
                button.imagePosition = .imageLeading
            } else {
                let symbolName = vm.isUpdating || vm.isScanning
                    ? "arrow.triangle.2.circlepath"
                    : (outdated.isEmpty ? "checkmark.shield" : "arrow.down.circle.fill")
                button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Xguard")
            }
            button.title = outdated.isEmpty ? "" : " \(outdated.count)"
            button.toolTip = "Xguard — \(vm.statusMessage)"
        }

        let menu = NSMenu()
        menu.autoenablesItems = false
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let header = NSMenuItem(title: "Xguard v\(appVer)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let statusLine = NSMenuItem(title: vm.statusMessage, action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(NSMenuItem.separator())

        if !outdated.isEmpty {
            let updatesHeader = NSMenuItem(title: "Available Updates (\(outdated.count)):", action: nil, keyEquivalent: "")
            updatesHeader.isEnabled = false
            menu.addItem(updatesHeader)

            for dep in outdated.prefix(8) {
                let row = makeMenuItem(
                    "  \(dep.name)  (\(dep.installedVersion) -> \(dep.latestVersion))",
                    action: #selector(menuUpdateSingle(_:))
                )
                row.representedObject = dep.id
                row.isEnabled = !vm.isUpdating
                menu.addItem(row)
            }
            if outdated.count > 8 {
                let more = makeMenuItem("  +\(outdated.count - 8) more in dashboard...", action: #selector(openDashboard))
                menu.addItem(more)
            }
            menu.addItem(NSMenuItem.separator())
        }

        let checkItem = makeMenuItem(
            vm.isScanning ? "Checking for Updates..." : "Check for Updates",
            action: #selector(refreshUpdates)
        )
        checkItem.isEnabled = !vm.isScanning && !vm.isUpdating
        menu.addItem(checkItem)

        let updateAllItem = makeMenuItem(
            vm.isUpdating ? "Updating Apps..." : "Update All Ready (\(actionable.count))",
            action: #selector(runUpdateAll)
        )
        updateAllItem.isEnabled = !vm.isScanning && !vm.isUpdating && !actionable.isEmpty
        menu.addItem(updateAllItem)

        menu.addItem(NSMenuItem.separator())
        menu.addItem(makeMenuItem("Check Xguard Updates & CVEs…", action: #selector(checkSelfUpdates)))
        menu.addItem(makeMenuItem("Open Dashboard", action: #selector(openDashboard)))
        menu.addItem(makeMenuItem("View Update Log...", action: #selector(openUpdateLog)))
        menu.addItem(makeMenuItem(vm.isNightMode ? "Switch to Day Mode" : "Switch to Night Mode", action: #selector(toggleTheme)))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Xguard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        item.menu = menu
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func checkSelfUpdates() {
        openDashboard()
        vm.checkSelfUpdatesAndSecurity()
    }

    @objc func configureSelfUpdateRepo() {
        let hasToken = vm.hasGitHubToken()
        let alert = NSAlert()
        alert.messageText = "Private GitHub Self-Update Settings"
        alert.informativeText = "Enter your private GitHub repo (owner/repo) and an optional Fine-Grained PAT scoped strictly to 'Contents: Read-only' for that single repo. Stored encrypted in your macOS Keychain."

        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 340, height: 84))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6

        let repoLabel = NSTextField(labelWithString: "GitHub Repository (owner/repo):")
        repoLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let repoField = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 22))
        repoField.stringValue = vm.currentSelfUpdateRepo()

        let tokenLabel = NSTextField(labelWithString: "Private Read-Only GitHub Token (macOS Keychain):")
        tokenLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let tokenField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 22))
        tokenField.placeholderString = hasToken
            ? "Saved in Keychain (leave blank to keep existing)"
            : "Paste github_pat_... (Contents: Read-only)"

        stack.addArrangedSubview(repoLabel)
        stack.addArrangedSubview(repoField)
        stack.addArrangedSubview(tokenLabel)
        stack.addArrangedSubview(tokenField)
        stack.translatesAutoresizingMaskIntoConstraints = false
        repoField.widthAnchor.constraint(equalToConstant: 340).isActive = true
        tokenField.widthAnchor.constraint(equalToConstant: 340).isActive = true

        alert.accessoryView = stack
        alert.addButton(withTitle: "Save")
        if hasToken {
            alert.addButton(withTitle: "Clear Saved Token")
        }
        alert.addButton(withTitle: "Cancel")

        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            vm.setSelfUpdateRepo(repoField.stringValue)
            let enteredToken = tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !enteredToken.isEmpty {
                let ok = vm.saveGitHubToken(enteredToken)
                vm.statusMessage = ok
                    ? "Saved private GitHub repo & Keychain token."
                    : "Repo saved, but Keychain token write failed."
            } else {
                vm.statusMessage = "Updated self-update repo to \(vm.currentSelfUpdateRepo())."
            }
        } else if hasToken && resp == .alertSecondButtonReturn {
            vm.saveGitHubToken("")
            vm.statusMessage = "Removed GitHub token from macOS Keychain."
        }
    }

    @objc private func toggleTheme() {
        vm.toggleNightMode()
    }

    @objc private func openDashboard() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openUpdateLog() {
        vm.loadScheduledLogIfNeeded()
        vm.showLog = true
        openDashboard()
    }

    @objc private func refreshUpdates() {
        vm.scanDependencies(forceRefresh: true)
    }

    @objc private func runUpdateAll() {
        vm.updateAll()
    }

    @objc private func menuUpdateSingle(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let target = vm.items.first(where: { $0.id == id }) else {
            openDashboard()
            return
        }
        vm.updateSingle(target)
        openUpdateLog()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openDashboard()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
EOF_SWIFT

echo "Compiling Universal SwiftUI GUI for arm64 and x86_64..."
swiftc -Onone -swift-version 5 -target arm64-apple-macos14.0 "$WORK_DIR/main.swift" -o "$WORK_DIR/$APP_NAME-arm64"
swiftc -Onone -swift-version 5 -target x86_64-apple-macos14.0 "$WORK_DIR/main.swift" -o "$WORK_DIR/$APP_NAME-x86_64"
lipo -create -output "$APP_DIR/Contents/MacOS/$APP_NAME" "$WORK_DIR/$APP_NAME-arm64" "$WORK_DIR/$APP_NAME-x86_64"
chmod +x "$APP_DIR/Contents/MacOS/$APP_NAME"

echo "Universal architectures verified: $(lipo -archs "$APP_DIR/Contents/MacOS/$APP_NAME")"

# 2. Bundle AppIcon.icns, AppPreviewIcon.png, and TrayIcon.png (cat-eye icon in Dock, Applications, Header & Tray)
cat <<'EOF_EYE_B64' > "$WORK_DIR/cat_eye.b64"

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
2Qbs/9k=

EOF_EYE_B64
(base64 -D -i "$WORK_DIR/cat_eye.b64" -o "$WORK_DIR/cat_eye_source.jpg" 2>/dev/null || base64 -d "$WORK_DIR/cat_eye.b64" > "$WORK_DIR/cat_eye_source.jpg")

cat <<'EOF_ICON' > "$WORK_DIR/make_icon.swift"
import AppKit
import Foundation

let outDir = CommandLine.arguments[1]
let srcPath = CommandLine.arguments[2]
let trayOut = CommandLine.arguments[3]
let previewOut = CommandLine.arguments[4]
let srcImage = NSImage(contentsOfFile: srcPath)

func renderSquircleIcon(px: Int, padRatio: CGFloat, rimWidthRatio: CGFloat) -> Data? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let s = CGFloat(px)
    let pad = s * padRatio
    let cardRect = NSRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: cardRect.width * 0.225, yRadius: cardRect.height * 0.225)

    if padRatio >= 0.05 && px >= 64 {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(calibratedWhite: 0.0, alpha: 0.35)
        shadow.shadowOffset = NSSize(width: 0, height: -s * 0.015)
        shadow.shadowBlurRadius = s * 0.03
        shadow.set()
        NSColor(calibratedWhite: 0.15, alpha: 1.0).setFill()
        cardPath.fill()
        NSShadow().set()
    }

    NSGraphicsContext.current?.saveGraphicsState()
    cardPath.addClip()
    if let img = srcImage {
        let zoom = cardRect.insetBy(dx: -cardRect.width * 0.055, dy: -cardRect.height * 0.055)
        img.draw(in: zoom, from: .zero, operation: .sourceOver, fraction: 1.0)
    } else {
        NSColor(calibratedRed: 0.14, green: 0.22, blue: 0.34, alpha: 1.0).setFill()
        cardPath.fill()
    }
    NSGraphicsContext.current?.restoreGraphicsState()

    NSColor(calibratedWhite: 0.88, alpha: 0.92).setStroke()
    cardPath.lineWidth = max(1.0, s * rimWidthRatio)
    cardPath.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let entries: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

for (filename, px) in entries {
    if let png = renderSquircleIcon(px: px, padRatio: 0.08, rimWidthRatio: 0.022) {
        try? png.write(to: URL(fileURLWithPath: outDir + "/" + filename))
    }
}
if let trayPng = renderSquircleIcon(px: 44, padRatio: 0.04, rimWidthRatio: 0.035) {
    try? trayPng.write(to: URL(fileURLWithPath: trayOut))
}
if let previewPng = renderSquircleIcon(px: 128, padRatio: 0.06, rimWidthRatio: 0.025) {
    try? previewPng.write(to: URL(fileURLWithPath: previewOut))
}
EOF_ICON

mkdir -p "$WORK_DIR/AppIcon.iconset"
swift "$WORK_DIR/make_icon.swift" "$WORK_DIR/AppIcon.iconset" "$WORK_DIR/cat_eye_source.jpg" "$APP_DIR/Contents/Resources/TrayIcon.png" "$APP_DIR/Contents/Resources/AppPreviewIcon.png"

if [[ -f "./AppIcon.icns" ]]; then
  echo "Using custom ./AppIcon.icns"
  cp "./AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
elif [[ -f "./AppIcon.png" || -f "./icon.png" ]]; then
  CUSTOM_PNG="./AppIcon.png"
  [[ -f "./icon.png" ]] && [[ ! -f "./AppIcon.png" ]] && CUSTOM_PNG="./icon.png"
  echo "Converting custom $CUSTOM_PNG to AppIcon.icns..."
  for sz in 16 32 128 256 512; do
    dbl=$((sz * 2))
    sips -s format png -z "$sz" "$sz" "$CUSTOM_PNG" --out "$WORK_DIR/AppIcon.iconset/icon_${sz}x${sz}.png" >/dev/null
    sips -s format png -z "$dbl" "$dbl" "$CUSTOM_PNG" --out "$WORK_DIR/AppIcon.iconset/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$WORK_DIR/AppIcon.iconset" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
else
  iconutil -c icns "$WORK_DIR/AppIcon.iconset" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

# 3. Bundle Info.plist, updater script, and LaunchAgent template
cat <<EOF_INFO > "$APP_DIR/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDisplayName</key>
  <string>$APP_NAME</string>
  <key>CFBundleExecutable</key>
  <string>$APP_NAME</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleName</key>
  <string>$APP_NAME</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$VERSION</string>
  <key>CFBundleVersion</key>
  <string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>LSArchitecturePriority</key>
  <array>
    <string>arm64</string>
    <string>x86_64</string>
  </array>
</dict>
</plist>
EOF_INFO

cat <<'EOF_SCRIPT' > "$APP_DIR/Contents/Resources/sequoia-autoupdate.sh"
#!/bin/zsh
# Xguard Automated Dependency Updater for macOS Sequoia (15.x)
# Generated for Universal (Apple Silicon arm64 + Intel x86_64) macOS launchd execution
set -uo pipefail

if [[ "$(uname -m)" == "arm64" && -d /opt/homebrew ]]; then
  export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:$HOME/.local/bin:$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin"
else
  export PATH="/usr/local/bin:/usr/local/sbin:/opt/homebrew/bin:$HOME/.local/bin:$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin"
fi
LOG_FILE="$HOME/Library/Logs/sequoiaguard.log"
LOCK_FILE="/tmp/com.sequoia.depguard.lock"
BACKUP_DIR="$HOME/.config/sequoiaguard/backups"
mkdir -p "$(dirname "$LOG_FILE")" "$BACKUP_DIR"

log() {
  printf "[%s] %s\n" "$(date "+%Y-%m-%d %H:%M:%S")" "$1" | tee -a "$LOG_FILE"
}

notify_macos() {
  local title="$1"
  local msg="$2"
  osascript -e "display notification \"$msg\" with title \"$title\"" 2>/dev/null || true
}

# Prevent concurrent runs
if [[ -f "$LOCK_FILE" ]] && kill -0 "$(cat "$LOCK_FILE" 2>/dev/null)" 2>/dev/null; then
  log "Another update cycle is already running. Exiting."
  exit 0
fi
echo $$ > "$LOCK_FILE"
trap 'rm -f "$LOCK_FILE"' EXIT

# Battery protection for MacBooks on macOS Sequoia
if pmset -g batt | grep -q "Battery Power"; then
  log "Running on battery power; deferring upgrades until AC power is connected."
  exit 0
fi

# Verify network reachability before invoking package managers
if ! scutil -r formulae.brew.sh 2>/dev/null | grep -q "Reachable"; then
  log "Network unavailable; skipping scheduled update."
  exit 0
fi

UPDATED_COUNT=0
SECURITY_ALERT=0
log "Starting macOS Sequoia dependency maintenance cycle..."

# Keep system awake only while active upgrades execute
caffeinate -is -w $$ &

# Update standalone non-Apple .app bundles with Sparkle feeds (stock macOS tools only — no Xcode/Homebrew needed)
EXCLUDED_APPS_LIST=$(cat <<'EOF_EXCLUDED'

EOF_EXCLUDED
)
HOST_OS_VER=$(/usr/bin/sw_vers -productVersion 2>/dev/null || echo "15.0")
HOST_ARCH=$(uname -m)
ver_cmp() {
  /usr/bin/osascript -l JavaScript - "$1" "$2" <<'EOF_VCMP'
function run(argv) {
  const t = (v) => (String(v || "0").match(/\d+/g) || [0]).map(Number);
  const a = t(argv[0]), b = t(argv[1]), n = Math.max(a.length, b.length);
  for (let i = 0; i < n; i++) { if ((a[i]||0) < (b[i]||0)) return "-1"; if ((a[i]||0) > (b[i]||0)) return "1"; }
  return "0";
}
EOF_VCMP
}
parse_sparkle_update() {
  local xml_file="$1"
  local current_ver="$2"
  local host_os="$3"
  local host_arch="$4"
  /usr/bin/osascript -l JavaScript - "$xml_file" "$current_ver" "$host_os" "$host_arch" <<'EOF_JXA'
ObjC.import("Foundation");
function run(argv) {
  const xmlPath = argv[0];
  const curVer = argv[1] || "0";
  const hostOs = argv[2] || "15.0";
  const hostArch = argv[3] || "x86_64";
  const isArmHost = hostArch === "arm64";
  const verTuple = (v) => (String(v).match(/\d+/g) || [0]).map(Number);
  const cmpVer = (a, b) => {
    const pa = verTuple(a), pb = verTuple(b), n = Math.max(pa.length, pb.length);
    for (let i = 0; i < n; i++) {
      const va = pa[i] || 0, vb = pb[i] || 0;
      if (va < vb) return -1; if (va > vb) return 1;
    }
    return 0;
  };
  const isPreVer = (s) => /(?:^|[._-])(alpha|beta|rc|pre|pretest|preview|canary|nightly|snapshot|dev)(?:[0-9._-]|$)|\d+(?:\.\d+)+(?:a|b|rc)\d+/i.test(String(s || ""));
  const archScore = (url, archAttr) => {
    const u = String(url || "").toLowerCase();
    const a = String(archAttr || "").toLowerCase();
    if (u.includes(".delta") || u.includes("delta.") || isPreVer(u)) return -10;
    const armTag = /(?:arm64|aarch64|apple[-_]?silicon|applesilicon|[-_\/]arm(?:[._\/]|$)|[-_]m[1-4](?:[._\/]|$))/.test(a + " " + u);
    const intelTag = /(?:x86_64|x64|amd64|[-_\/]intel(?:[._\/]|$))/.test(a + " " + u) || a.includes("intel");
    const uniTag = (a + " " + u).includes("universal") || (armTag && intelTag);
    if (!isArmHost) {
      if (armTag && !uniTag && !intelTag) return -10;
      if (intelTag) return 6;
      if (uniTag) return 5;
      return 1;
    } else {
      if (armTag) return 6;
      if (uniTag) return 5;
      if (intelTag && !uniTag && !armTag) return -5;
      return 1;
    }
  };
  const textOf = (node, xpath) => {
    const arr = node.nodesForXPathError(xpath, null);
    if (!arr || arr.isNil() || arr.count === 0) return "";
    return String(ObjC.unwrap(arr.objectAtIndex(0).stringValue) || "").trim();
  };
  const data = $.NSData.dataWithContentsOfFile(xmlPath);
  if (!data || data.isNil()) return "";
  const doc = $.NSXMLDocument.alloc.initWithDataOptionsError(data, 0, null);
  if (!doc || doc.isNil()) return "";
  const items = doc.nodesForXPathError("//item", null);
  if (!items || items.isNil()) return "";
  let bestVer = "", bestUrl = "", bestScore = -1;
  for (let i = 0; i < items.count; i++) {
    const item = items.objectAtIndex(i);
    const channel = textOf(item, "*[local-name()='channel']");
    if (channel && !["release", "stable", "default"].includes(channel.toLowerCase())) continue;
    const minOs = textOf(item, "*[local-name()='minimumSystemVersion']");
    if (minOs && cmpVer(hostOs, minOs) < 0) continue;
    const maxOs = textOf(item, "*[local-name()='maximumSystemVersion']");
    if (maxOs && cmpVer(hostOs, maxOs) > 0) continue;
    const encs = item.nodesForXPathError(".//enclosure", null);
    if (!encs || encs.isNil()) continue;
    for (let j = 0; j < encs.count; j++) {
      const el = encs.objectAtIndex(j);
      const urlAttr = el.attributeForName("url");
      const svAttr = el.attributeForName("sparkle:shortVersionString") || el.attributeForName("sparkle:version");
      const encMinAttr = el.attributeForName("sparkle:minimumSystemVersion");
      const encArchAttr = el.attributeForName("sparkle:architecture") || el.attributeForName("architecture");
      if (!urlAttr || !svAttr) continue;
      const encMin = encMinAttr ? ObjC.unwrap(encMinAttr.stringValue) : "";
      if (encMin && cmpVer(hostOs, encMin) < 0) continue;
      const url = ObjC.unwrap(urlAttr.stringValue);
      const urlPath = url.split("?")[0].toLowerCase();
      const sv = ObjC.unwrap(svAttr.stringValue);
      if (isPreVer(sv)) continue;
      const sc = archScore(url, encArchAttr ? ObjC.unwrap(encArchAttr.stringValue) : "");
      if (sc >= 0 && url.startsWith("https://") && (urlPath.endsWith(".zip") || urlPath.endsWith(".dmg")) && sv) {
        const cmp = bestVer ? cmpVer(sv, bestVer) : 1;
        if (!bestVer || cmp > 0 || (cmp === 0 && sc > bestScore)) { bestVer = sv; bestUrl = url; bestScore = sc; }
      }
    }
  }
  if (!bestVer || cmpVer(bestVer, curVer) <= 0) return "";
  return bestVer + "|" + bestUrl;
}
EOF_JXA
}

for app_dir in /Applications/*.app(N) "$HOME"/Applications/*.app(N); do
  [[ -d "$app_dir" ]] || continue
  plist="$app_dir/Contents/Info.plist"
  [[ -f "$plist" ]] || continue
  bid=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$plist" 2>/dev/null || true)
  [[ -z "$bid" || "$bid" == com.apple.* || "$bid" == "com.sequoia.depguard" ]] && continue
  app_name=$(/usr/bin/plutil -extract CFBundleDisplayName raw "$plist" 2>/dev/null || /usr/bin/plutil -extract CFBundleName raw "$plist" 2>/dev/null || basename "$app_dir" .app)
  if [[ -n "$EXCLUDED_APPS_LIST" ]] && echo "$EXCLUDED_APPS_LIST" | grep -Fxiq "$app_name"; then
    continue
  fi
  feed=$(/usr/bin/plutil -extract SUFeedURL raw "$plist" 2>/dev/null || true)
  [[ "$feed" == https://* ]] || continue
  cur_ver=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$plist" 2>/dev/null || /usr/bin/plutil -extract CFBundleVersion raw "$plist" 2>/dev/null || echo "0")
  xml_tmp=$(mktemp /tmp/sg-feed.XXXXXX)
  if ! /usr/bin/curl -fsSL --max-time 10 -A "Xguard/1.0" "$feed" -o "$xml_tmp" 2>/dev/null; then
    rm -f "$xml_tmp"
    continue
  fi
  match=$(parse_sparkle_update "$xml_tmp" "$cur_ver" "$HOST_OS_VER" "$HOST_ARCH" 2>/dev/null || true)
  rm -f "$xml_tmp"
  [[ -n "$match" ]] || continue
  best_ver="${match%%|*}"
  best_url="${match#*|}"
  old_team=$(/usr/bin/codesign -dv --verbose=4 "$app_dir" 2>&1 | sed -n "s/^TeamIdentifier=//p" | head -n 1)
  [[ -n "$old_team" ]] || continue
  work_tmp=$(mktemp -d /tmp/sg-upd.XXXXXX)
  arc="$work_tmp/update.${best_url##*.}"
  if ! /usr/bin/curl -fsSL --max-time 120 "$best_url" -o "$arc" 2>/dev/null; then
    rm -rf "$work_tmp"
    continue
  fi
  ext_dir="$work_tmp/ext"
  mkdir -p "$ext_dir"
  mounted=0
  if [[ "$arc" == *.zip ]]; then
    /usr/bin/ditto -xk "$arc" "$ext_dir" 2>/dev/null || { rm -rf "$work_tmp"; continue; }
  else
    /usr/bin/hdiutil attach -nobrowse -quiet -mountpoint "$ext_dir" "$arc" 2>/dev/null || { rm -rf "$work_tmp"; continue; }
    mounted=1
  fi
  cand="$ext_dir/$(basename "$app_dir")"
  if [[ ! -d "$cand" ]]; then
    cand=$(find "$ext_dir" -maxdepth 2 -name "*.app" -type d | head -n 1)
  fi
  compat_ok=1
  if [[ -n "$cand" && -d "$cand" ]]; then
    cand_min_os=$(/usr/bin/plutil -extract LSMinimumSystemVersion raw "$cand/Contents/Info.plist" 2>/dev/null || true)
    if [[ -n "$cand_min_os" && "$(ver_cmp "$HOST_OS_VER" "$cand_min_os")" == "-1" ]]; then
      log "Skipped $app_name $best_ver: requires macOS $cand_min_os (this Mac runs $HOST_OS_VER)"
      compat_ok=0
    fi
    cand_exec=$(/usr/bin/plutil -extract CFBundleExecutable raw "$cand/Contents/Info.plist" 2>/dev/null || true)
    if [[ "$compat_ok" -eq 1 && -n "$cand_exec" && -f "$cand/Contents/MacOS/$cand_exec" ]]; then
      cand_archs=$(/usr/bin/lipo -archs "$cand/Contents/MacOS/$cand_exec" 2>/dev/null || true)
      if [[ "$HOST_ARCH" == "x86_64" ]] && ! echo "$cand_archs" | grep -qw "x86_64"; then
        log "Skipped $app_name $best_ver: update does not include Intel x86_64 binary ($cand_archs)"
        compat_ok=0
      elif [[ "$HOST_ARCH" == "arm64" ]] && ! echo "$cand_archs" | grep -qw "arm64"; then
        cur_exec=$(/usr/bin/plutil -extract CFBundleExecutable raw "$app_dir/Contents/Info.plist" 2>/dev/null || true)
        cur_archs=$([[ -n "$cur_exec" && -f "$app_dir/Contents/MacOS/$cur_exec" ]] && /usr/bin/lipo -archs "$app_dir/Contents/MacOS/$cur_exec" 2>/dev/null || true)
        if echo "$cur_archs" | grep -qw "arm64"; then
          log "Skipped $app_name $best_ver: update lacks Apple Silicon arm64 binary ($cand_archs)"
          compat_ok=0
        fi
      fi
    fi
  else
    compat_ok=0
  fi
  if [[ "$compat_ok" -eq 1 ]] && /usr/bin/codesign --verify --deep --strict "$cand" >/dev/null 2>&1; then
    new_team=$(/usr/bin/codesign -dv --verbose=4 "$cand" 2>&1 | sed -n "s/^TeamIdentifier=//p" | head -n 1)
    if [[ "$new_team" == "$old_team" && -w "$(dirname "$app_dir")" && -w "$app_dir" ]]; then
      backup_target="$BACKUP_DIR/$(basename "$app_dir" .app)-$cur_ver-$(date +%s).app"
      mv "$app_dir" "$backup_target" && /usr/bin/ditto "$cand" "$app_dir" && UPDATED_COUNT=$((UPDATED_COUNT + 1)) && log "Updated $app_name: $cur_ver -> $best_ver (previous version backed up in $BACKUP_DIR)"
    fi
  fi
  if [[ "$mounted" -eq 1 ]]; then
    /usr/bin/hdiutil detach "$ext_dir" -quiet 2>/dev/null || true
  fi
  rm -rf "$work_tmp"
done

if command -v mas >/dev/null 2>&1; then
  MAS_OUTDATED=$(mas outdated)
  if [[ -n "$MAS_OUTDATED" ]]; then
    log "Upgrading Mac App Store apps..."
    mas upgrade >>"$LOG_FILE" 2>&1 || true
    UPDATED_COUNT=$((UPDATED_COUNT + 1))
  fi
fi

log "Completed maintenance cycle. Packages updated: $UPDATED_COUNT"
if [[ "$UPDATED_COUNT" -gt 0 ]]; then
  notify_macos "Xguard" "Updated $UPDATED_COUNT third-party dependencies on macOS Sequoia."
fi
EOF_SCRIPT
chmod +x "$APP_DIR/Contents/Resources/sequoia-autoupdate.sh"

cat <<'EOF_PLIST' > "$APP_DIR/Contents/Resources/$BUNDLE_ID.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.sequoia.depguard</string>

    <key>ProgramArguments</key>
    <array>
      <string>/bin/zsh</string>
      <string>-c</string>
      <string>/Users/YOUR_USERNAME/.local/bin/sequoia-autoupdate.sh</string>
    </array>

    <key>StartCalendarInterval</key>
    <dict>
      <key>Weekday</key>
      <integer>0</integer>
      <key>Hour</key>
      <integer>3</integer>
      <key>Minute</key>
      <integer>15</integer>
    </dict>

    <key>ProcessType</key>
    <string>Background</string>
    <key>LowPriorityIO</key>
    <true/>
    <key>Nice</key>
    <integer>10</integer>

    <key>StandardOutPath</key>
    <string>/Users/YOUR_USERNAME/Library/Logs/sequoiaguard.log</string>
    <key>StandardErrorPath</key>
    <string>/Users/YOUR_USERNAME/Library/Logs/sequoiaguard.log</string>
</dict>
</plist>
EOF_PLIST

# Ad-hoc sign the .app bundle so macOS Sequoia Gatekeeper accepts local execution
codesign --force --deep --sign - "$APP_DIR"

# 3. Postinstall script to configure LaunchAgent & remove legacy SequoiaGuard.app
cat <<'EOF_POST' > "$PKG_SCRIPTS/postinstall"
#!/bin/zsh
set -euo pipefail

# Clean up legacy SequoiaGuard.app bundle if upgrading from earlier name
if [[ -d "/Applications/SequoiaGuard.app" ]]; then
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "/Applications/SequoiaGuard.app" >/dev/null 2>&1 || true
  rm -rf "/Applications/SequoiaGuard.app"
fi

CONSOLE_USER="$(stat -f%Su /dev/console)"
if [[ -z "$CONSOLE_USER" || "$CONSOLE_USER" == "loginwindow" || "$CONSOLE_USER" == "root" ]]; then
  echo "No active GUI user session; skipping per-user LaunchAgent bootstrap."
  exit 0
fi
USER_HOME="$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory | awk '{print $2}')"
USER_UID="$(id -u "$CONSOLE_USER")"

mkdir -p "$USER_HOME/.local/bin" "$USER_HOME/Library/LaunchAgents" "$USER_HOME/Library/Logs"
cp "/Applications/Xguard.app/Contents/Resources/sequoia-autoupdate.sh" "$USER_HOME/.local/bin/sequoia-autoupdate.sh"
chmod +x "$USER_HOME/.local/bin/sequoia-autoupdate.sh"

sed "s|/Users/YOUR_USERNAME|$USER_HOME|g" "/Applications/Xguard.app/Contents/Resources/com.sequoia.depguard.plist" > "$USER_HOME/Library/LaunchAgents/com.sequoia.depguard.plist"
chown -R "$CONSOLE_USER":staff "$USER_HOME/.local/bin/sequoia-autoupdate.sh" "$USER_HOME/Library/LaunchAgents/com.sequoia.depguard.plist"

launchctl bootout "gui/$USER_UID/com.sequoia.depguard" 2>/dev/null || true
launchctl bootstrap "gui/$USER_UID" "$USER_HOME/Library/LaunchAgents/com.sequoia.depguard.plist"
exit 0
EOF_POST
chmod +x "$PKG_SCRIPTS/postinstall"

# 4. Build component .pkg and Universal product archive .pkg
pkgbuild \
  --root "$WORK_DIR/payload" \
  --scripts "$PKG_SCRIPTS" \
  --identifier "$BUNDLE_ID" \
  --version "$VERSION" \
  "$WORK_DIR/Xguard-component.pkg"

mkdir -p "$(dirname "$OUT_PKG")"
productbuild \
  --package "$WORK_DIR/Xguard-component.pkg" \
  "$OUT_PKG"

echo ""
echo "Built Universal installer package: $OUT_PKG"
echo "Run Xguard-Universal.pkg to install /Applications/Xguard.app and configure scheduled LaunchAgent updates."

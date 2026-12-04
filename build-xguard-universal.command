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
import CryptoKit
import Foundation
import Network
import Security
import SwiftUI
import UniformTypeIdentifiers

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
            let supportedExt = lowerPath.hasSuffix(".zip")
                || lowerPath.hasSuffix(".dmg")
                || lowerPath.hasSuffix(".tar.xz")
                || lowerPath.hasSuffix(".txz")
                || lowerPath.hasSuffix(".tar.bz2")
                || lowerPath.hasSuffix(".tbz2")
                || lowerPath.hasSuffix(".tbz")
                || lowerPath.hasSuffix(".tar.gz")
                || lowerPath.hasSuffix(".tgz")
            if url.hasPrefix("https://"), supportedExt, score >= 0, score >= currentItemUrlScore {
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

enum CubeFace: Int, Equatable {
    case main = 0
    case backups = 1
    case agents = 2
    case updates = 3
    case audit = 4
    case myMac = 5
    case power = 6
    case about = 7
}

struct PmsetProfileSettings: Equatable {
    var supportsLowPowerMode: Bool = false
    var supportsPowerMode: Bool = false
    var supportsPowerNap: Bool = false
    var supportsLessBright: Bool = false
    var supportsGpuSwitch: Bool = false

    var powerModeValue: Int = 0
    var lowPowerMode: Bool = false
    var displaySleep: Int = 10
    var systemSleep: Int = 10
    var diskSleep: Int = 10
    var wakeForNetwork: Bool = false
    var powerNap: Bool = false
    var dimDisplayOnBattery: Bool = true
    var gpuSwitch: Int = 2
}

struct BatteryLogPoint: Identifiable {
    let id = UUID()
    let timestamp: TimeInterval
    let timestampLabel: String
    let percent: Double
    let isOnAC: Bool
    let note: String
}

struct MacPowerStatusReport {
    let hasBattery: Bool
    let batteryPercent: Int?
    let isCharging: Bool
    let isFullyCharged: Bool
    let externalConnected: Bool
    let condition: String
    let maxCapacityPercent: Int?
    let cycleCount: Int?
    let fullChargeMah: Int?
    let designCapacityMah: Int?
    let temperatureC: Double?
    let adapterWatts: Int?
    let adapterName: String
    let timeRemainingLabel: String
    let batteryProfile: PmsetProfileSettings
    let acProfile: PmsetProfileSettings
    let historyPoints: [BatteryLogPoint]
    let collectedAt: String
}

struct MacSpecRow: Identifiable {
    let id = UUID()
    let label: String
    let value: String
}

struct MacSpecsReport {
    let modelTitle: String
    let chipSummary: String
    let isPortableMac: Bool
    let hardwareRows: [MacSpecRow]
    let softwareRows: [MacSpecRow]
    let collectedAt: String
}

struct DiskSpaceInfo {
    let volumeName: String
    let totalBytes: Int64
    let availableBytes: Int64
    let usedBytes: Int64
    let usedFraction: Double
    let usedLabel: String
    let availableLabel: String
    let totalLabel: String
    let percentLabel: String
}

enum AppFilterMode: String, CaseIterable, Identifiable {
    case all = "All"
    case updates = "Updates Ready"
    case cli = "CLI"
    case pinned = "Pinned"
    case ghost = "Ghost"
    var id: String { rawValue }
}

enum AppSortMode: String, CaseIterable, Identifiable {
    case outdatedFirst = "Outdated First"
    case updatableFirst = "Xguard Updatable"
    case manualFirst = "In-App / Website"
    case alphabetical = "Sort A–Z"
    var id: String { rawValue }
}

enum AgentRiskLevel: String, CaseIterable, Identifiable {
    case suspicious = "SUSPECT"
    case review = "REVIEW"
    case orphaned = "ORPHANED"
    case trusted = "TRUSTED"
    case verified = "SIGNED"
    case xguard = "XGUARD"
    var id: String { rawValue }
}

enum AgentFilterMode: String, CaseIterable, Identifiable {
    case all = "All"
    case attention = "Suspect & Review"
    case orphaned = "Orphaned"
    case trusted = "Trusted"
    case active = "Active"
    var id: String { rawValue }
}

struct SelfUpdateAuditRow: Identifiable {
    let id = UUID()
    let label: String
    let detail: String
    let isWarning: Bool
}

struct ApfsSnapshotItem: Identifiable {
    let id: String
    let name: String
    let volume: String
    let diskId: String?
    let xid: String?
    let purgeable: String?
    let dateLabel: String
    let isTimeMachine: Bool
    let isProtectedOS: Bool
}

struct BackupBundleItem: Identifiable {
    let id: String
    let bundleName: String
    let appDisplayName: String
    let versionLabel: String
    let backupPath: String
    let targetRestorePath: String
    let dateLabel: String
    let timestamp: TimeInterval
    let sizeLabel: String
}

struct LaunchAgentEntry: Identifiable {
    let id: String
    let label: String
    let plistPath: String
    let scope: String
    let programPath: String?
    let runAtLoad: Bool
    let isEnabled: Bool
    let isOrphaned: Bool
    let isSelfXguard: Bool
    let requiresAdmin: Bool
    let isUserTrusted: Bool
    let riskLevel: AgentRiskLevel
    let riskReason: String
    let teamIdentifier: String?
}

struct StartupAppItem: Identifiable {
    let id: String
    let name: String
    let subtitle: String
    let kindLabel: String
    let appIconPath: String?
    let isLoginItem: Bool
    let loginAppPath: String?
    let plistPath: String?
    let agentLabel: String?
    let isEnabled: Bool
}

struct AppSecurityXRayReport: Identifiable {
    let id: String
    let item: DepItem
    let bundleId: String
    let appPath: String
    let architectures: String
    let teamId: String
    let pinnedTeamId: String?
    let teamPinMismatch: Bool
    let authority: String
    let hardenedRuntime: Bool
    let isSandboxed: Bool
    let entitlementsSummary: [String]
    let executableSha256: String
}

struct DryRunUpdateItem: Identifiable {
    let id: String
    let item: DepItem
    let sourceTarget: String
    let actionSummary: String
    let teamPinNote: String
    let teamMismatch: Bool
    let expectedSha256: String
    let estimatedSizeLabel: String
    let estimatedBytes: Int64
}

struct DryRunPlanReport: Identifiable {
    let id = UUID()
    let createdAtLabel: String
    let travelModeNote: String?
    let autoPruneNote: String
    let totalBytes: Int64
    let items: [DryRunUpdateItem]
}

final class AppIconCache {
    static let shared = AppIconCache()
    private let cache = NSCache<NSString, NSImage>()

    func icon(forFile path: String) -> NSImage {
        let key = path as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let img = NSWorkspace.shared.icon(forFile: path)
        img.size = NSSize(width: 28, height: 28)
        cache.setObject(img, forKey: key)
        return img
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
    @Published var activeCubeFace: CubeFace = .main
    @Published var cubeForward: Bool = true
    @Published var searchText: String = ""
    @Published var filterMode: AppFilterMode = .all
    @Published var isCheckingSelfUpdate: Bool = false
    @Published var selfUpdateRows: [SelfUpdateAuditRow] = []
    @Published var selfUpdateCheckedAt: String? = nil
    @Published var selfSignedOk: Bool = true
    @Published var pendingReleaseVer: String? = nil
    @Published var pendingReleaseUrl: String? = nil
    @Published var pendingReleaseShaUrl: String? = nil
    @Published var pendingReleaseIsPkg: Bool = false
    @Published var pendingReleasePage: String = ""
    @Published var firewallEnabled: Bool? = nil
    @Published var firewallDetail: String = "Checking macOS Firewall..."
    @Published var stealthEnabled: Bool? = nil
    @Published var stealthDetail: String = "Checking Firewall Stealth Mode..."
    @Published var gatekeeperEnabled: Bool? = nil
    @Published var gatekeeperDetail: String = "Checking Gatekeeper..."
    @Published var xprotectEnabled: Bool? = nil
    @Published var xprotectDetail: String = "Checking XProtect..."
    @Published var fileVaultEnabled: Bool? = nil
    @Published var fileVaultDetail: String = "Checking FileVault..."
    @Published var sipEnabled: Bool? = nil
    @Published var sipDetail: String = "Checking SIP..."
    @Published var timeMachineEnabled: Bool? = nil
    @Published var timeMachineDetail: String = "Checking Time Machine..."
    @Published var diskSpaceInfo: DiskSpaceInfo? = nil
    @Published var showHiddenFinderFiles: Bool = false
    @Published var isTogglingHiddenFiles: Bool = false
    @Published var edgeSnapEnabled: Bool = false
    @Published var isTogglingEdgeSnap: Bool = false
    @Published var apfsSnapshots: [ApfsSnapshotItem] = []
    @Published var isLoadingSnapshots: Bool = false
    @Published var isDeletingSnapshot: Bool = false
    @Published var deletingSnapshotId: String? = nil
    @Published var apfsStatusNote: String? = nil
    @Published var backupItems: [BackupBundleItem] = []
    @Published var isLoadingBackups: Bool = false
    @Published var isRestoringBackup: Bool = false
    @Published var activeBackupId: String? = nil
    @Published var backupStatusNote: String? = nil
    @Published var showAppManagementPrompt: Bool = false
    @Published var appManagementConfirmed: Bool = UserDefaults.standard.bool(forKey: "XguardAppManagementPromptDone")
    @Published var appManagementWarningNote: String? = nil
    @Published var isCompactHeader: Bool = UserDefaults.standard.bool(forKey: "XguardCompactHeader")
    @Published var appSortMode: AppSortMode = {
        if let raw = UserDefaults.standard.string(forKey: "XguardAppSortMode"),
           let mode = AppSortMode(rawValue: raw) {
            return mode
        }
        if let legacy = UserDefaults.standard.object(forKey: "XguardSortOutdatedFirst") as? Bool {
            return legacy ? .outdatedFirst : .alphabetical
        }
        return .outdatedFirst
    }()
    @Published var searchFocusTick: Int = 0
    @Published var batchUpdateCurrent: Int = 0
    @Published var batchUpdateTotal: Int = 0
    @Published var batchUpdateLabel: String = ""
    @Published var autoPruneBackups: Bool = (UserDefaults.standard.object(forKey: "XguardAutoPruneBackups") as? Bool) ?? true
    @Published var pauseOnBatteryOrHotspot: Bool = (UserDefaults.standard.object(forKey: "XguardPauseBatteryHotspot") as? Bool) ?? true
    @Published var quietHoursEnabled: Bool = UserDefaults.standard.bool(forKey: "XguardQuietHoursEnabled")
    @Published var quietStartHour: Int = (UserDefaults.standard.object(forKey: "XguardQuietStartHour") as? Int) ?? 22
    @Published var quietEndHour: Int = (UserDefaults.standard.object(forKey: "XguardQuietEndHour") as? Int) ?? 7
    @Published var isOnBatteryPower: Bool = false
    @Published var liveBatteryPercent: Int? = nil
    @Published var isHotspotOrConstrained: Bool = false
    @Published var powerReport: MacPowerStatusReport? = nil
    @Published var draftBatteryProfile: PmsetProfileSettings = PmsetProfileSettings()
    @Published var draftAcProfile: PmsetProfileSettings = PmsetProfileSettings()
    @Published var isLoadingPower: Bool = false
    @Published var isApplyingPower: Bool = false
    @Published var powerStatusNote: String? = nil
    @Published var launchAgents: [LaunchAgentEntry] = []
    @Published var isLoadingAgents: Bool = false
    @Published var activeAgentId: String? = nil
    @Published var agentsStatusNote: String? = nil
    @Published var agentFilterMode: AgentFilterMode = .all
    @Published var xRayReport: AppSecurityXRayReport? = nil
    @Published var isInspectingXRay: Bool = false
    @Published var dryRunPlan: DryRunPlanReport? = nil
    @Published var isPreparingDryRun: Bool = false
    @Published var profileStatusNote: String? = nil
    @Published var macSpecs: MacSpecsReport? = nil
    @Published var isLoadingMacSpecs: Bool = false
    @Published var startupApps: [StartupAppItem] = []
    @Published var isLoadingStartupApps: Bool = false
    @Published var activeStartupId: String? = nil
    @Published var startupStatusNote: String? = nil
    @Published var auditStatusNote: String? = nil
    @Published var manualOnlyReasons: [String: String] = (UserDefaults.standard.dictionary(forKey: "XguardManualOnlyAppsV1") as? [String: String]) ?? [:]
    @Published var manualOnlyUrls: [String: String] = (UserDefaults.standard.dictionary(forKey: "XguardManualOnlyUrlsV1") as? [String: String]) ?? [:]

    private let includeHomebrew = false
    private let includeMas = true
    private let scheduledLogRelPath = "Library/Logs/sequoiaguard.log"
    private let nightModeStorageKey = "SequoiaGuardNightMode"
    private let compactHeaderStorageKey = "XguardCompactHeader"
    private let appSortModeStorageKey = "XguardAppSortMode"
    private let sortOutdatedFirstStorageKey = "XguardSortOutdatedFirst"
    private let appMgmtPromptDoneKey = "XguardAppManagementPromptDone"
    private let extractorRevisionKey = "XguardExtractorRevision"
    private let pinnedTeamsStorageKey = "XguardPinnedTeamIDs"
    private let disabledLoginItemsKey = "XguardDisabledLoginItemsV1"
    private let manualOnlyAppsStorageKey = "XguardManualOnlyAppsV1"
    private let manualOnlyUrlsStorageKey = "XguardManualOnlyUrlsV1"
    private let autoPruneBackupsStorageKey = "XguardAutoPruneBackups"
    private let pauseBatteryHotspotStorageKey = "XguardPauseBatteryHotspot"
    private let quietHoursEnabledStorageKey = "XguardQuietHoursEnabled"
    private let quietStartHourStorageKey = "XguardQuietStartHour"
    private let quietEndHourStorageKey = "XguardQuietEndHour"
    private let lsRegisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    private var dirWatcherSources: [DispatchSourceFileSystemObject] = []
    private var autoScanDebounceWorkItem: DispatchWorkItem?
    private var periodicScanTimer: Timer?
    private var pathMonitor: NWPathMonitor?
    private var autoWatchStarted = false
    private var pendingAutoRescan = false
    private var hasCheckedAppMgmtOnboarding = false

    deinit {
        for src in dirWatcherSources {
            src.cancel()
        }
        dirWatcherSources.removeAll()
        periodicScanTimer?.invalidate()
        autoScanDebounceWorkItem?.cancel()
        pathMonitor?.cancel()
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

        // Clear false archive extraction blacklists from older builds now that native UDIF/bsdtar handles compressed DMGs
        if UserDefaults.standard.integer(forKey: extractorRevisionKey) < 2 {
            var filteredReasons = manualOnlyReasons
            var filteredUrls = manualOnlyUrls
            for (k, reason) in manualOnlyReasons {
                if reason.hasPrefix("Unsupported archive") || reason.hasPrefix("Installer format unsupported") || reason.hasPrefix("Could not extract vendor archive") {
                    filteredReasons.removeValue(forKey: k)
                    filteredUrls.removeValue(forKey: k)
                }
            }
            manualOnlyReasons = filteredReasons
            manualOnlyUrls = filteredUrls
            UserDefaults.standard.set(filteredReasons, forKey: manualOnlyAppsStorageKey)
            UserDefaults.standard.set(filteredUrls, forKey: manualOnlyUrlsStorageKey)
            UserDefaults.standard.set(2, forKey: extractorRevisionKey)
        }

        saveTravelPolicyEnv()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.isHotspotOrConstrained = path.isExpensive || path.isConstrained
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        pathMonitor = monitor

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

    func toggleCompactHeader() {
        isCompactHeader.toggle()
        UserDefaults.standard.set(isCompactHeader, forKey: compactHeaderStorageKey)
    }

    func setAppSortMode(_ mode: AppSortMode) {
        appSortMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: appSortModeStorageKey)
        UserDefaults.standard.set(mode == .outdatedFirst, forKey: sortOutdatedFirstStorageKey)
    }

    func requestSearchFocus() {
        if activeCubeFace != .main {
            showCubeFace(.main)
        }
        searchFocusTick += 1
    }

    func openAppManagementSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles") {
            NSWorkspace.shared.open(u)
        }
    }

    func maybePresentAppManagementOnboarding() {
        guard !hasCheckedAppMgmtOnboarding else { return }
        hasCheckedAppMgmtOnboarding = true
        guard !appManagementConfirmed else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self = self else { return }
            if !self.appManagementConfirmed {
                self.showAppManagementPrompt = true
            }
        }
    }

    func dismissAppManagementPrompt(markDone: Bool) {
        if markDone {
            UserDefaults.standard.set(true, forKey: appMgmtPromptDoneKey)
            appManagementConfirmed = true
            appManagementWarningNote = nil
        }
        showAppManagementPrompt = false
    }

    func flagAppManagementBlockedIfNeeded(_ errorText: String?) {
        let lower = (errorText ?? "").lowercased()
        guard lower.contains("operation not permitted") || lower.contains("permission denied") || lower.contains("not permitted") else { return }
        DispatchQueue.main.async {
            self.appManagementConfirmed = false
            UserDefaults.standard.set(false, forKey: self.appMgmtPromptDoneKey)
            self.appManagementWarningNote = "macOS blocked editing an app bundle — enable Xguard under Privacy & Security → App Management."
            if !self.showAppManagementPrompt {
                self.showAppManagementPrompt = true
            }
        }
    }

    func toggleAutoPruneBackups() {
        autoPruneBackups.toggle()
        UserDefaults.standard.set(autoPruneBackups, forKey: autoPruneBackupsStorageKey)
        if autoPruneBackups {
            loadBackups()
        }
    }

    func setPauseOnBatteryOrHotspot(_ enabled: Bool) {
        pauseOnBatteryOrHotspot = enabled
        UserDefaults.standard.set(enabled, forKey: pauseBatteryHotspotStorageKey)
        saveTravelPolicyEnv()
    }

    func setQuietHoursEnabled(_ enabled: Bool) {
        quietHoursEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: quietHoursEnabledStorageKey)
        saveTravelPolicyEnv()
    }

    func setQuietStartHour(_ hour: Int) {
        let clamped = max(0, min(23, hour))
        quietStartHour = clamped
        UserDefaults.standard.set(clamped, forKey: quietStartHourStorageKey)
        saveTravelPolicyEnv()
    }

    func setQuietEndHour(_ hour: Int) {
        let clamped = max(0, min(23, hour))
        quietEndHour = clamped
        UserDefaults.standard.set(clamped, forKey: quietEndHourStorageKey)
        saveTravelPolicyEnv()
    }

    func isWithinQuietHours(date: Date = Date()) -> Bool {
        guard quietHoursEnabled else { return false }
        let hr = Calendar.current.component(.hour, from: date)
        if quietStartHour > quietEndHour {
            return hr >= quietStartHour || hr < quietEndHour
        } else if quietStartHour < quietEndHour {
            return hr >= quietStartHour && hr < quietEndHour
        }
        return false
    }

    var travelModePauseReason: String? {
        if pauseOnBatteryOrHotspot && isOnBatteryPower {
            return "Battery Power (Travel Mode)"
        }
        if pauseOnBatteryOrHotspot && isHotspotOrConstrained {
            return "Hotspot / Low-Data Network (Travel Mode)"
        }
        if isWithinQuietHours() {
            return "Quiet Hours (\(quietStartHour):00–\(quietEndHour):00)"
        }
        return nil
    }

    private func saveTravelPolicyEnv() {
        let dir = homePath(".config/sequoiaguard")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let content = [
            "PAUSE_BATTERY_HOTSPOT=\(pauseOnBatteryOrHotspot ? "1" : "0")",
            "QUIET_HOURS_ENABLED=\(quietHoursEnabled ? "1" : "0")",
            "QUIET_START_HOUR=\(quietStartHour)",
            "QUIET_END_HOUR=\(quietEndHour)"
        ].joined(separator: "\n") + "\n"
        try? content.write(toFile: dir + "/travel-policy.env", atomically: true, encoding: .utf8)
    }

    func showCubeFace(_ target: CubeFace, toggleIfSame: Bool = false) {
        let resolved: CubeFace = (toggleIfSame && activeCubeFace == target) ? .main : target
        let triggerFaceLoad: (CubeFace) -> Void = { [weak self] face in
            guard let self = self else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                if face == .updates && self.selfUpdateRows.isEmpty && !self.isCheckingSelfUpdate {
                    self.checkSelfUpdatesAndSecurity()
                } else if face == .backups {
                    if !self.isLoadingBackups { self.loadBackups() }
                    if !self.isLoadingSnapshots { self.loadApfsSnapshots() }
                } else if face == .agents && !self.isLoadingAgents {
                    self.loadLaunchAgents()
                } else if face == .myMac {
                    if self.macSpecs == nil && !self.isLoadingMacSpecs { self.loadMacSpecs() }
                    if !self.isLoadingStartupApps { self.loadStartupApps() }
                } else if face == .power {
                    if !self.isLoadingPower { self.loadPowerStatus() }
                } else if face == .audit {
                    self.refreshSystemIndicators()
                    if !self.isLoadingAgents { self.loadLaunchAgents() }
                    if !self.isLoadingStartupApps { self.loadStartupApps() }
                }
            }
        }
        guard activeCubeFace != resolved else {
            triggerFaceLoad(resolved)
            return
        }
        let nextForward: Bool
        if resolved == .main {
            nextForward = false
        } else if activeCubeFace == .main {
            nextForward = true
        } else {
            nextForward = resolved.rawValue > activeCubeFace.rawValue
        }
        cubeForward = nextForward
        withAnimation(.easeOut(duration: 0.24)) {
            self.activeCubeFace = resolved
        }
        triggerFaceLoad(resolved)
    }

    private func itemSortPriority(_ item: DepItem) -> Int {
        switch appSortMode {
        case .outdatedFirst:
            if item.isOutdated && !item.isPinned && item.brokenReason == nil { return 0 }
            if item.brokenReason != nil { return 1 }
            if item.isPinned && item.isOutdated { return 2 }
            return 3
        case .updatableFirst:
            if item.brokenReason != nil { return 5 }
            if canShowUpdateButton(item) {
                if item.isOutdated && !item.isPinned { return 0 }
                if item.isPinned { return 2 }
                return 1
            }
            return manualUpdateReason(for: item) != nil ? 3 : 4
        case .manualFirst:
            if item.brokenReason != nil { return 5 }
            if manualUpdateReason(for: item) != nil {
                return item.isOutdated ? 0 : 1
            }
            if hasUnknownVersion(item) { return 2 }
            if canShowUpdateButton(item) && item.isOutdated { return 3 }
            return 4
        case .alphabetical:
            return 0
        }
    }

    var filteredItems: [DepItem] {
        let base: [DepItem]
        switch filterMode {
        case .all:
            base = items
        case .updates:
            base = items.filter { $0.isOutdated && !$0.isPinned && $0.brokenReason == nil }
        case .cli:
            base = items.filter { $0.manager == "Homebrew Formula" || ($0.appPath == nil && $0.brokenReason == nil) }
        case .pinned:
            base = items.filter { $0.isPinned }
        case .ghost:
            base = items.filter { $0.brokenReason != nil }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched = q.isEmpty ? base : base.filter { item in
            item.name.lowercased().contains(q)
                || item.manager.lowercased().contains(q)
                || (item.appPath?.lowercased().contains(q) ?? false)
                || item.installedVersion.lowercased().contains(q)
                || item.latestVersion.lowercased().contains(q)
        }
        if appSortMode == .alphabetical {
            return matched.sorted { $0.name.lowercased() < $1.name.lowercased() }
        }
        return matched.sorted { a, b in
            let pa = itemSortPriority(a)
            let pb = itemSortPriority(b)
            if pa != pb { return pa < pb }
            return a.name.lowercased() < b.name.lowercased()
        }
    }

    func countForFilter(_ mode: AppFilterMode) -> Int {
        switch mode {
        case .all: return items.count
        case .updates: return items.filter { $0.isOutdated && !$0.isPinned && $0.brokenReason == nil }.count
        case .cli: return items.filter { $0.manager == "Homebrew Formula" || ($0.appPath == nil && $0.brokenReason == nil) }.count
        case .pinned: return items.filter { $0.isPinned }.count
        case .ghost: return items.filter { $0.brokenReason != nil }.count
        }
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

    private func loadPinnedTeamIds() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: pinnedTeamsStorageKey) as? [String: String] ?? [:]
    }

    func pinnedTeamId(for bundleId: String) -> String? {
        guard !bundleId.isEmpty else { return nil }
        let val = loadPinnedTeamIds()[bundleId]
        guard let t = val, !t.isEmpty, t != "not set" else { return nil }
        return t
    }

    private func savePinnedTeamId(_ teamId: String, for bundleId: String, overwrite: Bool = false) {
        guard !bundleId.isEmpty, !teamId.isEmpty, teamId != "not set" else { return }
        var map = loadPinnedTeamIds()
        if map[bundleId] == nil || (overwrite && map[bundleId] != teamId) {
            map[bundleId] = teamId
            UserDefaults.standard.set(map, forKey: pinnedTeamsStorageKey)
        }
    }

    func trustNewTeamId(_ teamId: String, for bundleId: String) {
        savePinnedTeamId(teamId, for: bundleId, overwrite: true)
        statusMessage = "Updated pinned Apple Team ID for \(bundleId) to \(teamId)."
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
        refreshSystemIndicators()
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

                    let applyCatalogMatch: (VendorCatalogEntry) -> Void = { cat in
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
                    }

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
                            if let cat = catalogMatch, cat.downloadUrl != nil,
                               !DepItemCompare.isPlaceholder(cat.version),
                               DepItemCompare.isNewer(
                                   latest: cat.version,
                                   latestBuild: cat.build,
                                   thanInstalled: sparkle.version,
                                   installedBuild: sparkle.build,
                                   sourceIsCask: true,
                                   allowPrerelease: wantsPre
                               ) {
                                managerLabel = "Sparkle + Vendor Cask"
                                applyCatalogMatch(cat)
                            }
                        } else if let cat = catalogMatch {
                            managerLabel = "Vendor Website"
                            applyCatalogMatch(cat)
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
                        applyCatalogMatch(cat)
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
            let sharedPinnedSet = self.loadPinnedSet()
            for f in brewFormulae {
                guard let name = f["name"] as? String else { continue }
                let installedList = f["installed"] as? [[String: Any]]
                let installed = (installedList?.first?["version"] as? String) ?? "installed"
                let latest = (f["versions"] as? [String: Any])?["stable"] as? String ?? installed
                let outdated = f["outdated"] as? Bool ?? false
                let pinned = (f["pinned"] as? Bool ?? false) || sharedPinnedSet.contains(name.lowercased())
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

    func isVersionUnknown(_ raw: String) -> Bool {
        DepItemCompare.isPlaceholder(raw)
    }

    func hasUnknownVersion(_ item: DepItem) -> Bool {
        isVersionUnknown(item.installedVersion) || isVersionUnknown(item.latestVersion)
    }

    private func manualAppStorageKey(_ item: DepItem) -> String {
        if let p = item.appPath, !p.isEmpty {
            return URL(fileURLWithPath: p).lastPathComponent.lowercased()
        }
        return item.manager.lowercased() + ":" + item.name.lowercased()
    }

    func isLearnedManualOnly(_ item: DepItem) -> Bool {
        let key = manualAppStorageKey(item)
        guard manualOnlyReasons[key] != nil else { return false }
        if let recordedUrl = manualOnlyUrls[key], let currentDl = item.downloadUrl, recordedUrl != currentDl {
            return false
        }
        return true
    }

    func manualUpdateReason(for item: DepItem) -> String? {
        guard item.brokenReason == nil else { return nil }
        let key = manualAppStorageKey(item)
        if let learned = manualOnlyReasons[key] {
            if let recordedUrl = manualOnlyUrls[key], let currentDl = item.downloadUrl, recordedUrl != currentDl {
                // Vendor download URL changed since last failure — allow re-testing
            } else {
                return learned
            }
        }
        if item.manager == "Built-in / Vendor Updater" {
            return "Self-updating app — update inside the app (Open) or via Official Website"
        }
        let hasCliOrStore = item.manager == "Mac App Store"
            || item.manager == "Homebrew Formula"
            || item.manager == "Homebrew Cask"
        if item.downloadUrl == nil && !hasCliOrStore {
            return "No direct archive available — update inside the app (Open) or via Official Website"
        }
        if let dl = item.downloadUrl?.lowercased(), (dl.hasSuffix(".pkg") || dl.hasSuffix(".mpkg")) {
            return "Uses a .pkg installer — update via Official Website or inside the app"
        }
        return nil
    }

    func canShowUpdateButton(_ item: DepItem) -> Bool {
        if item.brokenReason != nil || hasUnknownVersion(item) { return false }
        return manualUpdateReason(for: item) == nil
    }

    func recordManualOnlyApp(_ item: DepItem, reason: String) {
        let key = manualAppStorageKey(item)
        var reasons = manualOnlyReasons
        reasons[key] = reason
        manualOnlyReasons = reasons
        UserDefaults.standard.set(reasons, forKey: manualOnlyAppsStorageKey)
        if let dl = item.downloadUrl {
            var urls = manualOnlyUrls
            urls[key] = dl
            manualOnlyUrls = urls
            UserDefaults.standard.set(urls, forKey: manualOnlyUrlsStorageKey)
        }
    }

    func clearManualOnlyApp(_ item: DepItem) {
        let key = manualAppStorageKey(item)
        var reasons = manualOnlyReasons
        reasons.removeValue(forKey: key)
        manualOnlyReasons = reasons
        UserDefaults.standard.set(reasons, forKey: manualOnlyAppsStorageKey)
        var urls = manualOnlyUrls
        urls.removeValue(forKey: key)
        manualOnlyUrls = urls
        UserDefaults.standard.set(urls, forKey: manualOnlyUrlsStorageKey)
        failedIds.remove(item.id)
        statusMessage = "Auto-update check reset for \(item.name) — you can retry Update."
    }

    func canAutoUpdate(_ item: DepItem) -> Bool {
        if item.isPinned || item.brokenReason != nil { return false }
        if hasUnknownVersion(item) { return false }
        if manualUpdateReason(for: item) != nil { return false }
        let hasUpdater = item.downloadUrl != nil
            || item.manager == "Mac App Store"
            || item.manager == "Homebrew Formula"
            || item.manager == "Homebrew Cask"
        guard hasUpdater else { return false }
        return item.isOutdated
    }

    private func runningAppsForPath(_ appPath: String) -> [NSRunningApplication] {
        var matched: [NSRunningApplication] = []
        var seenPids = Set<pid_t>()
        if let bid = readRawPlistDict(atPath: appPath + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String,
           !bid.isEmpty {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bid) {
                if seenPids.insert(app.processIdentifier).inserted {
                    matched.append(app)
                }
            }
        }
        let normTarget = URL(fileURLWithPath: appPath).standardizedFileURL.path
        for app in NSWorkspace.shared.runningApplications {
            if let bUrl = app.bundleURL?.standardizedFileURL.path, bUrl == normTarget {
                if seenPids.insert(app.processIdentifier).inserted {
                    matched.append(app)
                }
            }
        }
        return matched
    }

    private func isAppCurrentlyRunning(at appPath: String) -> Bool {
        return !runningAppsForPath(appPath).isEmpty
    }

    private func quitRunningApplications(_ apps: [NSRunningApplication], timeout: TimeInterval = 2.8) {
        guard !apps.isEmpty else { return }
        DispatchQueue.main.async {
            for app in apps where !app.isTerminated {
                _ = app.terminate()
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if apps.allSatisfy({ $0.isTerminated }) {
                break
            }
            usleep(120_000)
        }
    }

    private func relaunchAppBundle(at appPath: String) {
        guard FileManager.default.fileExists(atPath: appPath) else { return }
        DispatchQueue.main.async {
            let url = URL(fileURLWithPath: appPath)
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
        }
    }

    private func promptQuitRunningApps(_ runningList: [(item: DepItem, path: String, apps: [NSRunningApplication])]) -> (proceed: Bool, shouldQuit: Bool) {
        guard !runningList.isEmpty else { return (true, false) }
        let alert = NSAlert()
        alert.alertStyle = .informational
        if runningList.count == 1, let single = runningList.first {
            alert.messageText = "\(single.item.name) is currently running"
            alert.informativeText = "Updating an open app (especially browsers or Electron apps) can cause helper mismatches or keep the previous version active until restarted.\n\nQuit \(single.item.name), install the update, and relaunch it automatically?"
            alert.addButton(withTitle: "Quit & Update")
            alert.addButton(withTitle: "Update Anyway")
            alert.addButton(withTitle: "Cancel")
        } else {
            let previewNames = runningList.prefix(6).map { "• " + $0.item.name }.joined(separator: "\n")
            let extra = runningList.count > 6 ? "\n• ...and \(runningList.count - 6) more" : ""
            alert.messageText = "\(runningList.count) open app(s) detected"
            alert.informativeText = "\(previewNames)\(extra)\n\nUpdating running apps can cause helper/extension mismatches or keep the previous version loaded until restarted.\n\nQuit these open apps before updating and relaunch them afterward?"
            alert.addButton(withTitle: "Quit Open Apps & Update")
            alert.addButton(withTitle: "Update Anyway")
            alert.addButton(withTitle: "Cancel")
        }
        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn { return (true, true) }
        if resp == .alertSecondButtonReturn { return (true, false) }
        return (false, false)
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

    private struct StagedAppUpdate {
        let item: DepItem
        let tmpDir: String
        let newAppPath: String
        let targetAppPath: String
    }

    func updateSingle(_ item: DepItem) {
        guard !isUpdating else { return }
        guard canAutoUpdate(item) else {
            if let manualReason = manualUpdateReason(for: item) {
                statusMessage = "\(item.name): \(manualReason)"
            } else {
                statusMessage = hasUnknownVersion(item)
                    ? "Cannot auto-update \(item.name): installed version is Unknown."
                    : "No automated update package for \(item.name) — use Official Website or Open."
            }
            return
        }

        var appsToQuit: [NSRunningApplication] = []
        var relaunchTargetAfterUpdate: String? = nil
        if let appPath = item.appPath {
            let running = runningAppsForPath(appPath)
            if !running.isEmpty {
                let decision = promptQuitRunningApps([(item: item, path: appPath, apps: running)])
                guard decision.proceed else {
                    statusMessage = "Cancelled update for \(item.name) (app still open)."
                    return
                }
                if decision.shouldQuit {
                    appsToQuit = running
                    relaunchTargetAfterUpdate = appPath
                }
            }
        }

        isUpdating = true
        updatingId = item.id
        failedIds.remove(item.id)
        statusMessage = appsToQuit.isEmpty ? "Updating only \(item.name)..." : "Quitting \(item.name) & updating..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            if !appsToQuit.isEmpty {
                self.quitRunningApplications(appsToQuit)
            }

            if let dl = item.downloadUrl, let targetPath = item.appPath {
                let stagedRes = self.stageSparkleUpdate(item: item, downloadUrl: dl, targetAppPath: targetPath)
                let finalRes: (ok: Bool, message: String)
                let learnedManualReason = stagedRes.manualOnlyReason
                if let staged = stagedRes.staged {
                    defer { try? FileManager.default.removeItem(atPath: staged.tmpDir) }
                    let direct = self.tryDirectUserReplace(newAppPath: staged.newAppPath, targetAppPath: staged.targetAppPath)
                    let stillRunning = self.isAppCurrentlyRunning(at: targetPath)
                    let runningSuffix = stillRunning ? " (relaunch \(item.name) to switch to new version)" : ""
                    if direct.ok {
                        let relaunchedNote = (relaunchTargetAfterUpdate != nil && !stillRunning) ? " · relaunched" : ""
                        finalRes = (true, "Updated \(item.name) cleanly (0 prompts)\(runningSuffix)\(relaunchedNote).")
                    } else {
                        let batchRes = self.replaceAppsBatchWithOsascript([staged])
                        if batchRes.succeededIds.contains(item.id) {
                            let relaunchedNote = (relaunchTargetAfterUpdate != nil && !self.isAppCurrentlyRunning(at: targetPath)) ? " · relaunched" : ""
                            finalRes = (true, "Updated \(item.name) (ownership repaired for 0-prompt future updates)\(runningSuffix)\(relaunchedNote).")
                        } else {
                            self.flagAppManagementBlockedIfNeeded(direct.error)
                            finalRes = (false, batchRes.message)
                        }
                    }
                } else {
                    finalRes = (false, stagedRes.error ?? "Failed preparing update for \(item.name).")
                }
                DispatchQueue.main.async {
                    self.logOutput += "\n[\(item.manager)] \(item.name): \(finalRes.message)\n"
                    if finalRes.ok {
                        self.refreshUpdatedItem(id: item.id, targetAppPath: targetPath)
                        if let rPath = relaunchTargetAfterUpdate {
                            self.relaunchAppBundle(at: rPath)
                        }
                    } else {
                        self.failedIds.insert(item.id)
                        if let mReason = learnedManualReason {
                            self.recordManualOnlyApp(item, reason: mReason)
                        }
                    }
                    self.isUpdating = false
                    self.updatingId = nil
                    self.statusMessage = finalRes.message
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
                    if let rPath = relaunchTargetAfterUpdate {
                        self.relaunchAppBundle(at: rPath)
                    }
                    self.statusMessage = "Updated \(item.name)."
                } else {
                    self.failedIds.insert(item.id)
                    self.flagAppManagementBlockedIfNeeded(combined)
                    self.statusMessage = "Update notice for \(item.name) — try Official Website or Open."
                }
                self.isUpdating = false
                self.updatingId = nil
            }
        }
    }

    private func tryDirectUserReplace(newAppPath: String, targetAppPath: String) -> (ok: Bool, error: String?) {
        let fm = FileManager.default
        let parentDir = URL(fileURLWithPath: targetAppPath).deletingLastPathComponent().path
        let attrs = try? fm.attributesOfItem(atPath: targetAppPath)
        let ownerUid = (attrs?[.ownerAccountID] as? NSNumber)?.uint32Value
        let userOwned = (ownerUid == getuid())
        let infoPath = targetAppPath + "/Contents/Info.plist"
        let nestedWritable = !fm.fileExists(atPath: infoPath) || fm.isWritableFile(atPath: infoPath)
        guard userOwned && fm.isWritableFile(atPath: targetAppPath) && fm.isWritableFile(atPath: parentDir) && nestedWritable else {
            return (false, "Requires admin permission")
        }
        let bundleName = URL(fileURLWithPath: targetAppPath).lastPathComponent
        let backupDir = homePath(".config/sequoiaguard/backups")
        try? fm.createDirectory(atPath: backupDir, withIntermediateDirectories: true)
        let backupPath = backupDir + "/" + bundleName + "." + String(Int(Date().timeIntervalSince1970))
        do {
            try fm.moveItem(atPath: targetAppPath, toPath: backupPath)
            let cpRes = runShell("ditto " + shellEscape(newAppPath) + " " + shellEscape(targetAppPath))
            if cpRes.status == 0 {
                refreshLaunchServicesAndTouch(targetAppPath)
                if autoPruneBackups { pruneOldBackups(maxPerApp: 2) }
                return (true, nil)
            }
            try? fm.moveItem(atPath: backupPath, toPath: targetAppPath)
            return (false, cpRes.stderr.isEmpty ? "ditto failed" : cpRes.stderr)
        } catch {
            let errDesc = error.localizedDescription
            if errDesc.lowercased().contains("operation not permitted") || (error as NSError).code == NSFileWriteNoPermissionError {
                DispatchQueue.main.async {
                    self.appManagementWarningNote = "Enable App Management permission so Xguard can update apps without repeated prompts."
                }
            }
            return (false, errDesc)
        }
    }

    private func replaceAppWithOsascript(name: String, newAppPath: String, targetAppPath: String) -> (ok: Bool, message: String) {
        let uid = getuid()
        let gid = getgid()
        let backupDir = homePath(".config/sequoiaguard/backups")
        try? FileManager.default.createDirectory(atPath: backupDir, withIntermediateDirectories: true)
        let bundleName = URL(fileURLWithPath: targetAppPath).lastPathComponent
        let backupPath = backupDir + "/" + bundleName + "." + String(Int(Date().timeIntervalSince1970))
        let shellCmd = "mkdir -p " + shellEscape(backupDir) + " && if [ -e " + shellEscape(targetAppPath) + " ]; then mv " + shellEscape(targetAppPath) + " " + shellEscape(backupPath) + "; fi && ditto " + shellEscape(newAppPath) + " " + shellEscape(targetAppPath) + " && chown -Rh \(uid):\(gid) " + shellEscape(targetAppPath) + " && if [ -e " + shellEscape(backupPath) + " ]; then chown -Rh \(uid):\(gid) " + shellEscape(backupPath) + "; fi"
        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let osa = runShell("/usr/bin/osascript -e " + shellEscape("do shell script \"\(escapedForAppleScript)\" with administrator privileges"))
        if osa.status == 0 && FileManager.default.fileExists(atPath: targetAppPath) {
            refreshLaunchServicesAndTouch(targetAppPath)
            if autoPruneBackups { pruneOldBackups(maxPerApp: 2) }
            return (true, "Updated \(name) cleanly.")
        }
        return (false, "Admin authorization cancelled or failed for \(name).")
    }

    private func replaceAppsBatchWithOsascript(_ batch: [StagedAppUpdate]) -> (succeededIds: Set<String>, message: String) {
        guard !batch.isEmpty else { return ([], "No apps queued.") }
        let fm = FileManager.default
        let backupDir = homePath(".config/sequoiaguard/backups")
        try? fm.createDirectory(atPath: backupDir, withIntermediateDirectories: true)
        let uid = getuid()
        let gid = getgid()
        let ts = String(Int(Date().timeIntervalSince1970))

        var commands: [String] = ["mkdir -p " + shellEscape(backupDir)]
        for (idx, entry) in batch.enumerated() {
            let bundleName = URL(fileURLWithPath: entry.targetAppPath).lastPathComponent
            let backupPath = backupDir + "/" + bundleName + "." + ts + "." + String(idx)
            let step = "if [ -e " + shellEscape(entry.targetAppPath) + " ]; then mv " + shellEscape(entry.targetAppPath) + " " + shellEscape(backupPath) + "; fi && ditto " + shellEscape(entry.newAppPath) + " " + shellEscape(entry.targetAppPath) + " && chown -Rh \(uid):\(gid) " + shellEscape(entry.targetAppPath) + " && if [ -e " + shellEscape(backupPath) + " ]; then chown -Rh \(uid):\(gid) " + shellEscape(backupPath) + "; fi"
            commands.append(step)
        }
        let shellCmd = commands.joined(separator: " ; ")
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
        } catch {
            return ([], "Admin authorization failed: \(error.localizedDescription)")
        }

        guard osaProc.terminationStatus == 0 else {
            return ([], "Admin authorization cancelled or failed.")
        }
        var succeeded: Set<String> = []
        for entry in batch where fm.fileExists(atPath: entry.targetAppPath) {
            refreshLaunchServicesAndTouch(entry.targetAppPath)
            succeeded.insert(entry.item.id)
        }
        if autoPruneBackups { pruneOldBackups(maxPerApp: 2) }
        let names = batch.map { $0.item.name }.joined(separator: ", ")
        return (succeeded, "Updated \(succeeded.count)/\(batch.count) protected app(s) with 1 admin prompt (\(names)).")
    }

    private func isRealNonSymlinkDirectory(atPath path: String) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let ftype = attrs[.type] as? FileAttributeType else {
            return false
        }
        return ftype == .typeDirectory
    }

    private func findAppBundle(inside rootDir: String, preferredName: String, maxDepth: Int = 3) -> String? {
        let fm = FileManager.default
        let direct = rootDir + "/" + preferredName
        if fm.fileExists(atPath: direct) && isRealNonSymlinkDirectory(atPath: direct) { return direct }
        var queue: [(dir: String, depth: Int)] = [(rootDir, 0)]
        var fallbackApp: String? = nil
        while !queue.isEmpty {
            let cur = queue.removeFirst()
            guard let entries = try? fm.contentsOfDirectory(atPath: cur.dir) else { continue }
            for entry in entries {
                if entry.hasPrefix(".") || entry == "__MACOSX" { continue }
                let full = cur.dir + "/" + entry
                if entry == preferredName && isRealNonSymlinkDirectory(atPath: full) {
                    return full
                }
                if entry.hasSuffix(".app") && isRealNonSymlinkDirectory(atPath: full) {
                    if fallbackApp == nil { fallbackApp = full }
                    continue
                }
                if cur.depth < maxDepth && isRealNonSymlinkDirectory(atPath: full) {
                    queue.append((full, cur.depth + 1))
                }
            }
        }
        return fallbackApp
    }

    private func containsPkgInstaller(inside rootDir: String, maxDepth: Int = 2) -> Bool {
        let fm = FileManager.default
        var queue: [(dir: String, depth: Int)] = [(rootDir, 0)]
        while !queue.isEmpty {
            let cur = queue.removeFirst()
            guard let entries = try? fm.contentsOfDirectory(atPath: cur.dir) else { continue }
            for entry in entries {
                if entry.hasPrefix(".") || entry == "__MACOSX" { continue }
                let lower = entry.lowercased()
                if lower.hasSuffix(".pkg") || lower.hasSuffix(".mpkg") {
                    return true
                }
                if cur.depth < maxDepth {
                    let full = cur.dir + "/" + entry
                    if isRealNonSymlinkDirectory(atPath: full) && !lower.hasSuffix(".app") {
                        queue.append((full, cur.depth + 1))
                    }
                }
            }
        }
        return false
    }

    private func hasUdifKolyTrailer(atPath path: String) -> Bool {
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { fh.closeFile() }
        let size = fh.seekToEndOfFile()
        guard size >= 512 else { return false }
        fh.seek(toFileOffset: size - 512)
        let magic = fh.readData(ofLength: 4)
        return magic.count == 4 && String(data: magic, encoding: .ascii) == "koly"
    }

    private func parseHdiutilMountPoint(from output: String) -> String? {
        guard let xmlStart = output.range(of: "<?xml") else { return nil }
        let xmlString = String(output[xmlStart.lowerBound...])
        guard let data = xmlString.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else {
            return nil
        }
        let points = entities.compactMap { $0["mount-point"] as? String }.filter { !$0.isEmpty }
        if let appVol = points.first(where: { mp in
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: mp)) ?? []
            return contents.contains(where: { $0.hasSuffix(".app") || $0.lowercased().hasSuffix(".pkg") })
        }) {
            return appVol
        }
        return points.first
    }

    private func mountDmgSilently(dmgPath: String, tmpDir: String) -> (mountPoint: String?, convertedImage: String?, error: String?) {
        let attachCmd = "printf 'Y\\nY\\n' | /usr/bin/hdiutil attach -nobrowse -readonly -noverify -noautoopen -plist " + shellEscape(dmgPath) + " 2>&1"
        let res1 = runShell(attachCmd)
        if res1.status == 0, let mp1 = parseHdiutilMountPoint(from: res1.stdout) {
            return (mp1, nil, nil)
        }

        // Retry after converting quirky/compressed UDIF images (zlib/bzip2/lzfse/ADC) via native hdiutil convert
        let convertedBase = tmpDir + "/converted"
        let convRes = runShell("/usr/bin/hdiutil convert " + shellEscape(dmgPath) + " -format UDTO -o " + shellEscape(convertedBase) + " >/dev/null 2>&1")
        let cdrPath = convertedBase + ".cdr"
        if convRes.status == 0 && FileManager.default.fileExists(atPath: cdrPath) {
            let attachCmd2 = "printf 'Y\\nY\\n' | /usr/bin/hdiutil attach -nobrowse -readonly -noverify -noautoopen -plist " + shellEscape(cdrPath) + " 2>&1"
            let res2 = runShell(attachCmd2)
            if res2.status == 0, let mp2 = parseHdiutilMountPoint(from: res2.stdout) {
                return (mp2, cdrPath, nil)
            }
        }
        let conciseErr = res1.stdout.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("<?xml") && !$0.hasPrefix("<") }
            .last ?? "hdiutil attach failed (exit \(res1.status))"
        return (nil, FileManager.default.fileExists(atPath: cdrPath) ? cdrPath : nil, conciseErr)
    }

    private func stageSparkleUpdate(item: DepItem, downloadUrl: String, targetAppPath: String) -> (staged: StagedAppUpdate?, error: String?, manualOnlyReason: String?) {
        let name = item.name
        let bundleId = (readRawPlistDict(atPath: targetAppPath + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String) ?? ""
        let oldTeam = teamIdentifier(at: targetAppPath)
        guard !oldTeam.isEmpty else {
            return (nil, "Skipped \(name): could not read Apple Team ID signature.", nil)
        }
        if !bundleId.isEmpty, let pinned = pinnedTeamId(for: bundleId), pinned != oldTeam {
            return (nil, "Security Block (\(name)): installed Team ID '\(oldTeam)' does not match pinned Team ID '\(pinned)'.", nil)
        }
        if !bundleId.isEmpty && oldTeam != "not set" {
            savePinnedTeamId(oldTeam, for: bundleId)
        }
        guard let url = URL(string: downloadUrl), url.scheme == "https" else {
            return (nil, "Invalid download URL for \(name).", "Vendor URL missing HTTPS — update via Official Website or inside the app")
        }

        let tmpDir = NSTemporaryDirectory() + "xg-upd-" + UUID().uuidString
        let fm = FileManager.default
        try? fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        var keepTmpDir = false
        defer {
            if !keepTmpDir {
                try? fm.removeItem(atPath: tmpDir)
            }
        }

        let archivePath = tmpDir + "/update.bin"
        let dlRes = runShell("curl -fSL -A 'Xguard/1.0' " + shellEscape(downloadUrl) + " -o " + shellEscape(archivePath))
        guard dlRes.status == 0 else {
            return (nil, "Download failed for \(name).", nil)
        }

        if let expected = item.expectedSha256?.lowercased(), expected.count == 64 {
            let shaRes = runShell("shasum -a 256 " + shellEscape(archivePath) + " | awk '{print $1}'")
            let actual = shaRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard actual == expected else {
                return (nil, "Rejected \(name): SHA-256 checksum mismatch.", nil)
            }
        }

        let extractDir = tmpDir + "/extracted"
        try? fm.createDirectory(atPath: extractDir, withIntermediateDirectories: true)
        var mountedDmgPoint: String? = nil
        var convertedDmgPath: String? = nil
        defer {
            if let mp = mountedDmgPoint {
                _ = runShell("/usr/bin/hdiutil detach " + shellEscape(mp) + " -quiet -force >/dev/null 2>&1 || true")
            }
            if let conv = convertedDmgPath {
                try? fm.removeItem(atPath: conv)
            }
        }

        let fileType = runShell("file -b " + shellEscape(archivePath)).stdout.lowercased()
        let urlPathLower = url.path.lowercased()
        let urlExt = url.pathExtension.lowercased()
        let isUdifDmg = hasUdifKolyTrailer(atPath: archivePath)
            || urlExt == "dmg"
            || fileType.contains("disk image")
            || fileType.contains("udif")
            || fileType.contains("apple_driver")
        let isPkgFile = urlExt == "pkg" || urlExt == "mpkg" || fileType.contains("xar archive")
        let isZipFile = urlExt == "zip" || fileType.contains("zip archive")
        let isTarArchive = fileType.contains("tar archive")
            || urlPathLower.hasSuffix(".tar.xz") || urlExt == "txz"
            || urlPathLower.hasSuffix(".tar.bz2") || urlExt == "tbz2" || urlExt == "tbz"
            || urlPathLower.hasSuffix(".tar.gz") || urlExt == "tgz"
            || urlExt == "tar"

        var inspectRoot = extractDir

        if fileType.contains("html") || fileType.contains("ascii text") || fileType.contains("utf-8 text") {
            return (nil, "\(name) download link returned a webpage — update via Official Website or inside the app.", "Vendor serves a download webpage — use Official Website or Open")
        } else if isPkgFile {
            return (nil, "\(name) uses a .pkg installer — update via Official Website or inside the app.", "Uses a .pkg installer — update via Official Website or inside the app")
        } else if isUdifDmg {
            let dmgPath = tmpDir + "/update.dmg"
            try? fm.moveItem(atPath: archivePath, toPath: dmgPath)
            let mountRes = mountDmgSilently(dmgPath: dmgPath, tmpDir: tmpDir)
            convertedDmgPath = mountRes.convertedImage
            if let mp = mountRes.mountPoint {
                mountedDmgPoint = mp
                inspectRoot = mp
            } else {
                // Rare fallback if a .dmg download actually wrapped a zip or tar archive
                let dittoTry = runShell("ditto -xk " + shellEscape(dmgPath) + " " + shellEscape(extractDir))
                if dittoTry.status != 0 {
                    let bsdtarTry = runShell("/usr/bin/tar -xf " + shellEscape(dmgPath) + " -C " + shellEscape(extractDir))
                    guard bsdtarTry.status == 0 else {
                        let detail = mountRes.error ?? "Failed opening disk image"
                        return (nil, "Failed opening \(name) installer image (\(detail)).", "Disk image format unsupported — update via Official Website or Open")
                    }
                }
            }
        } else if isZipFile {
            let unz = runShell("ditto -xk " + shellEscape(archivePath) + " " + shellEscape(extractDir))
            if unz.status != 0 {
                let unzipFallback = runShell("/usr/bin/unzip -qq -o " + shellEscape(archivePath) + " -d " + shellEscape(extractDir))
                if unzipFallback.status != 0 {
                    let tarFallback = runShell("/usr/bin/tar -xf " + shellEscape(archivePath) + " -C " + shellEscape(extractDir))
                    guard tarFallback.status == 0 else {
                        return (nil, "Failed extracting \(name) zip.", "Could not extract vendor archive — update via Official Website or Open")
                    }
                }
            }
        } else if isTarArchive || fileType.contains("xz") || fileType.contains("bzip2") || fileType.contains("gzip") {
            let untar = runShell("/usr/bin/tar -xf " + shellEscape(archivePath) + " -C " + shellEscape(extractDir))
            if untar.status != 0 {
                let dittoFallback = runShell("ditto -xk " + shellEscape(archivePath) + " " + shellEscape(extractDir))
                guard dittoFallback.status == 0 else {
                    return (nil, "Failed extracting \(name) archive.", "Unsupported archive layout — update via Official Website or Open")
                }
            }
        } else {
            let dmgPath = tmpDir + "/update.dmg"
            try? fm.moveItem(atPath: archivePath, toPath: dmgPath)
            let mountRes = mountDmgSilently(dmgPath: dmgPath, tmpDir: tmpDir)
            convertedDmgPath = mountRes.convertedImage
            if let mp = mountRes.mountPoint {
                mountedDmgPoint = mp
                inspectRoot = mp
            } else {
                let unz = runShell("ditto -xk " + shellEscape(dmgPath) + " " + shellEscape(extractDir))
                if unz.status != 0 {
                    let untar = runShell("/usr/bin/tar -xf " + shellEscape(dmgPath) + " -C " + shellEscape(extractDir))
                    guard untar.status == 0 else {
                        return (nil, "Failed opening \(name) installer archive.", "Installer format unsupported — update via Official Website or Open")
                    }
                }
            }
        }

        let bundleName = URL(fileURLWithPath: targetAppPath).lastPathComponent
        let sourceAppPath: String
        if let foundApp = findAppBundle(inside: inspectRoot, preferredName: bundleName, maxDepth: 3) {
            sourceAppPath = foundApp
        } else if containsPkgInstaller(inside: inspectRoot, maxDepth: 2) {
            return (nil, "\(name) uses a .pkg installer — update via Official Website or inside the app.", "Uses a .pkg installer — update via Official Website or inside the app")
        } else {
            return (nil, "No .app bundle found inside \(name) archive.", "No .app bundle in download — update inside the app (Open) or via Official Website")
        }

        let stagedDir = tmpDir + "/staged"
        try? fm.createDirectory(atPath: stagedDir, withIntermediateDirectories: true)
        let stagedAppPath = stagedDir + "/" + bundleName
        let copyStaged = runShell("ditto " + shellEscape(sourceAppPath) + " " + shellEscape(stagedAppPath))
        guard copyStaged.status == 0 else {
            return (nil, "Failed staging \(name) update bundle.", nil)
        }

        let newInfoPath = stagedAppPath + "/Contents/Info.plist"
        if let newPlistData = fm.contents(atPath: newInfoPath),
           let newInfo = try? PropertyListSerialization.propertyList(from: newPlistData, format: nil) as? [String: Any] {
            if let minSys = newInfo["LSMinimumSystemVersion"] as? String, !minSys.isEmpty,
               DepItemCompare.compare(currentOSVersion, minSys) < 0 {
                return (nil, "Skipped \(name): update requires macOS \(minSys) (you run \(currentOSVersion)).", nil)
            }
            if let execName = newInfo["CFBundleExecutable"] as? String {
                let execPath = stagedAppPath + "/Contents/MacOS/" + execName
                let newArchs = detectBinaryArchs(executablePath: execPath)
                #if arch(x86_64)
                if !newArchs.isEmpty && !newArchs.contains("x86_64") {
                    return (nil, "Skipped \(name): update is Apple Silicon (arm64) only and cannot run on Intel x86_64.", nil)
                }
                #elseif arch(arm64)
                let oldInfo = readRawPlistDict(atPath: targetAppPath + "/Contents/Info.plist")
                let oldExecName = (oldInfo?["CFBundleExecutable"] as? String) ?? execName
                let oldArchs = detectBinaryArchs(executablePath: targetAppPath + "/Contents/MacOS/" + oldExecName)
                if !newArchs.isEmpty && oldArchs.contains("arm64") && !newArchs.contains("arm64") {
                    return (nil, "Skipped \(name): update lacks native Apple Silicon (arm64) support.", nil)
                }
                #endif
            }
        }

        let verifyRes = runShell("codesign --verify --deep --strict " + shellEscape(stagedAppPath))
        guard verifyRes.status == 0 else {
            return (nil, "Rejected \(name): code signature verification failed.", nil)
        }
        let newTeam = teamIdentifier(at: stagedAppPath)
        let stagedBundleId = (readRawPlistDict(atPath: stagedAppPath + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String) ?? ""
        let expectedTeam = (!stagedBundleId.isEmpty ? pinnedTeamId(for: stagedBundleId) : nil) ?? oldTeam
        guard newTeam == expectedTeam && (expectedTeam == "not set" || newTeam != "not set") else {
            return (nil, "SECURITY BLOCK (\(name)): Apple Team ID mismatch (expected \(expectedTeam), got \(newTeam)).", nil)
        }
        if !stagedBundleId.isEmpty && newTeam != "not set" && !newTeam.isEmpty {
            savePinnedTeamId(newTeam, for: stagedBundleId)
        }

        keepTmpDir = true
        return (StagedAppUpdate(item: item, tmpDir: tmpDir, newAppPath: stagedAppPath, targetAppPath: targetAppPath), nil, nil)
    }

    func updateAll(bypassTravelMode: Bool = false) {
        guard !isUpdating else { return }
        let targets = items.filter { canAutoUpdate($0) }
        let skippedManualCount = items.filter { $0.isOutdated && !$0.isPinned && manualUpdateReason(for: $0) != nil }.count
        guard !targets.isEmpty else {
            statusMessage = skippedManualCount > 0
                ? "\(skippedManualCount) outdated app(s) must be updated inside the app (Open) or via Official Website."
                : "No eligible updates ready."
            return
        }
        if !bypassTravelMode, let pauseReason = travelModePauseReason {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Updates Paused: \(pauseReason)"
            alert.informativeText = "Travel Mode or Quiet Hours is active to protect battery/data or avoid interruptions. Do you want to update \(targets.count) app(s) anyway?"
            alert.addButton(withTitle: "Update Anyway")
            alert.addButton(withTitle: "Keep Paused")
            if alert.runModal() != .alertFirstButtonReturn {
                statusMessage = "Deferred \(targets.count) update(s) — \(pauseReason)."
                return
            }
        }

        let runningTargets: [(item: DepItem, path: String, apps: [NSRunningApplication])] = targets.compactMap { t in
            guard let p = t.appPath else { return nil }
            let running = runningAppsForPath(p)
            return running.isEmpty ? nil : (t, p, running)
        }
        var appsToQuitBatch: [NSRunningApplication] = []
        var relaunchPathsAfterBatch: [String: String] = [:]
        if !runningTargets.isEmpty {
            let decision = promptQuitRunningApps(runningTargets)
            guard decision.proceed else {
                statusMessage = "Cancelled Update All (open apps remain untouched)."
                return
            }
            if decision.shouldQuit {
                for entry in runningTargets {
                    appsToQuitBatch.append(contentsOf: entry.apps)
                    relaunchPathsAfterBatch[entry.item.id] = entry.path
                }
            }
        }

        isUpdating = true
        batchUpdateTotal = targets.count
        batchUpdateCurrent = 0
        batchUpdateLabel = "Preparing \(targets.count) update(s)..."
        statusMessage = "Updating 0/\(targets.count) apps..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if !appsToQuitBatch.isEmpty {
                self.quitRunningApplications(appsToQuitBatch)
            }
            var okCount = 0
            var succeededIds = Set<String>()
            var needsAdmin: [StagedAppUpdate] = []
            defer {
                for entry in needsAdmin {
                    try? FileManager.default.removeItem(atPath: entry.tmpDir)
                }
            }

            // 1. Download, verify, and apply any user-writable app updates with 0 prompts
            for (idx, item) in targets.enumerated() {
                let stepNum = idx + 1
                DispatchQueue.main.async {
                    self.updatingId = item.id
                    self.batchUpdateCurrent = stepNum
                    self.batchUpdateLabel = "Updating \(stepNum)/\(targets.count) — \(item.name)..."
                    self.statusMessage = "Updating \(stepNum)/\(targets.count) — \(item.name)..."
                }
                if (item.manager == "Sparkle Appcast" || item.manager == "Sparkle + Vendor Cask" || item.manager == "Vendor Website"),
                   let dl = item.downloadUrl, let path = item.appPath {
                    let stagedRes = self.stageSparkleUpdate(item: item, downloadUrl: dl, targetAppPath: path)
                    guard let staged = stagedRes.staged else {
                        let errMsg = stagedRes.error ?? "Failed staging \(item.name)."
                        let learnedReason = stagedRes.manualOnlyReason
                        DispatchQueue.main.async {
                            self.logOutput += "\n[\(item.manager)] \(errMsg)"
                            self.failedIds.insert(item.id)
                            if let mReason = learnedReason {
                                self.recordManualOnlyApp(item, reason: mReason)
                            }
                        }
                        continue
                    }
                    let direct = self.tryDirectUserReplace(newAppPath: staged.newAppPath, targetAppPath: staged.targetAppPath)
                    if direct.ok {
                        try? FileManager.default.removeItem(atPath: staged.tmpDir)
                        okCount += 1
                        succeededIds.insert(item.id)
                        DispatchQueue.main.async {
                            self.logOutput += "\n[\(item.manager)] Updated \(item.name) cleanly (0 prompts)."
                        }
                    } else {
                        self.flagAppManagementBlockedIfNeeded(direct.error)
                        needsAdmin.append(staged)
                    }
                } else if item.manager == "Mac App Store", let masId = item.masId {
                    let res = self.runShell("mas upgrade \(masId)")
                    if res.status == 0 {
                        okCount += 1
                        succeededIds.insert(item.id)
                    }
                    DispatchQueue.main.async {
                        self.logOutput += "\n[App Store] \(item.name): exit \(res.status)"
                    }
                } else if item.manager == "Homebrew Formula" || item.manager == "Homebrew Cask" {
                    let cmd = item.manager == "Homebrew Cask"
                        ? "brew upgrade --cask " + self.shellEscape(item.name)
                        : "brew upgrade " + self.shellEscape(item.name)
                    let res = self.runShell(cmd)
                    if res.status == 0 {
                        okCount += 1
                        succeededIds.insert(item.id)
                    } else {
                        self.flagAppManagementBlockedIfNeeded(res.stderr)
                    }
                    DispatchQueue.main.async {
                        self.logOutput += "\n$ \(cmd)\n\(res.stdout)\n\(res.stderr)"
                    }
                }
            }

            // 2. Apply all remaining protected apps in ONE single osascript prompt & repair ownership for 0-prompt future updates
            if !needsAdmin.isEmpty {
                DispatchQueue.main.async {
                    self.updatingId = nil
                    self.batchUpdateLabel = "Installing \(needsAdmin.count) protected app(s) (1 admin prompt)..."
                    self.statusMessage = "Installing \(needsAdmin.count) protected app(s) with 1 admin prompt..."
                }
                let batchRes = self.replaceAppsBatchWithOsascript(needsAdmin)
                okCount += batchRes.succeededIds.count
                succeededIds.formUnion(batchRes.succeededIds)
                DispatchQueue.main.async {
                    self.logOutput += "\n[Batch Install] \(batchRes.message)"
                }
            }

            DispatchQueue.main.async {
                self.isUpdating = false
                self.updatingId = nil
                self.batchUpdateCurrent = 0
                self.batchUpdateTotal = 0
                self.batchUpdateLabel = ""
                for (itemId, rPath) in relaunchPathsAfterBatch where succeededIds.contains(itemId) {
                    self.relaunchAppBundle(at: rPath)
                }
                let manualSuffix = skippedManualCount > 0
                    ? " · \(skippedManualCount) app(s) require in-app or website update"
                    : ""
                self.statusMessage = "Completed \(okCount)/\(targets.count) app updates\(manualSuffix)."
                self.scanDependencies()
            }
        }
    }

    private let selfRepoStorageKey = "SequoiaGuardSelfUpdateRepo"
    private let defaultSelfUpdateRepo = "ranx-xerox/Xguard"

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

    private func downloadReleaseArchive(urlString: String, to destinationPath: String) -> (ok: Bool, error: String) {
        guard let url = URL(string: urlString), url.scheme == "https" else {
            return (false, "Invalid HTTPS release asset URL.")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        proc.arguments = ["-fsSL", "-A", "Xguard/1.0", "-o", destinationPath, urlString]

        let errPipe = Pipe()
        proc.standardError = errPipe

        do {
            try proc.run()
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

    private func relaunchAppCleanly(at targetPath: String) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let cmd = "while kill -0 \(pid) 2>/dev/null; do sleep 0.1; done; /usr/bin/open " + shellEscape(targetPath)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", cmd]
        try? proc.run()
        NSApp.terminate(nil)
    }

    private func installSelfUpdate(
        downloadUrl: String,
        newVersion: String,
        isPkg: Bool,
        shaUrl: String?
    ) {
        let currentAppPath = Bundle.main.bundlePath
        let expectedBundleId = Bundle.main.bundleIdentifier ?? "com.sequoia.depguard"
        statusMessage = "Downloading Xguard v\(newVersion)..."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let tmpDir = NSTemporaryDirectory() + "xg-self-" + UUID().uuidString
            let fm = FileManager.default
            try? fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(atPath: tmpDir) }

            let lowerDl = downloadUrl.lowercased()
            let isDmg = !isPkg && lowerDl.hasSuffix(".dmg")
            let archivePath = tmpDir + (isPkg ? "/update.pkg" : (isDmg ? "/update.dmg" : "/update.zip"))
            let dlRes = self.downloadReleaseArchive(urlString: downloadUrl, to: archivePath)
            guard dlRes.ok else {
                DispatchQueue.main.async {
                    self.statusMessage = "Self-update download failed."
                    self.logOutput += "\n[Self-Update] Download failed: \(dlRes.error)\n"
                }
                return
            }

            if let sUrl = shaUrl {
                let shaFilePath = tmpDir + "/release.sha256"
                let shaDl = self.downloadReleaseArchive(urlString: sUrl, to: shaFilePath)
                guard shaDl.ok else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Rejected self-update: failed downloading .sha256 checksum."
                        self.logOutput += "\n[Self-Update] SHA-256 download failed: \(shaDl.error)\n"
                    }
                    return
                }
                let rawSha = (try? String(contentsOfFile: shaFilePath, encoding: .utf8)) ?? ""
                let expectedHex = rawSha
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: { $0.isWhitespace })
                    .first
                    .map { String($0).lowercased() } ?? ""
                guard expectedHex.count == 64 else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Rejected self-update: invalid .sha256 asset format."
                        self.logOutput += "\n[Self-Update] Invalid .sha256 checksum contents.\n"
                    }
                    return
                }
                let actualHex = self.runShell("shasum -a 256 " + self.shellEscape(archivePath) + " | awk '{print $1}'")
                    .stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard actualHex == expectedHex else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Rejected self-update: SHA-256 checksum mismatch!"
                        self.logOutput += "\n[Self-Update] SHA-256 MISMATCH! expected=\(expectedHex) actual=\(actualHex)\n"
                    }
                    return
                }
                DispatchQueue.main.async {
                    self.logOutput += "\n[Self-Update] Verified SHA-256 checksum: \(actualHex)\n"
                }
            } else {
                DispatchQueue.main.async {
                    self.logOutput += "\n[Self-Update] Note: Release has no .sha256 file yet; verifying bundle ID, codesign & architectures.\n"
                }
            }

            let extractDir = tmpDir + "/extracted"
            if isPkg {
                try? fm.removeItem(atPath: extractDir)
                let exp = self.runShell("/usr/sbin/pkgutil --expand-full " + self.shellEscape(archivePath) + " " + self.shellEscape(extractDir))
                guard exp.status == 0 else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Could not expand Xguard.pkg update package."
                        self.logOutput += "\n[Self-Update] pkgutil failed (exit \(exp.status)): \(exp.stderr)\n"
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
                let targetInstallPath = "/Applications/Xguard.app"
                let directSelf = self.tryDirectUserReplace(newAppPath: stagedApp, targetAppPath: targetInstallPath)
                if directSelf.ok {
                    _ = self.runShell("/usr/bin/xattr -dr com.apple.quarantine " + self.shellEscape(targetInstallPath) + " 2>/dev/null || true")
                    let resScript = targetInstallPath + "/Contents/Resources/sequoia-autoupdate.sh"
                    let userScript = self.homePath(".local/bin/sequoia-autoupdate.sh")
                    if fm.fileExists(atPath: resScript) {
                        try? fm.createDirectory(atPath: self.homePath(".local/bin"), withIntermediateDirectories: true)
                        try? fm.removeItem(atPath: userScript)
                        try? fm.copyItem(atPath: resScript, toPath: userScript)
                        _ = self.runShell("chmod +x " + self.shellEscape(userScript))
                    }
                    DispatchQueue.main.async {
                        self.statusMessage = "Updated Xguard to v\(newVersion) (0 prompts)."
                        self.logOutput += "\n[Self-Update] Replaced Xguard.app v\(newVersion) directly (0 prompts).\n"
                        self.relaunchAppCleanly(at: targetInstallPath)
                    }
                    return
                }

                let cmd = "/usr/sbin/installer -pkg " + self.shellEscape(archivePath) + " -target / && /usr/bin/xattr -dr com.apple.quarantine /Applications/Xguard.app 2>/dev/null || true"
                let escaped = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                let osa = self.runShell("/usr/bin/osascript -e " + self.shellEscape("do shell script \"\(escaped)\" with administrator privileges"))
                DispatchQueue.main.async {
                    if osa.status == 0 {
                        self.statusMessage = "Updated Xguard to v\(newVersion)."
                        self.logOutput += "\n[Self-Update] Installed Xguard-Universal.pkg v\(newVersion).\n"
                        let targetLaunch = fm.fileExists(atPath: "/Applications/Xguard.app") ? "/Applications/Xguard.app" : currentAppPath
                        self.relaunchAppCleanly(at: targetLaunch)
                    } else {
                        self.statusMessage = "Installer cancelled or failed."
                        self.logOutput += "\n[Self-Update] Installer exited with status \(osa.status): \(osa.stderr)\n"
                    }
                }
                return
            }

            try? fm.createDirectory(atPath: extractDir, withIntermediateDirectories: true)
            if isDmg {
                let mountRes = self.mountDmgSilently(dmgPath: archivePath, tmpDir: tmpDir)
                defer {
                    if let mp = mountRes.mountPoint {
                        _ = self.runShell("/usr/bin/hdiutil detach " + self.shellEscape(mp) + " -force >/dev/null 2>&1 || true")
                    }
                    if let cdr = mountRes.convertedImage {
                        try? fm.removeItem(atPath: cdr)
                    }
                }
                guard let mp = mountRes.mountPoint,
                      let foundApp = self.findAppBundle(inside: mp, preferredName: "Xguard.app", maxDepth: 2) else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Could not open Xguard.dmg release archive."
                    }
                    return
                }
                let copiedApp = extractDir + "/" + URL(fileURLWithPath: foundApp).lastPathComponent
                let cpDmg = self.runShell("ditto " + self.shellEscape(foundApp) + " " + self.shellEscape(copiedApp))
                guard cpDmg.status == 0 else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Could not copy Xguard.app from disk image."
                    }
                    return
                }
            } else {
                let unz = self.runShell("ditto -xk " + self.shellEscape(archivePath) + " " + self.shellEscape(extractDir))
                guard unz.status == 0 else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Could not extract Xguard.app from release archive."
                    }
                    return
                }
            }
            guard let appName = (try? fm.contentsOfDirectory(atPath: extractDir))?.first(where: { $0.hasSuffix(".app") }) else {
                DispatchQueue.main.async {
                    self.statusMessage = "Could not locate Xguard.app inside release archive."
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
                    if cp.status == 0 {
                        _ = self.runShell("/usr/bin/xattr -dr com.apple.quarantine " + self.shellEscape(targetInstallPath) + " 2>/dev/null || true")
                        replaceResult = (true, "Updated Xguard to v\(newVersion).")
                    } else {
                        replaceResult = (false, "Copy failed: \(cp.stderr)")
                    }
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
                    self.relaunchAppCleanly(at: targetInstallPath)
                }
            }
        }
    }

    func triggerPendingSelfUpdate() {
        guard let ver = pendingReleaseVer, let dlUrl = pendingReleaseUrl else { return }
        installSelfUpdate(
            downloadUrl: dlUrl,
            newVersion: ver,
            isPkg: pendingReleaseIsPkg,
            shaUrl: pendingReleaseShaUrl
        )
    }

    func refreshSystemIndicators() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }

            // 1. Native macOS Firewall & Stealth Mode (socketfilterfw + com.apple.alf)
            let fwRes = self.runShell("/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null || true")
            let fwOut = fwRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let fwLower = fwOut.lowercased()
            let alfRes = self.runShell("/usr/bin/defaults read /Library/Preferences/com.apple.alf globalstate 2>/dev/null || true")
            let alfVal = alfRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let fwOn = fwLower.contains("enabled") || fwLower.contains("state = 1") || fwLower.contains("state = 2") || alfVal == "1" || alfVal == "2"
            let fwDetail: String
            if fwOn {
                if fwLower.contains("state = 2") || alfVal == "2" {
                    fwDetail = "macOS Firewall is ON (Block all incoming connections)"
                } else {
                    fwDetail = fwOut.isEmpty ? "macOS Firewall is ON (State = 1)" : "macOS Firewall: \(fwOut)"
                }
            } else {
                fwDetail = "macOS Firewall is OFF — enable in System Settings → Network → Firewall"
            }

            let stRes = self.runShell("/usr/libexec/ApplicationFirewall/socketfilterfw --getstealthmode 2>/dev/null || true")
            let stOut = stRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let stLower = stOut.lowercased()
            let stAlf = self.runShell("/usr/bin/defaults read /Library/Preferences/com.apple.alf stealthenabled 2>/dev/null || true")
            let stAlfVal = stAlf.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let stPrefOn = stLower.contains("enabled") || stLower.contains("mode is on") || stAlfVal == "1"
            let stOn = fwOn && stPrefOn
            let stDetail: String
            if stOn {
                stDetail = "Firewall Stealth Mode is ACTIVE (unsolicited pings & port probes dropped)"
            } else if !fwOn && stPrefOn {
                stDetail = "Stealth Mode preference ON, but macOS Firewall is OFF (click to open Firewall)"
            } else {
                stDetail = "Firewall Stealth Mode is OFF — enable in Firewall → Options… to block pings/probes"
            }

            // 2. Gatekeeper (spctl --status)
            let gkRes = self.runShell("/usr/sbin/spctl --status 2>&1 || true")
            let gkCombined = (gkRes.stdout + " " + gkRes.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            let gkLower = gkCombined.lowercased()
            let gkOn = gkLower.contains("assessments enabled")
            let gkDetail = gkOn
                ? "Gatekeeper is ACTIVE (assessments enabled)"
                : "Gatekeeper is OFF (\(gkCombined.isEmpty ? "assessments disabled" : gkCombined))"

            // 3. XProtect + automatic Security Responses & System Data Files
            let xpPaths = [
                "/Library/Apple/System/Library/CoreServices/XProtect.bundle/Contents/Info.plist",
                "/Library/Apple/System/Library/CoreServices/XProtect.app/Contents/Info.plist",
                "/System/Library/CoreServices/XProtect.bundle/Contents/Info.plist"
            ]
            let fm = FileManager.default
            var xpVer = ""
            for p in xpPaths where xpVer.isEmpty {
                if let dict = NSDictionary(contentsOfFile: p) as? [String: Any],
                   let v = dict["CFBundleShortVersionString"] as? String {
                    xpVer = v
                }
            }
            if xpVer.isEmpty {
                let cliVer = self.runShell("/usr/bin/xprotect version 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cliVer.isEmpty { xpVer = cliVer }
            }
            let xpPresent = !xpVer.isEmpty
                || fm.fileExists(atPath: "/Library/Apple/System/Library/CoreServices/XProtect.bundle")
                || fm.fileExists(atPath: "/Library/Apple/System/Library/CoreServices/XProtect.app")
                || fm.fileExists(atPath: "/System/Library/CoreServices/XProtect.bundle")
            let cfgData = self.runShell("/usr/bin/defaults read /Library/Preferences/com.apple.SoftwareUpdate ConfigDataInstall 2>/dev/null || echo 1").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let critData = self.runShell("/usr/bin/defaults read /Library/Preferences/com.apple.SoftwareUpdate CriticalUpdateInstall 2>/dev/null || echo 1").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let autoSecOn = cfgData != "0" && critData != "0"
            let xpOn = xpPresent && autoSecOn
            let xpDetail: String
            if !xpPresent {
                xpDetail = "XProtect bundle not found"
            } else if !autoSecOn {
                xpDetail = "XProtect \(xpVer) installed, but automatic Security Data updates are disabled"
            } else {
                xpDetail = xpVer.isEmpty ? "XProtect is ACTIVE (auto security updates enabled)" : "XProtect v\(xpVer) ACTIVE (auto security updates enabled)"
            }

            // 4. Finder AppleShowAllFiles
            let hiddenRes = self.runShell("/usr/bin/defaults read com.apple.finder AppleShowAllFiles 2>/dev/null || true")
            let hiddenVal = hiddenRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let hiddenOn = (hiddenVal == "1" || hiddenVal == "yes" || hiddenVal == "true")

            // 5. macOS Window Edge Tiling (Half-screen drag snap on macOS 15+)
            let osMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
            let snapRes = self.runShell("/usr/bin/defaults read com.apple.WindowManager EnableTilingByEdgeDrag 2>/dev/null || true")
            let snapVal = snapRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let snapOn: Bool
            if snapVal == "0" || snapVal == "no" || snapVal == "false" {
                snapOn = false
            } else if snapVal == "1" || snapVal == "yes" || snapVal == "true" {
                snapOn = true
            } else {
                snapOn = (osMajor >= 15)
            }

            // 6. FileVault Disk Encryption (fdesetup status)
            let fvRes = self.runShell("/usr/bin/fdesetup status 2>&1 || true")
            let fvOut = fvRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let fvLower = fvOut.lowercased()
            let fvOn = fvLower.contains("filevault is on") || fvLower.contains("encryption in progress")
            let fvDetail = fvOn
                ? "FileVault is ON (\(fvOut))"
                : "FileVault is OFF — disk is not encrypted (click to open FileVault settings)"

            // 7. System Integrity Protection (csrutil status)
            let sipRes = self.runShell("/usr/bin/csrutil status 2>&1 || true")
            let sipOut = sipRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let sipLower = sipOut.lowercased()
            let sipOn = sipLower.contains("status: enabled")
            let sipDetail = sipOn
                ? "System Integrity Protection (SIP) is ENABLED"
                : "System Integrity Protection (SIP): \(sipOut.isEmpty ? "disabled or custom" : sipOut)"

            // 8. Time Machine Backup Destination & Latest Snapshot
            let tmDestRes = self.runShell("/usr/bin/tmutil destinationinfo 2>&1 || true")
            let tmDestOut = tmDestRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let tmLower = tmDestOut.lowercased()
            let tmConfigured = !tmDestOut.isEmpty && !tmLower.contains("no destinations configured") && tmLower.contains("name")
            var tmDestName = ""
            if tmConfigured {
                for line in tmDestOut.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("Name") {
                        let parts = trimmed.split(separator: ":", maxSplits: 1)
                        if parts.count == 2 {
                            tmDestName = String(parts[1]).trimmingCharacters(in: .whitespaces)
                            break
                        }
                    }
                }
            }
            let tmLatestRaw = tmConfigured
                ? self.runShell("/usr/bin/tmutil latestbackup 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let tmLatestTag = tmLatestRaw.isEmpty ? "" : URL(fileURLWithPath: tmLatestRaw).lastPathComponent
            let tmOn = tmConfigured
            let tmDetail: String
            if tmConfigured {
                let targetPart = tmDestName.isEmpty ? "Configured" : "Target: \(tmDestName)"
                let latestPart = tmLatestTag.isEmpty ? "No mounted backup yet (connect drive)" : "Latest: \(tmLatestTag)"
                tmDetail = "Time Machine ON · \(targetPart) · \(latestPart)"
            } else {
                tmDetail = "Time Machine is NOT configured — set up a backup disk in System Settings → General → Time Machine"
            }

            let diskInfo = self.computeRootDiskSpace()

            let battOut = self.runShell("/usr/bin/pmset -g batt 2>/dev/null || true").stdout
            let onBatt = battOut.contains("Battery Power")
            var livePct: Int? = nil
            if let pctRange = battOut.range(of: "\\d+%", options: .regularExpression) {
                livePct = Int(String(battOut[pctRange]).replacingOccurrences(of: "%", with: ""))
            }

            DispatchQueue.main.async {
                self.firewallEnabled = fwOn
                self.firewallDetail = fwDetail
                self.stealthEnabled = stOn
                self.stealthDetail = stDetail
                self.gatekeeperEnabled = gkOn
                self.gatekeeperDetail = gkDetail
                self.xprotectEnabled = xpOn
                self.xprotectDetail = xpDetail
                self.fileVaultEnabled = fvOn
                self.fileVaultDetail = fvDetail
                self.sipEnabled = sipOn
                self.sipDetail = sipDetail
                self.timeMachineEnabled = tmOn
                self.timeMachineDetail = tmDetail
                if let diskInfo = diskInfo {
                    self.diskSpaceInfo = diskInfo
                }
                self.isOnBatteryPower = onBatt
                if let p = livePct {
                    self.liveBatteryPercent = p
                }
                if !self.isTogglingHiddenFiles {
                    self.showHiddenFinderFiles = hiddenOn
                }
                if !self.isTogglingEdgeSnap {
                    self.edgeSnapEnabled = snapOn
                }
            }
        }
    }

    private func computeRootDiskSpace() -> DiskSpaceInfo? {
        let rootURL = URL(fileURLWithPath: "/")
        guard let vals = try? rootURL.resourceValues(forKeys: [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else {
            return nil
        }
        guard let totalInt = vals.volumeTotalCapacity, totalInt > 0 else { return nil }
        let total = Int64(totalInt)
        let availImportant = vals.volumeAvailableCapacityForImportantUsage ?? 0
        let availBasic = Int64(vals.volumeAvailableCapacity ?? 0)
        let avail = min(total, max(0, availImportant > 0 ? availImportant : availBasic))
        let used = max(0, total - avail)
        let frac = total > 0 ? min(1.0, max(0.0, Double(used) / Double(total))) : 0.0
        let pct = Int((frac * 100.0).rounded())

        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        fmt.allowedUnits = [.useGB, .useTB]
        fmt.includesUnit = true

        let usedStr = fmt.string(fromByteCount: used)
        let availStr = fmt.string(fromByteCount: avail)
        let totalStr = fmt.string(fromByteCount: total)
        let volName = vals.volumeName ?? "Macintosh HD"

        return DiskSpaceInfo(
            volumeName: volName,
            totalBytes: total,
            availableBytes: avail,
            usedBytes: used,
            usedFraction: frac,
            usedLabel: usedStr,
            availableLabel: availStr,
            totalLabel: totalStr,
            percentLabel: "\(pct)%"
        )
    }

    func setShowHiddenFinderFiles(_ enabled: Bool) {
        guard !isTogglingHiddenFiles else { return }
        isTogglingHiddenFiles = true
        showHiddenFinderFiles = enabled
        let boolStr = enabled ? "true" : "false"
        statusMessage = (enabled ? "Showing" : "Hiding") + " hidden folders & restarting Finder..."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let res = self.runShell("/usr/bin/defaults write com.apple.finder AppleShowAllFiles -bool \(boolStr) && /usr/bin/killall Finder")
            DispatchQueue.main.async {
                self.isTogglingHiddenFiles = false
                if res.status == 0 {
                    self.statusMessage = enabled
                        ? "Hidden folders enabled in Finder (Finder restarted)."
                        : "Hidden folders hidden in Finder (Finder restarted)."
                    self.logOutput += "\n[Finder] AppleShowAllFiles=\(boolStr) + killall Finder\n"
                } else {
                    self.refreshSystemIndicators()
                    self.statusMessage = "Failed to toggle Finder hidden folders: \(res.stderr)"
                }
            }
        }
    }

    func setEdgeSnapEnabled(_ enabled: Bool) {
        guard !isTogglingEdgeSnap else { return }
        let osMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        guard osMajor >= 15 else {
            edgeSnapEnabled = false
            statusMessage = "Native half-screen edge snap requires macOS 15+ (Sequoia or newer)."
            return
        }
        isTogglingEdgeSnap = true
        edgeSnapEnabled = enabled
        let boolStr = enabled ? "true" : "false"
        statusMessage = (enabled ? "Enabling" : "Disabling") + " left/right half-screen edge snap..."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let res = self.runShell("/usr/bin/defaults write com.apple.WindowManager EnableTilingByEdgeDrag -bool \(boolStr) && (/usr/bin/killall WindowManager 2>/dev/null || true)")
            CFPreferencesAppSynchronize("com.apple.WindowManager" as CFString)
            DispatchQueue.main.async {
                self.isTogglingEdgeSnap = false
                if res.status == 0 {
                    self.statusMessage = enabled
                        ? "Half-screen drag snap enabled (drag any window to left/right edge)."
                        : "Half-screen drag snap disabled."
                    self.logOutput += "\n[WindowManager] EnableTilingByEdgeDrag=\(boolStr)\n"
                } else {
                    self.refreshSystemIndicators()
                    self.statusMessage = "Failed to update WindowManager edge snap."
                }
            }
        }
    }

    private func extractTmDate(from name: String) -> String? {
        guard name.hasPrefix("com.apple.TimeMachine.") else { return nil }
        var rest = String(name.dropFirst("com.apple.TimeMachine.".count))
        if rest.hasSuffix(".local") {
            rest = String(rest.dropLast(".local".count))
        }
        return rest.isEmpty ? nil : rest
    }

    func loadApfsSnapshots() {
        guard !isLoadingSnapshots else { return }
        isLoadingSnapshots = true
        apfsStatusNote = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var byName: [String: ApfsSnapshotItem] = [:]
            var orderedNames: [String] = []

            let targets = ["/System/Volumes/Data", "/"]
            for vol in targets {
                let res = self.runShell("/usr/sbin/diskutil apfs listSnapshots " + self.shellEscape(vol) + " 2>/dev/null || true")
                var currentDisk: String? = nil
                var curName: String? = nil
                var curXid: String? = nil
                var curPurge: String? = nil

                func flushSnapshot() {
                    guard let name = curName, !name.isEmpty else { return }
                    let tmDate = self.extractTmDate(from: name)
                    let isTM = tmDate != nil
                    let isProt = name.hasPrefix("com.apple.os.update-")
                    let dateLbl = tmDate ?? (curXid.map { "XID \($0)" } ?? "Local APFS")
                    if let existing = byName[name] {
                        if existing.diskId == nil && currentDisk != nil {
                            byName[name] = ApfsSnapshotItem(
                                id: vol + "|" + name,
                                name: name,
                                volume: vol,
                                diskId: currentDisk,
                                xid: curXid ?? existing.xid,
                                purgeable: curPurge ?? existing.purgeable,
                                dateLabel: dateLbl,
                                isTimeMachine: isTM,
                                isProtectedOS: isProt
                            )
                        }
                    } else {
                        orderedNames.append(name)
                        byName[name] = ApfsSnapshotItem(
                            id: vol + "|" + name,
                            name: name,
                            volume: vol,
                            diskId: currentDisk,
                            xid: curXid,
                            purgeable: curPurge,
                            dateLabel: dateLbl,
                            isTimeMachine: isTM,
                            isProtectedOS: isProt
                        )
                    }
                    curName = nil
                    curXid = nil
                    curPurge = nil
                }

                for rawLine in res.stdout.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.hasPrefix("Snapshots for ") {
                        flushSnapshot()
                        let after = String(line.dropFirst("Snapshots for ".count))
                        currentDisk = after.split(separator: " ").first.map(String.init)
                    } else if line.hasPrefix("+--") {
                        flushSnapshot()
                    } else if line.contains("Name:") {
                        let val = line.components(separatedBy: "Name:").last?.trimmingCharacters(in: .whitespacesAndNewlines)
                        curName = val
                    } else if line.contains("XID:") {
                        curXid = line.components(separatedBy: "XID:").last?.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if line.contains("Purgeable:") {
                        curPurge = line.components(separatedBy: "Purgeable:").last?.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                flushSnapshot()
            }

            // Fallback / supplement via tmutil listlocalsnapshots
            for vol in targets {
                let tmRes = self.runShell("/usr/bin/tmutil listlocalsnapshots " + self.shellEscape(vol) + " 2>/dev/null || true")
                for rawLine in tmRes.stdout.components(separatedBy: .newlines) {
                    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("com.apple.") else { continue }
                    if byName[trimmed] == nil {
                        let tmDate = self.extractTmDate(from: trimmed)
                        orderedNames.append(trimmed)
                        byName[trimmed] = ApfsSnapshotItem(
                            id: vol + "|" + trimmed,
                            name: trimmed,
                            volume: vol,
                            diskId: nil,
                            xid: nil,
                            purgeable: "Yes",
                            dateLabel: tmDate ?? "Local APFS",
                            isTimeMachine: tmDate != nil,
                            isProtectedOS: trimmed.hasPrefix("com.apple.os.update-")
                        )
                    }
                }
            }

            let list = orderedNames.compactMap { byName[$0] }.sorted { a, b in
                if a.isProtectedOS != b.isProtectedOS { return !a.isProtectedOS }
                return a.name > b.name
            }

            let diskInfo = self.computeRootDiskSpace()

            DispatchQueue.main.async {
                self.apfsSnapshots = list
                if let diskInfo = diskInfo {
                    self.diskSpaceInfo = diskInfo
                }
                self.isLoadingSnapshots = false
                let deletableCount = list.filter { !$0.isProtectedOS }.count
                self.apfsStatusNote = list.isEmpty
                    ? "No APFS local snapshots found."
                    : "Found \(list.count) APFS snapshot(s) (\(deletableCount) user/Time Machine deletable)."
            }
        }
    }

    private func buildSnapshotDeleteCommand(_ item: ApfsSnapshotItem) -> String? {
        guard !item.isProtectedOS else { return nil }
        if item.isTimeMachine, let tmDate = extractTmDate(from: item.name) {
            return "/usr/bin/tmutil deletelocalsnapshots " + shellEscape(tmDate)
        }
        if let disk = item.diskId, !disk.isEmpty {
            return "/usr/sbin/diskutil apfs deleteSnapshot " + shellEscape(disk) + " -name " + shellEscape(item.name)
        }
        return "/usr/sbin/diskutil apfs deleteSnapshot /System/Volumes/Data -name " + shellEscape(item.name)
    }

    func deleteApfsSnapshot(_ item: ApfsSnapshotItem) {
        guard !isDeletingSnapshot && !item.isProtectedOS else { return }
        isDeletingSnapshot = true
        deletingSnapshotId = item.id
        apfsStatusNote = "Deleting snapshot \(item.name)..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var ok = false
            var errMsg = ""

            if item.isTimeMachine, let tmDate = self.extractTmDate(from: item.name) {
                let direct = self.runShell("/usr/bin/tmutil deletelocalsnapshots " + self.shellEscape(tmDate) + " 2>&1")
                if direct.status == 0 {
                    ok = true
                } else {
                    errMsg = (direct.stdout + " " + direct.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }

            if !ok, let cmd = self.buildSnapshotDeleteCommand(item) {
                let escaped = cmd
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                let appleScript = "do shell script \"" + escaped + "\" with administrator privileges"
                let osaProc = Process()
                osaProc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                osaProc.arguments = ["-e", appleScript]
                do {
                    try osaProc.run()
                    osaProc.waitUntilExit()
                    ok = (osaProc.terminationStatus == 0)
                    if !ok { errMsg = "Admin authorization cancelled or failed." }
                } catch {
                    errMsg = error.localizedDescription
                }
            }

            DispatchQueue.main.async {
                self.isDeletingSnapshot = false
                self.deletingSnapshotId = nil
                if ok {
                    self.apfsStatusNote = "Deleted snapshot \(item.name)."
                    self.logOutput += "\n[APFS] Deleted snapshot: \(item.name)\n"
                } else {
                    self.apfsStatusNote = errMsg.isEmpty ? "Could not delete \(item.name)." : errMsg
                    self.logOutput += "\n[APFS] Failed deleting \(item.name): \(self.apfsStatusNote ?? "")\n"
                }
                self.loadApfsSnapshots()
            }
        }
    }

    func deleteAllApfsSnapshots() {
        let targets = apfsSnapshots.filter { !$0.isProtectedOS }
        guard !isDeletingSnapshot && !targets.isEmpty else { return }
        isDeletingSnapshot = true
        apfsStatusNote = "Deleting \(targets.count) APFS local snapshot(s)..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var directDeleted = 0
            var needsAdmin: [ApfsSnapshotItem] = []

            for snap in targets {
                if snap.isTimeMachine, let tmDate = self.extractTmDate(from: snap.name) {
                    let res = self.runShell("/usr/bin/tmutil deletelocalsnapshots " + self.shellEscape(tmDate) + " >/dev/null 2>&1")
                    if res.status == 0 {
                        directDeleted += 1
                    } else {
                        needsAdmin.append(snap)
                    }
                } else {
                    needsAdmin.append(snap)
                }
            }

            var adminDeleted = 0
            var adminErr = ""
            if !needsAdmin.isEmpty {
                let cmds = needsAdmin.compactMap { self.buildSnapshotDeleteCommand($0) }
                if !cmds.isEmpty {
                    let joined = cmds.joined(separator: " ; ")
                    let escaped = joined
                        .replacingOccurrences(of: "\\", with: "\\\\")
                        .replacingOccurrences(of: "\"", with: "\\\"")
                    let appleScript = "do shell script \"" + escaped + "\" with administrator privileges"
                    let osaProc = Process()
                    osaProc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    osaProc.arguments = ["-e", appleScript]
                    do {
                        try osaProc.run()
                        osaProc.waitUntilExit()
                        if osaProc.terminationStatus == 0 {
                            adminDeleted = cmds.count
                        } else {
                            adminErr = "Admin authorization cancelled or failed."
                        }
                    } catch {
                        adminErr = error.localizedDescription
                    }
                }
            }

            let totalDeleted = directDeleted + adminDeleted
            DispatchQueue.main.async {
                self.isDeletingSnapshot = false
                self.deletingSnapshotId = nil
                if !adminErr.isEmpty && totalDeleted == 0 {
                    self.apfsStatusNote = adminErr
                } else {
                    self.apfsStatusNote = "Deleted \(totalDeleted)/\(targets.count) APFS local snapshot(s)."
                }
                self.logOutput += "\n[APFS] Deleted \(totalDeleted)/\(targets.count) local snapshot(s).\n"
                self.loadApfsSnapshots()
            }
        }
    }

    func loadBackups() {
        guard !isLoadingBackups else { return }
        isLoadingBackups = true
        backupStatusNote = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let backupDir = self.homePath(".config/sequoiaguard/backups")
            let fm = FileManager.default
            var entries: [BackupBundleItem] = []

            if fm.fileExists(atPath: backupDir),
               let names = try? fm.contentsOfDirectory(atPath: backupDir) {
                var sizeByName: [String: String] = [:]
                let duRes = self.runShell("/usr/bin/du -sh " + self.shellEscape(backupDir) + "/* 2>/dev/null || true")
                for line in duRes.stdout.components(separatedBy: .newlines) {
                    let parts = line.split(separator: "\t", maxSplits: 1)
                    if parts.count == 2 {
                        let sz = String(parts[0]).trimmingCharacters(in: .whitespaces)
                        let base = URL(fileURLWithPath: String(parts[1])).lastPathComponent
                        sizeByName[base] = sz
                    }
                }

                let df = DateFormatter()
                df.dateStyle = .medium
                df.timeStyle = .short

                for entry in names {
                    guard !entry.hasPrefix(".") else { continue }
                    let fullPath = backupDir + "/" + entry
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue else { continue }
                    guard let appRange = entry.range(of: ".app") else { continue }
                    let bundleName = String(entry[..<appRange.upperBound])
                    let suffix = String(entry[appRange.upperBound...])
                    let tsPart = suffix.split(separator: ".").first.flatMap { Double($0) }
                    let attrs = try? fm.attributesOfItem(atPath: fullPath)
                    let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    let ts = (tsPart ?? 0) > 1_000_000_000 ? (tsPart ?? mtime) : mtime
                    let dateStr = ts > 0 ? df.string(from: Date(timeIntervalSince1970: ts)) : "Unknown date"

                    let info = self.readRawPlistDict(atPath: fullPath + "/Contents/Info.plist")
                    let displayName = info.flatMap { d in
                        [self.plistString(d, "CFBundleDisplayName"), self.plistString(d, "CFBundleName")].first(where: { !$0.isEmpty })
                    } ?? String(bundleName.dropLast(4))
                    let verShort = info.map { self.plistString($0, "CFBundleShortVersionString") } ?? ""
                    let verBuild = info.map { self.plistString($0, "CFBundleVersion") } ?? ""
                    let versionLabel = !verShort.isEmpty ? verShort : (!verBuild.isEmpty ? verBuild : "Unknown")

                    let userTarget = self.homePath("Applications/" + bundleName)
                    let sysTarget = "/Applications/" + bundleName
                    let targetRestorePath = fm.fileExists(atPath: userTarget) ? userTarget : sysTarget

                    entries.append(BackupBundleItem(
                        id: fullPath,
                        bundleName: bundleName,
                        appDisplayName: displayName,
                        versionLabel: versionLabel,
                        backupPath: fullPath,
                        targetRestorePath: targetRestorePath,
                        dateLabel: dateStr,
                        timestamp: ts,
                        sizeLabel: sizeByName[entry] ?? "—"
                    ))
                }
            }

            entries.sort { $0.timestamp > $1.timestamp }
            var finalEntries = entries
            var autoPruned = 0
            if self.autoPruneBackups {
                var countByBundle: [String: Int] = [:]
                var kept: [BackupBundleItem] = []
                for entry in entries {
                    let cur = countByBundle[entry.bundleName, default: 0]
                    if cur < 2 {
                        countByBundle[entry.bundleName] = cur + 1
                        kept.append(entry)
                    } else if (try? fm.removeItem(atPath: entry.backupPath)) != nil {
                        autoPruned += 1
                    } else {
                        kept.append(entry)
                    }
                }
                finalEntries = kept
            }

            let diskInfo = self.computeRootDiskSpace()

            DispatchQueue.main.async {
                self.backupItems = finalEntries
                if let diskInfo = diskInfo {
                    self.diskSpaceInfo = diskInfo
                }
                self.isLoadingBackups = false
                let pruneTag = self.autoPruneBackups ? " · Auto-keeping newest 2 per app" : ""
                let prunedNote = autoPruned > 0 ? " (pruned \(autoPruned) older)" : ""
                self.backupStatusNote = finalEntries.isEmpty
                    ? "No backed-up .app bundles found in ~/.config/sequoiaguard/backups."
                    : "\(finalEntries.count) backed-up app bundle(s)\(prunedNote)\(pruneTag)."
            }
        }
    }

    @discardableResult
    private func pruneOldBackups(maxPerApp: Int = 2) -> Int {
        let backupDir = homePath(".config/sequoiaguard/backups")
        let fm = FileManager.default
        guard fm.fileExists(atPath: backupDir),
              let names = try? fm.contentsOfDirectory(atPath: backupDir) else { return 0 }
        var grouped: [String: [(path: String, ts: TimeInterval)]] = [:]
        for entry in names where !entry.hasPrefix(".") {
            let fullPath = backupDir + "/" + entry
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue,
                  let appRange = entry.range(of: ".app") else { continue }
            let bundleName = String(entry[..<appRange.upperBound])
            let suffix = String(entry[appRange.upperBound...])
            let tsPart = suffix.split(separator: ".").first.flatMap { Double($0) }
            let attrs = try? fm.attributesOfItem(atPath: fullPath)
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let ts = (tsPart ?? 0) > 1_000_000_000 ? (tsPart ?? mtime) : mtime
            grouped[bundleName, default: []].append((fullPath, ts))
        }
        var removed = 0
        for (_, list) in grouped {
            let sorted = list.sorted { $0.ts > $1.ts }
            for old in sorted.dropFirst(maxPerApp) {
                if (try? fm.removeItem(atPath: old.path)) != nil {
                    removed += 1
                }
            }
        }
        return removed
    }

    func restoreBackup(_ backup: BackupBundleItem) {
        guard !isRestoringBackup else { return }
        isRestoringBackup = true
        activeBackupId = backup.id
        backupStatusNote = "Restoring \(backup.appDisplayName) v\(backup.versionLabel)..."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            guard fm.fileExists(atPath: backup.backupPath) else {
                DispatchQueue.main.async {
                    self.isRestoringBackup = false
                    self.activeBackupId = nil
                    self.backupStatusNote = "Backup folder missing on disk."
                    self.loadBackups()
                }
                return
            }

            let targetPath = backup.targetRestorePath
            let directOk: Bool
            if fm.fileExists(atPath: targetPath) {
                directOk = self.tryDirectUserReplace(newAppPath: backup.backupPath, targetAppPath: targetPath).ok
            } else {
                directOk = self.runShell("ditto " + self.shellEscape(backup.backupPath) + " " + self.shellEscape(targetPath)).status == 0
            }
            let finalRes: (ok: Bool, message: String)
            if directOk {
                _ = self.runShell("/usr/bin/xattr -dr com.apple.quarantine " + self.shellEscape(targetPath) + " 2>/dev/null || true")
                finalRes = (true, "Restored \(backup.appDisplayName) v\(backup.versionLabel) cleanly.")
            } else {
                let osa = self.replaceAppWithOsascript(name: backup.appDisplayName, newAppPath: backup.backupPath, targetAppPath: targetPath)
                if osa.ok {
                    _ = self.runShell("/usr/bin/xattr -dr com.apple.quarantine " + self.shellEscape(targetPath) + " 2>/dev/null || true")
                }
                finalRes = osa
            }

            if finalRes.ok {
                self.refreshLaunchServicesAndTouch(targetPath)
            }

            DispatchQueue.main.async {
                self.isRestoringBackup = false
                self.activeBackupId = nil
                self.backupStatusNote = finalRes.message
                self.logOutput += "\n[Rollback] \(finalRes.message)\n"
                self.loadBackups()
                if finalRes.ok {
                    self.scanDependencies(forceRefresh: false)
                }
            }
        }
    }

    func deleteBackup(_ backup: BackupBundleItem) {
        guard !isRestoringBackup else { return }
        isRestoringBackup = true
        activeBackupId = backup.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var ok = false
            do {
                try FileManager.default.removeItem(atPath: backup.backupPath)
                ok = true
            } catch {
                let res = self.replaceAppWithOsascriptTrash(name: backup.bundleName, targetAppPath: backup.backupPath)
                ok = res.ok
            }
            DispatchQueue.main.async {
                self.isRestoringBackup = false
                self.activeBackupId = nil
                self.backupStatusNote = ok ? "Deleted backup \(backup.bundleName)." : "Could not delete backup \(backup.bundleName)."
                self.loadBackups()
            }
        }
    }

    func deleteAllBackups() {
        let targets = backupItems
        guard !isRestoringBackup && !targets.isEmpty else { return }
        isRestoringBackup = true
        backupStatusNote = "Cleaning \(targets.count) app backup(s)..."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var deleted = 0
            for b in targets {
                if (try? FileManager.default.removeItem(atPath: b.backupPath)) != nil {
                    deleted += 1
                }
            }
            DispatchQueue.main.async {
                self.isRestoringBackup = false
                self.backupStatusNote = "Cleaned \(deleted)/\(targets.count) backup(s)."
                self.loadBackups()
            }
        }
    }

    // MARK: - LaunchAgents & Login Helpers Inspector
    private func inspectAgentBinarySignature(at path: String, cache: inout [String: (signed: Bool, valid: Bool, teamId: String?, authority: String?)]) -> (signed: Bool, valid: Bool, teamId: String?, authority: String?) {
        if let cached = cache[path] {
            return cached
        }
        let verifyRes = runShell("/usr/bin/codesign --verify " + shellEscape(path) + " >/dev/null 2>&1")
        let dvRes = runShell("/usr/bin/codesign -dv --verbose=4 " + shellEscape(path) + " 2>&1 || true")
        let out = dvRes.stdout + "\n" + dvRes.stderr
        if out.contains("code object is not signed at all") {
            let val = (false, false, Optional<String>.none, Optional<String>.none)
            cache[path] = val
            return val
        }
        var teamId: String? = nil
        var authority: String? = nil
        for line in out.components(separatedBy: .newlines) {
            if line.hasPrefix("TeamIdentifier="), teamId == nil {
                let raw = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty { teamId = raw }
            } else if line.hasPrefix("Authority="), authority == nil {
                authority = String(line.dropFirst("Authority=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let val = (true, verifyRes.status == 0, teamId, authority)
        cache[path] = val
        return val
    }

    private func assessLaunchAgentRisk(
        label: String,
        programPath: String?,
        programArgs: [String],
        isOrphaned: Bool,
        isSelfXguard: Bool,
        sigCache: inout [String: (signed: Bool, valid: Bool, teamId: String?, authority: String?)]
    ) -> (level: AgentRiskLevel, reason: String, teamId: String?) {
        if isSelfXguard {
            return (.xguard, "Xguard scheduled updater", nil)
        }
        if isOrphaned {
            if let p = programPath, p.contains(".app/") {
                return (.orphaned, "Orphaned — parent .app missing on disk", nil)
            }
            return (.orphaned, "Orphaned — target binary missing on disk", nil)
        }

        let fm = FileManager.default
        guard let rawProg = programPath, !rawProg.isEmpty else {
            return (.review, "No Program or ProgramArguments path declared", nil)
        }
        let lowerProg = rawProg.lowercased()
        let execName = URL(fileURLWithPath: rawProg).lastPathComponent.lowercased()
        let shellRunners: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "python", "python3", "perl", "ruby", "osascript", "node", "env"]
        let isScriptRunner = shellRunners.contains(execName)

        // Check target script if agent launches an interpreter
        var scriptPath: String? = nil
        var hasInlineSuspiciousCmd = false
        if isScriptRunner && programArgs.count > 1 {
            let joinedArgs = programArgs.dropFirst().joined(separator: " ").lowercased()
            if joinedArgs.contains("curl ") || joinedArgs.contains("wget ") || joinedArgs.contains("base64") || joinedArgs.contains("/dev/tcp") || joinedArgs.contains("nc ") {
                hasInlineSuspiciousCmd = true
            }
            for arg in programArgs.dropFirst() {
                if arg == "env" || arg.hasPrefix("-") { continue }
                if arg.hasPrefix("/") || arg.hasPrefix("~") {
                    scriptPath = arg
                    break
                }
            }
        }

        let checkPath = scriptPath ?? rawProg
        let lowerCheck = checkPath.lowercased()
        let checkMissing = scriptPath != nil && !fm.fileExists(atPath: checkPath)
        if checkMissing {
            return (.orphaned, "Orphaned — target script missing on disk", nil)
        }

        let inTempOrDownloads = lowerCheck.hasPrefix("/tmp/")
            || lowerCheck.hasPrefix("/private/tmp/")
            || lowerCheck.hasPrefix("/var/tmp/")
            || lowerCheck.contains("/downloads/")
            || lowerCheck.contains("/desktop/")
            || lowerCheck.contains("/users/shared/")
        let pathComponents = URL(fileURLWithPath: checkPath).pathComponents
        let inHiddenDir = pathComponents.contains { $0.hasPrefix(".") && $0 != "." && $0 != ".." }

        if hasInlineSuspiciousCmd {
            return (.suspicious, "Inline shell/network command via \(execName)", nil)
        }
        if inTempOrDownloads {
            return (.suspicious, "Runs from Temp/Downloads/Shared location", nil)
        }
        if inHiddenDir && !lowerCheck.contains("/.homebrew") {
            return (.suspicious, "Executable inside hidden dot-directory", nil)
        }
        if isScriptRunner {
            let scriptName = scriptPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "inline"
            return (.review, "Script runner (\(execName): \(scriptName)) — verify source", nil)
        }

        let sig = inspectAgentBinarySignature(at: rawProg, cache: &sigCache)
        if !sig.signed {
            return (.suspicious, "Unsigned executable — verify origin", nil)
        }
        if !sig.valid {
            return (.suspicious, "Modified or invalid code signature", sig.teamId)
        }
        let team = sig.teamId ?? ""
        if team == "not set" || (team.isEmpty && !(sig.authority ?? "").contains("Apple")) {
            return (.review, "Ad-hoc signed — no Apple Developer Team ID", "not set")
        }

        let trustedPrefix = lowerProg.hasPrefix("/applications/")
            || lowerProg.hasPrefix("/library/")
            || lowerProg.hasPrefix("/system/")
            || lowerProg.hasPrefix("/usr/")
            || lowerProg.hasPrefix("/opt/homebrew/")
            || lowerProg.contains("/library/application support/")
            || lowerProg.contains("/library/printers/")
        if !trustedPrefix {
            let teamNote = team.isEmpty ? "Signed" : "Team \(team)"
            return (.review, "\(teamNote) outside standard /Applications or /Library", team.isEmpty ? nil : team)
        }

        if let auth = sig.authority, auth.contains("Apple") && team.isEmpty {
            return (.verified, "Apple-signed binary", "Apple")
        }
        return (.verified, team.isEmpty ? "Valid signature" : "Signed Vendor (\(team))", team.isEmpty ? nil : team)
    }

    private struct TrustedAgentRecord: Codable, Equatable {
        let label: String
        let plistPath: String
        let programPath: String
        let teamIdentifier: String?
        let trustedAt: TimeInterval
    }

    private func trustedAgentsFilePath() -> String {
        return homePath(".config/sequoiaguard/trusted-agents.json")
    }

    private func loadTrustedAgentMap() -> [String: TrustedAgentRecord] {
        let path = trustedAgentsFilePath()
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let decoded = try? JSONDecoder().decode([String: TrustedAgentRecord].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveTrustedAgentMap(_ map: [String: TrustedAgentRecord]) {
        let path = trustedAgentsFilePath()
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    func trustLaunchAgent(_ agent: LaunchAgentEntry) {
        guard !agent.isSelfXguard, !agent.isOrphaned else { return }
        var map = loadTrustedAgentMap()
        map[agent.plistPath] = TrustedAgentRecord(
            label: agent.label,
            plistPath: agent.plistPath,
            programPath: agent.programPath ?? "",
            teamIdentifier: agent.teamIdentifier,
            trustedAt: Date().timeIntervalSince1970
        )
        saveTrustedAgentMap(map)
        agentsStatusNote = "Added \(agent.label) to Trusted Agents allowlist."
        loadLaunchAgents()
    }

    func untrustLaunchAgent(_ agent: LaunchAgentEntry) {
        var map = loadTrustedAgentMap()
        map.removeValue(forKey: agent.plistPath)
        saveTrustedAgentMap(map)
        agentsStatusNote = "Removed \(agent.label) from Trusted Agents allowlist."
        loadLaunchAgents()
    }

    func loadLaunchAgents() {
        guard !isLoadingAgents else { return }
        isLoadingAgents = true
        agentsStatusNote = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            let trustedMap = self.loadTrustedAgentMap()
            let dirs: [(path: String, scope: String, needsAdmin: Bool)] = [
                (self.homePath("Library/LaunchAgents"), "User Agent", false),
                ("/Library/LaunchAgents", "Global Agent", true),
                ("/Library/LaunchDaemons", "System Daemon", true)
            ]
            let listRes = self.runShell("/bin/launchctl list 2>/dev/null || true")
            var activeLabels: Set<String> = []
            for line in listRes.stdout.components(separatedBy: .newlines) {
                let cols = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
                if let last = cols.last { activeLabels.insert(String(last)) }
            }
            let disabledGuiOut = self.runShell("/bin/launchctl print-disabled gui/\(getuid()) 2>/dev/null || true").stdout
            let disabledSysOut = self.runShell("/bin/launchctl print-disabled system 2>/dev/null || true").stdout

            var sigCache: [String: (signed: Bool, valid: Bool, teamId: String?, authority: String?)] = [:]
            var entries: [LaunchAgentEntry] = []
            for dir in dirs {
                guard fm.fileExists(atPath: dir.path),
                      let files = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
                for f in files where f.hasSuffix(".plist") {
                    let fullPath = dir.path + "/" + f
                    guard let dict = self.readRawPlistDict(atPath: fullPath) else { continue }
                    let label = (dict["Label"] as? String) ?? String(f.dropLast(6))
                    if label.hasPrefix("com.apple.") { continue }

                    let progArgs = (dict["ProgramArguments"] as? [String]) ?? []
                    var progPath = dict["Program"] as? String
                    if (progPath == nil || progPath!.isEmpty), let first = progArgs.first {
                        progPath = first
                    }
                    let runAtLoad = (dict["RunAtLoad"] as? Bool) ?? false
                    let plistDisabled = (dict["Disabled"] as? Bool) ?? false
                    let disabledSource = dir.needsAdmin ? disabledSysOut : disabledGuiOut
                    let printDisabled = disabledSource.contains("\"\(label)\" => disabled") || disabledSource.contains("\"\(label)\" => true")
                    let isEnabled = activeLabels.contains(label) || (!plistDisabled && !printDisabled)

                    var orphaned = false
                    if let p = progPath, !p.isEmpty {
                        if !fm.fileExists(atPath: p) {
                            orphaned = true
                        } else if let appIdx = p.range(of: ".app/") {
                            let appBundle = String(p[..<appIdx.upperBound]).dropLast()
                            if !fm.fileExists(atPath: String(appBundle)) {
                                orphaned = true
                            }
                        }
                    }

                    let isSelf = (label == "com.sequoia.depguard")
                    let risk = self.assessLaunchAgentRisk(
                        label: label,
                        programPath: progPath,
                        programArgs: progArgs,
                        isOrphaned: orphaned,
                        isSelfXguard: isSelf,
                        sigCache: &sigCache
                    )

                    let isOrphanFinal = (orphaned || risk.level == .orphaned)
                    var userTrusted = false
                    var finalLevel = risk.level
                    var finalReason = risk.reason
                    if !isSelf, !isOrphanFinal,
                       let savedTrust = trustedMap[fullPath],
                       savedTrust.programPath == (progPath ?? ""),
                       savedTrust.teamIdentifier == risk.teamId {
                        userTrusted = true
                        finalLevel = .trusted
                        finalReason = "Trusted by user (" + risk.reason + ")"
                    }

                    entries.append(LaunchAgentEntry(
                        id: fullPath,
                        label: label,
                        plistPath: fullPath,
                        scope: dir.scope,
                        programPath: progPath,
                        runAtLoad: runAtLoad,
                        isEnabled: isEnabled,
                        isOrphaned: isOrphanFinal,
                        isSelfXguard: isSelf,
                        requiresAdmin: dir.needsAdmin,
                        isUserTrusted: userTrusted,
                        riskLevel: finalLevel,
                        riskReason: finalReason,
                        teamIdentifier: risk.teamId
                    ))
                }
            }

            func riskRank(_ r: AgentRiskLevel) -> Int {
                switch r {
                case .suspicious: return 0
                case .review: return 1
                case .orphaned: return 2
                case .xguard: return 3
                case .trusted: return 4
                case .verified: return 5
                }
            }

            entries.sort { a, b in
                let ra = riskRank(a.riskLevel)
                let rb = riskRank(b.riskLevel)
                if ra != rb { return ra < rb }
                return a.label.lowercased() < b.label.lowercased()
            }
            let suspectCount = entries.filter { $0.riskLevel == .suspicious }.count
            let reviewCount = entries.filter { $0.riskLevel == .review }.count
            let orphanCount = entries.filter { $0.isOrphaned }.count
            let trustedCount = entries.filter { $0.isUserTrusted }.count
            DispatchQueue.main.async {
                self.launchAgents = entries
                self.isLoadingAgents = false
                if entries.isEmpty {
                    self.agentsStatusNote = "No third-party LaunchAgents or LaunchDaemons found."
                } else {
                    var parts = ["\(entries.count) third-party item(s)"]
                    if suspectCount > 0 { parts.append("\(suspectCount) suspect") }
                    if reviewCount > 0 { parts.append("\(reviewCount) to review") }
                    if trustedCount > 0 { parts.append("\(trustedCount) trusted") }
                    parts.append("\(orphanCount) orphaned")
                    self.agentsStatusNote = parts.joined(separator: " · ") + "."
                }
            }
        }
    }

    func toggleLaunchAgent(_ agent: LaunchAgentEntry) {
        guard activeAgentId == nil else { return }
        activeAgentId = agent.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let uid = getuid()
            let cmd: String
            if agent.requiresAdmin {
                let raw = agent.isEnabled
                    ? "/bin/launchctl disable system/" + self.shellEscape(agent.label) + " ; /bin/launchctl bootout system " + self.shellEscape(agent.plistPath) + " 2>/dev/null || /bin/launchctl unload -w " + self.shellEscape(agent.plistPath)
                    : "/bin/launchctl enable system/" + self.shellEscape(agent.label) + " ; /bin/launchctl bootstrap system " + self.shellEscape(agent.plistPath) + " 2>/dev/null || /bin/launchctl load -w " + self.shellEscape(agent.plistPath)
                let escaped = raw.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                cmd = "/usr/bin/osascript -e " + self.shellEscape("do shell script \"\(escaped)\" with administrator privileges")
            } else {
                cmd = agent.isEnabled
                    ? "/bin/launchctl disable gui/\(uid)/" + self.shellEscape(agent.label) + " ; /bin/launchctl bootout gui/\(uid) " + self.shellEscape(agent.plistPath) + " 2>/dev/null || true"
                    : "/bin/launchctl enable gui/\(uid)/" + self.shellEscape(agent.label) + " ; /bin/launchctl bootstrap gui/\(uid) " + self.shellEscape(agent.plistPath) + " 2>/dev/null || true"
            }
            let res = self.runShell(cmd)
            DispatchQueue.main.async {
                self.activeAgentId = nil
                self.agentsStatusNote = res.status == 0
                    ? "\(agent.isEnabled ? "Paused" : "Enabled") \(agent.label)."
                    : "Could not change \(agent.label) (admin cancelled or protected)."
                self.loadLaunchAgents()
            }
        }
    }

    func deleteLaunchAgent(_ agent: LaunchAgentEntry) {
        guard activeAgentId == nil, !agent.isSelfXguard else { return }
        activeAgentId = agent.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let uid = getuid()
            var ok = false
            if agent.requiresAdmin {
                let raw = "/bin/launchctl bootout system " + self.shellEscape(agent.plistPath) + " 2>/dev/null || true ; rm -f " + self.shellEscape(agent.plistPath)
                let escaped = raw.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                ok = self.runShell("/usr/bin/osascript -e " + self.shellEscape("do shell script \"\(escaped)\" with administrator privileges")).status == 0
            } else {
                _ = self.runShell("/bin/launchctl bootout gui/\(uid) " + self.shellEscape(agent.plistPath) + " 2>/dev/null || true")
                ok = (try? FileManager.default.removeItem(atPath: agent.plistPath)) != nil
            }
            DispatchQueue.main.async {
                self.activeAgentId = nil
                self.agentsStatusNote = ok ? "Removed orphaned plist \(agent.label)." : "Could not remove \(agent.plistPath)."
                self.loadLaunchAgents()
            }
        }
    }

    // MARK: - App Security X-Ray & Audit Export
    func inspectAppSecurityXRay(_ item: DepItem) {
        guard let appPath = item.appPath, !isInspectingXRay else { return }
        isInspectingXRay = true
        statusMessage = "Running Security X-Ray on \(item.name)..."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let info = self.readRawPlistDict(atPath: appPath + "/Contents/Info.plist")
            let bundleId = (info?["CFBundleIdentifier"] as? String) ?? item.name.lowercased()
            let execName = (info?["CFBundleExecutable"] as? String) ?? ""
            let execPath = !execName.isEmpty ? (appPath + "/Contents/MacOS/" + execName) : ""

            let csRes = self.runShell("codesign -dv --verbose=4 " + self.shellEscape(appPath))
            let csText = csRes.stderr + "\n" + csRes.stdout
            var teamId = "Not Set (Ad-hoc)"
            var authorities: [String] = []
            var hardenedRuntime = false
            for line in csText.components(separatedBy: .newlines) {
                if line.hasPrefix("TeamIdentifier=") {
                    let val = line.replacingOccurrences(of: "TeamIdentifier=", with: "").trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { teamId = val }
                } else if line.hasPrefix("Authority=") {
                    authorities.append(line.replacingOccurrences(of: "Authority=", with: "").trimmingCharacters(in: .whitespaces))
                } else if line.hasPrefix("CodeDirectory ") && line.lowercased().contains("runtime") {
                    hardenedRuntime = true
                }
            }
            let authorityStr = authorities.first ?? (teamId == "Not Set (Ad-hoc)" ? "Ad-hoc / Local Signature" : "Apple / Third-Party Certificate")
            let existingPinned = self.pinnedTeamId(for: bundleId)
            if existingPinned == nil && !bundleId.isEmpty && teamId != "Not Set (Ad-hoc)" && teamId != "not set" {
                self.savePinnedTeamId(teamId, for: bundleId)
            }
            let pinned = existingPinned ?? self.pinnedTeamId(for: bundleId)
            let mismatch = (existingPinned != nil && teamId != "Not Set (Ad-hoc)" && teamId != "not set" && existingPinned != teamId)

            let entRes = self.runShell("codesign --display --entitlements :- " + self.shellEscape(appPath) + " 2>/dev/null || true")
            let entXml = entRes.stdout
            let isSandboxed = entXml.contains("com.apple.security.app-sandbox")
            let entChecks: [(key: String, label: String)] = [
                ("com.apple.security.app-sandbox", "App Sandbox"),
                ("com.apple.security.device.camera", "Camera Access"),
                ("com.apple.security.device.audio-input", "Microphone Access"),
                ("com.apple.security.automation.apple-events", "AppleEvents Automation"),
                ("com.apple.security.files.user-selected.read-write", "User-Selected Files R/W"),
                ("com.apple.security.cs.allow-jit", "Allow JIT Memory"),
                ("com.apple.security.cs.allow-unsigned-executable-memory", "Unsigned Exec Memory"),
                ("com.apple.security.cs.disable-library-validation", "Disable Library Validation"),
                ("com.apple.security.network.client", "Outbound Network"),
                ("com.apple.security.network.server", "Inbound Network Server")
            ]
            var detectedEnts: [String] = []
            for entry in entChecks where entXml.contains(entry.key) {
                detectedEnts.append(entry.label)
            }
            if detectedEnts.isEmpty {
                detectedEnts.append("No special entitlements declared")
            }

            let archList = !execPath.isEmpty ? self.detectBinaryArchs(executablePath: execPath) : []
            let archStr = archList.isEmpty ? (item.archLabel ?? "Bundle / Script") : archList.joined(separator: " + ")
            let shaStr: String
            if !execPath.isEmpty && FileManager.default.fileExists(atPath: execPath) {
                let s = self.runShell("shasum -a 256 " + self.shellEscape(execPath) + " | awk '{print $1}'")
                    .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                shaStr = s.isEmpty ? "Unavailable" : s
            } else {
                shaStr = "Unavailable"
            }

            let report = AppSecurityXRayReport(
                id: item.id + ":" + appPath,
                item: item,
                bundleId: bundleId,
                appPath: appPath,
                architectures: archStr,
                teamId: teamId,
                pinnedTeamId: pinned,
                teamPinMismatch: mismatch,
                authority: authorityStr,
                hardenedRuntime: hardenedRuntime,
                isSandboxed: isSandboxed,
                entitlementsSummary: detectedEnts,
                executableSha256: shaStr
            )
            DispatchQueue.main.async {
                self.isInspectingXRay = false
                self.xRayReport = report
                self.statusMessage = "Security X-Ray ready for \(item.name)."
            }
        }
    }

    private func csvEscape(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    func exportSecurityAudit(asCSV: Bool) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let dateTag = df.string(from: Date())
        let isoNow = ISO8601DateFormatter().string(from: Date())
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Xguard-Security-Audit-\(dateTag).\(asCSV ? "csv" : "json")"
        panel.title = "Export Xguard Security & Patch Audit"
        guard panel.runModal() == .OK, let destUrl = panel.url else { return }

        if asCSV {
            var rows: [String] = ["Section,Name,Status,VersionOrDetail,TargetOrMetadata"]
            rows.append(["Posture", "macOS Firewall", firewallEnabled == true ? "ON" : "OFF", firewallDetail, ""].map(csvEscape).joined(separator: ","))
            rows.append(["Posture", "Stealth Mode", stealthEnabled == true ? "ON" : "OFF", stealthDetail, ""].map(csvEscape).joined(separator: ","))
            rows.append(["Posture", "FileVault", fileVaultEnabled == true ? "ON" : "OFF", fileVaultDetail, ""].map(csvEscape).joined(separator: ","))
            rows.append(["Posture", "Gatekeeper", gatekeeperEnabled == true ? "ON" : "OFF", gatekeeperDetail, ""].map(csvEscape).joined(separator: ","))
            rows.append(["Posture", "XProtect", xprotectEnabled == true ? "ON" : "OFF", xprotectDetail, ""].map(csvEscape).joined(separator: ","))
            rows.append(["Posture", "SIP", sipEnabled == true ? "ON" : "OFF", sipDetail, ""].map(csvEscape).joined(separator: ","))
            rows.append(["Posture", "Time Machine", timeMachineEnabled == true ? "ON" : "OFF", timeMachineDetail, ""].map(csvEscape).joined(separator: ","))
            let activeAgents = launchAgents.filter { $0.isEnabled }
            for ag in activeAgents {
                let statusStr = "\(ag.riskLevel.rawValue): \(ag.riskReason)"
                rows.append(["Agent", ag.label, statusStr, ag.scope, ag.programPath ?? ag.plistPath].map(csvEscape).joined(separator: ","))
            }
            for row in selfUpdateRows {
                rows.append(["Audit", row.label, row.isWarning ? "WARNING" : "OK", row.detail, isoNow].map(csvEscape).joined(separator: ","))
            }
            for item in items {
                let st = item.brokenReason != nil ? "GHOST" : (item.isPinned ? "PINNED" : (item.isOutdated ? "OUTDATED" : "CURRENT"))
                let ver = "\(item.installedVersion) -> \(item.latestVersion)"
                let meta = [item.manager, item.archLabel ?? "", item.appPath ?? ""].filter { !$0.isEmpty }.joined(separator: " | ")
                rows.append(["Application", item.name, st, ver, meta].map(csvEscape).joined(separator: ","))
            }
            let csvText = rows.joined(separator: "\n")
            do {
                try csvText.write(to: destUrl, atomically: true, encoding: .utf8)
                statusMessage = "Exported CSV audit to \(destUrl.lastPathComponent)."
                auditStatusNote = "Saved CSV audit to \(destUrl.lastPathComponent)."
            } catch {
                statusMessage = "CSV export failed: \(error.localizedDescription)"
                auditStatusNote = "CSV export failed: \(error.localizedDescription)"
            }
        } else {
            let activeAgents = launchAgents.filter { $0.isEnabled }
            let payload: [String: Any] = [
                "generatedAt": isoNow,
                "xguardVersion": appVer,
                "osVersion": currentOSVersion,
                "hostName": Host.current().localizedName ?? "Mac",
                "systemPosture": [
                    "firewallEnabled": firewallEnabled as Any,
                    "stealthEnabled": stealthEnabled as Any,
                    "fileVaultEnabled": fileVaultEnabled as Any,
                    "gatekeeperEnabled": gatekeeperEnabled as Any,
                    "xprotectEnabled": xprotectEnabled as Any,
                    "sipEnabled": sipEnabled as Any,
                    "timeMachineEnabled": timeMachineEnabled as Any,
                    "timeMachineDetail": timeMachineDetail,
                    "travelModePauseBatteryHotspot": pauseOnBatteryOrHotspot,
                    "quietHoursEnabled": quietHoursEnabled
                ],
                "activeAgents": activeAgents.map { [
                    "label": $0.label,
                    "scope": $0.scope,
                    "riskLevel": $0.riskLevel.rawValue,
                    "riskReason": $0.riskReason,
                    "teamIdentifier": $0.teamIdentifier ?? "",
                    "isOrphaned": $0.isOrphaned,
                    "programPath": $0.programPath ?? ""
                ] },
                "pinnedTeamIds": loadPinnedTeamIds(),
                "auditChecks": selfUpdateRows.map { [
                    "label": $0.label,
                    "detail": $0.detail,
                    "isWarning": $0.isWarning
                ] },
                "applications": items.map { [
                    "name": $0.name,
                    "manager": $0.manager,
                    "installedVersion": $0.installedVersion,
                    "latestVersion": $0.latestVersion,
                    "isOutdated": $0.isOutdated,
                    "isPinned": $0.isPinned,
                    "arch": $0.archLabel ?? "",
                    "path": $0.appPath ?? ""
                ] }
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
                do {
                    try data.write(to: destUrl)
                    statusMessage = "Exported JSON audit to \(destUrl.lastPathComponent)."
                    auditStatusNote = "Saved JSON audit to \(destUrl.lastPathComponent)."
                } catch {
                    statusMessage = "JSON export failed: \(error.localizedDescription)"
                    auditStatusNote = "JSON export failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func exportSecurityAuditFormats(includeJSON: Bool, includeCSV: Bool) {
        guard includeJSON || includeCSV else { return }
        if includeJSON && !includeCSV {
            exportSecurityAudit(asCSV: false)
            return
        }
        if includeCSV && !includeJSON {
            exportSecurityAudit(asCSV: true)
            return
        }

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let dateTag = df.string(from: Date())
        let isoNow = ISO8601DateFormatter().string(from: Date())
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

        let panel = NSOpenPanel()
        panel.title = "Choose Folder to Export JSON + CSV Audit Reports"
        panel.prompt = "Export Both"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dirUrl = panel.url else { return }

        let jsonUrl = dirUrl.appendingPathComponent("Xguard-Security-Audit-\(dateTag).json")
        let csvUrl = dirUrl.appendingPathComponent("Xguard-Security-Audit-\(dateTag).csv")

        var rows: [String] = ["Section,Name,Status,VersionOrDetail,TargetOrMetadata"]
        rows.append(["Posture", "macOS Firewall", firewallEnabled == true ? "ON" : "OFF", firewallDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Posture", "Stealth Mode", stealthEnabled == true ? "ON" : "OFF", stealthDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Posture", "FileVault", fileVaultEnabled == true ? "ON" : "OFF", fileVaultDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Posture", "Gatekeeper", gatekeeperEnabled == true ? "ON" : "OFF", gatekeeperDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Posture", "XProtect", xprotectEnabled == true ? "ON" : "OFF", xprotectDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Posture", "SIP", sipEnabled == true ? "ON" : "OFF", sipDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Posture", "Time Machine", timeMachineEnabled == true ? "ON" : "OFF", timeMachineDetail, ""].map(csvEscape).joined(separator: ","))
        let activeAgents = launchAgents.filter { $0.isEnabled }
        for ag in activeAgents {
            let statusStr = "\(ag.riskLevel.rawValue): \(ag.riskReason)"
            rows.append(["Agent", ag.label, statusStr, ag.scope, ag.programPath ?? ag.plistPath].map(csvEscape).joined(separator: ","))
        }
        for row in selfUpdateRows {
            rows.append(["Audit", row.label, row.isWarning ? "WARNING" : "OK", row.detail, isoNow].map(csvEscape).joined(separator: ","))
        }
        for item in items {
            let st = item.brokenReason != nil ? "GHOST" : (item.isPinned ? "PINNED" : (item.isOutdated ? "OUTDATED" : "CURRENT"))
            let ver = "\(item.installedVersion) -> \(item.latestVersion)"
            let meta = [item.manager, item.archLabel ?? "", item.appPath ?? ""].filter { !$0.isEmpty }.joined(separator: " | ")
            rows.append(["Application", item.name, st, ver, meta].map(csvEscape).joined(separator: ","))
        }

        let payload: [String: Any] = [
            "generatedAt": isoNow,
            "xguardVersion": appVer,
            "osVersion": currentOSVersion,
            "hostName": Host.current().localizedName ?? "Mac",
            "systemPosture": [
                "firewallEnabled": firewallEnabled as Any,
                "stealthEnabled": stealthEnabled as Any,
                "fileVaultEnabled": fileVaultEnabled as Any,
                "gatekeeperEnabled": gatekeeperEnabled as Any,
                "xprotectEnabled": xprotectEnabled as Any,
                "sipEnabled": sipEnabled as Any,
                "timeMachineEnabled": timeMachineEnabled as Any,
                "timeMachineDetail": timeMachineDetail,
                "travelModePauseBatteryHotspot": pauseOnBatteryOrHotspot,
                "quietHoursEnabled": quietHoursEnabled
            ],
            "activeAgents": activeAgents.map { [
                "label": $0.label,
                "scope": $0.scope,
                "riskLevel": $0.riskLevel.rawValue,
                "riskReason": $0.riskReason,
                "teamIdentifier": $0.teamIdentifier ?? "",
                "isOrphaned": $0.isOrphaned,
                "programPath": $0.programPath ?? ""
            ] },
            "pinnedTeamIds": loadPinnedTeamIds(),
            "auditChecks": selfUpdateRows.map { [
                "label": $0.label,
                "detail": $0.detail,
                "isWarning": $0.isWarning
            ] },
            "applications": items.map { [
                "name": $0.name,
                "manager": $0.manager,
                "installedVersion": $0.installedVersion,
                "latestVersion": $0.latestVersion,
                "isOutdated": $0.isOutdated,
                "isPinned": $0.isPinned,
                "arch": $0.archLabel ?? "",
                "path": $0.appPath ?? ""
            ] }
        ]

        do {
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
                try data.write(to: jsonUrl)
            }
            try rows.joined(separator: "\n").write(to: csvUrl, atomically: true, encoding: .utf8)
            auditStatusNote = "Exported both JSON & CSV reports into \(dirUrl.lastPathComponent)/."
            statusMessage = "Exported JSON + CSV security audits."
        } catch {
            auditStatusNote = "Dual export failed: \(error.localizedDescription)"
            statusMessage = "Audit export failed."
        }
    }

    // MARK: - About My Mac (Hardware & Software Specifications)
    func loadMacSpecs() {
        guard !isLoadingMacSpecs else { return }
        isLoadingMacSpecs = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let hwModel = self.runShell("sysctl -n hw.model 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let cpuBrand = self.runShell("sysctl -n machdep.cpu.brand_string 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let totalCores = self.runShell("sysctl -n hw.ncpu 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let pCores = self.runShell("sysctl -n hw.perflevel0.logicalcpu 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let eCores = self.runShell("sysctl -n hw.perflevel1.logicalcpu 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)

            let spOut = self.runShell("/usr/sbin/system_profiler SPHardwareDataType SPDisplaysDataType 2>/dev/null || true").stdout
            var modelName = ""
            var chipName = ""
            var serialNum = ""
            var gpuModels: [String] = []
            var displayRes: [String] = []
            for rawLine in spOut.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if modelName.isEmpty && line.hasPrefix("Model Name:") {
                    modelName = line.replacingOccurrences(of: "Model Name:", with: "").trimmingCharacters(in: .whitespaces)
                } else if chipName.isEmpty && (line.hasPrefix("Chip:") || line.hasPrefix("Processor Name:")) {
                    chipName = line.replacingOccurrences(of: "Chip:", with: "")
                        .replacingOccurrences(of: "Processor Name:", with: "")
                        .trimmingCharacters(in: .whitespaces)
                } else if serialNum.isEmpty && line.hasPrefix("Serial Number") {
                    if let colon = line.firstIndex(of: ":") {
                        serialNum = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    }
                } else if line.hasPrefix("Chipset Model:") {
                    let g = line.replacingOccurrences(of: "Chipset Model:", with: "").trimmingCharacters(in: .whitespaces)
                    if !g.isEmpty && !gpuModels.contains(g) { gpuModels.append(g) }
                } else if line.hasPrefix("Resolution:") {
                    let r = line.replacingOccurrences(of: "Resolution:", with: "").trimmingCharacters(in: .whitespaces)
                    if !r.isEmpty { displayRes.append(r) }
                }
            }

            let memBytes = ProcessInfo.processInfo.physicalMemory
            let memGb = Int(round(Double(memBytes) / 1_073_741_824.0))
            let ramLabel = "\(memGb) GB Unified / Physical RAM"

            var coreSummary = totalCores.isEmpty ? "\(ProcessInfo.processInfo.processorCount) cores" : "\(totalCores) cores"
            if !pCores.isEmpty && !eCores.isEmpty {
                coreSummary += " (\(pCores) Performance + \(eCores) Efficiency)"
            }

            let fmt = ByteCountFormatter()
            fmt.allowedUnits = [.useGB, .useTB]
            fmt.countStyle = .decimal
            var diskSummary = "Unavailable"
            if let fs = try? FileManager.default.attributesOfFileSystem(forPath: "/"),
               let total = fs[.systemSize] as? NSNumber,
               let free = fs[.systemFreeSize] as? NSNumber {
                let totalStr = fmt.string(fromByteCount: total.int64Value)
                let freeStr = fmt.string(fromByteCount: free.int64Value)
                diskSummary = "\(freeStr) available of \(totalStr)"
            }

            let battOut = self.runShell("/usr/bin/pmset -g batt 2>/dev/null || true").stdout
            let hasBattery = battOut.contains("InternalBattery")
            var powerSummary = "Desktop AC Power (No Internal Battery)"
            if hasBattery {
                let lines = battOut.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
                if let bLine = lines.first(where: { $0.contains("InternalBattery") }) {
                    let cleaned = bLine.replacingOccurrences(of: "\t", with: " ")
                    powerSummary = cleaned
                } else {
                    powerSummary = self.isOnBatteryPower ? "On Battery Power" : "AC Power Connected"
                }
            }

            #if arch(arm64)
            let archLabel = "Apple Silicon (arm64)"
            #else
            let archLabel = "Intel (x86_64)"
            #endif

            let osName = self.runShell("sw_vers -productName 2>/dev/null || echo macOS").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let osVer = self.runShell("sw_vers -productVersion 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let osBuild = self.runShell("sw_vers -buildVersion 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let kernel = self.runShell("uname -sr 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let localIp = self.runShell("ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo 'Offline / Local'").stdout.trimmingCharacters(in: .whitespacesAndNewlines)

            let upSec = Int(ProcessInfo.processInfo.systemUptime)
            let days = upSec / 86400
            let hrs = (upSec % 86400) / 3600
            let mins = (upSec % 3600) / 60
            let uptimeStr = days > 0 ? "\(days)d \(hrs)h \(mins)m" : "\(hrs)h \(mins)m"

            let brewVer = self.runShell("brew --version 2>/dev/null | head -n 1 || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let swiftVer = self.runShell("swift --version 2>/dev/null | head -n 1 || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let gitVer = self.runShell("git --version 2>/dev/null | head -n 1 || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)

            let resolvedModel = modelName.isEmpty ? (hwModel.isEmpty ? "Mac" : hwModel) : (hwModel.isEmpty ? modelName : "\(modelName) (\(hwModel))")
            let resolvedChip = !chipName.isEmpty ? chipName : (!cpuBrand.isEmpty ? cpuBrand : archLabel)

            var hwRows: [MacSpecRow] = [
                MacSpecRow(label: "Model", value: resolvedModel),
                MacSpecRow(label: "Chip / Processor", value: resolvedChip),
                MacSpecRow(label: "CPU Cores", value: coreSummary),
                MacSpecRow(label: "Architecture", value: archLabel),
                MacSpecRow(label: "Memory (RAM)", value: ramLabel),
                MacSpecRow(label: "Graphics (GPU)", value: gpuModels.isEmpty ? resolvedChip : gpuModels.joined(separator: " · ")),
                MacSpecRow(label: "Display(s)", value: displayRes.isEmpty ? "Built-in / External Display" : displayRes.joined(separator: " | ")),
                MacSpecRow(label: "Boot Disk (/)", value: diskSummary),
                MacSpecRow(label: "Power / Battery", value: powerSummary)
            ]
            if !serialNum.isEmpty {
                hwRows.append(MacSpecRow(label: "Serial Number", value: serialNum))
            }

            let postureSummary = [
                "Firewall: \(self.firewallEnabled == true ? "ON" : "OFF")",
                "Stealth: \(self.stealthEnabled == true ? "ON" : "OFF")",
                "FileVault: \(self.fileVaultEnabled == true ? "ON" : "OFF")",
                "SIP: \(self.sipEnabled == true ? "ON" : "OFF")"
            ].joined(separator: " · ")

            let swRows: [MacSpecRow] = [
                MacSpecRow(label: "Operating System", value: "\(osName) \(osVer.isEmpty ? self.currentOSVersion : osVer)\(osBuild.isEmpty ? "" : " (\(osBuild))")"),
                MacSpecRow(label: "Kernel", value: kernel.isEmpty ? "Darwin" : kernel),
                MacSpecRow(label: "Computer Name", value: Host.current().localizedName ?? ProcessInfo.processInfo.hostName),
                MacSpecRow(label: "Current User", value: NSUserName()),
                MacSpecRow(label: "System Uptime", value: uptimeStr),
                MacSpecRow(label: "Local IP Address", value: localIp.isEmpty ? "Offline / Local" : localIp),
                MacSpecRow(label: "Security Posture", value: postureSummary),
                MacSpecRow(label: "Managed Apps", value: "\(self.items.count) tracked · \(self.loadPinnedTeamIds().count) Team ID(s) pinned"),
                MacSpecRow(label: "Homebrew", value: brewVer.isEmpty ? "Not installed" : brewVer),
                MacSpecRow(label: "Swift Toolchain", value: swiftVer.isEmpty ? "Not installed" : swiftVer),
                MacSpecRow(label: "Git", value: gitVer.isEmpty ? "Not installed" : gitVer)
            ]

            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss"
            let report = MacSpecsReport(
                modelTitle: resolvedModel,
                chipSummary: "\(resolvedChip) · \(memGb) GB RAM",
                isPortableMac: hasBattery,
                hardwareRows: hwRows,
                softwareRows: swRows,
                collectedAt: df.string(from: Date())
            )
            DispatchQueue.main.async {
                self.macSpecs = report
                self.isLoadingMacSpecs = false
            }
        }
    }

    func copyMacSpecsToClipboard() {
        guard let specs = macSpecs else { return }
        var lines: [String] = ["=== About My Mac (\(specs.collectedAt)) ===", "", "[Hardware]"]
        for r in specs.hardwareRows { lines.append("\(r.label): \(r.value)") }
        lines.append("")
        lines.append("[Software & Security]")
        for r in specs.softwareRows { lines.append("\(r.label): \(r.value)") }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        statusMessage = "Copied Mac hardware & software specs to clipboard."
    }

    // MARK: - MacBook Power & Battery Control (pmset, SPPowerDataType, ioreg)
    var hasPendingPowerChanges: Bool {
        guard let r = powerReport else { return false }
        if r.hasBattery && draftBatteryProfile != r.batteryProfile { return true }
        return draftAcProfile != r.acProfile
    }

    var currentLowPowerRuleIndex: Int {
        // 0 = Never, 1 = Only on Battery, 2 = Only on Adapter, 3 = Always
        let battOn = draftBatteryProfile.supportsPowerMode
            ? (draftBatteryProfile.powerModeValue == 1)
            : draftBatteryProfile.lowPowerMode
        let acOn = draftAcProfile.supportsPowerMode
            ? (draftAcProfile.powerModeValue == 1)
            : draftAcProfile.lowPowerMode
        if battOn && acOn { return 3 }
        if battOn && !acOn { return 1 }
        if !battOn && acOn { return 2 }
        return 0
    }

    func applyLowPowerRulePreset(_ ruleIndex: Int) {
        let wantBatt = (ruleIndex == 1 || ruleIndex == 3)
        let wantAc = (ruleIndex == 2 || ruleIndex == 3)
        if draftBatteryProfile.supportsPowerMode {
            draftBatteryProfile.powerModeValue = wantBatt ? 1 : (draftBatteryProfile.powerModeValue == 1 ? 0 : draftBatteryProfile.powerModeValue)
        }
        if draftBatteryProfile.supportsLowPowerMode {
            draftBatteryProfile.lowPowerMode = wantBatt
        }
        if draftAcProfile.supportsPowerMode {
            draftAcProfile.powerModeValue = wantAc ? 1 : (draftAcProfile.powerModeValue == 1 ? 0 : draftAcProfile.powerModeValue)
        }
        if draftAcProfile.supportsLowPowerMode {
            draftAcProfile.lowPowerMode = wantAc
        }
    }

    func discardPowerChanges() {
        guard let r = powerReport else { return }
        draftBatteryProfile = r.batteryProfile
        draftAcProfile = r.acProfile
        powerStatusNote = nil
    }

    private func parsePmsetProfileLines(_ lines: [String]) -> PmsetProfileSettings {
        var prof = PmsetProfileSettings()
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let key = String(parts[0]).lowercased()
            let valStr = String(parts[1])
            let intVal = Int(valStr) ?? 0
            switch key {
            case "powermode":
                prof.supportsPowerMode = true
                prof.powerModeValue = intVal
                prof.lowPowerMode = (intVal == 1)
            case "lowpowermode":
                prof.supportsLowPowerMode = true
                prof.lowPowerMode = (intVal != 0)
            case "displaysleep":
                prof.displaySleep = intVal
            case "sleep":
                prof.systemSleep = intVal
            case "disksleep":
                prof.diskSleep = intVal
            case "womp":
                prof.wakeForNetwork = (intVal != 0)
            case "powernap":
                prof.supportsPowerNap = true
                prof.powerNap = (intVal != 0)
            case "lessbright":
                prof.supportsLessBright = true
                prof.dimDisplayOnBattery = (intVal != 0)
            case "gpuswitch":
                prof.supportsGpuSwitch = true
                prof.gpuSwitch = intVal
            default:
                break
            }
        }
        return prof
    }

    private func recordAndLoadBatteryHistory(currentPercent: Int?, isOnAC: Bool, pmsetLogOut: String) -> [BatteryLogPoint] {
        let dir = homePath(".config/sequoiaguard")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let historyPath = dir + "/battery-history.json"

        let now = Date().timeIntervalSince1970
        let cutoff = now - (24.0 * 3600.0)
        var storedEntries: [[String: Any]] = []
        if let data = try? Data(contentsOf: URL(fileURLWithPath: historyPath)),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            storedEntries = arr.filter { ($0["ts"] as? TimeInterval ?? 0) >= cutoff }
        }

        // Extract historical transitions over last 24h from native pmset -g log
        let logDf = DateFormatter()
        logDf.locale = Locale(identifier: "en_US_POSIX")
        logDf.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        let shortDf = DateFormatter()
        shortDf.dateFormat = "HH:mm"

        var mergedPoints: [BatteryLogPoint] = []
        for rawLine in pmsetLogOut.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.count >= 25 else { continue }
            let prefix = String(line.prefix(25))
            guard let date = logDf.date(from: prefix) else { continue }
            let ts = date.timeIntervalSince1970
            guard ts >= cutoff && ts <= now + 60 else { continue }
            guard let pctRange = line.range(of: "\\d+%", options: .regularExpression) else { continue }
            let numStr = String(line[pctRange]).replacingOccurrences(of: "%", with: "")
            guard let pct = Double(numStr), pct >= 0 && pct <= 100 else { continue }
            let onAc = line.contains("Using AC")
            let note = onAc ? "AC Power" : (line.contains("Wake") ? "Wake" : (line.contains("Sleep") ? "Sleep" : "Battery"))
            mergedPoints.append(BatteryLogPoint(
                timestamp: ts,
                timestampLabel: shortDf.string(from: date),
                percent: pct,
                isOnAC: onAc,
                note: note
            ))
        }

        for entry in storedEntries {
            if let ts = entry["ts"] as? TimeInterval,
               let pct = entry["pct"] as? Double {
                let onAc = (entry["ac"] as? Bool) ?? false
                let dt = Date(timeIntervalSince1970: ts)
                mergedPoints.append(BatteryLogPoint(
                    timestamp: ts,
                    timestampLabel: shortDf.string(from: dt),
                    percent: pct,
                    isOnAC: onAc,
                    note: onAc ? "AC Power" : "Battery"
                ))
            }
        }

        if let cur = currentPercent {
            let lastStoredTs = storedEntries.last?["ts"] as? TimeInterval ?? 0
            let lastStoredPct = storedEntries.last?["pct"] as? Double ?? -1
            if now - lastStoredTs >= 180 || abs(Double(cur) - lastStoredPct) >= 1.0 {
                storedEntries.append(["ts": now, "pct": Double(cur), "ac": isOnAC])
                if storedEntries.count > 240 {
                    storedEntries = Array(storedEntries.suffix(240))
                }
                if let outData = try? JSONSerialization.data(withJSONObject: storedEntries) {
                    try? outData.write(to: URL(fileURLWithPath: historyPath))
                }
            }
            mergedPoints.append(BatteryLogPoint(
                timestamp: now,
                timestampLabel: shortDf.string(from: Date(timeIntervalSince1970: now)),
                percent: Double(cur),
                isOnAC: isOnAC,
                note: isOnAC ? "AC Now" : "Battery Now"
            ))
        }

        mergedPoints.sort { $0.timestamp < $1.timestamp }
        // Downsample chronologically so chart stays crisp (bucket ~45 min or keep up to 28 key points)
        var compact: [BatteryLogPoint] = []
        for pt in mergedPoints {
            if let prev = compact.last, abs(pt.timestamp - prev.timestamp) < 1200 && abs(pt.percent - prev.percent) < 1.0 && pt.isOnAC == prev.isOnAC {
                compact[compact.count - 1] = pt
            } else {
                compact.append(pt)
            }
        }
        if compact.count > 28 {
            compact = Array(compact.suffix(28))
        }
        return compact
    }

    func loadPowerStatus() {
        guard !isLoadingPower else { return }
        isLoadingPower = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let customOut = self.runShell("/usr/bin/pmset -g custom 2>/dev/null || true").stdout
            var batteryLines: [String] = []
            var acLines: [String] = []
            var section = ""
            for rawLine in customOut.components(separatedBy: .newlines) {
                let t = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.hasPrefix("Battery Power:") {
                    section = "batt"
                    continue
                } else if t.hasPrefix("AC Power:") {
                    section = "ac"
                    continue
                } else if t.hasSuffix(":") && !t.contains(" ") {
                    section = ""
                    continue
                }
                if section == "batt" { batteryLines.append(rawLine) }
                else if section == "ac" { acLines.append(rawLine) }
            }
            let battProfile = self.parsePmsetProfileLines(batteryLines)
            let acProfile = self.parsePmsetProfileLines(acLines)

            let battOut = self.runShell("/usr/bin/pmset -g batt 2>/dev/null || true").stdout
            let onBatteryNow = battOut.contains("Battery Power")
            var hasBattery = battOut.contains("InternalBattery")
            var livePercent: Int? = nil
            var isCharging = false
            var isFullyCharged = false
            var timeRemaining = "Calculating..."

            if let pctRange = battOut.range(of: "\\d+%", options: .regularExpression) {
                livePercent = Int(String(battOut[pctRange]).replacingOccurrences(of: "%", with: ""))
            }
            let lowerBatt = battOut.lowercased()
            if lowerBatt.contains("; charging;") || lowerBatt.contains("charging;") {
                isCharging = true
            }
            if lowerBatt.contains("charged;") || lowerBatt.contains("finishing charge") {
                isFullyCharged = lowerBatt.contains("charged;")
            }
            if let remRange = battOut.range(of: "\\d+:\\d+\\s+remaining", options: .regularExpression) {
                timeRemaining = String(battOut[remRange])
            } else if isFullyCharged {
                timeRemaining = "Fully Charged"
            } else if !onBatteryNow && hasBattery {
                timeRemaining = isCharging ? "Charging" : "On AC Power"
            } else if !hasBattery {
                timeRemaining = "AC Power"
            }

            var condition = "N/A"
            var maxCapPct: Int? = nil
            var cycleCount: Int? = nil
            var fullMah: Int? = nil
            var designMah: Int? = nil
            var tempC: Double? = nil
            var adapterWatts: Int? = nil
            var adapterName = onBatteryNow ? "On Battery" : "Power Adapter"

            let spJson = self.runShell("/usr/sbin/system_profiler SPPowerDataType -json 2>/dev/null || true").stdout
            if let jsonData = spJson.data(using: .utf8),
               let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
               let itemsArr = root["SPPowerDataType"] as? [[String: Any]] {
                for block in itemsArr {
                    if let health = block["sppower_battery_health_info"] as? [String: Any] {
                        hasBattery = true
                        if let h = health["sppower_battery_health"] as? String {
                            condition = h
                        }
                        if let maxStr = health["sppower_battery_health_maximum_capacity"] as? String {
                            let digits = maxStr.filter { $0.isNumber }
                            if let v = Int(digits) { maxCapPct = v }
                        }
                        if let cyc = health["sppower_battery_cycle_count"] as? Int {
                            cycleCount = cyc
                        }
                    }
                    if let charge = block["sppower_battery_charge_info"] as? [String: Any] {
                        hasBattery = true
                        if livePercent == nil, let soc = charge["sppower_battery_state_of_charge"] as? Int {
                            livePercent = soc
                        }
                        if let ch = charge["sppower_battery_is_charging"] as? String {
                            isCharging = (ch.uppercased() == "TRUE")
                        }
                        if let fc = charge["sppower_battery_fully_charged"] as? String {
                            isFullyCharged = (fc.uppercased() == "TRUE")
                        }
                    }
                    if let acInfo = block["sppower_ac_charger_information"] as? [String: Any] {
                        if let wStr = acInfo["sppower_ac_charger_watts"] as? String,
                           let wInt = Int(wStr.filter { $0.isNumber }) {
                            adapterWatts = wInt
                        } else if let wInt = acInfo["sppower_ac_charger_watts"] as? Int {
                            adapterWatts = wInt
                        }
                        if let nm = acInfo["sppower_ac_charger_name"] as? String, !nm.isEmpty {
                            adapterName = nm
                        }
                    }
                }
            }

            if hasBattery {
                let ioregOut = self.runShell("/usr/sbin/ioreg -rw0 -c AppleSmartBattery 2>/dev/null | grep -E '\"CycleCount\"|\"DesignCapacity\"|\"AppleRawMaxCapacity\"|\"NominalChargeCapacity\"|\"Temperature\"|\"Watts\"' || true").stdout
                for rawLine in ioregOut.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespaces)
                    if line.contains("\"CycleCount\"") && cycleCount == nil,
                       let eq = line.split(separator: "=").last,
                       let val = Int(eq.trimmingCharacters(in: .whitespaces)) {
                        cycleCount = val
                    } else if line.contains("\"DesignCapacity\"") && designMah == nil,
                              let eq = line.split(separator: "=").last,
                              let val = Int(eq.trimmingCharacters(in: .whitespaces)), val > 500 {
                        designMah = val
                    } else if (line.contains("\"AppleRawMaxCapacity\"") || line.contains("\"NominalChargeCapacity\"")) && fullMah == nil,
                              let eq = line.split(separator: "=").last,
                              let val = Int(eq.trimmingCharacters(in: .whitespaces)), val > 500 {
                        fullMah = val
                    } else if line.contains("\"Temperature\"") && tempC == nil,
                              let eq = line.split(separator: "=").last,
                              let rawTemp = Double(eq.trimmingCharacters(in: .whitespaces)) {
                        let cand1 = (rawTemp / 100.0) - 273.15
                        let cand2 = (rawTemp / 10.0) - 273.15
                        if cand1 >= 5.0 && cand1 <= 85.0 { tempC = cand1 }
                        else if cand2 >= 5.0 && cand2 <= 85.0 { tempC = cand2 }
                    }
                }
                if maxCapPct == nil, let f = fullMah, let d = designMah, d > 0 {
                    maxCapPct = min(100, Int(round((Double(f) / Double(d)) * 100.0)))
                }
            }

            let pmLogOut = hasBattery
                ? self.runShell("/usr/bin/pmset -g log 2>/dev/null | grep -E 'Charge:|Using (AC|Batt)|Wake from|Entering Sleep' | tail -n 160 || true").stdout
                : ""
            let history = hasBattery
                ? self.recordAndLoadBatteryHistory(currentPercent: livePercent, isOnAC: !onBatteryNow, pmsetLogOut: pmLogOut)
                : []

            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss"
            let report = MacPowerStatusReport(
                hasBattery: hasBattery,
                batteryPercent: livePercent,
                isCharging: isCharging,
                isFullyCharged: isFullyCharged,
                externalConnected: !onBatteryNow,
                condition: condition,
                maxCapacityPercent: maxCapPct,
                cycleCount: cycleCount,
                fullChargeMah: fullMah,
                designCapacityMah: designMah,
                temperatureC: tempC,
                adapterWatts: adapterWatts,
                adapterName: adapterName,
                timeRemainingLabel: timeRemaining,
                batteryProfile: battProfile,
                acProfile: acProfile,
                historyPoints: history,
                collectedAt: df.string(from: Date())
            )
            DispatchQueue.main.async {
                let keepDraft = self.hasPendingPowerChanges
                self.powerReport = report
                if !keepDraft {
                    self.draftBatteryProfile = battProfile
                    self.draftAcProfile = acProfile
                }
                self.isOnBatteryPower = onBatteryNow
                self.liveBatteryPercent = livePercent
                self.isLoadingPower = false
            }
        }
    }

    private func pmsetArgs(from draft: PmsetProfileSettings, original: PmsetProfileSettings, isBattery: Bool) -> [String] {
        var args: [String] = []
        if draft.supportsPowerMode && draft.powerModeValue != original.powerModeValue {
            args.append("powermode \(draft.powerModeValue)")
        } else if draft.supportsLowPowerMode && draft.lowPowerMode != original.lowPowerMode {
            args.append("lowpowermode \(draft.lowPowerMode ? 1 : 0)")
        }
        if draft.displaySleep != original.displaySleep {
            args.append("displaysleep \(draft.displaySleep)")
        }
        if draft.systemSleep != original.systemSleep {
            args.append("sleep \(draft.systemSleep)")
        }
        if draft.diskSleep != original.diskSleep {
            args.append("disksleep \(draft.diskSleep)")
        }
        if draft.wakeForNetwork != original.wakeForNetwork {
            args.append("womp \(draft.wakeForNetwork ? 1 : 0)")
        }
        if draft.supportsPowerNap && draft.powerNap != original.powerNap {
            args.append("powernap \(draft.powerNap ? 1 : 0)")
        }
        if isBattery && draft.supportsLessBright && draft.dimDisplayOnBattery != original.dimDisplayOnBattery {
            args.append("lessbright \(draft.dimDisplayOnBattery ? 1 : 0)")
        }
        if draft.supportsGpuSwitch && draft.gpuSwitch != original.gpuSwitch {
            args.append("gpuswitch \(draft.gpuSwitch)")
        }
        return args
    }

    func applyPowerChanges() {
        guard !isApplyingPower, let report = powerReport else { return }
        var cmds: [String] = []
        if report.hasBattery {
            let bArgs = pmsetArgs(from: draftBatteryProfile, original: report.batteryProfile, isBattery: true)
            if !bArgs.isEmpty {
                cmds.append("/usr/bin/pmset -b " + bArgs.joined(separator: " "))
            }
        }
        let cArgs = pmsetArgs(from: draftAcProfile, original: report.acProfile, isBattery: false)
        if !cArgs.isEmpty {
            cmds.append("/usr/bin/pmset -c " + cArgs.joined(separator: " "))
        }
        guard !cmds.isEmpty else {
            powerStatusNote = "No pending power setting changes."
            return
        }

        isApplyingPower = true
        powerStatusNote = "Applying macOS power settings..."
        let combinedCmd = cmds.joined(separator: " && ")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let escaped = combinedCmd
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let res = self.runShell("/usr/bin/osascript -e " + self.shellEscape("do shell script \"\(escaped)\" with administrator privileges"))
            DispatchQueue.main.async {
                self.isApplyingPower = false
                if res.status == 0 {
                    self.powerStatusNote = "Applied power & sleep settings cleanly."
                    self.statusMessage = "Updated Mac power & battery configuration."
                    self.logOutput += "\n$ \(combinedCmd)\nPower settings updated cleanly.\n"
                    // Sync draft with freshly applied values before reloading
                    self.powerReport = MacPowerStatusReport(
                        hasBattery: report.hasBattery,
                        batteryPercent: report.batteryPercent,
                        isCharging: report.isCharging,
                        isFullyCharged: report.isFullyCharged,
                        externalConnected: report.externalConnected,
                        condition: report.condition,
                        maxCapacityPercent: report.maxCapacityPercent,
                        cycleCount: report.cycleCount,
                        fullChargeMah: report.fullChargeMah,
                        designCapacityMah: report.designCapacityMah,
                        temperatureC: report.temperatureC,
                        adapterWatts: report.adapterWatts,
                        adapterName: report.adapterName,
                        timeRemainingLabel: report.timeRemainingLabel,
                        batteryProfile: self.draftBatteryProfile,
                        acProfile: self.draftAcProfile,
                        historyPoints: report.historyPoints,
                        collectedAt: report.collectedAt
                    )
                    self.loadPowerStatus()
                } else {
                    let msg = res.stderr.isEmpty ? "Admin authorization cancelled or pmset rejected change." : res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.powerStatusNote = msg
                    self.statusMessage = "Power update cancelled or failed."
                }
            }
        }
    }

    // MARK: - Startup Apps (Login Items + User RunAtLoad LaunchAgents)
    private func loadDisabledLoginItemsCache() -> [[String: String]] {
        (UserDefaults.standard.array(forKey: disabledLoginItemsKey) as? [[String: String]]) ?? []
    }

    private func saveDisabledLoginItemsCache(_ entries: [[String: String]]) {
        UserDefaults.standard.set(entries, forKey: disabledLoginItemsKey)
    }

    func loadStartupApps() {
        guard !isLoadingStartupApps else { return }
        isLoadingStartupApps = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            var result: [StartupAppItem] = []
            var automationNote: String? = nil

            // 1) Classic user Login Items via System Events
            let scriptLines = [
                "tell application \"System Events\"",
                "set outList to {}",
                "repeat with li in every login item",
                "set itemName to \"\"",
                "set itemPath to \"\"",
                "try",
                "set itemName to (name of li) as text",
                "end try",
                "try",
                "set itemPath to (path of li) as text",
                "end try",
                "set end of outList to (itemName & tab & itemPath)",
                "end repeat",
                "set AppleScript's text item delimiters to linefeed",
                "return outList as text",
                "end tell"
            ]
            let osaCmd = "/usr/bin/osascript " + scriptLines.map { "-e " + self.shellEscape($0) }.joined(separator: " ") + " 2>&1"
            let liRes = self.runShell(osaCmd)
            var activeLoginNames: Set<String> = []
            if liRes.status == 0 {
                for rawLine in liRes.stdout.components(separatedBy: .newlines) {
                    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { continue }
                    let parts = trimmed.components(separatedBy: "\t")
                    let rawName = (parts.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let rawPath = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    if rawName.isEmpty { continue }
                    activeLoginNames.insert(rawName.lowercased())

                    let appPath = (!rawPath.isEmpty && fm.fileExists(atPath: rawPath)) ? rawPath : nil
                    let shortPath = rawPath.isEmpty ? "macOS Login Item" : rawPath.replacingOccurrences(of: NSHomeDirectory(), with: "~")
                    result.append(StartupAppItem(
                        id: "login:\(rawName.lowercased())",
                        name: rawName,
                        subtitle: "Login Item · \(shortPath)",
                        kindLabel: "Login Item",
                        appIconPath: appPath,
                        isLoginItem: true,
                        loginAppPath: rawPath.isEmpty ? nil : rawPath,
                        plistPath: nil,
                        agentLabel: nil,
                        isEnabled: true
                    ))
                }
            } else if liRes.stdout.contains("-1743") || liRes.stdout.lowercased().contains("not authorized") {
                automationNote = "Allow Xguard under Privacy & Security → Automation to manage Login Items, or use Startup Settings…."
            }

            // Merge previously toggled-off Login Items so they stay toggleable back ON
            let cachedDisabled = self.loadDisabledLoginItemsCache()
            let remainingCache = cachedDisabled.filter { entry in
                let name = (entry["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return !name.isEmpty && !activeLoginNames.contains(name.lowercased())
            }
            if remainingCache.count != cachedDisabled.count {
                self.saveDisabledLoginItemsCache(remainingCache)
            }
            for entry in remainingCache {
                let name = entry["name"] ?? ""
                let path = entry["path"] ?? ""
                let appPath = (!path.isEmpty && fm.fileExists(atPath: path)) ? path : nil
                let shortPath = path.isEmpty ? "Disabled Login Item" : path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
                result.append(StartupAppItem(
                    id: "login:\(name.lowercased())",
                    name: name,
                    subtitle: "Login Item · \(shortPath)",
                    kindLabel: "Login Item",
                    appIconPath: appPath,
                    isLoginItem: true,
                    loginAppPath: path.isEmpty ? nil : path,
                    plistPath: nil,
                    agentLabel: nil,
                    isEnabled: false
                ))
            }

            // 2) User LaunchAgents marked RunAtLoad (~/Library/LaunchAgents — 0 admin prompts)
            let userAgentsDir = self.homePath("Library/LaunchAgents")
            let listRes = self.runShell("/bin/launchctl list 2>/dev/null || true")
            var activeLabels: Set<String> = []
            for line in listRes.stdout.components(separatedBy: .newlines) {
                let cols = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
                if let last = cols.last { activeLabels.insert(String(last)) }
            }
            let disabledGuiOut = self.runShell("/bin/launchctl print-disabled gui/\(getuid()) 2>/dev/null || true").stdout

            if fm.fileExists(atPath: userAgentsDir),
               let files = try? fm.contentsOfDirectory(atPath: userAgentsDir) {
                for f in files where f.hasSuffix(".plist") {
                    let fullPath = userAgentsDir + "/" + f
                    guard let dict = self.readRawPlistDict(atPath: fullPath) else { continue }
                    let label = (dict["Label"] as? String) ?? String(f.dropLast(6))
                    if label.hasPrefix("com.apple.") || label == "com.sequoia.depguard" { continue }
                    let runAtLoad = (dict["RunAtLoad"] as? Bool) ?? false
                    if !runAtLoad { continue }

                    var progPath = dict["Program"] as? String
                    if (progPath == nil || progPath!.isEmpty), let args = dict["ProgramArguments"] as? [String], let first = args.first {
                        progPath = first
                    }
                    var appBundlePath: String? = nil
                    var displayName = label
                    if let p = progPath, !p.isEmpty {
                        if let appIdx = p.range(of: ".app/") {
                            let bundleStr = String(String(p[..<appIdx.upperBound]).dropLast())
                            if fm.fileExists(atPath: bundleStr) {
                                appBundlePath = bundleStr
                                displayName = URL(fileURLWithPath: bundleStr).deletingPathExtension().lastPathComponent
                            }
                        } else if p.hasSuffix(".app"), fm.fileExists(atPath: p) {
                            appBundlePath = p
                            displayName = URL(fileURLWithPath: p).deletingPathExtension().lastPathComponent
                        } else {
                            displayName = URL(fileURLWithPath: p).lastPathComponent
                        }
                    }

                    let plistDisabled = (dict["Disabled"] as? Bool) ?? false
                    let printDisabled = disabledGuiOut.contains("\"\(label)\" => disabled") || disabledGuiOut.contains("\"\(label)\" => true")
                    let isEnabled = activeLabels.contains(label) || (!plistDisabled && !printDisabled)

                    result.append(StartupAppItem(
                        id: "agent:\(fullPath)",
                        name: displayName,
                        subtitle: "User Agent · \(label)",
                        kindLabel: "Agent",
                        appIconPath: appBundlePath,
                        isLoginItem: false,
                        loginAppPath: nil,
                        plistPath: fullPath,
                        agentLabel: label,
                        isEnabled: isEnabled
                    ))
                }
            }

            result.sort { a, b in
                if a.isLoginItem != b.isLoginItem { return a.isLoginItem && !b.isLoginItem }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }

            DispatchQueue.main.async {
                self.startupApps = result
                self.isLoadingStartupApps = false
                if let note = automationNote {
                    self.startupStatusNote = note
                } else {
                    let activeCount = result.filter { $0.isEnabled }.count
                    self.startupStatusNote = result.isEmpty
                        ? "No user Login Items or RunAtLoad agents found."
                        : "\(activeCount) active startup item(s) of \(result.count) listed."
                }
            }
        }
    }

    func toggleStartupApp(_ item: StartupAppItem, enabled: Bool) {
        guard activeStartupId == nil, enabled != item.isEnabled else { return }
        activeStartupId = item.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var note = ""
            if item.isLoginItem {
                if !enabled {
                    let safeName = item.name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                    let asLine = "tell application \"System Events\" to delete every login item whose name is \"\(safeName)\""
                    let res = self.runShell("/usr/bin/osascript -e " + self.shellEscape(asLine) + " 2>&1")
                    if res.status == 0 {
                        var cache = self.loadDisabledLoginItemsCache()
                        cache.removeAll { ($0["name"] ?? "").lowercased() == item.name.lowercased() }
                        cache.append(["name": item.name, "path": item.loginAppPath ?? ""])
                        self.saveDisabledLoginItemsCache(cache)
                        note = "Disabled \(item.name) at login."
                    } else {
                        note = "Could not disable \(item.name) (check Automation permissions)."
                    }
                } else {
                    let candidatePath = item.loginAppPath ?? "/Applications/\(item.name).app"
                    if !candidatePath.isEmpty, FileManager.default.fileExists(atPath: candidatePath) {
                        let safePath = candidatePath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                        let asLine = "tell application \"System Events\" to make login item at end with properties {path:\"\(safePath)\", hidden:false}"
                        let res = self.runShell("/usr/bin/osascript -e " + self.shellEscape(asLine) + " 2>&1")
                        if res.status == 0 {
                            var cache = self.loadDisabledLoginItemsCache()
                            cache.removeAll { ($0["name"] ?? "").lowercased() == item.name.lowercased() }
                            self.saveDisabledLoginItemsCache(cache)
                            note = "Re-enabled \(item.name) at login."
                        } else {
                            note = "Could not enable \(item.name)."
                        }
                    } else {
                        note = "App path missing for \(item.name) — add it in Startup Settings…."
                    }
                }
            } else if let plistPath = item.plistPath, let label = item.agentLabel {
                let uid = getuid()
                let cmd = enabled
                    ? "/bin/launchctl enable gui/\(uid)/" + self.shellEscape(label) + " ; /bin/launchctl bootstrap gui/\(uid) " + self.shellEscape(plistPath) + " 2>/dev/null || true"
                    : "/bin/launchctl disable gui/\(uid)/" + self.shellEscape(label) + " ; /bin/launchctl bootout gui/\(uid) " + self.shellEscape(plistPath) + " 2>/dev/null || true"
                let res = self.runShell(cmd)
                note = res.status == 0
                    ? "\(enabled ? "Enabled" : "Disabled") startup agent \(item.name)."
                    : "Could not change startup agent \(item.name)."
            }

            DispatchQueue.main.async {
                self.activeStartupId = nil
                if !note.isEmpty { self.startupStatusNote = note }
                self.loadStartupApps()
            }
        }
    }

    // MARK: - Dry-Run Preview (Stable Releases Only) & Golden Setup Profile
    private func fetchHeadContentLength(urlString: String) -> Int64 {
        guard let url = URL(string: urlString), url.scheme == "https" else { return 0 }
        let sem = DispatchSemaphore(value: 0)
        var size: Int64 = 0
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 2.5
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.5
        cfg.timeoutIntervalForResource = 3.0
        let session = URLSession(configuration: cfg)
        session.dataTask(with: req) { _, resp, _ in
            if let http = resp as? HTTPURLResponse, http.expectedContentLength > 0 {
                size = http.expectedContentLength
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2.8)
        session.invalidateAndCancel()
        return size
    }

    func previewDryRunUpdates() {
        guard !isPreparingDryRun && !isUpdating else { return }
        let targets = items.filter { canAutoUpdate($0) }
        guard !targets.isEmpty else {
            statusMessage = "No eligible stable updates ready to preview."
            return
        }
        isPreparingDryRun = true
        statusMessage = "Preparing Dry-Run preview for \(targets.count) stable update(s)..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            let fmt = ByteCountFormatter()
            fmt.allowedUnits = [.useMB, .useGB, .useKB]
            fmt.countStyle = .file

            var planned: [DryRunUpdateItem] = []
            var totalBytes: Int64 = 0

            for item in targets {
                var sourceTarget = ""
                var actionSummary = ""
                var teamPinNote = "CLI / Store Signed"
                var teamMismatch = false
                var bytes: Int64 = 0
                var sizeLabel = "CLI / Store"

                if (item.manager == "Sparkle Appcast" || item.manager == "Sparkle + Vendor Cask" || item.manager == "Vendor Website"),
                   let dl = item.downloadUrl, let path = item.appPath {
                    sourceTarget = dl
                    bytes = self.fetchHeadContentLength(urlString: dl)
                    if bytes > 0 {
                        totalBytes += bytes
                        sizeLabel = fmt.string(fromByteCount: bytes)
                    } else {
                        sizeLabel = "Size unknown"
                    }
                    let writable = fm.isWritableFile(atPath: path)
                    actionSummary = writable
                        ? "Download HTTPS · Backup old app · Atomic swap (0 prompts)"
                        : "Download HTTPS · Backup old app · Batch install (1x Admin prompt)"

                    let info = self.readRawPlistDict(atPath: path + "/Contents/Info.plist")
                    let bundleId = (info?["CFBundleIdentifier"] as? String) ?? ""
                    let diskTeam = self.teamIdentifier(at: path)
                    let pinned = !bundleId.isEmpty ? self.pinnedTeamId(for: bundleId) : nil
                    if let p = pinned {
                        if !diskTeam.isEmpty && diskTeam != "not set" && diskTeam != p {
                            teamMismatch = true
                            teamPinNote = "PIN MISMATCH (Pinned \(p) != Disk \(diskTeam))"
                        } else {
                            teamPinNote = "Team ID Pinned: \(p) ✓"
                        }
                    } else if !diskTeam.isEmpty && diskTeam != "not set" {
                        teamPinNote = "Will verify & pin Team ID \(diskTeam)"
                    } else {
                        teamPinNote = "Ad-hoc / Apple codesign verify on download"
                    }
                } else if item.manager == "Mac App Store", let masId = item.masId {
                    sourceTarget = "mas upgrade \(masId)"
                    actionSummary = "Mac App Store signed binary update"
                    teamPinNote = "Mac App Store notarized"
                } else if item.manager == "Homebrew Cask" {
                    sourceTarget = "brew upgrade --cask " + self.shellEscape(item.name)
                    actionSummary = "Homebrew Cask formula upgrade"
                    teamPinNote = "Homebrew SHA-256 + Caskroom verification"
                } else {
                    sourceTarget = "brew upgrade " + self.shellEscape(item.name)
                    actionSummary = "Homebrew CLI bottle/formula upgrade"
                    teamPinNote = "Homebrew SHA-256 verification"
                }

                let shaLabel = (item.expectedSha256?.isEmpty == false)
                    ? item.expectedSha256!
                    : "Verified after staging via Apple codesign + Team ID check"

                planned.append(DryRunUpdateItem(
                    id: item.id,
                    item: item,
                    sourceTarget: sourceTarget,
                    actionSummary: actionSummary,
                    teamPinNote: teamPinNote,
                    teamMismatch: teamMismatch,
                    expectedSha256: shaLabel,
                    estimatedSizeLabel: sizeLabel,
                    estimatedBytes: bytes
                ))
            }

            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss"
            let report = DryRunPlanReport(
                createdAtLabel: df.string(from: Date()),
                travelModeNote: self.travelModePauseReason,
                autoPruneNote: self.autoPruneBackups
                    ? "Auto-Keep 2 backups per app enabled"
                    : "All previous backups retained until manually cleaned",
                totalBytes: totalBytes,
                items: planned
            )

            DispatchQueue.main.async {
                self.isPreparingDryRun = false
                self.dryRunPlan = report
                self.statusMessage = "Dry-Run ready: \(planned.count) stable update(s) previewed (0 bytes downloaded)."
            }
        }
    }

    func copyDryRunPlanToClipboard(_ plan: DryRunPlanReport) {
        let fmt = ByteCountFormatter()
        fmt.allowedUnits = [.useMB, .useGB, .useKB]
        fmt.countStyle = .file
        var lines: [String] = [
            "Xguard Dry-Run Update Plan (Stable Releases Only) — \(plan.createdAtLabel)",
            "Retention: \(plan.autoPruneNote)"
        ]
        if let tm = plan.travelModeNote {
            lines.append("Travel Mode / Quiet Hours: PAUSED (\(tm))")
        }
        if plan.totalBytes > 0 {
            lines.append("Known HTTPS Download Total: ~\(fmt.string(fromByteCount: plan.totalBytes))")
        }
        lines.append("")
        for entry in plan.items {
            lines.append("• \(entry.item.name) (\(entry.item.installedVersion) -> \(entry.item.latestVersion)) [\(entry.estimatedSizeLabel)]")
            lines.append("  Action: \(entry.actionSummary)")
            lines.append("  Source: \(entry.sourceTarget)")
            lines.append("  Security: \(entry.teamPinNote) | SHA-256: \(entry.expectedSha256)")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        statusMessage = "Copied Dry-Run plan for \(plan.items.count) update(s) to clipboard."
    }

    func exportGoldenProfile() {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let dateTag = df.string(from: Date())
        let isoNow = ISO8601DateFormatter().string(from: Date())
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Xguard-Golden-Profile-\(dateTag).json"
        panel.title = "Export Xguard Golden Setup Profile (~2 KB)"
        guard panel.runModal() == .OK, let destUrl = panel.url else { return }

        let payload: [String: Any] = [
            "schema": "xguard.golden-profile.v1",
            "exportedAt": isoNow,
            "xguardVersion": appVer,
            "osVersion": currentOSVersion,
            "settings": [
                "nightMode": isNightMode,
                "compactHeader": isCompactHeader,
                "appSortMode": appSortMode.rawValue,
                "sortOutdatedFirst": appSortMode == .outdatedFirst,
                "autoPruneBackups": autoPruneBackups,
                "pauseOnBatteryOrHotspot": pauseOnBatteryOrHotspot,
                "quietHoursEnabled": quietHoursEnabled,
                "quietStartHour": quietStartHour,
                "quietEndHour": quietEndHour,
                "selfUpdateRepo": currentSelfUpdateRepo()
            ],
            "pinnedApps": Array(loadPinnedSet()).sorted(),
            "pinnedTeamIds": loadPinnedTeamIds(),
            "managedInventory": items.map { [
                "name": $0.name,
                "manager": $0.manager,
                "masId": $0.masId ?? "",
                "path": $0.appPath ?? ""
            ] }
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            profileStatusNote = "Failed to encode Golden Setup Profile JSON."
            return
        }
        do {
            try data.write(to: destUrl)
            let kbStr = String(format: "%.1f KB", Double(data.count) / 1024.0)
            profileStatusNote = "Exported \(destUrl.lastPathComponent) (\(kbStr)) with \(loadPinnedSet().count) pinned app(s) & \(loadPinnedTeamIds().count) Team ID pin(s)."
            statusMessage = "Exported Golden Setup Profile (\(kbStr))."
        } catch {
            profileStatusNote = "Profile export failed: \(error.localizedDescription)"
            statusMessage = "Profile export failed."
        }
    }

    func importGoldenProfile() {
        let panel = NSOpenPanel()
        panel.title = "Import & Restore Xguard Golden Setup Profile"
        panel.prompt = "Restore Profile"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let srcUrl = panel.url else { return }

        guard let data = try? Data(contentsOf: srcUrl),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["schema"] as? String) == "xguard.golden-profile.v1" || root["settings"] != nil else {
            let errAlert = NSAlert()
            errAlert.alertStyle = .warning
            errAlert.messageText = "Invalid Golden Setup Profile"
            errAlert.informativeText = "Please choose a valid Xguard-Golden-Profile-*.json file exported from Xguard."
            errAlert.runModal()
            return
        }

        let settings = root["settings"] as? [String: Any] ?? [:]
        let importedPins = (root["pinnedApps"] as? [String]) ?? []
        let importedTeams = (root["pinnedTeamIds"] as? [String: String]) ?? [:]
        let invCount = (root["managedInventory"] as? [[String: Any]])?.count ?? 0

        let confirm = NSAlert()
        confirm.alertStyle = .informational
        confirm.messageText = "Restore Golden Setup Profile?"
        confirm.informativeText = "Restores settings from \(srcUrl.lastPathComponent):\n• Pinned Apps: \(importedPins.count)\n• Verified Apple Team ID Pins: \(importedTeams.count)\n• Travel Mode, Quiet Hours, Auto-Keep 2 & UI preferences\n• Catalog reference count: \(invCount) item(s)\n\nYour currently installed apps are untouched."
        confirm.addButton(withTitle: "Restore Settings")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        if let night = settings["nightMode"] as? Bool, night != isNightMode {
            toggleNightMode()
        }
        if let compact = settings["compactHeader"] as? Bool, compact != isCompactHeader {
            toggleCompactHeader()
        }
        if let modeRaw = settings["appSortMode"] as? String, let mode = AppSortMode(rawValue: modeRaw) {
            setAppSortMode(mode)
        } else if let outdatedFirst = settings["sortOutdatedFirst"] as? Bool {
            setAppSortMode(outdatedFirst ? .outdatedFirst : .alphabetical)
        }
        if let prune = settings["autoPruneBackups"] as? Bool {
            autoPruneBackups = prune
            UserDefaults.standard.set(prune, forKey: autoPruneBackupsStorageKey)
        }
        if let qStart = settings["quietStartHour"] as? Int, qStart >= 0 && qStart <= 23 {
            quietStartHour = qStart
            UserDefaults.standard.set(qStart, forKey: quietStartHourStorageKey)
        }
        if let qEnd = settings["quietEndHour"] as? Int, qEnd >= 0 && qEnd <= 23 {
            quietEndHour = qEnd
            UserDefaults.standard.set(qEnd, forKey: quietEndHourStorageKey)
        }
        if let pBatt = settings["pauseOnBatteryOrHotspot"] as? Bool {
            setPauseOnBatteryOrHotspot(pBatt)
        }
        if let qEnabled = settings["quietHoursEnabled"] as? Bool {
            setQuietHoursEnabled(qEnabled)
        }
        if let repo = settings["selfUpdateRepo"] as? String, !repo.isEmpty {
            setSelfUpdateRepo(repo)
        }

        let normalizedPins = Set(importedPins.map { $0.lowercased() }.filter { !$0.isEmpty })
        UserDefaults.standard.set(Array(normalizedPins), forKey: pinnedStorageKey)
        items = items.map { entry in
            let nowPinned = normalizedPins.contains(entry.name.lowercased())
            guard nowPinned != entry.isPinned else { return entry }
            return DepItem(
                id: entry.id,
                name: entry.name,
                manager: entry.manager,
                installedVersion: entry.installedVersion,
                installedBuild: entry.installedBuild,
                latestVersion: entry.latestVersion,
                latestBuild: entry.latestBuild,
                isOutdated: entry.isOutdated,
                isPinned: nowPinned,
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

        var mergedTeams = loadPinnedTeamIds()
        for (bundleId, teamId) in importedTeams where !bundleId.isEmpty && !teamId.isEmpty && teamId != "not set" {
            if mergedTeams[bundleId] == nil {
                mergedTeams[bundleId] = teamId
            }
        }
        UserDefaults.standard.set(mergedTeams, forKey: pinnedTeamsStorageKey)

        profileStatusNote = "Restored Golden Setup Profile (\(normalizedPins.count) pinned app(s), \(importedTeams.count) Team ID pin(s) merged)."
        statusMessage = "Restored Golden Setup Profile from \(srcUrl.lastPathComponent)."
    }

    func checkSelfUpdatesAndSecurity() {
        guard !isCheckingSelfUpdate else { return }
        isCheckingSelfUpdate = true
        statusMessage = "Checking Xguard security, JSON sources & CVE feeds..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var report: [String] = []
            var rows: [SelfUpdateAuditRow] = []
            let currentAppVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

            // 1. Self bundle signature integrity
            let selfVerify = self.runShell("codesign --verify --deep --strict " + self.shellEscape(Bundle.main.bundlePath))
            let selfSignedOk = selfVerify.status == 0
            let signMsg = selfSignedOk ? "Verified (native Swift Universal binary, no Node/Electron runtime)" : "WARNING — bundle signature check failed"
            report.append("• App Integrity (codesign): " + signMsg)
            rows.append(SelfUpdateAuditRow(label: "App Integrity (codesign)", detail: signMsg, isWarning: !selfSignedOk))

            // 2. Force-refresh JSON vendor catalog
            self.cachedVendorCatalogAt = nil
            let refreshed = self.fetchVendorCatalog()
            let catalogMsg = "Refreshed (\(refreshed.stable.count) stable entries)"
            report.append("• Vendor JSON Catalog: " + catalogMsg)
            rows.append(SelfUpdateAuditRow(label: "Vendor JSON Catalog", detail: catalogMsg, isWarning: refreshed.stable.isEmpty))

            // 3. Check macOS Sequoia security baseline via Apple GDMF feed
            var sequoiaNote = "macOS \(self.currentOSVersion) (could not reach Apple PMV feed)"
            var sequoiaWarn = false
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
                        sequoiaWarn = true
                    } else {
                        sequoiaNote = "macOS \(self.currentOSVersion) (matches latest Apple \(latestMacOS))"
                    }
                }
            }
            report.append("• OS Security Baseline: " + sequoiaNote)
            rows.append(SelfUpdateAuditRow(label: "OS Security Baseline", detail: sequoiaNote, isWarning: sequoiaWarn))

            // 4. Local Node.js & npm CVE audit via nodejs.org + OSV.dev
            let nodeRes = self.runShell("command -v node >/dev/null 2>&1 && node -v || true")
            let nodeVerRaw = nodeRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !nodeVerRaw.isEmpty {
                let cleanNode = nodeVerRaw.hasPrefix("v") ? String(nodeVerRaw.dropFirst()) : nodeVerRaw
                let majorPrefix = cleanNode.split(separator: ".").first.map { "v\($0)." } ?? ""
                let nodeIdx = self.fetchJSONSync(urlString: "https://nodejs.org/dist/index.json", timeout: 8)
                var nodeStatus = "Node.js \(nodeVerRaw) installed"
                var nodeWarn = false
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
                            nodeWarn = true
                        } else if DepItemCompare.compare(cleanLat, cleanNode) > 0 {
                            nodeStatus = "Node.js \(nodeVerRaw) -> update \(latestInBranch) available"
                        } else {
                            nodeStatus = "Node.js \(nodeVerRaw) (up to date for branch)"
                        }
                    }
                }
                report.append("• Runtime CVE Check: " + nodeStatus)
                rows.append(SelfUpdateAuditRow(label: "Runtime CVE Check", detail: nodeStatus, isWarning: nodeWarn))
            } else {
                let noNode = "No local Node.js detected (Xguard is pure Swift)"
                report.append("• Runtime CVE Check: " + noNode)
                rows.append(SelfUpdateAuditRow(label: "Runtime CVE Check", detail: noNode, isWarning: false))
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
                            let okMsg = "0 CVEs across \(pkgNames.count) packages"
                            report.append("• npm Global OSV CVE Scan: " + okMsg)
                            rows.append(SelfUpdateAuditRow(label: "npm Global OSV CVE Scan", detail: okMsg, isWarning: false))
                        } else {
                            let warnMsg = "\(vulnHits.count) AFFECTED — " + vulnHits.prefix(5).joined(separator: ", ")
                            report.append("• npm Global OSV CVE Scan: " + warnMsg)
                            rows.append(SelfUpdateAuditRow(label: "npm Global OSV CVE Scan", detail: warnMsg, isWarning: true))
                        }
                    }
                }
            }

            // 5. Check Public GitHub Releases for Xguard.app binary update (zero token required)
            let repo = self.currentSelfUpdateRepo()
            let ghHeaders: [String: String] = [
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28"
            ]
            let gh = self.fetchJSONSync(urlString: "https://api.github.com/repos/\(repo)/releases/latest", headers: ghHeaders, timeout: 15)
            var foundReleaseVer: String? = nil
            var foundReleaseDownloadUrl: String? = nil
            var foundReleaseShaUrl: String? = nil
            var foundReleaseIsPkg = false
            var foundReleasePage: String = "https://github.com/\(repo)/releases"
            var ghStatusNote = ""
            var releaseCheckWarn = false

            if gh.status == 200, let data = gh.data,
               let rel = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tag = rel["tag_name"] as? String {
                let cleanTag = DepItemCompare.splitVersion(tag).core
                if let htmlUrl = rel["html_url"] as? String { foundReleasePage = htmlUrl }
                if let assets = rel["assets"] as? [[String: Any]] {
                    let pkgOrDmgOrZip =
                        assets.first(where: { ($0["name"] as? String ?? "").lowercased() == "xguard-universal.pkg" })
                        ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased().hasSuffix(".pkg") })
                        ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased() == "xguard-universal.dmg" })
                        ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased().hasSuffix(".dmg") })
                        ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased() == "xguard-universal-app.zip" })
                        ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased().hasSuffix(".zip") })
                    if let asset = pkgOrDmgOrZip {
                        let assetName = (asset["name"] as? String ?? "").lowercased()
                        foundReleaseIsPkg = assetName.hasSuffix(".pkg")
                        foundReleaseDownloadUrl = asset["browser_download_url"] as? String
                        let matchedShaName = assetName + ".sha256"
                        if let exactSha = assets.first(where: { ($0["name"] as? String ?? "").lowercased() == matchedShaName }) {
                            foundReleaseShaUrl = exactSha["browser_download_url"] as? String
                        }
                    }
                    if foundReleaseShaUrl == nil {
                        let fallbackSha =
                            assets.first(where: { ($0["name"] as? String ?? "").lowercased() == "xguard-universal.pkg.sha256" })
                            ?? assets.first(where: { ($0["name"] as? String ?? "").lowercased().hasSuffix(".sha256") })
                        foundReleaseShaUrl = fallbackSha?["browser_download_url"] as? String
                    }
                }
                let shaBadge = foundReleaseShaUrl != nil ? " (SHA-256 pinned)" : ""
                if DepItemCompare.compare(cleanTag, currentAppVer) > 0 {
                    foundReleaseVer = cleanTag
                    ghStatusNote = "v\(cleanTag) ready for 1-click update\(shaBadge) (installed v\(currentAppVer))"
                } else {
                    ghStatusNote = "v\(currentAppVer) is up to date (latest v\(cleanTag)\(shaBadge))"
                }
            } else if gh.status == 0 {
                releaseCheckWarn = true
                ghStatusNote = "Network check failed (\(gh.error ?? "no response"))"
            } else {
                ghStatusNote = "No public GitHub release published yet for \(repo) (checked releases/latest)"
            }
            report.append("• Xguard Release (\(repo)): " + ghStatusNote)
            rows.append(SelfUpdateAuditRow(label: "Xguard Release (\(repo))", detail: ghStatusNote, isWarning: releaseCheckWarn))

            let fullReport = report.joined(separator: "\n")
            let df = DateFormatter()
            df.timeStyle = .short
            let timeStr = df.string(from: Date())

            DispatchQueue.main.async {
                self.isCheckingSelfUpdate = false
                self.selfUpdateRows = rows
                self.selfUpdateCheckedAt = timeStr
                self.selfSignedOk = selfSignedOk
                self.pendingReleaseVer = foundReleaseVer
                self.pendingReleaseUrl = foundReleaseDownloadUrl
                self.pendingReleaseShaUrl = foundReleaseShaUrl
                self.pendingReleaseIsPkg = foundReleaseIsPkg
                self.pendingReleasePage = foundReleasePage
                self.logOutput += "\n[Xguard Self-Update & CVE Audit]\n" + fullReport + "\n"
                self.statusMessage = foundReleaseVer != nil
                    ? "Xguard v\(foundReleaseVer!) update available!"
                    : "Xguard security & JSON/CVE feeds refreshed."
                self.scanDependencies()
            }
        }
    }
}

enum SoftButtonTone {
    case lightBlue
    case lightGreen
    case lightOrange
    case neutralGrey
    case contrastGrey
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
        case (.contrastGrey, false):
            return (
                Color(red: 0.24, green: 0.26, blue: 0.30),
                Color(red: 0.16, green: 0.18, blue: 0.22),
                Color(red: 0.96, green: 0.97, blue: 0.99)
            )
        case (.contrastGrey, true):
            return (
                Color(red: 0.84, green: 0.86, blue: 0.90),
                Color(red: 0.93, green: 0.95, blue: 0.98),
                Color(red: 0.11, green: 0.12, blue: 0.15)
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
                .frame(minHeight: 16)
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

struct GradientRoundProgressBar: View {
    let progress: Double?
    let isNightMode: Bool
    var height: CGFloat = 7

    @State private var sweepPhase: CGFloat = -0.35

    private var trackColor: Color {
        isNightMode
            ? Color(red: 0.16, green: 0.31, blue: 0.52).opacity(0.65)
            : Color(red: 0.85, green: 0.93, blue: 1.00)
    }

    private var borderColor: Color {
        isNightMode
            ? Color(red: 0.28, green: 0.49, blue: 0.78).opacity(0.70)
            : Color(red: 0.64, green: 0.82, blue: 0.98).opacity(0.85)
    }

    private var gradientFill: LinearGradient {
        if isNightMode {
            return LinearGradient(
                colors: [
                    Color(red: 0.32, green: 0.64, blue: 0.98),
                    Color(red: 0.74, green: 0.89, blue: 1.00)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else {
            return LinearGradient(
                colors: [
                    Color(red: 0.26, green: 0.58, blue: 0.96),
                    Color(red: 0.08, green: 0.35, blue: 0.72)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(trackColor)
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(borderColor, lineWidth: 0.8)
                    )

                if let p = progress {
                    let clamped = min(1.0, max(0.05, p))
                    Capsule(style: .continuous)
                        .fill(gradientFill)
                        .frame(width: w * CGFloat(clamped))
                        .animation(.easeOut(duration: 0.28), value: clamped)
                } else {
                    let pillW = max(w * 0.38, 36)
                    Capsule(style: .continuous)
                        .fill(gradientFill)
                        .frame(width: pillW)
                        .offset(x: sweepPhase * (w - pillW * 0.4))
                        .onAppear {
                            sweepPhase = -0.25
                            withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                                sweepPhase = 0.88
                            }
                        }
                }
            }
            .clipShape(Capsule(style: .continuous))
        }
        .frame(height: height)
    }
}

struct CubeFaceModifier: ViewModifier {
    let angle: Double
    let anchor: UnitPoint
    let offsetX: CGFloat

    func body(content: Content) -> some View {
        content
            .rotation3DEffect(
                .degrees(angle),
                axis: (x: 0, y: 1, z: 0),
                anchor: anchor,
                anchorZ: 0,
                perspective: 0.42
            )
            .offset(x: offsetX)
    }
}

extension AnyTransition {
    static func cubeTurn(width: CGFloat, forward: Bool) -> AnyTransition {
        let safeW = max(width, 320)
        if forward {
            return .asymmetric(
                insertion: .modifier(
                    active: CubeFaceModifier(angle: 88, anchor: .leading, offsetX: safeW),
                    identity: CubeFaceModifier(angle: 0, anchor: .leading, offsetX: 0)
                ),
                removal: .modifier(
                    active: CubeFaceModifier(angle: -88, anchor: .trailing, offsetX: -safeW),
                    identity: CubeFaceModifier(angle: 0, anchor: .trailing, offsetX: 0)
                )
            )
        } else {
            return .asymmetric(
                insertion: .modifier(
                    active: CubeFaceModifier(angle: -88, anchor: .trailing, offsetX: -safeW),
                    identity: CubeFaceModifier(angle: 0, anchor: .trailing, offsetX: 0)
                ),
                removal: .modifier(
                    active: CubeFaceModifier(angle: 88, anchor: .leading, offsetX: safeW),
                    identity: CubeFaceModifier(angle: 0, anchor: .leading, offsetX: 0)
                )
            )
        }
    }
}

struct AppManagementSetupSheet: View {
    @ObservedObject var vm: UpdaterViewModel
    @State private var didOpenSettings = false

    private var sheetBg: Color {
        vm.isNightMode ? Color(red: 0.13, green: 0.14, blue: 0.17) : Color(red: 0.96, green: 0.97, blue: 0.98)
    }

    private var cardBg: Color {
        vm.isNightMode ? Color(red: 0.18, green: 0.19, blue: 0.23) : Color.white
    }

    private var strokeColor: Color {
        vm.isNightMode ? Color.white.opacity(0.12) : Color.black.opacity(0.10)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                if let iconPath = Bundle.main.path(forResource: "AppPreviewIcon", ofType: "png"),
                   let iconImg = NSImage(contentsOfFile: iconPath) {
                    Image(nsImage: iconImg)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
                } else {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Unlock 0-Prompt App Updates & Rollback")
                        .font(.headline)
                    Text("One-time macOS privacy setup")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text("Allow Xguard under Privacy & Security → App Management so macOS lets it update, back up, and clean up other apps in /Applications without repeated security blocks.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Privacy & Security")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text("App Management")
                        .font(.caption.weight(.bold))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(vm.isNightMode ? Color.white.opacity(0.04) : Color.black.opacity(0.035))

                Rectangle()
                    .fill(strokeColor)
                    .frame(height: 1)

                HStack(spacing: 10) {
                    if let iconPath = Bundle.main.path(forResource: "AppPreviewIcon", ofType: "png"),
                       let miniIcon = NSImage(contentsOfFile: iconPath) {
                        Image(nsImage: miniIcon)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 24, height: 24)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    } else {
                        Image(systemName: "app.badge.checkmark")
                            .frame(width: 24, height: 24)
                    }

                    Text("Xguard")
                        .font(.subheadline.weight(.semibold))

                    Spacer()

                    Text("ON")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color(red: 0.04, green: 0.52, blue: 1.0))

                    ZStack(alignment: .trailing) {
                        Capsule()
                            .fill(Color(red: 0.04, green: 0.52, blue: 1.0))
                            .frame(width: 34, height: 19)
                        Circle()
                            .fill(Color.white)
                            .frame(width: 15, height: 15)
                            .padding(.trailing, 2)
                            .shadow(color: .black.opacity(0.22), radius: 1, y: 0.5)
                    }
                    .overlay(
                        Capsule()
                            .stroke(Color(red: 0.04, green: 0.52, blue: 1.0).opacity(0.45), lineWidth: 3)
                    )
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(strokeColor, lineWidth: 1))

            Text(didOpenSettings
                ? "System Settings opened — flip Xguard ON, then click Done below."
                : "Tip: If Xguard isn't listed yet, click '+' at the bottom of that list and select /Applications/Xguard.app.")
                .font(.caption)
                .foregroundStyle(didOpenSettings ? Color(red: 0.16, green: 0.68, blue: 0.34) : .secondary)
                .fixedSize(horizontal: false, vertical: true)

            CenteredWrapLayout(spacing: 8, lineSpacing: 6) {
                Button("Remind Me Later") {
                    vm.dismissAppManagementPrompt(markDone: false)
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                Button("Done") {
                    vm.dismissAppManagementPrompt(markDone: true)
                }
                .buttonStyle(SoftActionButtonStyle(tone: didOpenSettings ? .lightGreen : .neutralGrey, isNightMode: vm.isNightMode))

                Button {
                    didOpenSettings = true
                    vm.openAppManagementSettings()
                } label: {
                    Label("Open App Management…", systemImage: "gearshape.fill")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
            }
            .frame(maxWidth: .infinity)
        }
        .padding(20)
        .frame(minWidth: 380, idealWidth: 480, maxWidth: 520)
        .background(sheetBg)
    }
}

struct AppSecurityXRaySheet: View {
    @ObservedObject var vm: UpdaterViewModel
    let report: AppSecurityXRayReport
    @State private var copiedSha = false

    private var sheetBg: Color {
        vm.isNightMode ? Color(red: 0.13, green: 0.14, blue: 0.17) : Color(red: 0.96, green: 0.97, blue: 0.98)
    }

    private var cardBg: Color {
        vm.isNightMode ? Color(red: 0.18, green: 0.19, blue: 0.23) : Color.white
    }

    private var strokeColor: Color {
        vm.isNightMode ? Color.white.opacity(0.12) : Color.black.opacity(0.10)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(nsImage: AppIconCache.shared.icon(forFile: report.appPath))
                        .resizable()
                        .frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(report.item.name) — Security X-Ray")
                            .font(.headline)
                        Text("\(report.bundleId) · v\(report.item.installedVersion)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Close") {
                        vm.xRayReport = nil
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                }

                if report.teamPinMismatch, let expected = report.pinnedTeamId {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Team ID Mismatch Detected")
                                .font(.caption.weight(.bold))
                            Text("Pinned: \(expected) · Found on disk: \(report.teamId). Updates stay blocked until verified.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Trust New ID") {
                            vm.trustNewTeamId(report.teamId, for: report.bundleId)
                            vm.xRayReport = nil
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.orange.opacity(0.12)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.orange.opacity(0.45), lineWidth: 1))
                }

                VStack(spacing: 0) {
                    xRayRow("Developer Team ID", value: report.teamPinMismatch ? "\(report.teamId) (Expected \(report.pinnedTeamId ?? ""))" : (report.pinnedTeamId != nil ? "\(report.teamId) (Pinned ✓)" : report.teamId), isWarn: report.teamPinMismatch || report.teamId == "Not Set (Ad-hoc)")
                    Divider()
                    xRayRow("Signing Authority", value: report.authority, isWarn: report.teamId == "Not Set (Ad-hoc)")
                    Divider()
                    xRayRow("Hardened Runtime", value: report.hardenedRuntime ? "Enabled (Protected)" : "Not Enabled", isWarn: !report.hardenedRuntime)
                    Divider()
                    xRayRow("App Sandbox", value: report.isSandboxed ? "Enabled" : "Unsandboxed", isWarn: false)
                    Divider()
                    xRayRow("Architectures", value: report.architectures, isWarn: false)
                }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(strokeColor, lineWidth: 1))

                VStack(alignment: .leading, spacing: 6) {
                    Text("Entitlements & Capabilities")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                    CenteredWrapLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(report.entitlementsSummary, id: \.self) { cap in
                            Text(cap)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(vm.isNightMode ? Color.white.opacity(0.08) : Color.black.opacity(0.06)))
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(strokeColor, lineWidth: 1))

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Executable SHA-256 Digest")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(copiedSha ? "Copied!" : "Copy SHA-256") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(report.executableSha256, forType: .string)
                            copiedSha = true
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                    }
                    Text(report.executableSha256)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(strokeColor, lineWidth: 1))
            }
            .padding(20)
        }
        .frame(minWidth: 420, idealWidth: 520, maxWidth: 580, minHeight: 360, idealHeight: 440)
        .background(sheetBg)
    }

    @ViewBuilder
    private func xRayRow(_ label: String, value: String, isWarn: Bool) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(isWarn ? Color.orange : Color.green)
                .frame(width: 7.5, height: 7.5)
            Text(label)
                .font(.caption.weight(.semibold))
                .frame(width: 145, alignment: .leading)
            Text(value)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

struct DryRunPreviewSheet: View {
    @ObservedObject var vm: UpdaterViewModel
    let plan: DryRunPlanReport

    private var sheetBg: Color {
        vm.isNightMode ? Color(red: 0.13, green: 0.14, blue: 0.17) : Color(red: 0.96, green: 0.97, blue: 0.98)
    }

    private var cardBg: Color {
        vm.isNightMode ? Color(red: 0.18, green: 0.19, blue: 0.23) : Color.white
    }

    private var strokeColor: Color {
        vm.isNightMode ? Color.white.opacity(0.12) : Color.black.opacity(0.10)
    }

    private var totalSizeSummary: String {
        guard plan.totalBytes > 0 else { return "Stable Releases Only" }
        let fmt = ByteCountFormatter()
        fmt.allowedUnits = [.useMB, .useGB, .useKB]
        fmt.countStyle = .file
        return "~\(fmt.string(fromByteCount: plan.totalBytes)) · Stable Releases Only"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: "checklist")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Update Dry-Run Preview (\(plan.items.count) Ready)")
                            .font(.headline)
                        Text("\(totalSizeSummary) · Zero bytes downloaded yet")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Close") {
                        vm.dryRunPlan = nil
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                }

                HStack(spacing: 8) {
                    Image(systemName: plan.travelModeNote != nil ? "pause.circle.fill" : "checkmark.shield.fill")
                        .foregroundStyle(plan.travelModeNote != nil ? .orange : .green)
                    Text(plan.travelModeNote != nil
                        ? "Travel Mode Active (\(plan.travelModeNote!)) · \(plan.autoPruneNote)"
                        : "Pre-flight Clear · \(plan.autoPruneNote)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(spacing: 10) {
                    ForEach(plan.items) { entry in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack(spacing: 10) {
                                if let path = entry.item.appPath {
                                    Image(nsImage: AppIconCache.shared.icon(forFile: path))
                                        .resizable()
                                        .frame(width: 28, height: 28)
                                } else {
                                    Image(systemName: "terminal.fill")
                                        .font(.title3)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 28, height: 28)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.item.name)
                                        .font(.subheadline.weight(.semibold))
                                    Text("\(entry.item.manager) · \(entry.item.installedVersion) -> \(entry.item.latestVersion)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(entry.estimatedSizeLabel)
                                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(vm.isNightMode ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
                            }

                            Text(entry.actionSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Text(entry.sourceTarget)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .padding(7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(vm.isNightMode ? Color.black.opacity(0.25) : Color.black.opacity(0.04)))

                            HStack(spacing: 6) {
                                Circle()
                                    .fill(entry.teamMismatch ? Color.red : Color.green)
                                    .frame(width: 7, height: 7)
                                Text(entry.teamPinNote)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(entry.teamMismatch ? .red : .secondary)
                                Text("·")
                                    .foregroundStyle(.secondary)
                                Text(entry.expectedSha256)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(strokeColor, lineWidth: 1))
                    }
                }
                .padding(16)
            }

            Divider()

            HStack(spacing: 10) {
                Button("Copy Plan") {
                    vm.copyDryRunPlanToClipboard(plan)
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                Spacer()

                Button("Cancel") {
                    vm.dryRunPlan = nil
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                Button("Proceed & Update All (\(plan.items.count))") {
                    vm.dryRunPlan = nil
                    vm.updateAll()
                }
                .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                .disabled(vm.isUpdating)
            }
            .padding(16)
        }
        .frame(minWidth: 500, idealWidth: 640, maxWidth: 740, minHeight: 400, idealHeight: 520)
        .background(sheetBg)
    }
}

struct CenteredWrapLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var curX: CGFloat = 0
        var curLineH: CGFloat = 0
        var totalH: CGFloat = 0
        var maxUsedW: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if curX > 0 && curX + spacing + sz.width > maxW {
                totalH += curLineH + lineSpacing
                maxUsedW = max(maxUsedW, curX)
                curX = sz.width
                curLineH = sz.height
            } else {
                curX += (curX > 0 ? spacing : 0) + sz.width
                curLineH = max(curLineH, sz.height)
            }
        }
        maxUsedW = max(maxUsedW, curX)
        totalH += curLineH
        return CGSize(width: maxW.isFinite ? maxW : maxUsedW, height: totalH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var rows: [[(subview: LayoutSubview, size: CGSize)]] = []
        var currentRow: [(subview: LayoutSubview, size: CGSize)] = []
        var curX: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if !currentRow.isEmpty && curX + spacing + sz.width > bounds.width {
                rows.append(currentRow)
                currentRow = [(sub, sz)]
                curX = sz.width
            } else {
                curX += (currentRow.isEmpty ? 0 : spacing) + sz.width
                currentRow.append((sub, sz))
            }
        }
        if !currentRow.isEmpty { rows.append(currentRow) }

        var y = bounds.minY
        for row in rows {
            let rowH = row.map { $0.size.height }.max() ?? 0
            let rowW = row.reduce(CGFloat(0)) { $0 + $1.size.width } + CGFloat(max(0, row.count - 1)) * spacing
            let clampedRowW = min(bounds.width, rowW)
            var x = bounds.minX + max(0, (bounds.width - clampedRowW) / 2.0)
            for item in row {
                let itemW = min(item.size.width, bounds.width)
                let itemY = y + (rowH - item.size.height) / 2.0
                item.subview.place(at: CGPoint(x: x, y: itemY), anchor: .topLeading, proposal: ProposedViewSize(width: itemW, height: item.size.height))
                x += itemW + spacing
            }
            y += rowH + lineSpacing
        }
    }
}

struct DashboardView: View {
    @ObservedObject var vm: UpdaterViewModel
    @FocusState private var isSearchFocused: Bool
    @State private var showHiddenHover: Bool = false
    @State private var showHalfSnapHover: Bool = false
    @State private var hiddenHoverWork: DispatchWorkItem?
    @State private var halfSnapHoverWork: DispatchWorkItem?
    @State private var auditExportJSON: Bool = true
    @State private var auditExportCSV: Bool = false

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

    private var cardBg: Color {
        vm.isNightMode
            ? Color(red: 0.15, green: 0.16, blue: 0.19)
            : Color.white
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

    @ViewBuilder
    private func filterPillButton(_ mode: AppFilterMode) -> some View {
        let count = vm.countForFilter(mode)
        let selected = (vm.filterMode == mode)
        Button {
            vm.filterMode = mode
        } label: {
            Text("\(mode.rawValue) (\(count))")
                .font(.caption.weight(selected ? .bold : .medium))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .foregroundStyle(selected ? Color.white : (vm.isNightMode ? Color.white.opacity(0.84) : Color.primary.opacity(0.82)))
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? Color.accentColor : (vm.isNightMode ? Color.white.opacity(0.08) : Color.black.opacity(0.06)))
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var searchInputField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Search apps, CLI tools, or paths...", text: $vm.searchText)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .focused($isSearchFocused)
            if vm.searchText.isEmpty {
                Text("⌘F")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary.opacity(0.75))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(dividerColor.opacity(0.4)))
            } else {
                Button {
                    vm.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(cardBg))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(isSearchFocused ? Color.accentColor.opacity(0.75) : dividerColor, lineWidth: 1))
    }

    @ViewBuilder
    private var sortModeButton: some View {
        let isDefaultSort = (vm.appSortMode == .alphabetical)
        Menu {
            ForEach(AppSortMode.allCases) { mode in
                Button {
                    vm.setAppSortMode(mode)
                } label: {
                    if vm.appSortMode == mode {
                        Label(mode.rawValue, systemImage: "checkmark")
                    } else {
                        Text(mode.rawValue)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Label(vm.appSortMode.rawValue, systemImage: "arrow.up.arrow.down")
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(!isDefaultSort ? (vm.isNightMode ? Color(red: 0.56, green: 0.82, blue: 1.0) : Color(red: 0.12, green: 0.42, blue: 0.78)) : Color.secondary)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(vm.isNightMode ? Color.white.opacity(0.07) : Color.black.opacity(0.05)))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Sort apps: Outdated First, Xguard Updatable, In-App/Website (orange), or Alphabetical A–Z")
    }

    @ViewBuilder
    private var filterPillsStrip: some View {
        let hasUpdatableApps = vm.items.contains(where: { vm.canAutoUpdate($0) })
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(AppFilterMode.allCases) { mode in
                    filterPillButton(mode)
                }
                sortModeButton
                if hasUpdatableApps {
                    Button {
                        vm.previewDryRunUpdates()
                    } label: {
                        Label(vm.isPreparingDryRun ? "Previewing..." : "Dry-Run", systemImage: "checklist")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .foregroundStyle(vm.isNightMode ? Color.white.opacity(0.86) : Color.primary.opacity(0.84))
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(vm.isNightMode ? Color.white.opacity(0.08) : Color.black.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isScanning || vm.isUpdating || vm.isPreparingDryRun)
                    .help("Preview exact stable URLs, sizes, CLI commands & Team ID pins before downloading")
                }
            }
        }
    }

    @ViewBuilder
    private func appsSearchFilterBar(isCompact: Bool) -> some View {
        Group {
            if isCompact {
                VStack(alignment: .leading, spacing: 8) {
                    searchInputField
                        .frame(maxWidth: .infinity)
                    filterPillsStrip
                }
            } else {
                HStack(spacing: 10) {
                    searchInputField
                        .frame(maxWidth: 280)
                    filterPillsStrip
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(headerBg.opacity(0.65))
    }

    @ViewBuilder
    private func appRowIcon(_ item: DepItem) -> some View {
        if let path = item.appPath {
            Button {
                vm.inspectAppSecurityXRay(item)
            } label: {
                Image(nsImage: AppIconCache.shared.icon(forFile: path))
                    .resizable()
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .help("Click to open Security X-Ray (Team ID, Entitlements & SHA-256) for \(item.name)")
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(vm.isNightMode ? Color.white.opacity(0.10) : Color.black.opacity(0.07))
                Image(systemName: "terminal.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(vm.isNightMode ? Color(red: 0.56, green: 0.82, blue: 1.0) : Color(red: 0.12, green: 0.42, blue: 0.78))
            }
            .frame(width: 28, height: 28)
        }
    }

    @ViewBuilder
    private func appRowVersionLabel(_ item: DepItem) -> some View {
        Group {
            if item.brokenReason != nil {
                Text("Ghost Leftover")
                    .foregroundStyle(Color.red)
            } else if item.isPinned {
                Text("\(item.installedVersion) · Pinned")
                    .foregroundStyle(Color.orange)
            } else if item.isOutdated {
                let sameCore = DepItemCompare.compare(item.installedVersion, item.latestVersion) == 0
                let leftLabel = sameCore && item.installedBuild != nil ? "\(item.installedVersion) (\(item.installedBuild!))" : item.installedVersion
                let rightLabel = sameCore && item.latestBuild != nil ? "\(item.latestVersion) (\(item.latestBuild!))" : item.latestVersion
                Text("\(leftLabel) -> \(rightLabel)")
                    .foregroundStyle(vm.isNightMode ? Color(red: 0.52, green: 0.78, blue: 1.0) : Color(red: 0.12, green: 0.42, blue: 0.78))
            } else if item.installedVersion == "Unknown" && item.latestVersion != "Unknown" {
                Text("Unknown -> \(item.latestVersion)")
                    .foregroundStyle(Color.secondary)
            } else {
                Text(item.manager == "Built-in / Vendor Updater" ? "\(item.installedVersion) · Built-in" : "\(item.installedVersion) · Current")
                    .foregroundStyle(Color.secondary)
            }
        }
        .font(.system(.caption, design: .monospaced))
        .lineLimit(1)
    }

    @ViewBuilder
    private func appRowActionButtons(_ item: DepItem, compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 8) {
            if item.appPath != nil && item.brokenReason == nil {
                Button {
                    vm.inspectAppSecurityXRay(item)
                } label: {
                    Image(systemName: "viewfinder")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                .help("Security X-Ray: inspect Team ID, Hardened Runtime, Entitlements & SHA-256")
            }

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

            if vm.canShowUpdateButton(item) {
                Button(vm.updatingId == item.id ? "Updating..." : "Update") {
                    vm.updateSingle(item)
                }
                .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                .disabled(vm.isUpdating || !vm.canAutoUpdate(item))
                .help(vm.canAutoUpdate(item)
                    ? "Update \(item.name) directly (0 prompts if writable, or Homebrew CLI upgrade)"
                    : (item.isPinned ? "Pinned — click Unpin to enable updates" : "\(item.name) is already up to date"))
            }

            Button(compact ? "Website" : "Official Website") {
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
    }

    @ViewBuilder
    private func appRowView(index: Int, item: DepItem, isCompact: Bool) -> some View {
        let isRowUpdating = (vm.updatingId == item.id)
        let manualNote = vm.manualUpdateReason(for: item)
        VStack(alignment: .leading, spacing: 6) {
            if isCompact {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 10) {
                        appRowIcon(item)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .font(.headline)
                            Text(rowSubtitle(item))
                                .font(.caption)
                                .foregroundStyle(item.brokenReason != nil ? Color.red : Color.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let note = manualNote {
                                HStack(spacing: 4) {
                                    Image(systemName: "info.circle.fill")
                                        .font(.caption2)
                                    Text(note)
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(2)
                                }
                                .foregroundStyle(Color.orange)
                            }
                        }
                        Spacer(minLength: 6)
                        appRowVersionLabel(item)
                    }
                    HStack {
                        Spacer()
                        appRowActionButtons(item, compact: true)
                    }
                }
            } else {
                HStack(spacing: 10) {
                    appRowIcon(item)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .font(.headline)
                        Text(rowSubtitle(item))
                            .font(.caption)
                            .foregroundStyle(item.brokenReason != nil ? Color.red : Color.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let note = manualNote {
                            HStack(spacing: 4) {
                                Image(systemName: "info.circle.fill")
                                    .font(.caption2)
                                Text(note)
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(2)
                            }
                            .foregroundStyle(Color.orange)
                        }
                    }
                    Spacer()
                    appRowVersionLabel(item)
                    appRowActionButtons(item, compact: false)
                }
            }

            if isRowUpdating {
                HStack(spacing: 8) {
                    GradientRoundProgressBar(
                        progress: nil,
                        isNightMode: vm.isNightMode,
                        height: 6
                    )
                    Text("Installing...")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(vm.isNightMode ? Color(red: 0.74, green: 0.89, blue: 1.00) : Color(red: 0.08, green: 0.35, blue: 0.72))
                }
                .padding(.top, 1)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(index % 2 == 0 ? bodyBg : rowEvenBg)
        .contextMenu {
            if vm.isLearnedManualOnly(item) {
                Button("Retry Auto-Update with Xguard") {
                    vm.clearManualOnlyApp(item)
                }
            }
            if item.appPath != nil && item.brokenReason == nil {
                Button("Inspect Security X-Ray…") {
                    vm.inspectAppSecurityXRay(item)
                }
            }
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
    }

    @ViewBuilder
    private func mainAppsFace(width: CGFloat) -> some View {
        let isCompactSearch = (width < 780)
        let isCompactRow = (width < 760)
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
            let visibleItems = vm.filteredItems
            VStack(spacing: 0) {
                appsSearchFilterBar(isCompact: isCompactSearch)
                Rectangle().fill(dividerColor.opacity(0.75)).frame(height: 1)

                if !vm.appManagementConfirmed || vm.appManagementWarningNote != nil {
                    HStack(spacing: 10) {
                        Image(systemName: vm.appManagementWarningNote != nil ? "exclamationmark.shield.fill" : "hand.raised.fill")
                            .foregroundStyle(.orange)
                        Text(vm.appManagementWarningNote ?? "Enable Xguard in Privacy & Security → App Management for 0-prompt updates & rollback.")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(vm.isNightMode ? Color.white.opacity(0.9) : Color.primary)
                            .lineLimit(2)
                        Spacer()
                        Button("Enable…") {
                            vm.showAppManagementPrompt = true
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                        if vm.appManagementWarningNote == nil {
                            Button("Done") {
                                vm.dismissAppManagementPrompt(markDone: true)
                            }
                            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.orange.opacity(vm.isNightMode ? 0.14 : 0.10))
                    Rectangle().fill(dividerColor.opacity(0.75)).frame(height: 1)
                }

                if visibleItems.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 30))
                            .foregroundStyle(.secondary)
                        Text("No Matching Apps or CLI Packages")
                            .font(.headline)
                        Button("Clear Search & Filters") {
                            vm.searchText = ""
                            vm.filterMode = .all
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                                appRowView(index: index, item: item, isCompact: isCompactRow)
                                Rectangle()
                                    .fill(dividerColor.opacity(0.65))
                                    .frame(height: 1)
                            }
                        }
                    }
                }
            }
        }
    }

    private var goldenSetupProfileCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3")
                    .foregroundStyle(Color.accentColor)
                Text("Golden Setup Profile (~2 KB JSON)")
                    .font(.subheadline.weight(.bold))
                Spacer()
            }

            Rectangle().fill(dividerColor.opacity(0.75)).frame(height: 1)

            Text("Unlike Time Machine (which backs up gigabytes of full apps), this saves only your tiny Xguard config recipe — zero app binaries stored.")
                .font(.caption)
                .foregroundStyle(.secondary)

            CenteredWrapLayout(spacing: 8, lineSpacing: 7) {
                Button {
                    vm.exportGoldenProfile()
                } label: {
                    Label("Export Profile…", systemImage: "arrow.up.doc")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                .help("Save pinned apps, Team ID security pins, Travel Mode & cleanup preferences to a ~2 KB JSON file")

                Button {
                    vm.importGoldenProfile()
                } label: {
                    Label("Import & Restore…", systemImage: "arrow.down.doc")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                .help("Restore your saved Golden Setup Profile JSON onto this Mac")
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("How to restore your profile settings in Xguard:")
                    .font(.caption.weight(.bold))
                Text("1. Save your Xguard-Golden-Profile-*.json safely (iCloud Drive, USB, or email) via Export Profile….")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("2. On a fresh macOS install or after reinstalling Xguard, open My Mac → click Import & Restore… and select that JSON file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("3. Confirm to immediately restore your Pinned Apps, verified Apple Team ID pins, Travel Mode, Quiet Hours & Backup retention without touching installed apps.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let note = vm.profileStatusNote {
                Text(note)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
    }

    private var updatesCubeFace: some View {
        let readyApps = vm.items.filter { vm.canAutoUpdate($0) }
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                CenteredWrapLayout(spacing: 8, lineSpacing: 7) {
                    Button {
                        vm.showCubeFace(.main)
                    } label: {
                        Label("Apps", systemImage: "chevron.left")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Update Xguard & Security Audit")
                            .font(.headline)
                        Text(vm.selfUpdateCheckedAt.map { "Installed v\(appVer) · Last checked \($0)" } ?? "Installed v\(appVer)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let newVer = vm.pendingReleaseVer, vm.pendingReleaseUrl != nil {
                        Button {
                            vm.triggerPendingSelfUpdate()
                        } label: {
                            Label("Update Xguard to v\(newVer)", systemImage: "arrow.down.circle.fill")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                    }

                    Button {
                        vm.checkSelfUpdatesAndSecurity()
                    } label: {
                        Label(vm.isCheckingSelfUpdate ? "Checking..." : "Check Again", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    .disabled(vm.isCheckingSelfUpdate)

                    Button("Privacy & Security…") {
                        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?General") {
                            NSWorkspace.shared.open(u)
                        }
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                    .help("Open Privacy & Security → General to click 'Open Anyway' after ad-hoc updates (no Apple Developer ID needed)")

                    Button("App Management…") {
                        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles") {
                            NSWorkspace.shared.open(u)
                        }
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    .help("Allow Xguard in Privacy & Security → App Management to unlock 0-prompt updates & rollback")

                    Button {
                        vm.showCubeFace(.audit)
                    } label: {
                        Label("Audit", systemImage: "doc.text.magnifyingglass")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .lightGreen, isNightMode: vm.isNightMode))
                    .help("Rotate to Security Audit Export (JSON / CSV)")
                }

                if vm.isCheckingSelfUpdate && vm.selfUpdateRows.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Verifying code signature, vendor catalogs, Apple PMV, OSV CVEs & GitHub Releases...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 36)
                } else {
                    if let newVer = vm.pendingReleaseVer {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.down.app.fill")
                                .font(.title3)
                                .foregroundStyle(.blue)
                            Text("Xguard v\(newVer) is ready to install from \(vm.currentSelfUpdateRepo()).")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if vm.pendingReleaseUrl != nil {
                                Button("Install Update") {
                                    vm.triggerPendingSelfUpdate()
                                }
                                .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                            }
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(cardBg))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(dividerColor, lineWidth: 1))
                    }

                    VStack(spacing: 0) {
                        ForEach(Array(vm.selfUpdateRows.enumerated()), id: \.element.id) { idx, row in
                            let isReleaseRow = row.label.hasPrefix("Xguard Release")
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(row.isWarning ? Color.orange : Color.green)
                                    .frame(width: 8, height: 8)
                                Text(row.label)
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 190, alignment: .leading)
                                Text(row.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                Spacer()
                                if isReleaseRow {
                                    HStack(spacing: 4) {
                                        Text("Releases")
                                            .font(.caption2.weight(.semibold))
                                        Image(systemName: "arrow.up.right.square")
                                            .font(.system(size: 10, weight: .bold))
                                    }
                                    .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if isReleaseRow,
                                   let u = URL(string: vm.pendingReleasePage.isEmpty ? "https://github.com/\(vm.currentSelfUpdateRepo())/releases" : vm.pendingReleasePage) {
                                    NSWorkspace.shared.open(u)
                                }
                            }
                            .help(isReleaseRow ? "Open public GitHub Releases page in browser" : "")
                            if idx < vm.selfUpdateRows.count - 1 {
                                Rectangle().fill(dividerColor.opacity(0.65)).frame(height: 1)
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(dividerColor, lineWidth: 1))

                    HStack(spacing: 10) {
                        Image(systemName: readyApps.isEmpty ? "checkmark.circle.fill" : "square.stack.3d.up.fill")
                            .foregroundStyle(readyApps.isEmpty ? .green : .blue)
                        Text(readyApps.isEmpty
                            ? "All managed third-party applications are up to date."
                            : "\(readyApps.count) Mac app update(s) ready in Apps.")
                            .font(.subheadline)
                        Spacer()
                        if !readyApps.isEmpty {
                            Button {
                                vm.previewDryRunUpdates()
                            } label: {
                                Label(vm.isPreparingDryRun ? "Previewing..." : "Dry-Run", systemImage: "checklist")
                            }
                            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                            .disabled(vm.isPreparingDryRun || vm.isUpdating)
                            .help("Preview exact stable download URLs, sizes, commands, and Team ID pins before downloading")

                            Button("Update All (\(readyApps.count))") {
                                vm.showCubeFace(.main)
                                vm.updateAll()
                            }
                            .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                            .disabled(vm.isUpdating)
                        }
                        Button("Return to Apps") {
                            vm.showCubeFace(.main)
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(dividerColor, lineWidth: 1))
                }
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private func auditPostureTile(title: String, isActive: Bool?, detail: String, settingsUrl: String? = nil) -> some View {
        let dotColor: Color = {
            guard let ok = isActive else { return Color.secondary.opacity(0.45) }
            return ok ? Color.green : Color.orange
        }()
        let statusLabel: String = {
            guard let ok = isActive else { return "Checking" }
            return ok ? "Active" : "Attention"
        }()

        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(dotColor)
                .frame(width: 9, height: 9)
                .padding(.top, 4)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text(statusLabel)
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(dotColor.opacity(0.16))
                        )
                        .foregroundStyle(isActive == true ? Color.green : (isActive == false ? Color.orange : Color.secondary))
                }
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if let urlStr = settingsUrl, isActive == false {
                Button("Open…") {
                    if let u = URL(string: urlStr) { NSWorkspace.shared.open(u) }
                }
                .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(vm.isNightMode ? Color.white.opacity(0.03) : Color.black.opacity(0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(dividerColor.opacity(0.65), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func auditCubeFace(width: CGFloat) -> some View {
        let exportTitle: String = {
            if auditExportJSON && auditExportCSV { return "Export JSON + CSV…" }
            if auditExportJSON { return "Export JSON…" }
            if auditExportCSV { return "Export CSV…" }
            return "Select a Format"
        }()
        let activeAgents = vm.launchAgents.filter { $0.isEnabled }
        let suspectAgents = vm.launchAgents.filter { $0.riskLevel == .suspicious }
        let reviewAgents = vm.launchAgents.filter { $0.riskLevel == .review }
        let orphanedAgents = vm.launchAgents.filter { $0.isOrphaned }
        let enabledStartup = vm.startupApps.filter { $0.isEnabled }
        let passedCount = [
            vm.firewallEnabled,
            vm.stealthEnabled,
            vm.fileVaultEnabled,
            vm.gatekeeperEnabled,
            vm.xprotectEnabled,
            vm.sipEnabled,
            vm.timeMachineEnabled
        ].filter { $0 == true }.count
        let useTwoCols = (width >= 760)

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                CenteredWrapLayout(spacing: 8, lineSpacing: 7) {
                    Button {
                        vm.showCubeFace(.updates)
                    } label: {
                        Label("Update Xguard", systemImage: "chevron.left")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                    Button {
                        vm.showCubeFace(.main)
                    } label: {
                        Label("Apps", systemImage: "square.grid.2x2")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Mac Security & Patch Audit")
                            .font(.headline)
                        Text("\(passedCount)/7 Mac security checks active · \(activeAgents.count) running agents · \(vm.items.count) apps")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        vm.refreshSystemIndicators()
                        vm.loadLaunchAgents()
                        vm.loadStartupApps()
                    } label: {
                        Label(vm.isLoadingAgents ? "Scanning..." : "Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    .disabled(vm.isLoadingAgents)
                }

                // Card 1: Mac Security Posture + Time Machine
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundStyle(Color.accentColor)
                        Text("Mac Security & Backup Posture (\(passedCount)/7)")
                            .font(.subheadline.weight(.bold))
                        Spacer()
                    }

                    if useTwoCols {
                        Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 10) {
                            GridRow {
                                auditPostureTile(
                                    title: "macOS Firewall",
                                    isActive: vm.firewallEnabled,
                                    detail: vm.firewallDetail,
                                    settingsUrl: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall"
                                )
                                auditPostureTile(
                                    title: "Stealth Mode",
                                    isActive: vm.stealthEnabled,
                                    detail: vm.stealthDetail,
                                    settingsUrl: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall"
                                )
                            }
                            GridRow {
                                auditPostureTile(
                                    title: "FileVault Encryption",
                                    isActive: vm.fileVaultEnabled,
                                    detail: vm.fileVaultDetail,
                                    settingsUrl: "x-apple.systempreferences:com.apple.preference.security?FDE"
                                )
                                auditPostureTile(
                                    title: "Gatekeeper",
                                    isActive: vm.gatekeeperEnabled,
                                    detail: vm.gatekeeperDetail
                                )
                            }
                            GridRow {
                                auditPostureTile(
                                    title: "XProtect",
                                    isActive: vm.xprotectEnabled,
                                    detail: vm.xprotectDetail
                                )
                                auditPostureTile(
                                    title: "System Integrity (SIP)",
                                    isActive: vm.sipEnabled,
                                    detail: vm.sipDetail
                                )
                            }
                        }
                        auditPostureTile(
                            title: "Time Machine",
                            isActive: vm.timeMachineEnabled,
                            detail: vm.timeMachineDetail,
                            settingsUrl: "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension"
                        )
                    } else {
                        VStack(spacing: 8) {
                            auditPostureTile(title: "macOS Firewall", isActive: vm.firewallEnabled, detail: vm.firewallDetail, settingsUrl: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall")
                            auditPostureTile(title: "Stealth Mode", isActive: vm.stealthEnabled, detail: vm.stealthDetail, settingsUrl: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall")
                            auditPostureTile(title: "FileVault Encryption", isActive: vm.fileVaultEnabled, detail: vm.fileVaultDetail, settingsUrl: "x-apple.systempreferences:com.apple.preference.security?FDE")
                            auditPostureTile(title: "Gatekeeper", isActive: vm.gatekeeperEnabled, detail: vm.gatekeeperDetail)
                            auditPostureTile(title: "XProtect", isActive: vm.xprotectEnabled, detail: vm.xprotectDetail)
                            auditPostureTile(title: "System Integrity (SIP)", isActive: vm.sipEnabled, detail: vm.sipDetail)
                            auditPostureTile(title: "Time Machine", isActive: vm.timeMachineEnabled, detail: vm.timeMachineDetail, settingsUrl: "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension")
                        }
                    }
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))

                // Card 2: Background Agents & Startup Items Summary
                VStack(alignment: .leading, spacing: 10) {
                    CenteredWrapLayout(spacing: 8, lineSpacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "gearshape.2.fill")
                                .foregroundStyle(Color.accentColor)
                            Text("Running Agents & Startup Summary")
                                .font(.subheadline.weight(.bold))
                        }
                        Text("\(activeAgents.count) active agent(s)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if !suspectAgents.isEmpty {
                            Text("\(suspectAgents.count) suspect")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.red)
                        }
                        if !reviewAgents.isEmpty {
                            Text("\(reviewAgents.count) to review")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.orange)
                        }
                        if !orphanedAgents.isEmpty {
                            Text("\(orphanedAgents.count) orphaned")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        Text("· \(enabledStartup.count) startup item(s)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        Button("Agents…") {
                            vm.showCubeFace(.agents)
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                        Button("Startup Apps…") {
                            vm.showCubeFace(.myMac)
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    }

                    Rectangle().fill(dividerColor.opacity(0.65)).frame(height: 1)

                    if vm.isLoadingAgents && activeAgents.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Scanning third-party LaunchAgents & LaunchDaemons...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if activeAgents.isEmpty {
                        Text("No third-party background LaunchAgents or LaunchDaemons currently active.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(activeAgents.prefix(8)) { agent in
                                let dotColor: Color = {
                                    switch agent.riskLevel {
                                    case .suspicious: return .red
                                    case .review, .orphaned: return .orange
                                    case .xguard: return Color.accentColor
                                    case .trusted, .verified: return .green
                                    }
                                }()
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 7, height: 7)
                                    Text(agent.label)
                                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Text("\(agent.riskLevel.rawValue) · \(agent.riskReason)")
                                        .font(.caption2)
                                        .foregroundStyle(agent.riskLevel == .suspicious ? .red : ((agent.riskLevel == .review || agent.riskLevel == .orphaned) ? .orange : (agent.riskLevel == .trusted ? .green : .secondary)))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            if activeAgents.count > 8 {
                                Text("+ \(activeAgents.count - 8) more active agent(s) — open Agents to inspect all")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 2)
                            }
                        }
                    }
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))

                // Card 3: Export Formats
                VStack(alignment: .leading, spacing: 12) {
                    Text("Export Compliance Snapshot")
                        .font(.subheadline.weight(.bold))

                    Toggle(isOn: $auditExportJSON) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("JSON Report (.json)")
                                .font(.subheadline.weight(.medium))
                            Text("Structured snapshot: 7 macOS posture probes, Time Machine, active agents, pinned Team IDs & app inventory.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Divider()

                    Toggle(isOn: $auditExportCSV) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("CSV Spreadsheet (.csv)")
                                .font(.subheadline.weight(.medium))
                            Text("Spreadsheet-ready rows for Numbers, Excel, or compliance tickets.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Divider()

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Included in Snapshot")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                            Text("7 Mac security probes · \(activeAgents.count) active agents · \(vm.selfUpdateRows.count) audit checks · \(vm.items.count) apps")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            vm.exportSecurityAuditFormats(includeJSON: auditExportJSON, includeCSV: auditExportCSV)
                        } label: {
                            Label(exportTitle, systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                        .disabled(!auditExportJSON && !auditExportCSV)
                    }

                    if let note = vm.auditStatusNote {
                        Text(note)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private var myMacSpecsPane: some View {
        if vm.isLoadingMacSpecs && vm.macSpecs == nil {
            HStack(spacing: 10) {
                ProgressView()
                Text("Inspecting Mac hardware, displays, storage, and macOS environment...")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 36)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
        } else if let specs = vm.macSpecs {
            VStack(alignment: .leading, spacing: 12) {
                macSpecSectionCard(title: "Hardware Specifications", systemImage: specs.isPortableMac ? "laptopcomputer" : "desktopcomputer", rows: specs.hardwareRows)
                macSpecSectionCard(title: "Software & Security Environment", systemImage: "gearshape.fill", rows: specs.softwareRows)
            }
        }
    }

    @ViewBuilder
    private var startupAppsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            CenteredWrapLayout(spacing: 8, lineSpacing: 6) {
                HStack(spacing: 7) {
                    Image(systemName: "power.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text("Startup Apps & Login Items (\(vm.startupApps.count))")
                        .font(.subheadline.weight(.bold))
                }

                Button {
                    vm.loadStartupApps()
                } label: {
                    Label(vm.isLoadingStartupApps ? "Scanning..." : "Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                .disabled(vm.isLoadingStartupApps || vm.activeStartupId != nil)
                .help("Re-scan Login Items and user RunAtLoad agents")

                Button("Startup Settings…") {
                    if let u = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                        NSWorkspace.shared.open(u)
                    }
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                .help("Open macOS System Settings → General → Login Items & Extensions for Apple-protected SMAppService items")
            }

            Rectangle().fill(dividerColor.opacity(0.75)).frame(height: 1)

            if vm.isLoadingStartupApps && vm.startupApps.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Scanning Login Items & user startup agents...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else if vm.startupApps.isEmpty {
                Text("No third-party Login Items or RunAtLoad user agents detected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(vm.startupApps.enumerated()), id: \.element.id) { idx, entry in
                        HStack(spacing: 10) {
                            if let iconPath = entry.appIconPath {
                                Image(nsImage: AppIconCache.shared.icon(forFile: iconPath))
                                    .resizable()
                                    .frame(width: 22, height: 22)
                            } else {
                                Image(systemName: entry.isLoginItem ? "app.badge.checkmark" : "bolt.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(entry.isEnabled ? Color.accentColor : Color.secondary)
                                    .frame(width: 22, height: 22)
                            }

                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.name)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(entry.isEnabled ? .primary : .secondary)
                                    .lineLimit(1)
                                Text(entry.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: 6)

                            Toggle("", isOn: Binding(
                                get: { entry.isEnabled },
                                set: { newVal in
                                    confirmToggleStartupApp(entry, enabled: newVal)
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(vm.activeStartupId != nil)
                            .help(entry.isEnabled
                                ? "Disable \(entry.name) from launching automatically at login"
                                : "Re-enable \(entry.name) at login")
                        }
                        .padding(.vertical, 7)

                        if idx < vm.startupApps.count - 1 {
                            Rectangle().fill(dividerColor.opacity(0.55)).frame(height: 1)
                        }
                    }
                }
            }

            if let note = vm.startupStatusNote {
                Text(note)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
    }

    private func confirmToggleStartupApp(_ entry: StartupAppItem, enabled: Bool) {
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = enabled
            ? "Enable '\(entry.name)' at Login?"
            : "Disable '\(entry.name)' at Login?"
        confirm.informativeText = enabled
            ? "Target: \(entry.subtitle)\n\nImpact: \(entry.name) will start automatically each time you log into this Mac."
            : "Target: \(entry.subtitle)\n\nImpact: Prevents \(entry.name) from launching automatically at login. Companion menu bar tools or sync services for this app will not start until opened manually."
        confirm.addButton(withTitle: enabled ? "Enable at Login" : "Disable at Login")
        confirm.addButton(withTitle: "Cancel")
        if confirm.runModal() == .alertFirstButtonReturn {
            vm.toggleStartupApp(entry, enabled: enabled)
        }
    }

    @ViewBuilder
    private var updateLogToggleCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "terminal.fill")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Live Update Log")
                        .font(.subheadline.weight(.bold))
                    Text("Show live update, brew, and audit log drawer at the bottom of Xguard (⌘L).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { vm.showLog },
                    set: { newVal in
                        if newVal { vm.loadScheduledLogIfNeeded() }
                        vm.showLog = newVal
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("Show or hide the live update output drawer at the bottom of Xguard")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
    }

    private func formatSleepOptionLabel(_ minutes: Int) -> String {
        if minutes == 0 { return "Never" }
        if minutes == 1 { return "1 min" }
        if minutes >= 60 && minutes % 60 == 0 {
            let hrs = minutes / 60
            return hrs == 1 ? "1 hr" : "\(hrs) hrs"
        }
        return "\(minutes) min"
    }

    private func sleepPresetOptions(current: Int, base: [Int]) -> [Int] {
        var opts = base
        if !opts.contains(current) {
            opts.append(current)
        }
        return opts.sorted { a, b in
            if a == 0 { return false }
            if b == 0 { return true }
            return a < b
        }
    }

    @ViewBuilder
    private func powerSpecMetricTile(label: String, value: String, toneColor: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.subheadline, design: .monospaced).weight(.bold))
                .foregroundStyle(toneColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(vm.isNightMode ? Color.white.opacity(0.04) : Color.black.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(dividerColor.opacity(0.65), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func powerProfileColumn(
        title: String,
        systemImage: String,
        accent: Color,
        profile: Binding<PmsetProfileSettings>,
        isBatteryColumn: Bool
    ) -> some View {
        let cur = profile.wrappedValue
        let displayOpts = sleepPresetOptions(current: cur.displaySleep, base: [1, 2, 5, 10, 15, 30, 60, 0])
        let sleepOpts = sleepPresetOptions(current: cur.systemSleep, base: [1, 5, 10, 15, 30, 60, 0])
        let diskOpts = sleepPresetOptions(current: cur.diskSleep, base: [5, 10, 15, 30, 0])

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .foregroundStyle(accent)
                Text(title)
                    .font(.subheadline.weight(.bold))
                Spacer()
            }

            Rectangle().fill(dividerColor.opacity(0.65)).frame(height: 1)

            if cur.supportsPowerMode {
                HStack {
                    Text("Energy Mode")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Picker("", selection: profile.powerModeValue) {
                        Text("Automatic").tag(0)
                        Text("Low Power").tag(1)
                        Text("High Power").tag(2)
                    }
                    .labelsHidden()
                    .frame(width: 136)
                }
            } else if cur.supportsLowPowerMode {
                Toggle(isOn: profile.lowPowerMode) {
                    Text("Low Power Mode")
                        .font(.caption.weight(.medium))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            HStack {
                Text("Turn Display Off")
                    .font(.caption.weight(.medium))
                Spacer()
                Picker("", selection: profile.displaySleep) {
                    ForEach(displayOpts, id: \.self) { mins in
                        Text(formatSleepOptionLabel(mins)).tag(mins)
                    }
                }
                .labelsHidden()
                .frame(width: 112)
            }

            HStack {
                Text("System Sleep")
                    .font(.caption.weight(.medium))
                Spacer()
                Picker("", selection: profile.systemSleep) {
                    ForEach(sleepOpts, id: \.self) { mins in
                        Text(formatSleepOptionLabel(mins)).tag(mins)
                    }
                }
                .labelsHidden()
                .frame(width: 112)
            }

            HStack {
                Text("Put Hard Disks to Sleep")
                    .font(.caption.weight(.medium))
                Spacer()
                Picker("", selection: profile.diskSleep) {
                    ForEach(diskOpts, id: \.self) { mins in
                        Text(formatSleepOptionLabel(mins)).tag(mins)
                    }
                }
                .labelsHidden()
                .frame(width: 112)
            }

            if isBatteryColumn && cur.supportsLessBright {
                Toggle(isOn: profile.dimDisplayOnBattery) {
                    Text("Slightly Dim Display on Battery")
                        .font(.caption.weight(.medium))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            Toggle(isOn: profile.wakeForNetwork) {
                Text("Wake for Network Access")
                    .font(.caption.weight(.medium))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if cur.supportsPowerNap {
                Toggle(isOn: profile.powerNap) {
                    Text("Enable Power Nap")
                        .font(.caption.weight(.medium))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            if cur.supportsGpuSwitch {
                HStack {
                    Text("Graphics Switching")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Picker("", selection: profile.gpuSwitch) {
                        Text("Integrated").tag(0)
                        Text("Discrete").tag(1)
                        Text("Automatic").tag(2)
                    }
                    .labelsHidden()
                    .frame(width: 124)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(vm.isNightMode ? Color.white.opacity(0.03) : Color.black.opacity(0.02))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(dividerColor.opacity(0.7), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func batteryHistoryChartView(points: [BatteryLogPoint]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if points.count >= 2 {
                GeometryReader { geo in
                    let w = max(geo.size.width, 60)
                    let h = max(geo.size.height, 60)
                    let minTs = points.first?.timestamp ?? 0
                    let maxTs = points.last?.timestamp ?? (minTs + 1)
                    let span = max(maxTs - minTs, 1.0)
                    let coords: [CGPoint] = points.map { pt in
                        let x = CGFloat((pt.timestamp - minTs) / span) * w
                        let clampedPct = max(0.0, min(100.0, pt.percent))
                        let y = h - CGFloat(clampedPct / 100.0) * h
                        return CGPoint(x: x, y: y)
                    }

                    ZStack {
                        // Horizontal 25% / 50% / 75% reference lines
                        ForEach([0.25, 0.5, 0.75], id: \.self) { frac in
                            Path { p in
                                let y = h * (1.0 - CGFloat(frac))
                                p.move(to: CGPoint(x: 0, y: y))
                                p.addLine(to: CGPoint(x: w, y: y))
                            }
                            .stroke(dividerColor.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        }

                        // Area fill
                        Path { p in
                            guard let first = coords.first, let last = coords.last else { return }
                            p.move(to: CGPoint(x: first.x, y: h))
                            p.addLine(to: first)
                            for pt in coords.dropFirst() {
                                p.addLine(to: pt)
                            }
                            p.addLine(to: CGPoint(x: last.x, y: h))
                            p.closeSubpath()
                        }
                        .fill(
                            LinearGradient(
                                colors: [Color.green.opacity(0.32), Color.green.opacity(0.03)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        // Battery curve stroke
                        Path { p in
                            guard let first = coords.first else { return }
                            p.move(to: first)
                            for pt in coords.dropFirst() {
                                p.addLine(to: pt)
                            }
                        }
                        .stroke(Color.green, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                        // Sample points (green = on AC, orange = on battery)
                        ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
                            let c = coords[idx]
                            Circle()
                                .fill(pt.isOnAC ? Color.green : Color.orange)
                                .frame(width: 6, height: 6)
                                .position(x: c.x, y: c.y)
                                .help("\(pt.timestampLabel): \(Int(round(pt.percent)))% (\(pt.note))")
                        }
                    }
                }
                .frame(height: 112)

                HStack {
                    Text(points.first?.timestampLabel ?? "")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if points.count >= 3 {
                        Text(points[points.count / 2].timestampLabel)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    Text(points.last?.timestampLabel ?? "")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    HStack(spacing: 4) {
                        Circle().fill(Color.green).frame(width: 7, height: 7)
                        Text("On AC Power")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 4) {
                        Circle().fill(Color.orange).frame(width: 7, height: 7)
                        Text("On Battery")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(points.count) samples (last 24h)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "chart.xyaxis.line")
                        .foregroundStyle(.secondary)
                    Text("Collecting battery samples — history will appear after a couple of charge/wake events.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)
            }
        }
    }

    @ViewBuilder
    private func powerCubeFace(width: CGFloat) -> some View {
        let report = vm.powerReport
        let hasBatt = report?.hasBattery ?? true
        let wideLayout = (width >= 820)
        let summaryLine: String = {
            guard let r = report else {
                return vm.isLoadingPower ? "Reading macOS power & battery diagnostics..." : "Power diagnostics ready"
            }
            if !r.hasBattery {
                return "Desktop Mac · \(r.adapterName) · AC Sleep & Wake Controls"
            }
            let pctStr = r.batteryPercent.map { "\($0)%" } ?? "--%"
            let wattStr = r.adapterWatts.map { " · \($0)W Adapter" } ?? ""
            return "\(pctStr) · \(r.timeRemainingLabel)\(wattStr)"
        }()

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                CenteredWrapLayout(spacing: 8, lineSpacing: 7) {
                    Button {
                        vm.showCubeFace(.main)
                    } label: {
                        Label("Apps", systemImage: "chevron.left")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(hasBatt ? "MacBook Power & Battery" : "Mac Power & Sleep")
                            .font(.headline)
                        Text(summaryLine)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        vm.loadPowerStatus()
                    } label: {
                        Label(vm.isLoadingPower ? "Scanning..." : "Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    .disabled(vm.isLoadingPower || vm.isApplyingPower)

                    if vm.hasPendingPowerChanges {
                        Button {
                            vm.discardPowerChanges()
                        } label: {
                            Label("Discard", systemImage: "arrow.uturn.backward")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                        .disabled(vm.isApplyingPower)
                    }

                    Button {
                        confirmApplyPowerChanges()
                    } label: {
                        Label(vm.isApplyingPower ? "Applying..." : "Apply Power Changes", systemImage: "checkmark.shield.fill")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: vm.hasPendingPowerChanges ? .lightBlue : .neutralGrey, isNightMode: vm.isNightMode))
                    .disabled(!vm.hasPendingPowerChanges || vm.isApplyingPower)
                    .help("Review pending Battery & AC pmset changes and apply with a single admin prompt")
                }

                if let note = vm.powerStatusNote, !note.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: note.lowercased().contains("error") || note.lowercased().contains("cancel") || note.lowercased().contains("fail")
                            ? "exclamationmark.triangle.fill"
                            : "info.circle.fill")
                            .foregroundStyle(note.lowercased().contains("applied") ? Color.green : Color.orange)
                        Text(note)
                            .font(.caption.weight(.medium))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(dividerColor, lineWidth: 1))
                }

                // Card 1: Xguard Power & Schedule Guard
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: vm.travelModePauseReason != nil ? "pause.circle.fill" : "bolt.shield.fill")
                            .foregroundStyle(vm.travelModePauseReason != nil ? Color.orange : Color.green)
                        Text("Xguard Power & Schedule Guard")
                            .font(.subheadline.weight(.bold))
                        Spacer()
                        Text(vm.travelModePauseReason != nil
                            ? "Paused: \(vm.travelModePauseReason!)"
                            : "\(vm.isOnBatteryPower ? "Battery Power" : "AC Power") · \(vm.isHotspotOrConstrained ? "Hotspot / Low-Data" : "Standard Network")")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(vm.travelModePauseReason != nil ? Color.orange : .secondary)
                    }

                    Rectangle().fill(dividerColor.opacity(0.65)).frame(height: 1)

                    Toggle(isOn: Binding(
                        get: { vm.pauseOnBatteryOrHotspot },
                        set: { vm.setPauseOnBatteryOrHotspot($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Pause Xguard Updates on Battery / Hotspot")
                                .font(.subheadline.weight(.medium))
                            Text("Automatically defers scheduled & batch app updates when running on MacBook battery or iPhone hotspot.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    HStack(alignment: .center, spacing: 12) {
                        Toggle(isOn: Binding(
                            get: { vm.quietHoursEnabled },
                            set: { vm.setQuietHoursEnabled($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Quiet Hours (\(vm.quietStartHour):00–\(vm.quietEndHour):00)")
                                    .font(.subheadline.weight(.medium))
                                Text("Skip automatic background checks and updates during overnight quiet hours.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)

                        if vm.quietHoursEnabled {
                            Spacer()
                            HStack(spacing: 8) {
                                Picker("From", selection: Binding(
                                    get: { vm.quietStartHour },
                                    set: { vm.setQuietStartHour($0) }
                                )) {
                                    ForEach(0..<24, id: \.self) { h in
                                        Text(String(format: "%02d:00", h)).tag(h)
                                    }
                                }
                                .frame(width: 112)

                                Picker("To", selection: Binding(
                                    get: { vm.quietEndHour },
                                    set: { vm.setQuietEndHour($0) }
                                )) {
                                    ForEach(0..<24, id: \.self) { h in
                                        Text(String(format: "%02d:00", h)).tag(h)
                                    }
                                }
                                .frame(width: 102)
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))

                // Card 2: Battery Health & Hardware Specs (MacBooks / UPS)
                if hasBatt {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "battery.100.bolt")
                                .foregroundStyle(Color.green)
                            Text("Battery Health & Hardware Specs")
                                .font(.subheadline.weight(.bold))
                            Spacer()
                            if let r = report {
                                Text("Updated \(r.collectedAt)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Rectangle().fill(dividerColor.opacity(0.65)).frame(height: 1)

                        if let r = report {
                            let condTone: Color = r.condition.lowercased().contains("normal") ? .green : .orange
                            let maxCapStr = r.maxCapacityPercent.map { "\($0)%" } ?? "N/A"
                            let cycleStr = r.cycleCount.map { "\($0) cycles" } ?? "N/A"
                            let mahStr: String = {
                                if let f = r.fullChargeMah, let d = r.designCapacityMah {
                                    return "\(f) / \(d) mAh"
                                } else if let f = r.fullChargeMah {
                                    return "\(f) mAh"
                                }
                                return "N/A"
                            }()
                            let adapterStr = r.adapterWatts.map { "\($0)W USB-C" } ?? r.adapterName
                            let tempStr = r.temperatureC.map { String(format: "%.1f °C", $0) } ?? "N/A"

                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: wideLayout ? 3 : 2),
                                spacing: 10
                            ) {
                                powerSpecMetricTile(label: "Condition", value: r.condition, toneColor: condTone)
                                powerSpecMetricTile(label: "Max Capacity", value: maxCapStr, toneColor: .primary)
                                powerSpecMetricTile(label: "Cycle Count", value: cycleStr, toneColor: .primary)
                                powerSpecMetricTile(label: "Charge Capacity", value: mahStr, toneColor: .primary)
                                powerSpecMetricTile(label: "Power Source / Adapter", value: adapterStr, toneColor: r.externalConnected ? .green : .orange)
                                powerSpecMetricTile(label: "Battery Temperature", value: tempStr, toneColor: .primary)
                            }
                        } else {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Reading battery condition, cycle count & temperature...")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 8)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
                }

                // Card 3: Energy Mode, Sleep & Wake Controls (pmset)
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "slider.horizontal.3")
                            .foregroundStyle(Color.accentColor)
                        Text("Energy Mode, Sleep & Wake Controls")
                            .font(.subheadline.weight(.bold))
                        Spacer()
                        if vm.hasPendingPowerChanges {
                            Text("Pending edits — click Apply Power Changes")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.orange)
                        } else {
                            Text("Synced with macOS pmset")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Rectangle().fill(dividerColor.opacity(0.65)).frame(height: 1)

                    if report == nil && vm.isLoadingPower {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Reading pmset Battery & AC power profiles...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    } else {
                        let supportsAnyLowPower = hasBatt && (
                            vm.draftBatteryProfile.supportsPowerMode
                            || vm.draftBatteryProfile.supportsLowPowerMode
                            || vm.draftAcProfile.supportsPowerMode
                            || vm.draftAcProfile.supportsLowPowerMode
                        )
                        if supportsAnyLowPower {
                            HStack(spacing: 10) {
                                Text("Quick Low Power Rule")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Picker("", selection: Binding(
                                    get: { vm.currentLowPowerRuleIndex },
                                    set: { vm.applyLowPowerRulePreset($0) }
                                )) {
                                    Text("Never").tag(0)
                                    Text("Only on Battery").tag(1)
                                    Text("Only on Adapter").tag(2)
                                    Text("Always").tag(3)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                            }
                        }

                        if wideLayout && hasBatt {
                            HStack(alignment: .top, spacing: 12) {
                                powerProfileColumn(
                                    title: "On Battery",
                                    systemImage: "battery.50",
                                    accent: .orange,
                                    profile: $vm.draftBatteryProfile,
                                    isBatteryColumn: true
                                )
                                powerProfileColumn(
                                    title: "On Power Adapter",
                                    systemImage: "powerplug.fill",
                                    accent: .green,
                                    profile: $vm.draftAcProfile,
                                    isBatteryColumn: false
                                )
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 12) {
                                if hasBatt {
                                    powerProfileColumn(
                                        title: "On Battery",
                                        systemImage: "battery.50",
                                        accent: .orange,
                                        profile: $vm.draftBatteryProfile,
                                        isBatteryColumn: true
                                    )
                                }
                                powerProfileColumn(
                                    title: "On Power Adapter",
                                    systemImage: "powerplug.fill",
                                    accent: .green,
                                    profile: $vm.draftAcProfile,
                                    isBatteryColumn: false
                                )
                            }
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))

                // Card 4: 24-Hour Charge Log & Apple System Settings Shortcuts
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: hasBatt ? "chart.line.uptrend.xyaxis" : "gearshape.2.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(hasBatt ? "24-Hour Charge & Wake Log" : "macOS Power & Menu Bar Settings")
                            .font(.subheadline.weight(.bold))
                        Spacer()
                    }

                    Rectangle().fill(dividerColor.opacity(0.65)).frame(height: 1)

                    if hasBatt {
                        batteryHistoryChartView(points: report?.historyPoints ?? [])
                        Rectangle().fill(dividerColor.opacity(0.5)).frame(height: 1)
                    }

                    CenteredWrapLayout(spacing: 8, lineSpacing: 6) {
                        Button {
                            if let u = URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension") {
                                NSWorkspace.shared.open(u)
                            }
                        } label: {
                            Label("Apple Battery Settings (Optimized Charging)…", systemImage: "bolt.badge.checkmark")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))

                        Button {
                            if let u = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension") {
                                NSWorkspace.shared.open(u)
                            }
                        } label: {
                            Label("Menu Bar Options…", systemImage: "menubar.rectangle")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    }

                    Text("macOS reserves Optimized Battery Charging, 80% Charge Limit, and Menu Bar Battery Percentage for Apple System Settings.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
            }
            .padding(20)
        }
    }

    private func describePendingProfileDiff(label: String, draft: PmsetProfileSettings, original: PmsetProfileSettings, isBattery: Bool) -> [String] {
        var lines: [String] = []
        if draft.supportsPowerMode && draft.powerModeValue != original.powerModeValue {
            let modeLabel: (Int) -> String = { v in v == 1 ? "Low Power" : (v == 2 ? "High Power" : "Automatic") }
            lines.append("• \(label) — Energy Mode: \(modeLabel(original.powerModeValue)) → \(modeLabel(draft.powerModeValue))")
        } else if draft.supportsLowPowerMode && draft.lowPowerMode != original.lowPowerMode {
            lines.append("• \(label) — Low Power Mode: \(original.lowPowerMode ? "ON" : "OFF") → \(draft.lowPowerMode ? "ON" : "OFF")")
        }
        if draft.displaySleep != original.displaySleep {
            lines.append("• \(label) — Turn Display Off: \(formatSleepOptionLabel(original.displaySleep)) → \(formatSleepOptionLabel(draft.displaySleep))")
        }
        if draft.systemSleep != original.systemSleep {
            lines.append("• \(label) — System Sleep: \(formatSleepOptionLabel(original.systemSleep)) → \(formatSleepOptionLabel(draft.systemSleep))")
        }
        if draft.diskSleep != original.diskSleep {
            lines.append("• \(label) — Disk Sleep: \(formatSleepOptionLabel(original.diskSleep)) → \(formatSleepOptionLabel(draft.diskSleep))")
        }
        if isBattery && draft.supportsLessBright && draft.dimDisplayOnBattery != original.dimDisplayOnBattery {
            lines.append("• \(label) — Dim Display on Battery: \(original.dimDisplayOnBattery ? "ON" : "OFF") → \(draft.dimDisplayOnBattery ? "ON" : "OFF")")
        }
        if draft.wakeForNetwork != original.wakeForNetwork {
            lines.append("• \(label) — Wake for Network Access: \(original.wakeForNetwork ? "ON" : "OFF") → \(draft.wakeForNetwork ? "ON" : "OFF")")
        }
        if draft.supportsPowerNap && draft.powerNap != original.powerNap {
            lines.append("• \(label) — Power Nap: \(original.powerNap ? "ON" : "OFF") → \(draft.powerNap ? "ON" : "OFF")")
        }
        if draft.supportsGpuSwitch && draft.gpuSwitch != original.gpuSwitch {
            lines.append("• \(label) — Graphics Switching: \(original.gpuSwitch) → \(draft.gpuSwitch)")
        }
        return lines
    }

    private func confirmApplyPowerChanges() {
        guard let report = vm.powerReport, vm.hasPendingPowerChanges else { return }
        var changes: [String] = []
        if report.hasBattery {
            changes.append(contentsOf: describePendingProfileDiff(label: "On Battery", draft: vm.draftBatteryProfile, original: report.batteryProfile, isBattery: true))
        }
        changes.append(contentsOf: describePendingProfileDiff(label: "On Power Adapter", draft: vm.draftAcProfile, original: report.acProfile, isBattery: false))
        let summary = changes.isEmpty ? "Apply modified macOS pmset profile." : changes.joined(separator: "\n")

        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Apply macOS Power & Sleep Settings?"
        confirm.informativeText = "The following system power settings (pmset) will be modified on this Mac:\n\n\(summary)\n\nImpact: Changes sleep, display, wake, and energy behavior immediately across macOS. macOS will ask once for your administrator password."
        confirm.addButton(withTitle: "Apply Settings")
        confirm.addButton(withTitle: "Cancel")
        if confirm.runModal() == .alertFirstButtonReturn {
            vm.applyPowerChanges()
        }
    }

    @ViewBuilder
    private func myMacCubeFace(width: CGFloat) -> some View {
        let splitColumns = (width >= 860)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                CenteredWrapLayout(spacing: 8, lineSpacing: 7) {
                    Button {
                        vm.showCubeFace(.main)
                    } label: {
                        Label("Apps", systemImage: "chevron.left")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(vm.macSpecs?.modelTitle ?? "About My Mac")
                            .font(.headline)
                        Text(vm.macSpecs?.chipSummary ?? "Collecting hardware & software specifications...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        vm.loadMacSpecs()
                        vm.loadStartupApps()
                    } label: {
                        Label((vm.isLoadingMacSpecs || vm.isLoadingStartupApps) ? "Scanning..." : "Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    .disabled(vm.isLoadingMacSpecs || vm.isLoadingStartupApps)

                    Button {
                        vm.copyMacSpecsToClipboard()
                    } label: {
                        Label("Copy Specs", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                    .disabled(vm.macSpecs == nil)
                }

                if splitColumns {
                    HStack(alignment: .top, spacing: 16) {
                        myMacSpecsPane
                            .frame(maxWidth: .infinity, alignment: .topLeading)

                        Rectangle()
                            .fill(dividerColor)
                            .frame(width: 1)

                        VStack(alignment: .leading, spacing: 12) {
                            startupAppsCard
                            goldenSetupProfileCard
                            updateLogToggleCard
                        }
                        .frame(width: min(max(width * 0.41, 310), 430), alignment: .topLeading)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        myMacSpecsPane
                        Rectangle()
                            .fill(dividerColor)
                            .frame(height: 1)
                        startupAppsCard
                        Rectangle()
                            .fill(dividerColor)
                            .frame(height: 1)
                        goldenSetupProfileCard
                        updateLogToggleCard
                    }
                }
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private func macSpecSectionCard(title: String, systemImage: String, rows: [MacSpecRow]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.subheadline.weight(.bold))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Rectangle().fill(dividerColor.opacity(0.75)).frame(height: 1)

            ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                HStack(alignment: .top, spacing: 12) {
                    Text(row.label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 140, alignment: .leading)
                    Text(row.value)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                if idx < rows.count - 1 {
                    Rectangle().fill(dividerColor.opacity(0.5)).frame(height: 1)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
    }

    private var aboutCubeFace: some View {
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let buildNum = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1"
        #if arch(arm64)
        let hostArch = "Apple Silicon (arm64)"
        #else
        let hostArch = "Intel (x86_64)"
        #endif
        let repoUrl = "https://github.com/\(vm.currentSelfUpdateRepo())"

        return ScrollView {
            VStack(spacing: 16) {
                HStack {
                    Button {
                        vm.showCubeFace(.main)
                    } label: {
                        Label("Apps", systemImage: "chevron.left")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    Spacer()
                    Button {
                        vm.showCubeFace(.updates)
                    } label: {
                        Label("Update Xguard", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                }

                VStack(spacing: 12) {
                    if let iconPath = Bundle.main.path(forResource: "AppPreviewIcon", ofType: "png"),
                       let previewImg = NSImage(contentsOfFile: iconPath) {
                        Image(nsImage: previewImg)
                            .resizable()
                            .frame(width: 88, height: 88)
                            .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                    }

                    Text("Xguard")
                        .font(.system(size: 24, weight: .bold))

                    Text("Version \(appVer) (Build \(buildNum)) · \(hostArch) · Universal arm64 + x86_64")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)

                    Text("Native SwiftUI macOS updater & security guard. Inspects non-Apple apps, filters arm64/x86_64 packages accurately, verifies Apple Team ID & SHA-256 digests, and batches admin updates to minimize prompts.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 540)

                    VStack(spacing: 4) {
                        Text("“This app is dedicated to every cat, they know who they are”")
                            .font(.subheadline.italic())
                            .foregroundStyle(vm.isNightMode ? Color.white.opacity(0.90) : Color.primary.opacity(0.86))
                        Text("Made with love by RanX")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 2)

                    CenteredWrapLayout(spacing: 8, lineSpacing: 7) {
                        Button("GitHub Releases: \(vm.currentSelfUpdateRepo())") {
                            if let u = URL(string: repoUrl + "/releases") { NSWorkspace.shared.open(u) }
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightGreen, isNightMode: vm.isNightMode))
                    }
                    .padding(.top, 4)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: "hand.raised.fill")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                            Text("Privacy & Network Transparency")
                                .font(.caption.weight(.bold))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("• Zero Telemetry & Local Only: Xguard runs 100% locally with no analytics, tracking, passwords, or private tokens. Logs, backups, Team IDs, and your Trusted Agents list stay strictly on your Mac.")
                            Text("• Direct Provider Connections & Consent: To perform update checks and CVE audits, your Mac connects directly to Apple (gdmf.apple.com), Homebrew (formulae.brew.sh), app vendor feeds, public GitHub Releases (api.github.com), and OSV.dev (api.osv.dev for public global npm package names/versions when npm is present). By using Xguard, you understand and consent to these technical requests.")
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: 560, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(vm.isNightMode ? Color.white.opacity(0.04) : Color.black.opacity(0.03))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(dividerColor.opacity(0.75), lineWidth: 1)
                    )
                    .padding(.top, 4)

                    Text("Pure native SwiftUI & Core Animation — zero background Electron/Node overhead.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                .padding(24)
                .frame(maxWidth: 640)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(dividerColor, lineWidth: 1))
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private func dualLedPill(label: String, isActive: Bool?) -> some View {
        let greenOn = (isActive == true)
        let redOn = (isActive == false)
        let litGreen = Color(red: 0.08, green: 0.86, blue: 0.30)
        let dimGreen = Color(red: 0.08, green: 0.28, blue: 0.12)
        let litRed = Color(red: 0.98, green: 0.05, blue: 0.05)
        let dimRed = Color(red: 0.38, green: 0.05, blue: 0.05)
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                Circle()
                    .fill(greenOn ? litGreen : dimGreen)
                    .frame(width: 8.5, height: 8.5)
                    .overlay(Circle().stroke(Color.black.opacity(0.28), lineWidth: 0.5))
                    .shadow(color: greenOn ? litGreen.opacity(0.85) : Color.clear, radius: 3.5)
                Circle()
                    .fill(redOn ? litRed : dimRed)
                    .frame(width: 8.5, height: 8.5)
                    .overlay(Circle().stroke(Color.black.opacity(0.28), lineWidth: 0.5))
                    .shadow(color: redOn ? litRed.opacity(0.95) : Color.clear, radius: 4)
            }
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(vm.isNightMode ? Color.white.opacity(0.86) : Color.primary.opacity(0.78))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(vm.isNightMode ? Color.white.opacity(0.07) : Color.black.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(dividerColor.opacity(0.6), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func securityLedDisplay(label: String, isActive: Bool?, detail: String) -> some View {
        dualLedPill(label: label, isActive: isActive)
            .help(detail)
    }

    @ViewBuilder
    private func securityLedLinkButton(label: String, isActive: Bool?, detail: String, settingsUrl: String) -> some View {
        Button {
            if let u = URL(string: settingsUrl) {
                NSWorkspace.shared.open(u)
            }
        } label: {
            dualLedPill(label: label, isActive: isActive)
        }
        .buttonStyle(.plain)
        .help(detail + " — Click to open \(label) settings")
    }

    private func snapshotMetaLine(_ snap: ApfsSnapshotItem) -> String {
        var parts: [String] = [snap.volume]
        if let d = snap.diskId, !d.isEmpty { parts.append(d) }
        if let x = snap.xid, !x.isEmpty { parts.append("XID " + x) }
        if let p = snap.purgeable, !p.isEmpty { parts.append("Purgeable: " + p) }
        return parts.joined(separator: " · ")
    }

    private func confirmDeleteAllSnapshots(count: Int) {
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Delete All \(count) APFS Local Snapshot(s)?"
        confirm.informativeText = "Action: Permanently removes all \(count) non-sealed local Time Machine and APFS snapshots via tmutil/diskutil.\n\nImpact: Purgeable disk space will be reclaimed, and local snapshot rollback points before this moment will no longer be recoverable. Sealed macOS system boot snapshots stay untouched."
        confirm.addButton(withTitle: "Delete All Snapshots")
        confirm.addButton(withTitle: "Cancel")
        if confirm.runModal() == .alertFirstButtonReturn {
            vm.deleteAllApfsSnapshots()
        }
    }

    private func confirmDeleteSnapshot(_ snap: ApfsSnapshotItem) {
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Delete APFS Local Snapshot?"
        confirm.informativeText = "Snapshot: \(snap.name)\nVolume: \(snap.diskId ?? snap.volume) (\(snap.dateLabel))\n\nImpact: Permanently removes this local rollback snapshot to free purgeable space. Files backed up exclusively inside this local APFS snapshot cannot be restored from it afterward."
        confirm.addButton(withTitle: "Delete Snapshot")
        confirm.addButton(withTitle: "Cancel")
        if confirm.runModal() == .alertFirstButtonReturn {
            vm.deleteApfsSnapshot(snap)
        }
    }

    @ViewBuilder
    private func snapshotRowView(_ snap: ApfsSnapshotItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: snap.isProtectedOS ? "lock.shield.fill" : "clock.arrow.circlepath")
                .foregroundStyle(snap.isProtectedOS ? Color.secondary : Color.blue)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(snap.name)
                    .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(snapshotMetaLine(snap))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()

            Text(snap.dateLabel)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)

            if snap.isProtectedOS {
                Text("Sealed OS")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.14)))
                    .help("Active macOS Sealed System Snapshot (SIP-protected by Apple)")
            } else {
                Button(vm.deletingSnapshotId == snap.id ? "Deleting..." : "Delete") {
                    confirmDeleteSnapshot(snap)
                }
                .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                .disabled(vm.isDeletingSnapshot)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func confirmRestoreBackup(_ backup: BackupBundleItem) {
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Restore \(backup.appDisplayName) v\(backup.versionLabel)?"
        confirm.informativeText = "Target: \(backup.targetRestorePath)\nSaved on: \(backup.dateLabel) (\(backup.sizeLabel))\n\nImpact: Replaces the current application version in /Applications with this older saved copy (zero password prompts if user-owned)."
        confirm.addButton(withTitle: "Restore Previous Version")
        confirm.addButton(withTitle: "Cancel")
        if confirm.runModal() == .alertFirstButtonReturn {
            vm.restoreBackup(backup)
        }
    }

    private func confirmDeleteBackup(_ backup: BackupBundleItem) {
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Delete App Backup?"
        confirm.informativeText = "Backup: \(backup.appDisplayName) v\(backup.versionLabel) (\(backup.sizeLabel))\n\nImpact: Permanently removes this saved rollback copy from disk. The installed app in /Applications is untouched, but 1-click rollback to this version will no longer be available."
        confirm.addButton(withTitle: "Delete Backup")
        confirm.addButton(withTitle: "Cancel")
        if confirm.runModal() == .alertFirstButtonReturn {
            vm.deleteBackup(backup)
        }
    }

    private func confirmDeleteAllBackups(count: Int) {
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Delete All \(count) App Backup(s)?"
        confirm.informativeText = "Action: Clears ~/.config/sequoiaguard/backups permanently.\n\nImpact: Frees reclaimed disk space immediately; installed apps in /Applications stay untouched, but previous versions cannot be rolled back afterward."
        confirm.addButton(withTitle: "Clean All Backups")
        confirm.addButton(withTitle: "Cancel")
        if confirm.runModal() == .alertFirstButtonReturn {
            vm.deleteAllBackups()
        }
    }

    @ViewBuilder
    private var backupsHeaderBar: some View {
        CenteredWrapLayout(spacing: 8, lineSpacing: 7) {
            Button {
                vm.showCubeFace(.main)
            } label: {
                Label("Apps", systemImage: "chevron.left")
            }
            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

            VStack(alignment: .leading, spacing: 2) {
                Text("Backups & APFS Local Snapshots")
                    .font(.headline)
                Text("Restore previous .app versions or reclaim space from local Time Machine & APFS snapshots — both visible below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Button {
                vm.loadBackups()
                vm.loadApfsSnapshots()
            } label: {
                Label((vm.isLoadingBackups || vm.isLoadingSnapshots) ? "Scanning..." : "Refresh All", systemImage: "arrow.clockwise")
            }
            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
            .disabled(vm.isLoadingBackups || vm.isLoadingSnapshots || vm.isRestoringBackup || vm.isDeletingSnapshot)
        }
    }

    @ViewBuilder
    private func backupRowView(_ backup: BackupBundleItem) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: AppIconCache.shared.icon(forFile: backup.backupPath))
                .resizable()
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(backup.appDisplayName) · v\(backup.versionLabel)")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text("\(backup.bundleName) -> \(backup.targetRestorePath)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()

            Text("\(backup.dateLabel) · \(backup.sizeLabel)")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)

            Button(vm.activeBackupId == backup.id ? "Working..." : "Restore") {
                confirmRestoreBackup(backup)
            }
            .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
            .disabled(vm.isRestoringBackup)

            Button("Delete") {
                confirmDeleteBackup(backup)
            }
            .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
            .disabled(vm.isRestoringBackup)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func backupsCubeFace(width: CGFloat) -> some View {
        let deletableCount = vm.apfsSnapshots.filter { !$0.isProtectedOS }.count
        let isNarrow = (width < 760)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                backupsHeaderBar

                // Section 1: App Rollback Backups
                VStack(alignment: .leading, spacing: 0) {
                    let rollbackTitle = HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.2.circlepath")
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("App Rollback Backups (\(vm.backupItems.count))")
                                .font(.subheadline.weight(.bold))
                            Text(vm.backupStatusNote ?? "Saved in ~/.config/sequoiaguard/backups · auto-keeping newest 2 per app")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    let rollbackActions = HStack(spacing: 7) {
                        Button {
                            vm.toggleAutoPruneBackups()
                        } label: {
                            Label(vm.autoPruneBackups ? "Auto-Keep 2: ON" : "Auto-Keep 2: OFF", systemImage: "tray.2")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: vm.autoPruneBackups ? .lightGreen : .neutralGrey, isNightMode: vm.isNightMode))
                        .help("Automatically keep only the newest 2 backups per app to save SSD space")

                        Button {
                            vm.loadBackups()
                        } label: {
                            Label(vm.isLoadingBackups ? "Scanning..." : "Refresh", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                        .disabled(vm.isLoadingBackups || vm.isRestoringBackup)

                        Button {
                            confirmDeleteAllBackups(count: vm.backupItems.count)
                        } label: {
                            Label("Clean All (\(vm.backupItems.count))", systemImage: "trash")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                        .disabled(vm.isLoadingBackups || vm.isRestoringBackup || vm.backupItems.isEmpty)
                    }

                    Group {
                        if isNarrow {
                            VStack(alignment: .leading, spacing: 8) {
                                rollbackTitle
                                rollbackActions
                            }
                        } else {
                            HStack(spacing: 10) {
                                rollbackTitle
                                Spacer(minLength: 8)
                                rollbackActions
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    Rectangle().fill(dividerColor.opacity(0.75)).frame(height: 1)

                    if vm.isLoadingBackups && vm.backupItems.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Scanning saved backups in ~/.config/sequoiaguard/backups...")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 22)
                    } else if vm.backupItems.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.2.circlepath")
                                .foregroundStyle(.secondary)
                            Text("No app backups yet — previous .app versions are archived automatically whenever Xguard updates an app.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(16)
                    } else {
                        ForEach(vm.backupItems) { backup in
                            backupRowView(backup)
                            if backup.id != vm.backupItems.last?.id {
                                Rectangle().fill(dividerColor.opacity(0.65)).frame(height: 1)
                            }
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))

                if let disk = vm.diskSpaceInfo {
                    Rectangle()
                        .fill(dividerColor)
                        .frame(height: 1)

                    storageUsageCard(disk)
                }

                Rectangle()
                    .fill(dividerColor)
                    .frame(height: 1)

                // Section 2: APFS Local Snapshots
                VStack(alignment: .leading, spacing: 0) {
                    let apfsTitle = HStack(spacing: 10) {
                        Image(systemName: "internaldrive")
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("APFS Local Snapshots (\(vm.apfsSnapshots.count))")
                                .font(.subheadline.weight(.bold))
                            Text(vm.apfsStatusNote ?? "Local Time Machine & APFS snapshots on / and /System/Volumes/Data")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    let apfsActions = HStack(spacing: 7) {
                        Button {
                            vm.loadApfsSnapshots()
                        } label: {
                            Label(vm.isLoadingSnapshots ? "Scanning..." : "Refresh", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                        .disabled(vm.isLoadingSnapshots || vm.isDeletingSnapshot)

                        Button {
                            confirmDeleteAllSnapshots(count: deletableCount)
                        } label: {
                            Label(vm.isDeletingSnapshot ? "Deleting..." : "Delete All (\(deletableCount))", systemImage: "trash")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                        .disabled(vm.isLoadingSnapshots || vm.isDeletingSnapshot || deletableCount == 0)
                    }

                    Group {
                        if isNarrow {
                            VStack(alignment: .leading, spacing: 8) {
                                apfsTitle
                                apfsActions
                            }
                        } else {
                            HStack(spacing: 10) {
                                apfsTitle
                                Spacer(minLength: 8)
                                apfsActions
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    Rectangle().fill(dividerColor.opacity(0.75)).frame(height: 1)

                    if vm.isLoadingSnapshots && vm.apfsSnapshots.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Listing APFS snapshots on / and /System/Volumes/Data...")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 22)
                    } else if vm.apfsSnapshots.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "internaldrive")
                                .foregroundStyle(.secondary)
                            Text("No APFS local snapshots found consuming purgeable space.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(16)
                    } else {
                        ForEach(vm.apfsSnapshots) { snap in
                            snapshotRowView(snap)
                            if snap.id != vm.apfsSnapshots.last?.id {
                                Rectangle().fill(dividerColor.opacity(0.65)).frame(height: 1)
                            }
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private func storageUsageCard(_ disk: DiskSpaceInfo) -> some View {
        let barColors: [Color] = {
            if disk.usedFraction >= 0.90 {
                return [Color(red: 0.96, green: 0.34, blue: 0.26), Color(red: 0.78, green: 0.14, blue: 0.14)]
            } else if disk.usedFraction >= 0.75 {
                return [Color(red: 0.98, green: 0.66, blue: 0.18), Color(red: 0.86, green: 0.44, blue: 0.06)]
            } else {
                return [Color(red: 0.24, green: 0.78, blue: 0.44), Color(red: 0.09, green: 0.56, blue: 0.28)]
            }
        }()
        let accentStatusColor: Color = disk.usedFraction >= 0.90 ? .red : (disk.usedFraction >= 0.75 ? .orange : .green)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.fill")
                    .foregroundStyle(accentStatusColor)
                Text("\(disk.volumeName) Storage")
                    .font(.subheadline.weight(.bold))
                Spacer()
                Text("\(disk.percentLabel) used · \(disk.availableLabel) free")
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(accentStatusColor)
            }

            GeometryReader { geo in
                let w = max(geo.size.width, 1)
                let fillW = max(w * CGFloat(min(1.0, max(0.03, disk.usedFraction))), 8)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(vm.isNightMode ? Color.white.opacity(0.09) : Color.black.opacity(0.07))
                    Capsule(style: .continuous)
                        .fill(LinearGradient(colors: barColors, startPoint: .leading, endPoint: .trailing))
                        .frame(width: fillW)
                        .animation(.easeOut(duration: 0.3), value: disk.usedFraction)
                }
                .clipShape(Capsule(style: .continuous))
            }
            .frame(height: 10)

            HStack {
                Text("Used: \(disk.usedLabel) of \(disk.totalLabel)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Available: \(disk.availableLabel)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
    }

    private func confirmDeleteLaunchAgent(_ agent: LaunchAgentEntry) {
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Permanently Remove Background Agent?"
        confirm.informativeText = "Agent: \(agent.label) (\(agent.scope))\nPlist: \(agent.plistPath)\nExecutable: \(agent.programPath ?? "None declared")\nClassification: \(agent.riskLevel.rawValue) — \(agent.riskReason)\n\nImpact: Unloads the service via launchctl and permanently deletes its .plist file. Background features for this vendor app will stop running until reinstalled.\(agent.requiresAdmin ? " macOS will ask for your administrator password." : "")"
        confirm.addButton(withTitle: "Delete Agent Plist")
        confirm.addButton(withTitle: "Cancel")
        if confirm.runModal() == .alertFirstButtonReturn {
            vm.deleteLaunchAgent(agent)
        }
    }

    private func confirmToggleLaunchAgent(_ agent: LaunchAgentEntry) {
        let pausing = agent.isEnabled
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = pausing
            ? "Pause Background Agent '\(agent.label)'?"
            : "Re-enable Background Agent '\(agent.label)'?"
        confirm.informativeText = pausing
            ? "Scope: \(agent.scope)\nExecutable: \(agent.programPath ?? agent.plistPath)\n\nImpact: Disables and unloads this service via launchctl. Companion features (such as cloud drive sync, VPN, or hardware helpers) will stop until you click Enable.\(agent.requiresAdmin ? " macOS will ask for your administrator password." : "")"
            : "Scope: \(agent.scope)\nExecutable: \(agent.programPath ?? agent.plistPath)\n\nImpact: Re-enables and starts this background service via launchctl.\(agent.requiresAdmin ? " macOS will ask for your administrator password." : "")"
        confirm.addButton(withTitle: pausing ? "Pause Agent" : "Enable Agent")
        confirm.addButton(withTitle: "Cancel")
        if confirm.runModal() == .alertFirstButtonReturn {
            vm.toggleLaunchAgent(agent)
        }
    }

    private func confirmTrustLaunchAgent(_ agent: LaunchAgentEntry) {
        let confirm = NSAlert()
        confirm.alertStyle = agent.isUserTrusted ? .informational : .warning
        if agent.isUserTrusted {
            confirm.messageText = "Remove '\(agent.label)' from Trusted List?"
            confirm.informativeText = "Executable: \(agent.programPath ?? agent.plistPath)\n\nImpact: Xguard will re-evaluate this agent's path and Apple Team ID normally on refresh."
            confirm.addButton(withTitle: "Remove Trust")
        } else {
            let teamDisplay = agent.teamIdentifier ?? "None / Ad-hoc"
            confirm.messageText = "Trust Background Agent '\(agent.label)'?"
            confirm.informativeText = "Plist: \(agent.plistPath)\nExecutable: \(agent.programPath ?? "Unknown")\nSigning Team ID: \(teamDisplay)\nCurrent Flag: \(agent.riskReason)\n\nImpact: Moves this agent into your Trusted Agents list (green TRUSTED badge) so it no longer triggers warnings. Xguard will still automatically re-flag it if the executable disappears or changes."
            confirm.addButton(withTitle: "Add to Trusted List")
        }
        confirm.addButton(withTitle: "Cancel")
        if confirm.runModal() == .alertFirstButtonReturn {
            if agent.isUserTrusted {
                vm.untrustLaunchAgent(agent)
            } else {
                vm.trustLaunchAgent(agent)
            }
        }
    }

    @ViewBuilder
    private var agentsHeaderBar: some View {
        CenteredWrapLayout(spacing: 8, lineSpacing: 7) {
            Button {
                vm.showCubeFace(.main)
            } label: {
                Label("Apps", systemImage: "chevron.left")
            }
            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

            VStack(alignment: .leading, spacing: 2) {
                Text("Login Items & LaunchAgents")
                    .font(.headline)
                Text(vm.agentsStatusNote ?? "KnockKnock-style check: non-Apple LaunchAgents & LaunchDaemons scored by signature and path.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Button {
                vm.loadLaunchAgents()
            } label: {
                Label(vm.isLoadingAgents ? "Scanning..." : "Refresh", systemImage: "arrow.clockwise")
            }
            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
            .disabled(vm.isLoadingAgents || vm.activeAgentId != nil)
        }
    }

    private func countForAgentFilter(_ mode: AgentFilterMode) -> Int {
        switch mode {
        case .all: return vm.launchAgents.count
        case .attention: return vm.launchAgents.filter { $0.riskLevel == .suspicious || $0.riskLevel == .review }.count
        case .orphaned: return vm.launchAgents.filter { $0.isOrphaned }.count
        case .trusted: return vm.launchAgents.filter { $0.isUserTrusted }.count
        case .active: return vm.launchAgents.filter { $0.isEnabled }.count
        }
    }

    private var filteredLaunchAgents: [LaunchAgentEntry] {
        switch vm.agentFilterMode {
        case .all: return vm.launchAgents
        case .attention: return vm.launchAgents.filter { $0.riskLevel == .suspicious || $0.riskLevel == .review }
        case .orphaned: return vm.launchAgents.filter { $0.isOrphaned }
        case .trusted: return vm.launchAgents.filter { $0.isUserTrusted }
        case .active: return vm.launchAgents.filter { $0.isEnabled }
        }
    }

    @ViewBuilder
    private func agentRowView(_ agent: LaunchAgentEntry) -> some View {
        let riskColor: Color = {
            switch agent.riskLevel {
            case .suspicious: return .red
            case .review: return .orange
            case .orphaned: return .orange
            case .xguard: return Color.accentColor
            case .trusted: return agent.isEnabled ? .green : .secondary
            case .verified: return agent.isEnabled ? .green : .secondary
            }
        }()

        HStack(spacing: 12) {
            Circle()
                .fill(riskColor)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(agent.label)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    Text(agent.riskLevel.rawValue)
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .foregroundStyle(riskColor)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(riskColor.opacity(vm.isNightMode ? 0.18 : 0.12))
                        )

                    if !agent.isEnabled {
                        Text("PAUSED")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if agent.runAtLoad {
                        Text("RunAtLoad")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("\(agent.riskReason) · \(agent.scope)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(agent.riskLevel == .suspicious ? .red : ((agent.riskLevel == .review || agent.riskLevel == .orphaned) ? .orange : (agent.riskLevel == .trusted ? .green : .secondary)))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(agent.programPath ?? agent.plistPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()

            Button("Reveal") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: agent.plistPath)])
            }
            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
            .help("Reveal \(agent.plistPath) in Finder")

            if !agent.isSelfXguard {
                if !agent.isOrphaned && (agent.isUserTrusted || agent.riskLevel == .review || agent.riskLevel == .suspicious) {
                    Button(agent.isUserTrusted ? "Untrust" : "Trust") {
                        confirmTrustLaunchAgent(agent)
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: agent.isUserTrusted ? .neutralGrey : .lightGreen, isNightMode: vm.isNightMode))
                    .disabled(vm.activeAgentId != nil)
                    .help(agent.isUserTrusted
                        ? "Remove \(agent.label) from your Trusted Agents allowlist"
                        : "Validate and place \(agent.label) into your Trusted Agents allowlist")
                }

                Button(vm.activeAgentId == agent.id ? "Working..." : (agent.isEnabled ? "Pause" : "Enable")) {
                    confirmToggleLaunchAgent(agent)
                }
                .buttonStyle(SoftActionButtonStyle(tone: agent.isEnabled ? .neutralGrey : .lightGreen, isNightMode: vm.isNightMode))
                .disabled(vm.activeAgentId != nil)

                if agent.isOrphaned || !agent.isEnabled || agent.riskLevel == .suspicious || agent.riskLevel == .review {
                    Button("Delete") {
                        confirmDeleteLaunchAgent(agent)
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                    .disabled(vm.activeAgentId != nil)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var agentsCubeFace: some View {
        let displayed = filteredLaunchAgents
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                agentsHeaderBar

                if !vm.launchAgents.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(AgentFilterMode.allCases) { mode in
                                let selected = (vm.agentFilterMode == mode)
                                Button {
                                    vm.agentFilterMode = mode
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(mode.rawValue)
                                        Text("(\(countForAgentFilter(mode)))")
                                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                                    }
                                    .font(.caption.weight(selected ? .bold : .medium))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .foregroundStyle(selected ? (vm.isNightMode ? Color.white : Color.accentColor) : Color.secondary)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(selected ? Color.accentColor.opacity(vm.isNightMode ? 0.25 : 0.14) : (vm.isNightMode ? Color.white.opacity(0.06) : Color.black.opacity(0.05)))
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if vm.isLoadingAgents && vm.launchAgents.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Scanning ~/Library/LaunchAgents, /Library/LaunchAgents & /Library/LaunchDaemons...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 36)
                } else if vm.launchAgents.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "bolt.shield")
                            .font(.system(size: 32))
                            .foregroundStyle(.secondary)
                        Text("No Third-Party LaunchAgents Found")
                            .font(.headline)
                        Text("Apple system services (com.apple.*) are excluded to keep this audit clean and safe.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(28)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
                } else if displayed.isEmpty {
                    VStack(spacing: 8) {
                        Text("No items match the '\(vm.agentFilterMode.rawValue)' filter.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("Show All Agents") {
                            vm.agentFilterMode = .all
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
                } else {
                    VStack(spacing: 0) {
                        ForEach(displayed) { agent in
                            agentRowView(agent)
                            if agent.id != displayed.last?.id {
                                Rectangle().fill(dividerColor.opacity(0.65)).frame(height: 1)
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
                }
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private var compactHeaderToggleButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                vm.toggleCompactHeader()
            }
        } label: {
            Label(vm.isCompactHeader ? "Expand" : "Compact", systemImage: vm.isCompactHeader ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
                .font(.caption.weight(.semibold))
        }
        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
        .help(vm.isCompactHeader ? "Expand hero header" : "Collapse header into slim bar for MacBook screens")
    }

    @ViewBuilder
    private var dashboardHeroHeader: some View {
        if vm.isCompactHeader {
            HStack(spacing: 8) {
                if let iconPath = Bundle.main.path(forResource: "AppPreviewIcon", ofType: "png"),
                   let headerIcon = NSImage(contentsOfFile: iconPath) {
                    Button {
                        vm.showCubeFace(.about, toggleIfSame: true)
                    } label: {
                        Image(nsImage: headerIcon)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 24, height: 24)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Rotate to About Xguard")
                }
                Text("Xguard")
                    .font(.headline.bold())
                    .help(vm.statusMessage)
                Button {
                    vm.showCubeFace(.about, toggleIfSame: true)
                } label: {
                    Label("About", systemImage: "info.circle")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(SoftActionButtonStyle(
                    tone: vm.activeCubeFace == .about ? .lightBlue : .contrastGrey,
                    isNightMode: vm.isNightMode
                ))
                .help("Rotate to About Xguard")
                Spacer(minLength: 4)
                compactHeaderToggleButton
            }
        } else {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 6) {
                    if let iconPath = Bundle.main.path(forResource: "AppPreviewIcon", ofType: "png"),
                       let headerIcon = NSImage(contentsOfFile: iconPath) {
                        Button {
                            vm.showCubeFace(.about, toggleIfSame: true)
                        } label: {
                            Image(nsImage: headerIcon)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 68, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                                        .stroke(vm.activeCubeFace == .about ? Color.accentColor : Color.primary.opacity(0.16), lineWidth: vm.activeCubeFace == .about ? 1.5 : 1)
                                )
                                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                        }
                        .buttonStyle(.plain)
                        .help("Rotate to About Xguard")
                    }
                    HStack(spacing: 6) {
                        Text("Xguard")
                            .font(.title2.bold())
                            .help(vm.statusMessage)
                        Button {
                            vm.showCubeFace(.about, toggleIfSame: true)
                        } label: {
                            Label("About", systemImage: "info.circle")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(SoftActionButtonStyle(
                            tone: vm.activeCubeFace == .about ? .lightBlue : .contrastGrey,
                            isNightMode: vm.isNightMode
                        ))
                        .help("Rotate to About Xguard")
                    }
                }
                .frame(maxWidth: .infinity)
                compactHeaderToggleButton
            }
        }
    }

    @ViewBuilder
    private var dashboardLedStrip: some View {
        CenteredWrapLayout(spacing: 7, lineSpacing: 6) {
            securityLedLinkButton(
                label: "Firewall",
                isActive: vm.firewallEnabled,
                detail: vm.firewallDetail,
                settingsUrl: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall"
            )
            securityLedLinkButton(
                label: "Stealth",
                isActive: vm.stealthEnabled,
                detail: vm.stealthDetail,
                settingsUrl: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall"
            )
            securityLedLinkButton(
                label: "FileVault",
                isActive: vm.fileVaultEnabled,
                detail: vm.fileVaultDetail,
                settingsUrl: "x-apple.systempreferences:com.apple.preference.security?FDE"
            )
            securityLedDisplay(label: "Gatekeeper", isActive: vm.gatekeeperEnabled, detail: vm.gatekeeperDetail)
            securityLedDisplay(label: "XProtect", isActive: vm.xprotectEnabled, detail: vm.xprotectDetail)
            securityLedDisplay(label: "SIP", isActive: vm.sipEnabled, detail: vm.sipDetail)
        }
    }

    @ViewBuilder
    private var hiddenFoldersInfoPopover: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Hidden Folders (Finder)", systemImage: "eye.fill")
                .font(.subheadline.weight(.semibold))
            Text("Shows or hides hidden system files and dotfiles in Finder (such as ~/Library, .ssh, .zshrc, and .git).")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Applies immediately by updating Finder's AppleShowAllFiles preference and restarting Finder — zero password prompts.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 265)
    }

    @ViewBuilder
    private var halfSnapInfoPopover: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Half Snap (Window Tiling)", systemImage: "rectangle.split.2x1")
                .font(.subheadline.weight(.semibold))
            Text("Enables edge drag-to-snap on macOS 15+: drag any window to the left or right screen edge to tile it to 50% of your display.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Applies immediately to macOS WindowManager & Dock settings — zero password prompts.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 265)
    }

    @ViewBuilder
    private var dashboardToolbarRow: some View {
        let hasUpdatableApps = vm.items.contains(where: { vm.canAutoUpdate($0) })
        CenteredWrapLayout(spacing: 7, lineSpacing: 6) {
            Toggle(isOn: Binding(
                get: { vm.showHiddenFinderFiles },
                set: { vm.setShowHiddenFinderFiles($0) }
            )) {
                Text("Hidden Folders")
                    .font(.system(size: 12, weight: .semibold))
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(vm.isTogglingHiddenFiles)
            .onHover { hovering in
                hiddenHoverWork?.cancel()
                if hovering {
                    let item = DispatchWorkItem { showHiddenHover = true }
                    hiddenHoverWork = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: item)
                } else {
                    showHiddenHover = false
                }
            }
            .popover(isPresented: $showHiddenHover, arrowEdge: .bottom) {
                hiddenFoldersInfoPopover
            }

            Toggle(isOn: Binding(
                get: { vm.edgeSnapEnabled },
                set: { vm.setEdgeSnapEnabled($0) }
            )) {
                Text("Half Snap")
                    .font(.system(size: 12, weight: .semibold))
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(vm.isTogglingEdgeSnap)
            .onHover { hovering in
                halfSnapHoverWork?.cancel()
                if hovering {
                    let item = DispatchWorkItem { showHalfSnapHover = true }
                    halfSnapHoverWork = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: item)
                } else {
                    showHalfSnapHover = false
                }
            }
            .popover(isPresented: $showHalfSnapHover, arrowEdge: .bottom) {
                halfSnapInfoPopover
            }

            Button {
                vm.showCubeFace(.backups, toggleIfSame: true)
            } label: {
                Label("Backups", systemImage: "clock.arrow.2.circlepath")
            }
            .buttonStyle(SoftActionButtonStyle(
                tone: vm.activeCubeFace == .backups ? .lightBlue : .neutralGrey,
                isNightMode: vm.isNightMode
            ))
            .help("Rotate to App Rollback Backups & APFS Local Snapshots")

            Button {
                vm.showCubeFace(.agents, toggleIfSame: true)
            } label: {
                Label("Agents", systemImage: "gearshape.2.fill")
            }
            .buttonStyle(SoftActionButtonStyle(
                tone: vm.activeCubeFace == .agents ? .lightBlue : .neutralGrey,
                isNightMode: vm.isNightMode
            ))
            .help("Rotate to Login Items & LaunchAgents Inspector")

            Button {
                vm.showCubeFace(.updates, toggleIfSame: true)
            } label: {
                Label(vm.pendingReleaseVer != nil ? "Update Xguard!" : "Update Xguard", systemImage: "shield.lefthalf.filled")
            }
            .buttonStyle(SoftActionButtonStyle(
                tone: vm.activeCubeFace == .updates || vm.activeCubeFace == .audit || vm.pendingReleaseVer != nil ? .lightBlue : .neutralGrey,
                isNightMode: vm.isNightMode
            ))
            .help("Rotate to Update Xguard & Security Audit Export (⌘U)")

            Button {
                vm.showCubeFace(.myMac, toggleIfSame: true)
            } label: {
                Image(systemName: vm.macSpecs?.isPortableMac == true ? "laptopcomputer" : "desktopcomputer")
                    .accessibilityLabel("My Mac")
            }
            .buttonStyle(SoftActionButtonStyle(
                tone: vm.activeCubeFace == .myMac ? .lightBlue : .neutralGrey,
                isNightMode: vm.isNightMode
            ))
            .help("My Mac — Hardware & Software Specs, Startup Apps (Login Items), Golden Setup Profile & Live Log")

            Button {
                vm.toggleNightMode()
            } label: {
                Image(systemName: vm.isNightMode ? "sun.max.fill" : "moon.fill")
                    .accessibilityLabel(vm.isNightMode ? "Day Mode" : "Night Mode")
            }
            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
            .help(vm.isNightMode ? "Switch to Day Mode (light appearance)" : "Switch to Night Mode (dark appearance)")

            Button {
                vm.scanDependencies(forceRefresh: true)
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
            .disabled(vm.isScanning || vm.isUpdating)
            .help("Empty caches and re-scan /Applications & update feeds")

            Button {
                vm.showCubeFace(.power, toggleIfSame: true)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: vm.travelModePauseReason != nil
                        ? (vm.isWithinQuietHours() ? "moon.zzz.fill" : "battery.25")
                        : "battery.100.bolt")
                    if let pct = vm.liveBatteryPercent {
                        Text("\(pct)%")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                    }
                }
                .accessibilityLabel("Power & Battery Control")
            }
            .buttonStyle(SoftActionButtonStyle(
                tone: vm.activeCubeFace == .power
                    ? .lightBlue
                    : (vm.travelModePauseReason != nil
                        ? .lightOrange
                        : ((vm.pauseOnBatteryOrHotspot || vm.quietHoursEnabled) ? .lightGreen : .neutralGrey)),
                isNightMode: vm.isNightMode
            ))
            .help(vm.travelModePauseReason != nil
                ? "Power & Battery Control (Paused: \(vm.travelModePauseReason!)) — Click to open MacBook Power & Battery 3D panel"
                : "Power & Battery Control — Open MacBook Power, Sleep, Health & Schedule Guard 3D panel")

            Button {
                if vm.activeCubeFace != .main { vm.showCubeFace(.main) }
                vm.updateAll()
            } label: {
                Label(vm.isUpdating ? "Updating..." : "Update All", systemImage: "arrow.down.circle.fill")
            }
            .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
            .disabled(vm.isScanning || vm.isUpdating || !hasUpdatableApps)
        }
    }

    @ViewBuilder
    private var batchUpdateProgressBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(vm.batchUpdateTotal > 0 ? vm.batchUpdateLabel : vm.statusMessage)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if vm.batchUpdateTotal > 0 {
                    Text("\(vm.batchUpdateCurrent) / \(vm.batchUpdateTotal)")
                        .font(.system(.caption, design: .monospaced).weight(.bold))
                        .foregroundStyle(vm.isNightMode ? Color(red: 0.74, green: 0.89, blue: 1.00) : Color(red: 0.08, green: 0.35, blue: 0.72))
                }
            }
            GradientRoundProgressBar(
                progress: vm.batchUpdateTotal > 0
                    ? Double(vm.batchUpdateCurrent) / Double(max(vm.batchUpdateTotal, 1))
                    : nil,
                isNightMode: vm.isNightMode,
                height: 8
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(vm.isNightMode ? Color(red: 0.16, green: 0.31, blue: 0.52).opacity(0.28) : Color(red: 0.85, green: 0.93, blue: 1.00).opacity(0.55))
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: vm.isCompactHeader ? 6 : 10) {
                dashboardHeroHeader
                dashboardLedStrip
                dashboardToolbarRow
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14)
            .padding(.vertical, vm.isCompactHeader ? 8 : 12)
            .background(headerBg)

            Rectangle()
                .fill(dividerColor)
                .frame(height: 1)

            if vm.isUpdating {
                batchUpdateProgressBar
                Rectangle()
                    .fill(dividerColor.opacity(0.7))
                    .frame(height: 1)
            }

            GeometryReader { geo in
                ZStack {
                    if vm.activeCubeFace == .main {
                        mainAppsFace(width: geo.size.width)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .background(bodyBg)
                            .allowsHitTesting(vm.activeCubeFace == .main)
                            .transition(.cubeTurn(width: geo.size.width, forward: vm.cubeForward))
                    } else if vm.activeCubeFace == .backups {
                        backupsCubeFace(width: geo.size.width)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .background(bodyBg)
                            .allowsHitTesting(vm.activeCubeFace == .backups)
                            .transition(.cubeTurn(width: geo.size.width, forward: vm.cubeForward))
                    } else if vm.activeCubeFace == .agents {
                        agentsCubeFace
                            .frame(width: geo.size.width, height: geo.size.height)
                            .background(bodyBg)
                            .allowsHitTesting(vm.activeCubeFace == .agents)
                            .transition(.cubeTurn(width: geo.size.width, forward: vm.cubeForward))
                    } else if vm.activeCubeFace == .updates {
                        updatesCubeFace
                            .frame(width: geo.size.width, height: geo.size.height)
                            .background(bodyBg)
                            .allowsHitTesting(vm.activeCubeFace == .updates)
                            .transition(.cubeTurn(width: geo.size.width, forward: vm.cubeForward))
                    } else if vm.activeCubeFace == .audit {
                        auditCubeFace(width: geo.size.width)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .background(bodyBg)
                            .allowsHitTesting(vm.activeCubeFace == .audit)
                            .transition(.cubeTurn(width: geo.size.width, forward: vm.cubeForward))
                    } else if vm.activeCubeFace == .myMac {
                        myMacCubeFace(width: geo.size.width)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .background(bodyBg)
                            .allowsHitTesting(vm.activeCubeFace == .myMac)
                            .transition(.cubeTurn(width: geo.size.width, forward: vm.cubeForward))
                    } else if vm.activeCubeFace == .power {
                        powerCubeFace(width: geo.size.width)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .background(bodyBg)
                            .allowsHitTesting(vm.activeCubeFace == .power)
                            .transition(.cubeTurn(width: geo.size.width, forward: vm.cubeForward))
                    } else {
                        aboutCubeFace
                            .frame(width: geo.size.width, height: geo.size.height)
                            .background(bodyBg)
                            .allowsHitTesting(vm.activeCubeFace == .about)
                            .transition(.cubeTurn(width: geo.size.width, forward: vm.cubeForward))
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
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
                .frame(height: 120)
                .background(vm.isNightMode ? Color(red: 0.08, green: 0.09, blue: 0.11) : Color(red: 0.92, green: 0.93, blue: 0.95))
            }
        }
        .background(bodyBg)
        .preferredColorScheme(vm.isNightMode ? .dark : .light)
        .frame(minWidth: 640, minHeight: 480)
        .sheet(isPresented: $vm.showAppManagementPrompt) {
            AppManagementSetupSheet(vm: vm)
        }
        .sheet(item: $vm.xRayReport) { report in
            AppSecurityXRaySheet(vm: vm, report: report)
        }
        .sheet(item: $vm.dryRunPlan) { plan in
            DryRunPreviewSheet(vm: vm, plan: plan)
        }
        .onReceive(vm.$searchFocusTick.dropFirst()) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                isSearchFocused = true
            }
        }
        .onAppear {
            vm.loadScheduledLogIfNeeded()
            vm.refreshSystemIndicators()
            vm.startAutoScanWatchers()
            vm.scanDependencies(forceRefresh: true)
            vm.maybePresentAppManagementOnboarding()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    var statusItem: NSStatusItem?
    let vm = UpdaterViewModel()
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let myPid = ProcessInfo.processInfo.processIdentifier
        let bundleId = Bundle.main.bundleIdentifier ?? "com.sequoia.depguard"
        for other in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId) where other.processIdentifier != myPid {
            other.terminate()
        }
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
        vm.refreshSystemIndicators()

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.vm.refreshSystemIndicators()
        }

        let hosting = NSHostingView(rootView: DashboardView(vm: vm))
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let adaptiveW = min(max(screenFrame.width * 0.72, min(860, max(640, screenFrame.width - 32))), 1280)
        let adaptiveH = min(max(screenFrame.height * 0.74, min(580, max(480, screenFrame.height - 32))), 840)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: adaptiveW, height: adaptiveH),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 640, height: 480)
        win.title = "Xguard — macOS App & Package Updater"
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
        appMenu.addItem(makeMenuItem("Open Privacy & Security Settings…", action: #selector(openPrivacySecurity)))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(makeMenuItem("Open Dashboard", action: #selector(openDashboard)))
        appMenu.addItem(makeMenuItem("Find Apps…", action: #selector(focusAppSearch), key: "f"))
        appMenu.addItem(makeMenuItem("Scan Installed Apps", action: #selector(refreshUpdates), key: "r"))
        appMenu.addItem(makeMenuItem("View Update Log…", action: #selector(openUpdateLog), key: "l"))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Xguard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu

        NSApp.mainMenu = mainMenu
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        rebuildStatusMenu()
    }

    private func renderTrayIcon(hasUpdates: Bool) -> NSImage? {
        guard let trayPath = Bundle.main.path(forResource: "TrayIcon", ofType: "png"),
              let baseImg = NSImage(contentsOfFile: trayPath) else {
            return nil
        }
        let targetSize = NSSize(width: 18, height: 18)
        let composed = NSImage(size: targetSize)
        composed.lockFocus()
        baseImg.draw(in: NSRect(origin: .zero, size: targetSize), from: .zero, operation: .sourceOver, fraction: 1.0)
        if hasUpdates {
            let dotRect = NSRect(x: 11.5, y: 11.5, width: 6.2, height: 6.2)
            NSColor(calibratedRed: 0.98, green: 0.05, blue: 0.05, alpha: 1.0).setFill()
            let dotPath = NSBezierPath(ovalIn: dotRect)
            dotPath.fill()
            NSColor.white.withAlphaComponent(0.92).setStroke()
            dotPath.lineWidth = 0.8
            dotPath.stroke()
        }
        composed.unlockFocus()
        composed.isTemplate = false
        return composed
    }

    private func rebuildStatusMenu() {
        guard let item = statusItem else { return }
        item.length = NSStatusItem.variableLength
        let outdated = vm.items.filter { $0.isOutdated && !$0.isPinned }
        let actionable = vm.items.filter { vm.canAutoUpdate($0) }

        if let button = item.button {
            if let trayImg = renderTrayIcon(hasUpdates: !outdated.isEmpty) {
                button.image = trayImg
                button.imagePosition = .imageLeading
            } else {
                let symbolName = vm.isUpdating || vm.isScanning
                    ? "arrow.triangle.2.circlepath"
                    : (outdated.isEmpty ? "checkmark.shield" : "arrow.down.circle.fill")
                button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Xguard")
                button.imagePosition = .imageLeading
            }
            if outdated.isEmpty {
                button.attributedTitle = NSAttributedString(string: "")
            } else {
                button.attributedTitle = NSAttributedString(
                    string: " \(outdated.count)",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold)
                    ]
                )
            }
            button.toolTip = outdated.isEmpty
                ? "Xguard — \(vm.statusMessage)"
                : "Xguard — \(outdated.count) update(s) ready"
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
        menu.addItem(makeMenuItem("Open Privacy & Security…", action: #selector(openPrivacySecurity)))
        menu.addItem(makeMenuItem("Open Dashboard", action: #selector(openDashboard)))
        menu.addItem(makeMenuItem("View Update Log...", action: #selector(openUpdateLog)))
        menu.addItem(makeMenuItem(vm.isNightMode ? "Switch to Day Mode" : "Switch to Night Mode", action: #selector(toggleTheme)))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Xguard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        item.menu = menu
    }

    @objc private func openPrivacySecurity() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?General") {
            NSWorkspace.shared.open(u)
        }
    }

    @objc private func showAbout() {
        openDashboard()
        vm.showCubeFace(.about)
    }

    @objc private func checkSelfUpdates() {
        openDashboard()
        vm.showCubeFace(.updates)
        vm.checkSelfUpdatesAndSecurity()
    }

    @objc private func toggleTheme() {
        vm.toggleNightMode()
    }

    @objc private func openDashboard() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func focusAppSearch() {
        openDashboard()
        vm.requestSearchFocus()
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
        let zoom = cardRect.insetBy(dx: -cardRect.width * 0.015, dy: -cardRect.height * 0.015)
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
  <key>LSMultipleInstancesProhibited</key>
  <true/>
  <key>NSAppleEventsUsageDescription</key>
  <string>Xguard uses Automation to inspect and toggle macOS Login Items at startup and perform updates when requested.</string>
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
# Xguard Automated App & Package Updater for macOS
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

# Battery protection for MacBooks on macOS
if pmset -g batt | grep -q "Battery Power"; then
  log "Running on battery power; deferring upgrades until AC power is connected."
  exit 0
fi

# Respect in-app Xguard Travel Mode & Quiet Hours policy (~/.config/sequoiaguard/travel-policy.env)
TRAVEL_POLICY_FILE="$HOME/.config/sequoiaguard/travel-policy.env"
if [[ -f "$TRAVEL_POLICY_FILE" ]]; then
  source "$TRAVEL_POLICY_FILE" 2>/dev/null || true
  if [[ "${PAUSE_BATTERY_HOTSPOT:-0}" == "1" ]] && pmset -g batt | grep -q "Battery Power"; then
    log "Travel Mode active on Battery Power; skipping scheduled update."
    exit 0
  fi
  if [[ "${QUIET_HOURS_ENABLED:-0}" == "1" ]]; then
    CUR_HOUR=$(date +%H)
    CUR_HOUR=$((10#$CUR_HOUR))
    QS=$((10#${QUIET_START_HOUR:-22}))
    QE=$((10#${QUIET_END_HOUR:-7}))
    IN_QUIET=0
    if (( QS > QE )); then
      (( CUR_HOUR >= QS || CUR_HOUR < QE )) && IN_QUIET=1
    elif (( QS < QE )); then
      (( CUR_HOUR >= QS && CUR_HOUR < QE )) && IN_QUIET=1
    fi
    if (( IN_QUIET == 1 )); then
      log "Quiet Hours active (${QS}:00-${QE}:00); skipping scheduled update."
      exit 0
    fi
  fi
fi

# Verify network reachability before invoking package managers
if ! scutil -r formulae.brew.sh 2>/dev/null | grep -q "Reachable"; then
  log "Network unavailable; skipping scheduled update."
  exit 0
fi

UPDATED_COUNT=0
SECURITY_ALERT=0
HOST_OS_VER=$(/usr/bin/sw_vers -productVersion 2>/dev/null || echo "macOS")
HOST_ARCH=$(uname -m)
log "Starting Xguard update cycle (macOS ${HOST_OS_VER} · ${HOST_ARCH})..."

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

log "Completed Xguard update cycle. Apps & packages updated: $UPDATED_COUNT"
if [[ "$UPDATED_COUNT" -gt 0 ]]; then
  notify_macos "Xguard" "Updated $UPDATED_COUNT app(s)/package(s) on macOS ${HOST_OS_VER:-macOS}."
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

    <key>RunAtLoad</key>
    <true/>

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
chown -Rh "$CONSOLE_USER":staff "/Applications/Xguard.app" 2>/dev/null || true
xattr -dr com.apple.quarantine "/Applications/Xguard.app" >/dev/null 2>&1 || true
chown -R "$CONSOLE_USER":staff "$USER_HOME/.local/bin/sequoia-autoupdate.sh" "$USER_HOME/Library/LaunchAgents/com.sequoia.depguard.plist"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/Xguard.app" >/dev/null 2>&1 || true

launchctl bootout "gui/$USER_UID/com.sequoia.depguard" 2>/dev/null || true
launchctl bootstrap "gui/$USER_UID" "$USER_HOME/Library/LaunchAgents/com.sequoia.depguard.plist"

# Pin Xguard.app to the active user's Dock if not already present (idempotent)
if ! sudo -u "$CONSOLE_USER" defaults read com.apple.dock persistent-apps 2>/dev/null | grep -qi "Xguard.app"; then
  sudo -u "$CONSOLE_USER" defaults write com.apple.dock persistent-apps -array-add '<dict><key>tile-data</key><dict><key>file-data</key><dict><key>_CFURLString</key><string>/Applications/Xguard.app</string><key>_CFURLStringType</key><integer>0</integer></dict></dict></dict>' >/dev/null 2>&1 || true
  sudo -u "$CONSOLE_USER" killall Dock >/dev/null 2>&1 || true
fi
echo "Xguard installed. On launch, grant Privacy & Security -> App Management for 0-prompt updates & rollback."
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

# 5. Build Universal drag-and-drop .dmg image alongside the .pkg
OUT_DMG="$HOME/Desktop/Xguard-Universal.dmg"
DMG_STAGE="$WORK_DIR/dmg-stage"
mkdir -p "$DMG_STAGE"
ditto "$APP_DIR" "$DMG_STAGE/$APP_NAME.app"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create \
  -volname "Xguard" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$OUT_DMG" >/dev/null

echo ""
echo "Built Universal macOS disk image (.dmg): $OUT_DMG"
echo "Built Universal installer package (.pkg): $OUT_PKG"
echo "Drag Xguard.app to /Applications from the .dmg, or run Xguard-Universal.pkg to also configure LaunchAgent updates."

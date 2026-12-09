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
import Darwin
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

struct DiskHealthReport {
    let isSolidState: Bool
    let driveTypeLabel: String
    let protocolLabel: String
    let fileSystemLabel: String
    let isFileVaultEncrypted: Bool
    let isCoreStorageEncrypted: Bool
    let bootDeviceId: String
    let wholeDiskId: String
    let apfsContainerId: String?
    let smartStatusLabel: String
    let smartctlAvailable: Bool
    let healthPercent: Int?
    let wearPercent: Int?
    let temperatureC: Int?
    let dataWrittenLabel: String?
    let powerOnHours: Int?
    let availableSparePercent: Int?
    let mediaErrors: Int?
    let unsafeShutdowns: Int?
    let trashSizeLabel: String
    let trashBytes: Int64
    let collectedAt: String
}

struct SystemProcessEntry: Identifiable {
    let id: String
    let pid: Int32
    let name: String
    let cpuPercent: Double
    let memoryMB: Double
    let canQuitSafely: Bool
}

struct SystemLoadSnapshot {
    let cpuTotalPercent: Double
    let memoryUsedGB: Double
    let memoryTotalGB: Double
    let memoryUsedFraction: Double
    let swapUsedLabel: String
    let swapUsedMB: Double
    let pressureLevel: String
    let topProcesses: [SystemProcessEntry]
    let collectedAt: String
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
    @Published var diskHealth: DiskHealthReport? = nil
    @Published var isLoadingDiskHealth: Bool = false
    @Published var isEmptyingTrash: Bool = false
    @Published var showDiskRepairSheet: Bool = false
    @Published var systemLoad: SystemLoadSnapshot? = nil
    @Published var isLoadingSystemLoad: Bool = false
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
    @Published var isCheckingAppManagement: Bool = false
    @Published var appManagementLiveCheckMessage: String? = nil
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
    @Published var isExportingAudit: Bool = false
    @Published var manualOnlyReasons: [String: String] = (UserDefaults.standard.dictionary(forKey: "XguardManualOnlyAppsV1") as? [String: String]) ?? [:]
    @Published var manualOnlyUrls: [String: String] = (UserDefaults.standard.dictionary(forKey: "XguardManualOnlyUrlsV1") as? [String: String]) ?? [:]
    @Published var skippedVersions: [String: String] = (UserDefaults.standard.dictionary(forKey: "XguardSkippedVersionsV1") as? [String: String]) ?? [:]
    @Published var customWatchFeeds: [String: String] = (UserDefaults.standard.dictionary(forKey: "XguardCustomWatchFeedsV1") as? [String: String]) ?? [:]
    @Published var failureCounts: [String: Int] = (UserDefaults.standard.dictionary(forKey: "XguardUpdateFailureCountsV1") as? [String: Int]) ?? [:]

    var isRefreshingAny: Bool {
        isScanning || isLoadingMacSpecs || isLoadingStartupApps || isLoadingBackups || isLoadingSnapshots || isLoadingAgents || isLoadingPower || isLoadingDiskHealth || isLoadingSystemLoad
    }

    private let includeHomebrew = false
    private let includeMas = true
    private let scheduledLogRelPath = "Library/Logs/sequoiaguard.log"
    private let nightModeStorageKey = "SequoiaGuardNightMode"
    private let compactHeaderStorageKey = "XguardCompactHeader"
    private let appSortModeStorageKey = "XguardAppSortMode"
    private let sortOutdatedFirstStorageKey = "XguardSortOutdatedFirst"
    private let appMgmtPromptDoneKey = "XguardAppManagementPromptDone"
    private let appMgmtBinaryHashKey = "XguardAppManagementBinaryHash"
    private let extractorRevisionKey = "XguardExtractorRevision"
    private let pinnedTeamsStorageKey = "XguardPinnedTeamIDs"
    private let disabledLoginItemsKey = "XguardDisabledLoginItemsV1"
    private let manualOnlyAppsStorageKey = "XguardManualOnlyAppsV1"
    private let manualOnlyUrlsStorageKey = "XguardManualOnlyUrlsV1"
    private let skippedVersionsStorageKey = "XguardSkippedVersionsV1"
    private let customWatchFeedsStorageKey = "XguardCustomWatchFeedsV1"
    private let failureCountsStorageKey = "XguardUpdateFailureCountsV1"
    private let autoPruneBackupsStorageKey = "XguardAutoPruneBackups"
    private let pauseBatteryHotspotStorageKey = "XguardPauseBatteryHotspot"
    private let quietHoursEnabledStorageKey = "XguardQuietHoursEnabled"
    private let quietStartHourStorageKey = "XguardQuietStartHour"
    private let quietEndHourStorageKey = "XguardQuietEndHour"
    private let lsRegisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    private let curatedGitHubRepos: [String: String] = [
        "filmcraft": "storytold/filmcraft",
        "photocraft": "storytold/photocraft",
        "artcraft": "storytold/artcraft",
        "pearcleaner": "alienator88/Pearcleaner",
        "latest": "mangerlahn/Latest",
        "stats": "exelban/stats",
        "maccy": "p0deje/Maccy",
        "rectangle": "rxhanson/Rectangle",
        "ice": "jordanbaird/Ice",
        "iina": "iina/iina",
        "keka": "aonez/Keka",
        "utm": "utmapp/UTM",
        "orbstack": "orbstack/orbstack",
        "ghostty": "ghostty-org/ghostty",
        "zed": "zed-industries/zed"
    ]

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

    private enum AppManagementProbeResult {
        case granted
        case denied
        case indeterminate
    }

    func openAppManagementSettings() {
        let urls: [String] = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 13
            ? [
                "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AppBundles",
                "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles"
            ]
            : [
                "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles"
            ]
        for raw in urls {
            if let u = URL(string: raw), NSWorkspace.shared.open(u) {
                return
            }
        }
    }

    private func currentExecutableFingerprint() -> String {
        guard let execPath = Bundle.main.executablePath else {
            return Bundle.main.bundlePath
        }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: execPath)) {
            let digest = SHA256.hash(data: data)
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: execPath),
           let sz = attrs[.size] as? NSNumber,
           let mdate = attrs[.modificationDate] as? Date {
            return "\(execPath)|\(sz.int64Value)|\(Int(mdate.timeIntervalSince1970))"
        }
        return execPath
    }

    private func probeAppManagementPermission() -> AppManagementProbeResult {
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 13 {
            return .granted
        }
        let fm = FileManager.default
        let myBundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        let myBundleId = Bundle.main.bundleIdentifier ?? "com.sequoia.depguard"
        let myUid = Darwin.getuid()
        let searchDirs = ["/Applications", NSHomeDirectory() + "/Applications"]

        for dir in searchDirs {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries.sorted() where entry.hasSuffix(".app") {
                let appPath = (dir as NSString).appendingPathComponent(entry)
                let stdAppPath = URL(fileURLWithPath: appPath).standardizedFileURL.path
                if stdAppPath == myBundlePath { continue }
                if entry.caseInsensitiveCompare("Xguard.app") == .orderedSame { continue }

                let plistPath = (appPath as NSString).appendingPathComponent("Contents/Info.plist")
                if let dict = NSDictionary(contentsOfFile: plistPath),
                   let bid = dict["CFBundleIdentifier"] as? String,
                   (bid.hasPrefix("com.apple.") || bid == myBundleId) {
                    continue
                }

                var st = Darwin.stat()
                guard Darwin.lstat(plistPath, &st) == 0 else { continue }
                guard (st.st_mode & S_IFMT) == S_IFREG else { continue }
                guard st.st_uid == myUid, (st.st_mode & S_IWUSR) != 0 else { continue }

                // Non-destructive write-intent probe: no O_TRUNC, no O_CREAT, zero bytes written.
                // POSIX permissions already verified above, so EPERM comes strictly from macOS App Management TCC.
                let fd = Darwin.open(plistPath, O_WRONLY | O_NONBLOCK)
                if fd >= 0 {
                    Darwin.close(fd)
                    return .granted
                }
                let err = Darwin.errno
                if err == EPERM {
                    return .denied
                }
            }
        }
        return .indeterminate
    }

    func verifyAppManagementPermission(presentSheetIfMissing: Bool, initiatedByUser: Bool = false) {
        if isCheckingAppManagement { return }
        isCheckingAppManagement = true
        if initiatedByUser {
            appManagementLiveCheckMessage = nil
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let probe = self.probeAppManagementPermission()
            let fingerprint = self.currentExecutableFingerprint()
            let savedHash = UserDefaults.standard.string(forKey: self.appMgmtBinaryHashKey)
            let savedDone = UserDefaults.standard.bool(forKey: self.appMgmtPromptDoneKey)

            DispatchQueue.main.async {
                self.isCheckingAppManagement = false
                switch probe {
                case .granted:
                    self.appManagementConfirmed = true
                    self.appManagementWarningNote = nil
                    self.appManagementLiveCheckMessage = nil
                    UserDefaults.standard.set(true, forKey: self.appMgmtPromptDoneKey)
                    UserDefaults.standard.set(fingerprint, forKey: self.appMgmtBinaryHashKey)
                    if self.showAppManagementPrompt {
                        self.showAppManagementPrompt = false
                    }
                case .denied:
                    self.appManagementConfirmed = false
                    UserDefaults.standard.set(false, forKey: self.appMgmtPromptDoneKey)
                    UserDefaults.standard.removeObject(forKey: self.appMgmtBinaryHashKey)
                    self.appManagementWarningNote = "Xguard is not authorized in Privacy & Security → App Management — enable it for 0-prompt updates & rollback."
                    if initiatedByUser {
                        self.appManagementLiveCheckMessage = "macOS is still blocking App Management for this Xguard build. Flip Xguard ON in Privacy & Security → App Management (if you reinstalled Xguard, select the old Xguard entry, remove it with '−', then add /Applications/Xguard.app with '+')."
                    }
                    if presentSheetIfMissing && !self.showAppManagementPrompt {
                        self.showAppManagementPrompt = true
                    }
                case .indeterminate:
                    if initiatedByUser {
                        self.appManagementConfirmed = true
                        self.appManagementWarningNote = nil
                        self.appManagementLiveCheckMessage = nil
                        UserDefaults.standard.set(true, forKey: self.appMgmtPromptDoneKey)
                        UserDefaults.standard.set(fingerprint, forKey: self.appMgmtBinaryHashKey)
                        self.showAppManagementPrompt = false
                    } else if !savedDone || savedHash != fingerprint {
                        self.appManagementConfirmed = false
                        UserDefaults.standard.set(false, forKey: self.appMgmtPromptDoneKey)
                        self.appManagementWarningNote = nil
                        if presentSheetIfMissing && !self.showAppManagementPrompt {
                            self.showAppManagementPrompt = true
                        }
                    } else {
                        self.appManagementConfirmed = true
                        self.appManagementWarningNote = nil
                    }
                }
            }
        }
    }

    func maybePresentAppManagementOnboarding() {
        guard !hasCheckedAppMgmtOnboarding else { return }
        hasCheckedAppMgmtOnboarding = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.verifyAppManagementPermission(presentSheetIfMissing: true, initiatedByUser: false)
        }
    }

    func dismissAppManagementPrompt(markDone: Bool) {
        if markDone {
            verifyAppManagementPermission(presentSheetIfMissing: true, initiatedByUser: true)
            return
        }
        appManagementLiveCheckMessage = nil
        showAppManagementPrompt = false
    }

    func flagAppManagementBlockedIfNeeded(_ errorText: String?) {
        let lower = (errorText ?? "").lowercased()
        guard lower.contains("operation not permitted") || lower.contains("permission denied") || lower.contains("not permitted") else { return }
        DispatchQueue.main.async {
            self.appManagementConfirmed = false
            UserDefaults.standard.set(false, forKey: self.appMgmtPromptDoneKey)
            UserDefaults.standard.removeObject(forKey: self.appMgmtBinaryHashKey)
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
                    if !self.isLoadingDiskHealth { self.loadDiskHealth() }
                } else if face == .agents && !self.isLoadingAgents {
                    self.loadLaunchAgents()
                } else if face == .myMac {
                    if self.macSpecs == nil && !self.isLoadingMacSpecs { self.loadMacSpecs() }
                    if !self.isLoadingStartupApps { self.loadStartupApps() }
                    if !self.isLoadingSystemLoad { self.loadSystemLoadSnapshot() }
                } else if face == .power {
                    if !self.isLoadingPower { self.loadPowerStatus() }
                } else if face == .audit {
                    self.refreshSystemIndicators()
                    if self.macSpecs == nil && !self.isLoadingMacSpecs { self.loadMacSpecs() }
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
            if isEffectivelyOutdated(item) { return 0 }
            if item.brokenReason != nil { return 1 }
            if item.isPinned && item.isOutdated { return 2 }
            return 3
        case .updatableFirst:
            if item.brokenReason != nil { return 5 }
            if canShowUpdateButton(item) {
                if isEffectivelyOutdated(item) { return 0 }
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
            if canShowUpdateButton(item) && isEffectivelyOutdated(item) { return 3 }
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
            base = items.filter { isEffectivelyOutdated($0) }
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
        case .updates: return items.filter { isEffectivelyOutdated($0) }.count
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

    private func extractGitHubOwnerRepo(from raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if !raw.contains("://") && raw.contains("/") && !raw.contains(" ") {
            let parts = raw.split(separator: "/").map(String.init)
            if parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty {
                return "\(parts[0])/\(parts[1].replacingOccurrences(of: ".git", with: ""))"
            }
        }
        guard let url = URL(string: raw), let host = url.host?.lowercased() else { return nil }
        if host == "github.com" || host == "www.github.com" {
            let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if parts.count >= 2 {
                let owner = parts[0]
                let repo = parts[1].replacingOccurrences(of: ".git", with: "")
                let blockedOwners = Set(["apps", "features", "topics", "collections", "orgs", "sponsors", "settings", "notifications", "marketplace"])
                if !blockedOwners.contains(owner.lowercased()) && !repo.isEmpty {
                    return "\(owner)/\(repo)"
                }
            }
        }
        return nil
    }

    private func fetchTextSync(urlString: String, timeout: TimeInterval = 8) -> String? {
        guard let url = URL(string: urlString), url.scheme == "https" else { return nil }
        var output: String? = nil
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        req.setValue("Xguard/1.0 (+https://github.com/ranx-xerox/Xguard)", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return }
            if let data = data, let text = String(data: data, encoding: .utf8) {
                output = text
            }
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 1)
        return output
    }

    private func cleanReleaseVersionFromTag(_ tag: String) -> String {
        var s = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        if let decoded = s.removingPercentEncoding { s = decoded }
        if let rx = try? NSRegularExpression(pattern: "(?:^|[^0-9])v?([0-9]+(?:\\.[0-9]+){1,3}(?:-[A-Za-z0-9.]+)?)", options: [.caseInsensitive]),
           let m = rx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let r = Range(m.range(at: 1), in: s) {
            return String(s[r])
        }
        if s.lowercased().hasPrefix("v") && s.count > 1 {
            s = String(s.dropFirst())
        }
        return s
    }

    private func checkGitHubReleasesAtom(
        ownerRepo: String,
        allowPrerelease: Bool = false,
        requireArm64IfAvailable: Bool = false
    ) -> (version: String, downloadUrl: String?, releasePageUrl: String)? {
        guard let atomXml = fetchTextSync(urlString: "https://github.com/\(ownerRepo)/releases.atom", timeout: 8) else {
            return nil
        }
        // Extract <entry> blocks from public GitHub Atom feed (zero API rate-limit!)
        let entryParts = atomXml.components(separatedBy: "<entry>")
        guard entryParts.count > 1 else { return nil }

        let linkRx = try? NSRegularExpression(pattern: "href=\"(https://github\\.com/[^\"]+/releases/tag/([^\"]+))\"", options: [])
        let titleRx = try? NSRegularExpression(pattern: "<title[^>]*>([^<]+)</title>", options: [])

        var bestTag: String? = nil
        var bestVer: String? = nil
        var bestPage: String? = nil

        for rawEntry in entryParts.dropFirst().prefix(15) {
            let entry = rawEntry.components(separatedBy: "</entry>").first ?? rawEntry
            guard let linkRx = linkRx,
                  let lm = linkRx.firstMatch(in: entry, range: NSRange(entry.startIndex..., in: entry)),
                  let pageRange = Range(lm.range(at: 1), in: entry),
                  let tagRange = Range(lm.range(at: 2), in: entry) else { continue }
            let pageUrl = String(entry[pageRange])
            let rawTag = String(entry[tagRange])
            let decodedTag = rawTag.removingPercentEncoding ?? rawTag

            var titleText = ""
            if let titleRx = titleRx,
               let tm = titleRx.firstMatch(in: entry, range: NSRange(entry.startIndex..., in: entry)),
               let tr = Range(tm.range(at: 1), in: entry) {
                titleText = String(entry[tr])
            }
            let combinedLower = (decodedTag + " " + titleText).lowercased()
            let looksPre = DepItemCompare.isPrereleaseVersion(decodedTag)
                || combinedLower.contains("nightly")
                || combinedLower.contains("canary")
                || combinedLower.contains("alpha")
                || combinedLower.contains("beta")
                || combinedLower.contains("-rc")
                || combinedLower.contains("pre-release")
                || combinedLower.contains("prerelease")
                || combinedLower.contains("preview")
            if looksPre && !allowPrerelease { continue }

            let ver = cleanReleaseVersionFromTag(decodedTag)
            if DepItemCompare.isPlaceholder(ver) { continue }
            if bestVer == nil || DepItemCompare.compare(ver, bestVer!) > 0 {
                bestVer = ver
                bestTag = rawTag
                bestPage = pageUrl
            }
        }

        guard let winVer = bestVer, let winTag = bestTag, let winPage = bestPage else { return nil }

        // Resolve direct macOS asset from public expanded_assets HTML fragment (also zero API rate-limit)
        var pickedAssetUrl: String? = nil
        if let assetsHtml = fetchTextSync(urlString: "https://github.com/\(ownerRepo)/releases/expanded_assets/\(winTag)", timeout: 8),
           let hrefRx = try? NSRegularExpression(pattern: "href=\"(/[^\"]+/releases/download/[^\"]+)\"", options: []) {
            let matches = hrefRx.matches(in: assetsHtml, range: NSRange(assetsHtml.startIndex..., in: assetsHtml))
            var bestScore = Int.min
            #if arch(arm64)
            let isHostArm = true
            #else
            let isHostArm = false
            #endif
            let preferArm = isHostArm || requireArm64IfAvailable

            for m in matches {
                guard let r = Range(m.range(at: 1), in: assetsHtml) else { continue }
                let relPath = String(assetsHtml[r])
                let fileName = (relPath as NSString).lastPathComponent.lowercased()

                // Skip non-macOS, web/wasm, source, or checksum/signature files
                let badTokens = [".exe", ".msi", ".appimage", ".deb", ".rpm", ".tar.gz", ".tar.xz", ".sha256", ".sha512", ".sig", ".asc", ".blockmap", ".yml", ".yaml", ".txt", ".json", "windows", "win32", "win64", "linux", "ubuntu", "debian", "fedora", "android", "-web-", "_web_", "wasm"]
                if badTokens.contains(where: { fileName.contains($0) }) { continue }
                let isDmg = fileName.hasSuffix(".dmg")
                let isZip = fileName.hasSuffix(".zip")
                let isPkg = fileName.hasSuffix(".pkg")
                guard isDmg || isZip || isPkg else { continue }

                var score = 0
                if isDmg { score += 50 }
                else if isZip { score += 35 }
                else if isPkg { score += 10 }

                let mentionsMac = fileName.contains("mac") || fileName.contains("darwin") || fileName.contains("osx")
                let mentionsUniversal = fileName.contains("universal") || fileName.contains("univ")
                let mentionsArm = fileName.contains("arm64") || fileName.contains("aarch64") || fileName.contains("apple-silicon") || fileName.contains("m1")
                let mentionsIntel = fileName.contains("x86_64") || fileName.contains("x64") || fileName.contains("amd64") || fileName.contains("intel")

                if mentionsMac { score += 30 }
                if mentionsUniversal {
                    score += 35
                } else if preferArm {
                    if mentionsArm { score += 40 }
                    else if mentionsIntel { score -= 45 }
                } else {
                    if mentionsIntel { score += 40 }
                    else if mentionsArm { score -= 45 }
                }
                if fileName.contains("cli") && !fileName.contains("app") { score -= 30 }

                if score > bestScore {
                    bestScore = score
                    pickedAssetUrl = "https://github.com" + relPath
                }
            }
        }

        return (winVer, pickedAssetUrl, winPage)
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

                    // Direct GitHub Releases (public releases.atom — zero API rate limit) & User Custom Watch Feed
                    if !isMas {
                        let appStorageKey = URL(fileURLWithPath: appPath).lastPathComponent.lowercased()
                        let customFeedsSnapshot = (UserDefaults.standard.dictionary(forKey: self.customWatchFeedsStorageKey) as? [String: String]) ?? [:]
                        let customFeedInput = customFeedsSnapshot[appStorageKey]?.trimmingCharacters(in: .whitespacesAndNewlines)

                        var customFeedApplied = false
                        if let customRaw = customFeedInput, !customRaw.isEmpty {
                            if let customGhRepo = self.extractGitHubOwnerRepo(from: customRaw) {
                                if let gh = self.checkGitHubReleasesAtom(ownerRepo: customGhRepo, allowPrerelease: wantsPre, requireArm64IfAvailable: installedHasArm64) {
                                    latestVer = gh.version
                                    latestBuild = nil
                                    if let gDl = gh.downloadUrl { dlUrl = gDl }
                                    homeUrl = gh.releasePageUrl
                                    sha256Hex = nil
                                    managerLabel = "Custom Feed"
                                    outdated = DepItemCompare.isNewer(
                                        latest: gh.version,
                                        latestBuild: nil,
                                        thanInstalled: installedVer,
                                        installedBuild: installedBuild,
                                        sourceIsCask: false,
                                        allowPrerelease: wantsPre
                                    )
                                    customFeedApplied = true
                                }
                            } else if customRaw.hasPrefix("https://") {
                                if let sp = self.checkSparkleFeed(customRaw, allowPrerelease: wantsPre, requireArm64IfAvailable: installedHasArm64) {
                                    latestVer = sp.version
                                    latestBuild = sp.build
                                    if !sp.downloadUrl.isEmpty { dlUrl = sp.downloadUrl }
                                    sha256Hex = nil
                                    managerLabel = "Custom Feed"
                                    outdated = DepItemCompare.isNewer(
                                        latest: sp.version,
                                        latestBuild: sp.build,
                                        thanInstalled: installedVer,
                                        installedBuild: installedBuild,
                                        sourceIsCask: false,
                                        allowPrerelease: wantsPre
                                    )
                                    customFeedApplied = true
                                }
                            }
                        }

                        if !customFeedApplied {
                            let normApp = self.normalizeAppKey(appName)
                            let normEntry = self.normalizeAppKey(entry)
                            let resolvedGhRepo: String? = self.curatedGitHubRepos[normApp]
                                ?? self.curatedGitHubRepos[normEntry]
                                ?? self.extractGitHubOwnerRepo(from: catalogMatch?.homepage)
                                ?? self.extractGitHubOwnerRepo(from: catalogMatch?.downloadUrl)
                                ?? self.extractGitHubOwnerRepo(from: plistHome)
                                ?? self.extractGitHubOwnerRepo(from: feedUrl)

                            if let ghRepo = resolvedGhRepo,
                               let gh = self.checkGitHubReleasesAtom(ownerRepo: ghRepo, allowPrerelease: wantsPre, requireArm64IfAvailable: installedHasArm64) {
                                let ghNewerThanCurrent = DepItemCompare.isPlaceholder(latestVer)
                                    || DepItemCompare.isNewer(
                                        latest: gh.version,
                                        latestBuild: nil,
                                        thanInstalled: latestVer,
                                        installedBuild: latestBuild,
                                        sourceIsCask: false,
                                        allowPrerelease: wantsPre
                                    )
                                let needsAssetUpgrade = (dlUrl == nil && gh.downloadUrl != nil && DepItemCompare.compare(gh.version, latestVer) >= 0)
                                if ghNewerThanCurrent || needsAssetUpgrade || managerLabel == "Built-in / Vendor Updater" {
                                    latestVer = gh.version
                                    latestBuild = nil
                                    if let gDl = gh.downloadUrl { dlUrl = gDl }
                                    homeUrl = gh.releasePageUrl
                                    sha256Hex = nil
                                    managerLabel = "GitHub Releases"
                                    outdated = DepItemCompare.isNewer(
                                        latest: gh.version,
                                        latestBuild: nil,
                                        thanInstalled: installedVer,
                                        installedBuild: installedBuild,
                                        sourceIsCask: false,
                                        allowPrerelease: wantsPre
                                    )
                                }
                            }
                        }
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
        var counts = failureCounts
        counts.removeValue(forKey: key)
        failureCounts = counts
        UserDefaults.standard.set(counts, forKey: failureCountsStorageKey)
        failedIds.remove(item.id)
        statusMessage = "Auto-update re-enabled for \(item.name) — you can retry Update."
    }

    func markVendorOnly(_ item: DepItem, reason: String = "Vendor Managed — updates handled inside the app or via vendor website") {
        recordManualOnlyApp(item, reason: reason)
        statusMessage = "\(item.name) switched to Vendor Managed (removed from auto-updates)."
    }

    func isVersionSkipped(_ item: DepItem) -> Bool {
        let key = manualAppStorageKey(item)
        guard let skippedVer = skippedVersions[key], !skippedVer.isEmpty else { return false }
        return skippedVer == item.latestVersion
    }

    func skipVersion(_ item: DepItem) {
        let key = manualAppStorageKey(item)
        var map = skippedVersions
        map[key] = item.latestVersion
        skippedVersions = map
        UserDefaults.standard.set(map, forKey: skippedVersionsStorageKey)
        statusMessage = "Skipped \(item.name) v\(item.latestVersion) — will resurface on the next release."
    }

    func clearSkippedVersion(_ item: DepItem) {
        let key = manualAppStorageKey(item)
        var map = skippedVersions
        map.removeValue(forKey: key)
        skippedVersions = map
        UserDefaults.standard.set(map, forKey: skippedVersionsStorageKey)
        statusMessage = "Un-skipped \(item.name) v\(item.latestVersion)."
    }

    func customWatchFeed(for item: DepItem) -> String? {
        let key = manualAppStorageKey(item)
        let val = customWatchFeeds[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (val?.isEmpty == false) ? val : nil
    }

    func setCustomWatchFeed(for item: DepItem, feed: String?) {
        let key = manualAppStorageKey(item)
        var map = customWatchFeeds
        let cleaned = feed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleaned.isEmpty {
            map.removeValue(forKey: key)
            statusMessage = "Removed custom watch feed for \(item.name)."
        } else {
            map[key] = cleaned
            statusMessage = "Saved custom watch feed for \(item.name) — scanning..."
        }
        customWatchFeeds = map
        UserDefaults.standard.set(map, forKey: customWatchFeedsStorageKey)
        scanDependencies(forceRefresh: true)
    }

    func promptCustomWatchFeed(for item: DepItem) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Watch GitHub Repo or RSS / Sparkle Feed"
        alert.informativeText = "Attach a GitHub repository (e.g. storytold/filmcraft or https://github.com/owner/repo) or a direct HTTPS Sparkle/Atom feed URL for \(item.name). Leave blank to clear."
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        input.placeholderString = "owner/repo or https://.../appcast.xml"
        input.stringValue = customWatchFeed(for: item) ?? ""
        alert.accessoryView = input
        alert.addButton(withTitle: "Save & Scan")
        alert.addButton(withTitle: "Cancel")
        if customWatchFeed(for: item) != nil {
            alert.addButton(withTitle: "Remove Feed")
        }
        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            setCustomWatchFeed(for: item, feed: input.stringValue)
        } else if resp == .alertThirdButtonReturn {
            setCustomWatchFeed(for: item, feed: nil)
        }
    }

    @discardableResult
    func recordUpdateFailure(_ item: DepItem, reason: String, isStructural: Bool) -> Bool {
        let key = manualAppStorageKey(item)
        var counts = failureCounts
        let nextCount = (counts[key] ?? 0) + 1
        counts[key] = nextCount
        failureCounts = counts
        UserDefaults.standard.set(counts, forKey: failureCountsStorageKey)
        if isStructural || nextCount >= 2 {
            let cleanReason = isStructural
                ? reason
                : "Auto-switched to Vendor Managed after \(nextCount) failed attempts (\(reason))"
            recordManualOnlyApp(item, reason: cleanReason)
            return true
        }
        return false
    }

    func isEffectivelyOutdated(_ item: DepItem) -> Bool {
        guard item.isOutdated && !item.isPinned && item.brokenReason == nil else { return false }
        if isVersionSkipped(item) { return false }
        if isLearnedManualOnly(item) { return false }
        return true
    }

    func canAutoUpdate(_ item: DepItem) -> Bool {
        if item.isPinned || item.brokenReason != nil { return false }
        if hasUnknownVersion(item) || isVersionSkipped(item) { return false }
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
                        let key = self.manualAppStorageKey(item)
                        if self.failureCounts[key] != nil {
                            var counts = self.failureCounts
                            counts.removeValue(forKey: key)
                            self.failureCounts = counts
                            UserDefaults.standard.set(counts, forKey: self.failureCountsStorageKey)
                        }
                        if let rPath = relaunchTargetAfterUpdate {
                            self.relaunchAppBundle(at: rPath)
                        }
                        self.statusMessage = finalRes.message
                    } else {
                        self.failedIds.insert(item.id)
                        let switched = self.recordUpdateFailure(
                            item,
                            reason: learnedManualReason ?? finalRes.message,
                            isStructural: learnedManualReason != nil
                        )
                        self.statusMessage = switched
                            ? "\(item.name) switched to Vendor Managed (update via vendor website or inside the app)."
                            : finalRes.message
                    }
                    self.isUpdating = false
                    self.updatingId = nil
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
            var switchedToVendorCount = 0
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
                let isDirectArchiveManager = item.manager == "Sparkle Appcast"
                    || item.manager == "Sparkle + Vendor Cask"
                    || item.manager == "Vendor Website"
                    || item.manager == "GitHub Releases"
                    || item.manager == "Custom Feed"
                if isDirectArchiveManager,
                   let dl = item.downloadUrl, let path = item.appPath {
                    let stagedRes = self.stageSparkleUpdate(item: item, downloadUrl: dl, targetAppPath: path)
                    guard let staged = stagedRes.staged else {
                        let errMsg = stagedRes.error ?? "Failed staging \(item.name)."
                        let learnedReason = stagedRes.manualOnlyReason
                        let semSwitch = DispatchSemaphore(value: 0)
                        var didSwitch = false
                        DispatchQueue.main.async {
                            self.logOutput += "\n[\(item.manager)] \(errMsg)"
                            self.failedIds.insert(item.id)
                            didSwitch = self.recordUpdateFailure(
                                item,
                                reason: learnedReason ?? errMsg,
                                isStructural: learnedReason != nil
                            )
                            semSwitch.signal()
                        }
                        _ = semSwitch.wait(timeout: .now() + 2)
                        if didSwitch { switchedToVendorCount += 1 }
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
                var notes: [String] = []
                if switchedToVendorCount > 0 {
                    notes.append("\(switchedToVendorCount) switched to Vendor Managed")
                }
                if skippedManualCount > 0 {
                    notes.append("\(skippedManualCount) vendor-managed")
                }
                let suffix = notes.isEmpty ? "" : " · " + notes.joined(separator: " · ")
                self.statusMessage = "Completed \(okCount)/\(targets.count) app updates\(suffix)."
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

    // MARK: - Unified Refresh All

    func refreshAllModules() {
        guard !isUpdating else { return }
        statusMessage = "Refreshing all Xguard modules..."
        refreshSystemIndicators()
        if !isScanning { scanDependencies(forceRefresh: true) }
        if !isLoadingMacSpecs { loadMacSpecs() }
        if !isLoadingStartupApps { loadStartupApps() }
        if !isLoadingSystemLoad { loadSystemLoadSnapshot() }
        if !isLoadingBackups { loadBackups() }
        if !isLoadingSnapshots { loadApfsSnapshots() }
        if !isLoadingDiskHealth { loadDiskHealth() }
        if !isLoadingAgents { loadLaunchAgents() }
        if !isLoadingPower { loadPowerStatus() }
        if !isCheckingSelfUpdate { checkSelfUpdatesAndSecurity() }
    }

    // MARK: - Tranche 2: SSD / DriveDx-Style SMART Health, Trash & Disk Repair

    private func parsePlistOutput(_ stdout: String) -> [String: Any]? {
        guard let data = stdout.data(using: .utf8),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any] else {
            return nil
        }
        return dict
    }

    private func measureTrashBytes() -> Int64 {
        let trashPath = homePath(".Trash")
        let fm = FileManager.default
        guard fm.fileExists(atPath: trashPath) else { return -1 }
        let topEntries: [String]
        do {
            topEntries = try fm.contentsOfDirectory(atPath: trashPath).filter { $0 != ".DS_Store" }
        } catch {
            // macOS TCC blocks direct ~/.Trash enumeration without Full Disk Access — let Finder handle it
            return -1
        }
        if topEntries.isEmpty { return 0 }
        guard let enumerator = fm.enumerator(atPath: trashPath) else { return -1 }
        var total: Int64 = 0
        var scanned = 0
        while let rel = enumerator.nextObject() as? String {
            scanned += 1
            if scanned > 15000 { break }
            let full = trashPath + "/" + rel
            if let attrs = try? fm.attributesOfItem(atPath: full),
               let ftype = attrs[.type] as? FileAttributeType,
               ftype == .typeRegular,
               let sz = attrs[.size] as? NSNumber {
                total += sz.int64Value
            }
        }
        return max(total, 1)
    }

    private func findSmartctlBinary() -> String? {
        let candidates = [
            "/opt/homebrew/sbin/smartctl",
            "/opt/homebrew/bin/smartctl",
            "/usr/local/sbin/smartctl",
            "/usr/local/bin/smartctl"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    func loadDiskHealth() {
        guard !isLoadingDiskHealth else { return }
        isLoadingDiskHealth = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let diskInfo = self.computeRootDiskSpace()
            let trashBytes = self.measureTrashBytes()
            let fmt = ByteCountFormatter()
            fmt.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
            fmt.countStyle = .file
            let trashLabel: String
            if trashBytes < 0 {
                trashLabel = "Finder"
            } else if trashBytes == 0 {
                trashLabel = "Empty"
            } else {
                trashLabel = fmt.string(fromByteCount: trashBytes)
            }

            let rootRes = self.runShell("/usr/sbin/diskutil info -plist / 2>/dev/null")
            let dataRes = self.runShell("/usr/sbin/diskutil info -plist /System/Volumes/Data 2>/dev/null")
            let rootPlist = self.parsePlistOutput(rootRes.stdout) ?? [:]
            let dataPlist = self.parsePlistOutput(dataRes.stdout) ?? [:]

            let bootDeviceId = (dataPlist["DeviceIdentifier"] as? String)
                ?? (rootPlist["DeviceIdentifier"] as? String)
                ?? "disk1s1"
            let parentWhole = (rootPlist["ParentWholeDisk"] as? String)
                ?? (dataPlist["ParentWholeDisk"] as? String)
                ?? "disk0"
            let apfsContainerId = (rootPlist["APFSContainerReference"] as? String)
                ?? (dataPlist["APFSContainerReference"] as? String)
            let fsName = (dataPlist["FilesystemName"] as? String)
                ?? (rootPlist["FilesystemName"] as? String)
                ?? (rootPlist["FilesystemType"] as? String)
                ?? "APFS"
            let isFileVault = (dataPlist["FileVault"] as? Bool)
                ?? (rootPlist["FileVault"] as? Bool)
                ?? (dataPlist["Encryption"] as? Bool)
                ?? false
            let isCoreStorage = (rootPlist["CoreStorageCompositeDisk"] as? Bool) == true
                || (rootPlist["CoreStorageUUID"] as? String) != nil

            // Resolve real physical whole disk (e.g. disk0 behind synthesized APFS container disk3)
            var physicalWholeDisk = parentWhole
            let containerRes = self.runShell("/usr/sbin/diskutil info -plist " + self.shellEscape(parentWhole) + " 2>/dev/null")
            let containerPlist = self.parsePlistOutput(containerRes.stdout) ?? [:]
            if let stores = containerPlist["APFSPhysicalStores"] as? [[String: Any]],
               let firstStore = stores.first?["APFSPhysicalStore"] as? String, !firstStore.isEmpty {
                let storeInfo = self.parsePlistOutput(self.runShell("/usr/sbin/diskutil info -plist " + self.shellEscape(firstStore) + " 2>/dev/null").stdout) ?? [:]
                if let physParent = storeInfo["ParentWholeDisk"] as? String, !physParent.isEmpty {
                    physicalWholeDisk = physParent
                }
            } else if containerPlist["SolidState"] == nil {
                let disk0Info = self.parsePlistOutput(self.runShell("/usr/sbin/diskutil info -plist disk0 2>/dev/null").stdout) ?? [:]
                if disk0Info["DeviceIdentifier"] != nil {
                    physicalWholeDisk = "disk0"
                }
            }

            let physPlist = self.parsePlistOutput(self.runShell("/usr/sbin/diskutil info -plist " + self.shellEscape(physicalWholeDisk) + " 2>/dev/null").stdout) ?? containerPlist
            var isSolidState = (physPlist["SolidState"] as? Bool)
                ?? (containerPlist["SolidState"] as? Bool)
                ?? (rootPlist["SolidState"] as? Bool)
                ?? true
            var protocolLabel = (physPlist["BusProtocol"] as? String)
                ?? (containerPlist["BusProtocol"] as? String)
                ?? "Internal"
            var smartStatus = (physPlist["SMARTStatus"] as? String)
                ?? (containerPlist["SMARTStatus"] as? String)
                ?? "Not Reported"

            // Enrich from SPNVMeDataType if needed
            let nvmeOut = self.runShell("/usr/sbin/system_profiler SPNVMeDataType -json 2>/dev/null")
            if let nvmeData = nvmeOut.stdout.data(using: .utf8),
               let nvmeRoot = try? JSONSerialization.jsonObject(with: nvmeData) as? [String: Any],
               let controllers = nvmeRoot["SPNVMeDataType"] as? [[String: Any]] {
                for ctrl in controllers {
                    if let items = ctrl["_items"] as? [[String: Any]], let first = items.first {
                        isSolidState = true
                        if protocolLabel == "Internal" || protocolLabel.isEmpty {
                            protocolLabel = "Apple Fabric / NVMe"
                        }
                        if let spSmart = first["smart_status"] as? String, !spSmart.isEmpty {
                            smartStatus = spSmart
                        }
                    }
                }
            }

            // DriveDx-style extended telemetry via smartctl (smartmontools) when available
            var smartctlAvailable = false
            var healthPct: Int? = nil
            var wearPct: Int? = nil
            var tempC: Int? = nil
            var writtenLabel: String? = nil
            var powerHours: Int? = nil
            var sparePct: Int? = nil
            var mediaErrs: Int? = nil
            var unsafeShut: Int? = nil

            if let smartBin = self.findSmartctlBinary() {
                smartctlAvailable = true
                let sRes = self.runShell(self.shellEscape(smartBin) + " -j -a /dev/" + self.shellEscape(physicalWholeDisk) + " 2>/dev/null")
                if let sData = sRes.stdout.data(using: .utf8),
                   let sJson = try? JSONSerialization.jsonObject(with: sData) as? [String: Any] {
                    if let sStatus = sJson["smart_status"] as? [String: Any], let passed = sStatus["passed"] as? Bool {
                        smartStatus = passed ? "Verified (SMART Passed)" : "Failing (SMART Error)"
                    }
                    if let nvme = sJson["nvme_smart_health_information_log"] as? [String: Any] {
                        if let pctUsed = nvme["percentage_used"] as? Int {
                            wearPct = pctUsed
                            healthPct = max(0, min(100, 100 - pctUsed))
                        }
                        if let t = nvme["temperature"] as? Int {
                            tempC = t
                        }
                        if let sp = nvme["available_spare"] as? Int {
                            sparePct = sp
                        }
                        if let hrs = nvme["power_on_hours"] as? Int {
                            powerHours = hrs
                        }
                        if let me = nvme["media_errors"] as? Int {
                            mediaErrs = me
                        }
                        if let us = nvme["unsafe_shutdowns"] as? Int {
                            unsafeShut = us
                        }
                        if let units = nvme["data_units_written"] as? NSNumber {
                            let bytesWritten = units.doubleValue * 512000.0
                            let tb = bytesWritten / 1_000_000_000_000.0
                            if tb >= 1.0 {
                                writtenLabel = String(format: "%.1f TB", tb)
                            } else {
                                let gb = bytesWritten / 1_000_000_000.0
                                writtenLabel = String(format: "%.0f GB", gb)
                            }
                        }
                    } else {
                        if let tDict = sJson["temperature"] as? [String: Any], let curT = tDict["current"] as? Int {
                            tempC = curT
                        }
                        if let pDict = sJson["power_on_time"] as? [String: Any], let hrs = pDict["hours"] as? Int {
                            powerHours = hrs
                        }
                    }
                }
            }

            let driveTypeLabel = isSolidState ? "SSD (Solid State)" : "HDD (Rotational)"
            let timeFmt = DateFormatter()
            timeFmt.dateFormat = "HH:mm:ss"

            let report = DiskHealthReport(
                isSolidState: isSolidState,
                driveTypeLabel: driveTypeLabel,
                protocolLabel: protocolLabel,
                fileSystemLabel: fsName,
                isFileVaultEncrypted: isFileVault,
                isCoreStorageEncrypted: isCoreStorage,
                bootDeviceId: bootDeviceId,
                wholeDiskId: physicalWholeDisk,
                apfsContainerId: apfsContainerId,
                smartStatusLabel: smartStatus,
                smartctlAvailable: smartctlAvailable,
                healthPercent: healthPct,
                wearPercent: wearPct,
                temperatureC: tempC,
                dataWrittenLabel: writtenLabel,
                powerOnHours: powerHours,
                availableSparePercent: sparePct,
                mediaErrors: mediaErrs,
                unsafeShutdowns: unsafeShut,
                trashSizeLabel: trashLabel,
                trashBytes: trashBytes,
                collectedAt: timeFmt.string(from: Date())
            )

            DispatchQueue.main.async {
                if let diskInfo = diskInfo {
                    self.diskSpaceInfo = diskInfo
                }
                self.diskHealth = report
                self.isLoadingDiskHealth = false
            }
        }
    }

    func emptyMacTrash() {
        guard !isEmptyingTrash else { return }
        let knownBytes = diskHealth?.trashBytes ?? -1
        let sizePart = (knownBytes > 0 && diskHealth != nil) ? " (\(diskHealth!.trashSizeLabel))" : ""
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Empty Mac Trash\(sizePart)?"
        alert.informativeText = "All files currently in your Trash will be permanently erased via Finder to reclaim disk space. This cannot be undone."
        alert.addButton(withTitle: "Empty Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        isEmptyingTrash = true
        statusMessage = "Emptying Mac Trash via Finder..."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let osa = self.runShell("/usr/bin/osascript -e 'tell application \"Finder\" to empty trash' 2>&1")
            let osaMsg = (osa.stdout + " " + osa.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            var ok = (osa.status == 0)
            let automationDenied = !ok && (osaMsg.contains("-1743") || osaMsg.lowercased().contains("not authorized") || osaMsg.lowercased().contains("not permitted"))
            if !ok && !automationDenied {
                let trashPath = self.homePath(".Trash")
                let fm = FileManager.default
                if let entries = try? fm.contentsOfDirectory(atPath: trashPath) {
                    var removedAny = true
                    for e in entries where e != ".DS_Store" {
                        do {
                            try fm.removeItem(atPath: trashPath + "/" + e)
                        } catch {
                            removedAny = false
                        }
                    }
                    ok = removedAny
                }
            }
            if ok { usleep(350_000) }
            DispatchQueue.main.async {
                self.isEmptyingTrash = false
                if ok {
                    self.statusMessage = "Trash emptied cleanly via Finder — refreshing storage metrics."
                    self.loadDiskHealth()
                } else if automationDenied {
                    self.statusMessage = "macOS Automation permission required so Xguard can ask Finder to empty Trash."
                    let permAlert = NSAlert()
                    permAlert.alertStyle = .informational
                    permAlert.messageText = "Finder Automation Permission Needed"
                    permAlert.informativeText = "To empty the Trash without needing Full Disk Access, macOS requires allowing Xguard to control Finder under Privacy & Security → Automation."
                    permAlert.addButton(withTitle: "Open Automation Settings…")
                    permAlert.addButton(withTitle: "Cancel")
                    if permAlert.runModal() == .alertFirstButtonReturn,
                       let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                        NSWorkspace.shared.open(url)
                    }
                } else {
                    self.statusMessage = "Some locked Trash items could not be removed (try Finder → Empty Trash)."
                    self.loadDiskHealth()
                }
            }
        }
    }

    func runCommandInAppleTerminal(title: String, explanation: String, command: String, confirmBeforeRun: Bool = false) {
        let safeTitle = title.replacingOccurrences(of: "'", with: "")
        let safeExplain = explanation.replacingOccurrences(of: "'", with: "")
        let headerCmd = "clear; printf '\\n====================================================\\n  Xguard — \(safeTitle)\\n====================================================\\n'; printf '%s\\n\\n' '\(safeExplain)'; printf 'Command: %s\\n\\n' '\(command.replacingOccurrences(of: "'", with: "'\\''"))'"
        let fullShell: String
        if confirmBeforeRun {
            fullShell = headerCmd + "; read -r '?Press ENTER to execute (or Ctrl+C to cancel)... '; " + command + "; printf '\\nDone. Return to Xguard and click Refresh All.\\n'"
        } else {
            fullShell = headerCmd + "; " + command + "; printf '\\nDone. Return to Xguard and click Refresh All.\\n'"
        }
        let escaped = fullShell
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = self?.runShell("/usr/bin/osascript -e " + (self?.shellEscape(script) ?? ""))
        }
        statusMessage = "Opened Apple Terminal for: \(title)"
    }

    func installSmartmontoolsViaTerminal() {
        runCommandInAppleTerminal(
            title: "Install smartmontools (SSD SMART Telemetry)",
            explanation: "Installs Homebrew smartmontools (smartctl) so Xguard can read DriveDx-style SSD wear %, TBW written, temperature, and spare blocks with zero background daemon.",
            command: "brew install smartmontools",
            confirmBeforeRun: true
        )
    }

    // MARK: - Tranche 2: RAM / Relief & Live System Load

    func loadSystemLoadSnapshot() {
        guard !isLoadingSystemLoad else { return }
        isLoadingSystemLoad = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
            let totalGB = totalBytes / 1_073_741_824.0
            let coreCount = max(1, ProcessInfo.processInfo.activeProcessorCount)

            // Memory Pressure (1 = Normal, 2 = Warning, 4 = Critical)
            let pOut = self.runShell("/usr/sbin/sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let pressureCode = Int(pOut) ?? 1
            let pressureLabel: String
            switch pressureCode {
            case 4: pressureLabel = "Critical"
            case 2: pressureLabel = "Warning"
            default: pressureLabel = "Normal"
            }

            // Used RAM via vm_stat
            let vmOut = self.runShell("/usr/bin/vm_stat 2>/dev/null").stdout
            var pageSize: Double = 16384.0
            if let rx = try? NSRegularExpression(pattern: "page size of ([0-9]+) bytes", options: []),
               let m = rx.firstMatch(in: vmOut, range: NSRange(vmOut.startIndex..., in: vmOut)),
               let r = Range(m.range(at: 1), in: vmOut),
               let parsedPage = Double(vmOut[r]) {
                pageSize = parsedPage
            }
            let extractVmPages = { (key: String) -> Double in
                for line in vmOut.components(separatedBy: .newlines) {
                    if line.hasPrefix(key) {
                        let digits = line.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
                        return Double(digits) ?? 0
                    }
                }
                return 0
            }
            let activePages = extractVmPages("Pages active:")
            let wiredPages = extractVmPages("Pages wired down:")
            let compressedPages = extractVmPages("Pages occupied by compressor:")
            let speculativePages = extractVmPages("Pages speculative:")
            let usedBytes = (activePages + wiredPages + compressedPages + speculativePages) * pageSize
            let usedGB = min(totalGB, max(0.0, usedBytes / 1_073_741_824.0))
            let usedFrac = totalGB > 0 ? min(1.0, max(0.0, usedGB / totalGB)) : 0.0

            // Swap usage via sysctl vm.swapusage
            let swapRaw = self.runShell("/usr/sbin/sysctl -n vm.swapusage 2>/dev/null").stdout
            var swapUsedMB: Double = 0
            var swapLabel = "0 MB"
            if let rx = try? NSRegularExpression(pattern: "used = ([0-9.]+)([MG])", options: []),
               let m = rx.firstMatch(in: swapRaw, range: NSRange(swapRaw.startIndex..., in: swapRaw)),
               let valR = Range(m.range(at: 1), in: swapRaw),
               let unitR = Range(m.range(at: 2), in: swapRaw),
               let val = Double(swapRaw[valR]) {
                let unit = String(swapRaw[unitR])
                swapUsedMB = (unit == "G") ? (val * 1024.0) : val
                if swapUsedMB >= 1024.0 {
                    swapLabel = String(format: "%.2f GB", swapUsedMB / 1024.0)
                } else {
                    swapLabel = String(format: "%.0f MB", swapUsedMB)
                }
            }

            // Map regular GUI running apps so only safe user apps can be Quit
            let myBundleId = Bundle.main.bundleIdentifier ?? "com.sequoia.depguard"
            var safeQuitPids = Set<Int32>()
            var guiAppNames: [Int32: String] = [:]
            for app in NSWorkspace.shared.runningApplications {
                if app.activationPolicy == .regular {
                    let bid = app.bundleIdentifier ?? ""
                    if bid != "com.apple.finder" && bid != myBundleId {
                        safeQuitPids.insert(app.processIdentifier)
                    }
                    if let localized = app.localizedName, !localized.isEmpty {
                        guiAppNames[app.processIdentifier] = localized
                    }
                }
            }

            // Top processes by CPU
            let psOut = self.runShell("/bin/ps -Arcwwwxo pid=,pcpu=,rss=,comm= 2>/dev/null").stdout
            var totalCpuSum: Double = 0
            var topList: [SystemProcessEntry] = []
            for rawLine in psOut.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { continue }
                let parts = line.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
                guard parts.count >= 4,
                      let pid = Int32(parts[0]),
                      let cpu = Double(parts[1]),
                      let rssKB = Double(parts[2]) else { continue }
                totalCpuSum += cpu
                if topList.count < 5 {
                    let rawComm = String(parts[3]).trimmingCharacters(in: .whitespaces)
                    let baseName = guiAppNames[pid] ?? URL(fileURLWithPath: rawComm).lastPathComponent
                    if baseName == "ps" || baseName == "zsh" { continue }
                    topList.append(SystemProcessEntry(
                        id: "proc:\(pid)",
                        pid: pid,
                        name: baseName,
                        cpuPercent: cpu,
                        memoryMB: rssKB / 1024.0,
                        canQuitSafely: safeQuitPids.contains(pid)
                    ))
                }
            }

            let normalizedCpu = min(100.0, max(0.0, totalCpuSum / Double(coreCount)))
            let tf = DateFormatter()
            tf.dateFormat = "HH:mm:ss"

            let snap = SystemLoadSnapshot(
                cpuTotalPercent: normalizedCpu,
                memoryUsedGB: usedGB,
                memoryTotalGB: totalGB,
                memoryUsedFraction: usedFrac,
                swapUsedLabel: swapLabel,
                swapUsedMB: swapUsedMB,
                pressureLevel: pressureLabel,
                topProcesses: topList,
                collectedAt: tf.string(from: Date())
            )

            DispatchQueue.main.async {
                self.systemLoad = snap
                self.isLoadingSystemLoad = false
            }
        }
    }

    func quitProcessSafely(pid: Int32, name: String) {
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular,
              app.bundleIdentifier != "com.apple.finder",
              app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            statusMessage = "\(name) is a system/background process — manage it in Activity Monitor."
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Quit \(name)?"
        alert.informativeText = "Sends a normal Quit signal to \(name) so it can save open documents and free up CPU & RAM safely."
        alert.addButton(withTitle: "Quit \(name)")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        _ = app.terminate()
        statusMessage = "Requested \(name) to quit — refreshing system load..."
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.loadSystemLoadSnapshot()
        }
    }

    func openActivityMonitor(tab: Int) {
        let isNetwork = (tab == 4)
        let targetTab = isNetwork ? 4 : 0
        let sortCol = isNetwork ? "bytesIn" : "CPUUsage"
        let label = isNetwork ? "Network" : "CPU (sorted by highest load)"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            // 1. Gracefully close any running Activity Monitor instance so macOS applies the fresh tab & sort
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.ActivityMonitor")
            if !running.isEmpty {
                DispatchQueue.main.async {
                    for app in running where !app.isTerminated {
                        _ = app.terminate()
                    }
                }
                let deadline = Date().addingTimeInterval(1.4)
                while Date() < deadline {
                    if running.allSatisfy({ $0.isTerminated }) { break }
                    usleep(80_000)
                }
            }

            // 2. Remove saved window state so macOS Resume does not restore the previous tab (e.g. Network)
            let fm = FileManager.default
            let savedStates = [
                self.homePath("Library/Saved Application State/com.apple.ActivityMonitor.savedState"),
                self.homePath("Library/Containers/com.apple.ActivityMonitor/Data/Library/Saved Application State/com.apple.ActivityMonitor.savedState")
            ]
            for st in savedStates where fm.fileExists(atPath: st) {
                try? fm.removeItem(atPath: st)
            }

            // 3. Write Activity Monitor tab & sort preferences (standard + container plist if present)
            let domain = "com.apple.ActivityMonitor"
            var targets = [domain]
            let containerPlist = self.homePath("Library/Containers/com.apple.ActivityMonitor/Data/Library/Preferences/com.apple.ActivityMonitor")
            if fm.fileExists(atPath: containerPlist + ".plist") {
                targets.append(containerPlist)
            }
            for t in targets {
                let esc = self.shellEscape(t)
                _ = self.runShell("/usr/bin/defaults write " + esc + " OpenMainWindow -bool true")
                _ = self.runShell("/usr/bin/defaults write " + esc + " NSQuitAlwaysKeepsWindows -bool false")
                _ = self.runShell("/usr/bin/defaults write " + esc + " SelectedTab -int \(targetTab)")
                _ = self.runShell("/usr/bin/defaults write " + esc + " CurrentTab -int \(targetTab)")
                _ = self.runShell("/usr/bin/defaults write " + esc + " ShowCategory -int 100")
                _ = self.runShell("/usr/bin/defaults write " + esc + " SortColumn -string " + self.shellEscape(sortCol))
                _ = self.runShell("/usr/bin/defaults write " + esc + " SortDirection -int 0")
            }
            CFPreferencesAppSynchronize(domain as CFString)
            usleep(180_000)

            // 4. Launch fresh Activity Monitor window on requested tab
            DispatchQueue.main.async {
                let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
                self.statusMessage = "Opened Activity Monitor on \(label) tab."
            }
        }
    }

    func runDnsFlushInTerminal() {
        runCommandInAppleTerminal(
            title: "DNS Cache Flush",
            explanation: "Clears the local macOS DNS resolver cache (dscacheutil & mDNSResponder) to resolve stale hostnames or network lookup issues without closing any apps.",
            command: "sudo dscacheutil -flushcache && sudo killall -HUP mDNSResponder",
            confirmBeforeRun: true
        )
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

    private struct MemorySlotSnapshot {
        let totalGB: Int
        let summary: String
        let totalSlots: Int
        let usedSlots: Int
        let slots: [[String: String]]
    }

    private func collectMemorySlotSnapshot() -> MemorySlotSnapshot {
        let memBytes = ProcessInfo.processInfo.physicalMemory
        let memGb = Int(round(Double(memBytes) / 1_073_741_824.0))
        let spMem = self.runShell("/usr/sbin/system_profiler SPMemoryDataType 2>/dev/null || true").stdout

        var slots: [[String: String]] = []
        var curSlotName: String? = nil
        var curSlotInfo: [String: String] = [:]
        var unifiedType = ""
        var unifiedMfg = ""

        func flushSlot() {
            if let name = curSlotName {
                var entry = curSlotInfo
                entry["slot"] = name
                slots.append(entry)
            }
            curSlotName = nil
            curSlotInfo = [:]
        }

        for rawLine in spMem.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasSuffix(":") && !line.contains(": ") {
                let header = String(line.dropLast()).trimmingCharacters(in: .whitespaces)
                if header.contains("DIMM") || header.contains("BANK") || header.hasPrefix("Slot ") {
                    flushSlot()
                    curSlotName = header
                }
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if curSlotName != nil {
                    if ["Size", "Type", "Speed", "Status", "Manufacturer"].contains(key) {
                        curSlotInfo[key.lowercased()] = val
                    }
                } else {
                    if key == "Type" && unifiedType.isEmpty { unifiedType = val }
                    else if key == "Manufacturer" && unifiedMfg.isEmpty { unifiedMfg = val }
                }
            }
        }
        flushSlot()

        if !slots.isEmpty {
            let used = slots.filter {
                let sz = ($0["size"] ?? "").lowercased()
                return !sz.isEmpty && sz != "empty" && sz != "0" && sz != "0 kb"
            }
            let usedDesc = used.map { s -> String in
                let nm = s["slot"] ?? "Slot"
                let sz = s["size"] ?? ""
                let tp = s["type"] ?? ""
                let sp = s["speed"] ?? ""
                return [nm, sz, tp, sp].filter { !$0.isEmpty && $0.lowercased() != "empty" }.joined(separator: " ")
            }.joined(separator: "; ")
            let summary = usedDesc.isEmpty
                ? "\(memGb) GB (\(used.count)/\(slots.count) slots used)"
                : "\(memGb) GB (\(used.count)/\(slots.count) slots used: \(usedDesc))"
            return MemorySlotSnapshot(totalGB: memGb, summary: summary, totalSlots: slots.count, usedSlots: used.count, slots: slots)
        }

        var parts: [String] = ["\(memGb) GB"]
        if !unifiedType.isEmpty {
            parts.append("Unified \(unifiedType)")
        } else {
            parts.append("Unified / Physical RAM")
        }
        if !unifiedMfg.isEmpty {
            parts.append("(\(unifiedMfg), SoC integrated)")
        } else {
            #if arch(arm64)
            parts.append("(SoC integrated — no DIMM slots)")
            #endif
        }
        return MemorySlotSnapshot(totalGB: memGb, summary: parts.joined(separator: " "), totalSlots: 0, usedSlots: 0, slots: [])
    }

    private func collectNetworkIpDetails() -> (primaryIp: String, summary: String, interfaces: [[String: String]]) {
        let portOut = self.runShell("/usr/sbin/networksetup -listallhardwareports 2>/dev/null || true").stdout
        var deviceToPort: [String: String] = [:]
        var currentPort = ""
        for rawLine in portOut.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Hardware Port:") {
                currentPort = line.replacingOccurrences(of: "Hardware Port:", with: "").trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("Device:") {
                let dev = line.replacingOccurrences(of: "Device:", with: "").trimmingCharacters(in: .whitespaces)
                if !dev.isEmpty && !currentPort.isEmpty {
                    deviceToPort[dev] = currentPort
                }
            }
        }

        var interfaces: [[String: String]] = []
        var candidates = Array(deviceToPort.keys).sorted()
        for fallbackDev in ["en0", "en1", "en2", "en3", "en4"] where !candidates.contains(fallbackDev) {
            candidates.append(fallbackDev)
        }
        for dev in candidates {
            let ip = self.runShell("/usr/sbin/ipconfig getifaddr \(dev) 2>/dev/null || true").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ip.isEmpty {
                interfaces.append([
                    "interface": dev,
                    "port": deviceToPort[dev] ?? "Network",
                    "ipv4": ip
                ])
            }
        }

        let primary = interfaces.first?["ipv4"] ?? "Offline / Local"
        let summary = interfaces.isEmpty
            ? "Offline / Local"
            : interfaces.map { "\($0["ipv4"] ?? "") (\($0["interface"] ?? "") · \($0["port"] ?? "Network"))" }.joined(separator: " | ")
        return (primary, summary, interfaces)
    }

    private func collectRecentErrorLogs() -> (consoleErrors: [String], crashReports: [[String: String]], xguardErrors: [String]) {
        // 1. Recent macOS Unified Log / Console errors & faults (last 30 min, 5s hard timeout)
        let logCmd = "/usr/bin/perl -e 'alarm 5; exec @ARGV' /usr/bin/log show --last 30m --style compact --predicate 'messageType == 16 OR messageType == 17' 2>/dev/null | tail -n 55 || true"
        let rawConsole = self.runShell(logCmd).stdout
        var consoleErrors: [String] = []
        for rawLine in rawConsole.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("Filtering the log data") || line.hasPrefix("Timestamp ") { continue }
            consoleErrors.append(line)
        }
        if consoleErrors.count > 50 {
            consoleErrors = Array(consoleErrors.suffix(50))
        }

        // 2. Recent Crash / Diagnostic Reports (last 7 days)
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        let isoFmt = ISO8601DateFormatter()
        let reportDirs = [
            NSHomeDirectory() + "/Library/Logs/DiagnosticReports",
            "/Library/Logs/DiagnosticReports"
        ]
        var crashTuples: [(Date, [String: String])] = []
        for dir in reportDirs {
            guard let files = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for fname in files where fname.hasSuffix(".ips") || fname.hasSuffix(".crash") {
                let full = (dir as NSString).appendingPathComponent(fname)
                guard let attrs = try? fm.attributesOfItem(atPath: full),
                      let mdate = attrs[.modificationDate] as? Date,
                      mdate >= cutoff else { continue }
                let procName = fname.components(separatedBy: "-").first ?? fname
                crashTuples.append((mdate, [
                    "fileName": fname,
                    "process": procName,
                    "modifiedAt": isoFmt.string(from: mdate),
                    "path": full
                ]))
            }
        }
        crashTuples.sort { $0.0 > $1.0 }
        let crashReports = Array(crashTuples.prefix(30)).map { $0.1 }

        // 3. Xguard live & scheduled updater error/warning lines
        var combinedXguard = self.logOutput
        let schedPath = NSHomeDirectory() + "/" + self.scheduledLogRelPath
        if let schedText = try? String(contentsOfFile: schedPath, encoding: .utf8) {
            combinedXguard += "\n" + schedText
        }
        let keywords = ["error", "failed", "failure", "warn", "warning", "denied", "not permitted", "blocked", "timeout", "crash", "mismatch"]
        var xguardErrors: [String] = []
        var seen = Set<String>()
        for rawLine in combinedXguard.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let low = line.lowercased()
            if keywords.contains(where: { low.contains($0) }) && !seen.contains(line) {
                seen.insert(line)
                xguardErrors.append(line)
            }
        }
        if xguardErrors.count > 40 {
            xguardErrors = Array(xguardErrors.suffix(40))
        }

        return (consoleErrors, crashReports, xguardErrors)
    }

    private func collectHardwareAndSoftwareSnapshot() -> (
        modelTitle: String,
        chipSummary: String,
        isPortableMac: Bool,
        hwRows: [MacSpecRow],
        swRows: [MacSpecRow],
        hardwareDict: [String: Any],
        softwareBaseDict: [String: Any],
        memSlot: MemorySlotSnapshot,
        netInfo: (primaryIp: String, summary: String, interfaces: [[String: String]]),
        gpuModels: [String],
        displayRes: [String],
        diskSummary: String,
        uptimeStr: String,
        uptimeSeconds: Int
    ) {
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
        var gpuCores: [String] = []
        var displayRes: [String] = []
        var lastDisplayIdx: Int? = nil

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
            } else if line.hasPrefix("Total Number of Cores:") {
                let c = line.replacingOccurrences(of: "Total Number of Cores:", with: "").trimmingCharacters(in: .whitespaces)
                if !c.isEmpty && !gpuModels.isEmpty { gpuCores.append("\(c) GPU cores") }
            } else if line.hasPrefix("Resolution:") {
                let r = line.replacingOccurrences(of: "Resolution:", with: "").trimmingCharacters(in: .whitespaces)
                if !r.isEmpty {
                    displayRes.append(r)
                    lastDisplayIdx = displayRes.count - 1
                }
            } else if line.hasPrefix("UI Looks like:"), let idx = lastDisplayIdx {
                let ui = line.replacingOccurrences(of: "UI Looks like:", with: "").trimmingCharacters(in: .whitespaces)
                if !ui.isEmpty && !displayRes[idx].contains("UI:") {
                    displayRes[idx] += " (UI: \(ui))"
                }
            }
        }

        let memSlot = self.collectMemorySlotSnapshot()
        let netInfo = self.collectNetworkIpDetails()

        var coreSummary = totalCores.isEmpty ? "\(ProcessInfo.processInfo.processorCount) cores" : "\(totalCores) cores"
        if !pCores.isEmpty && !eCores.isEmpty {
            coreSummary += " (\(pCores) Performance + \(eCores) Efficiency)"
        }

        let fmt = ByteCountFormatter()
        fmt.allowedUnits = [.useGB, .useTB]
        fmt.countStyle = .decimal
        var diskSummary = "Unavailable"
        var diskTotalStr = ""
        var diskFreeStr = ""
        var diskUsedStr = ""
        let bootVolumeName = (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? "Macintosh HD"
        if let fs = try? FileManager.default.attributesOfFileSystem(forPath: "/"),
           let total = fs[.systemSize] as? NSNumber,
           let free = fs[.systemFreeSize] as? NSNumber {
            let totalBytes = total.int64Value
            let freeBytes = free.int64Value
            let usedBytes = max(0, totalBytes - freeBytes)
            diskTotalStr = fmt.string(fromByteCount: totalBytes)
            diskFreeStr = fmt.string(fromByteCount: freeBytes)
            diskUsedStr = fmt.string(fromByteCount: usedBytes)
            diskSummary = "\(diskFreeStr) available of \(diskTotalStr) (\(diskUsedStr) used · \(bootVolumeName))"
        }

        let battOut = self.runShell("/usr/bin/pmset -g batt 2>/dev/null || true").stdout
        let hasBattery = battOut.contains("InternalBattery")
        var powerSummary = "Desktop AC Power (No Internal Battery)"
        if hasBattery {
            let lines = battOut.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            if let bLine = lines.first(where: { $0.contains("InternalBattery") }) {
                powerSummary = bLine.replacingOccurrences(of: "\t", with: " ")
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
        let gpuLabel: String = {
            if gpuModels.isEmpty { return resolvedChip }
            let base = gpuModels.joined(separator: " · ")
            return gpuCores.isEmpty ? base : "\(base) (\(gpuCores.joined(separator: ", ")))"
        }()
        let displayLabel = displayRes.isEmpty ? "Built-in / External Display" : displayRes.joined(separator: " | ")

        var hwRows: [MacSpecRow] = [
            MacSpecRow(label: "Model", value: resolvedModel),
            MacSpecRow(label: "Chip / Processor", value: resolvedChip),
            MacSpecRow(label: "CPU Cores", value: coreSummary),
            MacSpecRow(label: "Architecture", value: archLabel),
            MacSpecRow(label: "Memory (RAM)", value: memSlot.summary),
            MacSpecRow(label: "Graphics (GPU)", value: gpuLabel),
            MacSpecRow(label: "Display(s)", value: displayLabel),
            MacSpecRow(label: "Boot Disk (/)", value: diskSummary),
            MacSpecRow(label: "Local IP Address", value: netInfo.summary),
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

        let osFull = "\(osName) \(osVer.isEmpty ? self.currentOSVersion : osVer)\(osBuild.isEmpty ? "" : " (\(osBuild))")"
        let hostLocalized = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

        let swRows: [MacSpecRow] = [
            MacSpecRow(label: "Operating System", value: osFull),
            MacSpecRow(label: "Kernel", value: kernel.isEmpty ? "Darwin" : kernel),
            MacSpecRow(label: "Computer Name", value: hostLocalized),
            MacSpecRow(label: "Current User", value: NSUserName()),
            MacSpecRow(label: "System Uptime", value: uptimeStr),
            MacSpecRow(label: "Security Posture", value: postureSummary),
            MacSpecRow(label: "Managed Apps", value: "\(self.items.count) tracked · \(self.loadPinnedTeamIds().count) Team ID(s) pinned"),
            MacSpecRow(label: "Homebrew", value: brewVer.isEmpty ? "Not installed" : brewVer),
            MacSpecRow(label: "Swift Toolchain", value: swiftVer.isEmpty ? "Not installed" : swiftVer),
            MacSpecRow(label: "Git", value: gitVer.isEmpty ? "Not installed" : gitVer)
        ]

        let memoryDict: [String: Any] = [
            "totalGB": memSlot.totalGB,
            "summary": memSlot.summary,
            "slotsTotal": memSlot.totalSlots,
            "slotsUsed": memSlot.usedSlots,
            "slots": memSlot.slots
        ]
        let storageDict: [String: Any] = [
            "volumeName": bootVolumeName,
            "total": diskTotalStr,
            "used": diskUsedStr,
            "available": diskFreeStr,
            "summary": diskSummary
        ]
        let graphicsDict: [String: Any] = [
            "summary": gpuLabel,
            "models": gpuModels.isEmpty ? [resolvedChip] : gpuModels
        ]
        let networkDict: [String: Any] = [
            "primaryIp": netInfo.primaryIp,
            "summary": netInfo.summary,
            "interfaces": netInfo.interfaces
        ]

        let hardwareDict: [String: Any] = [
            "model": resolvedModel,
            "processor": resolvedChip,
            "cpuCores": coreSummary,
            "architecture": archLabel,
            "memory": memoryDict,
            "storage": storageDict,
            "graphics": graphicsDict,
            "displays": displayRes.isEmpty ? [displayLabel] : displayRes,
            "network": networkDict,
            "power": powerSummary,
            "serialNumber": serialNum
        ]

        let softwareBaseDict: [String: Any] = [
            "operatingSystem": osFull,
            "osVersion": osVer.isEmpty ? self.currentOSVersion : osVer,
            "osBuild": osBuild,
            "kernel": kernel.isEmpty ? "Darwin" : kernel,
            "computerName": hostLocalized,
            "currentUser": NSUserName(),
            "uptime": uptimeStr,
            "uptimeSeconds": upSec,
            "toolchains": [
                "homebrew": brewVer.isEmpty ? "Not installed" : brewVer,
                "swift": swiftVer.isEmpty ? "Not installed" : swiftVer,
                "git": gitVer.isEmpty ? "Not installed" : gitVer
            ]
        ]

        return (
            modelTitle: resolvedModel,
            chipSummary: "\(resolvedChip) · \(memSlot.totalGB) GB RAM",
            isPortableMac: hasBattery,
            hwRows: hwRows,
            swRows: swRows,
            hardwareDict: hardwareDict,
            softwareBaseDict: softwareBaseDict,
            memSlot: memSlot,
            netInfo: netInfo,
            gpuModels: gpuModels.isEmpty ? [resolvedChip] : gpuModels,
            displayRes: displayRes.isEmpty ? [displayLabel] : displayRes,
            diskSummary: diskSummary,
            uptimeStr: uptimeStr,
            uptimeSeconds: upSec
        )
    }

    private func buildAuditSnapshotData(
        includeErrorLogs: Bool,
        agentsSnapshot: [LaunchAgentEntry],
        startupSnapshot: [StartupAppItem],
        itemsSnapshot: [DepItem],
        selfUpdateSnapshot: [SelfUpdateAuditRow],
        pinnedTeamsSnapshot: [String: String]
    ) -> (jsonPayload: [String: Any], csvText: String) {
        let isoNow = ISO8601DateFormatter().string(from: Date())
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let sys = self.collectHardwareAndSoftwareSnapshot()
        let activeAgents = agentsSnapshot.filter { $0.isEnabled }
        let disabledAgents = agentsSnapshot.filter { !$0.isEnabled }
        let suspectAgents = agentsSnapshot.filter { $0.riskLevel == .suspicious }
        let reviewAgents = agentsSnapshot.filter { $0.riskLevel == .review }
        let orphanedAgents = agentsSnapshot.filter { $0.isOrphaned }

        let errLogs: (consoleErrors: [String], crashReports: [[String: String]], xguardErrors: [String]) = includeErrorLogs
            ? self.collectRecentErrorLogs()
            : ([], [], [])

        // ---- CSV (cleanly grouped: Hardware, Software, ErrorLogs) ----
        var rows: [String] = ["Group,Section,Name,Status,ValueOrDetail,Metadata"]

        // Group 1: Hardware
        for r in sys.hwRows {
            rows.append(["Hardware", "System", r.label, "INFO", r.value, ""].map(csvEscape).joined(separator: ","))
        }
        for slot in sys.memSlot.slots {
            let slotName = slot["slot"] ?? "RAM Slot"
            let sz = slot["size"] ?? "Empty"
            let st = sz.lowercased() == "empty" ? "EMPTY" : "USED"
            let detail = [sz, slot["type"] ?? "", slot["speed"] ?? ""].filter { !$0.isEmpty && $0.lowercased() != "empty" }.joined(separator: " ")
            rows.append(["Hardware", "RAM Slot", slotName, st, detail.isEmpty ? sz : detail, slot["manufacturer"] ?? ""].map(csvEscape).joined(separator: ","))
        }
        for iface in sys.netInfo.interfaces {
            rows.append(["Hardware", "Network", iface["interface"] ?? "en0", "UP", iface["ipv4"] ?? "", iface["port"] ?? ""].map(csvEscape).joined(separator: ","))
        }

        // Group 2: Software (OS & Uptime, Security Posture, Startup Apps, All Agents, Audit Checks, Applications)
        for r in sys.swRows {
            rows.append(["Software", "System", r.label, "INFO", r.value, ""].map(csvEscape).joined(separator: ","))
        }
        rows.append(["Software", "SecurityPosture", "macOS Firewall", firewallEnabled == true ? "ON" : "OFF", firewallDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Software", "SecurityPosture", "Stealth Mode", stealthEnabled == true ? "ON" : "OFF", stealthDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Software", "SecurityPosture", "FileVault", fileVaultEnabled == true ? "ON" : "OFF", fileVaultDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Software", "SecurityPosture", "Gatekeeper", gatekeeperEnabled == true ? "ON" : "OFF", gatekeeperDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Software", "SecurityPosture", "XProtect", xprotectEnabled == true ? "ON" : "OFF", xprotectDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Software", "SecurityPosture", "SIP", sipEnabled == true ? "ON" : "OFF", sipDetail, ""].map(csvEscape).joined(separator: ","))
        rows.append(["Software", "SecurityPosture", "Time Machine", timeMachineEnabled == true ? "ON" : "OFF", timeMachineDetail, ""].map(csvEscape).joined(separator: ","))

        for st in startupSnapshot {
            let meta = [st.kindLabel, st.loginAppPath ?? st.plistPath ?? ""].filter { !$0.isEmpty }.joined(separator: " | ")
            rows.append(["Software", "StartupApp", st.name, st.isEnabled ? "ENABLED" : "DISABLED", st.subtitle, meta].map(csvEscape).joined(separator: ","))
        }
        for ag in agentsSnapshot {
            let statusStr = "\(ag.isEnabled ? "ACTIVE" : "DISABLED") · \(ag.riskLevel.rawValue)"
            let detail = "\(ag.scope) — \(ag.riskReason)"
            let meta = [ag.teamIdentifier ?? "", ag.programPath ?? ag.plistPath].filter { !$0.isEmpty }.joined(separator: " | ")
            rows.append(["Software", "Agent", ag.label, statusStr, detail, meta].map(csvEscape).joined(separator: ","))
        }
        for row in selfUpdateSnapshot {
            rows.append(["Software", "AuditCheck", row.label, row.isWarning ? "WARNING" : "OK", row.detail, isoNow].map(csvEscape).joined(separator: ","))
        }
        for item in itemsSnapshot {
            let st = item.brokenReason != nil ? "GHOST" : (item.isPinned ? "PINNED" : (item.isOutdated ? "OUTDATED" : "CURRENT"))
            let ver = "\(item.installedVersion) -> \(item.latestVersion)"
            let meta = [item.manager, item.archLabel ?? "", item.appPath ?? ""].filter { !$0.isEmpty }.joined(separator: " | ")
            rows.append(["Software", "Application", item.name, st, ver, meta].map(csvEscape).joined(separator: ","))
        }

        // Group 3: Console, Crash & Xguard Error Logs (when enabled)
        if includeErrorLogs {
            for cr in errLogs.crashReports {
                rows.append(["ErrorLogs", "CrashReport", cr["process"] ?? "Process", "CRASH", cr["fileName"] ?? "", "\(cr["modifiedAt"] ?? "") | \(cr["path"] ?? "")"].map(csvEscape).joined(separator: ","))
            }
            for (idx, line) in errLogs.consoleErrors.enumerated() {
                rows.append(["ErrorLogs", "ConsoleError", "Log #\(idx + 1)", "ERROR/FAULT", line, "macOS Unified Log (last 30m)"].map(csvEscape).joined(separator: ","))
            }
            for (idx, line) in errLogs.xguardErrors.enumerated() {
                rows.append(["ErrorLogs", "XguardError", "Entry #\(idx + 1)", "WARN/ERROR", line, "Xguard Updater Log"].map(csvEscape).joined(separator: ","))
            }
        }

        // ---- JSON (cleanly grouped: metadata, hardware, software, errorLogs) ----
        var softwareDict = sys.softwareBaseDict
        softwareDict["xguardVersion"] = appVer
        let postureDict: [String: Any] = [
            "firewallEnabled": firewallEnabled as Any,
            "firewallDetail": firewallDetail,
            "stealthEnabled": stealthEnabled as Any,
            "stealthDetail": stealthDetail,
            "fileVaultEnabled": fileVaultEnabled as Any,
            "fileVaultDetail": fileVaultDetail,
            "gatekeeperEnabled": gatekeeperEnabled as Any,
            "gatekeeperDetail": gatekeeperDetail,
            "xprotectEnabled": xprotectEnabled as Any,
            "xprotectDetail": xprotectDetail,
            "sipEnabled": sipEnabled as Any,
            "sipDetail": sipDetail,
            "timeMachineEnabled": timeMachineEnabled as Any,
            "timeMachineDetail": timeMachineDetail,
            "travelModePauseBatteryHotspot": pauseOnBatteryOrHotspot,
            "quietHoursEnabled": quietHoursEnabled
        ]
        softwareDict["securityPosture"] = postureDict
        softwareDict["pinnedTeamIds"] = pinnedTeamsSnapshot
        softwareDict["startupApps"] = startupSnapshot.map { (st: StartupAppItem) -> [String: Any] in
            [
                "name": st.name,
                "kind": st.kindLabel,
                "isEnabled": st.isEnabled,
                "subtitle": st.subtitle,
                "path": st.loginAppPath ?? st.plistPath ?? ""
            ]
        }
        softwareDict["agentsSummary"] = [
            "total": agentsSnapshot.count,
            "active": activeAgents.count,
            "disabled": disabledAgents.count,
            "suspect": suspectAgents.count,
            "review": reviewAgents.count,
            "orphaned": orphanedAgents.count
        ]
        softwareDict["agents"] = agentsSnapshot.map { (ag: LaunchAgentEntry) -> [String: Any] in
            [
                "label": ag.label,
                "isEnabled": ag.isEnabled,
                "scope": ag.scope,
                "runAtLoad": ag.runAtLoad,
                "riskLevel": ag.riskLevel.rawValue,
                "riskReason": ag.riskReason,
                "isUserTrusted": ag.isUserTrusted,
                "teamIdentifier": ag.teamIdentifier ?? "",
                "isOrphaned": ag.isOrphaned,
                "programPath": ag.programPath ?? "",
                "plistPath": ag.plistPath
            ]
        }
        softwareDict["auditChecks"] = selfUpdateSnapshot.map { (row: SelfUpdateAuditRow) -> [String: Any] in
            [
                "label": row.label,
                "detail": row.detail,
                "isWarning": row.isWarning
            ]
        }
        softwareDict["applications"] = itemsSnapshot.map { (item: DepItem) -> [String: Any] in
            [
                "name": item.name,
                "manager": item.manager,
                "installedVersion": item.installedVersion,
                "latestVersion": item.latestVersion,
                "isOutdated": item.isOutdated,
                "isPinned": item.isPinned,
                "arch": item.archLabel ?? "",
                "path": item.appPath ?? ""
            ]
        }

        let metadataDict: [String: Any] = [
            "generatedAt": isoNow,
            "xguardVersion": appVer,
            "hostName": Host.current().localizedName ?? "Mac",
            "includeErrorLogs": includeErrorLogs
        ]
        let errorLogsDict: [String: Any] = [
            "collected": includeErrorLogs,
            "consoleErrorsLast30mCount": errLogs.consoleErrors.count,
            "consoleErrorsLast30m": errLogs.consoleErrors,
            "crashReportsLast7dCount": errLogs.crashReports.count,
            "crashReportsLast7d": errLogs.crashReports,
            "xguardLogErrorsCount": errLogs.xguardErrors.count,
            "xguardLogErrors": errLogs.xguardErrors
        ]
        let payload: [String: Any] = [
            "metadata": metadataDict,
            "hardware": sys.hardwareDict,
            "software": softwareDict,
            "errorLogs": errorLogsDict
        ]

        return (payload, rows.joined(separator: "\n"))
    }

    func exportSecurityAudit(asCSV: Bool, includeErrorLogs: Bool = true) {
        guard !isExportingAudit else { return }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let dateTag = df.string(from: Date())

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Xguard-Audit-Snapshot-\(dateTag).\(asCSV ? "csv" : "json")"
        panel.title = "Export Audit Snapshot"
        guard panel.runModal() == .OK, let destUrl = panel.url else { return }

        let agentsSnap = self.launchAgents
        let startupSnap = self.startupApps
        let itemsSnap = self.items
        let auditSnap = self.selfUpdateRows
        let pinnedSnap = self.loadPinnedTeamIds()

        isExportingAudit = true
        auditStatusNote = includeErrorLogs
            ? "Collecting Mac hardware, software, agents & Console error logs..."
            : "Collecting Mac hardware, software, agents & startup items..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let result = self.buildAuditSnapshotData(
                includeErrorLogs: includeErrorLogs,
                agentsSnapshot: agentsSnap,
                startupSnapshot: startupSnap,
                itemsSnapshot: itemsSnap,
                selfUpdateSnapshot: auditSnap,
                pinnedTeamsSnapshot: pinnedSnap
            )
            var errMsg: String? = nil
            do {
                if asCSV {
                    try result.csvText.write(to: destUrl, atomically: true, encoding: .utf8)
                } else {
                    let data = try JSONSerialization.data(withJSONObject: result.jsonPayload, options: [.prettyPrinted, .sortedKeys])
                    try data.write(to: destUrl)
                }
            } catch {
                errMsg = error.localizedDescription
            }
            DispatchQueue.main.async {
                self.isExportingAudit = false
                if let e = errMsg {
                    self.statusMessage = "\(asCSV ? "CSV" : "JSON") export failed: \(e)"
                    self.auditStatusNote = "\(asCSV ? "CSV" : "JSON") export failed: \(e)"
                } else {
                    self.statusMessage = "Exported \(asCSV ? "CSV" : "JSON") audit snapshot to \(destUrl.lastPathComponent)."
                    self.auditStatusNote = "Saved \(asCSV ? "CSV" : "JSON") audit snapshot to \(destUrl.lastPathComponent)."
                }
            }
        }
    }

    func exportSecurityAuditFormats(includeJSON: Bool, includeCSV: Bool, includeErrorLogs: Bool = true) {
        guard includeJSON || includeCSV, !isExportingAudit else { return }
        if includeJSON && !includeCSV {
            exportSecurityAudit(asCSV: false, includeErrorLogs: includeErrorLogs)
            return
        }
        if includeCSV && !includeJSON {
            exportSecurityAudit(asCSV: true, includeErrorLogs: includeErrorLogs)
            return
        }

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let dateTag = df.string(from: Date())

        let panel = NSOpenPanel()
        panel.title = "Choose Folder to Export JSON + CSV Audit Snapshots"
        panel.prompt = "Export Both"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dirUrl = panel.url else { return }

        let jsonUrl = dirUrl.appendingPathComponent("Xguard-Audit-Snapshot-\(dateTag).json")
        let csvUrl = dirUrl.appendingPathComponent("Xguard-Audit-Snapshot-\(dateTag).csv")

        let agentsSnap = self.launchAgents
        let startupSnap = self.startupApps
        let itemsSnap = self.items
        let auditSnap = self.selfUpdateRows
        let pinnedSnap = self.loadPinnedTeamIds()

        isExportingAudit = true
        auditStatusNote = includeErrorLogs
            ? "Collecting Mac hardware, software, agents & Console error logs..."
            : "Collecting Mac hardware, software, agents & startup items..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let result = self.buildAuditSnapshotData(
                includeErrorLogs: includeErrorLogs,
                agentsSnapshot: agentsSnap,
                startupSnapshot: startupSnap,
                itemsSnapshot: itemsSnap,
                selfUpdateSnapshot: auditSnap,
                pinnedTeamsSnapshot: pinnedSnap
            )
            var errMsg: String? = nil
            do {
                let data = try JSONSerialization.data(withJSONObject: result.jsonPayload, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: jsonUrl)
                try result.csvText.write(to: csvUrl, atomically: true, encoding: .utf8)
            } catch {
                errMsg = error.localizedDescription
            }
            DispatchQueue.main.async {
                self.isExportingAudit = false
                if let e = errMsg {
                    self.auditStatusNote = "Dual export failed: \(e)"
                    self.statusMessage = "Audit snapshot export failed."
                } else {
                    self.auditStatusNote = "Exported both JSON & CSV audit snapshots into \(dirUrl.lastPathComponent)/."
                    self.statusMessage = "Exported JSON + CSV audit snapshots."
                }
            }
        }
    }

    // MARK: - About My Mac (Hardware & Software Specifications)
    func loadMacSpecs() {
        guard !isLoadingMacSpecs else { return }
        isLoadingMacSpecs = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let sys = self.collectHardwareAndSoftwareSnapshot()
            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss"
            let report = MacSpecsReport(
                modelTitle: sys.modelTitle,
                chipSummary: sys.chipSummary,
                isPortableMac: sys.isPortableMac,
                hardwareRows: sys.hwRows,
                softwareRows: sys.swRows,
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

                if (item.manager == "Sparkle Appcast" || item.manager == "Sparkle + Vendor Cask" || item.manager == "Vendor Website" || item.manager == "GitHub Releases" || item.manager == "Custom Feed"),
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
    case terminalDark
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
        case (.terminalDark, false):
            return (
                Color(red: 0.11, green: 0.12, blue: 0.14),
                Color(red: 0.60, green: 0.63, blue: 0.68),
                Color(red: 0.96, green: 0.97, blue: 0.99)
            )
        case (.terminalDark, true):
            return (
                Color(red: 0.09, green: 0.10, blue: 0.12),
                Color(red: 0.52, green: 0.55, blue: 0.61),
                Color(red: 0.96, green: 0.97, blue: 0.99)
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
                ? "System Settings opened — flip Xguard ON, then click Verify & Done below."
                : "Tip: If Xguard isn't listed yet (or after a reinstall), remove any old Xguard entry with '−', click '+', and select /Applications/Xguard.app.")
                .font(.caption)
                .foregroundStyle(didOpenSettings ? Color(red: 0.16, green: 0.68, blue: 0.34) : .secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let checkMsg = vm.appManagementLiveCheckMessage {
                Text(checkMsg)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            CenteredWrapLayout(spacing: 8, lineSpacing: 6) {
                Button("Remind Me Later") {
                    vm.dismissAppManagementPrompt(markDone: false)
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                Button(vm.isCheckingAppManagement ? "Checking..." : "Verify & Done") {
                    vm.dismissAppManagementPrompt(markDone: true)
                }
                .buttonStyle(SoftActionButtonStyle(tone: didOpenSettings ? .lightGreen : .neutralGrey, isNightMode: vm.isNightMode))
                .disabled(vm.isCheckingAppManagement)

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

struct DiskRepairSheet: View {
    @ObservedObject var vm: UpdaterViewModel
    @Environment(\.dismiss) private var dismiss

    private var sheetBg: Color {
        vm.isNightMode ? Color(red: 0.11, green: 0.12, blue: 0.15) : Color(red: 0.96, green: 0.97, blue: 0.98)
    }
    private var cardBg: Color {
        vm.isNightMode ? Color(red: 0.16, green: 0.17, blue: 0.21) : Color.white
    }
    private var borderCol: Color {
        vm.isNightMode ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
    }

    private func repairActionRow(title: String, subtitle: String, command: String, confirmBeforeRun: Bool = false, tone: SoftButtonTone = .neutralGrey) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(command)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(vm.isNightMode ? Color(red: 0.56, green: 0.84, blue: 1.0) : Color(red: 0.10, green: 0.36, blue: 0.72))
                    .textSelection(.enabled)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button("Run in Terminal") {
                vm.runCommandInAppleTerminal(
                    title: title,
                    explanation: subtitle,
                    command: command,
                    confirmBeforeRun: confirmBeforeRun
                )
            }
            .buttonStyle(SoftActionButtonStyle(tone: tone, isNightMode: vm.isNightMode))
        }
        .padding(.vertical, 6)
    }

    var body: some View {
        let h = vm.diskHealth
        let bootDev = h?.bootDeviceId ?? "disk1s1"
        let wholeDev = h?.wholeDiskId ?? "disk0"
        let isSSD = h?.isSolidState ?? true
        let fvText = (h?.isFileVaultEncrypted == true) ? "FileVault ON" : "FileVault OFF"

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Disk Verification & Repair Toolkit")
                        .font(.headline)
                    Text("Boot: /dev/\(bootDev) · Physical: /dev/\(wholeDev) · \(isSSD ? "SSD" : "HDD") · \(h?.fileSystemLabel ?? "APFS") · \(fvText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Section 1: Basic Commands (HDD & Standard SSD)
                    VStack(alignment: .leading, spacing: 6) {
                        Label("1. Basic Commands (Hard Drives & Standard SSDs)", systemImage: "externaldrive.badge.checkmark")
                            .font(.subheadline.weight(.bold))
                        Divider()
                        repairActionRow(
                            title: "List All Disks & Partitions",
                            subtitle: "Displays all physical disks, containers, and volume identifiers before running any repair.",
                            command: "diskutil list"
                        )
                        Divider()
                        repairActionRow(
                            title: "Verify Physical Disk Partition Map",
                            subtitle: "Read-only check of the EFI/GPT partition table on /dev/\(wholeDev).",
                            command: "diskutil verifyDisk /dev/\(wholeDev)"
                        )
                        Divider()
                        repairActionRow(
                            title: "Verify Startup Volume",
                            subtitle: "Read-only filesystem integrity check on Macintosh HD (/). Safe while booted.",
                            command: "diskutil verifyVolume /"
                        )
                        Divider()
                        repairActionRow(
                            title: "Repair Volume (Standard)",
                            subtitle: "Repairs filesystem errors on /dev/\(bootDev). Note: macOS cannot unmount the active boot disk — if errors are found, run this from macOS Recovery.",
                            command: "diskutil repairVolume /dev/\(bootDev)",
                            confirmBeforeRun: true,
                            tone: .lightOrange
                        )
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(borderCol, lineWidth: 1))

                    // Section 2: Modern SSD (APFS)
                    VStack(alignment: .leading, spacing: 6) {
                        Label("2. Modern SSD Commands (APFS Format)", systemImage: "bolt.horizontal.circle.fill")
                            .font(.subheadline.weight(.bold))
                        Divider()
                        repairActionRow(
                            title: "Inspect APFS Containers, Snapshots & Space",
                            subtitle: "Lists APFS containers, synthesized volumes, FileVault status, and purgeable space.",
                            command: "diskutil apfs list"
                        )
                        Divider()
                        repairActionRow(
                            title: "Live Read-Only APFS Check (fsck_apfs -n -l)",
                            subtitle: "Performs a deep live read-only APFS container & snapshot consistency check without modifying data.",
                            command: "sudo fsck_apfs -n -l /dev/\(bootDev)",
                            confirmBeforeRun: true,
                            tone: .lightBlue
                        )
                        Divider()
                        repairActionRow(
                            title: "Verify APFS Container / Physical SSD",
                            subtitle: "Checks the APFS container structure and underlying SSD metadata.",
                            command: "diskutil verifyVolume / && diskutil info /dev/\(wholeDev) | grep -E 'Solid State|SMART|Protocol|TRIM'"
                        )
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(borderCol, lineWidth: 1))

                    // Section 3: Encrypted Disks (FileVault — APFS & CoreStorage)
                    VStack(alignment: .leading, spacing: 6) {
                        Label("3. Encrypted Disks (FileVault — APFS & CoreStorage)", systemImage: "lock.shield.fill")
                            .font(.subheadline.weight(.bold))
                        Text("Encrypted APFS Volume")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                        Divider()
                        repairActionRow(
                            title: "APFS FileVault Status & Crypto Users",
                            subtitle: "Shows FileVault status and authorized cryptographic users on /dev/\(bootDev).",
                            command: "fdesetup status && diskutil apfs listCryptoUsers /dev/\(bootDev)"
                        )
                        Divider()
                        repairActionRow(
                            title: "Unlock Encrypted APFS Volume (Interactive)",
                            subtitle: "Prompts for your FileVault passphrase to unlock a locked encrypted APFS volume (useful for secondary volumes or Recovery).",
                            command: "diskutil apfs unlockVolume /dev/\(bootDev)",
                            confirmBeforeRun: true,
                            tone: .lightOrange
                        )
                        Divider()
                        repairActionRow(
                            title: "Verify Encrypted APFS Volume",
                            subtitle: "Verifies the unlocked encrypted APFS volume /dev/\(bootDev).",
                            command: "diskutil verifyVolume /dev/\(bootDev)"
                        )

                        Text("Encrypted CoreStorage Volume (Legacy macOS)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                        Divider()
                        repairActionRow(
                            title: "List CoreStorage Logical Volumes & UUIDs",
                            subtitle: "Displays legacy FileVault CoreStorage Logical Volume Groups and UUIDs.",
                            command: "diskutil cs list"
                        )
                        Divider()
                        repairActionRow(
                            title: "Unlock CoreStorage Volume (by UUID)",
                            subtitle: "Displays CoreStorage UUIDs, then asks you for the UUID and passphrase to unlock it.",
                            command: "diskutil cs list && read -r '?Enter CoreStorage Volume UUID: ' CS_UUID && diskutil cs unlockVolume \"$CS_UUID\"",
                            confirmBeforeRun: true,
                            tone: .lightOrange
                        )
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(borderCol, lineWidth: 1))

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Color.accentColor)
                        Text("Tip: Live verification runs safely inside macOS. If a boot disk repair cannot unmount '/', restart into macOS Recovery (hold Power on Apple Silicon, or ⌘R on Intel) and run First Aid or diskutil repairVolume there.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(cardBg))
                }
                .padding(16)
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    let url = URL(fileURLWithPath: "/System/Applications/Utilities/Disk Utility.app")
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
                } label: {
                    Label("Open Disk Utility", systemImage: "internaldrive")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))

                Spacer()

                Button("Close") {
                    dismiss()
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
            }
            .padding(14)
        }
        .frame(minWidth: 560, idealWidth: 680, maxWidth: 780, minHeight: 460, idealHeight: 620)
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
    @State private var auditIncludeErrorLogs: Bool = true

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
            } else if vm.isVersionSkipped(item) {
                Text("\(item.installedVersion) · Skipped v\(item.latestVersion)")
                    .foregroundStyle(Color.orange)
            } else if vm.isLearnedManualOnly(item) {
                Text("\(item.installedVersion) · Vendor Managed")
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
            } else if item.isPinned {
                Button("Unpin") {
                    vm.togglePin(item)
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                .help("Unpin \(item.name) to re-enable updates")
            } else if vm.isVersionSkipped(item) {
                Button("Un-skip") {
                    vm.clearSkippedVersion(item)
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                .help("Show v\(item.latestVersion) in Updates Ready again")
            } else if vm.isLearnedManualOnly(item) {
                Button("Auto") {
                    vm.clearManualOnlyApp(item)
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                .help("Re-enable Xguard auto-update for \(item.name)")
            } else if item.isOutdated {
                Menu {
                    Button("Skip v\(item.latestVersion) Only") {
                        vm.skipVersion(item)
                    }
                    Button("Vendor Managed (Remove from Updates)") {
                        vm.markVendorOnly(item)
                    }
                    Button("Pin App (Never Auto-Update)") {
                        vm.togglePin(item)
                    }
                    Divider()
                    Button(vm.customWatchFeed(for: item) != nil ? "Edit Watch Feed…" : "Watch GitHub / RSS Feed…") {
                        vm.promptCustomWatchFeed(for: item)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text("Skip")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(vm.isNightMode ? Color(white: 0.90) : Color(white: 0.22))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(vm.isNightMode ? Color.white.opacity(0.09) : Color.black.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(vm.isNightMode ? Color.white.opacity(0.14) : Color.black.opacity(0.12), lineWidth: 1)
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Skip this version, mark Vendor Managed, pin app, or attach a custom GitHub/RSS feed")
            } else {
                Button("Pin") {
                    vm.togglePin(item)
                }
                .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                .help("Pin \(item.name) to exclude it from automatic updates")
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
            if item.brokenReason == nil {
                if item.isOutdated && !vm.isVersionSkipped(item) {
                    Button("Skip v\(item.latestVersion) Only") {
                        vm.skipVersion(item)
                    }
                } else if vm.isVersionSkipped(item) {
                    Button("Un-skip v\(item.latestVersion)") {
                        vm.clearSkippedVersion(item)
                    }
                }
                if vm.isLearnedManualOnly(item) {
                    Button("Re-enable Auto-Update with Xguard") {
                        vm.clearManualOnlyApp(item)
                    }
                } else {
                    Button("Mark Vendor Managed (Remove from Updates)") {
                        vm.markVendorOnly(item)
                    }
                }
                Button(item.isPinned ? "Unpin App" : "Pin App (Never Auto-Update)") {
                    vm.togglePin(item)
                }
                if item.appPath != nil {
                    Button(vm.customWatchFeed(for: item) != nil ? "Edit Custom GitHub / RSS Feed…" : "Watch GitHub / RSS Feed…") {
                        vm.promptCustomWatchFeed(for: item)
                    }
                }
                Divider()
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
                Text("2. On a fresh macOS install or after reinstalling Xguard, open Backups → click Import & Restore… and select that JSON file.")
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
                        Text("Update Xguard")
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
                        vm.openAppManagementSettings()
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    .help("Allow Xguard in Privacy & Security → App Management to unlock 0-prompt updates & rollback")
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
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(cardBg))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(dividerColor, lineWidth: 1))
                }

                updateLogToggleCard
            }
            .padding(20)
        }
    }

    private var firewallSettingsUrls: [String] {
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 13 {
            return [
                "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall",
                "x-apple.systempreferences:com.apple.Network-Settings.extension"
            ]
        }
        return [
            "x-apple.systempreferences:com.apple.preference.security?Firewall",
            "x-apple.systempreferences:com.apple.Network-Settings.extension"
        ]
    }

    private var fileVaultSettingsUrls: [String] {
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 13 {
            return [
                "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?FileVault",
                "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
            ]
        }
        return [
            "x-apple.systempreferences:com.apple.preference.security?FDE",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?FileVault"
        ]
    }

    private func openSystemSettingsUrls(_ candidates: [String]) {
        for raw in candidates {
            if let u = URL(string: raw), NSWorkspace.shared.open(u) {
                return
            }
        }
    }

    private func openAppleTerminal() {
        let candidates = [
            "/System/Applications/Utilities/Terminal.app",
            "/Applications/Utilities/Terminal.app"
        ]
        if let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: cfg) { _, _ in }
            return
        }
        if let appUrl = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: appUrl, configuration: cfg) { _, _ in }
        }
    }

    @ViewBuilder
    private func auditPostureTile(title: String, isActive: Bool?, detail: String, settingsUrls: [String] = []) -> some View {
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
            if !settingsUrls.isEmpty && isActive == false {
                Button("Open…") {
                    openSystemSettingsUrls(settingsUrls)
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
    private var exportAuditSnapshotCard: some View {
        let exportTitle: String = {
            if vm.isExportingAudit { return "Collecting Snapshot…" }
            if auditExportJSON && auditExportCSV { return "Export JSON + CSV…" }
            if auditExportJSON { return "Export JSON…" }
            if auditExportCSV { return "Export CSV…" }
            return "Select a Format"
        }()
        let activeAgentsCount = vm.launchAgents.filter { $0.isEnabled }.count

        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .foregroundStyle(Color.accentColor)
                Text("Export Audit Snapshot")
                    .font(.subheadline.weight(.bold))
                Spacer()
            }

            Rectangle().fill(dividerColor.opacity(0.75)).frame(height: 1)

            Toggle(isOn: $auditExportJSON) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("JSON Report (.json)")
                        .font(.subheadline.weight(.medium))
                    Text("Grouped Hardware (CPU, RAM & slots, Disk, GPU, Displays, Network IP) + Software (OS, Uptime, Startup Apps, all Agents, 7 security probes, Apps).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Divider()

            Toggle(isOn: $auditExportCSV) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("CSV Spreadsheet (.csv)")
                        .font(.subheadline.weight(.medium))
                    Text("Spreadsheet-ready rows grouped by Hardware, Software, Agents, Startup Items, Apps & Error Logs.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Divider()

            Toggle(isOn: $auditIncludeErrorLogs) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Include Console & Crash Error Logs")
                        .font(.subheadline.weight(.medium))
                    Text("Recent macOS Console/Unified Log errors & faults (last 30 min), crash reports (last 7 days), and Xguard updater errors.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Included in Audit Snapshot")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                    Text("Hardware & Software specs · 7 security probes · \(vm.launchAgents.count) agents (\(activeAgentsCount) active) · \(vm.startupApps.count) startup apps · \(vm.items.count) apps\(auditIncludeErrorLogs ? " · Console/Crash logs" : "")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    if vm.isExportingAudit {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                    Button {
                        vm.exportSecurityAuditFormats(
                            includeJSON: auditExportJSON,
                            includeCSV: auditExportCSV,
                            includeErrorLogs: auditIncludeErrorLogs
                        )
                    } label: {
                        Label(exportTitle, systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                    .disabled((!auditExportJSON && !auditExportCSV) || vm.isExportingAudit)
                }
            }

            if let note = vm.auditStatusNote {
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

    @ViewBuilder
    private func auditCubeFace(width: CGFloat) -> some View {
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
        let firewallUrls = firewallSettingsUrls
        let fileVaultUrls = fileVaultSettingsUrls

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                CenteredWrapLayout(spacing: 8, lineSpacing: 7) {
                    Button {
                        vm.showCubeFace(.myMac)
                    } label: {
                        Label("My Mac", systemImage: "chevron.left")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Mac Security & Patch Audit")
                            .font(.headline)
                        Text("\(passedCount)/7 Mac security checks active · \(activeAgents.count) running agents · \(vm.items.count) apps")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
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
                                    settingsUrls: firewallUrls
                                )
                                auditPostureTile(
                                    title: "Stealth Mode",
                                    isActive: vm.stealthEnabled,
                                    detail: vm.stealthDetail,
                                    settingsUrls: firewallUrls
                                )
                            }
                            GridRow {
                                auditPostureTile(
                                    title: "FileVault Encryption",
                                    isActive: vm.fileVaultEnabled,
                                    detail: vm.fileVaultDetail,
                                    settingsUrls: fileVaultUrls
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
                            settingsUrls: ["x-apple.systempreferences:com.apple.Time-Machine-Settings.extension"]
                        )
                    } else {
                        VStack(spacing: 8) {
                            auditPostureTile(title: "macOS Firewall", isActive: vm.firewallEnabled, detail: vm.firewallDetail, settingsUrls: firewallUrls)
                            auditPostureTile(title: "Stealth Mode", isActive: vm.stealthEnabled, detail: vm.stealthDetail, settingsUrls: firewallUrls)
                            auditPostureTile(title: "FileVault Encryption", isActive: vm.fileVaultEnabled, detail: vm.fileVaultDetail, settingsUrls: fileVaultUrls)
                            auditPostureTile(title: "Gatekeeper", isActive: vm.gatekeeperEnabled, detail: vm.gatekeeperDetail)
                            auditPostureTile(title: "XProtect", isActive: vm.xprotectEnabled, detail: vm.xprotectDetail)
                            auditPostureTile(title: "System Integrity (SIP)", isActive: vm.sipEnabled, detail: vm.sipDetail)
                            auditPostureTile(title: "Time Machine", isActive: vm.timeMachineEnabled, detail: vm.timeMachineDetail, settingsUrls: ["x-apple.systempreferences:com.apple.Time-Machine-Settings.extension"])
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

                exportAuditSnapshotCard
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
                    Text("Show live update, brew, and audit log drawer at the bottom of Update Xguard (⌘L). Automatically hides on other panels until you return here.")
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
                .help("Show or hide the live update log drawer at the bottom of Update Xguard")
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
                        Text(hasBatt ? "24-Hour Charge & Wake Log" : "macOS Power Settings")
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
                    }

                    Text("macOS reserves Optimized Battery Charging and 80% Charge Limit for Apple System Settings.")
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
                        vm.copyMacSpecsToClipboard()
                    } label: {
                        Label("Copy Specs", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                    .disabled(vm.macSpecs == nil)

                    Button {
                        vm.showCubeFace(.audit)
                    } label: {
                        Label("Audit", systemImage: "doc.text.magnifyingglass")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .lightGreen, isNightMode: vm.isNightMode))
                    .help("Open Mac Security & Patch Audit")

                    Button {
                        if let u = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension") {
                            NSWorkspace.shared.open(u)
                        }
                    } label: {
                        Label("Menu Bar Options…", systemImage: "menubar.rectangle")
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                    .help("Open macOS Control Center & Menu Bar settings")

                    Button {
                        openAppleTerminal()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "terminal.fill")
                                .foregroundStyle(Color(red: 0.28, green: 0.92, blue: 0.44))
                            Text("Terminal")
                        }
                    }
                    .buttonStyle(SoftActionButtonStyle(tone: .terminalDark, isNightMode: vm.isNightMode))
                    .help("Open Apple Terminal")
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
                            systemLoadAndReliefCard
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
                        systemLoadAndReliefCard
                    }
                }
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private var systemLoadAndReliefCard: some View {
        let snap = vm.systemLoad
        let pressureColor: Color = {
            switch snap?.pressureLevel {
            case "Critical": return .red
            case "Warning": return .orange
            default: return .green
            }
        }()

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .foregroundStyle(pressureColor)
                Text("System Load & Live Monitor")
                    .font(.subheadline.weight(.bold))
                Spacer()
                if let snap = snap {
                    Text(snap.pressureLevel)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(pressureColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(pressureColor.opacity(0.15)))
                }
            }

            Rectangle().fill(dividerColor.opacity(0.75)).frame(height: 1)

            if vm.isLoadingSystemLoad && snap == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Measuring live CPU, RAM pressure & heaviest apps...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } else if let snap = snap {
                VStack(alignment: .leading, spacing: 8) {
                    // RAM & CPU Live Bars
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Memory: \(String(format: "%.1f", snap.memoryUsedGB)) / \(String(format: "%.0f", snap.memoryTotalGB)) GB")
                                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                            Spacer()
                            Text("Swap: \(snap.swapUsedLabel) · CPU: \(String(format: "%.0f%%", snap.cpuTotalPercent))")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        GeometryReader { geo in
                            let w = max(geo.size.width, 1)
                            let fillW = max(w * CGFloat(min(1.0, max(0.04, snap.memoryUsedFraction))), 8)
                            ZStack(alignment: .leading) {
                                Capsule(style: .continuous)
                                    .fill(vm.isNightMode ? Color.white.opacity(0.09) : Color.black.opacity(0.07))
                                Capsule(style: .continuous)
                                    .fill(pressureColor.opacity(0.85))
                                    .frame(width: fillW)
                            }
                            .clipShape(Capsule(style: .continuous))
                        }
                        .frame(height: 7)
                    }

                    if !snap.topProcesses.isEmpty {
                        Text("Top Active Processes (CPU / RAM)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)

                        VStack(spacing: 0) {
                            ForEach(Array(snap.topProcesses.enumerated()), id: \.element.id) { idx, proc in
                                HStack(spacing: 8) {
                                    Text(proc.name)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    Text(String(format: "%.1f%%", proc.cpuPercent))
                                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                        .foregroundStyle(proc.cpuPercent >= 50 ? Color.orange : Color.secondary)
                                    Text(proc.memoryMB >= 1024
                                        ? String(format: "%.1f GB", proc.memoryMB / 1024.0)
                                        : String(format: "%.0f MB", proc.memoryMB))
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 54, alignment: .trailing)
                                    if proc.canQuitSafely {
                                        Button("Quit") {
                                            vm.quitProcessSafely(pid: proc.pid, name: proc.name)
                                        }
                                        .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                                        .help("Safely ask \(proc.name) to quit and release CPU/RAM")
                                    }
                                }
                                .padding(.vertical, 5)
                                if idx < snap.topProcesses.count - 1 {
                                    Rectangle().fill(dividerColor.opacity(0.45)).frame(height: 1)
                                }
                            }
                        }
                    }

                    CenteredWrapLayout(spacing: 7, lineSpacing: 6) {
                        Button {
                            vm.openActivityMonitor(tab: 0)
                        } label: {
                            Label("Activity Monitor (Top CPU)", systemImage: "cpu")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                        .help("Open macOS Activity Monitor directly on the CPU tab sorted by highest load")

                        Button {
                            vm.openActivityMonitor(tab: 4)
                        } label: {
                            Label("Activity Monitor (Network)", systemImage: "network")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .lightGreen, isNightMode: vm.isNightMode))
                        .help("Open macOS Activity Monitor directly on the Network tab")

                        Button {
                            vm.runDnsFlushInTerminal()
                        } label: {
                            Label("DNS Flush", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
                        .help("Clear the local macOS DNS resolver cache in Terminal")
                    }
                    .padding(.top, 2)
                }
            } else {
                Text("Click Refresh All in the top bar to load live CPU & RAM pressure metrics.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardBg))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(dividerColor, lineWidth: 1))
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
    private func securityLedLinkButton(label: String, isActive: Bool?, detail: String, settingsUrls: [String], hintSuffix: String = "") -> some View {
        Button {
            openSystemSettingsUrls(settingsUrls)
        } label: {
            dualLedPill(label: label, isActive: isActive)
        }
        .buttonStyle(.plain)
        .help(detail + " — Click to open \(label) settings" + hintSuffix)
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
                Text("Restore previous .app versions, monitor SSD SMART health, or reclaim space from Trash & APFS snapshots.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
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

                goldenSetupProfileCard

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
        let h = vm.diskHealth
        let smartOk = (h?.smartStatusLabel.lowercased().contains("verif") == true) || (h?.smartStatusLabel.lowercased().contains("pass") == true)
        let smartFail = (h?.smartStatusLabel.lowercased().contains("fail") == true) || ((h?.mediaErrors ?? 0) > 0)
        let smartColor: Color = smartFail ? .red : (smartOk ? .green : .secondary)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: (h?.isSolidState ?? true) ? "internaldrive.fill" : "externaldrive.fill")
                    .foregroundStyle(accentStatusColor)
                Text("\(disk.volumeName) Storage")
                    .font(.subheadline.weight(.bold))
                if let h = h {
                    Text(h.isSolidState ? "SSD" : "HDD")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(h.isSolidState ? Color.accentColor : Color.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill((h.isSolidState ? Color.accentColor : Color.orange).opacity(0.14)))
                    Text("\(h.fileSystemLabel) · \(h.protocolLabel)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if h.isFileVaultEncrypted {
                        Label("FileVault", systemImage: "lock.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.green)
                    }
                }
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

            // DriveDx-style SMART Health Telemetry Strip
            Rectangle().fill(dividerColor.opacity(0.6)).frame(height: 1)

            if let h = h {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: smartFail ? "exclamationmark.triangle.fill" : "heart.text.square.fill")
                            .foregroundStyle(smartColor)
                        Text("\(h.driveTypeLabel) · SMART: \(h.smartStatusLabel)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(smartColor)
                        Spacer()
                        Text("/dev/\(h.wholeDiskId)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    if h.smartctlAvailable {
                        HStack(spacing: 14) {
                            if let hp = h.healthPercent {
                                let hpColor: Color = hp >= 80 ? .green : (hp >= 50 ? .orange : .red)
                                Label("Health \(hp)%", systemImage: "waveform.path.ecg")
                                    .font(.system(.caption2, design: .monospaced).weight(.bold))
                                    .foregroundStyle(hpColor)
                            }
                            if let wear = h.wearPercent {
                                Text("Wear \(wear)%")
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            if let temp = h.temperatureC {
                                let tColor: Color = temp >= 65 ? .red : (temp >= 55 ? .orange : .secondary)
                                Text("\(temp)°C")
                                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(tColor)
                            }
                            if let tbw = h.dataWrittenLabel {
                                Text("Written: \(tbw)")
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            if let hrs = h.powerOnHours {
                                Text("\(hrs)h ON")
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            if let sp = h.availableSparePercent {
                                Text("Spare \(sp)%")
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(sp < 20 ? Color.red : Color.secondary)
                            }
                            Spacer()
                        }
                        if let errs = h.mediaErrors, errs > 0 {
                            Label("WARNING: \(errs) SSD media integrity error(s) detected — back up your Mac immediately!", systemImage: "exclamationmark.octagon.fill")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(Color.red)
                        }
                    } else {
                        Text("Basic macOS SMART active. Install smartmontools (smartctl) via Homebrew to display DriveDx-style SSD wear %, TBW & temperature.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if vm.isLoadingDiskHealth {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Inspecting SSD/HDD type & SMART health...")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            // Action Bar: Empty Trash & Disk Repair Toolkit
            HStack(spacing: 8) {
                Button {
                    vm.emptyMacTrash()
                } label: {
                    let tLabel: String = {
                        if let h = vm.diskHealth, h.trashBytes > 0 {
                            return "Empty Trash (\(h.trashSizeLabel))"
                        }
                        return "Empty Trash"
                    }()
                    Label(vm.isEmptyingTrash ? "Emptying..." : tLabel, systemImage: "trash.fill")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .lightOrange, isNightMode: vm.isNightMode))
                .disabled(vm.isEmptyingTrash)
                .help("Permanently empty Mac Trash via Finder to immediately reclaim disk space")

                Button {
                    vm.showDiskRepairSheet = true
                } label: {
                    Label("Repair…", systemImage: "wrench.and.screwdriver")
                }
                .buttonStyle(SoftActionButtonStyle(tone: .lightBlue, isNightMode: vm.isNightMode))
                .help("Open Disk Verification & Repair Toolkit (HDD/SSD, APFS, and FileVault APFS/CoreStorage commands)")

                Spacer()
            }
            .padding(.top, 2)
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
                settingsUrls: firewallSettingsUrls
            )
            securityLedLinkButton(
                label: "Stealth",
                isActive: vm.stealthEnabled,
                detail: vm.stealthDetail,
                settingsUrls: firewallSettingsUrls,
                hintSuffix: " (Network → Firewall → Options…)"
            )
            securityLedLinkButton(
                label: "FileVault",
                isActive: vm.fileVaultEnabled,
                detail: vm.fileVaultDetail,
                settingsUrls: fileVaultSettingsUrls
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
            .help("Rotate to App Rollback Backups, Golden Setup Profile & APFS Local Snapshots")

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
                tone: vm.activeCubeFace == .updates || vm.pendingReleaseVer != nil ? .lightBlue : .neutralGrey,
                isNightMode: vm.isNightMode
            ))
            .help("Rotate to Update Xguard & Live Update Log (⌘U)")

            Button {
                vm.showCubeFace(.myMac, toggleIfSame: true)
            } label: {
                Image(systemName: vm.macSpecs?.isPortableMac == true ? "laptopcomputer" : "desktopcomputer")
                    .accessibilityLabel("My Mac")
            }
            .buttonStyle(SoftActionButtonStyle(
                tone: vm.activeCubeFace == .myMac || vm.activeCubeFace == .audit ? .lightBlue : .neutralGrey,
                isNightMode: vm.isNightMode
            ))
            .help("My Mac — Hardware & Software Specs, Audit, Terminal & Startup Apps")

            Button {
                vm.toggleNightMode()
            } label: {
                Image(systemName: vm.isNightMode ? "sun.max.fill" : "moon.fill")
                    .accessibilityLabel(vm.isNightMode ? "Day Mode" : "Night Mode")
            }
            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
            .help(vm.isNightMode ? "Switch to Day Mode (light appearance)" : "Switch to Night Mode (dark appearance)")

            Button {
                vm.refreshAllModules()
            } label: {
                Label(vm.isRefreshingAny ? "Refreshing..." : "Refresh All", systemImage: "arrow.clockwise")
            }
            .buttonStyle(SoftActionButtonStyle(tone: .neutralGrey, isNightMode: vm.isNightMode))
            .disabled(vm.isRefreshingAny || vm.isUpdating)
            .help("Refresh all Xguard modules (Apps, My Mac, RAM/CPU Load, Backups, SSD SMART, Agents & Battery) (⌘R)")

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

            if vm.showLog && vm.activeCubeFace == .updates {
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
        .sheet(isPresented: $vm.showDiskRepairSheet) {
            DiskRepairSheet(vm: vm)
        }
        .onReceive(vm.$searchFocusTick.dropFirst()) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                isSearchFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !vm.appManagementConfirmed || vm.showAppManagementPrompt {
                vm.verifyAppManagementPermission(presentSheetIfMissing: false, initiatedByUser: false)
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
        let outdated = vm.items.filter { vm.isEffectivelyOutdated($0) }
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
        vm.showCubeFace(.updates)
        openDashboard()
    }

    @objc private func refreshUpdates() {
        vm.refreshAllModules()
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

# 5. Build Universal drag-and-drop .dmg image alongside the .pkg (with README.md, LICENSE, How to Install.txt & Finder background)
OUT_DMG="$HOME/Desktop/Xguard-Universal.dmg"
DMG_STAGE="$WORK_DIR/dmg-stage"
DMG_RW="$WORK_DIR/Xguard-rw.dmg"
mkdir -p "$DMG_STAGE/.background"
ditto "$APP_DIR" "$DMG_STAGE/$APP_NAME.app"
ln -s /Applications "$DMG_STAGE/Applications"

if [[ -f "./README.md" ]]; then
  cp "./README.md" "$DMG_STAGE/README.md"
else
  cat <<'EOF_README' > "$DMG_STAGE/README.md"
# Xguard

Native Universal macOS security, software update, LaunchAgent audit, APFS snapshot, backup, and battery telemetry companion built in SwiftUI (`arm64` + `x86_64`).

---

## Features

- **Unified App & CLI Updater**: Detects updates across `/Applications` bundles (Sparkle appcasts & vendor feeds), Homebrew Formulae & Casks, `npm`, `pipx`, and Mac App Store (`mas`), with **Apple Team ID pinning** and per-app backup before replacement.
- **LaunchAgents & LaunchDaemons Security Monitor**: Audits `~/Library/LaunchAgents`, `/Library/LaunchAgents`, and `/Library/LaunchDaemons` with code-signature verification (`codesign`), orphan detection, pause/enable/delete controls, and a persistent **Trusted Agents** allowlist (`Trust` / `Untrust`) that automatically re-flags if a binary path or Team ID ever changes.
- **Safety-First Confirmation Modals**: Every sensitive system change (deleting or pausing LaunchAgents/Daemons, toggling Startup Items, deleting APFS snapshots, restoring/removing backups, or applying `pmset` power edits) displays a detailed confirmation dialog summarizing exact targets and impact before executing.
- **MacBook Power & Battery Telemetry**: 24-hour battery & charger timeline (`pmset -g log`), cycle count & health diagnostics, live wattage/temperature readout (`ioreg`), and side-by-side Battery / Power Adapter `pmset` configuration.
- **APFS Snapshots & App Backups**: Inspect, create, restore, or prune Time Machine / APFS local snapshots and pre-update app archives with SHA-256 verification.
- **Live macOS Security LEDs**: At-a-glance status for Application Firewall, Stealth Mode, FileVault, Gatekeeper, XProtect, and SIP.
- **Built-in Audit & Zero-Token Self-Updates**: Runs integrity checks across dependencies and checks public GitHub Releases directly—no account, API key, or GitHub token required.

---

## Screenshots & Demo

<!-- Replace these paths with captures from docs/ once added to your repository -->
| Dashboard & Updates | LaunchAgents Audit & Trust | Battery & Power (`pmset`) |
| :---: | :---: | :---: |
| ![Xguard Dashboard](docs/screenshot-dashboard.png) | ![Xguard Agents](docs/screenshot-agents.png) | ![Xguard Power](docs/screenshot-power.png) |

---

## macOS Compatibility

- **Supported macOS**: **macOS 14.0 (Sonoma)** through **macOS 15 (Sequoia)** and **macOS 26 (Tahoe)**.
- **Architectures**: Universal Binary (`arm64` Apple Silicon M1–M4 + `x86_64` Intel).

---

## Installation

Download the latest release from [GitHub Releases](https://github.com/ranx-xerox/Xguard/releases/latest):

### Option 1 — Drag & Drop Disk Image (Recommended)
1. Download **`Xguard-Universal.dmg`** (and optionally `Xguard-Universal.dmg.sha256`).
2. Open `Xguard-Universal.dmg` and drag **`Xguard.app`** into the **`Applications`** folder shortcut.

### Option 2 — macOS Installer Package
1. Download **`Xguard-Universal.pkg`** (and optionally `Xguard-Universal.pkg.sha256`).
2. Double-click `Xguard-Universal.pkg` and follow the macOS Installer steps (installs `/Applications/Xguard.app` and the optional CLI helper `~/.local/bin/sequoia-autoupdate.sh`).

### Verify Download Integrity (Optional)
```bash
shasum -a 256 -c Xguard-Universal.dmg.sha256
# or
shasum -a 256 -c Xguard-Universal.pkg.sha256
```

---

## First Launch & Gatekeeper (No Paid Apple Developer Certificate)

Xguard is ad-hoc signed and open source rather than notarized with a paid Apple Developer Program certificate. On macOS Sonoma / Sequoia / Tahoe, macOS will show a standard Gatekeeper notice the first time you open it:

1. Try opening **`/Applications/Xguard.app`** once (click **Done** / **OK** if blocked).
2. Open **System Settings → Privacy & Security**, scroll down to the Security section, and click **Open Anyway** next to *"Xguard.app was blocked to protect your Mac"*.
3. Confirm with Touch ID or your Mac password. You only need to do this once per machine.

Prefer to compile directly from source on your own Mac? Run the included Universal builder script:
```bash
chmod +x ./build-xguard-universal.command
./build-xguard-universal.command
```
This compiles `Xguard.app` locally for both `arm64` and `x86_64` and exports both `Xguard-Universal.dmg` and `Xguard-Universal.pkg` to `~/Desktop/`.

---

## Privacy & Local Storage

- **100% Local Execution**: No telemetry, analytics, cloud accounts, or external tracking.
- **Zero GitHub Tokens**: Update checks use the public GitHub Releases API read-only; no credentials or Personal Access Tokens are stored or requested.
- **Local Configuration**: Preferences, pins, and trusted agents are stored locally under `~/.config/sequoiaguard/` and `~/Library/Preferences/`.

---

## License

Released under the [MIT License](LICENSE).

EOF_README
fi

if [[ -f "./LICENSE" ]]; then
  cp "./LICENSE" "$DMG_STAGE/LICENSE"
else
  cat <<'EOF_LICENSE' > "$DMG_STAGE/LICENSE"
MIT License

Copyright (c) 2026 ranx-xerox

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

EOF_LICENSE
fi

if [[ -f "./How to Install.txt" ]]; then
  cp "./How to Install.txt" "$DMG_STAGE/How to Install.txt"
else
  cat <<'EOF_INSTALL' > "$DMG_STAGE/How to Install.txt"
Xguard — Quick Installation Guide (macOS 14.0 Sonoma, Sequoia & Tahoe)
========================================================================

1. INSTALL XGUARD
-----------------
- Drag "Xguard.app" onto the "Applications" shortcut inside this disk image.
  (Or, if you downloaded Xguard-Universal.pkg, double-click it to run the installer.)

2. FIRST LAUNCH (GATEKEEPER — OPEN ANYWAY)
------------------------------------------
Xguard is ad-hoc signed and open source rather than notarized with a paid
Apple Developer certificate. The first time you open Xguard.app:

  a) Double-click /Applications/Xguard.app (click Done/OK if macOS blocks it).
  b) Open System Settings -> Privacy & Security.
  c) Scroll down to Security and click "Open Anyway" next to Xguard.app.
  d) Confirm with Touch ID or your Mac password. You only do this once.

3. OPTIONAL PERMISSIONS FOR 0-PROMPT UPDATES
--------------------------------------------
Inside Xguard -> About / My Mac, you can grant:
- App Management (Privacy & Security): lets Xguard update apps in /Applications
  cleanly without repeated password prompts.

4. VERIFY DOWNLOAD INTEGRITY (OPTIONAL)
---------------------------------------
Compare against the .sha256 file published alongside each release:
  shasum -a 256 -c Xguard-Universal.dmg.sha256

Project & Releases: https://github.com/ranx-xerox/Xguard
License: MIT (see LICENSE in this disk image)

EOF_INSTALL
fi

if [[ -f "./dmg-background.png" ]]; then
  echo "Using custom ./dmg-background.png for DMG window..."
  cp "./dmg-background.png" "$DMG_STAGE/.background/background.png"
else
  cat <<'EOF_DMG_BG_B64' > "$WORK_DIR/dmg_bg.b64"
/9j/wAARCAGkAqgDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9
AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNk
ZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo
6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSEx
BhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0
dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3
+Pn6/9sAQwABAQEBAQECAQECAwICAgMEAwMDAwQFBAQEBAQFBgUFBQUFBQYGBgYGBgYGBwcHBwcHCAgICAgJCQkJCQkJCQkJ/9sA
QwEBAQECAgIEAgIECQYFBgkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJ/90ABAAr/9oA
DAMBAAIRAxEAPwD9mPDWhQoilkBNekwaRBt+YYpmjafuQeXz6V16afKF561+PqTvqfrUoJLQ47UNMiWE7fSvHdf0KNwxAyDX0Fqs
Oy38vFeW6sjZYYrrpt9DlqxR4ZJokMEwwK9I8LW1qCu7qMVzl6QtwfatXRbxI5QzHIBr0It2ORwW579ptmmwNxXTxCNFCnpXnOna
4qx4NW/7eBbap/xpVG7GkY9Dp9UuECnHNecX1whZt3StLUNReZDsPWuGv52ycHmvLk5X0PSpxVjG1efAJj5UVwd1qhgyuRXZ3C4h
O88n1ryTX2NpMS3TrmvSwNRt2PPxtJKNzfGsLIvBx9aItbQPhj1ryS51rYT5Z/KsWTxGRIDu6V9IqL6o8L2nY+kLTXY1GFPFOm8S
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
P619s+K9PGpaDLbyDcXQjH4V+V37F/ii2tvH15osuEN5CHUZ6tGef0Nfr1Jate6YQOoH518dn2EjRxTfzP0Hh6rzYd0+x/Px8UIh
o/iS/wBBkXAt5nXB9M5GPwr4/wDEur6zb6k1vp7FU6gg8V98fth6FL4b+LMt2w2xXsYfp1KnB/TFfDup2L61cHyAVPSvXxuBjiKE
altTDA5u6FR02ZPh3X9Yif8A0iXcfXtX078LvEk8t0YHQtjHI6V4l4a8FXCSiKceYD+VfQ/hrR5dOdYoRtz6cV5FPLLH0TzHmV0f
W3h+SyvjGJCRnt24967n+ztM9RXi/hjzbYKsoLMfeu7+0t/cP51vDL7LYmpmjuf/0PKfE/hl5VaUfP3IrjPC2m6ppmpefEhjUHkb
sA16drGsDT42W+HzDjPrXFWt1q+pO39kwbQfXoa/bY1Yt6Hyk6bSsfWPw91q+vXWFptgQY2k5/XFewX9tBKySRlS454NfF3h/Sfi
HYqzwnywfQE16l4bbxjbSiS8dpO5B6Zr0qeI0tY8iphru59U6ZHcXMGxgAccYbJqvPdRaduS9z04yT/WsDw74nmSLZOqKwHQdap6
x4gt7mRlkIHbBrRVUcc6Ducj4i1bSp2eOLIPsOmK85TxRqOjyjYuV/2jmvQbyw02WNp/MCnHrXzZ47v7nT2eSxmXC8YPtSlWS1Zd
Kg2eva1rcF9ZreTbEPXOc181fEjxYktsfLnGFB6HAxXkOveKvGmrK9pbTiNM/eXn9K8evfC/ja+m2T3Mkiv681zzx7a91HVDBWd5
FvU/Gr3Ie1haPIzySehrsfh/4YsdbiP2ojf/AHt2K4/R/hDqF7lpZdrDv/8AWr0fwt8PPGmizn7C26P1A/nmsqMpOWqOqoopaM9H
X4Z3FmpngYNGOWzkjivYfAv9kQp9laPEg+8egrN8B6R4p1Of7DeSOyjrv4Ar1OLwTpukXvmmX94etesoaaI81z13OQ8Xv4YghOU3
yegzXwF8ZfEt5Y+Z/ZACLzwP61+hOs+G7XURI7SAgA5x0P1NfnR8e54rO4fSYVBTOCF4HHrXn5lUaps6sBFOVkfKVrJ4t12+3RXA
jUHr7+te8eB/DmqXOy9125aZYj8qdBx7Dk15N4b0rVdf1GPTNLiaKEn5nPGeewr6o0rQLvwraCzs8yhh8zdSfxryMJTduZnqYiRd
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
8TXzj41+LereI9W3ahcf6PGc4fABx3Pt6CuFl+IuvancMmi3P2W0VDukI/eP6BeOB+tdSn1uc/s+iid58SPB3w60e2nW/vUabByz
yrye/wBPpX5veO7b4cQ6hMtvdxykf7eRz2GK7P4rf8JB4hkmtrS6DH7pyCwHqfrXI+Dv2dvDh0wa34h1FmY5LbmVV564HU10YbEK
MrJnHXoydtP6+8+HvHWqWthftJpSmbB4CZP6mvINd+IOpGERNIsSjjaOcn+tfVHxxt/CGgztp/hpPtLKCMg4Br4A1LS9fuNRfUDb
tsBO3aDtA79a+ow1a6SR4tWlqdwlvb6nZtd3LFmx/Ecfp6Vh6T4Z1a8kc2KEq3A7ACsm31HWoZ47ZbchWIAHUnPrX0DJrVp4X8OB
Yo91xIMH1r0404tanFOVmmfKfjexTQpvKuvmJ647Y618peMY43uTeqdoAOP6V9eeNLC71FH1XUurc46Aegr5K8YgsWfYdoz26mvO
xFl8JrTTe4nhzWU8OaI95M58ycfjz6V4/wCINfumvjcQxlVJJLGp11K+nuBDNxEpwARXLeLNaSTNjYgbcgZ9q5as3ZI1jFXbR6z8
NtETxrqiyao+I05BPT0Fez674c0+0nGk6SxkcjLN7D+lfM/wr8WXbX0ej2g+XOGk+lfamk6Etlp0l1uzNIMnPJBP3Vz69zWsKfNH
RESlZnyz4k0Ga2vRaqu7B5781xOuap9juktbfC4HIHrXvHjGSPR4yqMHkYHLH36mvnjTNNOr6w12ykoScd8gVw1KfvWRopnHXPiL
VrW88lGbaT+OK9gi8Q/2do1tDI++VvmKLzg9cf41z2q6G09xJZwRYk29cetYFh4X1HS2kmuZCzgcbjnFJXQ29dT2HTNWtLyya/1X
JZsgL1pdZ0TxDqum2+jzzwWtvIwlCyzRxjDdM5OentmvHYvEGpxwNa2wB8sGvavAVjDLo63+pOqXZ+boAR7/ANKz3fvDehq2nhDR
7aMaMdViMk42s1rDLPgDtuYRxjH+9iuSls/DPgnXmtvC2ly6xdtlZJ7+58uNBjqsNqoL89mnFal1q0c+pjTYpCrEnc/p7V6hpGi+
GNP0nz45VluZBgv7etaX7DS7nnVr4h8YWmhXFtBOul2kxCra6bEtnCSSdxYx/vHz33yPmu08HeMorC5g0OMvtjkQKgI2uV7nHbPQ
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
/KuE0L/kJD/PpXodNl05Ox//2Q==
EOF_DMG_BG_B64
  (base64 -D -i "$WORK_DIR/dmg_bg.b64" -o "$WORK_DIR/dmg_bg_source.jpg" 2>/dev/null || base64 -d "$WORK_DIR/dmg_bg.b64" > "$WORK_DIR/dmg_bg_source.jpg")

  cat <<'EOF_DMG_BG' > "$WORK_DIR/make_dmg_bg.swift"
import AppKit
import Foundation

let outPath = CommandLine.arguments[1]
let srcPath = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : ""
let w = 680
let h = 490

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
) else { exit(1) }

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let rect = NSRect(x: 0, y: 0, width: w, height: h)
if !srcPath.isEmpty, let bgImg = NSImage(contentsOfFile: srcPath) {
    // Aspect-fill 680x490 so there is zero white gap even behind Finder's title/tab bar
    let imgSz = bgImg.size
    let scale = max(CGFloat(w) / max(imgSz.width, 1), CGFloat(h) / max(imgSz.height, 1))
    let drawW = imgSz.width * scale
    let drawH = imgSz.height * scale
    let drawRect = NSRect(x: (CGFloat(w) - drawW) / 2.0, y: (CGFloat(h) - drawH) / 2.0, width: drawW, height: drawH)
    bgImg.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
} else {
    let bgGrad = NSGradient(colors: [
        NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.14, alpha: 1.0),
        NSColor(calibratedRed: 0.12, green: 0.15, blue: 0.21, alpha: 1.0)
    ])
    bgGrad?.draw(in: rect, angle: -35)
}

// Compact translucent top pill placed BELOW Finder's 56px title/tab bar (Finder y=64..98 -> AppKit y=392..426)
let pillW: CGFloat = 356
let pillH: CGFloat = 32
let pillRect = NSRect(x: (CGFloat(w) - pillW) / 2.0, y: 394, width: pillW, height: pillH)
let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 12, yRadius: 12)
NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.13, alpha: 0.62).setFill()
pillPath.fill()
NSColor(calibratedWhite: 1.0, alpha: 0.24).setStroke()
pillPath.lineWidth = 1.0
pillPath.stroke()

let subAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
    .foregroundColor: NSColor(calibratedWhite: 0.97, alpha: 1.0)
]
let subStr = NSAttributedString(string: "Drag Xguard.app   ⟶   Applications", attributes: subAttrs)
let subSz = subStr.size()
subStr.draw(at: NSPoint(x: (CGFloat(w) - subSz.width) / 2.0, y: 403))

// Neutral mid-grey frosted capsules behind filename labels so Finder text is readable in BOTH Light Mode (black text) and Dark Mode (white text)
let labelFill = NSColor(calibratedRed: 0.50, green: 0.53, blue: 0.58, alpha: 0.80)
let labelStroke = NSColor(calibratedWhite: 1.0, alpha: 0.28)

// Under Xguard.app (Finder 116,188 -> label Finder y~232..256 -> AppKit y~234..258) & Applications (564,188)
for cx in [CGFloat(116), CGFloat(564)] {
    let capRect = NSRect(x: cx - 54, y: 234, width: 108, height: 24)
    let capPath = NSBezierPath(roundedRect: capRect, xRadius: 8, yRadius: 8)
    labelFill.setFill()
    capPath.fill()
    labelStroke.setStroke()
    capPath.lineWidth = 0.8
    capPath.stroke()
}

// Unified frosted bar behind the bottom 3 document filenames (Finder y~384..422 -> AppKit y~68..106)
let docBarRect = NSRect(x: 92, y: 68, width: 496, height: 38)
let docBarPath = NSBezierPath(roundedRect: docBarRect, xRadius: 10, yRadius: 10)
labelFill.setFill()
docBarPath.fill()
labelStroke.setStroke()
docBarPath.lineWidth = 0.8
docBarPath.stroke()

NSGraphicsContext.restoreGraphicsState()
if let png = rep.representation(using: .png, properties: [:]) {
    try? png.write(to: URL(fileURLWithPath: outPath))
}
EOF_DMG_BG
  swift "$WORK_DIR/make_dmg_bg.swift" "$DMG_STAGE/.background/background.png" "$WORK_DIR/dmg_bg_source.jpg" || true
fi

# Create writable HFS+ image first so Finder can apply window bounds, icon positions, and background picture
hdiutil create \
  -volname "Xguard" \
  -srcfolder "$DMG_STAGE" \
  -fs HFS+ \
  -ov \
  -format UDRW \
  "$DMG_RW" >/dev/null

DMG_MNT="$(hdiutil attach -readwrite -noverify -noautoopen "$DMG_RW" | awk '/\/Volumes\//{print substr($0, index($0, "/Volumes/"))}' | head -n 1)"
if [[ -n "$DMG_MNT" && -d "$DMG_MNT" ]]; then
  chflags hidden "$DMG_MNT/.background" 2>/dev/null || true
  DMG_VOL_NAME="$(basename "$DMG_MNT")"
  perl -e 'alarm 25; exec @ARGV' osascript - "$DMG_VOL_NAME" >/dev/null 2>&1 <<'EOF_FINDER' || echo "Note: Finder layout skipped (headless environment); DMG contents remain intact."
on run argv
  set volName to item 1 of argv
  tell application "Finder"
    tell disk volName
      open
      delay 1
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      try
        set pathbar visible of container window to false
        set sidebar width of container window to 0
      end try
      set the bounds of container window to {160, 100, 840, 580}
      set viewOptions to the icon view options of container window
      set arrangement of viewOptions to not arranged
      set icon size of viewOptions to 84
      set text size of viewOptions to 12
      try
        set background picture of viewOptions to file ".background:background.png"
      end try
      set position of item "Xguard.app" of container window to {116, 188}
      set position of item "Applications" of container window to {564, 188}
      try
        set position of item "How to Install.txt" of container window to {165, 342}
        set position of item "README.md" of container window to {340, 342}
        set position of item "LICENSE" of container window to {515, 342}
      end try
      close
      open
      update without registering applications
      delay 2
    end tell
  end tell
end run
EOF_FINDER
  sync
  sleep 1
  hdiutil detach "$DMG_MNT" -quiet || hdiutil detach "$DMG_MNT" -force -quiet || true
fi

rm -f "$OUT_DMG"
hdiutil convert "$DMG_RW" -format UDZO -imagekey zlib-level=9 -o "$OUT_DMG" >/dev/null
rm -f "$DMG_RW"

echo ""
echo "Built Universal macOS disk image (.dmg): $OUT_DMG (includes Xguard.app, How to Install.txt, README.md, LICENSE & Finder background)"
echo "Built Universal installer package (.pkg): $OUT_PKG"
echo "Drag Xguard.app to /Applications from the .dmg, or run Xguard-Universal.pkg to also configure LaunchAgent updates."

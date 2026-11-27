#!/bin/zsh
# SequoiaGuard Universal macOS .app & .pkg Builder (arm64 + x86_64)
# Builds a true Universal Mach-O binary via swiftc + lipo, wraps SequoiaGuard.app,
# and packages SequoiaGuard-Universal.pkg via pkgbuild + productbuild for any Mac.
set -euo pipefail

if ! command -v swiftc >/dev/null 2>&1 || ! command -v pkgbuild >/dev/null 2>&1; then
  echo "Xcode Command Line Tools are required to compile Universal binaries."
  echo "Run: xcode-select --install"
  exit 1
fi

WORK_DIR="$(mktemp -d /tmp/sequoiaguard-build.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

APP_NAME="SequoiaGuard"
BUNDLE_ID="com.sequoia.depguard"
VERSION="1.0.0"
APP_DIR="$WORK_DIR/payload/Applications/$APP_NAME.app"
PKG_SCRIPTS="$WORK_DIR/pkg-scripts"
OUT_PKG="$HOME/Desktop/SequoiaGuard-Universal.pkg"
OUT_APP_ZIP="$HOME/Desktop/SequoiaGuard-Universal-App.zip"

mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$PKG_SCRIPTS"

# 1. Native SwiftUI + AppKit GUI compiled for both Apple Silicon (arm64) and Intel (x86_64)
cat <<'EOF_SWIFT' > "$WORK_DIR/main.swift"
import AppKit
import Combine
import Foundation
import SwiftUI

struct DepItem: Identifiable, Hashable {
    let id: String
    let name: String
    let manager: String
    let installedVersion: String
    let latestVersion: String
    let isOutdated: Bool
    let isPinned: Bool
    let appPath: String?
    let feedUrl: String?
    let downloadUrl: String?
    let homepageUrl: String?
    let expectedSha256: String?
    let masId: String?
}

struct VendorCatalogEntry {
    let version: String
    let downloadUrl: String?
    let homepage: String?
    let sha256: String?
}

final class SparkleParserDelegate: NSObject, XMLParserDelegate {
    var bestVersion: String?
    var bestUrl: String?
    private let currentOSVersion: String
    private var currentElement = ""
    private var currentItemShortVersion: String?
    private var currentItemUrl: String?
    private var currentItemMinOS: String?
    private var currentItemMaxOS: String?
    private var currentItemChannel: String?

    init(currentOSVersion: String) {
        self.currentOSVersion = currentOSVersion
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentElement = elementName
        if elementName == "item" {
            currentItemShortVersion = nil
            currentItemUrl = nil
            currentItemMinOS = nil
            currentItemMaxOS = nil
            currentItemChannel = nil
        } else if elementName == "enclosure" {
            let url = attributeDict["url"] ?? ""
            let shortVer = attributeDict["sparkle:shortVersionString"] ?? attributeDict["sparkle:version"] ?? ""
            if let encMin = attributeDict["sparkle:minimumSystemVersion"], !encMin.isEmpty {
                currentItemMinOS = encMin
            }
            if url.hasPrefix("https://"), (url.hasSuffix(".zip") || url.hasSuffix(".dmg")) {
                currentItemUrl = url
                if !shortVer.isEmpty {
                    currentItemShortVersion = shortVer
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if currentElement == "sparkle:minimumSystemVersion" || currentElement == "minimumSystemVersion" {
            currentItemMinOS = (currentItemMinOS ?? "") + trimmed
        } else if currentElement == "sparkle:maximumSystemVersion" || currentElement == "maximumSystemVersion" {
            currentItemMaxOS = (currentItemMaxOS ?? "") + trimmed
        } else if currentElement == "sparkle:channel" || currentElement == "channel" {
            currentItemChannel = (currentItemChannel ?? "") + trimmed
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        currentElement = ""
        if elementName == "item", let ver = currentItemShortVersion, let url = currentItemUrl {
            if let ch = currentItemChannel?.lowercased(), !ch.isEmpty, ch != "release" {
                return
            }
            if let minOs = currentItemMinOS, !minOs.isEmpty, DepItemCompare.compare(currentOSVersion, minOs) < 0 {
                return
            }
            if let maxOs = currentItemMaxOS, !maxOs.isEmpty, DepItemCompare.compare(currentOSVersion, maxOs) > 0 {
                return
            }
            if bestVersion == nil || DepItemCompare.compare(ver, bestVersion!) > 0 {
                bestVersion = ver
                bestUrl = url
            }
        }
    }
}

enum DepItemCompare {
    static func compare(_ a: String, _ b: String) -> Int {
        let pa = a.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let pb = b.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va < vb { return -1 }
            if va > vb { return 1 }
        }
        return 0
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

    private let includeHomebrew = true
    private let includeMas = true
    private let scheduledLogRelPath = "Library/Logs/sequoiaguard.log"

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

    private func teamIdentifier(at appPath: String) -> String {
        let res = runShell("codesign -dv --verbose=4 '\(appPath)'")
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
                latestVersion: entry.latestVersion,
                isOutdated: entry.isOutdated,
                isPinned: current.contains(key),
                appPath: entry.appPath,
                feedUrl: entry.feedUrl,
                downloadUrl: entry.downloadUrl,
                homepageUrl: entry.homepageUrl,
                expectedSha256: entry.expectedSha256,
                masId: entry.masId
            )
        }
    }

    private var cachedVendorCatalog: [String: VendorCatalogEntry] = [:]
    private var cachedVendorCatalogAt: Date? = nil

    private func macosVariationKey() -> String {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        #if arch(arm64)
        let prefix = "arm64_"
        #else
        let prefix = ""
        #endif
        switch major {
        case 26...: return prefix + "tahoe"
        case 15: return prefix + "sequoia"
        case 14: return prefix + "sonoma"
        case 13: return prefix + "ventura"
        case 12: return prefix + "monterey"
        default: return prefix + "sequoia"
        }
    }

    private func fetchVendorCatalog() -> [String: VendorCatalogEntry] {
        if let fetchedAt = cachedVendorCatalogAt, Date().timeIntervalSince(fetchedAt) < 600, !cachedVendorCatalog.isEmpty {
            return cachedVendorCatalog
        }
        guard let url = URL(string: "https://formulae.brew.sh/api/cask.json") else { return [:] }
        var map: [String: VendorCatalogEntry] = [:]
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("SequoiaGuard/1.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data = data,
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return
            }
            let varKey = self.macosVariationKey()
            for c in arr {
                if (c["deprecated"] as? Bool) == true || (c["disabled"] as? Bool) == true { continue }
                let variations = c["variations"] as? [String: [String: Any]]
                let v = variations?[varKey]
                let rawVer = (v?["version"] as? String) ?? (c["version"] as? String) ?? ""
                let cleanVer = rawVer.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let rawUrl = (v?["url"] as? String) ?? (c["url"] as? String) ?? ""
                let rawSha = (v?["sha256"] as? String) ?? (c["sha256"] as? String)
                let sha = (rawSha?.count == 64) ? rawSha : nil
                let homepage = c["homepage"] as? String
                let dlUrl: String? = (rawUrl.hasPrefix("https://") && !rawUrl.lowercased().hasSuffix(".pkg")) ? rawUrl : nil
                if cleanVer.isEmpty && homepage == nil { continue }

                let entry = VendorCatalogEntry(version: cleanVer, downloadUrl: dlUrl, homepage: homepage, sha256: sha)
                if let artifacts = c["artifacts"] as? [[String: Any]] {
                    for art in artifacts {
                        if let apps = art["app"] as? [Any] {
                            for case let appFile as String in apps {
                                let base = URL(fileURLWithPath: appFile).lastPathComponent.lowercased()
                                if map[base] == nil { map[base] = entry }
                            }
                        }
                    }
                }
                if let names = c["name"] as? [String] {
                    for n in names {
                        let k = "name:" + n.lowercased()
                        if map[k] == nil { map[k] = entry }
                    }
                }
                if let token = c["token"] as? String {
                    let k = "token:" + token.lowercased()
                    if map[k] == nil { map[k] = entry }
                }
            }
        }.resume()
        _ = sem.wait(timeout: .now() + 16)
        if !map.isEmpty {
            cachedVendorCatalog = map
            cachedVendorCatalogAt = Date()
        }
        return map
    }

    private func checkSparkleFeed(_ feedUrlString: String) -> (version: String, downloadUrl: String)? {
        guard let url = URL(string: feedUrlString), url.scheme == "https" else { return nil }
        var result: (String, String)?
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue("SequoiaGuard/1.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data = data else { return }
            let delegate = SparkleParserDelegate(currentOSVersion: self.currentOSVersion)
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            if parser.parse(), let ver = delegate.bestVersion, let dl = delegate.bestUrl {
                result = (ver, dl)
            }
        }.resume()
        _ = sem.wait(timeout: .now() + 9)
        return result
    }

    func scanDependencies() {
        guard !isScanning && !isUpdating else { return }
        isScanning = true
        statusMessage = "Scanning non-Apple apps & vendor update feeds..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var found: [DepItem] = []
            let vendorCatalog = self.fetchVendorCatalog()

            // 1. Scan non-Apple .app bundles directly (no Homebrew required)
            let fm = FileManager.default
            let searchDirs = ["/Applications", self.homePath("Applications")]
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

            for dir in searchDirs {
                guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for entry in entries where entry.hasSuffix(".app") {
                    let appPath = dir + "/" + entry
                    let plistPath = appPath + "/Contents/Info.plist"
                    guard let plistData = fm.contents(atPath: plistPath),
                          let info = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
                        continue
                    }
                    let bundleId = info["CFBundleIdentifier"] as? String ?? ""
                    if bundleId.isEmpty || bundleId.hasPrefix("com.apple.") || bundleId == "com.sequoia.depguard" {
                        continue
                    }
                    let plistString = { (dict: [String: Any], key: String) -> String in
                        if let s = dict[key] as? String {
                            return s.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                        if let n = dict[key] as? NSNumber {
                            return n.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                        return ""
                    }
                    let appName = [plistString(info, "CFBundleDisplayName"), plistString(info, "CFBundleName")]
                        .first(where: { !$0.isEmpty }) ?? String(entry.dropLast(4))

                    var installedVer = [plistString(info, "CFBundleShortVersionString"), plistString(info, "CFBundleVersion")]
                        .first(where: { !$0.isEmpty }) ?? ""
                    if installedVer.isEmpty, let locInfo = Bundle(path: appPath)?.localizedInfoDictionary {
                        let s1 = (locInfo["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let s2 = (locInfo["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        installedVer = !s1.isEmpty ? s1 : s2
                    }
                    if installedVer.isEmpty {
                        let infoStr = plistString(info, "CFBundleGetInfoString")
                        if let range = infoStr.range(of: "\\d+(?:\\.\\d+)+", options: .regularExpression) {
                            installedVer = String(infoStr[range])
                        }
                    }
                    if installedVer.isEmpty {
                        let mdRes = self.runShell("mdls -name kMDItemVersion -raw '\(appPath)' 2>/dev/null")
                        let md = mdRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !md.isEmpty && md != "(null)" {
                            installedVer = md
                        }
                    }
                    if installedVer.isEmpty {
                        installedVer = "Unknown"
                    }

                    let feedUrl = plistString(info, "SUFeedURL").isEmpty ? nil : plistString(info, "SUFeedURL")
                    let isMas = fm.fileExists(atPath: appPath + "/Contents/_MASReceipt/receipt")

                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        var latestVer = installedVer
                        var dlUrl: String? = nil
                        var homeUrl: String? = nil
                        var sha256Hex: String? = nil
                        var outdated = false
                        var managerLabel = "Standalone App"
                        var masId: String? = nil
                        let versionKnown = installedVer != "Unknown"

                        let catalogMatch = vendorCatalog[entry.lowercased()]
                            ?? vendorCatalog["name:" + appName.lowercased()]
                            ?? vendorCatalog["token:" + appName.lowercased().replacingOccurrences(of: " ", with: "-")]
                        homeUrl = catalogMatch?.homepage
                        if homeUrl == nil, let feed = feedUrl, let u = URL(string: feed), let host = u.host {
                            homeUrl = "https://" + host
                        }

                        if let feed = feedUrl, feed.hasPrefix("https://") {
                            managerLabel = "Sparkle Appcast"
                            if let sparkle = self.checkSparkleFeed(feed) {
                                latestVer = sparkle.version
                                dlUrl = sparkle.downloadUrl
                                outdated = versionKnown && DepItemCompare.compare(sparkle.version, installedVer) > 0
                            }
                        } else if isMas {
                            managerLabel = "Mac App Store"
                            if let masInfo = masOutdatedMap[appName.lowercased()] {
                                latestVer = masInfo.latest
                                masId = masInfo.id
                                outdated = true
                            }
                        } else if let cat = catalogMatch {
                            managerLabel = "Vendor Website"
                            if !cat.version.isEmpty && cat.version != "latest" {
                                latestVer = cat.version
                                dlUrl = cat.downloadUrl
                                sha256Hex = cat.sha256
                                outdated = versionKnown && DepItemCompare.compare(cat.version, installedVer) > 0
                            } else if let dl = cat.downloadUrl {
                                dlUrl = dl
                            }
                        } else {
                            managerLabel = "Built-in / Vendor Updater"
                        }

                        let pinnedSet = self.loadPinnedSet()
                        let item = DepItem(
                            id: "app:\(bundleId):\(appPath)",
                            name: appName,
                            manager: managerLabel,
                            installedVersion: installedVer,
                            latestVersion: latestVer,
                            isOutdated: outdated,
                            isPinned: pinnedSet.contains(appName.lowercased()),
                            appPath: appPath,
                            feedUrl: feedUrl,
                            downloadUrl: dlUrl,
                            homepageUrl: homeUrl,
                            expectedSha256: sha256Hex,
                            masId: masId
                        )
                        lock.lock()
                        found.append(item)
                        lock.unlock()
                        group.leave()
                    }
                }
            }
            group.wait()

            // 2. Optional Homebrew scan only if enabled in policy
            if self.includeHomebrew {
                let brewRes = self.runShell("command -v brew >/dev/null 2>&1 && brew info --json=v2 --installed || true")
                if let data = brewRes.stdout.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let formulae = json["formulae"] as? [[String: Any]] {
                        for f in formulae {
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
                                latestVersion: latest,
                                isOutdated: outdated,
                                isPinned: pinned,
                                appPath: nil,
                                feedUrl: nil,
                                downloadUrl: nil,
                                homepageUrl: nil,
                                expectedSha256: nil,
                                masId: nil
                            ))
                        }
                    }
                    if let casks = json["casks"] as? [[String: Any]] {
                        for c in casks {
                            guard let token = c["token"] as? String else { continue }
                            let installed = c["installed"] as? String ?? "installed"
                            let latest = (c["version"] as? String)?.components(separatedBy: ",").first ?? installed
                            let outdated = c["outdated"] as? Bool ?? false
                            found.append(DepItem(
                                id: "brew-cask:\(token)",
                                name: token,
                                manager: "Homebrew Cask",
                                installedVersion: installed,
                                latestVersion: latest,
                                isOutdated: outdated,
                                isPinned: false,
                                appPath: nil,
                                feedUrl: nil,
                                downloadUrl: nil,
                                homepageUrl: nil,
                                expectedSha256: nil,
                                masId: nil
                            ))
                        }
                    }
                }
            }

            found.sort {
                if $0.isOutdated != $1.isOutdated { return $0.isOutdated && !$1.isOutdated }
                return $0.name.lowercased() < $1.name.lowercased()
            }

            let outdatedTotal = found.filter { $0.isOutdated && !$0.isPinned }.count

            DispatchQueue.main.async {
                self.items = found
                self.isScanning = false
                if found.isEmpty {
                    self.statusMessage = "No non-Apple apps found in /Applications."
                } else if outdatedTotal == 0 {
                    self.statusMessage = "\(found.count) non-Apple apps scanned — all verified feeds up to date."
                } else {
                    self.statusMessage = "\(outdatedTotal) of \(found.count) non-Apple apps have updates ready."
                }
            }
        }
    }

    func openWebsite(_ item: DepItem) {
        if let target = item.homepageUrl ?? item.downloadUrl, let url = URL(string: target) {
            NSWorkspace.shared.open(url)
            statusMessage = "Opened official download site for \(item.name)."
        }
    }

    func openDownload(_ item: DepItem) {
        if let target = item.downloadUrl ?? item.homepageUrl, let url = URL(string: target) {
            NSWorkspace.shared.open(url)
            statusMessage = "Opened direct download link for \(item.name) in your browser."
        }
    }

    func updateSingle(_ item: DepItem) {
        guard !isUpdating else { return }

        if (item.manager == "Built-in / Vendor Updater" || (item.manager == "Vendor Website" && item.downloadUrl == nil)),
           let home = item.homepageUrl ?? item.downloadUrl, let url = URL(string: home) {
            NSWorkspace.shared.open(url)
            statusMessage = "Opened official download site for \(item.name)."
            return
        }

        if item.manager == "Built-in / Vendor Updater", let appPath = item.appPath {
            NSWorkspace.shared.open(URL(fileURLWithPath: appPath))
            statusMessage = "Opened \(item.name) to run its built-in updater."
            return
        }

        isUpdating = true
        updatingId = item.id
        failedIds.remove(item.id)
        statusMessage = "Updating only \(item.name)..."

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            if (item.manager == "Sparkle Appcast" || item.manager == "Vendor Website"),
               let dl = item.downloadUrl, let targetPath = item.appPath {
                let res = self.installSparkleUpdate(name: item.name, targetAppPath: targetPath, downloadUrl: dl, expectedSha256: item.expectedSha256)
                DispatchQueue.main.async {
                    self.logOutput += "\n[\(item.manager)] \(item.name): \(res.message)\n"
                    if !res.ok { self.failedIds.insert(item.id) }
                    self.isUpdating = false
                    self.updatingId = nil
                    self.statusMessage = res.message
                    self.scanDependencies()
                }
                return
            }

            let cmd: String
            switch item.manager {
            case "Mac App Store":
                cmd = item.masId.map { "mas upgrade \($0)" } ?? "open macappstore://showUpdatesPage"
            case "Homebrew Formula":
                cmd = "brew upgrade '\(item.name)'"
            case "Homebrew Cask":
                cmd = "brew upgrade --cask '\(item.name)'"
            default:
                cmd = "echo No CLI updater available"
            }

            let res = self.runShell(cmd)
            let combined = [res.stdout, res.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
            DispatchQueue.main.async {
                self.logOutput += "\n$ \(cmd)\n\(combined)\n"
                if res.status != 0 { self.failedIds.insert(item.id) }
                self.isUpdating = false
                self.updatingId = nil
                self.statusMessage = res.status == 0 ? "Updated \(item.name)." : "Update notice for \(item.name) — use Website button to download manually."
                self.scanDependencies()
            }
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
        let dlRes = runShell("curl -fsSL -A 'SequoiaGuard/1.0' '\(downloadUrl)' -o '\(archivePath)'")
        guard dlRes.status == 0 else {
            return (false, "Download failed for \(name).")
        }

        if let expected = expectedSha256?.lowercased(), expected.count == 64 {
            let shaRes = runShell("shasum -a 256 '\(archivePath)' | awk '{print $1}'")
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
                _ = runShell("hdiutil detach '\(extractDir)' -quiet")
            }
        }

        let fileType = runShell("file -b '\(archivePath)'").stdout.lowercased()
        if fileType.contains("zip") || downloadUrl.lowercased().hasSuffix(".zip") {
            let unz = runShell("ditto -xk '\(archivePath)' '\(extractDir)'")
            guard unz.status == 0 else { return (false, "Failed extracting \(name) zip.") }
        } else {
            let dmgPath = tmpDir + "/update.dmg"
            try? fm.moveItem(atPath: archivePath, toPath: dmgPath)
            let mnt = runShell("hdiutil attach -nobrowse -quiet -mountpoint '\(extractDir)' '\(dmgPath)'")
            if mnt.status == 0 {
                mountedDmg = true
            } else {
                let unz = runShell("ditto -xk '\(dmgPath)' '\(extractDir)'")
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
                #if arch(x86_64)
                let archRes = runShell("lipo -archs '\(execPath)'")
                let archs = archRes.stdout.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if !archs.contains("x86_64") {
                    return (false, "Skipped \(name): update lacks Intel x86_64 support.")
                }
                #endif
            }
        }

        let verifyRes = runShell("codesign --verify --deep --strict '\(newAppPath)'")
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
                let cpRes = runShell("ditto '\(newAppPath)' '\(targetAppPath)'")
                return cpRes.status == 0
                    ? (true, "Updated \(name) cleanly (previous app saved in Trash).")
                    : (false, "Failed copying \(name): \(cpRes.stderr)")
            } catch {
                return (false, "Could not replace \(name): \(error.localizedDescription)")
            }
        } else {
            let osaProc = Process()
            osaProc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            let backupDir = homePath(".config/sequoiaguard/backups")
            try? fm.createDirectory(atPath: backupDir, withIntermediateDirectories: true)
            let backupPath = backupDir + "/" + bundleName + "." + String(Int(Date().timeIntervalSince1970))
            let shellCmd = "mv '" + targetAppPath + "' '" + backupPath + "' && ditto '" + newAppPath + "' '" + targetAppPath + "'"
            let appleScript = "do shell script " + String(format: "%@", "\"" + shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"") + " with administrator privileges"
            osaProc.arguments = ["-e", appleScript]
            do {
                try osaProc.run()
                osaProc.waitUntilExit()
                return osaProc.terminationStatus == 0
                    ? (true, "Updated \(name) with admin permission (previous version backed up).")
                    : (false, "Admin authorization cancelled or failed for \(name).")
            } catch {
                return (false, "Admin authorization failed for \(name): \(error.localizedDescription)")
            }
        }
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
}

struct DashboardView: View {
    @ObservedObject var vm: UpdaterViewModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("SequoiaGuard")
                        .font(.title2.bold())
                    Text(vm.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    if !vm.showLog { vm.loadScheduledLogIfNeeded() }
                    vm.showLog.toggle()
                } label: {
                    Text(vm.showLog ? "Hide Log" : "Show Log")
                }
                Button {
                    vm.scanDependencies()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(vm.isScanning || vm.isUpdating)

                Button {
                    vm.updateAll()
                } label: {
                    Label(vm.isUpdating ? "Updating..." : "Update All", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isScanning || vm.isUpdating)
            }
            .padding(16)

            Divider()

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
                        ForEach(vm.items) { item in
                            HStack(spacing: 12) {
                                if let path = item.appPath {
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                                        .resizable()
                                        .frame(width: 28, height: 28)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .font(.headline)
                                    Text(item.manager)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if item.isPinned {
                                    Text("\(item.installedVersion) · Pinned")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.orange)
                                    if item.homepageUrl != nil || item.downloadUrl != nil {
                                        Button("Website") {
                                            vm.openWebsite(item)
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                    Button("Unpin") {
                                        vm.togglePin(item)
                                    }
                                    .buttonStyle(.bordered)
                                } else if item.isOutdated {
                                    Text("\(item.installedVersion) -> \(item.latestVersion)")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.blue)
                                    if item.homepageUrl != nil || item.downloadUrl != nil {
                                        Button("Website") {
                                            vm.openWebsite(item)
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                    Button("Skip") {
                                        vm.togglePin(item)
                                    }
                                    .buttonStyle(.bordered)
                                    if vm.failedIds.contains(item.id) && (item.downloadUrl != nil || item.homepageUrl != nil) {
                                        Button("Manual Download") {
                                            vm.openDownload(item)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.orange)
                                    } else if item.downloadUrl != nil || item.manager == "Mac App Store" {
                                        Button(vm.updatingId == item.id ? "Updating..." : "Update") {
                                            vm.updateSingle(item)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(vm.isUpdating)
                                    }
                                } else {
                                    if item.installedVersion == "Unknown" && item.latestVersion != "Unknown" {
                                        Text("Installed: Unknown · Latest: \(item.latestVersion)")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Text(item.manager == "Built-in / Vendor Updater" ? "\(item.installedVersion) · Built-in" : "\(item.installedVersion) · Current")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    if item.homepageUrl != nil || item.downloadUrl != nil {
                                        Button("Website") {
                                            vm.openWebsite(item)
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                    if item.downloadUrl != nil && item.installedVersion == "Unknown" {
                                        Button(vm.updatingId == item.id ? "Updating..." : "Download") {
                                            vm.openDownload(item)
                                        }
                                        .buttonStyle(.bordered)
                                    } else if item.manager == "Built-in / Vendor Updater" && item.homepageUrl == nil {
                                        Button("Open") {
                                            vm.updateSingle(item)
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            Divider()
                        }
                    }
                }
            }

            if vm.showLog {
                Divider()
                ScrollView {
                    Text(vm.logOutput.isEmpty ? "No update output yet." : vm.logOutput)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .textSelection(.enabled)
                }
                .frame(height: 150)
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
        .frame(minWidth: 740, minHeight: 480)
        .onAppear {
            vm.loadScheduledLogIfNeeded()
            vm.scanDependencies()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    var statusItem: NSStatusItem?
    let vm = UpdaterViewModel()
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        setupStatusBar()

        let hosting = NSHostingView(rootView: DashboardView(vm: vm))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "SequoiaGuard — macOS Dependency Updater"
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
        appMenu.addItem(makeMenuItem("Open Dashboard", action: #selector(openDashboard)))
        appMenu.addItem(makeMenuItem("Check for Updates", action: #selector(refreshUpdates), key: "r"))
        appMenu.addItem(makeMenuItem("View Update Log", action: #selector(openUpdateLog), key: "l"))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit SequoiaGuard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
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
            let symbolName = vm.isUpdating || vm.isScanning
                ? "arrow.triangle.2.circlepath"
                : (outdated.isEmpty ? "checkmark.shield" : "arrow.down.circle.fill")
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "SequoiaGuard")
            button.title = outdated.isEmpty ? "" : " \(outdated.count)"
            button.toolTip = "SequoiaGuard — \(vm.statusMessage)"
        }

        let menu = NSMenu()
        menu.autoenablesItems = false
        let header = NSMenuItem(title: "SequoiaGuard v1.0.0", action: nil, keyEquivalent: "")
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
        menu.addItem(makeMenuItem("Open Dashboard", action: #selector(openDashboard)))
        menu.addItem(makeMenuItem("View Update Log...", action: #selector(openUpdateLog)))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit SequoiaGuard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        item.menu = menu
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
        vm.scanDependencies()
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
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 "$WORK_DIR/main.swift" -o "$WORK_DIR/$APP_NAME-arm64"
swiftc -O -swift-version 5 -target x86_64-apple-macos14.0 "$WORK_DIR/main.swift" -o "$WORK_DIR/$APP_NAME-x86_64"
lipo -create -output "$APP_DIR/Contents/MacOS/$APP_NAME" "$WORK_DIR/$APP_NAME-arm64" "$WORK_DIR/$APP_NAME-x86_64"
chmod +x "$APP_DIR/Contents/MacOS/$APP_NAME"

echo "Universal architectures verified: $(lipo -archs "$APP_DIR/Contents/MacOS/$APP_NAME")"

# 2. Bundle AppIcon.icns (uses custom AppIcon.icns / AppIcon.png / icon.png if present, else generates SequoiaGuard shield icon)
if [[ -f "./AppIcon.icns" ]]; then
  echo "Using custom ./AppIcon.icns"
  cp "./AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
elif [[ -f "./AppIcon.png" || -f "./icon.png" ]]; then
  CUSTOM_PNG="./AppIcon.png"
  [[ -f "./icon.png" ]] && [[ ! -f "./AppIcon.png" ]] && CUSTOM_PNG="./icon.png"
  echo "Converting custom $CUSTOM_PNG to AppIcon.icns..."
  mkdir -p "$WORK_DIR/AppIcon.iconset"
  for sz in 16 32 128 256 512; do
    dbl=$((sz * 2))
    sips -s format png -z "$sz" "$sz" "$CUSTOM_PNG" --out "$WORK_DIR/AppIcon.iconset/icon_${sz}x${sz}.png" >/dev/null
    sips -s format png -z "$dbl" "$dbl" "$CUSTOM_PNG" --out "$WORK_DIR/AppIcon.iconset/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$WORK_DIR/AppIcon.iconset" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
else
  cat <<'EOF_ICON' > "$WORK_DIR/make_icon.swift"
import AppKit
import Foundation

let outDir = CommandLine.arguments[1]
let entries: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

for (filename, px) in entries {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { continue }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let pad = s * 0.08
    let cardRect = NSRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: s * 0.22, yRadius: s * 0.22)

    let grad = NSGradient(colors: [
        NSColor(calibratedRed: 0.07, green: 0.14, blue: 0.28, alpha: 1.0),
        NSColor(calibratedRed: 0.12, green: 0.34, blue: 0.68, alpha: 1.0)
    ])
    grad?.draw(in: cardPath, angle: 65)

    NSColor(calibratedWhite: 1.0, alpha: 0.18).setStroke()
    cardPath.lineWidth = max(1, s * 0.018)
    cardPath.stroke()

    let shield = NSBezierPath()
    shield.move(to: NSPoint(x: s * 0.50, y: s * 0.78))
    shield.line(to: NSPoint(x: s * 0.72, y: s * 0.69))
    shield.curve(to: NSPoint(x: s * 0.50, y: s * 0.22),
                 controlPoint1: NSPoint(x: s * 0.72, y: s * 0.45),
                 controlPoint2: NSPoint(x: s * 0.62, y: s * 0.30))
    shield.curve(to: NSPoint(x: s * 0.28, y: s * 0.69),
                 controlPoint1: NSPoint(x: s * 0.38, y: s * 0.30),
                 controlPoint2: NSPoint(x: s * 0.28, y: s * 0.45))
    shield.close()
    NSColor(calibratedRed: 0.96, green: 0.98, blue: 1.0, alpha: 0.96).setFill()
    shield.fill()

    let check = NSBezierPath()
    check.move(to: NSPoint(x: s * 0.40, y: s * 0.51))
    check.line(to: NSPoint(x: s * 0.48, y: s * 0.42))
    check.line(to: NSPoint(x: s * 0.62, y: s * 0.59))
    check.lineCapStyle = .round
    check.lineJoinStyle = .round
    check.lineWidth = max(1.5, s * 0.065)
    NSColor(calibratedRed: 0.09, green: 0.46, blue: 0.82, alpha: 1.0).setStroke()
    check.stroke()

    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: outDir + "/" + filename))
    }
}
EOF_ICON

  mkdir -p "$WORK_DIR/AppIcon.iconset"
  swift "$WORK_DIR/make_icon.swift" "$WORK_DIR/AppIcon.iconset"
  iconutil -c icns "$WORK_DIR/AppIcon.iconset" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

# 3. Bundle Info.plist, updater script, and LaunchAgent template
cat <<EOF_INFO > "$APP_DIR/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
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
  <string>1</string>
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
# SequoiaGuard Automated Dependency Updater for macOS Sequoia (15.x)
# Generated for Universal (Apple Silicon arm64 + Intel x86_64) macOS launchd execution
set -uo pipefail

export PATH="/usr/local/bin:/usr/local/sbin:$HOME/.local/bin:$HOME/.cargo/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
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
  /usr/bin/osascript -l JavaScript - "$xml_file" "$current_ver" "$host_os" <<'EOF_JXA'
ObjC.import("Foundation");
function run(argv) {
  const xmlPath = argv[0];
  const curVer = argv[1] || "0";
  const hostOs = argv[2] || "15.0";
  const verTuple = (v) => (String(v).match(/\d+/g) || [0]).map(Number);
  const cmpVer = (a, b) => {
    const pa = verTuple(a), pb = verTuple(b), n = Math.max(pa.length, pb.length);
    for (let i = 0; i < n; i++) {
      const va = pa[i] || 0, vb = pb[i] || 0;
      if (va < vb) return -1; if (va > vb) return 1;
    }
    return 0;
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
  let bestVer = "", bestUrl = "";
  for (let i = 0; i < items.count; i++) {
    const item = items.objectAtIndex(i);
    const channel = textOf(item, "*[local-name()='channel']");
    if (channel && channel.toLowerCase() !== "release") continue;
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
      if (!urlAttr || !svAttr) continue;
      const encMin = encMinAttr ? ObjC.unwrap(encMinAttr.stringValue) : "";
      if (encMin && cmpVer(hostOs, encMin) < 0) continue;
      const url = ObjC.unwrap(urlAttr.stringValue);
      const sv = ObjC.unwrap(svAttr.stringValue);
      if (url.startsWith("https://") && (url.endsWith(".zip") || url.endsWith(".dmg")) && sv) {
        if (!bestVer || cmpVer(sv, bestVer) > 0) { bestVer = sv; bestUrl = url; }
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
  if ! /usr/bin/curl -fsSL --max-time 10 -A "SequoiaGuard/1.0" "$feed" -o "$xml_tmp" 2>/dev/null; then
    rm -f "$xml_tmp"
    continue
  fi
  match=$(parse_sparkle_update "$xml_tmp" "$cur_ver" "$HOST_OS_VER" 2>/dev/null || true)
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
    if [[ "$compat_ok" -eq 1 && "$HOST_ARCH" == "x86_64" && -n "$cand_exec" && -f "$cand/Contents/MacOS/$cand_exec" ]]; then
      if ! /usr/bin/lipo -archs "$cand/Contents/MacOS/$cand_exec" 2>/dev/null | grep -qw "x86_64"; then
        log "Skipped $app_name $best_ver: update does not include Intel x86_64 binary"
        compat_ok=0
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

if command -v brew >/dev/null 2>&1; then
  # Pre-upgrade Brewfile snapshot for rollback visibility
  brew bundle dump --force --file="$BACKUP_DIR/Brewfile.$(date +%Y%m%d-%H%M%S)" >>"$LOG_FILE" 2>&1 || true
  brew update >>"$LOG_FILE" 2>&1
  OUTDATED_FORMULAE=$(brew outdated --formula --quiet)
  if [[ -n "$OUTDATED_FORMULAE" ]]; then
    log "Upgrading Homebrew formulae: $(echo "$OUTDATED_FORMULAE" | tr "\n" " ")"
    if brew upgrade --formula >>"$LOG_FILE" 2>&1; then
      UPDATED_COUNT=$((UPDATED_COUNT + $(echo "$OUTDATED_FORMULAE" | wc -l | tr -d " ")))
    fi
  fi
  OUTDATED_CASKS=$(brew outdated --cask --greedy --quiet)
  if [[ -n "$OUTDATED_CASKS" ]]; then
    if [[ -n "$OUTDATED_CASKS" ]]; then
      log "Upgrading Homebrew casks: $(echo "$OUTDATED_CASKS" | tr "\n" " ")"
      echo "$OUTDATED_CASKS" | xargs brew upgrade --cask >>"$LOG_FILE" 2>&1 || true
      UPDATED_COUNT=$((UPDATED_COUNT + $(echo "$OUTDATED_CASKS" | wc -l | tr -d " ")))
    fi
  fi
  brew autoremove >>"$LOG_FILE" 2>&1 || true
  brew cleanup --prune=7 >>"$LOG_FILE" 2>&1 || true
  brew doctor >>"$LOG_FILE" 2>&1 || log "Warning: brew doctor reported notices. Review log."
fi

if command -v mas >/dev/null 2>&1; then
  MAS_OUTDATED=$(mas outdated)
  if [[ -n "$MAS_OUTDATED" ]]; then
    log "Upgrading Mac App Store apps..."
    mas upgrade >>"$LOG_FILE" 2>&1 || true
    UPDATED_COUNT=$((UPDATED_COUNT + 1))
  fi
fi

if command -v npm >/dev/null 2>&1; then
  log "Updating global npm packages..."
  npm update -g >>"$LOG_FILE" 2>&1 || true
fi

if command -v pipx >/dev/null 2>&1; then
  log "Upgrading pipx Python environments..."
  pipx upgrade-all >>"$LOG_FILE" 2>&1 || true
fi

if command -v rustup >/dev/null 2>&1; then
  log "Updating Rust toolchains..."
  rustup update >>"$LOG_FILE" 2>&1 || true
fi

log "Completed maintenance cycle. Packages updated: $UPDATED_COUNT"
if [[ "$UPDATED_COUNT" -gt 0 ]]; then
  notify_macos "SequoiaGuard" "Updated $UPDATED_COUNT third-party dependencies on macOS Sequoia."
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

# 3. Postinstall script to configure LaunchAgent for the active console user
cat <<'EOF_POST' > "$PKG_SCRIPTS/postinstall"
#!/bin/zsh
set -euo pipefail
CONSOLE_USER="$(stat -f%Su /dev/console)"
if [[ -z "$CONSOLE_USER" || "$CONSOLE_USER" == "loginwindow" || "$CONSOLE_USER" == "root" ]]; then
  echo "No active GUI user session; skipping per-user LaunchAgent bootstrap."
  exit 0
fi
USER_HOME="$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory | awk '{print $2}')"
USER_UID="$(id -u "$CONSOLE_USER")"

mkdir -p "$USER_HOME/.local/bin" "$USER_HOME/Library/LaunchAgents" "$USER_HOME/Library/Logs"
cp "/Applications/SequoiaGuard.app/Contents/Resources/sequoia-autoupdate.sh" "$USER_HOME/.local/bin/sequoia-autoupdate.sh"
chmod +x "$USER_HOME/.local/bin/sequoia-autoupdate.sh"

sed "s|/Users/YOUR_USERNAME|$USER_HOME|g" "/Applications/SequoiaGuard.app/Contents/Resources/com.sequoia.depguard.plist" > "$USER_HOME/Library/LaunchAgents/com.sequoia.depguard.plist"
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
  "$WORK_DIR/SequoiaGuard-component.pkg"

mkdir -p "$(dirname "$OUT_PKG")"
productbuild \
  --package "$WORK_DIR/SequoiaGuard-component.pkg" \
  "$OUT_PKG"

ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$OUT_APP_ZIP"

echo ""
echo "Built Universal .app archive: $OUT_APP_ZIP"
echo "Built Universal installer package: $OUT_PKG"
echo "Unzip SequoiaGuard-Universal-App.zip for direct drag-to-Applications use, or run SequoiaGuard-Universal.pkg to also configure scheduled LaunchAgent updates."

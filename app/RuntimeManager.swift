import CryptoKit
import Foundation

@MainActor
final class RuntimeManager: ObservableObject {
    @Published var syncState: RuntimeSyncState = .unknown
    @Published var instanceInfo = RunningInstanceInfo()
    @Published var sourceVersionText: String = "未检测"
    @Published var runtimeVersionText: String = "未生成"
    @Published var lastSyncLog: [String] = []

    private var watchTimer: Timer?

    init(startMonitoring: Bool = true) {
        refreshState()
        if startMonitoring {
            watchTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshRunningInstances()
                }
            }
        }
    }

    static func embeddedResourceURL(named name: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: nil) {
            return url
        }
        let exeDir = Bundle.main.executableURL?.deletingLastPathComponent()
        let buildSibling = exeDir?.appendingPathComponent(name)
        if let buildSibling, FileManager.default.fileExists(atPath: buildSibling.path) {
            return buildSibling
        }
        let repoFallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("build/\(name)")
        if FileManager.default.fileExists(atPath: repoFallback.path) {
            return repoFallback
        }
        return nil
    }

    static func readAppMetadata(appURL: URL) -> (short: String, build: String, lsMtime: Double)? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        let short = dict["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = dict["CFBundleVersion"] as? String ?? short
        let lsURL = appURL.appendingPathComponent("Contents/Resources/bin/language_server")
        let lsMtime = ((try? FileManager.default.attributesOfItem(atPath: lsURL.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (short, build, lsMtime)
    }

    nonisolated static func sha256Hex(of url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func refreshState() {
        refreshRunningInstances()

        guard FileManager.default.fileExists(atPath: AppPaths.sourceAppURL.path),
              let srcMeta = Self.readAppMetadata(appURL: AppPaths.sourceAppURL) else {
            sourceVersionText = "未安装"
            syncState = .missingSource
            return
        }
        sourceVersionText = "\(srcMeta.short) (\(srcMeta.build))"

        let runtimeExists = FileManager.default.fileExists(atPath: AppPaths.runtimeAppURL.path)
        guard runtimeExists,
              let stampData = try? Data(contentsOf: AppPaths.versionStampURL),
              let stamp = try? JSONDecoder().decode(VersionStamp.self, from: stampData) else {
            runtimeVersionText = "未生成"
            syncState = .needsInitialSync
            return
        }
        runtimeVersionText = "\(stamp.shortVersion) (\(stamp.buildVersion))"

        let currentDylibHash = Self.embeddedResourceURL(named: "libantigravity_proxy.dylib").map { Self.sha256Hex(of: $0) } ?? ""
        let needsUpdate = stamp.shortVersion != srcMeta.short
            || stamp.buildVersion != srcMeta.build
            || abs(stamp.languageServerMtime - srcMeta.lsMtime) > 1.0
            || (!currentDylibHash.isEmpty && stamp.dylibSha256 != currentDylibHash)

        if needsUpdate {
            syncState = .updateAvailable(
                sourceVersion: "\(srcMeta.short) (\(srcMeta.build))",
                runtimeVersion: "\(stamp.shortVersion) (\(stamp.buildVersion))"
            )
        } else {
            syncState = .synced(stamp)
        }
    }

    func refreshRunningInstances() {
        let info = Self.queryRunningInstances()
        instanceInfo = info
    }

    nonisolated private static func queryRunningInstances() -> RunningInstanceInfo {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-fl", "Antigravity"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()

        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        var info = RunningInstanceInfo()
        let origPrefix = "/Applications/Antigravity.app/Contents/MacOS/Antigravity"
        let rtPrefix = AppPaths.runtimeAppURL.path + "/Contents/MacOS/Antigravity"

        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let spaceIdx = trimmed.firstIndex(of: " "),
                  let pid = Int(trimmed[..<spaceIdx]) else { continue }
            let cmd = String(trimmed[trimmed.index(after: spaceIdx)...])
            if cmd.hasPrefix(origPrefix) {
                info.originalRunning = true
                info.originalPids.append(pid)
            } else if cmd.hasPrefix(rtPrefix) {
                info.proxiedRunning = true
                info.proxiedPids.append(pid)
            }
        }
        return info
    }

    func syncRuntime() async -> Bool {
        guard FileManager.default.fileExists(atPath: AppPaths.sourceAppURL.path),
              let srcMeta = Self.readAppMetadata(appURL: AppPaths.sourceAppURL) else {
            syncState = .missingSource
            return false
        }
        guard let dylibSrc = Self.embeddedResourceURL(named: "libantigravity_proxy.dylib"),
              let entSrc = Self.embeddedResourceURL(named: "runtime-entitlements.plist") else {
            syncState = .failed("应用包内缺少 libantigravity_proxy.dylib 或 entitlements 资源")
            return false
        }

        lastSyncLog.removeAll()
        syncState = .syncing("正在复制原版应用 (APFS CoW)...")
        lastSyncLog.append("源应用: \(AppPaths.sourceAppURL.path) (\(srcMeta.short))")

        let result = await Task.detached(priority: .userInitiated) { () -> (Bool, [String], String?, VersionStamp?) in
            Self.performSync(srcMeta: srcMeta, dylibSrc: dylibSrc, entSrc: entSrc)
        }.value

        lastSyncLog.append(contentsOf: result.1)
        if result.0, let stamp = result.3 {
            runtimeVersionText = "\(stamp.shortVersion) (\(stamp.buildVersion))"
            syncState = .synced(stamp)
            return true
        } else {
            syncState = .failed(result.2 ?? "未知错误")
            return false
        }
    }

    nonisolated private static func performSync(
        srcMeta: (short: String, build: String, lsMtime: Double),
        dylibSrc: URL,
        entSrc: URL
    ) -> (Bool, [String], String?, VersionStamp?) {
        var logs: [String] = []
        let fm = FileManager.default
        let runtimeDir = AppPaths.runtimeDir
        let runtimeApp = AppPaths.runtimeAppURL
        let stagingApp = runtimeDir.appendingPathComponent("Antigravity.staging.app", isDirectory: true)

        do {
            try fm.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: stagingApp.path) {
                try fm.removeItem(at: stagingApp)
            }

            logs.append("使用 APFS Clone 复制应用副本...")
            let (cpOk, cpErr) = runTool("/bin/cp", ["-cR", AppPaths.sourceAppURL.path, stagingApp.path])
            if !cpOk {
                logs.append("cp -cR 失败，回退至普通复制: \(cpErr)")
                if fm.fileExists(atPath: stagingApp.path) {
                    try? fm.removeItem(at: stagingApp)
                }
                let (cpFallbackOk, cpFallbackErr) = runTool("/bin/cp", ["-R", AppPaths.sourceAppURL.path, stagingApp.path])
                if !cpFallbackOk {
                    return (false, logs, "复制失败: \(cpFallbackErr)", nil)
                }
            }

            let dylibDest = stagingApp.appendingPathComponent("Contents/Resources/libantigravity_proxy.dylib")
            if fm.fileExists(atPath: dylibDest.path) {
                try fm.removeItem(at: dylibDest)
            }
            try fm.copyItem(at: dylibSrc, to: dylibDest)
            logs.append("已注入动态库: Contents/Resources/libantigravity_proxy.dylib")

            _ = runTool("/usr/bin/xattr", ["-cr", stagingApp.path])

            // 1. Sign injected dylib
            let (dylibSignOk, dylibSignErr) = codesign(path: dylibDest.path, entitlements: nil)
            if !dylibSignOk {
                return (false, logs, "签名 dylib 失败: \(dylibSignErr)", nil)
            }

            // 2. Sign bin executables with entitlements (e.g. language_server, agy-desktop-helper)
            let binDir = stagingApp.appendingPathComponent("Contents/Resources/bin")
            if let binItems = try? fm.contentsOfDirectory(at: binDir, includingPropertiesForKeys: nil) {
                for item in binItems {
                    let (ok, err) = codesign(path: item.path, entitlements: entSrc.path)
                    if !ok {
                        return (false, logs, "签名 \(item.lastPathComponent) 失败: \(err)", nil)
                    }
                }
                logs.append("已重签 Contents/Resources/bin 下 \(binItems.count) 个辅助进程")
            }

            // 3. Sign embedded .dylib / .so / .node files inside Frameworks & Resources/app.asar.unpacked
            let frameworksDir = stagingApp.appendingPathComponent("Contents/Frameworks")
            let unpackedDir = stagingApp.appendingPathComponent("Contents/Resources/app.asar.unpacked")
            for baseDir in [frameworksDir, unpackedDir] {
                if let enumerator = fm.enumerator(at: baseDir, includingPropertiesForKeys: [.isRegularFileKey]) {
                    while let fileURL = enumerator.nextObject() as? URL {
                        let ext = fileURL.pathExtension.lowercased()
                        if ext == "dylib" || ext == "so" || ext == "node" {
                            let (ok, err) = codesign(path: fileURL.path, entitlements: nil)
                            if !ok {
                                return (false, logs, "签名原生库 \(fileURL.lastPathComponent) 失败: \(err)", nil)
                            }
                        }
                    }
                }
            }

            // 4. Sign Frameworks (*.framework)
            if let fwItems = try? fm.contentsOfDirectory(at: frameworksDir, includingPropertiesForKeys: nil) {
                for fw in fwItems where fw.pathExtension == "framework" {
                    // Sign nested Helpers/Executables inside framework if any
                    let versionsDir = fw.appendingPathComponent("Versions")
                    if let en = fm.enumerator(at: versionsDir, includingPropertiesForKeys: [.isRegularFileKey]) {
                        while let f = en.nextObject() as? URL {
                            if let vals = try? f.resourceValues(forKeys: [.isRegularFileKey]),
                               vals.isRegularFile == true,
                               fm.isExecutableFile(atPath: f.path),
                               f.pathExtension.isEmpty {
                                _ = codesign(path: f.path, entitlements: nil)
                            }
                        }
                    }
                    let (ok, err) = codesign(path: fw.path, entitlements: nil)
                    if !ok {
                        return (false, logs, "签名框架 \(fw.lastPathComponent) 失败: \(err)", nil)
                    }
                }
                // 5. Sign Electron Helper .app bundles with entitlements
                for helperApp in fwItems where helperApp.pathExtension == "app" {
                    let (ok, err) = codesign(path: helperApp.path, entitlements: entSrc.path)
                    if !ok {
                        return (false, logs, "签名 Helper \(helperApp.lastPathComponent) 失败: \(err)", nil)
                    }
                }
                logs.append("已由内向外重签所有 Framework 与 Electron Helper")
            }

            // 6. Sign outer app bundle with entitlements
            let (outerOk, outerErr) = codesign(path: stagingApp.path, entitlements: entSrc.path)
            if !outerOk {
                return (false, logs, "签名外层 App 失败: \(outerErr)", nil)
            }

            // 7. Verify outer app
            let (verOk, verErr) = runTool("/usr/bin/codesign", ["--verify", "--verbose=2", stagingApp.path])
            if !verOk {
                return (false, logs, "签名校验失败: \(verErr)", nil)
            }
            logs.append("codesign --verify 校验通过")

            if fm.fileExists(atPath: runtimeApp.path) {
                try fm.removeItem(at: runtimeApp)
            }
            try fm.moveItem(at: stagingApp, to: runtimeApp)

            let stamp = VersionStamp(
                shortVersion: srcMeta.short,
                buildVersion: srcMeta.build,
                languageServerMtime: srcMeta.lsMtime,
                syncedAt: Date(),
                dylibSha256: sha256Hex(of: dylibSrc)
            )
            let stampData = try JSONEncoder().encode(stamp)
            try stampData.write(to: AppPaths.versionStampURL, options: .atomic)
            logs.append("Runtime 同步完成: \(runtimeApp.path)")
            return (true, logs, nil, stamp)
        } catch {
            return (false, logs, error.localizedDescription, nil)
        }
    }

    nonisolated private static func codesign(path: String, entitlements: String?) -> (Bool, String) {
        var args = ["--force", "--sign", "-", "--timestamp=none"]
        if let ent = entitlements {
            args += ["--entitlements", ent]
        }
        args.append(path)
        return runTool("/usr/bin/codesign", args)
    }

    nonisolated private static func runTool(_ exe: String, _ args: [String]) -> (Bool, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        let errPipe = Pipe()
        let outPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = outPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return (false, error.localizedDescription)
        }
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (proc.terminationStatus == 0, (err + "\n" + out).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func launchProxiedAntigravity(config: ProxyConfig) async -> (Bool, String) {
        refreshState()
        if instanceInfo.originalRunning {
            return (false, "检测到原版 /Applications/Antigravity.app 正在运行。由于单实例锁限制，请先完全退出原版 Antigravity，再启动代理版。")
        }

        if !syncState.isReady {
            let ok = await syncRuntime()
            if !ok {
                return (false, syncState.summaryText)
            }
        }

        let runtimeExe = AppPaths.runtimeAppURL.appendingPathComponent("Contents/MacOS/Antigravity")
        let runtimeDylib = AppPaths.runtimeAppURL.appendingPathComponent("Contents/Resources/libantigravity_proxy.dylib")
        guard FileManager.default.fileExists(atPath: runtimeExe.path),
              FileManager.default.fileExists(atPath: runtimeDylib.path) else {
            return (false, "Runtime 可执行文件或动态库不存在，请先点击同步")
        }

        let proc = Process()
        proc.executableURL = runtimeExe

        let scheme = config.type == .http ? "http" : "socks5"
        let authPart = config.username.isEmpty ? "" : "\(config.username):\(config.password)@"
        let proxyURL = "\(scheme)://\(authPart)\(config.host):\(config.port)"

        var env = ProcessInfo.processInfo.environment
        env["DYLD_INSERT_LIBRARIES"] = runtimeDylib.path
        env["AGPROXY_CONFIG_PATH"] = AppPaths.configURL.path
        env["AGPROXY_LOG_PATH"] = AppPaths.logURL.path
        env["AGPROXY_FAKEIP_PATH"] = AppPaths.fakeIPURL.path
        env["GODEBUG"] = "netdns=cgo"
        env["HTTP_PROXY"] = proxyURL
        env["HTTPS_PROXY"] = proxyURL
        env["ALL_PROXY"] = proxyURL
        env["http_proxy"] = proxyURL
        env["https_proxy"] = proxyURL
        env["all_proxy"] = proxyURL
        env["NO_PROXY"] = "localhost,127.0.0.1,::1"
        env["no_proxy"] = "localhost,127.0.0.1,::1"
        proc.environment = env

        if config.enabled {
            let electronScheme = config.type == .http ? "http" : "socks5"
            proc.arguments = [
                "--proxy-server=\(electronScheme)://\(config.host):\(config.port)",
                "--proxy-bypass-list=<-loopback>;localhost;127.0.0.1"
            ]
        }

        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.refreshRunningInstances()
            }
            return (true, "已启动代理版 Antigravity（\(config.type.displayName) \(config.host):\(config.port)）")
        } catch {
            return (false, "启动失败: \(error.localizedDescription)")
        }
    }
}

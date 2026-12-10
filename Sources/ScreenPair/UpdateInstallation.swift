import Darwin
import Foundation
import Security

/// A signed ZIP and its enclosed app must both satisfy the installed app's signing requirement.
private struct UpdateIdentity {
    let requirement: SecRequirement
    let text: String
    let leaf: SecCertificate

    init(app: URL) throws {
        let code = try Self.code(app)
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else {
            throw UpdateIssue("无法读取当前应用的代码签名。")
        }
        self.requirement = requirement
        self.text = text as String
        leaf = try Self.leaf(code)
    }

    func validate(_ app: URL) throws {
        let candidate = try Self.code(app)
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        var declared: SecRequirement?
        var text: CFString?
        guard SecStaticCodeCheckValidity(candidate, flags, requirement) == errSecSuccess,
              SecCodeCopyDesignatedRequirement(candidate, [], &declared) == errSecSuccess, let declared,
              SecRequirementCopyString(declared, [], &text) == errSecSuccess, text as String? == self.text,
              try CFEqual(Self.leaf(candidate), leaf) else {
            throw UpdateIssue("新版本的应用签名与当前安装不一致，已停止更新。")
        }
    }

    private static func code(_ url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateIssue("无法验证 ScreenPair 的应用包。")
        }
        return code
    }

    private static func leaf(_ code: SecStaticCode) throws -> SecCertificate {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certs = (info as NSDictionary?)?[kSecCodeInfoCertificates] as? [SecCertificate], let leaf = certs.first else {
            throw UpdateIssue("当前安装使用临时签名。请使用原来的长期签名构建或安装 ScreenPair 后再更新。")
        }
        return leaf
    }
}

struct PreparedUpdate {
    let installed: URL
    let directory: URL
    private var staged: URL { directory.appendingPathComponent("ScreenPair.app") }
    let fromVersion: ReleaseVersion
    let version: ReleaseVersion

    static func makeDirectory(beside installed: URL) throws -> URL {
        let dir = installed.deletingLastPathComponent().appendingPathComponent(".ScreenPair-update-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            return dir
        } catch {
            throw UpdateIssue("当前安装位置无法写入。请把 ScreenPair 放入你可以写入的「应用程序」文件夹，再重新打开。")
        }
    }

    static func version(at app: URL) throws -> ReleaseVersion {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let value = info["CFBundleShortVersionString"] as? String, let version = ReleaseVersion(value) else {
            throw UpdateIssue("无法识别 ScreenPair 的版本号。")
        }
        return version
    }

    static func verify(archive: URL, signature: URL, in directory: URL, installed: URL, version: ReleaseVersion) throws -> Self {
        let current = try Self.version(at: installed)
        guard current < version else { throw UpdateIssue("当前版本已更新。") }
        let identity = try UpdateIdentity(app: installed)
        guard try run("/usr/bin/codesign", ["--verify", "--strict", "--detached", signature.path,
                                            "-R=" + identity.text, archive.path]) else {
            throw UpdateIssue("安装包未通过当前签名的校验，已停止更新。")
        }
        guard try run("/usr/bin/ditto", ["-x", "-k", archive.path, directory.path]) else {
            throw UpdateIssue("未能解压更新。")
        }
        let result = Self(installed: installed, directory: directory, fromVersion: current, version: version)
        try identity.validate(result.staged)
        let plist = result.staged.appendingPathComponent("Contents/Info.plist")
        guard try Self.version(at: result.staged) == version,
              let info = NSDictionary(contentsOf: plist),
              info["CFBundleIdentifier"] as? String == "io.github.foolyuyu.ScreenPair",
              info["CFBundleExecutable"] as? String == "ScreenPair",
              let minimum = info["LSMinimumSystemVersion"] as? String,
              ProcessInfo.processInfo.operatingSystemVersionStringMeets(minimum) else {
            throw UpdateIssue("安装包的版本或系统要求与本机不符。")
        }
        return result
    }

    func discard() { try? FileManager.default.removeItem(at: directory) }

    /// Atomic exchange leaves the old bundle available to the relaunch helper for rollback.
    func install(relaunch: (URL, URL) throws -> Void = Self.startRelaunchHelper) throws {
        do {
            guard try Self.version(at: installed) == fromVersion else { throw UpdateIssue("安装期间版本已改变，请重新检查。") }
            try UpdateIdentity(app: installed).validate(staged)
            try Self.swap(staged, installed)
        } catch {
            discard()
            throw error
        }
        do { try relaunch(staged, installed) }
        catch {
            try Self.swap(staged, installed)
            discard()
            throw error
        }
    }

    private static func startRelaunchHelper(backup: URL, installed: URL) throws {
        let helper = Process()
        helper.executableURL = backup.appendingPathComponent("Contents/MacOS/ScreenPair")
        helper.arguments = ["--finish-update", String(getpid()), installed.path]
        try helper.run()
    }

    /// Runs from the exchanged old bundle. Launch Services disallows two live ScreenPair instances.
    static func finishRelaunch(parent: pid_t, installed: URL, backup: URL) throws {
        let dir = backup.deletingLastPathComponent()
        guard parent > 1, backup.lastPathComponent == "ScreenPair.app",
              dir.lastPathComponent.hasPrefix(".ScreenPair-update-"),
              UUID(uuidString: String(dir.lastPathComponent.dropFirst(".ScreenPair-update-".count))) != nil,
              dir.deletingLastPathComponent().resolvingSymlinksInPath().path == installed.deletingLastPathComponent().resolvingSymlinksInPath().path,
              installed.pathExtension == "app", installed.standardizedFileURL != backup.standardizedFileURL else {
            throw UpdateIssue("无法确认更新的安装位置。")
        }
        for _ in 0..<300 {
            if kill(parent, 0) != 0 { break }
            usleep(100_000)
        }
        if kill(parent, 0) == 0 {
            try swap(backup, installed)
        } else if try !run("/usr/bin/open", ["-g", "-a", installed.path]) {
            try swap(backup, installed)
            guard try run("/usr/bin/open", ["-g", "-a", installed.path, "--args", "--update-rolled-back"]) else {
                throw UpdateIssue("已还原上一版本，请重新打开 ScreenPair。")
            }
        }
        try FileManager.default.removeItem(at: dir)
    }

    private static func swap(_ first: URL, _ second: URL) throws {
        guard renameatx_np(AT_FDCWD, first.path, AT_FDCWD, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func run(_ path: String, _ arguments: [String]) throws -> Bool {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: path)
        tool.arguments = arguments
        tool.standardOutput = FileHandle.nullDevice
        tool.standardError = FileHandle.nullDevice
        try tool.run()
        tool.waitUntilExit()
        return tool.terminationStatus == 0
    }
}

private extension ProcessInfo {
    func operatingSystemVersionStringMeets(_ minimum: String) -> Bool {
        let parts = minimum.split(separator: ".", omittingEmptySubsequences: false)
        let values = parts.compactMap { Int($0) }
        guard (1...3).contains(parts.count), values.count == parts.count, values.allSatisfy({ $0 >= 0 }) else { return false }
        let v = values + [0, 0]
        return isOperatingSystemAtLeast(.init(majorVersion: v[0], minorVersion: v[1], patchVersion: v[2]))
    }
}

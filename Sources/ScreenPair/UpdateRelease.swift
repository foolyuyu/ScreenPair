import Foundation

struct ReleaseVersion: Comparable, CustomStringConvertible {
    private let parts: [Int]
    var description: String { parts.map(String.init).joined(separator: ".") }

    init?(_ text: String) {
        let tokens = text.split(separator: ".", omittingEmptySubsequences: false)
        guard tokens.count == 3 else { return nil }
        let numbers = tokens.compactMap { Int($0) }
        guard numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }),
              numbers.map(String.init).joined(separator: ".") == text else { return nil }
        parts = numbers
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

struct UpdateIssue: LocalizedError {
    let errorDescription: String?
    init(_ detail: String) { errorDescription = detail }
}

struct UpdateRelease {
    let version: ReleaseVersion
    let archive: URL?
    let signature: URL?

    private struct Metadata: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
    }

    init(data: Data) throws {
        let meta = try JSONDecoder().decode(Metadata.self, from: data)
        guard !meta.draft, !meta.prerelease, meta.tag_name.first == "v",
              let version = ReleaseVersion(String(meta.tag_name.dropFirst())) else {
            throw UpdateIssue("GitHub 返回的正式版本信息无效。")
        }
        self.version = version
        let name = "ScreenPair-\(version)-universal.zip"
        func asset(_ filename: String) -> URL? {
            let expected = "https://github.com/foolyuyu/ScreenPair/releases/download/\(meta.tag_name)/\(filename)"
            return meta.assets.first { $0.name == filename && $0.browser_download_url.absoluteString == expected }?.browser_download_url
        }
        archive = asset(name)
        signature = asset(name + ".sig")
    }
}

struct UpdateService {
    let session: URLSession
    init(session: URLSession = .shared) { self.session = session }

    func latest() async throws -> UpdateRelease {
        let url = URL(string: "https://api.github.com/repos/foolyuyu/ScreenPair/releases/latest")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("ScreenPair", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        try accept(response)
        return try UpdateRelease(data: data)
    }

    func prepare(_ release: UpdateRelease, for installed: URL) async throws -> PreparedUpdate {
        guard let archive = release.archive, let signature = release.signature else {
            throw UpdateIssue("这个版本还没有发布完整的签名安装包。请稍后再试。")
        }
        let directory = try PreparedUpdate.makeDirectory(beside: installed)
        do {
            let zip = directory.appendingPathComponent("update.zip")
            let sig = directory.appendingPathComponent("update.sig")
            try await download(signature, to: sig)
            try await download(archive, to: zip)
            try Task.checkCancellation()
            let prepared = try PreparedUpdate.verify(archive: zip, signature: sig, in: directory,
                                                     installed: installed, version: release.version)
            try Task.checkCancellation()
            return prepared
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private func download(_ url: URL, to file: URL) async throws {
        let (temp, response) = try await session.download(from: url)
        try accept(response)
        try FileManager.default.moveItem(at: temp, to: file)
    }

    private func accept(_ response: URLResponse) throws {
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return
        case 403, 429: throw UpdateIssue("GitHub 暂时限制了请求。请稍后再试。")
        default: throw UpdateIssue("无法从 GitHub 获取发布文件。请稍后再试。")
        }
    }
}

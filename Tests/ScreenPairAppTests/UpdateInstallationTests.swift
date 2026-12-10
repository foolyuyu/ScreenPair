import XCTest
@testable import ScreenPair

/// Supply an earlier signed app and a signed release ZIP to exercise the real macOS verifier.
final class UpdateInstallationTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let installed: URL
        let archive: URL
        let signature: URL
        let version: ReleaseVersion

        init() throws {
            let env = ProcessInfo.processInfo.environment
            guard let app = env["SCREENPAIR_TEST_UPDATE_HOST"], let zip = env["SCREENPAIR_TEST_UPDATE_ZIP"] else {
                throw XCTSkip("Supply signed release fixtures for installation tests")
            }
            archive = URL(fileURLWithPath: zip)
            signature = URL(fileURLWithPath: zip + ".sig")
            let parts = archive.lastPathComponent.components(separatedBy: "-")
            version = try XCTUnwrap(parts.count == 3 ? ReleaseVersion(parts[1]) : nil)
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            installed = root.appendingPathComponent("ScreenPair.app")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: app), to: installed)
        }

        func prepare(archive other: URL? = nil, signature sig: URL? = nil) throws -> PreparedUpdate {
            try PreparedUpdate.verify(archive: other ?? archive, signature: sig ?? signature,
                                      in: PreparedUpdate.makeDirectory(beside: installed), installed: installed, version: version)
        }

        func clean() { try? FileManager.default.removeItem(at: root) }
    }

    func testExchangesOnSameVolumeAndRestoresOldAppIfRelaunchCannotStart() throws {
        let f = try Fixture()
        defer { f.clean() }
        let before = try PreparedUpdate.version(at: f.installed)
        let update = try f.prepare()
        var exchanged = false
        XCTAssertThrowsError(try update.install { backup, installed in
            XCTAssertEqual(try PreparedUpdate.version(at: backup), before)
            XCTAssertEqual(try PreparedUpdate.version(at: installed), f.version)
            exchanged = true
            throw CocoaError(.executableLoad)
        })
        XCTAssertTrue(exchanged)
        XCTAssertEqual(try PreparedUpdate.version(at: f.installed), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: update.directory.path))
    }

    func testRejectsAlteredZipAndNewerMetadataForAnOlderApp() throws {
        let f = try Fixture()
        defer { f.clean() }
        let old = try PreparedUpdate.version(at: f.installed)
        var zip = try Data(contentsOf: f.archive)
        zip[0] ^= 1
        let corrupt = f.root.appendingPathComponent("altered.zip")
        try zip.write(to: corrupt)
        XCTAssertThrowsError(try f.prepare(archive: corrupt))
        let wrong = try XCTUnwrap(ReleaseVersion("9999.0.0"))
        XCTAssertThrowsError(try PreparedUpdate.verify(archive: f.archive, signature: f.signature,
            in: PreparedUpdate.makeDirectory(beside: f.installed), installed: f.installed, version: wrong))
        XCTAssertEqual(try PreparedUpdate.version(at: f.installed), old)
    }

    func testRejectsDifferentAppSignatureInsideAnAuthenticArchive() throws {
        let f = try Fixture()
        defer { f.clean() }
        guard let zip = ProcessInfo.processInfo.environment["SCREENPAIR_TEST_UPDATE_OTHER_SIGNER"] else {
            throw XCTSkip("Supply an authentic archive containing a differently signed app")
        }
        let before = try PreparedUpdate.version(at: f.installed)
        XCTAssertThrowsError(try f.prepare(archive: URL(fileURLWithPath: zip), signature: URL(fileURLWithPath: zip + ".sig"))) { error in
            XCTAssertTrue(error.localizedDescription.contains("应用签名"), error.localizedDescription)
        }
        XCTAssertEqual(try PreparedUpdate.version(at: f.installed), before)
    }
}

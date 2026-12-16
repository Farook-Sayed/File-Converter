import XCTest
import PDFKit
@testable import ConverterCore

/// Failures found by a second review: deleting what is not ours, reaching outside the chosen file, crashing, losing
/// pages or work, and offering something other than what is done.
final class SafetyTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func write(_ text: String, _ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: The font environment

    func testAFontEnvironmentThatWasAlreadyThereIsNeverDeleted() async throws {
        let theirs = dir.appendingPathComponent("theirs")
        let sentinel = try write("keep me", "theirs/bin/python")
        try ToolFeature.claimFontEnvironment(theirs)
        XCTAssertFalse(ToolFeature.ownsFontEnvironment(theirs), "a folder with files in it is not claimed")

        // Even a plan that says to delete it must not.
        _ = try await ToolInstaller.uninstall(ToolFeature.all[0], tools: ToolLocator(), plan: RemovalPlan(fontEnvironment: true),
                                             fontEnvironment: theirs) { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))
    }

    func testAFontEnvironmentTheAppCreatedIsRemoved() async throws {
        let ours = dir.appendingPathComponent("ours")
        try ToolFeature.claimFontEnvironment(ours)
        XCTAssertTrue(ToolFeature.ownsFontEnvironment(ours))
        _ = try await ToolInstaller.uninstall(ToolFeature.all[0], tools: ToolLocator(), plan: RemovalPlan(fontEnvironment: true),
                                             fontEnvironment: ours) { _ in }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ours.path))
    }

    func testTheConfirmationSaysWhatIsLeftBehind() throws {
        let fonts = try XCTUnwrap(ToolFeature.all.first { $0.id == "fonts" })
        let plan = ToolInstaller.removalPlan(for: fonts, brewFormulae: ["python@3.12"], brewCasks: [], downloadedModels: [],
                                             fontEnvironmentExists: true, typeScriptInstalled: false)
        XCTAssertFalse(plan.fontEnvironment)
        XCTAssertEqual(plan.unownedFontEnvironment, "~/.venvs/converter")
        XCTAssertTrue(plan.confirmation.contains("Not removed: ~/.venvs/converter"))
    }

    // MARK: Pandoc reads only what was chosen

    func testADocumentCannotPullOtherFilesIntoTheResult() async throws {
        try XCTSkipIf(ToolLocator().locate(["pandoc"]) == nil, "Pandoc is not installed")
        let outside = dir.appendingPathComponent("outside/secret.html")
        _ = try write("x", "outside/secret.html")
        let page = try write("<html><body><p>hello</p><iframe src=\"\(outside.path)\"></iframe>"
                             + "<img src=\"\(outside.path)\"></body></html>", "in/page.html")
        let detected = try FileDetector().detect(url: page)
        let route = try XCTUnwrap(FormatCatalog.targets(for: detected).first { $0.id == "docx" && $0.engine == .pandoc })
        let result = try await Converter().convert(
            ConversionRequest(input: detected, route: route, outputDirectory: dir.appendingPathComponent("out")))
        XCTAssertTrue(result.log.contains { $0.hasPrefix("pandoc --sandbox ") })
        XCTAssertTrue(result.notes.contains(Converter.linkedContentNote), "the user is told something was left out")
    }

    // MARK: Sizes

    func testAHugeTypedSizeIsRefusedRatherThanCrashing() {
        XCTAssertNil(FileSize.parse("10000000000 GB"))
        XCTAssertNil(FileSize.parse(String(repeating: "9", count: 400)))
        XCTAssertNil(FileSize.parse("9223372036854775807 b"), "one past what an Int holds once it is a Double")
        XCTAssertEqual(FileSize.parse("9000000000 GB"), 9_000_000_000_000_000_000)
        XCTAssertEqual(FileSize.parse("1.5 MB"), 1_500_000)
    }

    // MARK: Merging

    private final class MissingPage: PDFDocument {
        override var pageCount: Int { 3 }
        override func page(at index: Int) -> PDFPage? { index == 1 ? nil : PDFPage() }
    }

    func testAPageThatCannotBeReadStopsTheMerge() {
        XCTAssertThrowsError(try PDFMerger.appendPages(of: MissingPage(), named: "damaged.pdf", to: PDFDocument())) {
            XCTAssertTrue($0.localizedDescription.contains("Page 2 of damaged.pdf"))
        }
    }

    func testAMergeIsSavedNextToItsFirstFile() {
        let copy = URL(fileURLWithPath: "/tmp/unlocked/a.pdf")
        let original = URL(fileURLWithPath: "/Users/x/private/a.pdf")
        let audio = URL(fileURLWithPath: "/Users/x/recordings/b.m4a")
        let originals = [copy: original, audio: audio]
        XCTAssertEqual(MergePlanner.outputFolder(startingWith: audio, originals: originals, chosen: nil).path, "/Users/x/recordings")
        XCTAssertEqual(MergePlanner.outputFolder(startingWith: copy, originals: originals, chosen: nil).path, "/Users/x/private")
        XCTAssertEqual(MergePlanner.outputFolder(startingWith: audio, originals: originals,
                                                 chosen: URL(fileURLWithPath: "/Users/x/out")).path, "/Users/x/out")
    }

    // MARK: Waiting files

    func testAWaitingFileThatCanNoLongerStartSaysWhy() throws {
        let file = try FileDetector().detect(url: try write("a,b\n1,2\n", "t.csv"))
        let route = try XCTUnwrap(FormatCatalog.targets(for: file).first)
        let problem = { (target: Route?) in
            Preflight.dispatchProblem(for: file, target: target, outputFolder: self.dir, tools: ToolLocator(), fontPython: nil)
        }
        XCTAssertTrue(problem(nil)?.contains("no longer available") == true)
        try FileManager.default.removeItem(at: file.url)
        XCTAssertTrue(problem(route)?.contains("no longer where") == true)
    }

    // MARK: Routes, labels and names

    func testATypedFormatUsesOnlyInstalledTools() throws {
        let wav = DetectedFile(url: dir.appendingPathComponent("a.wav"), category: .audio, formatID: "wav",
                               mimeType: "audio/wav", method: .magicBytes, extensionMismatch: false)
        XCTAssertEqual(try FormatCatalog.route(for: wav, named: ".M4A", available: { $0 == .builtin }).engine, .builtin)
        XCTAssertThrowsError(try FormatCatalog.route(for: wav, named: "mp3", available: { $0 == .builtin })) {
            XCTAssertTrue($0.localizedDescription.contains("needs an optional tool"))
        }
        XCTAssertThrowsError(try FormatCatalog.route(for: wav, named: "docx", available: { _ in true }))
    }

    func testVideoSoundGoesStraightToEveryAudioFormat() throws {
        let video = DetectedFile(url: dir.appendingPathComponent("a.mov"), category: .video, formatID: "mov",
                                 mimeType: "video/quicktime", method: .magicBytes, extensionMismatch: false)
        let routes = FormatCatalog.targets(for: video)
        for id in Converter.audioOnlyTargets {
            XCTAssertEqual(routes.first { $0.id == id }?.steps.count, 1, id)
        }
    }

    func testOggOutputIsNamedForTheCodecItUses() throws {
        let wav = DetectedFile(url: dir.appendingPathComponent("a.wav"), category: .audio, formatID: "wav",
                               mimeType: "audio/wav", method: .magicBytes, extensionMismatch: false)
        XCTAssertEqual(FormatCatalog.targets(for: wav).first { $0.id == "ogg" }?.label, "Ogg Opus audio")
        XCTAssertEqual(FormatCatalog.displayName(ofFormat: "ogg"), "Ogg audio")
    }

    func testARepeatJavaNameStaysALegalClassName() throws {
        _ = try write("", "Hello.java")
        let first = JavaNames.reserve("Hello", in: dir)
        let second = JavaNames.reserve("Hello", in: dir)
        defer { JavaNames.release(first, in: dir); JavaNames.release(second, in: dir) }
        XCTAssertEqual(first, "Hello2")
        XCTAssertEqual(second, "Hello3", "a name held by a running conversion is not given out twice")
    }

    // MARK: Passwords

    func testASaveThatFailsIsNotReportedAsAWrongPassword() throws {
        let url = dir.appendingPathComponent("locked.pdf")
        let document = PDFDocument()
        document.insert(PDFPage(), at: 0)
        XCTAssertTrue(document.write(to: url, withOptions: [.userPasswordOption: "open-me", .ownerPasswordOption: "owner"]))
        let full = try write("not a folder", "full")
        for result in [PDFUnlocker.open(url, password: "open-me", workDirectory: full),
                       PDFUnlocker.open(url, trying: ["open-me"], workDirectory: full)] {
            guard case .failed(let message) = result else { return XCTFail("expected a save error, got \(String(describing: result))") }
            XCTAssertTrue(message.contains("locked.pdf"))
        }
        XCTAssertNil(PDFUnlocker.open(url, password: "wrong", workDirectory: full))
    }

    // MARK: Links

    func testAnUnchangedCopyOfALinkedPictureIsARealFile() async throws {
        let real = dir.appendingPathComponent("real.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(real as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let link = dir.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real.png")

        let detected = try FileDetector().detect(url: link)
        let route = try XCTUnwrap(FormatCatalog.targets(for: detected).first { $0.id == "png" })
        let result = try await Converter().convert(
            ConversionRequest(input: detected, route: route, outputDirectory: dir.appendingPathComponent("out")))
        XCTAssertEqual(try result.outputURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink, false)
        XCTAssertEqual(try Data(contentsOf: result.outputURL), try Data(contentsOf: real))
    }

    // MARK: Running programs

    private static func shell(_ script: String, onOutput: (@Sendable (String) -> Void)? = nil,
                       timeout: TimeInterval = 60) async throws -> ProcessOutput {
        try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                    timeout: timeout, onOutput: onOutput)
    }

    func testAProgramThatIgnoresTheRequestToStopIsStillStopped() async throws {
        let started = Date()
        let task = Task { try await SafetyTests.shell("trap '' TERM; exec /bin/sleep 60") }
        try await Task.sleep(nanoseconds: 500_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("a cancelled run does not succeed")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
    }

    func testQuittingStopsProgramsAtOnce() async throws {
        let started = Date()
        let task = Task { try await SafetyTests.shell("trap '' TERM; exec /bin/sleep 60") }
        try await Task.sleep(nanoseconds: 500_000_000)
        ProcessRunner.terminateAll()
        _ = try? await task.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }

    /// Run with the thread sanitizer to look for the race between a wrapper being freed and everything being stopped.
    func testStoppingEverythingWhileProgramsFinishDoesNotCrash() async throws {
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<40 { group.addTask { _ = try? await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/true"), arguments: []) } }
            group.addTask { for _ in 0..<400 { ProcessRunner.terminateAll(); await Task.yield() } }
        }
    }

    func testALineSplitInTheMiddleOfACharacterArrivesWhole() async throws {
        let lines = Lines()
        // The four bytes of one emoji, written in two halves more than one poll apart.
        _ = try await Self.shell("printf 'a\\360\\237'; sleep 1; printf '\\230\\200b\\nlast'", onOutput: { lines.add($0) })
        XCTAssertEqual(lines.all, ["a\u{1F600}b", "last"])
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ line: String) { lock.lock(); defer { lock.unlock() }; stored.append(line) }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }
}

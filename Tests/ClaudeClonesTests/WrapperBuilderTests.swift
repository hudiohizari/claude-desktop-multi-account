import XCTest
@testable import ClaudeClonesCore

/// The wrapper's Info.plist and launch script encode three hard-won macOS
/// behaviours. These assertions exist so a future edit cannot quietly undo them.
final class WrapperBuilderTests: XCTestCase {
    private var sandbox: Sandbox!
    private var registrar: SpyRegistrar!
    private var builder: AppWrapperBuilder!
    private var clone: Clone!

    override func setUp() {
        super.setUp()
        sandbox = Sandbox("wrapper")
        registrar = SpyRegistrar()
        builder = AppWrapperBuilder(icons: NoIcons(), launchServices: registrar)
        clone = Clone(id: 2,
                      name: "Work",
                      profileDir: sandbox.layout.profile(id: 2),
                      appPath: sandbox.layout.app(named: "Work"))
    }

    override func tearDown() {
        builder = nil
        registrar = nil
        sandbox = nil
        clone = nil
        super.tearDown()
    }

    private func provision() throws -> (plist: String, script: String) {
        try builder.provision(clone)
        return (sandbox.read(clone.appPath + "/Contents/Info.plist"),
                sandbox.read(clone.appPath + "/Contents/MacOS/run"))
    }

    func testProvisionCreatesBundleAndProfile() throws {
        try builder.provision(clone)

        XCTAssertTrue(sandbox.exists(clone.appPath + "/Contents/Info.plist"))
        XCTAssertTrue(sandbox.exists(clone.appPath + "/Contents/MacOS/run"))
        XCTAssertTrue(sandbox.exists(clone.profileDir))
        XCTAssertEqual(registrar.registered, [clone.appPath])
    }

    func testScriptIsExecutable() throws {
        try builder.provision(clone)

        let attributes = try FileManager.default
            .attributesOfItem(atPath: clone.appPath + "/Contents/MacOS/run")
        XCTAssertEqual(attributes[.posixPermissions] as? NSNumber, 0o755)
    }

    func testPlistIsValidAndCarriesIdentity() throws {
        let (plist, _) = try provision()
        let data = Data(plist.utf8)
        let parsed = try PropertyListSerialization
            .propertyList(from: data, format: nil) as? [String: Any]

        XCTAssertEqual(parsed?["CFBundleIdentifier"] as? String, "com.local.claude.clone2")
        XCTAssertEqual(parsed?["CFBundleName"] as? String, "Claude Work")
        XCTAssertEqual(parsed?["CFBundleExecutable"] as? String, "run")
    }

    /// A bundle declaring LSEnvironment fails to launch at all on macOS 26
    /// (LSOpenURLs error -54), so the key must stay absent.
    func testPlistDeclaresNoLSEnvironment() throws {
        let (plist, _) = try provision()

        XCTAssertFalse(plist.contains("LSEnvironment"))
    }

    /// Without this the script based bundle launches as x86_64 and Claude runs under
    /// Rosetta, which renders a blank window.
    func testPlistForcesArm64() throws {
        let (plist, _) = try provision()
        let parsed = try PropertyListSerialization
            .propertyList(from: Data(plist.utf8), format: nil) as? [String: Any]

        XCTAssertEqual(parsed?["LSArchitecturePriority"] as? [String], ["arm64"])
    }

    func testScriptExportsTheProfileAndExecsClaude() throws {
        let (_, script) = try provision()

        XCTAssertTrue(script.hasPrefix("#!/bin/bash"))
        XCTAssertTrue(script.contains("export CFFIXED_USER_HOME=\"\(clone.profileDir)\""))
        XCTAssertTrue(script.contains("exec \(Paths.claudeBinary)"))
    }

    /// CFFIXED_USER_HOME redirects the keychain lookup as well, so the script must
    /// link the real login keychain into the profile or Claude stops at a "Keychain
    /// Not Found" prompt. This assertion guards that line.
    func testScriptLinksTheRealKeychain() throws {
        let (_, script) = try provision()

        XCTAssertTrue(script.contains("ln -s \"$HOME/Library/Keychains\" "
                                      + "\"$CFFIXED_USER_HOME/Library/Keychains\""))
    }

    /// A second process on one profile comes up signed out, so the script must focus
    /// the running instance instead of launching again.
    func testScriptFocusesAnAlreadyRunningInstance() throws {
        let (_, script) = try provision()

        XCTAssertTrue(script.contains("$CFFIXED_USER_HOME/.instance.pid"))
        XCTAssertTrue(script.contains("echo $$ > \"$pidfile\""),
                      "must record its own pid, which exec preserves")
        XCTAssertTrue(script.contains("set frontmost of"))
        XCTAssertTrue(script.contains("exit 0"))
    }

    func testGeneratedScriptIsValidBash() throws {
        try builder.provision(clone)

        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/bin/bash")
        check.arguments = ["-n", clone.appPath + "/Contents/MacOS/run"]
        try check.run()
        check.waitUntilExit()

        XCTAssertEqual(check.terminationStatus, 0, "bash -n rejected the generated script")
    }

    /// Build tools follow CFFIXED_USER_HOME, so the profile must link back to the real
    /// home for everything but Claude's own data, or each clone grows its own caches.
    func testScriptMirrorsTheRealHomeExceptClaudeData() throws {
        let (_, script) = try provision()
        let home = sandbox.root + "/home"
        let fm = FileManager.default
        for dir in [".gradle", "Library/Developer", "Library/Application Support/Claude",
                    "Library/Application Support/Google", "Library/Caches/com.anthropic.claudefordesktop",
                    "Library/Caches/org.swift.swiftpm", "Library/Logs/Claude", ".claude-instances"] {
            try fm.createDirectory(atPath: home + "/" + dir, withIntermediateDirectories: true)
        }
        // Strays a tool left in the profile while the clone was open.
        try fm.createDirectory(atPath: clone.profileDir + "/.newtool", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: clone.profileDir + "/Library/Developer", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: clone.profileDir + "/Downloads", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/Downloads", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: clone.profileDir + "/Downloads/sub", withIntermediateDirectories: true)
        fm.createFile(atPath: clone.profileDir + "/Downloads/sub/moved.pdf", contents: Data())
        fm.createFile(atPath: clone.profileDir + "/Downloads/clash.pdf", contents: Data("clone".utf8))
        fm.createFile(atPath: home + "/Downloads/clash.pdf", contents: Data("real".utf8))
        try fm.createDirectory(atPath: clone.profileDir + "/Documents", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/Documents", withIntermediateDirectories: true)
        fm.createFile(atPath: clone.profileDir + "/Documents/notes.txt", contents: Data())
        let setup = String(script[..<script.range(of: "pidfile=")!.lowerBound]) + "prepare_home\n"
        let run = Process()
        run.executableURL = URL(fileURLWithPath: "/bin/bash")
        run.arguments = ["-c", setup]
        run.environment = ["HOME": home, "PATH": "/usr/bin:/bin"]
        try run.run()
        run.waitUntilExit()
        XCTAssertEqual(run.terminationStatus, 0)

        func link(_ rel: String) -> String? {
            try? fm.destinationOfSymbolicLink(atPath: clone.profileDir + "/" + rel)
        }
        for rel in [".gradle", "Library/Developer", "Library/Application Support/Google",
                    "Library/Caches/org.swift.swiftpm"] {
            XCTAssertEqual(link(rel), home + "/" + rel, "\(rel) should link to the real home")
        }
        for rel in ["Library", "Library/Application Support/Claude",
                    "Library/Caches/com.anthropic.claudefordesktop", "Library/Logs/Claude",
                    ".claude-instances"] {
            XCTAssertNil(link(rel), "\(rel) must stay in the profile")
        }
        XCTAssertEqual(link(".newtool"), home + "/.newtool", "a stray the real home lacks moves there")
        XCTAssertTrue(fm.fileExists(atPath: home + "/.newtool"))
        XCTAssertEqual(link("Library/Developer"), home + "/Library/Developer", "an empty stray is replaced")
        XCTAssertEqual(link("Documents"), home + "/Documents", "a stray merges into the real folder")
        XCTAssertTrue(fm.fileExists(atPath: home + "/Documents/notes.txt"))
        XCTAssertTrue(fm.fileExists(atPath: home + "/Downloads/sub/moved.pdf"))
        XCTAssertNil(link("Downloads"), "a folder still holding a clash stays")
        XCTAssertEqual(sandbox.read(clone.profileDir + "/Downloads/clash.pdf"), "clone")
        XCTAssertEqual(sandbox.read(home + "/Downloads/clash.pdf"), "real", "never overwritten")
    }

    func testMoveRelocatesBundleAndUnregistersOldPath() throws {
        try builder.provision(clone)
        let destination = sandbox.layout.app(named: "Personal")

        try builder.move(clone, to: destination)

        XCTAssertTrue(sandbox.exists(destination))
        XCTAssertFalse(sandbox.exists(clone.appPath))
        XCTAssertEqual(registrar.unregistered, [clone.appPath])
    }

    func testRemoveKeepsProfileUnlessAsked() throws {
        try builder.provision(clone)

        builder.remove(clone, includingProfile: false)

        XCTAssertFalse(sandbox.exists(clone.appPath))
        XCTAssertTrue(sandbox.exists(clone.profileDir))
    }

    func testRemoveWithProfileDeletesBoth() throws {
        try builder.provision(clone)

        builder.remove(clone, includingProfile: true)

        XCTAssertFalse(sandbox.exists(clone.appPath))
        XCTAssertFalse(sandbox.exists(clone.profileDir))
    }
}

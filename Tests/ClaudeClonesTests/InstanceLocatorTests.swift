import XCTest
import AppKit
@testable import ClaudeClonesCore

final class InstanceLocatorTests: XCTestCase {
    private var sandbox: Sandbox!
    private var locator: PidFileInstanceLocator!

    override func setUp() {
        super.setUp()
        sandbox = Sandbox("locator")
        locator = PidFileInstanceLocator()
    }

    override func tearDown() {
        sandbox = nil
        locator = nil
        super.tearDown()
    }

    func testRunningPIDReturnsNilWhenPidFileMissing() {
        let clone = Clone(id: 1, name: "Test",
                          profileDir: sandbox.layout.profile(id: 1),
                          appPath: sandbox.layout.app(named: "Test"))
        XCTAssertNil(locator.runningPID(for: clone))
    }

    func testRunningPIDReturnsNilForNegativeOrZeroPID() {
        let clone = Clone(id: 1, name: "Test",
                          profileDir: sandbox.layout.profile(id: 1),
                          appPath: sandbox.layout.app(named: "Test"))
        sandbox.makeProfileDir(id: 1)

        FileManager.default.createFile(atPath: clone.pidFile, contents: Data("-1\n".utf8))
        XCTAssertNil(locator.runningPID(for: clone))

        FileManager.default.createFile(atPath: clone.pidFile, contents: Data("0\n".utf8))
        XCTAssertNil(locator.runningPID(for: clone))

        FileManager.default.createFile(atPath: clone.pidFile, contents: Data("invalid\n".utf8))
        XCTAssertNil(locator.runningPID(for: clone))
    }

    func testDefaultProfilePIDFiltersOutNonPositivePIDs() {
        let result = locator.defaultProfilePID(excluding: [])
        if let pid = result {
            XCTAssertGreaterThan(pid, 0)
        }
    }
}

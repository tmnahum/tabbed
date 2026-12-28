import XCTest
@testable import Tabbed
import ApplicationServices

final class ProcessExitTests: XCTestCase {
    private func spawnProcess() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        return process
    }

    private func makeWindow(id: CGWindowID, pid: pid_t) -> WindowInfo {
        WindowInfo(
            id: id,
            element: AXUIElementCreateApplication(pid),
            ownerPID: pid,
            bundleID: "com.example.test",
            title: "Window \(id)",
            appName: "Test"
        )
    }

    func testReportsExitOfObservedProcess() throws {
        let process = try spawnProcess()
        let observer = WindowObserver()
        let exited = expectation(description: "exit reported")
        observer.onProcessExited = { pid in
            XCTAssertEqual(pid, process.processIdentifier)
            exited.fulfill()
        }
        observer.observe(window: makeWindow(id: 9001, pid: process.processIdentifier))

        process.terminate()

        wait(for: [exited], timeout: 5)
        observer.stopAll()
    }

    func testReportsProcessThatExitedBeforeObservation() throws {
        let process = try spawnProcess()
        process.terminate()
        process.waitUntilExit()
        let observer = WindowObserver()
        let exited = expectation(description: "exit reported")
        observer.onProcessExited = { _ in exited.fulfill() }

        observer.observe(window: makeWindow(id: 9002, pid: process.processIdentifier))

        wait(for: [exited], timeout: 5)
        observer.stopAll()
    }

    func testDoesNotReportExitAfterStopAll() throws {
        let process = try spawnProcess()
        let observer = WindowObserver()
        let exited = expectation(description: "no exit reported")
        exited.isInverted = true
        observer.onProcessExited = { _ in exited.fulfill() }
        observer.observe(window: makeWindow(id: 9003, pid: process.processIdentifier))
        observer.stopAll()

        process.terminate()

        wait(for: [exited], timeout: 0.5)
    }

    func testExitedProcessLosesOnlyItsOwnTabs() throws {
        let app = AppDelegate()
        let deadPID: pid_t = 999_998
        let dead = makeWindow(id: 9004, pid: deadPID)
        let other = makeWindow(id: 9005, pid: 999_999)
        let group = try XCTUnwrap(app.groupManager.createGroup(with: [dead, other], frame: .zero))

        app.removeWindows(ownedByExitedProcess: deadPID)
        app.removeWindows(ownedByExitedProcess: deadPID)

        XCTAssertFalse(group.contains(windowID: dead.id))
        XCTAssertTrue(group.contains(windowID: other.id))
    }
}

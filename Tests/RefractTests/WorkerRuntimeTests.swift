import XCTest
@testable import Refract

final class WorkerRuntimeTests: XCTestCase {
    @MainActor func testSelectsVerifiedStableBundleEntriesAndPersistsTheChoice() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let rollback = root.appendingPathComponent("runtime-0.40.1/bin/python3.12")
        try files.createDirectory(at: rollback.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try Data().write(to: rollback)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rollback.path)
        try "mlx-gen==0.40.1\n".write(to: root.appendingPathComponent("runtime-0.40.1-versions.txt"),
                                       atomically: true, encoding: .utf8)
        let manifest = root.appendingPathComponent("runtime-versions.txt")
        try "mlx-gen==0.40.2\n".write(to: manifest, atomically: true, encoding: .utf8)

        let defaults = isolatedDefaults()
        let catalog = ModelStore(directory: root)
        let worker = WorkerClient(resources: root)
        let studio = StudioStore(models: catalog, worker: worker, directory: nil, defaults: defaults)
        XCTAssertEqual(studio.runtimes.map(\.id), [WorkerRuntime.bundledID, "0.40.1"])
        studio.selectRuntime("0.40.1")
        XCTAssertEqual(worker.runtime?.directory, "runtime-0.40.1")

        let nextWorker = WorkerClient(resources: root)
        let reopened = StudioStore(models: catalog, worker: nextWorker, directory: nil, defaults: defaults)
        XCTAssertEqual(reopened.runtimeID, "0.40.1")
        reopened.selectRuntime("0.40.3b1")
        XCTAssertEqual(nextWorker.runtime?.id, "0.40.1")

        try "mlx-gen==0.40.3b1\n".write(to: manifest, atomically: true, encoding: .utf8)
        XCTAssertTrue(WorkerRuntime.available(in: root).isEmpty)
    }
}

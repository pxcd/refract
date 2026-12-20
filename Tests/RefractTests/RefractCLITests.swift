import XCTest

final class RefractCLITests: XCTestCase {
    func testModelsReturnsJSONFromIsolatedCatalog() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try runCLI(["models", "--catalog-dir", directory.path])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: result.output), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testMissingEnhancementInputsFailBeforeOpeningCatalog() throws {
        let result = try runCLI(["enhance", "--model", "unused", "--output", "."])
        XCTAssertEqual(result.status, 2)
        XCTAssertTrue(result.output.isEmpty)
        XCTAssertTrue(result.error.contains("Pass at least one image or folder."))
    }

    private func runCLI(_ arguments: [String]) throws -> (status: Int32, output: Data, error: String) {
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Refract")
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = ["--cli"] + arguments
        process.standardOutput = output
        process.standardError = error
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        guard finished.wait(timeout: .now() + .seconds(10)) == .success else {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: "Refract CLI timed out."])
        }
        return (process.terminationStatus, output.fileHandleForReading.readDataToEndOfFile(),
                String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
}

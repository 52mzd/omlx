// The alias row edits profile files, so a rename that half-succeeds leaves two
// profiles for one alias or a profile the server cannot read. These cases pin
// the validation and the rollback; the ranking cases pin which model the picker
// suggests.

import XCTest
@testable import oMLX

@MainActor
final class SteeringScreenVMTests: XCTestCase {

    private func makeProfileDirectory(_ names: [String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "omlx-steering-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        for name in names {
            let body = """
            {
              "alias" : "\(name)",
              "base_model" : "tiny"
            }
            """
            try body.write(to: dir.appending(path: "\(name).json"), atomically: true, encoding: .utf8)
        }
        return dir
    }

    func testRenameWritesTheNewProfileAndDropsTheOldOne() throws {
        let dir = try makeProfileDirectory(["tiny-ecg"])

        try SteeringScreenVM.renameProfile(in: dir, from: "tiny-ecg", to: "tiny-ecg-v2")

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(files, ["tiny-ecg-v2.json"])
        let data = try Data(contentsOf: dir.appending(path: "tiny-ecg-v2.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["alias"] as? String, "tiny-ecg-v2")
        XCTAssertEqual(object["base_model"] as? String, "tiny")
    }

    func testRenameRefusesAnExistingTarget() throws {
        let dir = try makeProfileDirectory(["one", "two"])

        XCTAssertThrowsError(try SteeringScreenVM.renameProfile(in: dir, from: "one", to: "two")) {
            XCTAssertEqual($0 as? SteeringScreenVM.AliasError, .exists)
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(files, ["one.json", "two.json"])
    }

    func testRenameRefusesNamesTheMiddlewareCouldNotRoute() throws {
        let dir = try makeProfileDirectory(["one"])

        for name in ["", ".hidden", "two/three", "two:three", " leading", "trailing "] {
            XCTAssertThrowsError(try SteeringScreenVM.renameProfile(in: dir, from: "one", to: name), name) {
                XCTAssertEqual($0 as? SteeringScreenVM.AliasError, .invalid, name)
            }
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files, ["one.json"])
    }

    func testRenameRefusesAMissingSource() throws {
        let dir = try makeProfileDirectory(["one"])

        XCTAssertThrowsError(try SteeringScreenVM.renameProfile(in: dir, from: "gone", to: "two")) {
            XCTAssertEqual($0 as? SteeringScreenVM.AliasError, .notFound)
        }
    }

    func testRenameRefusesASourceThatIsNotAJSONObject() throws {
        let dir = try makeProfileDirectory([])
        try "[]".write(to: dir.appending(path: "one.json"), atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try SteeringScreenVM.renameProfile(in: dir, from: "one", to: "two")) {
            XCTAssertEqual($0 as? SteeringScreenVM.AliasError, .corrupt)
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files, ["one.json"])
    }

    func testRenameRollsBackTheTargetWhenTheSourceCannotBeRemoved() throws {
        let dir = try makeProfileDirectory(["one"])
        let source = dir.appending(path: "one.json")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: source.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: source.path)
        }

        XCTAssertThrowsError(try SteeringScreenVM.renameProfile(in: dir, from: "one", to: "two"))

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(files, ["one.json"])
    }

    func testRankFavoursAnOriginalDeepSeekCheckpoint() {
        XCTAssertEqual(SteeringScreenVM.rank("DeepSeek-V4.1-Flash"), 0)
        XCTAssertEqual(SteeringScreenVM.rank("DeepSeek-V4.1-Flash-abliterated"), 1)
        XCTAssertEqual(SteeringScreenVM.rank("Qwen3-27B"), 2)
    }

    func testBaseModelOptionsDropAliasesAndSortByRank() {
        let models = ["Qwen3-27B", "DeepSeek-V4.1-abliterated", "tiny-ecg", "DeepSeek-V4.1-Flash"]

        let options = SteeringScreenVM.baseModelOptions(models: models, aliases: ["tiny-ecg"])

        XCTAssertEqual(
            options,
            ["DeepSeek-V4.1-Flash", "DeepSeek-V4.1-abliterated", "Qwen3-27B"]
        )
    }

    func testBaseModelChoicesKeepASavedTargetTheServerNoLongerLists() {
        XCTAssertEqual(
            SteeringScreenVM.baseModelChoices(
                options: ["DeepSeek-V4.1-Flash"], saved: "retired-checkpoint"
            ),
            ["retired-checkpoint", "DeepSeek-V4.1-Flash"]
        )
        XCTAssertEqual(
            SteeringScreenVM.baseModelChoices(
                options: ["DeepSeek-V4.1-Flash"], saved: "DeepSeek-V4.1-Flash"
            ),
            ["DeepSeek-V4.1-Flash"]
        )
        XCTAssertEqual(
            SteeringScreenVM.baseModelChoices(options: [], saved: nil),
            []
        )
    }

    func testEffectiveBaseModelComesFromTheServerPayload() throws {
        let body = #"{"aliases": {"tiny-ecg": {"base_model": "from-profile"}}}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let status = try decoder.decode(SteeringStatusDTO.self, from: Data(body.utf8))

        XCTAssertEqual(
            SteeringScreenVM.effectiveBaseModel(status: status, alias: "tiny-ecg"),
            "from-profile"
        )
        XCTAssertNil(SteeringScreenVM.effectiveBaseModel(status: status, alias: "missing"))
        XCTAssertNil(SteeringScreenVM.effectiveBaseModel(status: nil, alias: "tiny-ecg"))
        XCTAssertNil(SteeringScreenVM.effectiveBaseModel(status: status, alias: nil))
    }
}

/// A Canvas with an empty body compiles and renders nothing, which once blanked
/// the trace for four rounds while every other check stayed green. Reading the
/// source is the cheapest way to keep that from coming back.
final class SteeringECGSourceTests: XCTestCase {

    func testTheCanvasBodyStillCallsDraw() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // oMLXTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // omlx-mac
            .appending(path: "Sources/AppView/Screens/SteeringScreen.swift")
        let exists = FileManager.default.fileExists(atPath: source.path)
        XCTAssertTrue(exists, "cannot read \(source.path)")
        let text = try String(contentsOf: source, encoding: .utf8)

        guard let start = text.range(of: "Canvas { context, size in") else {
            XCTFail("the ECG Canvas is gone")
            return
        }
        let body = String(text[start.upperBound...].prefix(400))
        XCTAssertTrue(
            body.contains("draw("),
            "the Canvas body must call draw; an empty closure compiles and renders nothing"
        )
    }
}

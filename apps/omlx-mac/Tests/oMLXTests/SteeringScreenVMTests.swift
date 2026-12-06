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

/// A trace that draws the same complex every beat reads as a loop, and one that
/// snaps to a new complex every couple of seconds is the bug this replaced.
/// These cases pin both: neighbouring beats differ, and the shape moves there
/// gradually instead of jumping.
final class SteeringECGWaveformTests: XCTestCase {

    private let strength = 0.9
    private let tokenLoad = 0.6
    /// Samples per complex. Fine enough to land on the R peak (width ~0.007).
    private let resolution = 400

    private func complex(beatPhase: Double) -> [Double] {
        (0..<resolution).map { step in
            SteeringECGShape.sample(
                phase: Double(step) / Double(resolution),
                strength: strength,
                beatPhase: beatPhase,
                tokenLoad: tokenLoad
            )
        }
    }

    /// Beat `index` of a trace running at the fixed 1.2 s period.
    private func beat(_ index: Int) -> [Double] {
        complex(beatPhase: Double(index) * 2 * .pi)
    }

    private func difference(_ a: [Double], _ b: [Double]) -> Double {
        zip(a, b).map { abs($0 - $1) }.max() ?? 0
    }

    func testConsecutiveBeatsDoNotRepeatTheSameComplex() {
        let beats = (0..<6).map(beat)

        for first in beats.indices {
            for second in beats.indices where second > first {
                XCTAssertGreaterThan(
                    difference(beats[first], beats[second]), 0.05,
                    "beats \(first) and \(second) draw the same complex"
                )
            }
        }
    }

    /// The whole-curve difference above is dominated by the R spike's position,
    /// so a beat that only slid sideways would still pass it. These are shape
    /// measurements: they stay flat when a complex merely moves.
    func testConsecutiveBeatsVaryInShapeNotJustPosition() {
        let beats = (0..<6).map(beat)
        let rHeights = beats.compactMap { $0.max() }
        // The T wave lives around phase 0.52; this window covers it and nothing
        // else that moves with the R spike.
        let tWindow = 180..<260
        let tHeights = beats.map { $0[tWindow].max() ?? 0 }

        let rSpread = (rHeights.max() ?? 0) - (rHeights.min() ?? 0)
        let tSpread = (tHeights.max() ?? 0) - (tHeights.min() ?? 0)

        XCTAssertGreaterThan(rSpread, 0.03, "the R peak never changes height")
        XCTAssertGreaterThan(tSpread, 0.02, "the T wave never changes height")
    }

    func testTheComplexMovesContinuouslyBetweenBeats() {
        // Six beats in hundredths of a radian: a shape that snapped on a poll
        // would show up as a large gap here, while the real drift is a fraction
        // of a percent.
        let step = 0.01
        var previous = complex(beatPhase: 0)
        var largest = 0.0
        for index in 1...3_769 {
            let next = complex(beatPhase: Double(index) * step)
            largest = max(largest, difference(previous, next))
            previous = next
        }

        XCTAssertLessThan(largest, 0.05, "the complex snapped to a new shape between beats")
    }

    func testTheTraceDoesNotJumpWithinOneBeat() {
        let beatPhase = 2 * Double.pi * 3
        let step = 0.0005
        var previous = SteeringECGShape.sample(
            phase: 0, strength: strength, beatPhase: beatPhase, tokenLoad: tokenLoad
        )
        var largest = 0.0
        for index in 1...2_000 {
            let next = SteeringECGShape.sample(
                phase: Double(index) * step,
                strength: strength,
                beatPhase: beatPhase,
                tokenLoad: tokenLoad
            )
            largest = max(largest, abs(next - previous))
            previous = next
        }

        XCTAssertLessThan(largest, 0.1, "the trace jumps between neighbouring samples")
    }
}

/// The intensity drives the amplitude of the whole trace, and it is the one
/// piece that has to stay continuous frame to frame. Without these, a value
/// that stepped on the poll or sat on a fixed floor would pass every other
/// test in this file.
final class SteeringECGIntensityTests: XCTestCase {

    /// One second of 60 fps frames starting at `start`.
    private func frames(
        target: Double,
        from: Double = 1.0,
        changedAt: TimeInterval = 0,
        lastForwardAt: TimeInterval,
        start: TimeInterval,
        count: Int = 60
    ) -> [Double] {
        (0..<count).map { index in
            SteeringECGShape.intensity(
                target: target,
                from: from,
                changedAt: changedAt,
                at: start + Double(index) / 60,
                lastForwardAt: lastForwardAt
            )
        }
    }

    private func largestStep(_ values: [Double]) -> Double {
        zip(values, values.dropFirst()).map { abs($0 - $1) }.max() ?? 0
    }

    func testTheSteadyStateMovesContinuously() {
        // The window has to be live: with lastForwardAt far in the past the value
        // sits on the floor, the step is zero, and the assertion passes for any
        // implementation, including one that never decays.
        let values = frames(
            target: 1.0, lastForwardAt: 300, start: 300, count: 240
        )
        XCTAssertLessThan(largestStep(values), 0.01, "the trace stepped between frames")
        XCTAssertGreaterThan(values.max() ?? 0, 0.9, "the window was not live")
    }

    func testADecayMovesContinuously() {
        // Right after the two-second grace period, where the slope is steepest.
        // Four seconds: a two-second window can fall entirely inside one poll
        // bucket and hide a stepping clock.
        let values = frames(target: 1.0, lastForwardAt: 100, start: 102, count: 240)
        XCTAssertLessThan(largestStep(values), 0.01, "the decay stepped between frames")
    }

    func testALevelChangeEasesInsteadOfSnapping() {
        // The first frame after the change must still sit at the old level.
        let first = SteeringECGShape.intensity(
            target: 1.0, from: 0.35, changedAt: 100, at: 100, lastForwardAt: 100
        )
        XCTAssertEqual(first, 0.35, accuracy: 0.02, "the level snapped on the first frame")

        let values = (0..<240).map { index in
            SteeringECGShape.intensity(
                target: 1.0, from: 0.35, changedAt: 100,
                at: 100 + Double(index) / 60, lastForwardAt: 100
            )
        }
        XCTAssertLessThan(largestStep(values), 0.01, "the level change stepped")
    }

    func testEveryLevelSettlesBelowThirtyPercentAfterTenSeconds() {
        for target in [0.35, 0.5, 0.82, 1.0] {
            var worst = 0.0
            // Scan the stop phase: the wander makes some instants louder.
            for index in 0..<400 {
                let stop = 1.0 + Double(index) * 0.04
                let before = SteeringECGShape.intensity(
                    target: target, from: target, changedAt: 0,
                    at: stop, lastForwardAt: stop
                )
                let after = SteeringECGShape.intensity(
                    target: target, from: target, changedAt: 0,
                    at: stop + 10, lastForwardAt: stop
                )
                worst = max(worst, after / before)
            }
            XCTAssertLessThan(
                worst, 0.30,
                "level \(target) only fell to \(worst * 100)% after ten idle seconds"
            )
        }
    }

    func testTheLevelKeepsItsOwnScaleWhenIdle() {
        // A quiet filter must not be held at the same absolute floor as a busy
        // one; that was what kept a 0.35 level at 78% of itself.
        let busy = SteeringECGShape.intensity(
            target: 1.0, from: 1.0, changedAt: 0, at: 200, lastForwardAt: 100
        )
        let quiet = SteeringECGShape.intensity(
            target: 0.35, from: 0.35, changedAt: 0, at: 200, lastForwardAt: 100
        )
        XCTAssertLessThan(quiet, busy, "the floor ignored the level")
        XCTAssertLessThan(quiet, 0.35 * 0.35, "the quiet level was held too high")
    }
}

import XCTest

/// A seeded generator (SplitMix64), so a failing case can be run again from the seed in the failure message.
struct PropertyRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &self)
    }

    mutating func double(_ range: ClosedRange<Double>) -> Double {
        Double.random(in: range, using: &self)
    }

    mutating func bool() -> Bool {
        Bool.random(using: &self)
    }

    mutating func element<Element>(of values: [Element]) -> Element {
        values[int(0...(values.count - 1))]
    }

    mutating func bytes(count: Int) -> [UInt8] {
        (0..<count).map { _ in UInt8(truncatingIfNeeded: next()) }
    }

    /// A number as it can arrive from a damaged file: ordinary ones mixed with the values that break arithmetic.
    mutating func hostileDouble(ordinary: ClosedRange<Double>) -> Double {
        guard int(0...3) == 0 else { return double(ordinary) }
        return element(of: [
            .nan, .infinity, -.infinity, 0, -0.0, -1, .leastNonzeroMagnitude, 1e-12, 1e12, 1e300,
            .greatestFiniteMagnitude, -.greatestFiniteMagnitude
        ])
    }

    mutating func hostileInt(ordinary: ClosedRange<Int>) -> Int {
        guard int(0...3) == 0 else { return int(ordinary) }
        return element(of: [Int.min, Int.min + 1, -1, 0, 1, Int(Int32.max), Int(UInt32.max), Int.max - 1, Int.max])
    }
}

extension XCTestCase {
    /// Checks `property` against `runs` generated cases and stops at the first one that fails.
    ///
    /// The seeds are fixed, so a run is repeatable. The property returns nil when it holds and says what broke when
    /// it does not.
    func checkProperty(
        runs: Int = 2_000,
        seed: UInt64 = 0x5441_5054_494F_4E01,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ property: (inout PropertyRandom) throws -> String?
    ) rethrows {
        for run in 0..<runs {
            let caseSeed = seed &+ UInt64(run)
            var random = PropertyRandom(seed: caseSeed)
            if let failure = try property(&random) {
                XCTFail("Property failed on run \(run), seed \(caseSeed): \(failure)", file: file, line: line)
                return
            }
        }
    }
}

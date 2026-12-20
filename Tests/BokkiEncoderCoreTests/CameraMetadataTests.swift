import AVFoundation
import XCTest
@testable import BokkiEncoderCore

final class CameraMetadataTests: XCTestCase {
    func testCaptureFieldsRejectAmbiguityAndRespectCallerLimit() {
        XCTAssertNil(VideoEncoding.captureFields(#"{"lutApplied":"0","lut\u0041pplied":"1"}"#))
        XCTAssertNil(VideoEncoding.captureFields(#"{"lutApplied":0}"#))
        XCTAssertNil(VideoEncoding.captureFields(#"{"a":"b"}"#, maximumBytes: 8))
        XCTAssertEqual(VideoEncoding.captureFields(#"{"a":"1:2\"3"}"#)?["a"], "1:2\"3")
    }

    func testRenderedOriginalLosesOriginalRoleAndNativeFlag() async throws {
        let raw = AVMutableMetadataItem()
        raw.identifier = VideoEncoding.captureIdentifier
        raw.value = #"{"outputRole":"original","nativeOriginalPreserved":"1","lutRecipeVersion":"1","lutApplied":"1","city":"Rome"}"# as NSString
        raw.dataType = kCMMetadataBaseDataType_UTF8 as String
        let items = await VideoEncoding.renderedCameraMetadata([raw])
        let item = try XCTUnwrap(items.first)
        let text = try await item.load(.stringValue)
        XCTAssertEqual(VideoEncoding.captureFields(try XCTUnwrap(text)), ["city": "Rome"])
    }
}


extension CameraMetadataTests {
    private func item(_ id: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
        let result = AVMutableMetadataItem()
        result.identifier = id
        result.dataType = kCMMetadataBaseDataType_UTF8 as String
        result.value = value as NSString
        return result
    }

    func testConflictingCapturesCannotBecomeOneTrustedLook() async throws {
        let a = item(VideoEncoding.captureIdentifier, #"{"lutApplied":"0","outputRole":"original"}"#)
        let b = item(VideoEncoding.captureIdentifier, #"{"lutApplied":"1"}"#)
        let qr = item(VideoEncoding.lookIdentifier, "1")
        let lens = item(VideoEncoding.referenceIdentifier, #"{"appliedToPixels":true}"#)
        for input in [[a, qr, b, lens], [b, qr, a, lens]] {
            let output = await VideoEncoding.renderedCameraMetadata(input)
            XCTAssertEqual(output.map(\.identifier), [qr.identifier, lens.identifier])
        }
    }

    func testBakedLookAndUnknownCaptureFieldsSurviveRendering() async throws {
        let record = item(VideoEncoding.captureIdentifier,
                          #"{"lutApplied":"1","nativeOriginalPreserved":"1","outputRole":"processed","lutRecipeVersion":"1","future":"field"}"#)
        let output = await VideoEncoding.renderedCameraMetadata([record])
        let text = try await XCTUnwrap(output.first).load(.stringValue)
        let values = VideoEncoding.captureFields(try XCTUnwrap(text))
        XCTAssertEqual(values, ["lutApplied":"1", "outputRole":"processed", "lutRecipeVersion":"1", "future":"field"])
        let limited = await VideoEncoding.renderedCameraMetadata([record], maximumBytes: 10)
        XCTAssertTrue(limited.isEmpty)
    }
}

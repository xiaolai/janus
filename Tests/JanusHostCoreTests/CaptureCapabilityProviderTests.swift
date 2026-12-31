import Foundation
@testable import JanusCapabilityCapture
import JanusHostCore
import JanusPolicy
import JanusProtocol
import ScreenCaptureKit
import XCTest

final class CaptureCapabilityProviderTests: XCTestCase {
    func testMapCaptureErrorClassifiesUserDeclinedAndNonHangErrors() {
        let declined = NSError(domain: SCStreamErrorDomain, code: -3801)
        let mappedDeclined = CaptureCapabilityProvider.mapCaptureError(declined)
        XCTAssertEqual(mappedDeclined.error.code, .permissionRequired)
        XCTAssertEqual(mappedDeclined.error.service, "ScreenCapture")
        XCTAssertEqual(mappedDeclined.error.detailCode, "sck_user_declined")
        XCTAssertFalse(mappedDeclined.isHangFailure)

        // Stale cached window or ordinary SCK error must NEVER trip the circuit breaker as a hang.
        let staleWindow = NSError(domain: SCStreamErrorDomain, code: -3805)
        let mappedStale = CaptureCapabilityProvider.mapCaptureError(staleWindow)
        XCTAssertEqual(mappedStale.error.code, .targetUnavailable)
        XCTAssertEqual(mappedStale.error.service, "ScreenCapture")
        XCTAssertEqual(mappedStale.error.detailCode, "sck_error_-3805")
        XCTAssertFalse(mappedStale.isHangFailure)

        let other = NSError(domain: "com.example.capture", code: 42)
        let mappedOther = CaptureCapabilityProvider.mapCaptureError(other)
        XCTAssertEqual(mappedOther.error.code, .targetUnavailable)
        XCTAssertEqual(mappedOther.error.detailCode, "sck_error_42")
        XCTAssertFalse(mappedOther.isHangFailure)
    }

    func testPreflightMapsAccessAndExpiryProbes() {
        let denied = CaptureCapabilityProvider(
            accessProbe: { false },
            expiryProbe: { .granted }
        ).preflight()
        XCTAssertEqual(denied.state, .required)
        XCTAssertEqual(denied.service, "ScreenCapture")
        XCTAssertEqual(denied.detailCode, "sck_not_granted")

        let cases: [(TCCState, TCCState, String?)] = [
            (.granted, .granted, nil),
            (.expiring, .expiring, "sck_approval_expiring"),
            (.pickerStalled, .pickerStalled, "sck_picker_stalled"),
            (.required, .required, "sck_not_granted"),
            (.unknown, .unknown, "sck_state_unknown"),
        ]
        for (input, expectedState, expectedDetail) in cases {
            let result = CaptureCapabilityProvider(
                accessProbe: { true },
                expiryProbe: { input }
            ).preflight()
            XCTAssertEqual(result.state, expectedState)
            XCTAssertEqual(result.service, "ScreenCapture")
            XCTAssertEqual(result.detailCode, expectedDetail)
        }
    }
}

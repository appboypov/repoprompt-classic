import AppKit
import XCTest
@testable import RepoPrompt

final class FontScalePresetTests: XCTestCase {
	func testScaledMetricScalesCGFloatRelativeToNormal() {
		XCTAssertEqual(FontScalePreset.normal.scaledMetric(CGFloat(21)), 21, accuracy: 0.0001)
		XCTAssertEqual(FontScalePreset.large.scaledMetric(CGFloat(21)), 24, accuracy: 0.0001)
		XCTAssertEqual(FontScalePreset.extraLarge.scaledMetric(CGFloat(21)), 27, accuracy: 0.0001)
	}

	func testScaledMetricScalesDoubleRelativeToNormal() {
		XCTAssertEqual(FontScalePreset.large.scaledMetric(28.0), 32.0, accuracy: 0.0001)
		XCTAssertEqual(FontScalePreset.extraLarge.scaledMetric(28.0), 36.0, accuracy: 0.0001)
	}

	func testScaledClampedAppliesOptionalBoundsAfterScaling() {
		XCTAssertEqual(FontScalePreset.large.scaledClamped(21, min: 25), 25, accuracy: 0.0001)
		XCTAssertEqual(FontScalePreset.extraLarge.scaledClamped(21, max: 25), 25, accuracy: 0.0001)
		XCTAssertEqual(FontScalePreset.normal.scaledClamped(21, min: 10, max: 30), 21, accuracy: 0.0001)
	}

	func testAppKitFontHelpersUseScaledPointSizes() {
		XCTAssertEqual(FontScalePreset.large.nsFont.pointSize, 16, accuracy: 0.0001)
		XCTAssertEqual(FontScalePreset.large.nsFont(sizeAtNormal: 21).pointSize, 24, accuracy: 0.0001)
		XCTAssertEqual(FontScalePreset.extraLarge.monospacedNSFont(sizeAtNormal: 21).pointSize, 27, accuracy: 0.0001)
	}

	func testRowHeightScalesFromNormalPreset() {
		XCTAssertEqual(FontScalePreset.normal.rowHeight, 28, accuracy: 0.0001)
		XCTAssertEqual(FontScalePreset.large.rowHeight, 32, accuracy: 0.0001)
		XCTAssertEqual(FontScalePreset.extraLarge.rowHeight, 36, accuracy: 0.0001)
	}
}


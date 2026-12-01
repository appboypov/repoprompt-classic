import XCTest
@testable import RepoPrompt

final class UnifiedPatchCoveragePointTests: XCTestCase {

	// MARK: - Helper Methods

	/// Build a simple TypeScript file with 3 functions for testing partial patch application
	private func buildTSBaseline() -> String {
		return """
		export function calculateSum(a: number, b: number): number {
		    return a + b;
		}

		export function formatString(s: string): string {
		    return s.toUpperCase();
		}

		export const magicNumber = 42;
		"""
	}

	/// Build a unified patch that modifies all three sections
	private func buildFullPatch() -> String {
		return """
		@@ -1,3 +1,3 @@
		 export function calculateSum(a: number, b: number): number {
		-    return a + b;
		+    return a + b + 1;
		 }
		@@ -5,3 +5,3 @@
		 export function formatString(s: string): string {
		-    return s.toUpperCase();
		+    return s.toLowerCase();
		 }
		@@ -9,1 +9,1 @@
		-export const magicNumber = 42;
		+export const magicNumber = 99;
		"""
	}

	/// Build a final state with only the first 2 hunks applied
	private func buildPartialFinal() -> String {
		return """
		export function calculateSum(a: number, b: number): number {
		    return a + b + 1;
		}

		export function formatString(s: string): string {
		    return s.toLowerCase();
		}

		export const magicNumber = 42;
		"""
	}

	// MARK: - Coverage Tests

	func testUnifiedPatchCoverageNormalizedScore() {
		let baseline = buildTSBaseline()
		let patch = buildFullPatch()
		let partialFinal = buildPartialFinal()

		// Test partial coverage: 2 out of 3 hunks applied
		let (applied, total) = UnifiedPatchGrader.coverage(baseline: baseline, final: partialFinal, patch: patch)

		XCTAssertEqual(applied, 2, "Expected 2 hunks to be detected as applied")
		XCTAssertEqual(total, 3, "Expected 3 total hunks in patch")

		let normalizedScore = total > 0 ? Double(applied) / Double(total) : 0.0
		XCTAssertEqual(normalizedScore, 2.0 / 3.0, accuracy: 0.0001)
	}

	func testUnifiedPatchCoverageFullApplication() {
		let baseline = buildTSBaseline()
		let patch = buildFullPatch()

		// Apply the full patch
		guard let fullFinal = SimpleUnifiedPatchApplier.apply(patch: patch, to: baseline) else {
			XCTFail("Failed to apply full patch")
			return
		}

		let (applied, total) = UnifiedPatchGrader.coverage(baseline: baseline, final: fullFinal, patch: patch)

		XCTAssertEqual(applied, 3, "Expected all 3 hunks to be applied")
		XCTAssertEqual(total, 3, "Expected 3 total hunks")

		let normalizedScore = Double(applied) / Double(total)
		XCTAssertEqual(normalizedScore, 1.0, accuracy: 0.0001)
	}

	func testUnifiedPatchCoverageZeroApplication() {
		let baseline = buildTSBaseline()
		let patch = buildFullPatch()

		// Final is unchanged (no hunks applied)
		let unchanged = baseline

		let (applied, total) = UnifiedPatchGrader.coverage(baseline: baseline, final: unchanged, patch: patch)

		XCTAssertEqual(applied, 0, "Expected no hunks to be detected as applied")
		XCTAssertEqual(total, 3, "Expected 3 total hunks")

		let normalizedScore = Double(applied) / Double(total)
		XCTAssertEqual(normalizedScore, 0.0, accuracy: 0.0001)
	}

	// MARK: - Edge Cases

	func testEmptyPatch() {
		let baseline = buildTSBaseline()
		let emptyPatch = ""

		let (applied, total) = UnifiedPatchGrader.coverage(baseline: baseline, final: baseline, patch: emptyPatch)

		XCTAssertEqual(applied, 0)
		XCTAssertEqual(total, 0)
	}
}

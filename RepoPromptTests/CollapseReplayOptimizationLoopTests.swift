//
//  CollapseReplayOptimizationLoopTests.swift
//  RepoPromptTests
//

#if DEBUG
import XCTest
@testable import RepoPrompt

@MainActor
final class CollapseReplayOptimizationLoopTests: XCTestCase {
	func testLazyNewlyCreatedMarkerStillSelectsCreatedFile() async throws {
		let rootURL = FileManager.default.temporaryDirectory
			.appendingPathComponent("CollapseReplayCreatedSelection-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: rootURL) }

		let service = try await FileSystemService(
			path: rootURL.path,
			respectGitignore: false,
			respectRepoIgnore: false,
			respectCursorignore: false,
			skipSymlinks: true,
			isTestMode: true
		)
		let rootFolder = FolderViewModel(
			folder: Folder(name: rootURL.lastPathComponent, path: rootURL.path, modificationDate: Date()),
			rootPath: rootURL.path,
			isExpanded: true
		)
		let vm = RepoFileManagerViewModel()
		vm.registerRootFolderForTesting(rootFolder, service: service)

		try await vm.writeFileFromTool(
			userPath: "Created.swift",
			content: "struct Created {}\n",
			ifExists: "error",
			selectAfterCreate: true
		)

		let createdURL = rootURL.appendingPathComponent("Created.swift")
		let createdFile = try XCTUnwrap(vm.findFileByFullPath(createdURL.path))
		XCTAssertTrue(createdFile.isChecked)
		XCTAssertEqual(vm.selectedFiles.map(\.standardizedFullPath), [createdFile.standardizedFullPath])
	}
}
#endif

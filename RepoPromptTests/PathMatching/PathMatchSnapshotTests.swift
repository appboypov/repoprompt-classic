import XCTest
@testable import RepoPrompt

final class PathMatchSnapshotTests: XCTestCase {
    
    // MARK: - Test Helpers
    
    private func createMockFileHierarchy() -> PathMatchSnapshot {
        // Create files with special characters
        let files: [(path: String, root: String)] = [
            ("src/api-utils/user_profile-manager.ts", "/Users/test/frontend"),
            ("src/data-parser_utils.py", "/Users/test/backend"),
            ("src/MixedCase-File_Name.tsx", "/Users/test/frontend")
        ]
        
        // Create folders
        let folders: [(path: String, root: String)] = [
            ("", "/Users/test/frontend"),
            ("", "/Users/test/backend"),
            ("src", "/Users/test/frontend"),
            ("src", "/Users/test/backend"),
            ("src/api-utils", "/Users/test/frontend"),
            ("empty-folder", "/Users/test/frontend")
        ]
        
        // Build file records
        var filesByFullPath: [String: FileRecord] = [:]
        for (path, root) in files {
            let name = (path as NSString).lastPathComponent
            let file = MockFile(name: name, relativePath: path, rootPath: root)
            filesByFullPath[file.fullPath] = file
        }
        
        // Build folder records
        var foldersByFullPath: [String: FolderRecord] = [:]
        for (path, root) in folders {
            let name = path.isEmpty ? (root as NSString).lastPathComponent : (path as NSString).lastPathComponent
            let folder = MockFolder(name: name, relativePath: path, rootPath: root)
            foldersByFullPath[folder.fullPath] = folder
        }
        
        // Create root folders
        let rootFolders: [FolderRecord] = [
            MockFolder(name: "frontend", relativePath: "", rootPath: "/Users/test/frontend"),
            MockFolder(name: "backend", relativePath: "", rootPath: "/Users/test/backend")
        ]
        
        return PathMatchSnapshot(
            filesByFullPath: filesByFullPath,
            foldersByFullPath: foldersByFullPath,
            rootFolders: rootFolders,
            selectedFileFullPaths: Set()
        )
    }
    
    // MARK: - Snapshot Building Tests
    
    func testSnapshotLowercaseMapsConsistency() {
        let snapshot = createMockFileHierarchy()
        
        // Verify lowercase maps have same count
        XCTAssertEqual(snapshot.filesByLowerFullPath.count, snapshot.filesByFullPath.count)
        XCTAssertEqual(snapshot.foldersByLowerFullPath.count, snapshot.foldersByFullPath.count)
        
        // Verify lowercase lookups work for mixed case file
        let lowercasePath = "/users/test/frontend/src/mixedcase-file_name.tsx"
        XCTAssertNotNil(snapshot.filesByLowerFullPath[lowercasePath])
        
        // Verify the file record is the same object
        let originalFile = snapshot.filesByFullPath["/Users/test/frontend/src/MixedCase-File_Name.tsx"]
        let lowercaseFile = snapshot.filesByLowerFullPath[lowercasePath]
        XCTAssertEqual(originalFile?.fullPath, lowercaseFile?.fullPath)
        XCTAssertEqual(originalFile?.name, "MixedCase-File_Name.tsx")
    }
}
import XCTest
@testable import RepoPrompt

@MainActor
final class PathMatcherFileCreationTests: XCTestCase {
    
    // MARK: - Single Root Tests
    
    func testSingleRootRelativePath() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/project"),
                ("src/utils", "/Users/test/project")
            ]
        )
        
        let result = PathMatcher.findCreationPath(userPath: "src/utils/Helper.swift", snapshot: snapshot)
        
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/project")
        XCTAssertEqual(result?.componentsToCreate, ["src", "utils", "Helper.swift"])
    }
    
    func testSingleRootAbsolutePath() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/project"),
                ("src/utils", "/Users/test/project")
            ]
        )
        
        let result = PathMatcher.findCreationPath(userPath: "/Users/test/project/src/utils/Helper.swift", snapshot: snapshot)
        
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/project")
        XCTAssertEqual(result?.componentsToCreate, ["src", "utils", "Helper.swift"])
    }
    
    func testSingleRootNewDirectory() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/project")
            ]
        )
        
        let result = PathMatcher.findCreationPath(userPath: "src/components/Button.tsx", snapshot: snapshot)
        
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/project")
        XCTAssertEqual(result?.componentsToCreate, ["src", "components", "Button.tsx"])
    }
    
    // MARK: - Multi Root Tests
    
    func testMultiRootDeeperMatch() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/frontend"),
                ("lib", "/Users/test/backend")
            ]
        )
        
        // Should choose frontend because it has src folder
        let result1 = PathMatcher.findCreationPath(userPath: "src/new/File.js", snapshot: snapshot)
        XCTAssertNotNil(result1)
        XCTAssertEqual(result1?.rootFolder.fullPath, "/Users/test/frontend")
        XCTAssertEqual(result1?.componentsToCreate, ["src", "new", "File.js"])
        
        // Should choose backend because it has lib folder
        let result2 = PathMatcher.findCreationPath(userPath: "lib/new/File.js", snapshot: snapshot)
        XCTAssertNotNil(result2)
        XCTAssertEqual(result2?.rootFolder.fullPath, "/Users/test/backend")
        XCTAssertEqual(result2?.componentsToCreate, ["lib", "new", "File.js"])
    }
    
    func testMultiRootComplexDepthMatch() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/app1"),
                ("src/components", "/Users/test/app1"),
                ("src", "/Users/test/app2"),
                ("src/components", "/Users/test/app2"),  // Need intermediate folder
                ("src/components/ui", "/Users/test/app2")
            ]
        )
        
        // Should choose app2 because it has deeper match (src/components/ui)
        let result = PathMatcher.findCreationPath(userPath: "src/components/ui/Modal.tsx", snapshot: snapshot)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/app2")
        XCTAssertEqual(result?.componentsToCreate, ["src", "components", "ui", "Modal.tsx"])
    }
    
    // MARK: - Skip First Component Tests
    
    func testSkipFirstComponentLogic() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/projA"),
                ("src/components", "/Users/test/projA")   // fixed: use same root
            ]
        )
        
        // An explicit root alias is consumed exactly once, so the remainder is
        // interpreted as root-relative rather than suffix-matched into src/.
        let result = PathMatcher.findCreationPath(userPath: "projA/components/Button.jsx", snapshot: snapshot)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/projA")
        XCTAssertEqual(result?.componentsToCreate, ["components", "Button.jsx"])
    }
    
    func testSkipFirstComponentOnlyWhenDeeper() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("frontend", "/Users/test/monorepo"),
                ("backend", "/Users/test/monorepo"),
                ("backend/src", "/Users/test/monorepo")
            ]
        )
        
        // Should NOT skip "backend" because it gives a valid match
        let result = PathMatcher.findCreationPath(userPath: "backend/src/api/handler.js", snapshot: snapshot)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/monorepo")
        XCTAssertEqual(result?.componentsToCreate, ["backend", "src", "api", "handler.js"])
    }
    
    // MARK: - Edge Cases
    
    func testAbsolutePathOutsideRoots() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [("src", "/Users/test/project")]
        )
        
        let result = PathMatcher.findCreationPath(userPath: "/Users/other/file.txt", snapshot: snapshot)
        
        XCTAssertNil(result)
    }
    
    func testEmptyPath() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [("src", "/Users/test/project")]
        )
        
        let result = PathMatcher.findCreationPath(userPath: "", snapshot: snapshot)
        
        XCTAssertNil(result)
    }
    
    func testWhitespaceOnlyPath() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [("src", "/Users/test/project")]
        )
        
        let result = PathMatcher.findCreationPath(userPath: "   \n\t  ", snapshot: snapshot)
        
        XCTAssertNil(result)
    }
    
    func testPathWithoutFileName() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [("src", "/Users/test/project")]
        )
        
        let result = PathMatcher.findCreationPath(userPath: "src/components/", snapshot: snapshot)
        
        XCTAssertNil(result, "Path ending with / should return nil as it has no filename")
    }
    
    func testRootLevelFileCreation() async {
        // Need at least one root folder to create files
        // Create a minimal snapshot with just a root folder
        let rootFolder = MockFolder(
            name: "project",
            relativePath: "",
            rootPath: "/Users/test/project"
        )
        
        let snapshot = PathMatchSnapshot(
            filesByFullPath: [:],
            foldersByFullPath: ["/Users/test/project": rootFolder],
            rootFolders: [rootFolder],
            selectedFileFullPaths: []
        )
        
        let result = PathMatcher.findCreationPath(userPath: "README.md", snapshot: snapshot)
        
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/project")
        XCTAssertEqual(result?.componentsToCreate, ["README.md"])
    }
    
    // MARK: - Complex Scoring Tests
    
    func testLongerRootPreference() async {
        // When everything else is equal, creation keeps the first-configured root (stable order)
        let baseSnapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/a"),
                ("src", "/Users/test/longer-name-app")
            ]
        )
        let rootMap = Dictionary(uniqueKeysWithValues: baseSnapshot.rootFolders.map { ($0.fullPath, $0) })
        guard
            let shorter = rootMap["/Users/test/a"],
            let longer = rootMap["/Users/test/longer-name-app"]
        else {
            return XCTFail("Expected both roots in snapshot")
        }
        let orderedRoots = [shorter, longer]
        let snapshot = PathMatchSnapshot(
            filesByFullPath: baseSnapshot.filesByFullPath,
            foldersByFullPath: baseSnapshot.foldersByFullPath,
            rootFolders: orderedRoots,
            selectedFileFullPaths: baseSnapshot.selectedFileFullPaths
        )

        let result = PathMatcher.findCreationPath(userPath: "src/new/file.js", snapshot: snapshot)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/a")
    }
    
    // MARK: - Complex Multi-Root Scenarios
    
    func testAmbiguousPartialPathMultiRoot() async {
        // "components/Button.tsx" could match at different depths in different roots
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/webapp"),
                ("src/components", "/Users/test/webapp"),
                ("lib", "/Users/test/mobile"),
                ("lib/ui", "/Users/test/mobile"),
                ("lib/ui/components", "/Users/test/mobile"),
                ("components", "/Users/test/shared")
            ]
        )
        
        // Should prefer the deepest existing match
        let result = PathMatcher.findCreationPath(userPath: "components/Button.tsx", snapshot: snapshot)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/shared",
                      "Should match root with direct components folder")
        XCTAssertEqual(result?.componentsToCreate, ["components", "Button.tsx"])
    }
    
    func testSkipFirstComponentMultipleRoots() async {
        // Test skip-first-component logic with multiple potential matches
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("frontend", "/Users/test/monorepo"),
                ("frontend/src", "/Users/test/monorepo"),
                ("frontend/src/components", "/Users/test/monorepo"),
                ("backend", "/Users/test/monorepo"),
                ("src", "/Users/test/webapp"),
                ("src/components", "/Users/test/webapp")
            ]
        )
        
        // "monorepo/frontend/src/components/Header.tsx" should skip "monorepo" and match frontend
        let result = PathMatcher.findCreationPath(
            userPath: "monorepo/frontend/src/components/Header.tsx",
            snapshot: snapshot
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/monorepo")
        XCTAssertEqual(result?.componentsToCreate, ["frontend", "src", "components", "Header.tsx"])
    }
    
    func testNestedRootStructures() async {
        // One root is inside another root's directory
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/project"),
                ("src/packages", "/Users/test/project"),
                ("src/packages/core", "/Users/test/project"),
                ("lib", "/Users/test/project/src/packages/core"),
                ("utils", "/Users/test/project/src/packages/core")
            ]
        )
        
        // "core/lib/helpers.ts" should match the nested root
        let result = PathMatcher.findCreationPath(
            userPath: "core/lib/helpers.ts",
            snapshot: snapshot
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/project/src/packages/core")
        XCTAssertEqual(result?.componentsToCreate, ["lib", "helpers.ts"])
    }
    
    func testSimilarStructuresAcrossRoots() async {
        // Multiple roots have similar internal structures
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/app1"),
                ("src/utils", "/Users/test/app1"),
                ("src/utils/helpers", "/Users/test/app1"),
                ("src", "/Users/test/app2"),
                ("src/utils", "/Users/test/app2"),
                ("src/utils/helpers", "/Users/test/app2"),
                ("src/utils/helpers/string", "/Users/test/app2")
            ]
        )
        
        // "utils/helpers/string/format.ts" should match app2 which has deeper structure
        let result = PathMatcher.findCreationPath(
            userPath: "utils/helpers/string/format.ts",
            snapshot: snapshot
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/app2",
                      "Should prefer root with deeper matching structure")
        XCTAssertEqual(result?.componentsToCreate, ["src", "utils", "helpers", "string", "format.ts"])
    }
    
    func testComplexTieBreaking() async {
        // Multiple roots score equally; creation now keeps the first-configured root
        let baseSnapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/a"),
                ("src/components", "/Users/a"),
                ("src", "/Users/test/b"),
                ("src/components", "/Users/test/b"),
                ("src", "/Users/test/project/c"),
                ("src/components", "/Users/test/project/c")
            ]
        )
        let rootMap = Dictionary(uniqueKeysWithValues: baseSnapshot.rootFolders.map { ($0.fullPath, $0) })
        guard
            let preferred = rootMap["/Users/test/project/c"],
            let mid = rootMap["/Users/test/b"],
            let fallback = rootMap["/Users/a"]
        else {
            return XCTFail("Expected all roots in snapshot")
        }
        let orderedRoots = [preferred, mid, fallback]
        let snapshot = PathMatchSnapshot(
            filesByFullPath: baseSnapshot.filesByFullPath,
            foldersByFullPath: baseSnapshot.foldersByFullPath,
            rootFolders: orderedRoots,
            selectedFileFullPaths: baseSnapshot.selectedFileFullPaths
        )

        let result = PathMatcher.findCreationPath(
            userPath: "src/components/new/Button.tsx",
            snapshot: snapshot
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/project/c",
                      "Should keep the first-configured root when candidates tie fully")
    }
    
    func testPartialPathDifferentDepths() async {
        // Generic creation matching remains deterministic here and keeps the
        // existing best match chosen by the suffix/depth heuristics.
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/webapp"),
                ("src/utils", "/Users/test/webapp"),
                ("lib", "/Users/test/package"),
                ("lib/core", "/Users/test/package"),
                ("lib/core/utils", "/Users/test/package"),
                ("shared", "/Users/test/monorepo"),
                ("shared/utils", "/Users/test/monorepo")
            ]
        )
        
        let result = PathMatcher.findCreationPath(
            userPath: "utils/helper.js",
            snapshot: snapshot
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/webapp",
                      "Generic creation matching should remain stable for this partial-path case")
        XCTAssertEqual(result?.componentsToCreate, ["src", "utils", "helper.js"])
    }
    
    func testAmbiguousWithSkipLogic() async {
        // Complex scenario combining ambiguous paths with skip-first-component
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("packages", "/Users/test/mono"),
                ("packages/web", "/Users/test/mono"),
                ("packages/web/src", "/Users/test/mono"),
                ("web", "/Users/test/apps"),
                ("web/src", "/Users/test/apps"),
                ("web/src/components", "/Users/test/apps")
            ]
        )
        
        // "apps/web/src/components/Nav.tsx" should skip "apps" and match web in /Users/test/apps
        let result = PathMatcher.findCreationPath(
            userPath: "apps/web/src/components/Nav.tsx",
            snapshot: snapshot
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/apps")
        XCTAssertEqual(result?.componentsToCreate, ["web", "src", "components", "Nav.tsx"])
    }
    
    func testMultiRootPartialMatchVsFullPath() async {
        // Test preferring partial match in one root vs creating more in another
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/frontend"),
                ("src/app", "/Users/test/frontend"),
                ("src/app/modules", "/Users/test/frontend"),
                ("src/app/modules/auth", "/Users/test/frontend"),
                ("backend", "/Users/test/api"),
                ("backend/src", "/Users/test/api")
            ]
        )
        
        // "modules/auth/login/LoginForm.tsx" should match deeper in frontend
        let result = PathMatcher.findCreationPath(
            userPath: "modules/auth/login/LoginForm.tsx",
            snapshot: snapshot
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/frontend")
        XCTAssertEqual(result?.componentsToCreate, ["src", "app", "modules", "auth", "login", "LoginForm.tsx"])
    }

    // MARK: - Selected Root Regression Tests
    func testCreationWithoutExistingDirectoriesDoesNotPreferSelectedRoot() async {
        let baseSnapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [
                ("placeholder.txt", "/Users/test/app"),
                ("scripts.txt", "/Users/test/scripts")
            ],
            selectedFiles: [
                "/Users/test/scripts/scripts.txt"
            ]
        )
        let sortedRoots = baseSnapshot.rootFolders.sorted { $0.fullPath < $1.fullPath }
        let snapshot = PathMatchSnapshot(
            filesByFullPath: baseSnapshot.filesByFullPath,
            foldersByFullPath: baseSnapshot.foldersByFullPath,
            rootFolders: sortedRoots,
            selectedFileFullPaths: baseSnapshot.selectedFileFullPaths
        )

        let path = "hub/@ethan/awaken/lib/bottom-nav.tsx"
        let result = PathMatcher.findCreationPath(userPath: path, snapshot: snapshot)

        XCTAssertNotNil(result, "Creation plan should still be computed")
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/app")
        XCTAssertEqual(result?.componentsToCreate, ["hub", "@ethan", "awaken", "lib", "bottom-nav.tsx"])
    }

    func testCreationPreservesAtSignInComponents() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [
                ("seed.txt", "/Users/test/project")
            ]
        )

        let path = "hub/@ethan/awaken/lib/bottom-nav.tsx"
        let result = PathMatcher.findCreationPath(userPath: path, snapshot: snapshot)

        XCTAssertNotNil(result)
        XCTAssertTrue(result!.componentsToCreate.contains("@ethan"), "Creation components must include '@ethan' as-is")
    }

    // MARK: - Alias and Selected-Root Bias Tests
    func testAliasRootBiasOnTie() async {
        // Two roots with identical structure; alias should bias toward the named root
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("pkg", "/Users/test/A"),
                ("pkg/common", "/Users/test/A"),
                ("pkg", "/Users/test/B"),
                ("pkg/common", "/Users/test/B")
            ]
        )
        
        // Include the alias (root folder name) as first component
        let result = PathMatcher.findCreationPath(userPath: "A/pkg/common/NewFile.ts", snapshot: snapshot)
        
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/A")
        // Components are relative to the chosen root (alias not included)
        XCTAssertEqual(result?.componentsToCreate, ["pkg", "common", "NewFile.ts"])
    }
    
    func testSelectedRootBiasOnTieWithoutAlias() async {
        // Two roots with identical structure; no alias provided.
        // Bias should favor the root that contains any selected file.
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("src", "/Users/test/project1"),
                ("src", "/Users/test/project2")
            ],
            selectedFiles: ["/Users/test/project2/src/existing.txt"]
        )
        
        let result = PathMatcher.findCreationPath(userPath: "src/new/file.js", snapshot: snapshot)
        
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/project2")
        XCTAssertEqual(result?.componentsToCreate, ["src", "new", "file.js"])
    }

    // MARK: - Alias Regression and Real-Folder Priority
    func testAliasRegression_NoDuplicateFolder_BombSquad() async {
        // Ensure alias prefix 'BombSquad/' is stripped and does not create a nested 'BombSquad' folder
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("", "/Users/test/BombSquad"),
                ("", "/Users/test/NewTestDir")
            ]
        )
        let result = PathMatcher.findCreationPath(userPath: "BombSquad/test_alias_bug.txt", snapshot: snapshot)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/BombSquad")
        XCTAssertEqual(result?.componentsToCreate, ["test_alias_bug.txt"])
    }

    func testAliasDoublePrefixCreatesInsideLiteralSameNameSubfolder() async {
        let snapshot = await PathMatcherTestHelper.makeSnapshot(
            files: [],
            folders: [
                ("BombSquad", "/Users/test/BombSquad"),
                ("", "/Users/test/RepoPromptWeb")
            ]
        )
        let result = PathMatcher.findCreationPath(userPath: "BombSquad/BombSquad/nested_test.txt", snapshot: snapshot)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.rootFolder.fullPath, "/Users/test/BombSquad")
        XCTAssertEqual(result?.componentsToCreate, ["BombSquad", "nested_test.txt"])
    }
}
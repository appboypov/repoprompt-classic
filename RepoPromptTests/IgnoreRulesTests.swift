import XCTest
@testable import RepoPrompt

final class IgnoreRulesTests: XCTestCase {
    
    // MARK: - Basic IgnoreRules Tests
    
    func testIgnoreRulesBasicPatterns() {
        let rules = IgnoreRules()
        
		// Test default ignores
		XCTAssertTrue(rules.isIgnored(relativePath: ".git", isDirectory: true))
		XCTAssertTrue(rules.isIgnored(relativePath: ".DS_Store", isDirectory: false))
        
        // Test non-ignored items
        XCTAssertFalse(rules.isIgnored(relativePath: "README.md", isDirectory: false))
        XCTAssertFalse(rules.isIgnored(relativePath: "src", isDirectory: true))
    }
    
    func testIgnoreRulesWithCustomPatterns() {
        let rules = IgnoreRules()
        
        // Add custom ignore patterns
        let customIgnores = """
        *.tmp
        /build/
        node_modules/
        !important.tmp
        """
        rules.addIgnoreFile(content: customIgnores, priority: 1)
        
        // Test custom patterns
        XCTAssertTrue(rules.isIgnored(relativePath: "file.tmp", isDirectory: false))
        XCTAssertTrue(rules.isIgnored(relativePath: "build", isDirectory: true))
        XCTAssertTrue(rules.isIgnored(relativePath: "node_modules", isDirectory: true))
        XCTAssertTrue(rules.isIgnored(relativePath: "src/node_modules", isDirectory: true))
        
        // Test negative pattern
        XCTAssertFalse(rules.isIgnored(relativePath: "important.tmp", isDirectory: false))
    }
    
	func testIgnoreRulesPriority() {
		let rules = IgnoreRules()
		
		// Add lower priority rule
		rules.addIgnoreFile(content: "*.log", priority: 1)
        
        // Add higher priority rule that negates
        rules.addIgnoreFile(content: "!important.log", priority: 2)
        
        // Test priority handling
		XCTAssertTrue(rules.isIgnored(relativePath: "debug.log", isDirectory: false))
		XCTAssertFalse(rules.isIgnored(relativePath: "important.log", isDirectory: false))
	}
	
	func testNegationTraversalPrefixes() {
		let rules = IgnoreRules()
		rules.addIgnoreFile(content: """
		/[Ll]ibrary/
		/[Tt]emp/
		!/Temp/Tracked/TrackedIgnoredFile.txt
		""", priority: 1)
		
		XCTAssertTrue(rules.requiresTraversal(for: "Temp"))
		XCTAssertTrue(rules.requiresTraversal(for: "Temp/Tracked"))
		XCTAssertFalse(rules.requiresTraversal(for: "temp"))
		XCTAssertFalse(rules.requiresTraversal(for: "temp/tracked"))
		XCTAssertFalse(rules.requiresTraversal(for: "Temp/Tracked/TrackedIgnoredFile.txt"))
		XCTAssertFalse(rules.requiresTraversal(for: "Library"))
	}

	func testTraversalHintsAggregateAcrossRulesAndSnapshots() {
		let rules = IgnoreRules()
		rules.addIgnoreFile(content: """
		/Temp/
		!/Temp/Tracked/TrackedIgnoredFile.txt
		""", priority: 1)
		rules.addIgnoreFile(content: """
		temp-*/
		!temp-*/important.txt
		logs/**
		!logs/**/keep.txt
		""", priority: 2)

		XCTAssertTrue(rules.requiresTraversal(for: "Temp"))
		XCTAssertTrue(rules.requiresTraversal(for: "Temp/Tracked"))
		XCTAssertTrue(rules.requiresTraversal(for: "temp-123"))
		XCTAssertTrue(rules.requiresTraversal(for: "logs"))
		XCTAssertTrue(rules.requiresTraversal(for: "logs/a/b"))
		XCTAssertFalse(rules.requiresTraversal(for: "other/logs"))
		XCTAssertEqual(rules.traversalDiagnostics.exactPrefixCount, 3)
		XCTAssertEqual(rules.traversalDiagnostics.patternHintCount, 2)
		XCTAssertEqual(rules.traversalDiagnostics.broadPatternHintCount, 0)

		rules.addIgnoreFile(content: "!/Temp/Tracked/TrackedIgnoredFile.txt", priority: 3)
		XCTAssertEqual(rules.traversalDiagnostics.exactPrefixCount, 3)
		XCTAssertEqual(rules.traversalDiagnostics.patternHintCount, 2)

		let snapshot = rules.snapshot()
		XCTAssertTrue(snapshot.requiresTraversal(for: "Temp"))
		XCTAssertTrue(snapshot.requiresTraversal(for: "temp-abc"))
		XCTAssertTrue(snapshot.requiresTraversal(for: "logs/deep/path"))
		XCTAssertFalse(snapshot.requiresTraversal(for: "other/logs"))
		XCTAssertEqual(snapshot.traversalDiagnostics, rules.traversalDiagnostics)
	}
    
    // MARK: - Clone and Depth Tests
    
    func testIgnoreRulesClone() {
        let original = IgnoreRules()
        original.addIgnoreFile(content: "*.tmp", priority: 1)
        
        let clone = original.clone()
        
        // Test that clone has same rules
        XCTAssertTrue(clone.isIgnored(relativePath: "file.tmp", isDirectory: false))
        
        // Test that clone is independent
        clone.addIgnoreFile(content: "*.log", priority: 2)
        XCTAssertTrue(clone.isIgnored(relativePath: "file.log", isDirectory: false))
        XCTAssertFalse(original.isIgnored(relativePath: "file.log", isDirectory: false))
    }
    
    // MARK: - Hierarchical Ignore Rules Tests
    
    func testNestedIgnoreRulePrecedence() {
        // Root level
        let rootRules = IgnoreRules()
        rootRules.addIgnoreFile(content: "*.txt", priority: 1)
        
        // First level subdirectory
        let level1Rules = rootRules.clone()
        level1Rules.addIgnoreFile(content: "!special.txt", priority: 2)
        
        // Second level subdirectory
        let level2Rules = level1Rules.clone()
        level2Rules.addIgnoreFile(content: "special.txt", priority: 3)
        
        // Test cascading precedence
        XCTAssertTrue(rootRules.isIgnored(relativePath: "file.txt", isDirectory: false))
        XCTAssertTrue(rootRules.isIgnored(relativePath: "special.txt", isDirectory: false))
        
        XCTAssertTrue(level1Rules.isIgnored(relativePath: "file.txt", isDirectory: false))
        XCTAssertFalse(level1Rules.isIgnored(relativePath: "special.txt", isDirectory: false))
        
        XCTAssertTrue(level2Rules.isIgnored(relativePath: "file.txt", isDirectory: false))
        XCTAssertTrue(level2Rules.isIgnored(relativePath: "special.txt", isDirectory: false))
    }
    
    // MARK: - IgnoreCacheStore Tests
    
    func testIgnoreCacheStore() {
        var cacheStore = IgnoreCacheStore()
        let rules = IgnoreRules()
        rules.addIgnoreFile(content: "*.tmp\n/cache/", priority: 1)
        
        var localCache = [String: Bool]()
        
        // Test basic caching
        let result1 = IgnoreCacheStore.isIgnored("file.tmp", isDirectory: false, ignoreRules: rules, localCache: &localCache)
        XCTAssertTrue(result1)
        XCTAssertTrue(localCache["file.tmp|false"] == true)
        
        // Test cache hit
        let result2 = IgnoreCacheStore.isIgnored("file.tmp", isDirectory: false, ignoreRules: rules, localCache: &localCache)
        XCTAssertTrue(result2)
        
        // Test directory caching
        let result3 = IgnoreCacheStore.isIgnored("cache", isDirectory: true, ignoreRules: rules, localCache: &localCache)
        XCTAssertTrue(result3)
    }
    
    func testIgnorePrefixCheck() {
        var cacheStore = IgnoreCacheStore()
        let rules = IgnoreRules()
        rules.addIgnoreFile(content: "build/\nnode_modules/", priority: 1)
        
        // Test prefix checking
        XCTAssertFalse(cacheStore.isIgnoredPrefixCheck(relativePath: "src/main.swift", ignoreRules: rules))
        XCTAssertTrue(cacheStore.isIgnoredPrefixCheck(relativePath: "build/output/file.o", ignoreRules: rules))
        XCTAssertTrue(cacheStore.isIgnoredPrefixCheck(relativePath: "node_modules/package/index.js", ignoreRules: rules))
    }

	func testIgnorePrefixCheckAllowsExplicitFileInsideIgnoredDirectory() {
		var cacheStore = IgnoreCacheStore()
		let rules = IgnoreRules()
		rules.addIgnoreFile(content: """
		/Temp/
		!/Temp/Tracked/TrackedIgnoredFile.txt
		""", priority: 1)

		XCTAssertTrue(rules.requiresTraversal(for: "Temp"))
		XCTAssertTrue(rules.requiresTraversal(for: "Temp/Tracked"))
		XCTAssertFalse(cacheStore.isIgnoredPrefixCheck(relativePath: "Temp/Tracked/TrackedIgnoredFile.txt", ignoreRules: rules))
		XCTAssertTrue(cacheStore.isIgnoredPrefixCheck(relativePath: "Temp/Other/file.txt", ignoreRules: rules))
	}

	func testIgnorePrefixCheckContinuesThroughDirectoryUnignore() {
		var cacheStore = IgnoreCacheStore()
		let rules = IgnoreRules()
		rules.addIgnoreFile(content: """
		/dir/
		!/dir/subdir/
		""", priority: 1)

		XCTAssertTrue(rules.requiresTraversal(for: "dir"))
		XCTAssertTrue(rules.requiresTraversal(for: "dir/subdir"))
		XCTAssertFalse(cacheStore.isIgnoredPrefixCheck(relativePath: "dir/subdir", isDirectory: true, ignoreRules: rules))
		XCTAssertFalse(cacheStore.isIgnoredPrefixCheck(relativePath: "dir/subdir/file.txt", ignoreRules: rules))
		XCTAssertTrue(cacheStore.isIgnoredPrefixCheck(relativePath: "dir/other", isDirectory: true, ignoreRules: rules))
		XCTAssertTrue(cacheStore.isIgnoredPrefixCheck(relativePath: "dir/other/file.txt", ignoreRules: rules))
	}

	func testIgnorePrefixCheckUsesWildcardTraversalHints() {
		var cacheStore = IgnoreCacheStore()
		let rules = IgnoreRules()
		rules.addIgnoreFile(content: """
		temp-*/
		!temp-*/important.txt
		""", priority: 1)

		XCTAssertTrue(rules.requiresTraversal(for: "temp-123"))
		XCTAssertTrue(cacheStore.isIgnoredPrefixCheck(relativePath: "temp-123", isDirectory: true, ignoreRules: rules))
		XCTAssertFalse(cacheStore.isIgnoredPrefixCheck(relativePath: "temp-123/important.txt", ignoreRules: rules))
		XCTAssertTrue(cacheStore.isIgnoredPrefixCheck(relativePath: "temp-123/other.txt", ignoreRules: rules))

		let components = "temp-abc/important.txt".split(separator: "/")
		XCTAssertFalse(cacheStore.isIgnoredPrefixCheck(components: components, ignoreRules: rules))
	}

	func testIgnorePrefixCheckUsesGlobstarTraversalHints() {
		var cacheStore = IgnoreCacheStore()
		let rules = IgnoreRules()
		rules.addIgnoreFile(content: """
		logs/**
		!logs/**/keep.txt
		""", priority: 1)

		XCTAssertTrue(rules.requiresTraversal(for: "logs"))
		XCTAssertTrue(rules.requiresTraversal(for: "logs/a"))
		XCTAssertTrue(rules.requiresTraversal(for: "logs/a/b"))
		XCTAssertFalse(cacheStore.isIgnoredPrefixCheck(relativePath: "logs/a/b/keep.txt", ignoreRules: rules))
		XCTAssertTrue(cacheStore.isIgnoredPrefixCheck(relativePath: "logs/a/b/drop.txt", ignoreRules: rules))
	}
}

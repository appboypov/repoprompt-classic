import XCTest
@testable import RepoPrompt

final class FileSystemServiceCacheTests: XCTestCase {
    
    // MARK: - Circular Reference Tests
    
    func testNoCircularReferences() {
        // Test that cloned IgnoreRules don't create circular references
        let parent = IgnoreRules()
        parent.addIgnoreFile(content: "*.tmp", priority: 1)
        
        var clones: [IgnoreRules] = []
        
        // Create many clones
        for _ in 0..<100 {
            let clone = parent.clone()
            clone.addIgnoreFile(content: "*.log", priority: 2)
            clones.append(clone)
        }
        
        // Test that clones are independent
        XCTAssertEqual(parent.depth, 2) // Default + one added
        XCTAssertEqual(clones[0].depth, 3) // Default + parent's + one added
        
        // Clear references
        clones.removeAll()
        
        // Parent should still be valid
        XCTAssertTrue(parent.isIgnored(relativePath: "file.tmp", isDirectory: false))
    }
}

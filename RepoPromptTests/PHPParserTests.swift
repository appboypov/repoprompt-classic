//
//  PHPParserTests.swift
//  RepoPromptTests
//
//  Comprehensive tests for PHP support including parsing, codemap generation,
//  highlighting, and type extraction.
//

import XCTest
@testable import RepoPrompt

final class PHPParserTests: XCTestCase {
    
    // MARK: - Basic PHP Support Tests
    
    func testPHPLanguageDetection() {
        XCTAssertEqual(SyntaxManager.shared.extensionToLanguage["php"], .php)
        XCTAssertTrue(SyntaxManager.isSupportedFileExtension("php"))
    }
    
    // MARK: - PHP CodeMap Tests
    
    func testPHPNamespaceAndImports() throws {
        let phpCode = """
        <?php
        namespace App\\Models;
        
        use App\\Traits\\HasTimestamps;
        use Illuminate\\Database\\Eloquent\\Model;
        
        class User extends Model {
            use HasTimestamps;
        }
        """
        
        let map = try SyntaxManager.shared.codeMap(content: phpCode, fileExtension: "php")
        
        let namespaceCaptures = map.filter { $0.name == "module" }
        XCTAssertFalse(namespaceCaptures.isEmpty, "Should capture namespace")
        
        let importCaptures = map.filter { $0.name == "import" }
        XCTAssertFalse(importCaptures.isEmpty, "Should capture use statements")
    }
    
    func testPHPClassStructures() throws {
        let phpCode = """
        <?php
        
        class User {
            private $name;
            
            public function getName() {
                return $this->name;
            }
        }
        
        interface Authenticatable {
            public function authenticate();
        }
        
        trait HasRoles {
            protected $roles = [];
        }
        
        enum Status {
            case Active;
            case Inactive;
        }
        """
        
        let map = try SyntaxManager.shared.codeMap(content: phpCode, fileExtension: "php")
        
        let classCaptures = map.filter { $0.name == "type.class" }
        XCTAssertFalse(classCaptures.isEmpty, "Should capture class declarations")
        
        let interfaceCaptures = map.filter { $0.name == "type.interface" }
        XCTAssertFalse(interfaceCaptures.isEmpty, "Should capture interface declarations")
        
        let traitCaptures = map.filter { $0.name == "type.trait" }
        XCTAssertFalse(traitCaptures.isEmpty, "Should capture trait declarations")
        
        let enumCaptures = map.filter { $0.name == "type.enum" }
        XCTAssertFalse(enumCaptures.isEmpty, "Should capture enum declarations")
    }
    
    func testPHPFunctionsAndMethods() throws {
        let phpCode = """
        <?php
        
        // Global function
        function processData($data) {
            return strtoupper($data);
        }
        
        class UserService {
            // Public method
            public function getUser($id) {
                return User::find($id);
            }
            
            // Private method with type hints
            private function validateUser(User $user): bool {
                return $user->isActive();
            }
            
            // Static method
            public static function createUser(array $data): User {
                return new User($data);
            }
        }
        """
        
        let map = try SyntaxManager.shared.codeMap(content: phpCode, fileExtension: "php")
        
        let functionCaptures = map.filter { $0.name == "function.definition" }
        XCTAssertFalse(functionCaptures.isEmpty, "Should capture function definitions")
    }
    
    func testPHPProperties() throws {
        let phpCode = """
        <?php
        
        class Product {
            // Class properties with various visibility
            public $name;
            private $price;
            protected $stock;
            
            // Typed properties (PHP 7.4+)
            public string $description;
            private ?float $discount = null;
            
            // Static property
            public static $taxRate = 0.08;
            
            // Property with default value
            protected $categories = [];
        }
        """
        
        let map = try SyntaxManager.shared.codeMap(content: phpCode, fileExtension: "php")
        
        let propertyCaptures = map.filter { $0.name == "variable.field" }
        XCTAssertFalse(propertyCaptures.isEmpty, "Should capture class properties")
    }
    
    func testPHPConstants() throws {
        let phpCode = """
        <?php
        
        // Global constant using define
        define('APP_VERSION', '1.0.0');
        define('MAX_UPLOAD_SIZE', 1024 * 1024 * 10);
        
        class Config {
            // Class constant
            const DATABASE_HOST = 'localhost';
            public const API_KEY = 'secret';
            private const CACHE_TTL = 3600;
        }
        """
        
        let map = try SyntaxManager.shared.codeMap(content: phpCode, fileExtension: "php")
        
        let constantCaptures = map.filter { $0.name.hasPrefix("constant") }
        XCTAssertFalse(constantCaptures.isEmpty, "Should capture constants")
    }
    
    // MARK: - PHP CodeMapGenerator Integration
    
    func testPHPCompleteCodeMapGeneration() throws {
        let phpCode = """
        <?php
        namespace App\\Services;
        
        use App\\Models\\User;
        use App\\Repositories\\UserRepository;
        
        class UserService {
            private UserRepository $repository;
            
            public function __construct(UserRepository $repository) {
                $this->repository = $repository;
            }
            
            public function findUser(int $id): ?User {
                return $this->repository->find($id);
            }
            
            public function createUser(array $data): User {
                return $this->repository->create($data);
            }
            
            private function validateUserData(array $data): bool {
                return isset($data['email']) && filter_var($data['email'], FILTER_VALIDATE_EMAIL);
            }
        }
        """
        
        let captures = try SyntaxManager.shared.codeMap(content: phpCode, fileExtension: "php")
        let fileAPI = CodeMapGenerator.generateCodeMap(
            from: captures,
            content: phpCode,
            fullPath: "/test/UserService.php"
        )
        
        XCTAssertNotNil(fileAPI)
        XCTAssertFalse(fileAPI!.imports.isEmpty, "Should have imports")
        XCTAssertFalse(fileAPI!.classes.isEmpty, "Should have classes")
        
        if let userServiceClass = fileAPI!.classes.first(where: { $0.name == "UserService" }) {
            XCTAssertTrue(userServiceClass.methods.contains(where: { $0.name == "__construct" }))
            XCTAssertTrue(userServiceClass.methods.contains(where: { $0.name == "findUser" }))
            XCTAssertTrue(userServiceClass.methods.contains(where: { $0.name == "createUser" }))
            XCTAssertTrue(userServiceClass.methods.contains(where: { $0.name == "validateUserData" }))
            XCTAssertTrue(userServiceClass.properties.contains(where: { $0.name.contains("repository") }))
        }
    }
    
    // MARK: - PHP Highlighting Tests
    
    func testPHPHighlighting() throws {
        let phpCode = """
        <?php
        
        // This is a comment
        
        /**
         * This is a doc comment
         */
        class User {
            private string $name = "John";
            private int $age = 30;
            
            public function getName(): string {
                return $this->name;
            }
        }
        
        function processUser(User $user): void {
            echo $user->getName();
        }
        
        $user = new User();
        processUser($user);
        """
        
        let highlights = try SyntaxManager.shared.highlight(content: phpCode, fileExtension: "php")
        
        let highlightNames = Set(highlights.map { $0.name })
        
        XCTAssertTrue(highlightNames.contains("comment"), "Should highlight comments")
        XCTAssertTrue(highlightNames.contains("string"), "Should highlight strings")
        XCTAssertTrue(highlightNames.contains("keyword"), "Should highlight keywords")
    }
    
    // MARK: - PHP Type Extraction Tests
    
    func testPHPTypeExtraction() {
        // PHP type extraction is handled purely by AST captures, not regex
        let phpVar = "$user = new User();"
        let varResult = LanguageTypeExtractor.matchAnyVariableLine(phpVar, language: .php)
        XCTAssertNil(varResult, "PHP should not use regex-based variable extraction")
        
        let phpFunc = "function getUser($id) { return User::find($id); }"
        let funcResult = LanguageTypeExtractor.matchAnyFunctionLine(phpFunc, language: .php)
        XCTAssertNil(funcResult, "PHP should not use regex-based function extraction")
    }
    
    func testPHPTypeCleaner() {
        let phpTypes = ["array", "string", "int", "bool", "float", "object", "mixed", "User", "ProductRepository"]
        
        let filtered = TypeCleaner.filterOutPrimitiveAndSpecialTypes(phpTypes, language: .php)
        
        XCTAssertTrue(filtered.contains("User"))
        XCTAssertTrue(filtered.contains("ProductRepository"))
        XCTAssertFalse(filtered.contains("array"))
        XCTAssertFalse(filtered.contains("string"))
        XCTAssertFalse(filtered.contains("int"))
    }
    
    // MARK: - PHP Modern Features Tests
    
    func testPHP8Features() throws {
        let phpCode = """
        <?php
        
        // PHP 8 attributes
        #[Route('/api/users')]
        class UserController {
            // Union types
            public function process(int|string $id): User|null {
                return User::find($id);
            }
            
            // Named arguments and match expression
            public function getStatus(User $user): string {
                return match($user->status) {
                    'active' => 'Active User',
                    'inactive' => 'Inactive User',
                    default => 'Unknown'
                };
            }
            
            // Nullsafe operator
            public function getUserEmail(?User $user): ?string {
                return $user?->email;
            }
        }
        
        // Enum with methods
        enum UserRole: string {
            case Admin = 'admin';
            case User = 'user';
            case Guest = 'guest';
            
            public function hasPermission(string $permission): bool {
                return match($this) {
                    self::Admin => true,
                    self::User => in_array($permission, ['read', 'write']),
                    self::Guest => $permission === 'read',
                };
            }
        }
        """
        
        let captures = try SyntaxManager.shared.codeMap(content: phpCode, fileExtension: "php")
        XCTAssertFalse(captures.isEmpty, "Should parse PHP 8 features")
        
        let classCaptures = captures.filter { $0.name == "type.class" }
        let enumCaptures = captures.filter { $0.name == "type.enum" }
        
        XCTAssertFalse(classCaptures.isEmpty, "Should capture PHP 8 classes")
        XCTAssertFalse(enumCaptures.isEmpty, "Should capture PHP 8 enums")
    }
    
    func testPHPMixedHTMLAndPHP() throws {
        let mixedCode = """
        <!DOCTYPE html>
        <html>
        <head>
            <title><?php echo $title; ?></title>
        </head>
        <body>
            <?php
            class ViewController {
                public function render($data) {
                    return view('template', $data);
                }
            }
            ?>
            
            <h1><?= $heading ?></h1>
            
            <?php foreach ($items as $item): ?>
                <li><?= $item->name ?></li>
            <?php endforeach; ?>
        </body>
        </html>
        """
        
        let captures = try SyntaxManager.shared.codeMap(content: mixedCode, fileExtension: "php")
        
        let classCaptures = captures.filter { $0.name == "type.class" }
        XCTAssertFalse(classCaptures.isEmpty, "Should capture classes in mixed HTML/PHP")
    }
}

//
//  UnixSocketMCPTransportTests.swift
//  RepoPromptTests
//
//  Unit tests for UnixSocketMCPTransport covering initialization
//  and basic functionality.
//

import XCTest
import Logging
@testable import RepoPrompt

final class UnixSocketMCPTransportTests: XCTestCase {

	// MARK: - Properties

	private var testSocketDir: URL!
	private var testSocketURL: URL!

	// MARK: - Setup/Teardown

	override func setUp() async throws {
		try await super.setUp()

		// Create a unique test directory in /tmp (not NSTemporaryDirectory which can be long)
		// UNIX sockets have a ~104 byte path limit (sun_path), so we need short paths
		let shortID = UUID().uuidString.prefix(8)
		testSocketDir = URL(fileURLWithPath: "/tmp/mcp-\(shortID)", isDirectory: true)
		try FileManager.default.createDirectory(at: testSocketDir, withIntermediateDirectories: true)
		testSocketURL = testSocketDir.appendingPathComponent("t.sock", isDirectory: false)
	}

	override func tearDown() async throws {
		// Clean up test directory
		if let testSocketDir = testSocketDir {
			try? FileManager.default.removeItem(at: testSocketDir)
		}
		try await super.tearDown()
	}

	// MARK: - Error Condition Tests

	func testSendOnDisconnectedTransportThrows() async throws {
		let transport = UnixSocketMCPTransport(socketURL: testSocketURL)

		// Try to send without connecting - should throw
		do {
			try await transport.send("test".data(using: .utf8)!)
			XCTFail("Send should throw on disconnected transport")
		} catch {
			// Expected
		}
	}

	func testSendBrokenPipeClosesAndSignalsClosed() async throws {
		var sockets: [Int32] = [0, 0]
		let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets)
		XCTAssertEqual(result, 0, "socketpair should succeed")

		let transport = UnixSocketMCPTransport(
			connectedFD: sockets[0],
			writeStallTimeout: 1.0,
			writePollIntervalMilliseconds: 10
		)
		try await transport.connect()

		let closedStream = await transport.closed()
		let closedTask = Task { await Self.waitForClosedSignal(closedStream, timeoutNanoseconds: 2_000_000_000) }

		// Close the peer so the transport's next write fails with closed-peer semantics.
		Darwin.close(sockets[1])
		sockets[1] = -1

		do {
			try await transport.send(Data(repeating: 0x61, count: 1024))
			XCTFail("Send should throw when peer is closed")
		} catch {
			// Expected: either send-side EPIPE/ECONNRESET or the read side racing to closed.
		}

		let didSignalClosed = await closedTask.value
		XCTAssertTrue(didSignalClosed, "send-side fatal failure should signal closed()")
		await transport.disconnect()
	}

	func testSendBackpressureStallTimeoutClosesAndSignalsClosed() async throws {
		var sockets: [Int32] = [0, 0]
		let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets)
		XCTAssertEqual(result, 0, "socketpair should succeed")

		var bufferSize: Int32 = 4096
		setsockopt(sockets[0], SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
		setsockopt(sockets[1], SOL_SOCKET, SO_RCVBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))

		let transport = UnixSocketMCPTransport(
			connectedFD: sockets[0],
			writeStallTimeout: 0.05,
			writePollIntervalMilliseconds: 0
		)
		try await transport.connect()

		let closedStream = await transport.closed()
		let closedTask = Task { await Self.waitForClosedSignal(closedStream, timeoutNanoseconds: 2_000_000_000) }

		do {
			try await transport.send(Data(repeating: 0x62, count: 8 * 1024 * 1024))
			XCTFail("Send should stall and time out when peer stops draining")
		} catch {
			// Expected bounded no-progress timeout.
		}

		let didSignalClosed = await closedTask.value
		XCTAssertTrue(didSignalClosed, "write stall timeout should signal closed()")
		Darwin.close(sockets[1])
		await transport.disconnect()
	}

	func testConnectWithNegativeExistingFDThrowsAndSignalsClosed() async {
		let transport = UnixSocketMCPTransport(connectedFD: -1)
		let closedStream = await transport.closed()
		let closedTask = Task { await Self.waitForClosedSignal(closedStream, timeoutNanoseconds: 2_000_000_000) }

		do {
			try await transport.connect()
			XCTFail("Connect should throw for a negative existing FD")
		} catch {
			// Expected: invalid FD must fail before DispatchSource creation.
		}

		let didSignalClosed = await closedTask.value
		XCTAssertTrue(didSignalClosed, "invalid existing FD should signal closed()")
	}

	func testConnectWithClosedExistingFDThrowsAndSignalsClosed() async throws {
		var sockets: [Int32] = [0, 0]
		let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets)
		XCTAssertEqual(result, 0, "socketpair should succeed")

		let closedFD = sockets[0]
		Darwin.close(sockets[0])
		sockets[0] = -1
		defer {
			if sockets[1] >= 0 { Darwin.close(sockets[1]) }
		}

		let transport = UnixSocketMCPTransport(connectedFD: closedFD)
		let closedStream = await transport.closed()
		let closedTask = Task { await Self.waitForClosedSignal(closedStream, timeoutNanoseconds: 2_000_000_000) }

		do {
			try await transport.connect()
			XCTFail("Connect should throw for an already-closed existing FD")
		} catch {
			// Expected: closed FD must fail before DispatchSource creation.
		}

		let didSignalClosed = await closedTask.value
		XCTAssertTrue(didSignalClosed, "closed existing FD should signal closed()")
	}

	func testExistingFDSecondConnectAfterEOFThrowsWithoutRestartingReader() async throws {
		var sockets: [Int32] = [0, 0]
		let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets)
		XCTAssertEqual(result, 0, "socketpair should succeed")

		let transport = UnixSocketMCPTransport(connectedFD: sockets[0])
		try await transport.connect()

		let closedStream = await transport.closed()
		let closedTask = Task { await Self.waitForClosedSignal(closedStream, timeoutNanoseconds: 2_000_000_000) }

		Darwin.close(sockets[1])
		sockets[1] = -1

		let didSignalClosed = await closedTask.value
		XCTAssertTrue(didSignalClosed, "peer EOF should signal closed()")

		do {
			try await transport.connect()
			XCTFail("Second connect after EOF should throw instead of restarting a reader on fd -1")
		} catch {
			// Expected: accepted-FD transports are terminal after EOF.
		}

		await transport.disconnect()
	}

	func testNewlineDelimitedSocketReaderStartWithNegativeFDThrowsWithoutCallbacks() {
		var callbackInvoked = false
		let reader = NewlineDelimitedSocketReader(
			fd: -1,
			queue: DispatchQueue(label: "test.newline-reader.negative"),
			logger: Self.testLogger(),
			onFrame: { _ in callbackInvoked = true },
			onEOF: { _ in callbackInvoked = true },
			onError: { _ in callbackInvoked = true }
		)

		XCTAssertThrowsError(try reader.start())
		XCTAssertFalse(callbackInvoked, "Invalid FD preflight should throw synchronously without invoking callbacks")
	}

	func testNewlineDelimitedSocketReaderStartWithClosedFDThrowsWithoutCallbacks() throws {
		var sockets: [Int32] = [0, 0]
		let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets)
		XCTAssertEqual(result, 0, "socketpair should succeed")

		let closedFD = sockets[0]
		Darwin.close(sockets[0])
		sockets[0] = -1
		defer {
			if sockets[1] >= 0 { Darwin.close(sockets[1]) }
		}

		var callbackInvoked = false
		let reader = NewlineDelimitedSocketReader(
			fd: closedFD,
			queue: DispatchQueue(label: "test.newline-reader.closed"),
			logger: Self.testLogger(),
			onFrame: { _ in callbackInvoked = true },
			onEOF: { _ in callbackInvoked = true },
			onError: { _ in callbackInvoked = true }
		)

		XCTAssertThrowsError(try reader.start())
		XCTAssertFalse(callbackInvoked, "Closed FD preflight should throw synchronously without invoking callbacks")
	}

	private static func testLogger() -> Logger {
		Logger(label: "com.repoprompt.tests.newline-reader") { _ in SwiftLogNoOpLogHandler() }
	}

	private static func waitForClosedSignal(_ stream: AsyncStream<Void>, timeoutNanoseconds: UInt64) async -> Bool {
		await withTaskGroup(of: Bool.self) { group in
			group.addTask {
				var iterator = stream.makeAsyncIterator()
				return await iterator.next() != nil
			}
			group.addTask {
				try? await Task.sleep(nanoseconds: timeoutNanoseconds)
				return false
			}

			let result = await group.next() ?? false
			group.cancelAll()
			return result
		}
	}
}

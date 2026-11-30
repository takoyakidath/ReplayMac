import XCTest
import Network
@testable import CompanionServer

/// Regression tests for the fixes recorded in SECURITY_AUDIT.md (F-02, F-04,
/// F-06, F-08 and the F-01 mitigations).
@MainActor
final class CompanionSecurityAuditTests: XCTestCase {
    private var defaults: UserDefaults!
    private var pairing: CompanionPairingManager!

    override func setUp() async throws {
        try await super.setUp()
        defaults = makeTestDefaults()
        pairing = CompanionPairingManager(defaults: defaults, secretStore: InMemoryPairingSecretStore())
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: defaults.description)
        try await super.tearDown()
    }

    // MARK: F-01 mitigation: pairing only while the user has opened it

    func testNewDeviceIsRefusedWhilePairingWindowIsClosed() async throws {
        var prompts = 0
        pairing.promptHandler = { _, _, _ in
            prompts += 1
            return true
        }
        let server = try await startTestServer(pairing: pairing, defaults: defaults)
        defer { server.stop() }
        server.closePairingWindow()
        XCTAssertFalse(server.isPairingWindowOpen)

        let client = CompanionTestClient(port: server.listeningPort, deviceId: "stranger")
        try await client.sendHello()
        let error = try await client.receive(CompanionErrorMessage.self)
        XCTAssertEqual(error.code, "cooldown")
        let closed = await client.isClosedByServer()
        XCTAssertTrue(closed)
        XCTAssertEqual(prompts, 0, "No Allow prompt appears on the Mac")
    }

    func testPairedDeviceStillSignsInWhilePairingWindowIsClosed() async throws {
        let secret = pairing.approveDevice(id: "phone-1", name: "Phone")
        let server = try await startTestServer(pairing: pairing, defaults: defaults)
        defer { server.stop() }
        server.closePairingWindow()

        let client = CompanionTestClient(port: server.listeningPort, deviceId: "phone-1")
        defer { client.close() }
        let response = try await client.signIn(secret: secret)
        XCTAssertEqual(response.status, "approved")
    }

    func testPairingWindowClosesByItself() async throws {
        let server = CompanionServer(pairingManager: pairing, defaults: defaults)
        server.openPairingWindow(duration: 0.1)
        XCTAssertTrue(server.isPairingWindowOpen)
        try await waitUntil { !server.isPairingWindowOpen && server.pairingWindowEndsAt == nil }
    }

    // MARK: F-04: prompt flooding with invented device ids

    func testPairingPromptsAreRateLimitedAcrossDeviceIds() async throws {
        var prompts = 0
        pairing.promptHandler = { _, _, _ in
            prompts += 1
            return false
        }
        let server = try await startTestServer(pairing: pairing, defaults: defaults)
        defer { server.stop() }
        server.pairingCooldown = 0

        for index in 0..<CompanionServer.maxPairingPromptsPerWindow {
            let client = CompanionTestClient(port: server.listeningPort, deviceId: "flood-\(index)")
            try await client.sendHello()
            let pending = try await client.receive(CompanionAuthResponse.self)
            XCTAssertEqual(pending.status, "pending")
            _ = try await client.receive(CompanionAuthResponse.self) // denied
            client.close()
            try await waitUntil { !self.pairing.isPromptActive }
        }

        let extra = CompanionTestClient(port: server.listeningPort, deviceId: "flood-extra")
        try await extra.sendHello()
        let error = try await extra.receive(CompanionErrorMessage.self)
        XCTAssertEqual(error.code, "busy")
        XCTAssertEqual(prompts, CompanionServer.maxPairingPromptsPerWindow)
    }

    func testDenialCooldownAppliesToTheAddressNotJustTheDeviceId() async throws {
        pairing.promptHandler = { _, _, _ in false }
        let server = try await startTestServer(pairing: pairing, defaults: defaults)
        defer { server.stop() }

        let first = CompanionTestClient(port: server.listeningPort, deviceId: "id-a")
        try await first.sendHello()
        _ = try await first.receive(CompanionAuthResponse.self) // pending
        let denied = try await first.receive(CompanionAuthResponse.self)
        XCTAssertEqual(denied.status, "denied")
        first.close()

        let renamed = CompanionTestClient(port: server.listeningPort, deviceId: "id-b")
        try await renamed.sendHello()
        let error = try await renamed.receive(CompanionErrorMessage.self)
        XCTAssertEqual(error.code, "cooldown", "Same address, new id: still cooling down")
    }

    // MARK: F-01 mitigation: clip streaming is opt-in

    func testClipMediaIsRefusedAndPortClosedWhenStreamingIsOff() async throws {
        let secret = pairing.approveDevice(id: "dev-1", name: "Phone")
        let server = CompanionServer(pairingManager: pairing, defaults: defaults)
        server.snapshotProvider = { CompanionStateSnapshot.empty }
        server.onResolveClipMediaURL = { _ in URL(fileURLWithPath: "/dev/null") }
        try server.start(port: 0)
        defer { server.stop() }
        try await waitUntil { server.isRunning && server.listeningPort != 0 }

        XCTAssertFalse(server.isClipMediaEnabled, "Off by default")
        XCTAssertFalse(server.mediaServer.isRunning, "No HTTP port is opened")
        XCTAssertEqual(server.mediaPort, 0)

        let client = CompanionTestClient(port: server.listeningPort, deviceId: "dev-1")
        defer { client.close() }
        _ = try await client.signIn(secret: secret)
        _ = try await client.receiveData() // snapshot

        try await client.send(CompanionClientMessage(type: "request_clip_media", clipId: "clip-1"))
        let response = try await client.receive(CompanionClipMediaResponse.self)
        XCTAssertNil(response.token)
        XCTAssertNotNil(response.error)

        server.isClipMediaEnabled = true
        try await waitUntil { server.mediaServer.isRunning && server.mediaPort != 0 }
        server.isClipMediaEnabled = false
        XCTAssertFalse(server.mediaServer.isRunning)
        XCTAssertEqual(server.mediaPort, 0)
    }

    // MARK: F-06: revoking a device kills its playback links

    func testRevokingDeviceInvalidatesItsMediaTokens() {
        let store = CompanionMediaTokenStore(ttl: 60)
        let url = URL(fileURLWithPath: "/tmp/clip.mp4")
        let mine = store.issueToken(for: "clip-1", fileURL: url, deviceId: "phone-a")
        let theirs = store.issueToken(for: "clip-1", fileURL: url, deviceId: "phone-b")

        store.removeTokens(forDevice: "phone-a")
        XCTAssertNil(store.resolve(token: mine, clipId: "clip-1"))
        XCTAssertEqual(store.resolve(token: theirs, clipId: "clip-1"), url)
    }

    func testRevokeFromPairingManagerReachesTheMediaServer() async throws {
        _ = pairing.approveDevice(id: "phone-a", name: "Phone")
        let server = CompanionServer(pairingManager: pairing, defaults: defaults)
        let token = server.mediaServer.issueToken(for: "clip-1", fileURL: URL(fileURLWithPath: "/tmp/x.mp4"), deviceId: "phone-a")
        XCTAssertEqual(server.mediaServer.activeTokenCount, 1)
        pairing.revokeDevice(id: "phone-a")
        XCTAssertEqual(server.mediaServer.activeTokenCount, 0, "token \(token.prefix(4))… must be gone")
    }

    func testDefaultTokenLifetimeIsShort() {
        XCTAssertLessThanOrEqual(CompanionMediaServer.defaultTokenTTL, 5 * 60)
    }

    // MARK: F-02: media server connection limits

    func testMediaServerDropsIdleConnectionsAndCapsConcurrency() async throws {
        let mediaServer = CompanionMediaServer()
        mediaServer.start(preferredPort: 0)
        defer { mediaServer.stop() }
        try await waitUntil { mediaServer.isRunning && mediaServer.listeningPort != 0 }
        let port = NWEndpoint.Port(rawValue: mediaServer.listeningPort)!

        // Open more idle connections than allowed and never send a request.
        var connections: [NWConnection] = []
        let queue = DispatchQueue(label: "media-limit-test")
        for _ in 0..<(CompanionMediaServer.maxConnections + 4) {
            let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
            connection.start(queue: queue)
            connections.append(connection)
        }
        defer { connections.forEach { $0.cancel() } }

        try await waitUntil(timeout: 3) { mediaServer.activeConnectionCount > 0 }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertLessThanOrEqual(mediaServer.activeConnectionCount, CompanionMediaServer.maxConnections)

        // Idle connections are closed once the header deadline passes.
        try await waitUntil(timeout: CompanionMediaServer.headerTimeout + 3) {
            mediaServer.activeConnectionCount == 0
        }
    }

    // MARK: F-08: only local peers

    func testNetworkPolicyAcceptsOnlyLocalAddresses() {
        func host(_ string: String) -> NWEndpoint.Host { NWEndpoint.Host(string) }
        for local in ["127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.254", "192.168.1.20", "169.254.3.4",
                      "::1", "fe80::1", "fd12:3456::1", "::ffff:192.168.1.5"] {
            XCTAssertTrue(CompanionNetworkPolicy.isLocalHost(host(local)), local)
        }
        for remote in ["8.8.8.8", "172.32.0.1", "100.64.0.1", "203.0.113.9", "2001:4860:4860::8888", "::ffff:8.8.8.8"] {
            XCTAssertFalse(CompanionNetworkPolicy.isLocalHost(host(remote)), remote)
        }
    }
}

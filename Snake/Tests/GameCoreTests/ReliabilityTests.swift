import XCTest

@testable import Snakes

final class ReliabilityTests: XCTestCase {
    func testDuplicateAndExpiredRequests() {
        var replies = ReplyWindow()
        let response = Data([2])
        XCTAssertEqual(replies.lookup(7), .new)
        replies.commit(7, response: response)
        XCTAssertEqual(replies.lookup(7), .cached(response))
        replies.commit(1031, response: response)
        XCTAssertEqual(replies.lookup(7), .expired)
    }

    func testCatalogueEntriesExpireSeparately() {
        var directory = GameDirectory<Int>()
        let a = GameDirectory<Int>.Key(game: "A", master: Endpoint(address: "127.0.0.1", port: 10001))
        let b = GameDirectory<Int>.Key(game: "A", master: Endpoint(address: "127.0.0.1", port: 10002))
        let now = ContinuousClock.now
        directory.observe(1, key: a, at: now)
        directory.observe(2, key: b, at: now + .seconds(1))
        XCTAssertEqual(directory.active(at: now + .seconds(3)), [b: 2])
    }
}

private final class RecordingTransport: GameTransport {
    var sent: [(endpoint: Endpoint, bytes: Data)] = []
    func send(_ data: Data, to peer: Endpoint) throws { sent.append((peer, data)) }
    func announce(_ bytes: Data) -> [Error] { [] }
    func matchesLocalEndpoint(_ endpoint: Endpoint) -> Bool { true }
    func catalogueEndpoint(for endpoint: Endpoint) -> Endpoint { endpoint }
    func sourceAddress(toward peer: Endpoint) -> String? { nil }
}

final class SessionReliabilityTests: XCTestCase {
    typealias Wire = Snakes_V2_GameMessage
    private let endpoint = Endpoint(address: "127.0.0.1", port: 10001)
    private let transport = RecordingTransport()

    private func client() -> CourseSession {
        let session = CourseSession(gameName: "test", playerName: "B") { _ in }
        session.transport = transport
        session.server = endpoint
        return session
    }

    private func packet(_ number: Int64, _ type: Wire.OneOf_Type) -> Wire {
        var message = Wire()
        message.protocolVersion = Envelope.protocolVersion
        message.gameName = "test"
        message.msgSeq = number
        message.senderID = 1
        message.receiverID = 2
        message.type = type
        return message
    }

    private func snapshot(_ order: Int32, receiver: Int32 = 2) -> Wire {
        var state = Snakes_V2_GameState()
        state.stateOrder = order
        state.nextPlayerID = receiver + 1
        for id: Int32 in [1, receiver] {
            var player = Snakes_V2_GamePlayer()
            player.id = id
            player.name = id == 1 ? "A" : "B"
            player.role = id == 1 ? .master : .deputy
            player.status = .viewing
            player.score = 0
            if id == receiver {
                player.ipAddress = endpoint.address
                player.port = Int32(endpoint.port)
            }
            state.players.players.append(player)
        }
        var message = packet(Int64(order), .state(.init()))
        message.state.state = state
        message.receiverID = receiver
        return message
    }

    func testPingRetriesAndOnlyMatchingAckRefreshesConnection() throws {
        let session = client()
        session.playerID = 2
        session.masterID = 1
        session.lastOrder = 1
        session.config = .init()
        session.lastReceived = session.now
        session.maintainConnection()
        let number = try XCTUnwrap(session.requests.keys.first)
        XCTAssertTrue(session.requests[number]?.isPing == true)
        session.requests[number]?.lastSent = 0
        session.maintainConnection()
        XCTAssertEqual(transport.sent.count, 2)
        XCTAssertEqual(transport.sent.first?.bytes, transport.sent.last?.bytes)
        session.lastReceived = 0
        var error = Wire.ErrorMsg()
        error.requestSeq = number
        error.errorMessage = "unexpected"
        session.receive(try Envelope.encode(packet(42, .error(error))), from: endpoint)
        XCTAssertNotNil(session.requests[number])
        session.lastReceived = 0
        session.receive(try Envelope.encode(packet(number + 1, .ack(.init()))), from: endpoint)
        XCTAssertEqual(session.lastReceived, 0)
        session.receive(try Envelope.encode(packet(number, .ack(.init()))), from: endpoint)
        XCTAssertGreaterThan(session.lastReceived, 0)
        XCTAssertTrue(session.requests.isEmpty)
    }

    func testEarlyIdentityAndJoinRecovery() throws {
        let session = client()
        try session.join()
        let original = try XCTUnwrap(transport.sent.first)
        session.receive(try Envelope.encode(snapshot(10)), from: endpoint)
        session.receive(try Envelope.encode(snapshot(11, receiver: 3)), from: endpoint)
        XCTAssertEqual(session.earlyState?.receiverID, 2)
        var ack = packet(session.joinSequence, .ack(.init()))
        ack.receiverID = 3
        session.receive(try Envelope.encode(ack), from: endpoint)
        XCTAssertNil(session.playerID)
        XCTAssertNotNil(session.requests[session.joinSequence])
        let replacement = Endpoint(address: endpoint.address, port: 10002)
        var game = Snakes_V2_GameAnnouncement()
        game.gameName = "test"
        game.config = .init()
        game.players = .init()
        var announcement = Wire.AnnouncementMsg()
        announcement.games = [game]
        session.joinRecoveryUntil = session.now + 3000
        session.receiveRecoveryAnnouncement(try Envelope.encode(packet(50, .announcement(announcement))), from: replacement)
        XCTAssertEqual(transport.sent.last?.endpoint, replacement)
        XCTAssertEqual(transport.sent.last?.bytes, original.bytes)
        XCTAssertNil(session.earlyState)
        session.receive(try Envelope.encode(ack), from: replacement)
        XCTAssertEqual(session.playerID, 3)
    }

    func testDeputyAndLocalCommandsSurvivePromotion() throws {
        let session = client()
        session.masterID = 1
        session.playerID = 3
        session.lastOrder = 10
        var game = try Game(name: "test", width: 20, height: 20, reserve: 0, interval: 300)
        for name in ["A", "B", "C"] { _ = try game.join(name: name, playing: false) }
        game.players[3]?.body = [Cell(1, 1), Cell(0, 1)]
        game.players[3]?.heading = .right
        session.lastGame = game
        var role = Wire.NodeRoleChangeMsg()
        role.receiverRole = .deputy
        role.stateOrder = 11
        var assignment = packet(12, .nodeRoleChange(role))
        assignment.receiverID = 3
        session.receive(try Envelope.encode(assignment), from: endpoint)
        XCTAssertEqual(session.lastGame?.players[3]?.role, .deputy)
        XCTAssertEqual(session.lastGame?.players[2]?.role, .normal)
        var status = Wire.PlayerStatusChangeMsg()
        status.status = .playing
        try session.send(.playerStatusChange(status))
        var steer = Wire.SteerMsg()
        steer.direction = .right
        try session.send(.steer(steer))
        steer.direction = .up
        try session.send(.steer(steer))
        session.promote()
        let player = try XCTUnwrap(session.host?.game.players[3])
        XCTAssertEqual(player.role, .master)
        XCTAssertEqual(player.body.count, 2)
        XCTAssertEqual(player.command?.1, .up)
    }

    func testPromotionAppliesPendingViewingRequest() throws {
        let session = client()
        session.masterID = 1
        session.playerID = 2
        session.lastOrder = 10
        var game = try Game(name: "test", width: 20, height: 20, reserve: 0, interval: 300)
        _ = try game.join(name: "A", playing: false)
        _ = try game.join(name: "B", playing: true)
        session.lastGame = game
        var status = Wire.PlayerStatusChangeMsg()
        status.status = .viewing
        try session.send(.playerStatusChange(status))
        session.promote()
        XCTAssertTrue(session.host?.game.players[2]?.body.isEmpty == true)
    }

    func testExpiredStatusIsResolvedByState() throws {
        let session = client()
        session.playerID = 2
        session.masterID = 1
        session.config = .init()
        var status = Wire.PlayerStatusChangeMsg()
        status.status = .viewing
        let seq = try session.send(.playerStatusChange(status))
        session.sequence = seq + ReplyWindow.windowSize - 1
        try session.send(.ping(.init()))
        XCTAssertNil(session.requests[seq])
        XCTAssertEqual(session.uncertainStatus, .viewing)
        session.receive(try Envelope.encode(snapshot(3)), from: endpoint)
        XCTAssertNil(session.uncertainStatus)
        XCTAssertTrue(session.lastGame?.players[2]?.body.isEmpty == true)
    }

    func testRejectedJoinsRetryIndependently() throws {
        var game = try Game(name: "test", width: 20, height: 20, reserve: 0, interval: 300)
        for id in 1...GameRules.maxParticipants { _ = try game.join(name: String(id), playing: false) }
        let host = LANHost(game: game, id: 1, transport: transport, now: 0,
                           notify: { _ in }, stop: { XCTFail($0) })
        var join = Wire.JoinMsg()
        join.playerName = "extra"
        join.gameName = game.name
        join.requestedStatus = .viewing
        for number: Int64 in [30, 31] {
            var request = packet(number, .join(join))
            request.clearSenderID()
            request.clearReceiverID()
            host.receive(request, from: endpoint, now: 0)
        }
        XCTAssertEqual(transport.sent.count, 2)
        let first = try Envelope.decode(transport.sent[0].bytes)
        let second = transport.sent[1].bytes
        var ack = packet(first.msgSeq, .ack(.init()))
        ack.clearSenderID()
        ack.receiverID = 1
        host.receive(ack, from: endpoint, now: 10)
        host.tick(now: 101)
        XCTAssertEqual(transport.sent.count, 3)
        XCTAssertEqual(transport.sent.last?.bytes, second)
    }

    func testAckAndCachedAckPostponePing() throws {
        var game = try Game(name: "test", width: 20, height: 20, reserve: 0, interval: 300)
        for name in ["A", "B"] { _ = try game.join(name: name, playing: false) }
        let host = LANHost(game: game, id: 1, addresses: [2: endpoint], transport: transport,
                           now: 0, notify: { _ in }, stop: { XCTFail($0) })
        var ping = packet(7, .ping(.init()))
        ping.senderID = 2
        ping.receiverID = 1
        host.receive(ping, from: endpoint, now: 80)
        host.tick(now: 101)
        XCTAssertEqual(transport.sent.count, 1)
        host.receive(ping, from: endpoint, now: 160)
        host.tick(now: 181)
        XCTAssertEqual(transport.sent.count, 2)
        host.tick(now: 260)
        XCTAssertEqual(transport.sent.count, 3)
    }

    func testHandoffHasRoomAfterManyRejectedStatusChanges() throws {
        var game = try Game(name: "test", width: 40, height: 40, reserve: 0, interval: 300)
        for number in 1...5 {
            _ = try game.join(name: String(number), playing: number != 2)
        }
        let host = LANHost(game: game, id: 1, addresses: [2: endpoint], transport: transport,
                           now: 0, notify: { _ in }, stop: { XCTFail($0) })
        var change = Wire.PlayerStatusChangeMsg()
        change.status = .playing
        for number: Int64 in 1...70 {
            var request = packet(number, .playerStatusChange(change))
            request.senderID = 2
            request.receiverID = 1
            host.receive(request, from: endpoint, now: 1)
        }
        host.leave(now: 2)
        let snapshot = try Envelope.decode(XCTUnwrap(transport.sent.last).bytes)
        guard case .state = snapshot.type else { return XCTFail("Нет State для DEPUTY") }
        var ack = packet(snapshot.msgSeq, .ack(.init()))
        ack.senderID = 2
        ack.receiverID = 1
        host.receive(ack, from: endpoint, now: 3)
        let role = try Envelope.decode(XCTUnwrap(transport.sent.last).bytes)
        XCTAssertEqual(role.nodeRoleChange.receiverRole, .master)
        XCTAssertLessThanOrEqual(transport.sent.count, 64)
    }

    func testDeferredRolesAfterQueueFills() throws {
        var game = try Game(name: "test", width: 20, height: 20, reserve: 0, interval: 300)
        for name in ["A", "B"] { _ = try game.join(name: name, playing: false) }
        let host = LANHost(game: game, id: 1, addresses: [2: endpoint], transport: transport,
                           now: 0, pendingLimit: 1, notify: { _ in }, stop: { XCTFail($0) })
        host.start(now: 0, inherited: true)
        host.tick(now: 10)
        XCTAssertEqual(transport.sent.count, 1)
        var last = try Envelope.decode(XCTUnwrap(transport.sent.last).bytes)
        guard case .state = last.type else { return XCTFail("Ожидался первый State") }
        for time: UInt64 in [20, 40] {
            var ack = packet(last.msgSeq, .ack(.init()))
            ack.senderID = 2
            ack.receiverID = 1
            host.receive(ack, from: endpoint, now: time)
            host.tick(now: time + 1)
            let next = try Envelope.decode(XCTUnwrap(transport.sent.last).bytes)
            guard case let .nodeRoleChange(role) = next.type else { return XCTFail("Потеряна смена роли") }
            XCTAssertGreaterThan(next.msgSeq, last.msgSeq)
            if time == 20 { XCTAssertEqual(role.senderRole, .master) }
            else { XCTAssertEqual(role.receiverRole, .deputy) }
            last = next
        }
        XCTAssertEqual(transport.sent.count, 3)
    }
}

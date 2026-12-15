import Foundation

private enum Constants {
    static let validPeerPorts: ClosedRange<Int32> = 1...Int32(UInt16.max)
    static let ipv4Octets = 4
}

extension CourseSession {

    static func validConfig(_ config: Snakes_V2_GameConfig) -> Bool {
        GameRules.boardDimension.contains(Int(config.width)) && GameRules.boardDimension.contains(Int(config.height))
            && GameRules.foodReserve.contains(Int(config.foodStatic)) && GameRules.turnIntervalMs.contains(Int(config.stateDelayMs))
    }

    func applyDeputyRole(to game: inout Game, id: Int) {
        for other in game.players.keys where game.players[other]?.role == .deputy {
            game.players[other]?.role = .normal
        }
        game.players[id]?.role = .deputy
    }

    func publish() {
        guard let config, let playerID, let bufferedState else { return }
        self.bufferedState = nil
        let state = bufferedState.state

        guard var game = makeGame(config: config, state: state),
              game.players[Int(playerID)] != nil else { return }

        guard state.players.players.filter({ $0.role == .master }).count == 1,
              state.players.players.filter({ $0.role == .deputy }).count == (game.players.count > 1 ? 1 : 0),
              masterID == state.players.players.first(where: { $0.role == .master })?.id else { return }

        var newAddresses: [Int: Endpoint] = [:]

        for player in state.players.players {
            let id = Int(player.id)

            if player.id == masterID {
                guard !player.hasIpAddress, !player.hasPort else { return }
                newAddresses[id] = server
            } else {
                guard player.hasIpAddress, player.hasPort, Constants.validPeerPorts.contains(player.port),
                      Self.validIPv4(player.ipAddress) else { return }
                //loopback в снимке указывает на компьютер отправившего его ведущего.
                var address = player.ipAddress
                if address == UDPTransport.loopbackAddress, let server {
                    address = server.address
                }
                newAddresses[id] = Endpoint(address: address, port: UInt16(player.port))
            }
        }

        addresses = newAddresses
        types = Dictionary(uniqueKeysWithValues: state.players.players.map { (Int($0.id), $0.type) })
        if let deputyOrder, state.stateOrder < deputyOrder {
            applyDeputyRole(to: &game, id: Int(playerID))
        } else {
            deputyOrder = nil
        }
        if let requested = uncertainStatus {
            uncertainStatus = nil
            let playing = game.players[Int(playerID)]?.body.isEmpty == false
            if playing != (requested == .playing) {
                notify(.notice("Смена статуса не подтверждена. Текущий статус — \(playing ? "играю" : "смотрю")."))
            }
        }
        lastGame = game
        lastOrder = state.stateOrder
        notify(.snapshot(game, Int(playerID)))
    }

    static func validIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)

        return parts.count == Constants.ipv4Octets && parts.allSatisfy { part in
            guard let number = UInt8(part) else { return false }
            return String(number) == part
        }
    }

    //преобразование protobuf в Game
    func makeGame(config: Snakes_V2_GameConfig, state: Snakes_V2_GameState) -> Game? {
        guard (1...GameRules.maxParticipants).contains(state.players.players.count), state.snakes.count <= GameRules.maxSnakes,
              state.foods.count <= Int(config.foodStatic) + GameRules.maxSnakes,
              var game = try? Game(name: gameName, width: Int(config.width), height: Int(config.height),
                                   reserve: Int(config.foodStatic), interval: Int(config.stateDelayMs))
        else { return nil }

        func cell(_ coord: Snakes_V2_GameState.Coord) -> Cell? {
            guard (0..<game.width).contains(Int(coord.x)), (0..<game.height).contains(Int(coord.y))
            else { return nil }

            return Cell(Int(coord.x), Int(coord.y))
        }

        game.nextID = Int(state.nextPlayerID)

        for player in state.players.players {
            let id = Int(player.id)

            guard id > 0, state.nextPlayerID > player.id, player.score >= 0,
                  GameRules.playerNameBytes.contains(player.name.utf8.count), game.players[id] == nil else { return nil }

            let role: Role

            switch player.role {
            case .master: role = .master
            case .deputy: role = .deputy
            case .normal: role = .normal
            }

            game.players[id] = Participant(name: player.name, role: role, score: Int(player.score),
                                           growthCheat: player.hasGrowthCheat ? player.growthCheat : nil)
        }

        var occupied = Set<Cell>()

        for snake in state.snakes {
            let id = Int(snake.playerID)

            guard (GameRules.minSnakeLength...GameRules.maxSnakeLength).contains(snake.points.count), let head = cell(snake.points[0]),
                  var player = game.players[id], player.body.isEmpty, occupied.insert(head).inserted
            else { return nil }

            var tail = head
            player.heading = LANHost.direction(snake.headDirection)
            player.body.append(head)

            for point in snake.points.dropFirst() {
                let x = Int(point.x), y = Int(point.y)

                guard (x == 0) != (y == 0), player.body.count + abs(x) + abs(y) <= GameRules.maxSnakeLength else { return nil }

                for _ in 0..<(abs(x) + abs(y)) {
                    tail = game.offset(tail, x.signum(), y.signum())
                    guard occupied.insert(tail).inserted else { return nil }
                    player.body.append(tail)
                }
            }

            game.players[id] = player
        }

        for player in state.players.players {
            guard (player.status == .playing) == !(game.players[Int(player.id)]?.body.isEmpty ?? true)
            else { return nil }
        }

        for coord in state.foods {
            guard let food = cell(coord), occupied.insert(food).inserted else { return nil }
            game.food.insert(food)
        }

        return game
    }
}

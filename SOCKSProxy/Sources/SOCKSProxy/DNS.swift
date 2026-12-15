import Foundation

struct DNS {
    static let headerSize = 12
    private static let typeA = 1
    private static let typeCNAME = 5
    private static let internetClass = 1
    private static let recursionDesired: UInt16 = 0x0100
    private static let maxLabelLength = 63
    private static let maxNameLength = 255
    private static let maxNameReadSteps = 128
    private static let byteBase = 256

    static func makeQuery(id: UInt16, name: String) throws -> [UInt8] {
        var packet: [UInt8] = []
        appendUInt16(id, to: &packet)
        appendUInt16(recursionDesired, to: &packet) //флаг RD - Recursion Desired, найти ответ, если его нет в кэше
        appendUInt16(1, to: &packet)      //1 вопрос
        appendUInt16(0, to: &packet)      //0 ответов
        appendUInt16(0, to: &packet)      //нет авторитетных серверов
        appendUInt16(0, to: &packet)      //нет доп записей

        var domainName = name
        if domainName.hasSuffix(".") {
            domainName.removeLast()
        }
        guard !domainName.isEmpty else {
            throw ProxyError("Пустое имя DNS")
        }

        let nameParts = domainName.split(separator: ".", omittingEmptySubsequences: false)
        var nameLength = 1
        for part in nameParts {
            let bytes = Array(part.utf8)
            guard !bytes.isEmpty else {
                throw ProxyError("Пустая DNS-метка")
            }
            guard bytes.count <= maxLabelLength else {
                throw ProxyError("Слишком длинная DNS-метка")
            }
            guard bytes.allSatisfy({ $0 > 32 && $0 < 127 }) else {
                throw ProxyError("DNS-имя должно быть в ASCII/punycode")
            }
            nameLength += bytes.count + 1
            packet.append(UInt8(bytes.count))
            packet.append(contentsOf: bytes)
        }
        guard nameLength <= maxNameLength else {
            throw ProxyError("Слишком длинное имя DNS")
        }

        packet.append(0)
        appendUInt16(UInt16(typeA), to: &packet)
        appendUInt16(UInt16(internetClass), to: &packet)
        return packet
    }

    private static func appendUInt16(_ value: UInt16, to packet: inout [UInt8]) {
        packet.append(UInt8(value / UInt16(byteBase)))
        packet.append(UInt8(value % UInt16(byteBase)))
    }

    static func readUInt16<Bytes: RandomAccessCollection>(_ packet: Bytes, at position: Int) -> Int where Bytes.Element == UInt8, Bytes.Index == Int {
        let highByte = Int(packet[position])
        let lowByte = Int(packet[position + 1])
        return highByte * byteBase + lowByte
    }

    private enum ParseError: Error {
        case truncated
        case invalidNameBounds
    }

    private static func readName<Bytes: RandomAccessCollection>(_ packet: Bytes, cursor: inout Int,
                                                                end: Int? = nil) throws -> [String] where Bytes.Element == UInt8, Bytes.Index == Int {
        var position = cursor
        var positionAfterPointer: Int?
        var nameParts: [String] = []
        var visitedPositions = Set<Int>()
        var nameLength = 0

        func checkBounds(_ offset: Int) throws {
            if positionAfterPointer == nil && end == nil {
                guard offset <= packet.count else { throw ParseError.truncated }
            } else {
                let limit = positionAfterPointer == nil ? (end ?? packet.count) : packet.count
                guard offset <= limit else { throw ParseError.invalidNameBounds }
            }
        }

        while true {
            try checkBounds(position + 1)
            guard visitedPositions.insert(position).inserted else {
                throw ProxyError("Циклическая ссылка в DNS-имени")
            }
            guard visitedPositions.count <= maxNameReadSteps else {
                throw ProxyError("Слишком много переходов при чтении DNS-имени")
            }

            let firstByte = Int(packet[position])
            if firstByte == 0 {
                cursor = positionAfterPointer ?? (position + 1)
                return nameParts
            }

            let isPointer = (firstByte & 0xC0) == 0xC0 //ссылка
            if isPointer {
                try checkBounds(position + 2)
                if positionAfterPointer == nil {
                    positionAfterPointer = position + 2
                }
                let highBits = firstByte & 0x3F
                let lowByte = Int(packet[position + 1])
                let target = highBits * byteBase + lowByte
                guard target >= headerSize && target < position else { throw ParseError.invalidNameBounds }
                position = target
                continue
            }

            let partLength = firstByte
            guard partLength <= maxLabelLength else {
                throw ProxyError("Некорректная длина DNS-метки")
            }
            let partStart = position + 1
            let partEnd = partStart + partLength
            try checkBounds(partEnd)
            nameLength += partLength + 1
            guard nameLength < maxNameLength else {
                throw ProxyError("Слишком длинное имя DNS")
            }
            guard let part = String(bytes: packet[partStart..<partEnd], encoding: .ascii) else {
                throw ProxyError("Некорректные символы DNS-имени")
            }
            nameParts.append(part.lowercased())
            position = partEnd
        }
    }

    enum Reply {
        case addresses([[UInt8]])
        case failure
    }
    // nil повреждённый пакет, failure ответ не дал подходящего адреса
    static func parseResponse<Bytes: RandomAccessCollection>(_ packet: Bytes, expected: String) -> Reply? where Bytes.Element == UInt8, Bytes.Index == Int {
        guard packet.count >= headerSize else { return nil }
        let isResponse = (packet[2] & 0x80) != 0
        let operationCode = packet[2] & 0x78
        guard isResponse else { return nil }
        guard operationCode == 0 else { return nil }
        guard readUInt16(packet, at: 4) == 1 else { return nil }

        do {
            var cursor = headerSize
            let questionName = try readName(packet, cursor: &cursor)
            let domain = expected.hasSuffix(".") ? String(expected.dropLast()) : expected
            let expectedName = domain.lowercased().split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard questionName == expectedName else { return nil }
            guard cursor + 4 <= packet.count else { return nil }
            guard readUInt16(packet, at: cursor) == typeA else { return nil }
            guard readUInt16(packet, at: cursor + 2) == internetClass else { return nil }
            cursor += 4

            let responseCode = packet[3] & 0x0F
            if responseCode != 0 { return .failure }

            let answerCount = readUInt16(packet, at: 6)
            let isTruncated = (packet[2] & 0x02) != 0 //TC - усеченный ответ
            var aliases: [[String]: [String]] = [:]
            var addresses: [[String]: [[UInt8]]] = [:]

            for _ in 0..<answerCount {
                do {
                    let ownerName = try readName(packet, cursor: &cursor)
                    //тип 2, класс 2, TTL 4, длина данных 2
                    guard cursor + 10 <= packet.count else {
                        throw ParseError.truncated
                    }
                    let recordType = readUInt16(packet, at: cursor)
                    let recordClass = readUInt16(packet, at: cursor + 2)
                    let dataLength = readUInt16(packet, at: cursor + 8)
                    cursor += 10
                    if recordClass == internetClass && recordType == typeA && dataLength != 4 {
                        return nil
                    }
                    let dataEnd = cursor + dataLength
                    guard dataEnd <= packet.count else {
                        throw ParseError.truncated
                    }

                    if recordClass == internetClass {
                        if recordType == typeA {
                            guard aliases[ownerName] == nil else { return nil }
                            addresses[ownerName, default: []].append(Array(packet[cursor..<dataEnd]))
                        }
                        if recordType == typeCNAME {
                            guard addresses[ownerName] == nil else { return nil }
                            var aliasCursor = cursor
                            let aliasName = try readName(packet, cursor: &aliasCursor, end: dataEnd)
                            guard aliasCursor == dataEnd else {
                                throw ProxyError("Некорректная длина CNAME")
                            }
                            if let previous = aliases[ownerName], previous != aliasName {
                                return nil
                            }
                            aliases[ownerName] = aliasName
                        }
                    }
                    cursor = dataEnd
                } catch ParseError.truncated where isTruncated {
                    break
                }
            }

            var currentName = expectedName
            var visitedNames = Set<[String]>()
            while visitedNames.insert(currentName).inserted {
                if let ips = addresses[currentName] {
                    return .addresses(ips)
                }
                guard let aliasName = aliases[currentName] else { break }
                currentName = aliasName
            }
            return .failure
        } catch {
            return nil
        }
    }
}

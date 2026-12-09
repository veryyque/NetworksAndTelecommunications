import Foundation

//хранение ответов на уже обработанные сообщ и обнаружение повторов
struct ReplyWindow {
    static let windowSize: Int64 = 1024
    enum Lookup: Equatable {
        case new
        case cached(Data)
        case expired
    }
    private var highest: Int64 = -1
    private var replies: [Int64: Data] = [:]
    func lookup(_ sequence: Int64) -> Lookup {
        guard sequence >= max(0, highest - (Self.windowSize - 1)) else { return .expired }
        if let response = replies[sequence] {
            return .cached(response)
        } else {
            return .new
        }
    }
    mutating func commit(_ sequence: Int64, response: Data) {
        guard lookup(sequence) == .new else { return }
        highest = max(highest, sequence)
        replies = replies.filter { $0.key >= highest - (Self.windowSize - 1) }
        replies[sequence] = response
    }
}

enum DiscoveryTiming {
    static let announcementLifetime: Duration = .seconds(3)
}

//каталог игр
struct GameDirectory<Announcement> {
    struct Key: Hashable {
        let game: String
        let master: Endpoint
    }
    private var entries: [Key: (ContinuousClock.Instant, Announcement)] = [:]
    mutating func observe(_ value: Announcement, key: Key, at now: ContinuousClock.Instant) {
        entries[key] = (now, value)
    }
    mutating func remove(_ key: Key) { entries.removeValue(forKey: key) }

    mutating func active(at now: ContinuousClock.Instant) -> [Key: Announcement] {
        entries = entries.filter { now - $0.value.0 < DiscoveryTiming.announcementLifetime }
        return entries.mapValues { $0.1 }
    }
}

import Foundation

/// Files that arrived on this Mac. The app writes the list and the command line tool reads it.
struct Received: Codable, Identifiable {
    let id: String
    let from: String
    let time: Date
    /// What was sent: files, and folders as a whole.
    let paths: [String]
    let bytes: Int64

    private static let file = Environment.folder.appending(path: "received.json")

    /// Newest first.
    static func all() -> [Received] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([Received].self, from: Data(contentsOf: file))) ?? []
    }

    static func add(_ entry: Received) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do { try encoder.encode(([entry] + all()).prefix(100).map { $0 }).write(to: file, options: .atomic) } catch {
            NSLog("Could not save the list of received files: \(error)")
        }
    }
}

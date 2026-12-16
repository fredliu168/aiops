import Foundation

struct ChatEvent: Decodable {
    let type: String
    let name: String?
    let text: String?
    let message: String?
}

struct ChatTurn: Identifiable {
    enum Role: String { case user, assistant }
    let id = UUID()
    let role: Role
    let text: String

    // Retain complete exchanges and the new question within the server's UTF-8 budget.
    static func context(_ turns: [Self]) throws -> ArraySlice<Self> {
        guard let question = turns.last, question.role == .user, !question.text.isEmpty,
              question.text.utf8.count <= 65536 else {
            throw PadError.remote("请输入问题，内容最多 64 KiB。")
        }
        var start = turns.count - 1
        var remaining = 65536 - question.text.utf8.count
        while start >= 2, turns.count - start < 23 {
            let size = turns[start - 2].text.utf8.count + turns[start - 1].text.utf8.count
            guard size <= remaining else { break }
            remaining -= size
            start -= 2
        }
        return turns[start...]
    }
}

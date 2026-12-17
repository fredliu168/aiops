import Foundation

struct Workspace: Identifiable {
    let id = UUID()
    let api: PadAPI?
    let initial: HostStatus?
    let name: String
    var desktop = DesktopState(.overview)

    var title: String {
        guard let api else { return "离线演示" }
        return name.isEmpty ? api.base.absoluteString : name
    }

    var menuLabel: String {
        guard let api, !name.isEmpty else { return title }
        return "\(title) · \(api.base.absoluteString)"
    }
}

// A nil selection displays the connection window without tearing down the
// open workspaces. Window identity belongs to a session, never to its URL.
struct ServerSessions {
    private(set) var items: [Workspace] = []
    private(set) var selection: UUID?
    private var connection = DesktopState(.connect)

    private var index: Int? { items.firstIndex { $0.id == selection } }
    var current: Workspace? { index.map { items[$0] } }

    var desktop: DesktopState {
        get { current?.desktop ?? connection }
        set {
            if let index { items[index].desktop = newValue }
            else { connection = newValue }
        }
    }

    mutating func showConnection() {
        selection = nil
        connection = DesktopState(.connect)
    }

    mutating func select(_ workspace: Workspace) {
        if items.contains(where: { $0.id == workspace.id }) {
            selection = workspace.id
        }
    }

    mutating func open(_ workspace: Workspace) {
        if let existing = items.first(where: { $0.api?.base == workspace.api?.base }) {
            selection = existing.id
            return
        }
        items.append(workspace)
        selection = workspace.id
    }

    mutating func disconnect() {
        guard let index else { return }
        let closed = items.remove(at: index)
        closed.api?.close()
        selection = items.last?.id
        if selection == nil { showConnection() }
    }
}

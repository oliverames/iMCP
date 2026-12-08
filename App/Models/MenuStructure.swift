import Foundation

/// The commands in the menu bar menu that run an action.
enum MenuAction: String, CaseIterable, Equatable {
    case settings
    case checkForUpdates
    case about
    case quit

    var title: String {
        switch self {
        case .settings: "Settings…"
        case .checkForUpdates: "Check for Updates…"
        case .about: "About iMCP Pro"
        case .quit: "Quit iMCP Pro"
        }
    }
}

/// A service as a checkable menu item.
struct MenuServiceItem: Equatable, Identifiable {
    let id: String
    let name: String
    let symbol: String
    let isOn: Bool
}

/// A group of menu items. The menu draws a separator between groups.
enum MenuSection: Equatable {
    /// The "Let AI Apps Connect" switch, and status lines under it.
    case server(isOn: Bool, status: [String])
    /// The services, under a "Services" header. Not shown while the server is off.
    case services(items: [MenuServiceItem])
    /// One row that opens the recent tool calls in a flyout beside the menu while the pointer is over it.
    case activity
    case actions([MenuAction])
}

/// What the menu bar menu contains, built from the app's state so that tests can check it.
///
/// This only decides which items appear, and in which groups; ``ContentView`` draws them.
enum MenuStructure {
    static func make(
        isServerEnabled: Bool,
        services: [MenuServiceItem],
        status: [String]
    ) -> [MenuSection] {
        var sections: [MenuSection] = [
            .server(isOn: isServerEnabled, status: isServerEnabled ? status : [])
        ]
        if isServerEnabled { sections.append(.services(items: services)) }
        return sections + [
            .activity,
            .actions([.settings, .checkForUpdates, .about]),
            .actions([.quit]),
        ]
    }
}

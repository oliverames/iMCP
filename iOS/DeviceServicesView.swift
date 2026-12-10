import SwiftUI
import UIKit

extension MobileDomain {
    /// The SF Symbol that stands for the service, as on the Mac.
    var symbolName: String {
        switch self {
        case .health: return "heart.fill"
        case .alarms: return "alarm.fill"
        case .device: return "battery.75percent"
        case .contacts: return "person.crop.circle.fill"
        case .location: return "location.fill"
        case .calendar: return "calendar"
        case .reminders: return "list.bullet"
        case .home: return "house.fill"
        }
    }

    /// The service's color, as on the Mac.
    var tint: Color {
        switch self {
        case .health: return .pink
        case .alarms: return .orange
        case .device: return .yellow
        case .contacts: return .brown
        case .location: return .blue
        case .calendar: return .red
        case .reminders: return .orange
        case .home: return .orange
        }
    }
}

/// What this device shares with the Mac, and what it keeps for itself: one row
/// per service, like the Mac app's Services list. The Mac's own data already
/// covers Contacts, Location, Calendar, Reminders, and Home, so those stay
/// under "On This iPhone" as a fallback for when the Macs can't answer.
struct DeviceServicesView: View {
    // Each row reads its own state when the list appears again.
    @State private var generation = 0

    var body: some View {
        List {
            Section {
                ForEach(MobileDomain.allCases.filter(\.sharedWithMac), id: \.self) { domain in
                    NavigationLink(value: domain) {
                        DeviceServiceRow(domain: domain)
                    }
                }
            } header: {
                Text("Shared with Your Mac")
            } footer: {
                Text(
                    "AI apps you approve on your Mac can use what you turn on here."
                )
            }
            Section {
                ForEach(MobileDomain.allCases.filter { !$0.sharedWithMac }, id: \.self) { domain in
                    NavigationLink(value: domain) {
                        DeviceServiceRow(domain: domain)
                    }
                }
            } header: {
                Text("On This iPhone")
            } footer: {
                Text(
                    "Your Mac already has its own contacts, calendar, reminders, Home, and location. These let an AI app reach this iPhone for them when your Macs can't answer. This iPhone's location is preferred over your Mac's."
                )
            }
        }
        .id(generation)
        .navigationTitle(UIDevice.current.model)
        .navigationDestination(for: MobileDomain.self) { DeviceServiceView(domain: $0) }
        .onAppear { generation += 1 }
    }
}

private struct DeviceServiceRow: View {
    let domain: MobileDomain

    var body: some View {
        let isOn = PhoneSettings.isEnabled(domain)
        LabeledContent {
            Text(isOn ? "On" : "Off")
        } label: {
            RowLabel(title: domain.title, subtitle: subtitle(isOn: isOn)) {
                ServiceIcon(symbol: domain.symbolName, color: domain.tint, isOn: isOn)
            }
        }
    }

    private func subtitle(isOn: Bool) -> String? {
        guard domain.sharedWithMac, isOn, let date = PhoneSettings.lastSync(domain) else { return nil }
        return "Sent \(date.formatted(.relative(presentation: .named)))"
    }
}

/// A service's page, laid out like the Mac app's service panes: the header card with
/// the switch, then what the service holds.
struct DeviceServiceView: View {
    let domain: MobileDomain
    @State private var enabled: Bool
    @State private var confirming = false
    @State private var error: String?
    @State private var details: [String: Value] = [:]

    init(domain: MobileDomain) {
        self.domain = domain
        _enabled = State(initialValue: PhoneSettings.isEnabled(domain))
    }

    var body: some View {
        List {
            Section {
                ServiceHeader(
                    symbol: domain.symbolName,
                    color: domain.tint,
                    title: domain.title,
                    summary: domain.summary,
                    isOn: enabled
                ) {
                    Toggle(toggleLabel, isOn: toggle)
                        .labelsHidden()
                }
            } footer: {
                if let error {
                    Text(error).foregroundStyle(.red)
                } else {
                    Text(domain.disclosure)
                }
            }

            if enabled {
                Section {
                    if domain == .health {
                        NavigationLink {
                            HealthAccessView()
                        } label: {
                            RowLabel(title: "Health Data Access") {
                                SettingsIcon(symbol: "heart.text.square.fill", color: .pink)
                            }
                        }
                    } else if domain == .alarms {
                        NavigationLink {
                            AlarmListView()
                        } label: {
                            RowLabel(title: "Alarms and Timers") {
                                SettingsIcon(symbol: "timer", color: .orange)
                            }
                        }
                    } else if domain == .device {
                        NavigationLink {
                            DeviceStatusView()
                        } label: {
                            RowLabel(title: "Device Status") {
                                SettingsIcon(symbol: "battery.75percent", color: .yellow)
                            }
                        }
                    }
                    if domain.sharedWithMac, let date = PhoneSettings.lastSync(domain) {
                        LabeledContent("Last sent to your Mac") {
                            Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                        }
                    }
                } footer: {
                    if let note = details["note"]?.stringValue {
                        Text(note)
                    }
                }
            }
        }
        .navigationTitle(domain.title)
        .navigationBarTitleDisplayMode(.inline)
        .alert(confirmTitle, isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Turn On") { Task { await setEnabled(true) } }
        } message: {
            Text(domain.disclosure)
        }
        .task { await refresh() }
    }

    private var toggleLabel: String {
        domain.sharedWithMac ? "Share \(domain.title)" : "Turn on \(domain.title) on this iPhone"
    }

    private var confirmTitle: String {
        domain.sharedWithMac ? "Share \(domain.title) with your Mac?" : "Turn on \(domain.title) on this iPhone?"
    }

    private var toggle: Binding<Bool> {
        Binding(
            get: { enabled },
            set: { value in
                if value {
                    confirming = true
                } else {
                    Task { await setEnabled(false) }
                }
            }
        )
    }

    private func setEnabled(_ value: Bool) async {
        do {
            try await PhoneBackend.shared.setEnabled(domain, value)
            withAnimation { enabled = value }
            error = nil
        } catch {
            enabled = PhoneSettings.isEnabled(domain)
            self.error = error.localizedDescription
        }
        await refresh()
    }

    private func refresh() async {
        if case .object(let object) = await PhoneBackend.shared.services[domain]?.status() {
            details = object
        }
    }
}

extension MobileDomain {
    /// What the service does, in the header card. The Mac app says the same of its Health and Alarms services.
    var summary: String {
        switch self {
        case .health: return "Health samples, statistics, workouts, and clinical records."
        case .alarms: return "Alarms and timers that AI apps set on this device."
        case .device: return "Battery, Focus, motion activity, and location."
        case .contacts: return "Search, create, and update contacts on this device."
        case .location: return "This device's current location, and address conversion."
        case .calendar: return "View, create, update, and delete events on this device."
        case .reminders: return "View, create, update, and complete reminders on this device."
        case .home: return "Control homes, accessories, scenes, and automations from this device."
        }
    }
}

#Preview("Services") {
    NavigationStack { DeviceServicesView() }
}

#Preview("Health") {
    NavigationStack { DeviceServiceView(domain: .health) }
}

import CryptoKit
import Foundation
#if os(macOS)
    import SystemConfiguration
#endif

#if os(macOS)
    /// Instant local computer-name lookup backed by `SCDynamicStoreCopyComputerName`.
    /// Unlike `Host.current().localizedName`, this reads SystemConfiguration directly and
    /// never blocks `@MainActor` on DNS or mDNS resolution.
    enum LocalHostName {
        static let localizedName: String? = {
            if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty {
                return name
            }
            let host = ProcessInfo.processInfo.hostName
            return host.isEmpty ? nil : host
        }()
    }
#endif

/// Build-time dev bootstrap configuration sourced from `GeneratedBootstrapSecrets`.
///
/// Populated locally from the 1Password `Development` vault via
/// `Scripts/generate-bootstrap-secrets.sh`. When secrets are absent (e.g. CI),
/// `isConfigured` is `false` and all bootstrap helpers are no-ops.
///
/// The Mac is the source of truth for the phone's configuration: the phone connects once with
/// this bootstrap, receives a `MobileConfiguration` from the Mac, persists it, and from then on
/// ignores the bootstrap. It is a fallback for a phone that has learned nothing yet.
///
/// A build can omit the bootstrap entirely by defining the `IMCP_OMIT_BOOTSTRAP` compile-time
/// flag (`SWIFT_ACTIVE_COMPILATION_CONDITIONS = $(inherited) IMCP_OMIT_BOOTSTRAP`). Every
/// accessor then reports "not configured" and the build behaves like the upstream app,
/// which pairs with a QR code and learns everything from the Mac.
enum DevBootstrap {
    /// Whether this build carries the bootstrap. False when `IMCP_OMIT_BOOTSTRAP` is defined.
    static let isEnabled: Bool = {
        #if IMCP_OMIT_BOOTSTRAP
            return false
        #else
            return true
        #endif
    }()

    static let iosUnpairedDefaultsKey = "devBootstrap.iosUnpaired"
    static let macUnpairedDeviceIDsKey = "devBootstrap.macUnpairedDeviceIDs"
    static let macCloudflareSeededKey = "devBootstrap.macCloudflareSeeded"
    /// Set once a Mac that was seeded with the old hostname has moved to the bootstrap's current one.
    static let macCloudflareHostMigratedKey = "devBootstrap.macCloudflareHostMigrated.v2"
    /// Asks `CloudflareTunnelController` to replace its saved account with the bootstrap's `cert.pem`.
    static let macReplaceCloudflareAccountKey = "devBootstrap.replaceCloudflareAccount"
    static let macFailoverSeededKey = "devBootstrap.macFailoverSeeded"

    static var deviceID: String {
        DevBootstrapSecrets.mobileDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var deviceName: String {
        let name = DevBootstrapSecrets.mobileDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Oliver's iPhone" : name
    }

    static var deviceKeyData: Data? {
        guard let data = Data(base64Encoded: DevBootstrapSecrets.mobileDeviceKeyBase64), data.count >= 16 else {
            return nil
        }
        return data
    }

    static var deviceKey: SymmetricKey? {
        deviceKeyData.map(SymmetricKey.init(data:))
    }

    static var isConfigured: Bool {
        isEnabled && DevBootstrapSecrets.isConfigured && !deviceID.isEmpty && deviceKeyData != nil
    }

    static var macBonjourService: String {
        let trimmed = DevBootstrapSecrets.macBonjourService.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        #if os(macOS)
            return "iMCP on \(LocalHostName.localizedName ?? "Mac")"
        #else
            return "iMCP on MacBook Pro"
        #endif
    }

    static var tailnetHost: String? {
        let trimmed = DevBootstrapSecrets.tailnetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static var tailnetIP: String? {
        guard isEnabled else { return nil }
        let trimmed = DevBootstrapSecrets.tailnetIP.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static var tailnetMobilePort: UInt16 {
        DevBootstrapSecrets.tailnetMobilePort > 0
            ? DevBootstrapSecrets.tailnetMobilePort
            : MobileLink.defaultRemotePort
    }

    static var funnelMobileURL: String? {
        MobileLink.normalizedWebSocketURL(DevBootstrapSecrets.funnelMobileURL)
    }

    static var cloudflareHostname: String? {
        let trimmed = DevBootstrapSecrets.cloudflareHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static var cloudflareMobileURL: String? {
        MobileLink.normalizedWebSocketURL(DevBootstrapSecrets.cloudflareMobileURL)
    }

    static var cloudflareTunnelID: String? {
        let trimmed = DevBootstrapSecrets.cloudflareTunnelID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static var cloudflareTunnelName: String? {
        let trimmed = DevBootstrapSecrets.cloudflareTunnelName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static var cloudflareTunnelToken: String? {
        let trimmed = DevBootstrapSecrets.cloudflareTunnelToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The hostname that earlier bootstraps seeded, which a Mac moves off of once.
    static var cloudflareLegacyHostname: String? {
        let trimmed = DevBootstrapSecrets.cloudflareLegacyHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The hub's domain, under which each Mac also gets its own address, such as `imcp.dev`.
    static var cloudflareNodeDomain: String? {
        let trimmed = DevBootstrapSecrets.cloudflareNodeDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The node name (sanitized computer name) of the Mac that serves the shared hostname first.
    static var failoverPrimary: String? {
        let trimmed = DevBootstrapSecrets.failoverPrimary.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.lowercased()
    }

    /// The node name of the Mac that takes over while the primary is away.
    static var failoverFallback: String? {
        let trimmed = DevBootstrapSecrets.failoverFallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.lowercased()
    }

    static var failoverSecretBase64: String? {
        let trimmed = DevBootstrapSecrets.failoverSecretBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// This Mac's failover role and peer from the bootstrap, matched by node name.
    static func failoverAssignment(node: String) -> (role: String, peer: String)? {
        guard isEnabled, let primary = failoverPrimary, let fallback = failoverFallback, primary != fallback else {
            return nil
        }
        let node = node.lowercased()
        if node == primary { return ("primary", fallback) }
        if node == fallback { return ("fallback", primary) }
        return nil
    }

    static var cloudflareCertData: Data? {
        guard !DevBootstrapSecrets.cloudflareCertPEMBase64.isEmpty,
            let data = Data(base64Encoded: DevBootstrapSecrets.cloudflareCertPEMBase64),
            !data.isEmpty
        else {
            return nil
        }
        return data
    }

    // MARK: - Mac Bootstrap

    #if os(macOS)
        /// Seeds Cloudflare `cert.pem`, default Cloudflare hostname, mobile Cloudflare URL, and default
        /// services on Oliver's Mac dev builds if not already configured.
        /// It never turns on Approve automatically, which stays off for new installs; an install keeps the
        /// value it already has, including one an older bootstrap seeded.
        static func seedMacDefaultsAndCertIfNeeded(
            defaults: UserDefaults = .standard,
            containerCertURL: URL
        ) {
            guard isConfigured else { return }

            // The fallback Mac is reached through Cloudflare only; its own Tailscale node and Funnel stay off
            // (Funnel is granted only to the primary's node).
            if let node = LocalHostName.localizedName.flatMap(RemoteAccessServer.sanitizedHostname),
                failoverAssignment(node: node)?.role == "fallback"
            {
                if defaults.object(forKey: "remoteAccessEnabled") == nil {
                    defaults.set(false, forKey: "remoteAccessEnabled")
                }
                if defaults.object(forKey: "remoteAccessFunnelEnabled") == nil {
                    defaults.set(false, forKey: "remoteAccessFunnelEnabled")
                }
            }

            if let certData = cloudflareCertData,
                !FileManager.default.fileExists(atPath: containerCertURL.path)
            {
                let dir = containerCertURL.deletingLastPathComponent()
                try? FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try? certData.write(to: containerCertURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: containerCertURL.path)
            }

            if !defaults.bool(forKey: macCloudflareSeededKey) {
                if let host = cloudflareHostname,
                    (defaults.string(forKey: "cloudflareTunnelHostname") ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                {
                    defaults.set(host, forKey: "cloudflareTunnelHostname")
                }
                if let tunnelID = cloudflareTunnelID,
                    (defaults.string(forKey: "cloudflareTunnelID") ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                {
                    defaults.set(tunnelID, forKey: "cloudflareTunnelID")
                }
                if let tunnelName = cloudflareTunnelName,
                    (defaults.string(forKey: "cloudflareTunnelName") ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                {
                    defaults.set(tunnelName, forKey: "cloudflareTunnelName")
                }
                if defaults.object(forKey: "cloudflareTunnelEnabled") == nil, cloudflareHostname != nil {
                    defaults.set(true, forKey: "cloudflareTunnelEnabled")
                }
                if defaults.object(forKey: "remoteAccessEnabled") == nil {
                    defaults.set(true, forKey: "remoteAccessEnabled")
                }
                if defaults.object(forKey: "remoteAccessFunnelEnabled") == nil {
                    defaults.set(true, forKey: "remoteAccessFunnelEnabled")
                }
                for serviceKey in [
                    "alarmsEnabled",
                    "calendarEnabled",
                    "captureEnabled",
                    "contactsEnabled",
                    "deviceEnabled",
                    "filesEnabled",
                    "healthEnabled",
                    "locationEnabled",
                    "mailEnabled",
                    "mapsEnabled",
                    "messagesEnabled",
                    "musicEnabled",
                    "notesEnabled",
                    "phoneEnabled",
                    "remindersEnabled",
                    "shortcutsEnabled",
                    "utilitiesEnabled",
                    "voiceMemosEnabled",
                    "voicemailEnabled",
                    "weatherEnabled",
                    "writesEnabled.FilesService",
                    "writesEnabled.MessageService",
                    "writesEnabled.NotesService",
                    "writesEnabled.RemindersService",
                ] where defaults.object(forKey: serviceKey) == nil {
                    defaults.set(true, forKey: serviceKey)
                }
                if let cfMobile = cloudflareMobileURL,
                    (defaults.string(forKey: "mobileCloudflareURL") ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                {
                    defaults.set(cfMobile, forKey: "mobileCloudflareURL")
                }
                if let funnelMobile = funnelMobileURL,
                    (defaults.string(forKey: "mobileFunnelURL") ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                {
                    defaults.set(funnelMobile, forKey: "mobileFunnelURL")
                }
                if let tsHost = tailnetHost,
                    (defaults.string(forKey: "mobileTailnetHost") ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                {
                    defaults.set(tsHost, forKey: "mobileTailnetHost")
                }
                defaults.set(true, forKey: macCloudflareSeededKey)
                defaults.set(true, forKey: macCloudflareHostMigratedKey)
            }

            migrateLegacyCloudflareHostIfNeeded(defaults: defaults, containerCertURL: containerCertURL)

            if defaults.object(forKey: "remoteAccessEnabled") == nil {
                defaults.set(true, forKey: "remoteAccessEnabled")
                defaults.set(true, forKey: "remoteAccessFunnelEnabled")
            }
            if defaults.object(forKey: "notesEnabled") == nil {
                for serviceKey in [
                    "alarmsEnabled",
                    "calendarEnabled",
                    "captureEnabled",
                    "contactsEnabled",
                    "deviceEnabled",
                    "filesEnabled",
                    "healthEnabled",
                    "locationEnabled",
                    "mailEnabled",
                    "mapsEnabled",
                    "messagesEnabled",
                    "musicEnabled",
                    "notesEnabled",
                    "phoneEnabled",
                    "remindersEnabled",
                    "shortcutsEnabled",
                    "utilitiesEnabled",
                    "voiceMemosEnabled",
                    "voicemailEnabled",
                    "weatherEnabled",
                    "writesEnabled.FilesService",
                    "writesEnabled.MessageService",
                    "writesEnabled.NotesService",
                    "writesEnabled.RemindersService",
                ] where defaults.object(forKey: serviceKey) == nil {
                    defaults.set(true, forKey: serviceKey)
                }
            }
        }

        /// Moves a Mac that the old bootstrap seeded (or that has no hostname) to the bootstrap's current hostname,
        /// mobile URL, and Cloudflare account. A hostname the owner chose is left alone.
        static func migrateLegacyCloudflareHostIfNeeded(defaults: UserDefaults, containerCertURL: URL) {
            guard isConfigured, !defaults.bool(forKey: macCloudflareHostMigratedKey) else { return }
            defer { defaults.set(true, forKey: macCloudflareHostMigratedKey) }
            guard let host = cloudflareHostname else { return }
            let current = (defaults.string(forKey: "cloudflareTunnelHostname") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let legacy = cloudflareLegacyHostname?.lowercased()
            guard current.isEmpty || current == legacy, current != host.lowercased() else { return }

            defaults.set(host, forKey: "cloudflareTunnelHostname")
            defaults.removeObject(forKey: "cloudflareTunnelZoneID")
            // Connectors set up with the old address keep working until the owner moves them.
            if !current.isEmpty {
                var legacy = defaults.stringArray(forKey: "cloudflareLegacyHostnames") ?? []
                if !legacy.contains(current) { legacy.append(current) }
                defaults.set(legacy, forKey: "cloudflareLegacyHostnames")
            }
            let mobile = (defaults.string(forKey: "mobileCloudflareURL") ?? "").lowercased()
            if let cfMobile = cloudflareMobileURL,
                mobile.isEmpty || legacy.map({ mobile.contains($0) }) == true
            {
                defaults.set(cfMobile, forKey: "mobileCloudflareURL")
            }
            if let certData = cloudflareCertData {
                let dir = containerCertURL.deletingLastPathComponent()
                try? FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try? certData.write(to: containerCertURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: containerCertURL.path)
                defaults.set(true, forKey: macReplaceCloudflareAccountKey)
            }
        }

        /// Seeds this Mac's hub role, name, address domain, and hub key from the bootstrap, once.
        static func seedHubIfNeeded(defaults: UserDefaults, computerName: String?, saveKey: (String) -> Void) {
            guard isConfigured, !defaults.bool(forKey: macFailoverSeededKey) else { return }
            defer { defaults.set(true, forKey: macFailoverSeededKey) }
            guard let domain = cloudflareNodeDomain,
                let node = computerName.flatMap(RemoteAccessServer.sanitizedHostname),
                let assignment = failoverAssignment(node: node)
            else { return }
            if defaults.string(forKey: "failoverRole") == nil {
                defaults.set(assignment.role, forKey: "failoverRole")
            }
            if defaults.string(forKey: "failoverOwnNode") == nil {
                defaults.set(node, forKey: "failoverOwnNode")
            }
            if defaults.string(forKey: "failoverNodeDomain") == nil {
                defaults.set(domain, forKey: "failoverNodeDomain")
            }
            if let secret = failoverSecretBase64 { saveKey(secret) }
        }

        static func isMacDeviceUnpaired(_ id: String, defaults: UserDefaults = .standard) -> Bool {
            let unpaired = defaults.stringArray(forKey: macUnpairedDeviceIDsKey) ?? []
            return unpaired.contains(id)
        }

        static func markMacDeviceUnpaired(_ id: String, defaults: UserDefaults = .standard) {
            var unpaired = defaults.stringArray(forKey: macUnpairedDeviceIDsKey) ?? []
            if !unpaired.contains(id) {
                unpaired.append(id)
                defaults.set(unpaired, forKey: macUnpairedDeviceIDsKey)
            }
        }

        /// Seeds the pre-paired `(deviceID, deviceName, key)` into the Mac's pairing store if absent and not unpaired.
        static func seedMacPairingIfNeeded(
            defaults: UserDefaults = .standard,
            existingDeviceIDs: () -> [String],
            existingKey: (String) -> SymmetricKey?,
            save: (String, String, SymmetricKey) throws -> Void
        ) {
            guard isConfigured, let key = deviceKey else { return }
            guard !isMacDeviceUnpaired(deviceID, defaults: defaults) else { return }
            if existingDeviceIDs().contains(deviceID), existingKey(deviceID) != nil {
                return
            }
            try? save(deviceID, deviceName, key)
        }
    #endif
}

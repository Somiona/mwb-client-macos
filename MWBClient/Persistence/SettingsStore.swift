import Foundation
import Observation
import Security

enum EasyMouse: String, CaseIterable, Codable { case enabled, control, shift, disabled }

enum PairingMode: String, Codable {
    case host, join
}

struct TargetComputer: Equatable {
    var address = ""
    var securityKey = ""

    var normalized: Self {
        Self(
            address: address.trimmingCharacters(in: .whitespacesAndNewlines),
            securityKey: securityKey.filter { !$0.isWhitespace })
    }

    var problem: String? {
        if address.isEmpty || securityKey.isEmpty {
            return "Use the details shown in PowerToys on the other computer."
        }
        if address.contains(where: \.isWhitespace) { return "Enter one hostname or IP address." }
        if !MWBCrypto.validKey(securityKey) { return "Enter the full security key (at least 16 characters)." }
        return nil
    }
}

struct Preferences: Codable, Equatable {
    var name = String((ProcessInfo.processInfo.hostName.split(separator: ".").first ?? "Mac").prefix(32))
    var id = MachineID.random().rawValue
    var lastMode: PairingMode?
    var targetAddress: String?
    var hostLayout: Layout?
    var targetLayout: Layout?
    var clipboard = ClipboardPolicy()
    var autoConnect = false
    var startAtLogin = false
    var showInMenuBar = true
    var hideDockIcon = true
    var checkForUpdates = true
    var showStatus = false
    var debugLogging = false
    private var savedProtocol: WireProtocol?
    var sameSubnet = false
    var reverseDNS = false
    var mappings = ""
    var relative = true
    private var savedInput: InputOptions?
    var blockCorners = false
    var hideCursor = true
    var drawCursor = false
    var blockScreenSaver = true
    var easyMouse = EasyMouse.enabled
    var blockFullscreen = true
    var fullscreenExceptions = ""
    var shortcuts = Shortcuts()

    var local: Machine { Machine(id: MachineID(rawValue: id), name: name) }

    var wireProtocol: WireProtocol { savedProtocol ?? .authenticated }

    var useLegacyProtocol: Bool {
        get { wireProtocol == .legacy }
        set { savedProtocol = newValue ? .legacy : .authenticated }
    }

    var input: InputOptions {
        get { savedInput ?? InputOptions() }
        set { savedInput = newValue }
    }

    var layout: Layout {
        get { (lastMode == .join ? targetLayout : hostLayout) ?? Layout([name]) }
        set {
            if lastMode == .join { targetLayout = newValue } else { hostLayout = newValue }
        }
    }

    var network: NetworkPolicy {
        NetworkPolicy(sameSubnet: sameSubnet, reverseDNS: reverseDNS, mappings: mappings)
    }
}

struct InputOptions: Codable, Equatable {
    var keyboardLayout: KeyboardLayout?
    var swapOptionCommand = false
    var invertRemoteScroll = false
}

struct Shortcuts: Codable, Equatable {
    var functionKeys = true
    var easy = "E"
    var lock = "L"
    var refresh = "R"
    var all = "M"
}

@MainActor @Observable
final class SettingsStore {
    private static let key = "mwb.preferences.v1"
    private let defaults: UserDefaults?
    var options: Preferences {
        didSet {
            defaults?.set(try? JSONEncoder().encode(options), forKey: Self.key)
            onChange?(oldValue, options)
        }
    }
    private(set) var hostKey: String
    private(set) var storageWarning: String?
    var target: TargetComputer
    private var savedTarget: TargetComputer
    @ObservationIgnored var onChange: ((Preferences, Preferences) -> Void)?

    init(testing: Bool = false) {
        let storage: UserDefaults? = testing ? nil : .standard
        defaults = storage
        let saved = storage?.data(forKey: Self.key)
        let preferences = saved.flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? Preferences()
        options = preferences
        let address = preferences.targetAddress ?? ""
        let remoteKey = testing || address.isEmpty ? "" : Keychain.read(.target(address)) ?? ""
        let remote = TargetComputer(address: address, securityKey: remoteKey)
        target = remote
        savedTarget = remote
        let existing = testing ? nil : Keychain.read(.host)
        hostKey = existing ?? MWBCrypto.generateKey()
        if !testing && existing == nil {
            reportStorageResult(Keychain.add(hostKey, for: .host))
        }
    }

    func rename(_ name: String) {
        var updated = options
        updated.hostLayout?.rename(options.name, to: name)
        updated.targetLayout?.rename(options.name, to: name)
        updated.name = name
        options = updated
    }

    func newHostKey() {
        hostKey = MWBCrypto.generateKey()
        if defaults != nil { reportStorageResult(Keychain.save(hostKey, for: .host)) }
    }

    func editTargetAddress(_ address: String) {
        // A saved password belongs to its computer. A freshly typed key can be entered first.
        let previous = target.normalized
        target.address = address
        if sameTarget(target.normalized) {
            if target.securityKey.isEmpty { target.securityKey = savedTarget.securityKey }
        } else if sameTarget(previous), previous.securityKey == savedTarget.securityKey {
            target.securityKey = ""
        }
    }

    func problem(for mode: PairingMode) -> String? {
        guard Machine.validName(options.name) else {
            return "Use 1–32 printable ASCII characters without spaces or commas for this Mac."
        }
        let layout: Layout?
        switch mode {
        case .host:
            layout = options.hostLayout
        case .join:
            let remote = target.normalized
            if let problem = remote.problem { return problem }
            if remote.address.caseInsensitiveCompare(options.name) == .orderedSame {
                return "Enter the name of another computer."
            }
            layout = sameTarget(remote) ? options.targetLayout : nil
        }
        let names = layout?.slots.filter { !$0.isEmpty }.map { $0.lowercased() } ?? []
        return Set(names).count == names.count ? nil : "Each computer must have a different name."
    }

    func prepare(_ mode: PairingMode) -> NodeConfiguration {
        var updated = options
        updated.lastMode = mode
        let key: String
        let address: String
        switch mode {
        case .host:
            key = hostKey
            address = ""
        case .join:
            target = target.normalized
            key = target.securityKey
            address = target.address
            if !sameTarget(target) || key != savedTarget.securityKey { updated.targetLayout = nil }
            updated.targetAddress = address
            if savedTarget != target {
                if defaults != nil { reportStorageResult(Keychain.save(key, for: .target(address))) }
                savedTarget = target
            }
        }
        options = updated
        return NodeConfiguration(
            local: options.local, key: key, generated: mode == .host,
            seed: address, policy: options.network, clipboard: options.clipboard,
            wireProtocol: options.wireProtocol)
    }

    private func sameTarget(_ target: TargetComputer) -> Bool {
        savedTarget.address.caseInsensitiveCompare(target.address) == .orderedSame
    }

    private func reportStorageResult(_ result: OSStatus) {
        storageWarning =
            result == errSecSuccess ? nil : "Keychain error (\(result)). Key available for this session only."
    }
}

private enum Keychain {
    enum Account {
        case host
        case target(String)

        var name: String {
            switch self {
            case .host: "host-pairing-key"
            case .target(let address): "target-\(address.lowercased())"
            }
        }
    }

    private static func query(_ account: Account) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.mwb.client",
            kSecAttrAccount as String: account.name,
        ]
    }

    static func read(_ account: Account) -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
            let data = value as? Data
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func add(_ key: String, for account: Account) -> OSStatus {
        var item = query(account)
        item[kSecValueData as String] = Data(key.utf8)
        return SecItemAdd(item as CFDictionary, nil)
    }

    static func save(_ key: String, for account: Account) -> OSStatus {
        let values = [kSecValueData as String: Data(key.utf8)]
        let result = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
        return result == errSecItemNotFound ? add(key, for: account) : result
    }
}

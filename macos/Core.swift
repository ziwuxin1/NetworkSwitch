import Foundation

let appVersion = "1.1.0"
let bypassGateway = "192.168.1.192"

enum IPv4 {
    static func value(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  part.count == 1 || part.first != "0", let byte = UInt32(part), byte <= 255 else { return nil }
            result = (result << 8) | byte
        }
        return result
    }
    static func validHost(_ text: String) -> Bool {
        guard let ip = value(text) else { return false }
        let first = ip >> 24
        return first > 0 && first < 224 && first != 127 && (ip >> 16) != 0xa9fe
    }
    static func validate(gateway: String, service: ServiceInfo) throws {
        guard validHost(gateway), let target = value(gateway) else {
            throw SwitchError("请输入有效的旁路由 IPv4 地址（例如 192.168.1.192）。")
        }
        guard service.dhcp, service.addresses.count == 1, service.masks.count == 1,
              validHost(service.addresses[0]), let address = value(service.addresses[0]),
              let mask = value(service.masks[0]) else {
            throw SwitchError("请选择具有一个有效 IPv4 地址和子网掩码的 DHCP 网卡。")
        }
        let hostMask = ~mask
        guard mask != 0, hostMask >= 3, (hostMask & (hostMask &+ 1)) == 0 else {
            throw SwitchError("网卡子网掩码无效，或没有可用的旁路由主机地址。")
        }
        let network = address & mask
        let broadcast = network | hostMask
        guard address != network, address != broadcast, (target & mask) == network,
              target != network, target != broadcast, target != address else {
            throw SwitchError("旁路由 IP 必须与所选网卡处于同一子网，且不能是本机、网络或广播地址。")
        }
    }
}

struct SwitchError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// Keep the full dictionaries so additional routes belonging to other software
// survive a round trip, including keys unknown to this application.
struct Settings: Codable, Equatable {
    var routes: [[String: String]]?
    var dns: [String]?
    static func bypassRoutes(gateway: String) -> [[String: String]] {
        ["0.0.0.0", "128.0.0.0"].map {
            ["DestinationAddress": $0, "SubnetMask": "128.0.0.0", "GatewayAddress": gateway]
        }
    }
    func enabled(gateway: String) -> Settings {
        Settings(routes: (routes ?? []) + Self.bypassRoutes(gateway: gateway), dns: [gateway])
    }
    var hasHalfDefault: Bool {
        (routes ?? []).contains {
            $0["SubnetMask"] == "128.0.0.0" &&
                ["0.0.0.0", "128.0.0.0"].contains($0["DestinationAddress"] ?? "")
        }
    }
}

struct ServiceInfo {
    let id: String
    let name: String
    let device: String
    let addresses: [String]
    let masks: [String]
    let dhcp: Bool
    let router: String
    let dns: [String]
    func eligible(gateway: String) -> Bool {
        (try? IPv4.validate(gateway: gateway, service: self)) != nil
    }
}

struct Backup: Codable {
    var schema = 2
    // Schema 1 omitted this key and always used the original fixed gateway.
    var gateway: String? = nil
    let serviceID: String
    let serviceName: String
    let device: String
    let original: Settings
    var restorePending = false
    let created: Date

    var effectiveGateway: String { schema == 1 ? bypassGateway : (gateway ?? "") }
    var enabled: Settings { original.enabled(gateway: effectiveGateway) }

    func validate() throws {
        guard (schema == 1 && gateway == nil) || (schema == 2 && gateway.map(IPv4.validHost) == true) else {
            throw SwitchError("恢复记录版本或旁路由 IP 异常，未修改网络。")
        }
        guard UUID(uuidString: serviceID) != nil,
              device.range(of: "^en[0-9]+$", options: .regularExpression) != nil,
              !original.hasHalfDefault else { throw SwitchError("恢复记录格式异常，未修改网络。") }
    }
}

protocol StateStore {
    func load() throws -> Backup?
    func save(_ backup: Backup) throws
    func remove() throws
}

protocol NetworkBackend {
    func preflight(_ serviceID: String, gateway: String) throws -> ServiceInfo
    func settings(_ serviceID: String) throws -> Settings
    func apply(_ settings: Settings, to serviceID: String) throws
    func verifyRuntime(_ backup: Backup, enabled: Bool) throws
}

// Privileged and UI code share no writable command scripts. The root worker
// serializes operations and owns recovery storage; tests inject both boundaries.
final class SwitchEngine {
    let network: NetworkBackend
    let store: StateStore
    init(network: NetworkBackend, store: StateStore) { self.network = network; self.store = store }

    func enable(_ serviceID: String, gateway: String = bypassGateway) throws {
        guard try store.load() == nil else { throw SwitchError("已有恢复记录，请先恢复原配置。") }
        guard IPv4.validHost(gateway) else { throw SwitchError("旁路由 IPv4 地址无效。") }
        let service = try network.preflight(serviceID, gateway: gateway)
        try IPv4.validate(gateway: gateway, service: service)
        let original = try network.settings(serviceID)
        guard !original.hasHalfDefault else { throw SwitchError("已有 VPN 或半默认路由，请先处理原路由。") }
        let backup = Backup(gateway: gateway, serviceID: service.id, serviceName: service.name,
                            device: service.device, original: original, created: Date())
        try backup.validate()
        try store.save(backup) // durable recovery BEFORE the first system write
        do {
            try network.apply(backup.enabled, to: serviceID)
            guard try network.settings(serviceID) == backup.enabled else {
                throw SwitchError("持久路由或 DNS 保存校验失败。")
            }
            try network.verifyRuntime(backup, enabled: true)
        } catch {
            let reason = error.localizedDescription
            do { try restore() }
            catch { throw SwitchError("开启失败：\(reason)\n自动恢复未完成：\(error.localizedDescription)\n恢复记录已保留，请点击恢复原配置。") }
            throw SwitchError("开启失败，已恢复原配置：\(reason)")
        }
    }

    func restore() throws {
        guard var backup = try store.load() else { return }
        try backup.validate()
        backup.restorePending = true
        try store.save(backup)
        let current = try network.settings(backup.serviceID)
        let desired = backup.enabled
        // Accept a partial previous attempt, but never overwrite a third party's
        // new DNS/routes or silently delete the only remaining recovery record.
        guard (current.routes == desired.routes || current.routes == backup.original.routes),
              (current.dns == desired.dns || current.dns == backup.original.dns) else {
            throw SwitchError("路由或 DNS 已被其他程序更改。为避免覆盖新设置，恢复已停止，备份保留。")
        }
        try network.apply(backup.original, to: backup.serviceID)
        guard try network.settings(backup.serviceID) == backup.original else {
            throw SwitchError("恢复校验失败，备份保留，可再次恢复。")
        }
        try network.verifyRuntime(backup, enabled: false)
        try store.remove()
    }
}

struct RouteRow {
    let destination: String
    let gateway: String
    let device: String
    var halfDefault: Bool { ["0/1", "0.0.0.0/1", "128.0/1", "128/1", "128.0.0.0/1"].contains(destination) }
}

struct NetworkRoutes {
    let ipv4: [RouteRow]
    let ipv6: [RouteRow]

    func validateIPv4Switch(selectedDevice: String) throws {
        // This app modifies IPv4 only. An IPv6 default on a utun interface
        // cannot establish that a user VPN owns the IPv4 path. Keep IPv6
        // intact, including system-created scoped tunnel routes.
        if let route = ipv4.first(where: { $0.halfDefault }) {
            throw SwitchError("检测到已有 IPv4 半默认路由：\(route.destination) → \(route.gateway)（\(route.device)）。请先处理这条冲突路由。")
        }
        if let route = ipv4.first(where: { $0.destination == "default" && $0.device != selectedDevice }) {
            throw SwitchError("检测到另一 IPv4 默认出口：\(route.device) → \(route.gateway)。请断开另一上网连接后重试。")
        }
    }
}

func parseRouteTable(_ text: String) -> [RouteRow] {
    var deviceColumn: Int?
    var rows: [RouteRow] = []
    for line in text.split(separator: "\n") {
        let fields = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if fields.first == "Destination" { deviceColumn = fields.firstIndex(of: "Netif"); continue }
        guard let column = deviceColumn, fields.count > column, fields.count >= 3 else { continue }
        rows.append(RouteRow(destination: fields[0], gateway: fields[1], device: fields[column]))
    }
    return rows
}

func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
func appleScriptString(_ value: String) -> String {
    "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r") + "\""
}

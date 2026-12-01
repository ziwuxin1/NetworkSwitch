import Foundation

final class MemoryStore: StateStore {
    var backup: Backup?
    var failSave = false
    func load() throws -> Backup? { backup }
    func save(_ backup: Backup) throws { if failSave { throw SwitchError("disk full") }; self.backup = backup }
    func remove() throws { backup = nil }
}

final class FakeNetwork: NetworkBackend {
    let store: MemoryStore
    var configuration: Settings
    var failApplyOnce = false
    var failEnableVerify = false
    var failRestoreVerify = false
    var changeDNSOnVerify = false
    var writes = 0
    var allowPreflight = true
    var address = "192.168.1.25"
    var mask = "255.255.255.0"
    var lastPreflightGateway: String?
    let id = "11111111-1111-1111-1111-111111111111"
    init(_ store: MemoryStore, _ settings: Settings = Settings(routes: nil, dns: nil)) {
        self.store = store; configuration = settings
    }
    func preflight(_ serviceID: String, gateway: String) throws -> ServiceInfo {
        lastPreflightGateway = gateway
        if !allowPreflight { throw SwitchError("VPN conflict") }
        return ServiceInfo(id: id, name: "Wi-Fi", device: "en0", addresses: [address],
                           masks: [mask], dhcp: true, router: "192.168.1.1", dns: ["192.168.1.1"])
    }
    func settings(_ serviceID: String) throws -> Settings { configuration }
    func apply(_ settings: Settings, to serviceID: String) throws {
        if store.backup == nil { fatalError("System write without durable backup") }
        writes += 1
        if failApplyOnce {
            failApplyOnce = false; configuration.dns = settings.dns
            throw SwitchError("partial commit")
        }
        configuration = settings
    }
    func verifyRuntime(_ backup: Backup, enabled: Bool) throws {
        if enabled && changeDNSOnVerify { configuration.dns = ["9.9.9.9"] }
        if (enabled && (failEnableVerify || changeDNSOnVerify)) || (!enabled && failRestoreVerify) {
            throw SwitchError("runtime verification failed")
        }
    }
}

@main enum Tests {
    static var count = 0
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError("FAIL: " + message) }
        count += 1; print("PASS: " + message)
    }
    static func rejects(_ message: String, _ action: () throws -> Void) {
        do { try action(); fatalError("FAIL expected rejection: " + message) }
        catch { check(true, message) }
    }
    static func main() throws {
        let original = Settings(routes: [["DestinationAddress": "10.0.0.0", "SubnetMask": "255.0.0.0",
                                         "GatewayAddress": "192.168.1.2", "InterfaceName": "en0"]], dns: ["1.1.1.1", "8.8.8.8"])
        let store = MemoryStore(); let net = FakeNetwork(store, original)
        let engine = SwitchEngine(network: net, store: store)
        try engine.enable(net.id)
        check(net.configuration.routes?.count == 3, "Existing routes are preserved alongside both half-default routes")
        check(net.configuration.dns == [bypassGateway], "Bypass DNS is saved")
        check(store.backup?.original == original, "Backup retains static DNS and unknown route keys")
        rejects("A second enable never replaces recovery data") { try engine.enable(net.id) }
        check(net.writes == 1, "Duplicate enable performs no additional writes")
        // New engine simulates exiting the app and reopening it, using durable state.
        try SwitchEngine(network: net, store: store).restore()
        check(net.configuration == original && store.backup == nil, "Reopened app restores original configuration exactly")
        try engine.restore()
        check(net.writes == 2, "Restore with no backup is a no-op")

        let automatic = Settings(routes: nil, dns: nil)
        net.configuration = automatic
        try engine.enable(net.id); try engine.restore()
        check(net.configuration == automatic, "Automatic DNS and absent additional-route keys survive round trip")
        net.failApplyOnce = true
        rejects("Partial mutation triggers rollback") { try engine.enable(net.id) }
        check(net.configuration == automatic && store.backup == nil, "Partial DNS-only mutation rolls back safely")
        net.failEnableVerify = true
        rejects("Runtime route verification failure triggers rollback") { try engine.enable(net.id) }
        check(net.configuration == automatic && store.backup == nil, "Saved settings alone do not count as success")
        net.failRestoreVerify = true
        rejects("Failed rollback retains recovery") { try engine.enable(net.id) }
        check(store.backup?.restorePending == true, "Restore intent survives a failed verification")
        rejects("Recovery-pending state blocks another enable") { try engine.enable(net.id) }
        net.failEnableVerify = false; net.failRestoreVerify = false
        try engine.restore()
        check(store.backup == nil, "Restoration can be retried after settings were already restored")

        net.changeDNSOnVerify = true
        rejects("Concurrent DNS modification stops automatic restoration") { try engine.enable(net.id) }
        check(net.configuration.dns == ["9.9.9.9"] && store.backup != nil, "External DNS is not overwritten and backup remains")
        net.configuration.dns = [bypassGateway]; net.changeDNSOnVerify = false
        try engine.restore()
        check(net.configuration == automatic, "Recovery succeeds after resolving conflict")
        store.failSave = true
        let writesBefore = net.writes
        rejects("Disk failure stops enable before mutation") { try engine.enable(net.id) }
        check(net.writes == writesBefore, "No network mutation without durable backup")
        store.failSave = false; net.allowPreflight = false
        rejects("VPN/preflight failure stops enable") { try engine.enable(net.id) }
        check(store.backup == nil && net.writes == writesBefore, "Preflight rejection changes neither network nor backup")
        net.allowPreflight = true; net.configuration = Settings(routes: Settings.bypassRoutes(gateway: bypassGateway), dns: nil)
        rejects("Preexisting half-default routes are never taken over") { try engine.enable(net.id) }

        let encoded = try JSONEncoder().encode(Backup(gateway: bypassGateway, serviceID: net.id, serviceName: "Ethernet", device: "en5", original: original, created: Date()))
        let decoded = try JSONDecoder().decode(Backup.self, from: encoded)
        try decoded.validate()
        check(decoded.original == original, "Recovery encoding is lossless")
        var invalid = decoded; invalid.schema = 999
        rejects("Unknown recovery schemas fail closed") { try invalid.validate() }
        check(shellQuote("a'b $(touch /tmp/no)") == "'a'\\''b $(touch /tmp/no)'", "Shell quoting keeps metacharacters literal")
        check(appleScriptString("a\\\"b") == "\"a\\\\\\\"b\"", "AppleScript quoting escapes nested shell command")
        let rows = parseRouteTable("""
        Routing tables
        Internet:
        Destination        Gateway            Flags        Netif Expire
        default            192.168.1.1        UGScg          en0
        0/1                192.168.1.192      UGSc           en0
        128.0/1            192.168.1.192      UGSc           en0
        10.0.0.0/8         link#12            UCS           utun3
        """)
        check(rows.count == 4 && rows.filter { $0.halfDefault }.count == 2, "Darwin netstat half-default formats are parsed")
        check(rows[0].device == "en0", "Route interface uses header position, not the expiring column")
        let homeV4 = parseRouteTable("""
        Destination        Gateway            Flags        Netif Expire
        default            192.168.1.1        UGScg          en0
        192.168.1          link#6             UCS            en0
        """)
        let systemV6 = parseRouteTable("""
        Destination        Gateway                        Flags        Netif Expire
        default            fe80::1%en0                   UGcIg          en0
        default            fe80::%utun0                  UGcIg         utun0
        default            fe80::%utun1                  UGcIg         utun1
        ::/1               fe80::%utun2                  UGcIg         utun2
        8000::/1           fe80::%utun2                  UGcIg         utun2
        """)
        try NetworkRoutes(ipv4: homeV4, ipv6: systemV6).validateIPv4Switch(selectedDevice: "en0")
        check(true, "IPv6 utun defaults and split routes do not block a normal IPv4 home connection")
        let splitV4 = parseRouteTable("""
        Destination        Gateway            Flags        Netif Expire
        default            192.168.1.1        UGScg          en0
        0/1                10.8.0.1           UGSc          utun4
        128.0/1            10.8.0.1           UGSc          utun4
        """)
        rejects("Actual IPv4 tunnel split routes remain blocked with benign IPv6 tunnels present") {
            try NetworkRoutes(ipv4: splitV4, ipv6: systemV6).validateIPv4Switch(selectedDevice: "en0")
        }
        let tunnelDefault = [RouteRow(destination: "default", gateway: "10.8.0.1", device: "utun4")]
        rejects("Actual IPv4 tunnel default remains blocked") {
            try NetworkRoutes(ipv4: homeV4 + tunnelDefault, ipv6: []).validateIPv4Switch(selectedDevice: "en0")
        }
        let secondNIC = [RouteRow(destination: "default", gateway: "192.168.1.1", device: "en5")]
        rejects("Another physical IPv4 default is still identified as a conflicting connection") {
            try NetworkRoutes(ipv4: homeV4 + secondNIC, ipv6: systemV6).validateIPv4Switch(selectedDevice: "en0")
        }
        do {
            try NetworkRoutes(ipv4: tunnelDefault, ipv6: []).validateIPv4Switch(selectedDevice: "en0")
            fatalError("Missing route conflict")
        } catch {
            check(error.localizedDescription.contains("utun4") && error.localizedDescription.contains("10.8.0.1") &&
                  !error.localizedDescription.contains("VPN"), "Conflict reports observed route details without claiming installed VPN software")
        }
        let localTunnel = [RouteRow(destination: "10.20/16", gateway: "link#15", device: "utun7")]
        try NetworkRoutes(ipv4: homeV4 + localTunnel, ipv6: []).validateIPv4Switch(selectedDevice: "en0")
        check(true, "A tunnel name or narrow local route alone is not an IPv4 default-route conflict")
        let good = try net.preflight(net.id, gateway: bypassGateway)
        check(good.eligible(gateway: bypassGateway), "Home DHCP interface is eligible")
        let manual = ServiceInfo(id: net.id, name: "Ethernet", device: "en0", addresses: ["192.168.1.25"], masks: ["255.255.255.0"], dhcp: false, router: "", dns: [])
        check(!manual.eligible(gateway: bypassGateway), "Manual IPv4 configuration is rejected")
        let reserved = ServiceInfo(id: net.id, name: "Ethernet", device: "en0", addresses: [bypassGateway], masks: ["255.255.255.0"], dhcp: true, router: "", dns: [])
        check(!reserved.eligible(gateway: bypassGateway), "The bypass router address cannot be used as a client")
        // Custom gateways must flow through preflight, persisted routes/DNS and
        // recovery without consulting UI preferences after the first mutation.
        net.configuration = original
        let customGateway = "192.168.1.200"
        try engine.enable(net.id, gateway: customGateway)
        check(net.lastPreflightGateway == customGateway, "Preflight receives the requested custom gateway")
        check(net.configuration.dns == [customGateway], "Custom gateway supplies DNS")
        check(net.configuration.routes == original.enabled(gateway: customGateway).routes,
              "Both split routes use custom gateway and preserve unrelated routes")
        check(store.backup?.schema == 2 && store.backup?.effectiveGateway == customGateway,
              "Schema 2 persists the actual gateway")
        let saved = try JSONEncoder().encode(store.backup!)
        store.backup = try JSONDecoder().decode(Backup.self, from: saved)
        try SwitchEngine(network: net, store: store).restore()
        check(net.configuration == original && store.backup == nil,
              "Reopened app restores custom gateway without preference access")

        // A fixture with exactly the old schema (no gateway key) must decode.
        let legacyJSON = """
        {"schema":1,"serviceID":"11111111-1111-1111-1111-111111111111","serviceName":"Wi-Fi",
         "device":"en0","original":{},"restorePending":false,"created":0}
        """
        let legacy = try JSONDecoder().decode(Backup.self, from: Data(legacyJSON.utf8))
        try legacy.validate()
        check(legacy.effectiveGateway == bypassGateway, "Legacy schema 1 resolves the original fixed gateway")
        store.backup = legacy; net.configuration = legacy.enabled
        try engine.restore()
        check(net.configuration == automatic && store.backup == nil, "Schema 1 configurations restore after upgrade")
        var missingGateway = decoded; missingGateway.gateway = nil
        rejects("Schema 2 missing its gateway fails closed") { try missingGateway.validate() }
        var wrongLegacy = legacy; wrongLegacy.gateway = customGateway
        rejects("Schema 1 cannot smuggle a custom gateway") { try wrongLegacy.validate() }
        var unsafeBackup = decoded; unsafeBackup.gateway = "192.168.1.1;echo bad"
        rejects("Recovery rejects malformed gateway data") { try unsafeBackup.validate() }

        net.address = "10.20.3.25"; net.mask = "255.255.254.0"
        try engine.enable(net.id, gateway: "10.20.2.2")
        check(net.configuration.dns == ["10.20.2.2"], "A non-192.168 network and /23 subnet work")
        try engine.restore()
        net.address = "172.16.2.10"; net.mask = "255.255.0.0"
        try engine.enable(net.id, gateway: "172.16.0.1"); try engine.restore()
        check(net.configuration == automatic, "A /16 network restores automatic DNS")
        net.address = "192.168.5.130"; net.mask = "255.255.255.128"
        try engine.enable(net.id, gateway: "192.168.5.129"); try engine.restore()
        check(true, "A /25 subnet uses its actual network boundary")
        let invalidGateways = ["", "192.168.5", "192.168.5.256", "192.168.005.129", "+192.168.5.129",
            "192.168.5.129\n", "192.168.5.129;id", "::1", "0.0.0.0", "127.0.0.1", "169.254.1.1",
            "224.0.0.1", "255.255.255.255", "192.168.5.130", "192.168.5.128", "192.168.5.255", "192.168.5.1"]
        for gateway in invalidGateways {
            let before = net.writes
            rejects("Invalid/off-subnet gateway rejected: \(gateway.debugDescription)") { try engine.enable(net.id, gateway: gateway) }
            check(net.writes == before && store.backup == nil, "Rejected gateway leaves network and recovery untouched")
        }
        for mask in ["0.0.0.0", "255.0.255.0", "255.255.255.254", "255.255.255.255", "invalid"] {
            net.mask = mask
            rejects("Invalid or unsupported subnet rejected: \(mask)") { try engine.enable(net.id, gateway: "192.168.5.129") }
        }
        net.address = "10.20.3.25"; net.mask = "255.255.254.0"
        net.failApplyOnce = true
        rejects("Custom gateway partial write triggers rollback") { try engine.enable(net.id, gateway: "10.20.2.2") }
        check(net.configuration == automatic && store.backup == nil, "Custom rollback restores original configuration")
        net.failEnableVerify = true; net.failRestoreVerify = true
        rejects("Custom gateway failed rollback retains recovery") { try engine.enable(net.id, gateway: "10.20.2.2") }
        check(store.backup?.effectiveGateway == "10.20.2.2" && store.backup?.restorePending == true,
              "Pending recovery retains custom gateway")
        net.failEnableVerify = false; net.failRestoreVerify = false
        try engine.restore()
        check(store.backup == nil, "Custom recovery can be retried")
        print("TOTAL: \(count) checks passed; no system network writes")
    }
}

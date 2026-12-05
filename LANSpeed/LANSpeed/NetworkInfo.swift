// Active interface, local IP, gateway and negotiated link rate. IPv4 only.
import CoreLocation
import CoreWLAN
import Darwin
import Foundation
import Network
import Observation
import SystemConfiguration

struct InterfaceInfo: Sendable, Equatable {
    var bsdName = ""
    var kind = "No network"
    var localIP: String?
    var gateway: String?
    var linkMbps: Double?
    var ssid: String?
}

enum SystemNetwork {
    static func current() -> InterfaceInfo {
        var info = InterfaceInfo()
        let store = SCDynamicStoreCreate(nil, "LANSpeed" as CFString, nil, nil)
        let global = store.flatMap {
            SCDynamicStoreCopyValue($0, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        }
        guard let primary = global?["PrimaryInterface"] as? String else { return info }
        info.bsdName = primary
        info.gateway = global?["Router"] as? String
        info.localIP = ipv4Address(of: primary)

        if let wifi = CWWiFiClient.shared().interface(withName: primary), wifi.powerOn() {
            info.kind = wifiLabel(wifi)
            let rate = wifi.transmitRate()
            info.linkMbps = rate > 0 ? rate : nil
            info.ssid = wifi.ssid()           // nil without Location permission
        } else {
            info.linkMbps = linkSpeed(of: primary)
            info.kind = wiredLabel(primary, mbps: info.linkMbps)
        }
        return info
    }

    static func localHostName() -> String? {
        (SCDynamicStoreCopyLocalHostName(nil) as String?).map { "\($0).local" }
    }

    private static func wifiLabel(_ wifi: CWInterface) -> String {
        // Raw values: 4 = 802.11n, 5 = ac, 6 = ax, 7 = be.
        let sixGHz = wifi.wlanChannel()?.channelBand == .band6GHz
        switch wifi.activePHYMode().rawValue {
        case 7: return "Wi-Fi 7"
        case 6: return sixGHz ? "Wi-Fi 6E" : "Wi-Fi 6"
        case 5: return "Wi-Fi 5"
        case 4: return "Wi-Fi 4"
        default: return "Wi-Fi"
        }
    }

    private static func wiredLabel(_ name: String, mbps: Double?) -> String {
        if name.hasPrefix("utun") || name.hasPrefix("ppp") { return "VPN (\(name))" }
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        let match = interfaces.first { SCNetworkInterfaceGetBSDName($0) as String? == name }
        let display = match.flatMap { SCNetworkInterfaceGetLocalizedDisplayName($0) as String? } ?? name
        guard let mbps else { return display }
        let speed = mbps >= 1000 ? "\((mbps / 1000).formatted())GbE" : "\(Int(mbps))Mb Ethernet"
        return "\(display) (\(speed))"
    }

    private static func ipv4Address(of name: String) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard String(cString: item.pointee.ifa_name) == name,
                  let address = item.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
        }
        return nil
    }

    /// 64-bit baud rate from the routing sysctl. The getifaddrs value is 32-bit and
    /// overflows above about 4.29 Gbps, which would break 5GbE and 10GbE.
    private static func linkSpeed(of name: String) -> Double? {
        let index = if_nametoindex(name)
        guard index > 0 else { return nil }
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, Int32(index)]
        var length = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, 6, &buffer, &length, nil, 0) == 0,
              length >= MemoryLayout<if_msghdr2>.size else { return nil }
        let header = buffer.withUnsafeBytes { $0.loadUnaligned(as: if_msghdr2.self) }
        guard header.ifm_type == 0x12 else { return nil }   // RTM_IFINFO2
        let baud = header.ifm_data.ifi_baudrate
        return baud > 0 ? Double(baud) / 1_000_000 : nil
    }
}

/// Publishes interface changes and Bonjour-discovered hosts.
@MainActor @Observable
final class NetworkStatus: NSObject {
    var info = InterfaceInfo()
    var peers: [String] = []

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var endpoints: [String: NWEndpoint] = [:]
    @ObservationIgnored private let location = CLLocationManager()

    override init() {
        super.init()
        location.delegate = self
        monitor.pathUpdateHandler = { @Sendable [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        monitor.start(queue: DispatchQueue(label: "lanspeed.path"))
        refresh()
    }

    func refresh() { info = SystemNetwork.current() }

    /// Only needed to show the Wi-Fi network name, so it is asked on demand.
    func requestNetworkName() {
        location.requestWhenInUseAuthorization()
    }

    func browse() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: Wire.bonjourType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { @Sendable [weak self] results, _ in
            var found: [String: NWEndpoint] = [:]
            let ownName = Host.current().localizedName
            for result in results {
                if case .service(let name, _, _, _) = result.endpoint, name != ownName { found[name] = result.endpoint }
            }
            let snapshot = found
            Task { @MainActor in
                self?.endpoints = snapshot
                self?.peers = snapshot.keys.sorted()
            }
        }
        browser.start(queue: DispatchQueue(label: "lanspeed.browse"))
        self.browser = browser
    }

    /// Turns a Bonjour name into an IPv4 address and port by briefly connecting.
    func resolve(peer name: String) async throws -> Endpoint {
        guard let service = endpoints[name] else { throw StreamError.failed("\(name) is no longer visible.") }
        let parameters = NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let stream = NWByteStream(NWConnection(to: service, using: parameters))
        defer { stream.close() }
        try await stream.open()
        guard case .hostPort(let host, let port)? = stream.connection.currentPath?.remoteEndpoint,
              case .ipv4(let address) = host else { throw StreamError.failed("Could not resolve \(name).") }
        let text = address.rawValue.map(String.init).joined(separator: ".")
        return Endpoint(host: text, port: port.rawValue)
    }

    func stop() {
        monitor.cancel()
        browser?.cancel()
        browser = nil
    }
}

extension NetworkStatus: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in self.refresh() }
    }
}

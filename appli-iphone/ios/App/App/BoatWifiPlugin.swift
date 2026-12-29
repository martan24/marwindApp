import Capacitor
import Foundation
import Network

/// Relie la page à un appareil du bord (AIS, multiplexeur NMEA) par le Wi-Fi du bateau, sans internet.
/// Le module ne fait que transporter du texte ; le décodage NMEA/AIS est dans index.html (bloc « AIS DU BORD »).
/// - TCP : l'iPhone appelle l'appareil. UDP : l'iPhone écoute un port.
/// - iOS ne livre l'UDP envoyé « à tous » (broadcast) qu'aux applis ayant l'autorisation « multicast » d'Apple,
///   à demander avec un compte développeur payant. Sans elle, seul l'UDP envoyé à l'adresse de l'iPhone arrive.
/// Événements : "data" { id, text } et "state" { id, state: open | waiting | closed, reason }.
@objc(BoatWifiPlugin)
public class BoatWifiPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "BoatWifiPlugin"
    public let jsName = "BoatWifi"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "open", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "close", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "addresses", returnType: CAPPluginReturnPromise)
    ]

    private final class Link {
        let id: String
        var tcp: NWConnection?
        var udp: NWListener?
        var peers: [NWConnection] = []
        var buffer = Data()
        var flushPlanned = false
        init(id: String) { self.id = id }
        func cancel() { tcp?.cancel(); udp?.cancel(); peers.forEach { $0.cancel() } }
    }

    private let queue = DispatchQueue(label: "fr.marwind.boatwifi")   // tout l'état est lu et modifié sur cette file
    private var links: [String: Link] = [:]

    // MARK: appels depuis la page

    @objc func open(_ call: CAPPluginCall) {
        guard let id = call.getString("id"), let number = call.getInt("port"), (1...65535).contains(number),
              let port = NWEndpoint.Port(rawValue: UInt16(number)) else { call.reject("Port manquant"); return }
        let host = call.getString("host") ?? "", udp = call.getString("proto") == "udp"
        if !udp && host.isEmpty { call.reject("Adresse manquante"); return }
        queue.async {
            self.links.removeValue(forKey: id)?.cancel()
            let link = Link(id: id)
            self.links[id] = link
            if udp { self.listen(link, port) } else { self.connect(link, NWEndpoint.Host(host), port) }
            call.resolve()
        }
    }

    @objc func close(_ call: CAPPluginCall) {
        let id = call.getString("id") ?? ""
        queue.async { self.links.removeValue(forKey: id)?.cancel(); call.resolve() }
    }

    /// Adresses IPv4 de l'iPhone sur les réseaux locaux (le réseau mobile n'en fait pas partie).
    @objc func addresses(_ call: CAPPluginCall) {
        var out: [String] = [], list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0 {
            var item = list
            while let i = item {
                let flags = Int32(bitPattern: i.pointee.ifa_flags)
                if let sa = i.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
                   flags & IFF_UP != 0, flags & IFF_BROADCAST != 0, flags & IFF_LOOPBACK == 0 {
                    var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 {
                        out.append(String(cString: name))
                    }
                }
                item = i.pointee.ifa_next
            }
            freeifaddrs(list)
        }
        call.resolve(["addresses": out])
    }

    // MARK: connexions

    private func connect(_ link: Link, _ host: NWEndpoint.Host, _ port: NWEndpoint.Port) {
        let options = NWProtocolTCP.Options()
        options.connectionTimeout = 8
        options.enableKeepalive = true
        options.keepaliveIdle = 15
        let parameters = NWParameters(tls: nil, tcp: options)
        parameters.prohibitedInterfaceTypes = [.cellular]   // le Wi-Fi du bord n'a pas internet : ne pas partir sur la 4G
        let c = NWConnection(host: host, port: port, using: parameters)
        link.tcp = c
        c.stateUpdateHandler = { [weak self, weak link, weak c] state in
            guard let self, let link, let c else { return }
            switch state {
            case .ready: self.tell(link, "open"); self.receive(link, c)
            case .waiting(let error):
                var denied = false
                if case .localNetworkDenied? = c.currentPath?.unsatisfiedReason { denied = true }
                self.tell(link, "waiting", denied ? "denied" : error.localizedDescription)
            case .failed(let error): self.end(link, error.localizedDescription)
            default: break
            }
        }
        c.start(queue: queue)
    }

    private func receive(_ link: Link, _ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self, weak link] data, _, done, error in
            guard let self, let link else { return }
            if let data { self.add(link, data) }
            if done || error != nil { self.end(link, error?.localizedDescription ?? "") } else { self.receive(link, c) }
        }
    }

    private func listen(_ link: Link, _ port: NWEndpoint.Port) {
        let parameters = NWParameters.udp
        parameters.allowLocalEndpointReuse = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        guard let l = try? NWListener(using: parameters, on: port) else { end(link, "Port indisponible"); return }
        link.udp = l
        l.newConnectionHandler = { [weak self, weak link] c in
            guard let self, let link else { c.cancel(); return }
            link.peers.append(c)
            if link.peers.count > 8 { link.peers.removeFirst().cancel() }
            c.start(queue: self.queue)
            self.receiveDatagram(link, c)
        }
        l.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link else { return }
            switch state {
            case .ready: self.tell(link, "open")
            case .waiting(let error): self.tell(link, "waiting", error.localizedDescription)
            case .failed(let error): self.end(link, error.localizedDescription)
            default: break
            }
        }
        l.start(queue: queue)
    }

    private func receiveDatagram(_ link: Link, _ c: NWConnection) {
        c.receiveMessage { [weak self, weak link] data, _, _, error in
            guard let self, let link else { return }
            if var data, !data.isEmpty {
                if data.last != 0x0A { data.append(0x0A) }   // un datagramme contient toujours des lignes entières
                self.add(link, data)
            }
            if error != nil { c.cancel(); link.peers.removeAll { $0 === c } } else { self.receiveDatagram(link, c) }
        }
    }

    // MARK: vers la page

    /// Regroupe les lignes entières reçues pendant 0,3 s, pour ne pas réveiller la page à chaque phrase.
    private func add(_ link: Link, _ data: Data) {
        guard links[link.id] === link else { return }
        link.buffer.append(data)
        if link.buffer.count > 65536 { link.buffer = Data(link.buffer.suffix(4096)) }
        if link.flushPlanned { return }
        link.flushPlanned = true
        queue.asyncAfter(deadline: .now() + 0.3) { [weak self, weak link] in
            guard let self, let link else { return }
            link.flushPlanned = false
            guard self.links[link.id] === link, let cut = link.buffer.lastIndex(of: 0x0A) else { return }
            let text = String(decoding: link.buffer[...cut], as: UTF8.self)
            link.buffer = Data(link.buffer[link.buffer.index(after: cut)...])
            self.notifyListeners("data", data: ["id": link.id, "text": text])
        }
    }

    private func tell(_ link: Link, _ state: String, _ reason: String = "") {
        guard links[link.id] === link else { return }
        notifyListeners("state", data: ["id": link.id, "state": state, "reason": reason])
    }

    private func end(_ link: Link, _ reason: String) {
        tell(link, "closed", reason)
        if links[link.id] === link { links.removeValue(forKey: link.id) }
        link.cancel()
    }
}

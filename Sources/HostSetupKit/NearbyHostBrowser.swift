#if os(macOS)
import Foundation
import ClientCore

/// Window-scoped Bonjour observation; no scans, credentials, or trust changes.
@MainActor final class NearbyHostBrowser: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [ObjectIdentifier: NetService] = [:]
    private var hints: [ObjectIdentifier: NearbyHostHint] = [:]
    private var active = false
    var changed: (([NearbyHostHint], String?) -> Void)?
    func start() {
        guard !active else { return }; active = true
        browser.delegate = self
        browser.schedule(in: .main, forMode: .common)
        browser.searchForServices(ofType: "_amplifier-web._tcp.", inDomain: "local.")
    }
    func stop() {
        active = false; browser.stop(); browser.delegate = nil
        for service in services.values { service.stopMonitoring(); service.stop(); service.delegate = nil }
        services.removeAll(); hints.removeAll()
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard active, services.count < 64 else { return }
        services[ObjectIdentifier(service)] = service; service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 5)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        let key = ObjectIdentifier(service)
        if let removed = services.removeValue(forKey: key) {
            removed.stopMonitoring(); removed.stop(); removed.delegate = nil
        }
        hints.removeValue(forKey: key)
        changed?(Array(hints.values), nil)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard active else { return }
        changed?(Array(hints.values), "Nearby computers are unavailable. You can still select a saved computer or use a connection file.")
    }
    private func resolved(_ service: NetService, txt: Data?) {
        guard active, services[ObjectIdentifier(service)] != nil else { return }
        let key = ObjectIdentifier(service)
        if let host = service.hostName, let txt, txt.count <= 2048,
           let hint = NearbyHostHint(hostname: host, port: service.port, properties: NetService.dictionary(fromTXTRecord: txt)) {
            hints[key] = hint
        } else { hints.removeValue(forKey: key) }
        changed?(Array(hints.values), nil)
    }
    func netServiceDidResolveAddress(_ sender: NetService) {
        resolved(sender, txt: sender.txtRecordData()); sender.startMonitoring()
    }
    func netService(_ sender: NetService, didUpdateTXTRecord data: Data) { resolved(sender, txt: data) }
    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        hints.removeValue(forKey: ObjectIdentifier(sender)); changed?(Array(hints.values), nil)
    }
}
#endif

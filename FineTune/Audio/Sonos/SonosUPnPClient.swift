// FineTune/Audio/Sonos/SonosUPnPClient.swift
import Foundation

/// Protocol abstracting Sonos local UPnP SOAP calls for testability.
protocol SonosTransporting: Sendable {
    func fetchTopology(host: String, port: Int) async throws -> SonosTopology
    func getVolume(host: String, port: Int) async throws -> Int
    func getMute(host: String, port: Int) async throws -> Bool
    func setVolume(host: String, port: Int, volume: Int) async throws
    func setMute(host: String, port: Int, muted: Bool) async throws
    func getTransportState(host: String, port: Int) async throws -> SonosTransportState
    func play(host: String, port: Int) async throws
    func pause(host: String, port: Int) async throws
}

nonisolated enum SonosUPnPError: Error, LocalizedError {
    case invalidURL
    case httpError(Int)
    case parseError(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid Sonos endpoint URL"
        case .httpError(let code): return "Sonos UPnP HTTP error \(code)"
        case .parseError(let detail): return "Sonos UPnP parse error: \(detail)"
        }
    }
}

/// Lightweight local LAN UPnP SOAP client for Sonos speakers (port 1400).
nonisolated final class SonosUPnPClient: SonosTransporting, Sendable {
    private let session: URLSession

    init(timeout: TimeInterval = 2.5) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 1.5
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    func fetchTopology(host: String, port: Int = 1400) async throws -> SonosTopology {
        let data = try await sendSOAP(
            host: host,
            port: port,
            path: "/ZoneGroupTopology/Control",
            service: "urn:schemas-upnp-org:service:ZoneGroupTopology:1",
            action: "GetZoneGroupState",
            body: ""
        )
        guard let topology = SonosTopologyParser.parseSOAPZoneGroupStateResponse(data) else {
            throw SonosUPnPError.parseError("Missing ZoneGroupState")
        }
        return topology
    }

    func getVolume(host: String, port: Int = 1400) async throws -> Int {
        let data = try await sendSOAP(
            host: host,
            port: port,
            path: "/MediaRenderer/RenderingControl/Control",
            service: "urn:schemas-upnp-org:service:RenderingControl:1",
            action: "GetVolume",
            body: "<InstanceID>0</InstanceID><Channel>Master</Channel>"
        )
        guard let text = SonosTopologyParser.extractElementText("CurrentVolume", from: data),
              let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw SonosUPnPError.parseError("Missing CurrentVolume")
        }
        return min(max(value, 0), 100)
    }

    func getMute(host: String, port: Int = 1400) async throws -> Bool {
        let data = try await sendSOAP(
            host: host,
            port: port,
            path: "/MediaRenderer/RenderingControl/Control",
            service: "urn:schemas-upnp-org:service:RenderingControl:1",
            action: "GetMute",
            body: "<InstanceID>0</InstanceID><Channel>Master</Channel>"
        )
        guard let text = SonosTopologyParser.extractElementText("CurrentMute", from: data) else {
            throw SonosUPnPError.parseError("Missing CurrentMute")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed == "1" || trimmed == "true"
    }

    func setVolume(host: String, port: Int = 1400, volume: Int) async throws {
        let clamped = min(max(volume, 0), 100)
        _ = try await sendSOAP(
            host: host,
            port: port,
            path: "/MediaRenderer/RenderingControl/Control",
            service: "urn:schemas-upnp-org:service:RenderingControl:1",
            action: "SetVolume",
            body: "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>\(clamped)</DesiredVolume>"
        )
    }

    func setMute(host: String, port: Int = 1400, muted: Bool) async throws {
        let flag = muted ? 1 : 0
        _ = try await sendSOAP(
            host: host,
            port: port,
            path: "/MediaRenderer/RenderingControl/Control",
            service: "urn:schemas-upnp-org:service:RenderingControl:1",
            action: "SetMute",
            body: "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredMute>\(flag)</DesiredMute>"
        )
    }

    func getTransportState(host: String, port: Int = 1400) async throws -> SonosTransportState {
        let data = try await sendSOAP(
            host: host,
            port: port,
            path: "/MediaRenderer/AVTransport/Control",
            service: "urn:schemas-upnp-org:service:AVTransport:1",
            action: "GetTransportInfo",
            body: "<InstanceID>0</InstanceID>"
        )
        guard let text = SonosTopologyParser.extractElementText("CurrentTransportState", from: data) else {
            throw SonosUPnPError.parseError("Missing CurrentTransportState")
        }
        return SonosTransportState(rawTransportState: text)
    }

    func play(host: String, port: Int = 1400) async throws {
        _ = try await sendSOAP(
            host: host,
            port: port,
            path: "/MediaRenderer/AVTransport/Control",
            service: "urn:schemas-upnp-org:service:AVTransport:1",
            action: "Play",
            body: "<InstanceID>0</InstanceID><Speed>1</Speed>"
        )
    }

    func pause(host: String, port: Int = 1400) async throws {
        _ = try await sendSOAP(
            host: host,
            port: port,
            path: "/MediaRenderer/AVTransport/Control",
            service: "urn:schemas-upnp-org:service:AVTransport:1",
            action: "Pause",
            body: "<InstanceID>0</InstanceID>"
        )
    }

    // MARK: - SOAP Plumbing

    private func sendSOAP(
        host: String,
        port: Int,
        path: String,
        service: String,
        action: String,
        body: String
    ) async throws -> Data {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        components.path = path
        guard let url = components.url else {
            throw SonosUPnPError.invalidURL
        }

        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body><u:\(action) xmlns:u="\(service)">\(body)</u:\(action)></s:Body>
        </s:Envelope>
        """

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        request.httpBody = envelope.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw SonosUPnPError.httpError(http.statusCode)
        }
        return data
    }
}

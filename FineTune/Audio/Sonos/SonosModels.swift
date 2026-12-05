// FineTune/Audio/Sonos/SonosModels.swift
import Foundation

/// A visible Sonos room/zone (excludes invisible bonded surround/sub satellites).
struct SonosRoom: Identifiable, Equatable, Sendable {
    let id: String              // RINCON UUID
    let name: String            // e.g. "Salón", "Jacuzzi"
    let host: String            // IPv4 or hostname, e.g. "192.168.1.17"
    let port: Int               // Typically 1400
    let groupID: String
    let coordinatorUUID: String
    let isCoordinator: Bool
    let airPlayEnabled: Bool
    var volume: Int             // 0...100
    var isMuted: Bool
}

/// A Sonos playback group with a coordinator and one or more visible member rooms.
struct SonosGroup: Identifiable, Equatable, Sendable {
    let id: String
    let coordinatorUUID: String
    let coordinatorHost: String
    let coordinatorPort: Int
    let coordinatorName: String
    let memberNames: [String]
    var isPlaying: Bool
}

/// Snapshot of Sonos household topology parsed from UPnP GetZoneGroupState.
struct SonosTopology: Equatable, Sendable {
    let rooms: [SonosRoom]
    let groups: [SonosGroup]
}

/// Playback transport state reported by Sonos AVTransport#GetTransportInfo.
nonisolated enum SonosTransportState: String, Equatable, Sendable {
    case playing = "PLAYING"
    case paused = "PAUSED_PLAYBACK"
    case stopped = "STOPPED"
    case transitioning = "TRANSITIONING"
    case unknown = "UNKNOWN"

    var isPlaying: Bool {
        self == .playing || self == .transitioning
    }

    init(rawTransportState: String) {
        let trimmed = rawTransportState.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self = SonosTransportState(rawValue: trimmed) ?? .unknown
    }
}

/// Pure XML parser for Sonos UPnP SOAP responses and ZoneGroupState topology XML.
nonisolated enum SonosTopologyParser {
    /// Extracts the unescaped text of a single XML element (e.g. `ZoneGroupState`,
    /// `CurrentVolume`, `CurrentMute`, `CurrentTransportState`).
    static func extractElementText(_ elementName: String, from xmlData: Data) -> String? {
        let delegate = SingleElementParserDelegate(targetElement: elementName)
        let parser = XMLParser(data: xmlData)
        parser.delegate = delegate
        _ = parser.parse()
        return delegate.capturedText
    }

    /// Parses an inner `<ZoneGroupState>` XML string into visible rooms and groups.
    /// Bonded surround/sub satellites (`<Satellite>` or `Invisible="1"`) are excluded.
    static func parseZoneGroupState(_ zoneGroupStateXML: String) -> SonosTopology {
        guard let data = zoneGroupStateXML.data(using: .utf8) else {
            return SonosTopology(rooms: [], groups: [])
        }
        let delegate = ZoneGroupStateParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            return SonosTopology(rooms: [], groups: [])
        }

        let sortedRooms = delegate.rooms.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        var groups: [SonosGroup] = []
        for rawGroup in delegate.rawGroups {
            let members = sortedRooms.filter { $0.groupID == rawGroup.id }
            guard !members.isEmpty else { continue }
            let coordinator = members.first(where: { $0.id == rawGroup.coordinatorUUID }) ?? members[0]
            let memberNames = members.map(\.name)
            groups.append(
                SonosGroup(
                    id: rawGroup.id,
                    coordinatorUUID: coordinator.id,
                    coordinatorHost: coordinator.host,
                    coordinatorPort: coordinator.port,
                    coordinatorName: coordinator.name,
                    memberNames: memberNames,
                    isPlaying: false
                )
            )
        }

        return SonosTopology(rooms: sortedRooms, groups: groups)
    }

    /// Parses a full SOAP `GetZoneGroupStateResponse` payload into `SonosTopology`.
    static func parseSOAPZoneGroupStateResponse(_ data: Data) -> SonosTopology? {
        guard let innerXML = extractElementText("ZoneGroupState", from: data),
              !innerXML.isEmpty else {
            return nil
        }
        return parseZoneGroupState(innerXML)
    }
}

// MARK: - XMLParser Delegates

private nonisolated final class SingleElementParserDelegate: NSObject, XMLParserDelegate {
    let targetElement: String
    private var isInsideTarget = false
    private var buffer = ""
    var capturedText: String?

    init(targetElement: String) {
        self.targetElement = targetElement
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let localName = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if localName == targetElement {
            isInsideTarget = true
            buffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if isInsideTarget {
            buffer.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let localName = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if localName == targetElement && isInsideTarget {
            isInsideTarget = false
            capturedText = buffer
            parser.abortParsing()
        }
    }
}

private nonisolated final class ZoneGroupStateParserDelegate: NSObject, XMLParserDelegate {
    struct RawGroup {
        let id: String
        let coordinatorUUID: String
    }

    var rooms: [SonosRoom] = []
    var rawGroups: [RawGroup] = []

    private var currentGroupID: String?
    private var currentCoordinatorUUID: String?
    private var satelliteDepth = 0

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        switch elementName {
        case "ZoneGroup":
            guard let id = attributeDict["ID"],
                  let coordinator = attributeDict["Coordinator"] else { return }
            currentGroupID = id
            currentCoordinatorUUID = coordinator
            rawGroups.append(RawGroup(id: id, coordinatorUUID: coordinator))

        case "Satellite":
            satelliteDepth += 1

        case "ZoneGroupMember":
            guard satelliteDepth == 0,
                  let groupID = currentGroupID,
                  let coordinatorUUID = currentCoordinatorUUID else { return }
            // Skip invisible bonded satellites / HT slaves / boosts
            if attributeDict["Invisible"] == "1" { return }

            guard let uuid = attributeDict["UUID"],
                  let zoneName = attributeDict["ZoneName"],
                  let location = attributeDict["Location"],
                  let url = URL(string: location),
                  let host = url.host else { return }

            let port = url.port ?? 1400
            let airPlayEnabled = attributeDict["AirPlayEnabled"] == "1"

            rooms.append(
                SonosRoom(
                    id: uuid,
                    name: zoneName,
                    host: host,
                    port: port,
                    groupID: groupID,
                    coordinatorUUID: coordinatorUUID,
                    isCoordinator: uuid == coordinatorUUID,
                    airPlayEnabled: airPlayEnabled,
                    volume: 0,
                    isMuted: false
                )
            )

        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        switch elementName {
        case "ZoneGroup":
            currentGroupID = nil
            currentCoordinatorUUID = nil
        case "Satellite":
            satelliteDepth = max(0, satelliteDepth - 1)
        default:
            break
        }
    }
}

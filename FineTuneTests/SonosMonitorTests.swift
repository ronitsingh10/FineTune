// FineTuneTests/SonosMonitorTests.swift
import Testing
import Foundation
@testable import FineTune

private actor MockSonosTransport: SonosTransporting {
    var topologyByHost: [String: SonosTopology] = [:]
    var volumesByHost: [String: Int] = [:]
    var mutesByHost: [String: Bool] = [:]
    var transportStateByHost: [String: SonosTransportState] = [:]

    var setVolumeCalls: [(host: String, volume: Int)] = []
    var setMuteCalls: [(host: String, muted: Bool)] = []
    var playCalls: [String] = []
    var pauseCalls: [String] = []

    func configure(
        topology: SonosTopology,
        hosts: [String],
        volumes: [String: Int],
        mutes: [String: Bool],
        transportStates: [String: SonosTransportState]
    ) {
        for host in hosts {
            topologyByHost[host] = topology
        }
        volumesByHost = volumes
        mutesByHost = mutes
        transportStateByHost = transportStates
    }

    func fetchTopology(host: String, port: Int) async throws -> SonosTopology {
        guard let topo = topologyByHost[host] else {
            throw SonosUPnPError.httpError(404)
        }
        return topo
    }

    func getVolume(host: String, port: Int) async throws -> Int {
        volumesByHost[host] ?? 0
    }

    func getMute(host: String, port: Int) async throws -> Bool {
        mutesByHost[host] ?? false
    }

    func setVolume(host: String, port: Int, volume: Int) async throws {
        setVolumeCalls.append((host, volume))
        volumesByHost[host] = volume
    }

    func setMute(host: String, port: Int, muted: Bool) async throws {
        setMuteCalls.append((host, muted))
        mutesByHost[host] = muted
    }

    func getTransportState(host: String, port: Int) async throws -> SonosTransportState {
        transportStateByHost[host] ?? .stopped
    }

    func play(host: String, port: Int) async throws {
        playCalls.append(host)
        transportStateByHost[host] = .playing
    }

    func pause(host: String, port: Int) async throws {
        pauseCalls.append(host)
        transportStateByHost[host] = .paused
    }
}

@Suite("Sonos Topology Parser & Monitor")
@MainActor
struct SonosMonitorTests {

    private static let sampleHouseholdXML = """
    <ZoneGroupState>
      <ZoneGroups>
        <ZoneGroup Coordinator="RINCON_347E5C04FDEB01400" ID="RINCON_347E5C04FDEB01400:2542682466">
          <ZoneGroupMember UUID="RINCON_347E5C04FDEB01400" Location="http://192.168.1.17:1400/xml/device_description.xml" ZoneName="Jacuzzi" AirPlayEnabled="1"/>
          <ZoneGroupMember UUID="RINCON_7828CA58E8B101400" Location="http://192.168.1.14:1400/xml/device_description.xml" ZoneName="Salón" AirPlayEnabled="0">
            <Satellite UUID="RINCON_7828CAE3EB4201400" Location="http://192.168.1.23:1400/xml/device_description.xml" ZoneName="Salón" Invisible="1" AirPlayEnabled="0"/>
            <Satellite UUID="RINCON_7828CAE3E91A01400" Location="http://192.168.1.20:1400/xml/device_description.xml" ZoneName="Salón" Invisible="1" AirPlayEnabled="0"/>
          </ZoneGroupMember>
        </ZoneGroup>
      </ZoneGroups>
    </ZoneGroupState>
    """

    @Test("Parses ZoneGroupState and excludes invisible surround satellites")
    func parsesTopologyExcludingSatellites() {
        let topology = SonosTopologyParser.parseZoneGroupState(Self.sampleHouseholdXML)

        #expect(topology.rooms.count == 2)
        #expect(topology.rooms.map(\.name) == ["Jacuzzi", "Salón"])
        #expect(topology.rooms[0].host == "192.168.1.17")
        #expect(topology.rooms[0].port == 1400)
        #expect(topology.rooms[0].isCoordinator == true)
        #expect(topology.rooms[0].airPlayEnabled == true)
        #expect(topology.rooms[1].host == "192.168.1.14")
        #expect(topology.rooms[1].isCoordinator == false)
        #expect(topology.rooms[1].airPlayEnabled == false)

        #expect(topology.groups.count == 1)
        #expect(topology.groups[0].coordinatorUUID == "RINCON_347E5C04FDEB01400")
        #expect(topology.groups[0].memberNames == ["Jacuzzi", "Salón"])
    }

    @Test("Parses full SOAP GetZoneGroupStateResponse with escaped XML")
    func parsesSOAPResponse() {
        let escaped = Self.sampleHouseholdXML
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        let soap = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
          <s:Body>
            <u:GetZoneGroupStateResponse xmlns:u="urn:schemas-upnp-org:service:ZoneGroupTopology:1">
              <ZoneGroupState>\(escaped)</ZoneGroupState>
            </u:GetZoneGroupStateResponse>
          </s:Body>
        </s:Envelope>
        """
        let topology = SonosTopologyParser.parseSOAPZoneGroupStateResponse(Data(soap.utf8))
        #expect(topology?.rooms.count == 2)
        #expect(topology?.groups.first?.memberNames == ["Jacuzzi", "Salón"])
    }

    @Test("airPlayDisplayName formats grouped and ungrouped Sonos outputs, ignores non-Sonos")
    func formatsAirPlayDisplayName() async {
        let topology = SonosTopologyParser.parseZoneGroupState(Self.sampleHouseholdXML)
        let mock = MockSonosTransport()
        await mock.configure(
            topology: topology,
            hosts: ["192.168.1.17"],
            volumes: ["192.168.1.17": 84, "192.168.1.14": 25],
            mutes: ["192.168.1.17": false, "192.168.1.14": true],
            transportStates: ["192.168.1.17": .playing]
        )

        let monitor = SonosMonitor(transport: mock)
        monitor.registerSeedHost("192.168.1.17")
        await monitor.refreshNow()

        #expect(monitor.airPlayDisplayName(forDeviceName: "Jacuzzi") == "Sonos (Jacuzzi + Salón)")
        #expect(monitor.airPlayDisplayName(forDeviceName: "jacuzzi") == "Sonos (Jacuzzi + Salón)")
        #expect(monitor.airPlayDisplayName(forDeviceName: "HomePod") == nil)
        #expect(monitor.rooms.first(where: { $0.name == "Jacuzzi" })?.volume == 84)
        #expect(monitor.rooms.first(where: { $0.name == "Salón" })?.volume == 25)
        #expect(monitor.rooms.first(where: { $0.name == "Salón" })?.isMuted == true)
        #expect(monitor.isPlaying == true)
    }

    @Test("setVolume debounces writes and setMute + togglePlayPause call UPnP coordinator")
    func controlsVolumeMuteAndPlayPause() async {
        let topology = SonosTopologyParser.parseZoneGroupState(Self.sampleHouseholdXML)
        let mock = MockSonosTransport()
        await mock.configure(
            topology: topology,
            hosts: ["192.168.1.17"],
            volumes: ["192.168.1.17": 50, "192.168.1.14": 20],
            mutes: ["192.168.1.17": false, "192.168.1.14": false],
            transportStates: ["192.168.1.17": .playing]
        )

        let monitor = SonosMonitor(transport: mock)
        monitor.registerSeedHost("192.168.1.17")
        await monitor.refreshNow()

        let salonID = try! #require(monitor.rooms.first(where: { $0.name == "Salón" })?.id)
        let jacuzziID = try! #require(monitor.rooms.first(where: { $0.name == "Jacuzzi" })?.id)

        // Rapid drag should coalesce to final value
        monitor.setVolume(for: salonID, to: 30)
        monitor.setVolume(for: salonID, to: 35)
        monitor.setVolume(for: salonID, to: 42)
        #expect(monitor.rooms.first(where: { $0.id == salonID })?.volume == 42)

        // Mute Jacuzzi immediately
        monitor.setMute(for: jacuzziID, to: true)
        #expect(monitor.rooms.first(where: { $0.id == jacuzziID })?.isMuted == true)

        // Pause group
        monitor.togglePlayPause()
        #expect(monitor.isPlaying == false)

        try? await Task.sleep(for: .milliseconds(150))

        let volCalls = await mock.setVolumeCalls
        let muteCalls = await mock.setMuteCalls
        let pauseCalls = await mock.pauseCalls

        #expect(volCalls.count == 1)
        #expect(volCalls.first?.host == "192.168.1.14")
        #expect(volCalls.first?.volume == 42)
        #expect(muteCalls.count == 1)
        #expect(muteCalls.first?.host == "192.168.1.17")
        #expect(muteCalls.first?.muted == true)
        #expect(pauseCalls == ["192.168.1.17"])
    }
}

import Testing
@testable import FineTune

@Suite("MenuBarScrollVolumeController gesture tracking")
@MainActor
struct MenuBarScrollVolumeControllerTests {
    @Test("First event of a gesture starts from the device volume")
    func firstEventUsesDevice() {
        let start = MenuBarScrollVolumeController.startingFraction(
            accumulated: nil, secondsSinceLastEvent: 0.01, deviceFraction: 0.3
        )
        #expect(start == 0.3)
    }

    @Test("Events inside a gesture keep the accumulated value")
    func continuingGestureKeepsAccumulated() {
        let start = MenuBarScrollVolumeController.startingFraction(
            accumulated: 0.42, secondsSinceLastEvent: 0.05, deviceFraction: 0.4
        )
        #expect(start == 0.42)
    }

    @Test("A pause re-syncs from the device volume")
    func pauseResyncs() {
        let start = MenuBarScrollVolumeController.startingFraction(
            accumulated: 0.42,
            secondsSinceLastEvent: MenuBarScrollVolumeController.gestureTimeout + 0.1,
            deviceFraction: 0.8
        )
        #expect(start == 0.8)
    }
}

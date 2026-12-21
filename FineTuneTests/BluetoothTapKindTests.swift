import Testing
@testable import FineTune

/// Regression coverage for #363: a stream-specific process tap on a Bluetooth output crackles
/// (gapped buffers with sub-tap drift compensation off, sample insert/delete with it on), while a
/// stereo mixdown tap on the same aggregate is clean. Bluetooth sources must use the mixdown.
@Suite("Process tap kind per output transport")
struct BluetoothTapKindTests {

    @Test("Bluetooth tap source uses a stereo mixdown tap")
    func bluetoothUsesMixdown() {
        #expect(!ProcessTapController.shouldUseStreamSpecificTap(sourceIsBluetooth: true))
    }

    @Test("Wired/USB/built-in tap source keeps the stream-specific tap (multichannel mapping)")
    func wiredKeepsStreamTap() {
        #expect(ProcessTapController.shouldUseStreamSpecificTap(sourceIsBluetooth: false))
    }
}

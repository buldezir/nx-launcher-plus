import Foundation
import GameController
import Testing

/// Makes the test process look like a dmhost to NXRemote, which only acts in one.
@_cdecl("dm_pad_set_player")
public func fakePadSetPlayer(_ player: Int32, _ buttons: UInt64, _ lx: Int32, _ ly: Int32, _ rx: Int32, _ ry: Int32) {}

/// NXRemote with NXL_SWAP_FACE=1 trades GCExtendedGamepad's A/B and X/Y getters for pads dmhost reads by position, so
/// dmhost's own positional mapping lands every face button on the Switch button its label names.
@Test func nxremoteSwapsFaceButtonsOfPadsReadByPosition() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let lib = ["arm64-apple-macosx/debug", "debug", "arm64-apple-macosx/release", "release"]
        .map { root.appendingPathComponent(".build/\($0)/libNXRemote.dylib").path }
        .first { FileManager.default.fileExists(atPath: $0) }
    let path = try #require(lib, "libNXRemote.dylib not built")

    let controller = GCController.withExtendedGamepad()   // a generic pad: read by position
    let pad = try #require(controller.extendedGamepad)
    let (a, b, x, y) = (pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY)

    setenv("NXL_SWAP_FACE", "1", 1)
    defer { unsetenv("NXL_SWAP_FACE") }
    #expect(dlopen(path, RTLD_NOW) != nil)

    #expect(pad.buttonA === b)
    #expect(pad.buttonB === a)
    #expect(pad.buttonX === y)
    #expect(pad.buttonY === x)
}

import CoreGraphics
import Foundation
import Testing
@testable import NXLauncherPlus

private func pad(_ buttons: UInt32 = 0, lx: Int16 = 0, ly: Int16 = 0, lt: UInt8 = 0, rt: UInt8 = 0) -> GamepadState {
    GamepadState(index: 0, activeMask: 1, buttons: buttons, leftTrigger: lt, rightTrigger: rt, lx: lx, ly: ly, rx: 0, ry: 0)
}

@Test func dsuCRCIsZlibs() {
    #expect(DSUServer.crc32(Array("123456789".utf8)) == 0xCBF4_3926)
}

@Test func dsuPacketIsWhatMacNativeGamesDecodes() {
    var p = DSUServer.Pad()
    p.buttons1 = 0x40; p.buttons2 = 0x20; p.ly = 255
    let packet = DSUServer.packet(pad: p, motion: DSUServer.Motion(acc: SIMD3(0, 0, -1), gyro: SIMD3(10, 20, 30)), stamp: 1234, sequence: 7)
    #expect(packet.count == 100)
    #expect(Array(packet[0..<4]) == Array("DSUS".utf8))
    #expect(UInt16(packet[4]) | UInt16(packet[5]) << 8 == 1001)
    #expect(Int(packet[6]) | Int(packet[7]) << 8 == 84)                           // 16 + 84 = the whole packet
    func u32(_ o: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(packet[o + $1]) << (8 * UInt32($1)) } }
    #expect(u32(16) == 0x100002)
    var zeroed = packet; zeroed[8...11] = [0, 0, 0, 0]
    #expect(u32(8) == DSUServer.crc32(zeroed))                                     // dsu_crc skips its own field
    #expect(packet[20] == 0 && packet[21] == 2 && packet[31] == 1)                // slot 0, connected, active
    #expect(u32(32) == 7)
    #expect(packet[36] == 0x40 && packet[37] == 0x20 && packet[41] == 255)
    #expect(u32(68) == 1234)
    #expect(Float(bitPattern: u32(84)) == -1 && Float(bitPattern: u32(88)) == 10 && Float(bitPattern: u32(96)) == 30)
}

@Test func dsuPacketWithoutMotionLeavesTheGamesOwn() {
    let packet = DSUServer.packet(pad: .init(), motion: nil, stamp: 0, sequence: 1)
    #expect(packet[68..<100].allSatisfy { $0 == 0 })   // zero timestamp and sensors: the game keeps its controller's motion
}

@Test func clientControllerBecomesADSUPad() {
    // XInput A (bottom) is DSU south, B (right) east; d-pad down, Options and the sticks' clicks in byte 36
    var p = DSUInputSink.pad(pad(MLButton.a | MLButton.down | MLButton.play | MLButton.lsClick | MLButton.rsClick))
    #expect(p.buttons2 == 0x20 && p.buttons1 == 0x40 | 0x08 | 0x02 | 0x04)
    p = DSUInputSink.pad(pad(MLButton.b | MLButton.x | MLButton.y | MLButton.lb | MLButton.rb))
    #expect(p.buttons2 == 0x40 | 0x10 | 0x80 | 0x04 | 0x08)
    p = DSUInputSink.pad(pad(lt: 200, rt: 20))
    #expect(p.buttons2 == 0x01 && p.leftTrigger == 200 && p.rightTrigger == 20)   // ZL past the threshold, ZR not yet
    // by label: Xbox A to the right (Switch A), B to the bottom, X to the top, Y to the left
    p = DSUInputSink.pad(pad(MLButton.a), byPosition: false)
    #expect(p.buttons2 == 0x40)
    p = DSUInputSink.pad(pad(MLButton.b | MLButton.x | MLButton.y), byPosition: false)
    #expect(p.buttons2 == 0x20 | 0x80 | 0x10)
    p = DSUInputSink.pad(pad(lx: -32768, ly: 32767))
    #expect(p.lx == 0 && p.ly == 255 && p.rx == 128)                              // left, and up is 255 (forward)
}

@Test func motionReachesTheGameAsAnAppleControllersWould() {
    // dsu_decode: acc as sent; rotation = (pitch, -roll, yaw) in rad/s
    let acc = SIMD3<Float>(0.1, -0.2, -0.97), rot = SIMD3<Float>(0.5, -1.25, 2)
    let m = DSUInputSink.motion(acc: acc, rot: rot)
    let rad = Float.pi / 180
    let decoded = SIMD3(m.gyro.x * rad, -m.gyro.z * rad, m.gyro.y * rad)
    #expect(m.acc == acc)
    #expect(abs(decoded.x - rot.x) < 1e-5 && abs(decoded.y - rot.y) < 1e-5 && abs(decoded.z - rot.z) < 1e-5)
}

@Test func streamDisplayCaptureLeavesTheTitleBarOut() {
    // a MacNativeGames window below the menu bar (30) on a display made 1080 + 30 + 32 tall for a 1080p client
    let display = CGRect(x: 1920, y: 1080, width: 1920, height: 1142)
    let window = CGRect(x: 1920, y: 1110, width: 1920, height: 1112)
    #expect(CaptureSource.sourceRect(window: window, display: display, titleBar: 32) == CGRect(x: 0, y: 62, width: 1920, height: 1080))
    // a full-screen window is shown whole, title bar or not
    #expect(CaptureSource.sourceRect(window: display, display: display, titleBar: 32) == CGRect(x: 0, y: 0, width: 1920, height: 1142))
    #expect(CaptureSource.sourceRect(window: CGRect(x: 0, y: 0, width: 800, height: 600), display: display, titleBar: 32) == nil)
}

@Test func onlyTheDesktopAndPlainTargetsAreUncut() {
    #expect(CaptureSource.sourceRect(.window(pid: 1), window: CGRect(x: 0, y: 0, width: 100, height: 100)) == nil)
    #expect(CaptureSource.sourceRect(.display(1), window: nil) == nil)
}

@Test func standInDisplayIsRecognised() {
    #expect(StreamDisplays.isStandIn(vendor: 0x756E_6B6E, model: 0x7669_7274))   // "unkn" / "virt"
    #expect(!StreamDisplays.isStandIn(vendor: 0x4E58, model: 0x4C50))           // ours
    #expect(!StreamDisplays.isStandIn(vendor: 0x0610, model: 0xA050))           // an Apple monitor
}

@Test func hostCertificateVersionIsRead() {
    // a v1 certificate as LibreSSL's `req -x509` made it, and a v3 one with -addext
    let v1 = Data(base64Encoded: "MIICwjCCAaoCCQCq2wtuQSG4/zANBgkqhkiG9w0BAQsFADAjMSEwHwYDVQQDDBhTdW5zaGluZSBHYW1lc3RyZWFtIEhvc3QwHhcNMjYxMTI1MTgyNjExWhcNMjYxMTI2MTgyNjExWjAjMSEwHwYDVQQDDBhTdW5zaGluZSBHYW1lc3RyZWFtIEhvc3QwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDHBQAUa/ikKkiXDrTEDmbv+ZnrzP+EaBTIBado4OvR8+10iAuBVHD7yq4pHdkkp0UIGORJdwQJSIudI8ZruAXpPNVcrobWT3Fmdw/ib7LnACe2qCQJP39BDLhDeuCZV+awt2fc19vCkLaI/Gmy4Jq4kzPzccDs3UtdFdWRfT0CjLpzaZgkd9kOuhFz57iVZmpZlP6pI26XimbekRJTVpLsO8wxsffTqfrU8LBJ4H5ZCRRLS+gWchDdSGJQ1759wEBHzOt6EXiaDH6OQ/DN72UV66A+i8turQLFtHdHODosH7xRPAd3SM8ZMyCbwLGmryyGSMbX4pFi90R7Xxb6sashAgMBAAEwDQYJKoZIhvcNAQELBQADggEBAFF5QvVySnyBKTOWE9kulCNmsFI+VtXU6Ca4/OYOWcyci92lDbfYHa7EGuFGvX+2OVOhpY2GoauU9RD5I4clOWQotiO3nwci7s3OzZ9FJ7Xsbtp7VLiTKvjsvZNuNbYAuoL58sNacsR4aexWqm6awoEMjM3OV3+HZEJQlZ8jbSDSr1qh1Lv4fCYPryCamusnHiAtHarJk1PFA8/vb5Y4Hhp9bjcKbfxAp1PfN7rjF2TIrNolnR0u1C75gjES/r1yJtQ4QjOv2uajFdZikKETZiS9940wYoKyNcGunQyB7zFOJRR7iFXMbSt482ONOa9KbNd2ImqLUcfffPua5zZrcUQ=")!
    let v3 = Data(base64Encoded: "MIIDCDCCAfCgAwIBAgIJAIhsooWSvcPbMA0GCSqGSIb3DQEBCwUAMCMxITAfBgNVBAMMGFN1bnNoaW5lIEdhbWVzdHJlYW0gSG9zdDAeFw0yNjExMjUxODI1MzdaFw00NjExMjAxODI1MzdaMCMxITAfBgNVBAMMGFN1bnNoaW5lIEdhbWVzdHJlYW0gSG9zdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAKk8U8xsH5aSu0NHL/SNJNxKlGAMynG3DJLexXjsU/T5XNyq1TA82DvvGtxN2oRLBsCQkAeyUCm0ZUCmSpWdqN+P6EEYSZPOCDgb7cN3dOM6KLS7jcqQbguEatoqofJVWAIc3irewDoRyX9joCkp1frLZSTD2q1QfPyRHhXGDk9d/Oc9t64XONvM1mERLYPDf1fB8C1WZF0N0AdpXPIPu/vjBIW3QiTq+eU8XnOLbSTWylpe3cGazQtQaLWGnjBeG5zzjmHh1kPa05jgCK3tvBKGUOAkG+U7wsHv5HCRFUci9OiKqzcoJSd3fUOtZHfSGry6wacuj3XFqeNPA0vzvK0CAwEAAaM/MD0wDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCBaAwHQYDVR0lBBYwFAYIKwYBBQUHAwEGCCsGAQUFBwMCMA0GCSqGSIb3DQEBCwUAA4IBAQBizmLDJQ7KE2yHDfP11nRmRbsg2aWJGAMigpJE+iGxmkcbHhMNL2Gc3CupFU7vffUsIYIS/dpTzxrwEBKZQi0cz2mdbNOKvFPltd2eywcHjSfrEijZl5zrF5Lz0UrQRi5F23uVW4pKEZwnzrkSwd6KNGRa+J+21/FG9TzWGJrN2GaFy0Xc4uTSYXtUQJjlEhWF/wVZFlrZ1ogAxENtRt4W77b0QHc3dt6g4eIk6DyNjM0iDsikbMiBM1spXtJ3jt5wJi7YHnkl+EMmFA5htjxpfkedl8mxPVXjfCAxInStqiUDP80vAqSYSMslyPKLq4J4Rzzguj4ROCsqg9T81DQf")!
    #expect(DER.certificateVersion(v1) == 1)
    #expect(DER.certificateVersion(v3) == 3)
    #expect(DER.certificateVersion(Data([0x30, 0x00])) == nil)
}

import CoreImage
import Foundation
import Testing
@testable import film_workflow

struct BroadcastNetworkInputTests {
    @Test func endpointAndResourceValidation() throws {
        let endpoint = try #require(WHEPEndpoint.url("https://media.example/live/whep"))
        for address in ["http://media.example/whep", "https://u:p@media.example", "https://media.example/whep?token=secret",
                        "https://media.example/whep#fragment", "https://", "not a URL"] {
            #expect(WHEPEndpoint.url(address) == nil)
        }
        #expect(WebRTCSignaling.resource("session/123", relativeTo: endpoint)?.path == "/live/session/123")
        for location in ["https://other.example/session", "http://media.example/session",
                         "https://media.example:8080/s", endpoint.absoluteString] {
            #expect(WebRTCSignaling.resource(location, relativeTo: endpoint) == nil)
        }
    }

    @Test func aspectFillKeepsLegacyPlacementOptIn() throws {
        let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 320))
        let band = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 50))
        let frame = band.composited(over: image)
        var source = BroadcastSource(name: "Square", kind: .image, locator: "still")
        func bottomPixel() throws -> [UInt8] {
            let rendered = try #require(BroadcastCompositor.layer(frame, source: source, elapsed: 0, movement: 0, exiting: nil))
            var pixel = [UInt8](repeating: 0, count: 4)
            CIContext().render(rendered, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 50, y: 30, width: 1, height: 1),
                               format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return pixel
        }
        #expect(try bottomPixel() == [0, 0, 255, 255])
        source.preserveAspectRatio = true
        #expect(try bottomPixel() == [255, 0, 0, 255])
    }

    @Test func deviceDeduplicationAndLiveFrames() {
        let camera = BroadcastSource(name: "Capture", kind: .camera, locator: "device")
        let usb = BroadcastSource(name: "USB", kind: .uvc, locator: "device")
        #expect(BroadcastInputKey(camera) == BroadcastInputKey(usb))
        let remote = BroadcastSource(name: "Remote", kind: .webRTC, locator: "https://media.example/whep")
        let input = BroadcastInput(key: BroadcastInputKey(remote), clock: RecordingClock(), changed: {})
        #expect(!input.isReady(at: 1))
        input.remoteVideo(CIImage(color: .red))
        #expect(input.isReady(at: 1))
        #expect(input.samples.image(at: 1) != nil)
        input.fail("Disconnected")
        input.remoteVideo(CIImage(color: .blue))
        #expect(!input.isReady(at: 1))
        #expect(input.samples.image(at: 1) == nil)
    }
}

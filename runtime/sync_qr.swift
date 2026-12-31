import AVFoundation
import Foundation

// Capture only QR metadata. No frame is written to disk.
final class Reader: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        for case let code as AVMetadataMachineReadableCodeObject in objects {
            if let text = code.stringValue, text.hasPrefix("jimaku:1:") {
                print(text)
                exit(0)
            }
        }
    }
}
let session = AVCaptureSession()
let reader = Reader()
let output = AVCaptureMetadataOutput()
guard let camera = AVCaptureDevice.default(for: .video),
      let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { exit(1) }
session.addInput(input)
guard session.canAddOutput(output) else { exit(1) }
session.addOutput(output)
guard output.availableMetadataObjectTypes.contains(.qr) else { exit(1) }
output.metadataObjectTypes = [.qr]
output.setMetadataObjectsDelegate(reader, queue: .main)
session.startRunning()
RunLoop.main.run(until: Date().addingTimeInterval(60))
exit(1)

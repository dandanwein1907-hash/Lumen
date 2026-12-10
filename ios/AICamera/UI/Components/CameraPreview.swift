import AVFoundation
import SwiftUI
import UIKit

/// AVCaptureVideoPreviewLayer host (GPU-composited, zero-copy) with UIKit gestures for
/// tap-to-focus, long-press AE/AF lock and pinch-to-zoom.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var onLayer: (AVCaptureVideoPreviewLayer) -> Void
    var onTap: (CGPoint) -> Void
    var onLongPress: (CGPoint) -> Void
    var onPinch: (_ scale: CGFloat, _ began: Bool) -> Void

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        v.backgroundColor = .black
        let c = context.coordinator
        v.addGestureRecognizer(UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap(_:))))
        let lp = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.longPress(_:)))
        lp.minimumPressDuration = 0.6
        v.addGestureRecognizer(lp)
        v.addGestureRecognizer(UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinch(_:))))
        onLayer(v.previewLayer)
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject {
        var parent: CameraPreview
        init(parent: CameraPreview) { self.parent = parent }

        @objc func tap(_ g: UITapGestureRecognizer) { parent.onTap(g.location(in: g.view)) }
        @objc func longPress(_ g: UILongPressGestureRecognizer) {
            if g.state == .began { parent.onLongPress(g.location(in: g.view)) }
        }
        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began: parent.onPinch(g.scale, true)
            case .changed: parent.onPinch(g.scale, false)
            default: break
            }
        }
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            // UI is portrait-locked; keep the preview portrait (connections are rebuilt on camera switch).
            if let conn = previewLayer.connection, conn.isVideoRotationAngleSupported(90), conn.videoRotationAngle != 90 {
                conn.videoRotationAngle = 90
            }
        }
    }
}

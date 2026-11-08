import AVFoundation
import SwiftUI

/// Shown instead of a camera view when camera access is off, with the way to turn it back on.
struct CameraAccessNotice: View {
    /// What the camera is for here: "the optical handshake", "talk-group codes".
    let what: String
    @Environment(\.openURL) private var openURL

    static var isDenied: Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted: return true
        default: return false
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 34))
                .foregroundStyle(NX.textDim)
            Text("Camera access is off")
                .font(NX.label(16, .semibold))
                .foregroundStyle(NX.text)
            Text("NXTPTT needs the camera for \(what). Turn it on in Settings › Apps › NXTPTT › Camera.")
                .font(NX.body(14))
                .foregroundStyle(NX.textDim)
                .multilineTextAlignment(.center)
            Button("OPEN SETTINGS") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .buttonStyle(NXButtonStyle(kind: .glass))
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glass(cornerRadius: 24, glow: 0.2)
    }
}

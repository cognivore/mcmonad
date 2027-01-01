import MCCapture
import MCWindowModel
import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers

// AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).

/// What saving a window for later keeps of it: its picture as a PNG and the
/// text read off that picture, both at the moment it was saved. Unlike the
/// screen index, which never writes what it reads, this writes both on
/// purpose: the user asked for this window to be kept. The picture goes to
/// a private temporary file that `later save` moves into the inbox; both
/// stay on this Mac.
enum LaterCapture {
    struct Taken: Sendable {
        /// The temporary PNG's absolute path, when one was written.
        let screenshot: String?
        let text: String?
        /// Why the screenshot or the text is missing, in words.
        let missing: [String]
    }

    /// Off the main actor. `displays` are the attached displays, read on
    /// the main actor: the window is captured at its own display's scale.
    static func take(windowId: UInt32, pid: Int32, displays: [CaptureGeometry.Display]) async -> Taken {
        let image: CGImage
        do {
            guard let target = WindowTarget(observed: (windowId, pid)),
                  let captured = try await WindowCapture(displays: displays).image(of: target) else {
                return Taken(screenshot: nil, text: nil, missing: ["No screenshot: the original window is no longer available."])
            }
            image = captured
        } catch {
            return Taken(screenshot: nil, text: nil, missing: [denied(error)])
        }
        let text = VisionReader.recognise(image).joined(separator: "\n")
        var missing: [String] = []
        let path: String?
        switch write(image) {
        case .success(let p): path = p
        case .failure(let why): path = nil; missing.append("No screenshot: \(why)")
        }
        if text.isEmpty { missing.append("No text could be read off the window.") }
        return Taken(screenshot: path, text: text.isEmpty ? nil : text, missing: missing)
    }

    private static func denied(_ error: Error) -> String {
        if let e = error as? SCStreamError, e.code == .userDeclined {
            return "No screenshot: MCMonadCore.app does not have Screen & System Audio Recording (System Settings ▸ Privacy & Security)."
        }
        return "No screenshot: capturing the window failed (\(error.localizedDescription))."
    }

    /// Write `image` as a PNG in this user's temporary directory, readable
    /// by this user only.
    private static func write(_ image: CGImage) -> Result<String, CaptureWriteError> {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcmonad-later-\(UUID().uuidString).png").path
        guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                         UTType.png.identifier as CFString, 1, nil) else {
            return .failure(CaptureWriteError("could not open \(path) for writing"))
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            return .failure(CaptureWriteError("writing \(path) failed"))
        }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            try? FileManager.default.removeItem(atPath: path)
            return .failure(CaptureWriteError("could not make \(path) private: \(error.localizedDescription)"))
        }
        return .success(path)
    }

    struct CaptureWriteError: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }
}

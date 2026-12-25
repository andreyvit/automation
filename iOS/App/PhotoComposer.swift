import AutomationMobileCore
import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PhotoComposer: View {
    let appState: AppState
    let camera: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var recipient: BotProfile?
    @State private var opened = false
    @State private var presenting = false
    @State private var cancelled = false
    @State private var image: CGImage?
    @State private var crop = PhotoAttachment.full
    @State private var editing = false
    @State private var sending = false
    @State private var jpeg: Data?
    @State private var error: String?

    init(appState: AppState, camera: Bool) {
        self.appState = appState
        self.camera = camera
        _recipient = State(initialValue: appState.selectedBot)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let image {
                    PhotoCropView(image: image, crop: $crop, editing: editing)
                        .padding(.horizontal, 24)
                    if editing {
                        Text("Drag the corners to frame the photo.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 24) {
                        if crop != PhotoAttachment.full {
                            Button("Reset") { crop = PhotoAttachment.full }
                        }
                        Button(editing ? "Done" : "Crop", systemImage: editing ? "checkmark" : "crop") {
                            editing.toggle()
                        }
                    }
                    .disabled(sending)
                } else if error == nil {
                    ProgressView("Preparing photo…")
                }
                if let error {
                    Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if image == nil, recipient != nil {
                        Button("Try Again") { Task { await openPicker() } }
                    }
                }
                if image != nil, !editing {
                    Button {
                        send()
                    } label: {
                        Label(sending ? "Sending…" : "Send", systemImage: "paperplane.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(sending || recipient == nil)
                }
            }
            .padding()
            .navigationTitle(recipient.map { "Photo for \($0.name)" } ?? "Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(sending)
                }
            }
        }
        .interactiveDismissDisabled(sending)
        .onChange(of: crop) { jpeg = nil; error = nil }
        .task {
            // The sheet reappears while the provider may still be downloading from iCloud.
            guard !opened else { return }
            opened = true
            await openPicker()
        }
        .fullScreenCover(isPresented: $presenting, onDismiss: {
            if cancelled { dismiss() }
        }) {
            SystemPhotoPicker(camera: camera, cancel: {
                cancelled = true
                presenting = false
            }, picked: { load in
                presenting = false
                Task {
                    do { image = try await load() }
                    catch { self.error = "Couldn’t open this photo. Try another one." }
                }
            })
            .ignoresSafeArea()
            .interactiveDismissDisabled()
        }
    }

    private func openPicker() async {
        error = nil
        guard recipient != nil else { error = "Choose an agent first."; return }
        if camera {
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                error = "This device has no available camera."
                return
            }
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                error = "Allow camera access in Settings → Apps → Automation."
                return
            }
        }
        if !Task.isCancelled { presenting = true }
    }

    private func send() {
        guard let image, let recipient, !sending else { return }
        sending = true
        error = nil
        Task {
            defer { sending = false }
            do {
                if jpeg == nil {
                    jpeg = try await Task.detached(priority: .userInitiated) { [crop] in
                        try PhotoAttachment.jpeg(image, crop: crop)
                    }.value
                }
                guard let jpeg else { return }
                try await appState.sendPhoto(jpeg: jpeg, botID: recipient.id)
                dismiss()
            } catch let failure as PhotoSendError {
                self.error = failure.errorDescription
            } catch {
                self.error = jpeg == nil ? "Couldn’t prepare this photo. Try a smaller crop."
                    : "Couldn’t confirm delivery. Tap Send to retry."
            }
        }
    }
}

private struct SystemPhotoPicker: UIViewControllerRepresentable {
    let camera: Bool
    let cancel: () -> Void
    let picked: (@escaping @MainActor () async throws -> CGImage) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIViewController {
        if camera {
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.mediaTypes = [UTType.image.identifier]
            picker.cameraCaptureMode = .photo
            picker.delegate = context.coordinator
            return picker
        }
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate, PHPickerViewControllerDelegate {
        let picker: SystemPhotoPicker
        init(_ picker: SystemPhotoPicker) { self.picker = picker }

        func imagePickerControllerDidCancel(_ controller: UIImagePickerController) { picker.cancel() }

        func imagePickerController(_ controller: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard let photo = info[.originalImage] as? UIImage, let pixels = photo.cgImage else {
                picker.picked { throw PhotoAttachment.Failure.unreadable }
                return
            }
            let orientation = CGImagePropertyOrientation(photo.imageOrientation)
            picker.picked {
                try await Task.detached(priority: .userInitiated) {
                    try PhotoAttachment.camera(pixels, orientation: orientation)
                }.value
            }
        }

        func picker(_ controller: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else { picker.cancel(); return }
            picker.picked {
                try await withCheckedThrowingContinuation { continuation in
                    // The file only exists for the duration of this callback.
                    provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
                        guard let url else {
                            continuation.resume(throwing: PhotoAttachment.Failure.unreadable)
                            return
                        }
                        continuation.resume(with: Result { try PhotoAttachment.library(url) })
                    }
                }
            }
        }
    }
}

private extension CGImagePropertyOrientation {
    init(_ orientation: UIImage.Orientation) {
        switch orientation {
        case .up: self = .up
        case .down: self = .down
        case .left: self = .left
        case .right: self = .right
        case .upMirrored: self = .upMirrored
        case .downMirrored: self = .downMirrored
        case .leftMirrored: self = .leftMirrored
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}

private struct PhotoCropView: View {
    let image: CGImage
    @Binding var crop: CGRect
    let editing: Bool

    var body: some View {
        let full = CGSize(width: image.width, height: image.height)
        let rect = crop.applying(CGAffineTransform(scaleX: full.width, y: full.height)).integral
        let visible = editing || crop == PhotoAttachment.full ? image : image.cropping(to: rect) ?? image
        Image(decorative: visible, scale: 1)
            .resizable().scaledToFit()
            .overlay {
                if editing {
                    GeometryReader { geometry in
                        let size = geometry.size
                        let frame = crop.applying(CGAffineTransform(scaleX: size.width, y: size.height))
                        Path { path in
                            path.addRect(CGRect(origin: .zero, size: size))
                            path.addRect(frame)
                        }
                        .fill(.black.opacity(0.6), style: FillStyle(eoFill: true))
                        Rectangle().stroke(.white, lineWidth: 1)
                            .frame(width: frame.width, height: frame.height)
                            .position(x: frame.midX, y: frame.midY)
                        ForEach(0..<4) { index in
                            let left = index.isMultiple(of: 2)
                            let top = index < 2
                            Circle().fill(.white).shadow(radius: 2)
                                .frame(width: 16, height: 16)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("photo"))
                                    .onChanged { drag in
                                        let x = min(1, max(0, drag.location.x / size.width))
                                        let y = min(1, max(0, drag.location.y / size.height))
                                        let w = min(crop.width, 44 / size.width)
                                        let h = min(crop.height, 44 / size.height)
                                        let x0 = left ? min(x, crop.maxX - w) : crop.minX
                                        let y0 = top ? min(y, crop.maxY - h) : crop.minY
                                        let x1 = left ? crop.maxX : max(x, crop.minX + w)
                                        let y1 = top ? crop.maxY : max(y, crop.minY + h)
                                        crop = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                                    })
                                .position(x: left ? frame.minX : frame.maxX, y: top ? frame.minY : frame.maxY)
                        }
                    }
                    .coordinateSpace(name: "photo")
                }
            }
    }
}

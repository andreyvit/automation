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
    @State private var ready = false
    @State private var presenting = false
    @State private var cancelled = false
    @State private var image: CGImage?
    @State private var crop = PhotoAttachment.full
    @State private var editing = false
    @State private var scope: String?
    @State private var pending: PhotoAttachment.Selection?
    @State private var saveError: String?
    @State private var error: String?

    init(appState: AppState, camera: Bool) {
        self.appState = appState
        self.camera = camera
        _recipient = State(initialValue: appState.selectedBot)
        _scope = State(initialValue: appState.photoScope)
    }

    var body: some View {
        Group {
            if !ready {
                Color.clear.task { await prepare() }
            } else if camera {
                SystemCamera(cancel: { if pending == nil { dismiss() } }, confirm: submit)
                    .ignoresSafeArea()
            } else {
                library
            }
        }
        .disabled(pending != nil)
        .overlay {
            if pending != nil && saveError == nil {
                PhotoSaveProgress()
            }
        }
        .onDisappear { endPreparation() }
        .interactiveDismissDisabled(camera || pending != nil)
        .alert("Photo not saved", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("Retry Save") { save() }
            Button("Discard Photo", role: .destructive) { endPreparation(); dismiss() }
        } message: {
            Text(saveError ?? "")
        }
    }

    private func prepare() async {
        guard let original = recipient else { fail("Choose an agent first."); return }
        if camera {
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                fail("This device has no available camera.")
                return
            }
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                fail("Allow camera access in Settings → Apps → Automation.")
                return
            }
        }
        guard !Task.isCancelled else { return }
        let available = await appState.preparePhotoCapture()
        guard !Task.isCancelled else { return }
        guard available else {
            if appState.photoError == nil { appState.reportPhotoError("Couldn’t prepare this chat for photos.") }
            dismiss()
            return
        }
        guard let scope, scope == appState.photoScope,
              let selected = appState.selectedBot, selected.id == original.id,
              original.routeId?.isEmpty != false || original.routeId == selected.routeId else {
            fail("The selected chat changed. Open the photo picker again.")
            return
        }
        guard selected.routeId?.isEmpty == false else {
            fail("This chat isn’t ready for photos. Reconnect and try again.")
            return
        }
        recipient = selected
        presenting = !camera
        ready = true
    }

    private var library: some View {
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
                    if !editing {
                        Button {
                            submit(.library(image, crop: crop))
                        } label: {
                            Label("Send", systemImage: "paperplane.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                } else if let error {
                    Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Try Again") { self.error = nil; presenting = true }
                } else {
                    ProgressView("Preparing photo…")
                }
            }
            .padding()
            .navigationTitle(recipient.map { "Photo for \($0.name)" } ?? "Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .fullScreenCover(isPresented: $presenting, onDismiss: {
            if cancelled { dismiss() }
        }) {
            LibraryPicker { provider in
                cancelled = provider == nil
                presenting = false
                guard let provider else { return }
                provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { @Sendable url, _ in
                    // The file exists only for the duration of this callback.
                    let result = url.flatMap { try? PhotoAttachment.library($0) }
                    Task { @MainActor in
                        image = result
                        if result == nil { error = "Couldn’t open this photo. Try another one." }
                    }
                }
            }
            .ignoresSafeArea()
            .interactiveDismissDisabled()
        }
    }

    private func fail(_ message: String) {
        dismiss()
        appState.reportPhotoError(message)
    }

    private func submit(_ selection: PhotoAttachment.Selection?) {
        guard pending == nil, let recipient else { return }
        guard let selection else { fail("Couldn’t read the camera photo. Try again."); return }
        pending = selection
        // Protect the picker from programmatic dismissal through a failed save and any retries.
        appState.beginPhotoPreparation(botID: recipient.id)
        save()
    }

    private func endPreparation() {
        guard pending != nil, let recipient else { return }
        pending = nil
        appState.endPhotoPreparation(botID: recipient.id)
    }

    private func save() {
        guard let pending, let scope, let recipient, let routeID = recipient.routeId else { return }
        saveError = nil
        let destination = PhotoAttachment.Destination(scope: scope, botID: recipient.id, routeID: routeID)
        appState.acceptPhoto(pending, to: destination) { message in
            if let message { saveError = message }
            else { endPreparation(); dismiss() }
        }
    }
}

private struct PhotoSaveProgress: View {
    @State private var visible = false

    var body: some View {
        ZStack {
            if visible {
                ProgressView("Saving photo…")
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .task {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            visible = true
        }
    }
}

extension AppState {
    // The picker closes only after the local insert. No network work on the critical path.
    fileprivate func acceptPhoto(_ selection: PhotoAttachment.Selection, to destination: PhotoAttachment.Destination,
                                 finished: @escaping @MainActor (String?) -> Void) {
        let background = PhotoPreparationTime()
        selection.handoff(to: destination) { [self] jpeg, target in
            try await sendPhoto(jpeg: jpeg, botID: target.botID, routeID: target.routeID, scope: target.scope)
        } finished: { message in
            finished(message)
            background.end()
        }
    }

    func photoThumbnail(id: String) async -> Data? {
        guard !Task.isCancelled, let scope = photoScope, let bot = selectedBot,
              voiceState.pendingPhotoIDs.contains(id), let jpeg = await photoJPEG(id: id),
              !Task.isCancelled else { return nil }
        let thumbnail = await PhotoThumbnailer.shared.make(jpeg)
        guard !Task.isCancelled, scope == photoScope, bot.id == selectedBot?.id,
              bot.routeId == selectedBot?.routeId, voiceState.pendingPhotoIDs.contains(id) else { return nil }
        return thumbnail
    }
}

private actor PhotoThumbnailer {
    static let shared = PhotoThumbnailer()
    func make(_ jpeg: Data) -> Data? { PhotoAttachment.thumbnail(jpeg) }
}

/// Give encoding and the local write time to finish if the phone locks after Use Photo.
@MainActor
private final class PhotoPreparationTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "Queue photo") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

private struct SystemCamera: UIViewControllerRepresentable {
    let cancel: () -> Void
    let confirm: (PhotoAttachment.Selection?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let picker: SystemCamera
        init(_ picker: SystemCamera) { self.picker = picker }

        func imagePickerControllerDidCancel(_ controller: UIImagePickerController) { picker.cancel() }

        func imagePickerController(_ controller: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard let photo = info[.originalImage] as? UIImage, let pixels = photo.cgImage else {
                picker.confirm(nil)
                return
            }
            picker.confirm(.camera(pixels, orientation: CGImagePropertyOrientation(photo.imageOrientation)))
        }
    }
}

private struct LibraryPicker: UIViewControllerRepresentable {
    let picked: (NSItemProvider?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let picker: LibraryPicker
        init(_ picker: LibraryPicker) { self.picker = picker }

        func picker(_ controller: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.picked(results.first?.itemProvider)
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

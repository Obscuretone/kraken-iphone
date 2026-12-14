import CoreTransferable
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct PickedPhoto: Transferable {
    let attachment: Attachment
    private static let maxPixels = 3072

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            PickedPhoto(attachment: try read(received.file))
        }
    }

    static func read(_ url: URL) throws -> Attachment {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw KrakenFailure("Kraken could not open the selected photo.")
        }
        let name = url.deletingPathExtension().lastPathComponent
        if let identifier = CGImageSourceGetType(source),
           let suffix = UTType(identifier as String)?.preferredFilenameExtension,
           Attachment.imageExtensions.contains(suffix),
           let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Attachment.imageLimit {
            return Attachment(name: "\(name).\(suffix)", data: try Data(contentsOf: url))
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw KrakenFailure("Kraken could not open the selected photo.")
        }
        return try jpeg(UIImage(cgImage: image), name: name)
    }

    static func capture(_ image: UIImage) throws -> Attachment {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let ratio = min(image.scale, CGFloat(maxPixels) / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return try jpeg(resized, name: "Camera photo")
    }

    private static func jpeg(_ image: UIImage, name: String) throws -> Attachment {
        guard let data = image.jpegData(compressionQuality: 0.85) else {
            throw KrakenFailure("Kraken could not prepare the photo.")
        }
        return Attachment(name: "\(name).jpg", data: data)
    }
}

struct AttachmentCamera: UIViewControllerRepresentable {
    let finish: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let finish: (UIImage?) -> Void

        init(finish: @escaping (UIImage?) -> Void) { self.finish = finish }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(nil) }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish(info[.originalImage] as? UIImage)
        }
    }
}

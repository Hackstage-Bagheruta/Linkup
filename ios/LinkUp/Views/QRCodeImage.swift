import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// One QR renderer for the app, extracted verbatim from `QRPairingSheet` (`MessagesView.swift`) so the
/// attendee-facing pairing code and the IOS-UWB-SPIKE (89220f17) debug token code are drawn by the same
/// code path. The spike's rule is reuse, not reimplementation: a second QR writer would be a second thing
/// to get wrong, and the payload reaching a scanner is the only part of this exchange that matters.
///
/// Unchanged from the original: correction level `M`, an 8× pixel scale, and a caller-supplied
/// `CIContext` so a screen that redraws can keep one context alive.
enum QRCodeImage {
    static func make(from string: String,
                     scale: CGFloat = 8,
                     context: CIContext = CIContext()) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

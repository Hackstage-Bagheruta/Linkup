package org.linkup.app.ui

import android.graphics.Bitmap
import com.google.zxing.BarcodeFormat
import org.linkup.app.ui.theme.LinkUpTheme
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter

/**
 * Pure offline QR code Bitmap generator using ZXing core (zero network, zero ML).
 */
object QrCodeRenderer {
    fun renderQrBitmap(content: String, sizePx: Int = 480): Bitmap {
        val hints = mapOf(
            EncodeHintType.CHARACTER_SET to "UTF-8",
            EncodeHintType.MARGIN to 2,
        )
        val matrix = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, sizePx, sizePx, hints)
        val pixels = IntArray(sizePx * sizePx)
        for (y in 0 until sizePx) {
            val rowOffset = y * sizePx
            for (x in 0 until sizePx) {
                pixels[rowOffset + x] = if (matrix.get(x, y)) LinkUpTheme.qrInk else LinkUpTheme.qrPlate
            }
        }
        return Bitmap.createBitmap(pixels, sizePx, sizePx, Bitmap.Config.ARGB_8888)
    }
}

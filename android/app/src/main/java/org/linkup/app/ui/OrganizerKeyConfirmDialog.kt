package org.linkup.app.ui

import android.app.AlertDialog
import android.content.Context
import android.content.DialogInterface

/**
 * AUDIT-2 (e9d18722): organizer-key QR imports used to be applied silently, so any `linkup://org`
 * code (for example one printed on a poster) could add or replace the organizer this phone trusts.
 * The import now always asks first, showing the organizer label, the key fingerprint and — when a
 * key_id is already taken by a different key — an explicit "replaces X" warning.
 */
object OrganizerKeyConfirmDialog {

    fun show(
        context: Context,
        themeResId: Int,
        title: String,
        message: String,
        confirmLabel: String,
        isReplacement: Boolean,
        onConfirm: () -> Unit,
        onCancel: () -> Unit,
    ) {
        val dialog = AlertDialog.Builder(context, themeResId)
            .setTitle(title)
            .setMessage(message)
            .setPositiveButton(confirmLabel) { _, _ -> onConfirm() }
            .setNegativeButton("Cancel") { _, _ -> onCancel() }
            .setOnCancelListener { onCancel() }
            .create()
        if (isReplacement) {
            dialog.setOnShowListener {
                dialog.getButton(DialogInterface.BUTTON_POSITIVE)
                    ?.setTextColor(DestructiveConfirmDialog.destructiveColor(context))
            }
        }
        dialog.show()
    }
}

package org.linkup.app.ui

import android.app.AlertDialog
import android.content.Context
import android.content.DialogInterface
import android.widget.CheckBox
import android.widget.LinearLayout
import org.linkup.app.ui.theme.LinkUpTheme

/**
 * Shared destructive-action confirmation dialogs reused across:
 * - LOW-7 (d33b313e): Delete conversation / Delete all conversations
 * - LOW-3 (9db06ef9): Delete friend (with optional "also delete local messages" checkbox)
 */
object DestructiveConfirmDialog {

    /**
     * REDESIGN-3: tokens.md rule 2 allows exactly one "urgent" colour, coral `alert` (#FF6A60), so the
     * two iOS system reds (#FF453A night / #FF3B30 day) are gone. The parameter stays for call-site
     * compatibility and so a future light theme can re-tint.
     */
    @Suppress("UNUSED_PARAMETER")
    fun destructiveColor(context: Context): Int = LinkUpTheme.alert

    /** Shows a lightweight long-press action menu for a friend/conversation row. */
    fun showRowActions(
        context: Context,
        themeResId: Int,
        title: String,
        actions: List<Pair<String, () -> Unit>>,
    ) {
        if (actions.isEmpty()) return
        val labels = actions.map { it.first }.toTypedArray()
        AlertDialog.Builder(context, themeResId)
            .setTitle(title)
            .setItems(labels) { _, which ->
                actions.getOrNull(which)?.second?.invoke()
            }
            .setNegativeButton("Cancel", null)
            .show()
    }

    /**
     * Shows a destructive confirmation dialog with a red confirm button and an optional
     * checkbox (used by LOW-3 to ask whether to also delete local messages).
     */
    fun showConfirm(
        context: Context,
        themeResId: Int,
        title: String,
        message: String,
        confirmLabel: String,
        cancelLabel: String = "Cancel",
        checkboxLabel: String? = null,
        checkboxDefaultChecked: Boolean = false,
        onConfirm: (checkboxChecked: Boolean) -> Unit,
    ) {
        val builder = AlertDialog.Builder(context, themeResId)
            .setTitle(title)
            .setMessage(message)
            .setNegativeButton(cancelLabel, null)

        var checkBox: CheckBox? = null
        if (!checkboxLabel.isNullOrBlank()) {
            val dp = context.resources.displayMetrics.density
            val box = CheckBox(context).apply {
                text = checkboxLabel
                isChecked = checkboxDefaultChecked
            }
            val container = LinearLayout(context).apply {
                orientation = LinearLayout.VERTICAL
                setPadding((20 * dp).toInt(), (8 * dp).toInt(), (20 * dp).toInt(), 0)
                addView(box)
            }
            checkBox = box
            builder.setView(container)
        }

        builder.setPositiveButton(confirmLabel) { _, _ ->
            onConfirm(checkBox?.isChecked ?: false)
        }

        val dialog = builder.create()
        dialog.setOnShowListener {
            dialog.getButton(DialogInterface.BUTTON_POSITIVE)?.setTextColor(destructiveColor(context))
        }
        dialog.show()
    }

    /**
     * LOW-3 (edc5db89): Three-option confirmation dialog matching iOS parity:
     * - "Remove and delete messages" (destructive red)
     * - "Remove, keep messages"
     * - "Cancel" (no-op)
     */
    fun showRemoveFriendConfirm(
        context: Context,
        themeResId: Int,
        friendName: String,
        onRemoveAndDeleteMessages: () -> Unit,
        onRemoveKeepMessages: () -> Unit,
        onCancel: (() -> Unit)? = null,
    ) {
        val dialog = AlertDialog.Builder(context, themeResId)
            .setTitle("Remove $friendName?")
            .setMessage(
                "$friendName will be removed from paired friends and local pairing keys will be deleted. " +
                    "You can re-add them by scanning their QR code.",
            )
            .setPositiveButton("Remove and delete messages") { _, _ ->
                onRemoveAndDeleteMessages()
            }
            .setNeutralButton("Remove, keep messages") { _, _ ->
                onRemoveKeepMessages()
            }
            .setNegativeButton("Cancel") { _, _ ->
                onCancel?.invoke()
            }
            .create()
        dialog.setOnShowListener {
            val destructive = destructiveColor(context)
            dialog.getButton(DialogInterface.BUTTON_POSITIVE)?.setTextColor(destructive)
            dialog.getButton(DialogInterface.BUTTON_NEUTRAL)?.setTextColor(destructive)
        }
        dialog.show()
    }
}

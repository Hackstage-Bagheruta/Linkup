package org.linkup.app.ble

/**
 * BUGHUNT-2 (BH2-06): FIFO list with a hard capacity, used for the service's RAM-only history of
 * verified organizer broadcasts.
 *
 * `LinkUpBleService.deliveredBroadcasts` (and the matching `readBroadcastIds` set) only ever grew:
 * every verified ALERT — ours or relayed from a stranger inside a signed BCAST — appends an entry
 * holding the full body text, and nothing is ever dropped except by process death. Over a long
 * festival day on a busy relay that is unbounded heap growth in a service that is supposed to run
 * with the screen off for hours, on a device that is already holding BLE buffers.
 *
 * Eviction is FIFO (oldest announcement first) and the eviction hook lets the owner drop the matching
 * "already read" id, so the two collections can never disagree about what is still visible.
 */
internal class BoundedAppendList<T>(
    private val capacity: Int,
    private val onEvict: (T) -> Unit = {},
) : Iterable<T> {
    init {
        require(capacity > 0) { "capacity must be > 0, was $capacity" }
    }

    private val items = ArrayList<T>(capacity)

    val size: Int get() = items.size

    fun add(item: T) {
        if (items.size >= capacity) {
            val evicted = items.removeAt(0)
            onEvict(evicted)
        }
        items.add(item)
    }

    fun clear() = items.clear()

    /** Iterator over a copy, so callers can iterate while the owner mutates under its own lock. */
    override fun iterator(): Iterator<T> = items.toList().iterator()

    fun toList(): List<T> = items.toList()
}

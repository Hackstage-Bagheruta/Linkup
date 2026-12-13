package org.linkup.app.ble

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.Context
import android.os.ParcelUuid
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.ChunkReassembler
import org.linkup.app.protocol.IdentityCodec
import org.linkup.app.protocol.ReassemblyResult
import java.util.concurrent.ExecutorService

/**
 * BLE Peripheral role per BLE-SPEC v1.2 §3, §3.1, §3.2, §4:
 * - Hosts primary service LINKUP with READ IDENTITY (offset-sliced) and WRITE INBOX (no long writes)
 * - Advertises ONLY complete 128-bit SERVICE_LINKUP UUID in primary adv (never setIncludeDeviceName(true))
 * - Reassembles chunks per (device.address, frame_seq) and dispatches complete frames off binder thread
 */
class LinkUpGattServer(
    private val context: Context,
    private val bluetoothManager: BluetoothManager,
    private val identityBytesProvider: () -> ByteArray,
    private val workerExecutor: ExecutorService,
    private val onFrameReassembled: (fromAddress: String, frameBytes: ByteArray) -> Unit,
    private val onAdvStarted: () -> Unit = {},
    private val onLog: (String) -> Unit,
) {
    private val reassembler = ChunkReassembler()
    private var gattServer: BluetoothGattServer? = null
    private var advertiser: BluetoothLeAdvertiser? = null
    @Volatile
    var isAdvertising: Boolean = false
        private set

    private val serverCallback = object : BluetoothGattServerCallback() {
        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                reassembler.onDisconnect(device.address)
            }
        }

        @SuppressLint("MissingPermission")
        override fun onCharacteristicReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            characteristic: BluetoothGattCharacteristic,
        ) {
            if (!BlePermissions.hasConnect(context)) return
            if (characteristic.uuid != BleSpec.CHAR_IDENTITY) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_READ_NOT_PERMITTED, offset, null)
                return
            }
            val full = identityBytesProvider()
            val slice = IdentityCodec.sliceForRead(full, offset)
            if (slice == null) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null)
            } else {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, slice)
            }
        }

        @SuppressLint("MissingPermission")
        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            if (!BlePermissions.hasConnect(context)) return
            if (characteristic.uuid != BleSpec.CHAR_INBOX) {
                if (responseNeeded) {
                    gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_WRITE_NOT_PERMITTED, 0, null)
                }
                return
            }
            // §3.3: No prepared/long writes; every chunk fits in one ATT Write Request at offset 0.
            if (preparedWrite || offset != 0 || value == null) {
                if (responseNeeded) {
                    gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, 0, null)
                }
                onLog("RX drop prepared/offset write from ${device.address} (prepared=$preparedWrite, offset=$offset)")
                return
            }

            val result = reassembler.onChunk(device.address, value)
            if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
            }

            when (result) {
                is ReassemblyResult.Pending -> Unit
                is ReassemblyResult.Discarded -> {
                    onLog("RX chunk discard from ${device.address}: ${result.reason}")
                }
                is ReassemblyResult.Complete -> {
                    val bytes = result.frameBytes
                    val addr = device.address
                    workerExecutor.executeSafe { onFrameReassembled(addr, bytes) }
                }
            }
        }
    }

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
            isAdvertising = true
            onAdvStarted()
            onLog("BLE advertising started (SERVICE_LINKUP, 21 B primary adv)")
        }

        override fun onStartFailure(errorCode: Int) {
            isAdvertising = false
            onLog("BLE advertising FAILED errorCode=$errorCode")
        }
    }

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        val adapter: BluetoothAdapter = bluetoothManager.adapter ?: run {
            onLog("BLE server start failed: no BluetoothAdapter")
            return false
        }
        if (!adapter.isEnabled) {
            onLog("BLE server start failed: Bluetooth disabled")
            return false
        }
        if (!BlePermissions.hasConnect(context) || !BlePermissions.hasAdvertise(context)) {
            onLog("BLE server start failed: missing BLUETOOTH_CONNECT/ADVERTISE permission")
            return false
        }

        stop()

        // BUGHUNT-2 (BH2-03): openGattServer/addService/startAdvertising throw SecurityException when
        // BLUETOOTH_CONNECT or BLUETOOTH_ADVERTISE was revoked after the checks above, and
        // IllegalStateException/IllegalArgumentException when the adapter went off, another advertiser
        // is already registered, or the adv data is rejected. This runs from Service.onStartCommand on
        // the main thread, so an escaping exception used to crash the app the moment a user toggled a
        // permission or Bluetooth while LinkUp was starting up.
        var opened: BluetoothGattServer? = null
        val openFailure = BleOpGuard.guard { opened = bluetoothManager.openGattServer(context, serverCallback) }
        if (openFailure != null) {
            onLog("BLE server start failed ($openFailure)")
            return false
        }
        val server = opened ?: run {
            onLog("openGattServer returned null")
            return false
        }
        val service = BluetoothGattService(BleSpec.SERVICE_LINKUP, BluetoothGattService.SERVICE_TYPE_PRIMARY)

        val identityChar = BluetoothGattCharacteristic(
            BleSpec.CHAR_IDENTITY,
            BluetoothGattCharacteristic.PROPERTY_READ,
            BluetoothGattCharacteristic.PERMISSION_READ,
        )
        val inboxChar = BluetoothGattCharacteristic(
            BleSpec.CHAR_INBOX,
            BluetoothGattCharacteristic.PROPERTY_WRITE,
            BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        service.addCharacteristic(identityChar)
        service.addCharacteristic(inboxChar)
        gattServer = server
        val serviceFailure = BleOpGuard.guard { server.addService(service) }
        if (serviceFailure != null) {
            onLog("BLE server start failed ($serviceFailure) while adding SERVICE_LINKUP")
            closeServerQuietly(server)
            return false
        }

        val leAdvertiser = adapter.bluetoothLeAdvertiser
        if (leAdvertiser == null) {
            onLog("BLE peripheral advertising unsupported on this device")
            // BH2-03: the server we just opened has to go back, or it leaks on every start attempt.
            closeServerQuietly(server)
            return false
        }
        advertiser = leAdvertiser

        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
            .setConnectable(true)
            .setTimeout(0)
            .build()

        // §3.1: Primary adv MUST contain ONLY complete 128-bit SERVICE_LINKUP UUID;
        // MUST NOT call setIncludeDeviceName(true) (avoids ADVERTISE_FAILED_DATA_TOO_LARGE).
        val advData = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .setIncludeTxPowerLevel(false)
            .addServiceUuid(ParcelUuid(BleSpec.SERVICE_LINKUP))
            .build()

        val advertiseFailure = BleOpGuard.guard {
            leAdvertiser.startAdvertising(settings, advData, advertiseCallback)
        }
        if (advertiseFailure != null) {
            onLog("BLE advertising start failed ($advertiseFailure)")
            advertiser = null
            // Do not leak a half-started peripheral: close the GATT server we just opened.
            closeServerQuietly(server)
            return false
        }
        return true
    }

    /** BH2-03: closes a partially started server without letting a revoked permission escape. */
    private fun closeServerQuietly(server: BluetoothGattServer?) {
        gattServer = null
        BleOpGuard.guardPermission { server?.close() }
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        isAdvertising = false
        try {
            if (BlePermissions.hasAdvertise(context)) {
                advertiser?.stopAdvertising(advertiseCallback)
            }
        } catch (_: SecurityException) {
        }
        advertiser = null

        // BUGHUNT-2 (BH2-03): `close()` used to be skipped entirely when BLUETOOTH_CONNECT was already
        // revoked, which leaked the open GATT server and its callback for the life of the process.
        // Closing is what releases it; the guard absorbs the SecurityException instead.
        val server = gattServer
        closeServerQuietly(server)
    }
}

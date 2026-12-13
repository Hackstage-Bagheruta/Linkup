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

        val server = bluetoothManager.openGattServer(context, serverCallback) ?: run {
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
        server.addService(service)
        gattServer = server

        val leAdvertiser = adapter.bluetoothLeAdvertiser
        if (leAdvertiser == null) {
            onLog("BLE peripheral advertising unsupported on this device")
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

        leAdvertiser.startAdvertising(settings, advData, advertiseCallback)
        return true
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

        try {
            if (BlePermissions.hasConnect(context)) {
                gattServer?.close()
            }
        } catch (_: SecurityException) {
        }
        gattServer = null
    }
}

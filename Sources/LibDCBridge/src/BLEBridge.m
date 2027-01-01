#import "BLEBridge.h"
#import <Foundation/Foundation.h>
#include <libdivecomputer/ble.h>
#include <limits.h>
#include <string.h>

static id<CoreBluetoothManagerProtocol> bleManager = nil;

static bool ble_io_cancelled(id<CoreBluetoothManagerProtocol> manager) {
    return [manager respondsToSelector:@selector(isIOCancelled)] && [manager isIOCancelled];
}

static bool ble_link_lost(id<CoreBluetoothManagerProtocol> manager) {
    return [manager respondsToSelector:@selector(isLinkLost)] && [manager isLinkLost];
}

static bool ble_connect_failed(id<CoreBluetoothManagerProtocol> manager) {
    return [manager respondsToSelector:@selector(isConnectFailed)] && [manager isConnectFailed];
}

dc_status_t ble_link_status(bool cancelled, bool lost) {
    if (cancelled) {
        return DC_STATUS_CANCELLED;
    }
    // The link dropped: say so at once rather than write into it or wait out a read timeout.
    return lost ? DC_STATUS_NODEVICE : DC_STATUS_SUCCESS;
}

dc_status_t ble_read_status(bool cancelled, size_t length, bool ready) {
    if (cancelled) {
        return DC_STATUS_CANCELLED;
    }
    if (length > 0) {
        return DC_STATUS_SUCCESS;
    }
    return ready ? DC_STATUS_TIMEOUT : DC_STATUS_IO;
}

dc_status_t ble_write_status(bool cancelled, long result) {
    if (cancelled) {
        return DC_STATUS_CANCELLED;
    }
    switch (result) {
        case 0:
            return DC_STATUS_SUCCESS;
        case 1:
            // Transient -- CoreBluetooth wasn't ready to accept the write in
            // time (already retried a few times internally; see writeData:).
            // DC_STATUS_TIMEOUT (vs DC_STATUS_IO) reports this as recoverable
            // rather than a broken connection.
            return DC_STATUS_TIMEOUT;
        default:
            return DC_STATUS_IO;
    }
}

void initializeBLEManager(void) {
    Class CoreBluetoothManagerClass = NSClassFromString(@"CoreBluetoothManager");
    bleManager = [CoreBluetoothManagerClass shared];
}

ble_object_t* createBLEObject(void) {
    ble_object_t* obj = malloc(sizeof(ble_object_t));
    if (!obj) return NULL;
    obj->manager = (__bridge void *)bleManager;
    return obj;
}

void freeBLEObject(ble_object_t* obj) {
    if (obj) {
        free(obj);
    }
}

bool connectToBLEDevice(ble_object_t *io, const char *deviceAddress) {
    if (!io || !deviceAddress) {
        NSLog(@"Invalid parameters passed to connectToBLEDevice");
        return false;
    }
    
    Class CoreBluetoothManagerClass = NSClassFromString(@"CoreBluetoothManager");
    id<CoreBluetoothManagerProtocol> manager = [CoreBluetoothManagerClass shared];
    NSString *address = [NSString stringWithUTF8String:deviceAddress];
    
    bool success = [manager connectToDevice:address];
    if (!success) {
        NSLog(@"Failed to connect to device");
        return false;
    }
    
    // Wait for connection to complete by checking peripheral ready state
    NSDate *timeout = [NSDate dateWithTimeIntervalSinceNow:10.0]; // 10 second timeout
    while ([[NSDate date] compare:timeout] == NSOrderedAscending) {
        // Check if peripheral is ready using protocol method
        if ([manager getPeripheralReadyState]) {
            NSLog(@"Peripheral is ready for communication");
            break;
        }
        // CoreBluetooth doesn't retry a failed connect, so the rest of the wait can't change the outcome.
        if (ble_connect_failed(manager)) {
            NSLog(@"Connect failed");
            break;
        }
        // Small sleep to avoid busy-waiting
        [NSThread sleepForTimeInterval:0.1];
    }
    
    // Final check if we're actually ready
    if (![manager getPeripheralReadyState]) {
        if (!ble_connect_failed(manager)) {
            NSLog(@"Timeout waiting for peripheral to be ready");
        }
        [manager close];
        return false;
    }

    success = [manager discoverServices];
    if (!success) {
        NSLog(@"Service discovery failed");
        [manager close];
        return false;
    }

    success = [manager enableNotifications];
    if (!success) {
        NSLog(@"Failed to enable notifications");
        [manager close];
        return false;
    }
    
    return true;
}

bool discoverServices(ble_object_t *io) {
    Class CoreBluetoothManagerClass = NSClassFromString(@"CoreBluetoothManager");
    id<CoreBluetoothManagerProtocol> manager = [CoreBluetoothManagerClass shared];
    return [manager discoverServices];
}

bool enableNotifications(ble_object_t *io) {
    Class CoreBluetoothManagerClass = NSClassFromString(@"CoreBluetoothManager");
    id<CoreBluetoothManagerProtocol> manager = [CoreBluetoothManagerClass shared];
    return [manager enableNotifications];
}

// The BLE object borrows the singleton for the lifetime of the link.
static id<CoreBluetoothManagerProtocol> ble_manager(ble_object_t *io) {
    return io && io->manager ? (__bridge id<CoreBluetoothManagerProtocol>)io->manager : bleManager;
}

bool ble_matches_family(ble_object_t *io, dc_family_t family) {
    id<CoreBluetoothManagerProtocol> manager = ble_manager(io);
    bool polling = [manager respondsToSelector:@selector(usesDaVinciChannels)] && [manager usesDaVinciChannels];
    return polling == (family == DC_FAMILY_CRESSI_DAVINCI);
}

dc_status_t ble_set_timeout(ble_object_t *io, int timeout) {
    [ble_manager(io) setReadTimeout:timeout];
    return DC_STATUS_SUCCESS;
}

dc_status_t ble_ioctl(ble_object_t *io, unsigned int request, void *data, size_t size) {
    if (!io) {
        return DC_STATUS_INVALIDARGS;
    }

    id<CoreBluetoothManagerProtocol> manager = ble_manager(io);
    if (!manager) return DC_STATUS_IO;

    switch (request) {
    case DC_IOCTL_BLE_CHARACTERISTIC_READ: {
        // Fixed-size auxiliary reads, e.g. identification on the Cressi Goa.
        if (!data || size <= sizeof(dc_ble_uuid_t)) return DC_STATUS_INVALIDARGS;
        char uuidstr[DC_BLE_UUID_SIZE] = {0};
        if (!dc_ble_uuid2str((const unsigned char *)data, uuidstr, sizeof(uuidstr))) {
            return DC_STATUS_INVALIDARGS;
        }
        dc_status_t status = ble_link_status(ble_io_cancelled(manager), ble_link_lost(manager));
        if (status != DC_STATUS_SUCCESS) return status;
        size_t length = size - sizeof(dc_ble_uuid_t);
        unsigned char *payload = (unsigned char *)data + sizeof(dc_ble_uuid_t);
        NSString *uuid = [NSString stringWithUTF8String:uuidstr];
        NSData *value = [manager readCharacteristicByUUID:uuid timeout:5.0];
        status = ble_link_status(ble_io_cancelled(manager), ble_link_lost(manager));
        if (status != DC_STATUS_SUCCESS) return status;
        if (value.length < length) return DC_STATUS_IO;
        memcpy(payload, value.bytes, length);
        return DC_STATUS_SUCCESS;
    }

    case DC_IOCTL_BLE_GET_NAME: {
        // oceanic_atom2_device_open() issues this ioctl during the handshake
        // for Aqualung/Oceanic/Sherwood models so it can embed the
        // peripheral's advertised name (e.g. "FH020399") into the READMEMORY
        // request. Without it the device answers with NAK (0xA5) and the
        // download fails before any dive data is read.
        if (!data || size == 0) {
            return DC_STATUS_INVALIDARGS;
        }

        NSString *name = [manager getDeviceName];
        if (!name || name.length == 0) {
            return DC_STATUS_UNSUPPORTED;
        }

        // libdivecomputer expects a NUL-terminated C string.
        const char *cname = [name UTF8String];
        size_t needed = strlen(cname) + 1;
        if (needed > size) {
            return DC_STATUS_NOMEMORY;
        }
        memcpy(data, cname, needed);
        return DC_STATUS_SUCCESS;
    }

    default:
        return DC_STATUS_UNSUPPORTED;
    }
}

dc_status_t ble_sleep(ble_object_t *io, unsigned int milliseconds) {
    Class CoreBluetoothManagerClass = NSClassFromString(@"CoreBluetoothManager");
    id<CoreBluetoothManagerProtocol> manager = [CoreBluetoothManagerClass shared];
    if ([manager respondsToSelector:@selector(warnIfOnMainThread:)]) {
        [manager warnIfOnMainThread:@"ble_sleep"];
    }

    // Short steps, so a close mid-download doesn't wait out a driver's retry back-off.
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:milliseconds / 1000.0];
    for (;;) {
        if (ble_io_cancelled(manager)) {
            return DC_STATUS_CANCELLED;
        }
        NSTimeInterval left = [end timeIntervalSinceNow];
        if (left <= 0) {
            return DC_STATUS_SUCCESS;
        }
        [NSThread sleepForTimeInterval:MIN(left, 0.05)];
    }
}

dc_status_t ble_read(ble_object_t *io, void *buffer, size_t requested, size_t *actual)
{
    if (actual) *actual = 0;
    if (!io || !buffer || !actual || !requested || requested > INT_MAX) {
        return DC_STATUS_INVALIDARGS;
    }

    id<CoreBluetoothManagerProtocol> manager = ble_manager(io);
    if (!manager) return DC_STATUS_IO;

    dc_status_t link = ble_link_status(ble_io_cancelled(manager), ble_link_lost(manager));
    if (link != DC_STATUS_SUCCESS) {
        *actual = 0;
        return link;
    }

    // Return one BLE packet at a time to preserve packet boundaries for SLIP framing
    NSData *partialData = [manager readDataPartial:(int)requested];
    size_t length = partialData ? partialData.length : 0;

    link = ble_link_status(ble_io_cancelled(manager), ble_link_lost(manager));
    if (link != DC_STATUS_SUCCESS) return link;
    // Explicit reads deliver the whole value, including any unexpected excess.
    // Never truncate, pad or copy it past the caller's buffer.
    if (length > requested) return DC_STATUS_PROTOCOL;
    if (partialData && !length) return DC_STATUS_IO;

    // No notification arrived within the read window. Under background BLE
    // conditions iOS lengthens the connection interval, so this is routinely
    // just "not yet" rather than a broken link -- confirm via the peripheral's
    // ready state before deciding. A real drop fires didDisconnectPeripheral
    // separately; this only distinguishes "still connected, still waiting"
    // (recoverable) from "no longer connected" (fatal), mirroring ble_write.
    bool ready = length == 0 && [manager getPeripheralReadyState];
    dc_status_t rc = ble_read_status(ble_io_cancelled(manager), length, ready);
    if (rc != DC_STATUS_SUCCESS) {
        *actual = 0;
        return rc;
    }
    memcpy(buffer, partialData.bytes, length);
    *actual = length;
    return DC_STATUS_SUCCESS;
}

dc_status_t ble_write(ble_object_t *io, const void *data, size_t size, size_t *actual) {
    if (actual) *actual = 0;
    if (!io || !actual || (!data && size)) return DC_STATUS_INVALIDARGS;
    id<CoreBluetoothManagerProtocol> manager = ble_manager(io);
    if (!manager) return DC_STATUS_IO;

    dc_status_t link = ble_link_status(ble_io_cancelled(manager), ble_link_lost(manager));
    if (link != DC_STATUS_SUCCESS) {
        *actual = 0;
        return link;
    }

    NSData *nsData = [NSData dataWithBytes:data length:size];

    NSInteger result = [manager writeData:nsData];
    link = ble_link_status(ble_io_cancelled(manager), ble_link_lost(manager));
    if (link != DC_STATUS_SUCCESS) return link;
    dc_status_t rc = ble_write_status(false, (long)result);
    *actual = rc == DC_STATUS_SUCCESS ? size : 0;
    return rc;
}

dc_status_t ble_close(ble_object_t *io) {
    Class CoreBluetoothManagerClass = NSClassFromString(@"CoreBluetoothManager");
    id<CoreBluetoothManagerProtocol> manager = [CoreBluetoothManagerClass shared];
    [manager close];
    return DC_STATUS_SUCCESS;
}

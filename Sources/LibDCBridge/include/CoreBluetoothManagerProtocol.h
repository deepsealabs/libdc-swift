#ifndef CoreBluetoothManagerProtocol_h
#define CoreBluetoothManagerProtocol_h

#ifdef __OBJC__
#import <Foundation/Foundation.h>

@protocol CoreBluetoothManagerProtocol <NSObject>
+ (id)shared;
- (BOOL)connectToDevice:(NSString *)address;
- (BOOL)getPeripheralReadyState;
- (BOOL)discoverServices;
- (BOOL)enableNotifications;
// Returns 0 on success, 1 if the write timed out waiting for CoreBluetooth
// to be ready to send (transient -- e.g. a brief connection-interval
// renegotiation right as the app backgrounds; libdc-swift retries this
// internally a few times before giving up), 2 for a genuine write failure.
- (NSInteger)writeData:(NSData *)data;
- (NSData *)readDataPartial:(int)requested;
- (NSData *)readCharacteristicByUUID:(NSString *)uuid timeout:(double)seconds;
- (void)setReadTimeout:(int)milliseconds;
- (void)close;
- (NSString *)getDeviceName;
@optional
// The preferred service selected a Da Vinci command and explicit read pair.
- (BOOL)usesDaVinciChannels;
// YES while a close waits for a running download; link I/O then gives up with DC_STATUS_CANCELLED.
- (BOOL)isIOCancelled;
// YES from a drop of the current link until the next connect; link I/O then answers DC_STATUS_NODEVICE.
- (BOOL)isLinkLost;
// YES once CoreBluetooth failed the current connect, until the next one; the connect wait then ends.
- (BOOL)isConnectFailed;
// Logs (and in debug builds asserts) when a blocking link call runs on the main thread.
- (void)warnIfOnMainThread:(NSString *)caller NS_SWIFT_NAME(warnIfOnMainThread(_:));
@end

#else
// If we're compiling pure C (without Objective-C), provide an empty protocol definition
typedef void * CoreBluetoothManagerProtocol;
#endif

#endif /* CoreBluetoothManagerProtocol_h */ 
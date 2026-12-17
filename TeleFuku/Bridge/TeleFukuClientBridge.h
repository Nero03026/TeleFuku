#import <Foundation/Foundation.h>
#import "TeleFukuBridgeTypes.h"

NS_ASSUME_NONNULL_BEGIN

/// Objective-C++ bridge encapsulating a single libfreerdp3 client session,
/// memory lifecycle, virtual channels, and secure password zeroing (`memset_s`).
@interface TeleFukuClientBridge : NSObject

@property (nonatomic, weak, nullable) id<TeleFukuClientBridgeDelegate> delegate;
@property (nonatomic, assign, readonly) BOOL isConnected;

- (instancetype)initWithDelegate:(nullable id<TeleFukuClientBridgeDelegate>)delegate;

/// Starts an asynchronous RDP connection on a dedicated background thread.
- (void)connectWithConfig:(TeleFukuConnectionConfig *)config;

/// Cleanly disconnects the active session and zeroes all in-memory credential buffers.
- (void)disconnect;

// Input forwarding
- (void)sendKeyboardScancode:(uint16_t)scancode extended:(BOOL)extended keyDown:(BOOL)keyDown;
- (void)sendMouseMoveX:(uint16_t)x y:(uint16_t)y;
- (void)sendMouseButtonFlags:(uint16_t)buttonFlags isDown:(BOOL)isDown x:(uint16_t)x y:(uint16_t)y;
- (void)sendMouseWheelDeltaX:(int16_t)deltaX deltaY:(int16_t)deltaY x:(uint16_t)x y:(uint16_t)y;

// Dynamic resolution (DISP virtual channel)
- (void)requestDynamicResizeWidth:(uint32_t)width height:(uint32_t)height scaleFactor:(uint32_t)scaleFactor;

// Bidirectional clipboard file transfer (macOS -> Windows)
- (BOOL)stageOutgoingFileURLs:(NSArray<NSURL *> *)urls error:(NSString * _Nullable * _Nullable)errorOut;

/// Returns FreeRDP runtime version string for diagnostics/UI.
+ (NSString *)freeRDPVersionString;

/// Verifies WinPR/OpenSSL built-in MD4 digest (required for NTLMv2 inside App Sandbox without external legacy.dylib).
+ (BOOL)verifyBuiltInMD4SelfTest;

@end

NS_ASSUME_NONNULL_END

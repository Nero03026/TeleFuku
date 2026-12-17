#define __STDC_WANT_LIB_EXT1__ 1
#include <string.h>

#import "TeleFukuClientBridge.h"
#import "TeleFukuClipboardBridge.h"

#include <freerdp/freerdp.h>
#include <freerdp/addin.h>
#include <freerdp/client.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/disp.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/channels/disp.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/constants.h>
#include <freerdp/codec/color.h>
#include <freerdp/graphics.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/input.h>
#include <freerdp/settings.h>
#include <freerdp/error.h>
#include <freerdp/version.h>
#include <winpr/crypto.h>
#include <winpr/ssl.h>
#include <winpr/synch.h>
#include <winpr/wtypes.h>

#include <atomic>
#include <cstring>
#include <mutex>
#include <os/lock.h>
#include <stdlib.h>
#include <string>
#include <time.h>
#include <vector>

static constexpr uint64_t kMouseMoveMinIntervalNs = 14ULL * 1000000ULL; // ~71 Hz normal hover moves
static constexpr uint64_t kDragMoveMinIntervalNs  = 24ULL * 1000000ULL; // Base drag pacing (~42 Hz)
static constexpr uint64_t kDragMoveMaxIntervalNs  = 45ULL * 1000000ULL; // Cap drag pacing (~22 Hz on high-RTT VPN)
static constexpr uint64_t kWheelCoalesceIntervalNs = 20ULL * 1000000ULL; // ~50 Hz coalesced scroll bursts (prevents TCP VPN scroll queue buildup)
static constexpr uint64_t kTileBurstDrainMaxNs    = 6ULL * 1000000ULL;  // Drain up to 6ms of buffered TCP tiles before atomic present
static constexpr uint64_t kMaxFrameHoldNs         = 33ULL * 1000000ULL; // Safety cap if server delays SurfaceFrameMarker END

static inline uint64_t telefuku_now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

@implementation TeleFukuSharedFolderConfig
@end

@implementation TeleFukuMonitorConfig
@end

@implementation TeleFukuConnectionConfig
- (instancetype)init {
    self = [super init];
    if (self) {
        _hostname = @"";
        _port = 3389;
        _domain = @"";
        _username = @"";
        _password = @"";
        _enableNLA = YES;
        _verifyCertificate = YES;
        _width = 1920;
        _height = 1080;
        _colorDepth = 32;
        _dynamicResolution = YES;
        _retinaOptimization = YES;
        _desktopScaleFactor = 100;
        _useAllMonitors = NO;
        _monitors = @[];
        _audioOutputMode = TeleFukuAudioOutputModeLocal;
        _enableMicrophone = NO;
        _enableClipboard = YES;
        _sharedFolders = @[];
        _connectionPreset = TeleFukuConnectionPresetAuto;
        _autoDetect = YES;
        _enableHardwareDecoding = YES;
        _graphicsCodecMode = TeleFukuGraphicsCodecModeAVC420;
        _preferAVC444 = NO;
        _showWallpaper = YES;
        _fontSmoothing = YES;
        _fullWindowDrag = YES;
        _menuAnimations = NO;
        _persistentBitmapCache = YES;
    }
    return self;
}
@end

@implementation TeleFukuCertificatePrompt
@end

@implementation TeleFukuFileTransferState
@end

// MARK: - FreeRDP Context Subclass

struct TeleFukuContext {
    rdpClientContext common;
    __unsafe_unretained TeleFukuClientBridge *bridge;
    DispClientContext *disp;
    RdpgfxClientContext *gfx;
    CliprdrClientContext *cliprdr;
};

struct TeleFukuPointer {
    rdpPointer pointer;
    CFTypeRef cursorRef; // Retained NSCursor*
};

enum class TeleFukuInputKind : uint8_t {
    Keyboard = 0,
    MouseButton = 1,
    DynamicResize = 2
};

struct TeleFukuPendingInput {
    TeleFukuInputKind kind;
    uint16_t a; // scancode / buttonFlags / x
    uint16_t b; // x / y
    int16_t c;  // deltaX / isDown / extended
    int16_t d;  // deltaY / keyDown
    uint32_t u1; // resize width
    uint32_t u2; // resize height
    uint32_t u3; // resize scale
};

static void secure_zero_string(std::string &str) {
    if (!str.empty()) {
        memset_s(&str[0], str.size(), 0, str.size());
        str.clear();
    }
}

static void secure_wipe_freerdp_secrets(rdpSettings *settings) {
    if (!settings) return;
    const char *pwd = freerdp_settings_get_string(settings, FreeRDP_Password);
    if (pwd && pwd[0] != '\0') {
        size_t len = strlen(pwd);
        // Overwrite FreeRDP's internal password string before clearing it
        memset_s((void *)pwd, len, 0, len);
    }
    freerdp_settings_set_string(settings, FreeRDP_Password, NULL);
}

@interface TeleFukuClientBridge () <TeleFukuClipboardBridgeDelegate> {
    freerdp *_instance;
    std::atomic<BOOL> _running;
    std::atomic<BOOL> _connected;
    std::atomic<BOOL> _stopRequested;
    std::mutex _inputMutex;
    std::mutex _dispMutex;
    os_unfair_lock _pendingInputLock;
    std::vector<TeleFukuPendingInput> _pendingInputs;
    std::atomic<BOOL> _hasDiscreteInput;
    dispatch_queue_t _sessionQueue;
    std::atomic<BOOL> _hasPendingMouseMove;
    std::atomic<uint16_t> _pendingMouseX;
    std::atomic<uint16_t> _pendingMouseY;
    std::atomic<uint64_t> _lastMouseMoveSentNs;
    std::atomic<BOOL> _isMouseButtonDragging;
    std::atomic<BOOL> _hasPendingWheel;
    int32_t _pendingWheelDeltaX;
    int32_t _pendingWheelDeltaY;
    uint16_t _pendingWheelX;
    uint16_t _pendingWheelY;
    std::atomic<uint64_t> _lastWheelSentNs;
    std::atomic<uint64_t> _lastCommitFrameNs;
    std::atomic<uint64_t> _smoothedFrameIntervalNs;
    BOOL _inSurfaceFrame;
    uint64_t _surfaceFrameStartNs;
    BOOL _hasUncommittedPaint;
    CGRect _pendingDirtyRect;
    pSurfaceFrameMarker _origSurfaceFrameMarker;
    TeleFukuClipboardBridge *_clipboardBridge;
    HANDLE _stopEvent;
    HANDLE _inputEvent;
    std::string _passwordBuffer;
}
- (BOOL)handlePreConnect:(freerdp *)instance;
- (BOOL)handlePostConnect:(freerdp *)instance;
- (void)handlePostDisconnect:(freerdp *)instance;
- (BOOL)handleEndPaint:(rdpContext *)context;
- (BOOL)handleSurfaceFrameMarker:(rdpContext *)context marker:(const SURFACE_FRAME_MARKER *)marker;
- (BOOL)handleDesktopResize:(rdpContext *)context;
- (DWORD)handleVerifyCertificateHost:(const char *)host
                               port:(UINT16)port
                         commonName:(const char *)commonName
                            subject:(const char *)subject
                             issuer:(const char *)issuer
                        fingerprint:(const char *)fingerprint
                     oldFingerprint:(nullable const char *)oldFingerprint
                          isChanged:(BOOL)isChanged;
- (BOOL)handleAuthenticate:(freerdp *)instance
                  username:(char **)username
                  password:(char **)password
                    domain:(char **)domain;
- (void)handleChannelConnected:(const ChannelConnectedEventArgs *)e;
- (void)handleChannelDisconnected:(const ChannelDisconnectedEventArgs *)e;
@end

// MARK: - Static FreeRDP C Callbacks

static BOOL telefuku_pre_connect(freerdp *instance) {
    auto *ctx = (TeleFukuContext *)instance->context;
    return (ctx && ctx->bridge) ? [ctx->bridge handlePreConnect:instance] : FALSE;
}

static BOOL telefuku_post_connect(freerdp *instance) {
    auto *ctx = (TeleFukuContext *)instance->context;
    return (ctx && ctx->bridge) ? [ctx->bridge handlePostConnect:instance] : FALSE;
}

static void telefuku_post_disconnect(freerdp *instance) {
    auto *ctx = (TeleFukuContext *)instance->context;
    if (ctx && ctx->bridge) {
        [ctx->bridge handlePostDisconnect:instance];
    }
}

static BOOL telefuku_end_paint(rdpContext *context) {
    auto *ctx = (TeleFukuContext *)context;
    return (ctx && ctx->bridge) ? [ctx->bridge handleEndPaint:context] : TRUE;
}

static BOOL telefuku_surface_frame_marker(rdpContext *context, const SURFACE_FRAME_MARKER *marker) {
    auto *ctx = (TeleFukuContext *)context;
    return (ctx && ctx->bridge) ? [ctx->bridge handleSurfaceFrameMarker:context marker:marker] : TRUE;
}

static BOOL telefuku_desktop_resize(rdpContext *context) {
    auto *ctx = (TeleFukuContext *)context;
    return (ctx && ctx->bridge) ? [ctx->bridge handleDesktopResize:context] : TRUE;
}

static DWORD telefuku_verify_certificate_ex(
    freerdp *instance,
    const char *host,
    UINT16 port,
    const char *common_name,
    const char *subject,
    const char *issuer,
    const char *fingerprint,
    DWORD flags
) {
    (void)flags;
    auto *ctx = (TeleFukuContext *)instance->context;
    if (!ctx || !ctx->bridge) return 0;
    return [ctx->bridge handleVerifyCertificateHost:host
                                               port:port
                                         commonName:common_name
                                            subject:subject
                                             issuer:issuer
                                        fingerprint:fingerprint
                                     oldFingerprint:nil
                                          isChanged:NO];
}

static DWORD telefuku_verify_changed_certificate_ex(
    freerdp *instance,
    const char *host,
    UINT16 port,
    const char *common_name,
    const char *subject,
    const char *issuer,
    const char *new_fingerprint,
    const char *old_subject,
    const char *old_issuer,
    const char *old_fingerprint,
    DWORD flags
) {
    (void)old_subject;
    (void)old_issuer;
    (void)flags;
    auto *ctx = (TeleFukuContext *)instance->context;
    if (!ctx || !ctx->bridge) return 0;
    return [ctx->bridge handleVerifyCertificateHost:host
                                               port:port
                                         commonName:common_name
                                            subject:subject
                                             issuer:issuer
                                        fingerprint:new_fingerprint
                                     oldFingerprint:old_fingerprint
                                          isChanged:YES];
}

static BOOL telefuku_authenticate_ex(
    freerdp *instance,
    char **username,
    char **password,
    char **domain,
    rdp_auth_reason reason
) {
    (void)reason;
    auto *ctx = (TeleFukuContext *)instance->context;
    if (!ctx || !ctx->bridge) return FALSE;
    return [ctx->bridge handleAuthenticate:instance username:username password:password domain:domain];
}

static void telefuku_on_channel_connected(void *context, const ChannelConnectedEventArgs *e) {
    auto *ctx = (TeleFukuContext *)context;
    if (ctx && ctx->bridge) {
        [ctx->bridge handleChannelConnected:e];
    }
}

static void telefuku_on_channel_disconnected(void *context, const ChannelDisconnectedEventArgs *e) {
    auto *ctx = (TeleFukuContext *)context;
    if (ctx && ctx->bridge) {
        [ctx->bridge handleChannelDisconnected:e];
    }
}

// MARK: - Hardware Cursor (rdpPointer -> Native macOS NSCursor)

static BOOL telefuku_pointer_new(rdpContext *context, rdpPointer *pointer) {
    if (!context || !pointer || !context->gdi) return FALSE;
    auto *macPtr = (TeleFukuPointer *)pointer;
    macPtr->cursorRef = NULL;

    UINT32 w = pointer->width;
    UINT32 h = pointer->height;
    if (w == 0 || h == 0 || w > 512 || h > 512) {
        return TRUE;
    }

    size_t bufSize = (size_t)w * (size_t)h * 4;
    std::vector<uint8_t> rgba(bufSize, 0);
    if (!freerdp_image_copy_from_pointer_data(
            rgba.data(),
            PIXEL_FORMAT_RGBA32,
            0,
            0,
            0,
            w,
            h,
            pointer->xorMaskData,
            pointer->lengthXorMask,
            pointer->andMaskData,
            pointer->lengthAndMask,
            pointer->xorBpp,
            &context->gdi->palette
        )) {
        return TRUE;
    }

    @autoreleasepool {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
            initWithBitmapDataPlanes:NULL
                          pixelsWide:(NSInteger)w
                          pixelsHigh:(NSInteger)h
                       bitsPerSample:8
                     samplesPerPixel:4
                            hasAlpha:YES
                            isPlanar:NO
                      colorSpaceName:NSCalibratedRGBColorSpace
                        bitmapFormat:NSBitmapFormatAlphaNonpremultiplied
                         bytesPerRow:(NSInteger)(w * 4)
                        bitsPerPixel:32];
        if (rep && rep.bitmapData) {
            memcpy(rep.bitmapData, rgba.data(), bufSize);
            NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(w, h)];
            [image addRepresentation:rep];
            NSPoint hotSpot = NSMakePoint(MIN(pointer->xPos, w - 1), MIN(pointer->yPos, h - 1));
            NSCursor *cursor = [[NSCursor alloc] initWithImage:image hotSpot:hotSpot];
            macPtr->cursorRef = CFBridgingRetain(cursor);
        }
    }
    return TRUE;
}

static void telefuku_pointer_free(rdpContext *context, rdpPointer *pointer) {
    (void)context;
    if (!pointer) return;
    auto *macPtr = (TeleFukuPointer *)pointer;
    if (macPtr->cursorRef) {
        CFRelease(macPtr->cursorRef);
        macPtr->cursorRef = NULL;
    }
}

static BOOL telefuku_pointer_set(rdpContext *context, rdpPointer *pointer) {
    auto *ctx = (TeleFukuContext *)context;
    if (!ctx || !ctx->bridge || !pointer) return TRUE;
    auto *macPtr = (TeleFukuPointer *)pointer;
    NSCursor *cursor = macPtr->cursorRef ? (__bridge NSCursor *)macPtr->cursorRef : [NSCursor arrowCursor];
    id<TeleFukuClientBridgeDelegate> delegate = ctx->bridge.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate rdpBridgeDidUpdateCursor:cursor hidden:NO];
    });
    return TRUE;
}

static BOOL telefuku_pointer_set_null(rdpContext *context) {
    auto *ctx = (TeleFukuContext *)context;
    if (!ctx || !ctx->bridge) return TRUE;
    id<TeleFukuClientBridgeDelegate> delegate = ctx->bridge.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate rdpBridgeDidUpdateCursor:nil hidden:YES];
    });
    return TRUE;
}

static BOOL telefuku_pointer_set_default(rdpContext *context) {
    auto *ctx = (TeleFukuContext *)context;
    if (!ctx || !ctx->bridge) return TRUE;
    id<TeleFukuClientBridgeDelegate> delegate = ctx->bridge.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate rdpBridgeDidUpdateCursor:[NSCursor arrowCursor] hidden:NO];
    });
    return TRUE;
}

static BOOL telefuku_pointer_set_position(rdpContext *context, UINT32 x, UINT32 y) {
    (void)context;
    (void)x;
    (void)y;
    return TRUE;
}

// MARK: - Implementation

@implementation TeleFukuClientBridge

+ (void)initialize {
    if (self == [TeleFukuClientBridge class]) {
        // Point OpenSSL to bundled ossl-modules/legacy.dylib inside App Sandbox so NTLMv2 (MD4)
        // and legacy RDP (RC4) providers load without needing external /opt/homebrew access.
        NSString *frameworksPath = [NSBundle mainBundle].privateFrameworksPath;
        if (frameworksPath.length > 0) {
            NSString *osslModules = [frameworksPath stringByAppendingPathComponent:@"ossl-modules"];
            NSString *legacyDylib = [osslModules stringByAppendingPathComponent:@"legacy.dylib"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:legacyDylib]) {
                setenv("OPENSSL_MODULES", osslModules.UTF8String, 1);
            }
        }
        winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT);
    }
}

- (instancetype)initWithDelegate:(nullable id<TeleFukuClientBridgeDelegate>)delegate {
    self = [super init];
    if (self) {
        _delegate = delegate;
        _running = NO;
        _connected = NO;
        _stopRequested = NO;
        _instance = NULL;
        _pendingInputLock = OS_UNFAIR_LOCK_INIT;
        _stopEvent = CreateEventA(NULL, TRUE, FALSE, NULL);
        _inputEvent = CreateEventA(NULL, FALSE, FALSE, NULL);
        _clipboardBridge = [[TeleFukuClipboardBridge alloc] init];
        _clipboardBridge.delegate = self;
        dispatch_queue_attr_t sessionAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _sessionQueue = dispatch_queue_create("com.telefuku.freerdp.session", sessionAttr);
        _hasDiscreteInput = NO;
        _hasPendingMouseMove = NO;
        _pendingMouseX = 0;
        _pendingMouseY = 0;
        _lastMouseMoveSentNs = 0;
        _isMouseButtonDragging = NO;
        _hasPendingWheel = NO;
        _pendingWheelDeltaX = 0;
        _pendingWheelDeltaY = 0;
        _pendingWheelX = 0;
        _pendingWheelY = 0;
        _lastWheelSentNs = 0;
        _lastCommitFrameNs = 0;
        _smoothedFrameIntervalNs = kDragMoveMinIntervalNs;
        _inSurfaceFrame = NO;
        _surfaceFrameStartNs = 0;
        _hasUncommittedPaint = NO;
        _pendingDirtyRect = CGRectNull;
        _origSurfaceFrameMarker = NULL;
    }
    return self;
}

- (void)dealloc {
    [self disconnect];
    secure_zero_string(_passwordBuffer);
    if (_stopEvent) {
        CloseHandle(_stopEvent);
        _stopEvent = NULL;
    }
    if (_inputEvent) {
        CloseHandle(_inputEvent);
        _inputEvent = NULL;
    }
}

- (BOOL)isConnected {
    return _connected.load();
}

+ (NSString *)freeRDPVersionString {
    return [NSString stringWithUTF8String:freerdp_get_version_string()];
}

+ (BOOL)verifyBuiltInMD4SelfTest {
    winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT);
    const BYTE input[3] = { 'a', 'b', 'c' };
    BYTE digest[16] = { 0 };
    if (!winpr_Digest(WINPR_MD_MD4, input, sizeof(input), digest, sizeof(digest))) {
        return NO;
    }
    // RFC 1320 MD4("abc") = a448017aaf21d8525fc10ae87aa6729d
    static const BYTE expected[16] = {
        0xa4, 0x48, 0x01, 0x7a, 0xaf, 0x21, 0xd8, 0x52,
        0x5f, 0xc1, 0x0a, 0xe8, 0x7a, 0xa6, 0x72, 0x9d
    };
    return memcmp(digest, expected, sizeof(expected)) == 0;
}

- (void)connectWithConfig:(TeleFukuConnectionConfig *)config {
    if (_running.exchange(YES)) {
        return;
    }
    _stopRequested = NO;
    if (_stopEvent) {
        ResetEvent(_stopEvent);
    }

    // Copy password into C++ buffer so we can explicitly wipe it via memset_s on disconnect
    if (config.password.length > 0) {
        const char *utf8 = config.password.UTF8String;
        if (utf8) {
            _passwordBuffer.assign(utf8);
        }
    } else {
        secure_zero_string(_passwordBuffer);
    }

    dispatch_async(_sessionQueue, ^{
        [self runSessionLoopWithConfig:config];
    });
}

- (void)disconnect {
    _stopRequested = YES;
    if (_stopEvent) {
        SetEvent(_stopEvent);
    }
    std::lock_guard<std::mutex> lock(_inputMutex);
    if (_instance && _instance->context) {
        freerdp_abort_connect_context(_instance->context);
    }
}

// MARK: - Session Worker Loop

- (void)runSessionLoopWithConfig:(TeleFukuConnectionConfig *)config {
    // CRITICAL: Register static channel addin provider once so freerdp_client_load_addins
    // can locate statically-compiled channels (rdpdr, rdpsnd, audin, cliprdr, disp, rdpgfx, drdynvc).
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        freerdp_register_addin_provider(freerdp_channels_load_static_addin_entry, 0);
    });

    freerdp *instance = freerdp_new();
    if (!instance) {
        _running = NO;
        [self notifyDisconnectWithCode:0 message:@"無法初始化 libfreerdp 實例。"];
        return;
    }

    instance->ContextSize = sizeof(TeleFukuContext);
    instance->PreConnect = telefuku_pre_connect;
    instance->PostConnect = telefuku_post_connect;
    instance->PostDisconnect = telefuku_post_disconnect;
    instance->AuthenticateEx = telefuku_authenticate_ex;
    instance->VerifyCertificateEx = telefuku_verify_certificate_ex;
    instance->VerifyChangedCertificateEx = telefuku_verify_changed_certificate_ex;

    if (!freerdp_context_new(instance)) {
        freerdp_free(instance);
        _running = NO;
        [self notifyDisconnectWithCode:0 message:@"無法建立 libfreerdp Context。"];
        return;
    }

    auto *ctx = (TeleFukuContext *)instance->context;
    ctx->bridge = self;
    ctx->disp = NULL;
    ctx->gfx = NULL;
    ctx->cliprdr = NULL;

    {
        std::lock_guard<std::mutex> lock(_inputMutex);
        _instance = instance;
    }

    [self applyConfig:config toSettings:instance->context->settings];

    uint32_t lastErrorCode = 0;
    NSString *lastErrorMessage = nil;

    BOOL connectOK = freerdp_connect(instance);
    if (!connectOK) {
        lastErrorCode = freerdp_get_last_error(instance->context);
        const char *errStr = freerdp_get_last_error_string(lastErrorCode);
        lastErrorMessage = [self friendlyMessageForErrorCode:lastErrorCode fallbackCString:errStr];
    } else {
        _connected = YES;
        int actualW = instance->context->gdi ? instance->context->gdi->width : (int)config.width;
        int actualH = instance->context->gdi ? instance->context->gdi->height : (int)config.height;
        int actualBpp = (int)config.colorDepth;

        id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
        NSString *initialPipeline = [self detectPipelineNameForInstance:instance gfxConnected:(((TeleFukuContext *)instance->context)->gfx != NULL)];
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate rdpBridgeDidConnect:self width:actualW height:actualH colorDepth:actualBpp];
            [delegate rdpBridgeDidUpdatePipelineName:initialPipeline];
        });

        HANDLE handles[MAXIMUM_WAIT_OBJECTS];
        while (!_stopRequested.load() && !freerdp_shall_disconnect_context(instance->context)) {
            // Drain any pending keyboard/mouse/resize events on the SAME FreeRDP thread
            [self drainPendingInputsOnSessionThread:instance];

            DWORD count = 0;
            if (_stopEvent) {
                handles[count++] = _stopEvent;
            }
            if (_inputEvent) {
                handles[count++] = _inputEvent;
            }
            DWORD rdpStartIdx = count;
            DWORD rdpCount = freerdp_get_event_handles(instance->context, &handles[count], MAXIMUM_WAIT_OBJECTS - count);
            if (rdpCount == 0) {
                break;
            }
            count += rdpCount;

            // Compute tight wait timeout so paced mouse moves & coalesced wheel scrolls always flush their tail
            DWORD waitTimeoutMs = 50;
            uint64_t nowForWait = telefuku_now_ns();
            if (_hasPendingMouseMove.load(std::memory_order_relaxed)) {
                uint64_t minInterval = [self currentMouseMoveIntervalNs];
                uint64_t last = _lastMouseMoveSentNs.load(std::memory_order_relaxed);
                uint64_t elapsed = (nowForWait > last) ? (nowForWait - last) : 0;
                if (elapsed >= minInterval) {
                    waitTimeoutMs = 0;
                } else {
                    uint64_t remMs = (minInterval - elapsed + 999999ULL) / 1000000ULL;
                    waitTimeoutMs = MIN(waitTimeoutMs, (DWORD)MAX(1ULL, MIN(45ULL, remMs)));
                }
            }
            if (waitTimeoutMs > 0 && _hasPendingWheel.load(std::memory_order_relaxed)) {
                uint64_t lastWheel = _lastWheelSentNs.load(std::memory_order_relaxed);
                uint64_t elapsed = (nowForWait > lastWheel) ? (nowForWait - lastWheel) : 0;
                if (elapsed >= kWheelCoalesceIntervalNs) {
                    waitTimeoutMs = 0;
                } else {
                    uint64_t remMs = (kWheelCoalesceIntervalNs - elapsed + 999999ULL) / 1000000ULL;
                    waitTimeoutMs = MIN(waitTimeoutMs, (DWORD)MAX(1ULL, MIN(20ULL, remMs)));
                }
            }

            DWORD waitStatus = WaitForMultipleObjects(count, handles, FALSE, waitTimeoutMs);
            if (waitStatus == WAIT_FAILED) {
                break;
            }
            if (_stopRequested.load()) {
                break;
            }

            // Flush newly arrived clicks/keystrokes or newly due paced mouse/scroll events
            [self drainPendingInputsOnSessionThread:instance];

            // Drain ALL already-buffered TCP tile packets (up to 6ms cap) before committing 1 atomic GPU frame!
            // This eliminates visible "一格一格" tile-by-tile painting without introducing lag.
            uint64_t burstStartNs = telefuku_now_ns();
            int drainRounds = 0;
            BOOL connectionBroken = NO;
            while (drainRounds < 24) {
                if (!freerdp_check_event_handles(instance->context)) {
                    connectionBroken = YES;
                    break;
                }
                drainRounds++;

                // Immediately preempt frame burst draining when user clicks or types so input never stalls behind TCP frames
                if (_hasDiscreteInput.load(std::memory_order_acquire)) {
                    [self drainPendingInputsOnSessionThread:instance];
                }

                // Stop draining early if disconnecting or if SurfaceFrameMarker END already committed
                if (_stopRequested.load() || !_hasUncommittedPaint) {
                    break;
                }
                if ((telefuku_now_ns() - burstStartNs) >= kTileBurstDrainMaxNs) {
                    break;
                }
                // Check non-blockingly if more RDP packets are already waiting in the socket buffer
                DWORD rdpCountInner = freerdp_get_event_handles(instance->context, &handles[rdpStartIdx], MAXIMUM_WAIT_OBJECTS - rdpStartIdx);
                if (rdpCountInner == 0) break;
                DWORD pollStatus = WaitForMultipleObjects(rdpCountInner, &handles[rdpStartIdx], FALSE, 0);
                if (pollStatus == WAIT_TIMEOUT || pollStatus == WAIT_FAILED) {
                    break;
                }
            }
            if (connectionBroken) {
                break;
            }

            // Commit the accumulated dirty tiles atomically as 1 solid frame (single memcpy + single lock)
            if (_hasUncommittedPaint) {
                BOOL frameTimedOut = _inSurfaceFrame && ((telefuku_now_ns() - _surfaceFrameStartNs) >= kMaxFrameHoldNs);
                if (!_inSurfaceFrame || frameTimedOut) {
                    if (frameTimedOut) {
                        _inSurfaceFrame = NO;
                    }
                    [self flushPendingPaintOnSessionThread:instance->context];
                }
            }
        }

        lastErrorCode = freerdp_get_last_error(instance->context);
        if (!_stopRequested.load() && lastErrorCode != FREERDP_ERROR_SUCCESS) {
            const char *errStr = freerdp_get_last_error_string(lastErrorCode);
            lastErrorMessage = [self friendlyMessageForErrorCode:lastErrorCode fallbackCString:errStr];
        }

        freerdp_disconnect(instance);
    }

    _connected = NO;

    // Reset transient input & scroll coalescing state so reconnect starts completely clean
    os_unfair_lock_lock(&_pendingInputLock);
    _pendingInputs.clear();
    _hasDiscreteInput.store(NO, std::memory_order_release);
    _hasPendingMouseMove.store(NO, std::memory_order_relaxed);
    _isMouseButtonDragging.store(NO, std::memory_order_relaxed);
    _pendingWheelDeltaX = 0;
    _pendingWheelDeltaY = 0;
    _hasPendingWheel.store(NO, std::memory_order_release);
    os_unfair_lock_unlock(&_pendingInputLock);

    // Immediately wipe all credential buffers from memory using memset_s (SPEC Section 5)
    secure_wipe_freerdp_secrets(instance->context->settings);
    secure_zero_string(_passwordBuffer);

    {
        std::lock_guard<std::mutex> lock(_inputMutex);
        _instance = NULL;
    }

    freerdp_context_free(instance);
    freerdp_free(instance);
    _running = NO;

    [self notifyDisconnectWithCode:lastErrorCode message:lastErrorMessage];
}

// MARK: - FreeRDP Settings Configuration (All 8 Core Features)

- (void)applyConfig:(TeleFukuConnectionConfig *)config toSettings:(rdpSettings *)settings {
    if (!settings) return;

    // 3.1 Basic connection & authentication
    // Point FreeRDP's home/config directories inside our writable App Support container
    // so App Sandbox never blocks ~/.config/freerdp or persistent bitmap cache writes.
    NSArray<NSURL *> *appSupportURLs = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask];
    if (appSupportURLs.count > 0) {
        NSURL *freerdpDir = [[appSupportURLs.firstObject URLByAppendingPathComponent:@"TeleFuku" isDirectory:YES]
                             URLByAppendingPathComponent:@"freerdp" isDirectory:YES];
        [[NSFileManager defaultManager] createDirectoryAtURL:freerdpDir withIntermediateDirectories:YES attributes:nil error:nil];
        const char *dirPath = freerdpDir.path.UTF8String;
        if (dirPath) {
            freerdp_settings_set_string(settings, FreeRDP_HomePath, dirPath);
            freerdp_settings_set_string(settings, FreeRDP_ConfigPath, dirPath);
        }
    }

    freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH);
    freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_MACINTOSH);
    freerdp_settings_set_uint32(settings, FreeRDP_TcpConnectTimeout, 15000);
    freerdp_settings_set_bool(settings, FreeRDP_SoftwareGdi, TRUE);

    freerdp_settings_set_string(settings, FreeRDP_ServerHostname, config.hostname.UTF8String);
    freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, config.port);
    if (config.username.length > 0) {
        freerdp_settings_set_string(settings, FreeRDP_Username, config.username.UTF8String);
    }
    if (config.domain.length > 0) {
        freerdp_settings_set_string(settings, FreeRDP_Domain, config.domain.UTF8String);
    }
    if (!_passwordBuffer.empty()) {
        freerdp_settings_set_string(settings, FreeRDP_Password, _passwordBuffer.c_str());
    }

    freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, config.enableNLA ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_ExtSecurity, config.enableNLA ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_TlsSecurity, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_RdpSecurity, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_IgnoreCertificate, config.verifyCertificate ? FALSE : TRUE);

    // 3.3 Display & Retina scaling & 3.4 Color Depth
    uint32_t evenWidth = config.width - (config.width % 2);
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, MAX(640u, evenWidth));
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, MAX(480u, config.height));
    freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, config.colorDepth);

    if (config.retinaOptimization && config.desktopScaleFactor > 100 && config.desktopScaleFactor <= 200) {
        freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, config.desktopScaleFactor);
        uint32_t deviceScale = (config.desktopScaleFactor >= 180) ? 180 : 140;
        freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor, deviceScale);
    }

    freerdp_settings_set_bool(settings, FreeRDP_SupportDisplayControl, config.dynamicResolution ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_DynamicResolutionUpdate, config.dynamicResolution ? TRUE : FALSE);

    if (config.useAllMonitors && config.monitors.count > 1) {
        freerdp_settings_set_bool(settings, FreeRDP_UseMultimon, TRUE);
        std::vector<rdpMonitor> monitors;
        monitors.reserve(config.monitors.count);
        for (TeleFukuMonitorConfig *m in config.monitors) {
            rdpMonitor mon = {};
            mon.x = m.x;
            mon.y = m.y;
            mon.width = (INT32)m.width;
            mon.height = (INT32)m.height;
            mon.is_primary = m.isPrimary ? 1 : 0;
            mon.attributes.desktopScaleFactor = m.scaleFactor;
            mon.attributes.deviceScaleFactor = (m.scaleFactor >= 180) ? 180 : (m.scaleFactor >= 140 ? 140 : 100);
            monitors.push_back(mon);
        }
        freerdp_settings_set_monitor_def_array_sorted(settings, monitors.data(), monitors.size());
    }

    // 3.5 Remote Audio (Playback & Microphone)
    switch (config.audioOutputMode) {
        case TeleFukuAudioOutputModeLocal:
            freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, TRUE);
            freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, FALSE);
            break;
        case TeleFukuAudioOutputModeRemote:
            freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, FALSE);
            freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, TRUE);
            break;
        case TeleFukuAudioOutputModeNone:
            freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, FALSE);
            freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, FALSE);
            break;
    }
    freerdp_settings_set_bool(settings, FreeRDP_AudioCapture, config.enableMicrophone ? TRUE : FALSE);

    // 3.7 Local Devices & Resources (Clipboard + Folder Redirection via rdpdr drive)
    freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, config.enableClipboard ? TRUE : FALSE);
    if (config.sharedFolders.count > 0) {
        freerdp_settings_set_bool(settings, FreeRDP_DeviceRedirection, TRUE);
        for (TeleFukuSharedFolderConfig *folder in config.sharedFolders) {
            if (folder.alias.length == 0 || folder.path.length == 0) continue;
            const char *params[4];
            size_t count = 3;
            params[0] = "drive";
            params[1] = folder.alias.UTF8String;
            params[2] = folder.path.UTF8String;
            if (folder.readOnly) {
                params[3] = "ro";
                count = 4;
            }
            freerdp_client_add_device_channel(settings, count, params);
        }
    }

    // 3.8 Experience & Performance Optimization (Zero-Latency RDP 10.x Pipeline)
    UINT32 connType = CONNECTION_TYPE_AUTODETECT;
    switch (config.connectionPreset) {
        case TeleFukuConnectionPresetAuto: connType = CONNECTION_TYPE_AUTODETECT; break;
        case TeleFukuConnectionPresetLAN: connType = CONNECTION_TYPE_LAN; break;
        case TeleFukuConnectionPresetBroadband: connType = CONNECTION_TYPE_BROADBAND_HIGH; break;
        case TeleFukuConnectionPresetWAN: connType = CONNECTION_TYPE_WAN; break;
        case TeleFukuConnectionPresetLowBandwidth: connType = CONNECTION_TYPE_BROADBAND_LOW; break;
    }
    if (config.autoDetect) {
        connType = CONNECTION_TYPE_AUTODETECT;
    }
    freerdp_set_connection_type(settings, connType);

    // Core low-latency transport & framing flags
    freerdp_settings_set_bool(settings, FreeRDP_FastPathOutput, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_FastPathInput, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_FrameMarkerCommandEnabled, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SurfaceFrameMarkerEnabled, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportHeartbeatPdu, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_CompressionEnabled, TRUE);
    freerdp_settings_set_uint32(settings, FreeRDP_LargePointerFlag, LARGE_POINTER_FLAG_96x96 | LARGE_POINTER_FLAG_384x384);
    freerdp_settings_set_bool(settings, FreeRDP_TcpKeepAlive, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_NetworkAutoDetect, config.autoDetect ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportDynamicChannels, TRUE);

    if (config.enableHardwareDecoding && config.colorDepth == 32) {
        freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_GfxH264, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_GfxSendQoeAck, TRUE);
        TeleFukuGraphicsCodecMode codecMode = config.graphicsCodecMode;
        // Preserve compatibility if a caller only toggled legacy preferAVC444=YES
        if (config.preferAVC444 && codecMode == TeleFukuGraphicsCodecModeAVC420) {
            codecMode = TeleFukuGraphicsCodecModeAVC444;
        }
        switch (codecMode) {
            case TeleFukuGraphicsCodecModeAVC420:
                // Single-stream H.264 4:2:0: ~40-50% lower bandwidth than AVC444 while avoiding 64x64 progressive tiles.
                // Ideal for TCP VPN tunnels where bursts trigger outer TCP bufferbloat / retransmission.
                freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxProgressive, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxProgressiveV2, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxPlanar, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_RemoteFxImageCodec, FALSE);
                break;
            case TeleFukuGraphicsCodecModeAVC444:
                // Dual-stream AVC444/v2: sharpest chroma text for LAN / high-bandwidth links.
                freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, TRUE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, TRUE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxProgressive, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxProgressiveV2, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxPlanar, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_RemoteFxImageCodec, FALSE);
                break;
            case TeleFukuGraphicsCodecModeProgressive:
                // RFX Progressive + RemoteFX tile fallback for older servers or pure-CPU VMs.
                freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, FALSE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxProgressive, TRUE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxProgressiveV2, TRUE);
                freerdp_settings_set_bool(settings, FreeRDP_GfxPlanar, TRUE);
                freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, TRUE);
                freerdp_settings_set_bool(settings, FreeRDP_RemoteFxImageCodec, TRUE);
                break;
        }
        freerdp_settings_set_bool(settings, FreeRDP_NSCodec, TRUE);
    } else if (config.colorDepth == 32) {
        freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_GfxH264, FALSE);
        freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, FALSE);
        freerdp_settings_set_bool(settings, FreeRDP_GfxProgressive, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_GfxProgressiveV2, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_GfxPlanar, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_GfxSendQoeAck, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_NSCodec, TRUE);
    } else {
        freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, FALSE);
        freerdp_settings_set_bool(settings, FreeRDP_GfxH264, FALSE);
        freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, FALSE);
        freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, FALSE);
        freerdp_settings_set_bool(settings, FreeRDP_NSCodec, TRUE);
    }

    // IMPORTANT: In FreeRDP 3, freerdp_set_connection_type sets individual performance booleans
    // which override PerformanceFlags unless explicitly synchronized here!
    freerdp_settings_set_bool(settings, FreeRDP_DisableWallpaper, config.showWallpaper ? FALSE : TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_AllowFontSmoothing, config.fontSmoothing ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_DisableFullWindowDrag, config.fullWindowDrag ? FALSE : TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_DisableMenuAnims, config.menuAnimations ? FALSE : TRUE);
    // Disable heavy DWM blur & window-close fade animations when menuAnimations is OFF (instant X close!)
    freerdp_settings_set_bool(settings, FreeRDP_AllowDesktopComposition, config.menuAnimations ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_DisableThemes, FALSE);

    UINT32 perfFlags = 0;
    if (!config.showWallpaper) {
        perfFlags |= PERF_DISABLE_WALLPAPER;
    }
    if (config.fontSmoothing) {
        perfFlags |= PERF_ENABLE_FONT_SMOOTHING;
    }
    if (!config.fullWindowDrag) {
        perfFlags |= PERF_DISABLE_FULLWINDOWDRAG;
    }
    if (!config.menuAnimations) {
        perfFlags |= PERF_DISABLE_MENUANIMATIONS;
    } else {
        perfFlags |= PERF_ENABLE_DESKTOP_COMPOSITION;
    }
    freerdp_settings_set_uint32(settings, FreeRDP_PerformanceFlags, perfFlags);
    freerdp_settings_set_bool(settings, FreeRDP_BitmapCachePersistEnabled, config.persistentBitmapCache ? TRUE : FALSE);
}

// MARK: - FreeRDP Lifecycle Callbacks

- (BOOL)handlePreConnect:(freerdp *)instance {
    rdpSettings *settings = instance->context->settings;
    if (!settings) return FALSE;

    PubSub_SubscribeChannelConnected(instance->context->pubSub, telefuku_on_channel_connected);
    PubSub_SubscribeChannelDisconnected(instance->context->pubSub, telefuku_on_channel_disconnected);

    if (!freerdp_client_load_addins(instance->context->channels, settings)) {
        return FALSE;
    }
    return TRUE;
}

- (BOOL)handlePostConnect:(freerdp *)instance {
    if (!gdi_init(instance, PIXEL_FORMAT_BGRA32)) {
        return FALSE;
    }

    // Register native macOS hardware cursor callbacks (0ms local pointer movement!)
    if (instance->context->graphics) {
        rdpPointer pointerProto = {};
        pointerProto.size = sizeof(TeleFukuPointer);
        pointerProto.New = telefuku_pointer_new;
        pointerProto.Free = telefuku_pointer_free;
        pointerProto.Set = telefuku_pointer_set;
        pointerProto.SetNull = telefuku_pointer_set_null;
        pointerProto.SetDefault = telefuku_pointer_set_default;
        pointerProto.SetPosition = telefuku_pointer_set_position;
        graphics_register_pointer(instance->context->graphics, &pointerProto);
    }

    if (instance->context->update) {
        instance->context->update->EndPaint = telefuku_end_paint;
        instance->context->update->DesktopResize = telefuku_desktop_resize;
        _origSurfaceFrameMarker = instance->context->update->SurfaceFrameMarker;
        instance->context->update->SurfaceFrameMarker = telefuku_surface_frame_marker;
    }
    _inSurfaceFrame = NO;
    _hasUncommittedPaint = NO;
    _pendingDirtyRect = CGRectNull;
    return TRUE;
}

- (void)handlePostDisconnect:(freerdp *)instance {
    [_clipboardBridge detach];
    if (instance && instance->context) {
        PubSub_UnsubscribeChannelConnected(instance->context->pubSub, telefuku_on_channel_connected);
        PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub, telefuku_on_channel_disconnected);
        auto *ctx = (TeleFukuContext *)instance->context;
        if (ctx->gfx && instance->context->gdi) {
            gdi_graphics_pipeline_uninit(instance->context->gdi, ctx->gfx);
            ctx->gfx = NULL;
        }
        gdi_free(instance);
    }
}

- (BOOL)handleEndPaint:(rdpContext *)context {
    if (!context || !context->gdi || !context->gdi->primary_buffer) {
        return TRUE;
    }
    rdpGdi *gdi = context->gdi;
    if (gdi->suppressOutput) {
        return TRUE;
    }

    CGRect dirtyRect = CGRectNull;
    HGDI_WND hwnd = (gdi->primary && gdi->primary->hdc) ? gdi->primary->hdc->hwnd : NULL;

    if (hwnd && hwnd->invalid) {
        if (hwnd->invalid->null && hwnd->ninvalid == 0) {
            return TRUE;
        }
        if (hwnd->ninvalid > 0 && hwnd->cinvalid) {
            for (INT32 i = 0; i < hwnd->ninvalid; i++) {
                const GDI_RGN &r = hwnd->cinvalid[i];
                if (!r.null && r.w > 0 && r.h > 0) {
                    CGRect rect = CGRectMake(r.x, r.y, r.w, r.h);
                    dirtyRect = CGRectIsNull(dirtyRect) ? rect : CGRectUnion(dirtyRect, rect);
                }
            }
        }
        if (CGRectIsNull(dirtyRect) && !hwnd->invalid->null && hwnd->invalid->w > 0 && hwnd->invalid->h > 0) {
            dirtyRect = CGRectMake(hwnd->invalid->x, hwnd->invalid->y, hwnd->invalid->w, hwnd->invalid->h);
        }
    }

    if (CGRectIsNull(dirtyRect)) {
        dirtyRect = CGRectMake(0, 0, gdi->width, gdi->height);
    }

    // Coalesce dirty rectangles on the FreeRDP session thread (0 locks, 0 redundant memcpy)
    // and perform a single copy into Metal's CPU mirror once the frame commits.
    _pendingDirtyRect = CGRectIsNull(_pendingDirtyRect)
        ? dirtyRect
        : CGRectUnion(_pendingDirtyRect, dirtyRect);
    _hasUncommittedPaint = YES;

    if (hwnd && hwnd->invalid) {
        hwnd->invalid->null = TRUE;
        hwnd->ninvalid = 0;
    }
    return TRUE;
}

- (void)flushPendingPaintOnSessionThread:(rdpContext *)context {
    if (!_hasUncommittedPaint) return;
    _hasUncommittedPaint = NO;

    CGRect dirtyRect = _pendingDirtyRect;
    _pendingDirtyRect = CGRectNull;

    if (!context || !context->gdi || !context->gdi->primary_buffer) return;
    rdpGdi *gdi = context->gdi;
    if (gdi->suppressOutput || gdi->width <= 0 || gdi->height <= 0) return;

    if (CGRectIsNull(dirtyRect)) {
        dirtyRect = CGRectMake(0, 0, gdi->width, gdi->height);
    }

    [self recordCommittedFrameCadence];
    id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
    if (delegate) {
        [delegate rdpBridgeDidUpdateFramebuffer:gdi->primary_buffer
                                          width:(int)gdi->width
                                         height:(int)gdi->height
                                    bytesPerRow:(int)gdi->stride
                                      dirtyRect:dirtyRect
                                         commit:YES];
    }
}

- (BOOL)handleSurfaceFrameMarker:(rdpContext *)context marker:(const SURFACE_FRAME_MARKER *)marker {
    if (marker) {
        if (marker->frameAction == SURFACECMD_FRAMEACTION_BEGIN) {
            _inSurfaceFrame = YES;
            _surfaceFrameStartNs = telefuku_now_ns();
        } else if (marker->frameAction == SURFACECMD_FRAMEACTION_END) {
            _inSurfaceFrame = NO;
            if (_hasUncommittedPaint) {
                [self flushPendingPaintOnSessionThread:context];
            }
        }
    }
    if (_origSurfaceFrameMarker) {
        return _origSurfaceFrameMarker(context, marker);
    }
    return TRUE;
}

- (NSString *)detectPipelineNameForInstance:(freerdp *)instance gfxConnected:(BOOL)gfxConnected {
    if (!instance || !instance->context || !instance->context->settings) {
        return @"GDI Bitmap";
    }
    rdpSettings *s = instance->context->settings;
    if (gfxConnected) {
        if (freerdp_settings_get_bool(s, FreeRDP_GfxAVC444)) {
            return @"RDPGFX · AVC444";
        }
        if (freerdp_settings_get_bool(s, FreeRDP_GfxH264)) {
            return @"RDPGFX · H.264 4:2:0";
        }
        return @"RDPGFX · Progressive";
    }
    if (freerdp_settings_get_bool(s, FreeRDP_RemoteFxCodec)) {
        return @"RemoteFX";
    }
    return @"GDI Bitmap";
}

- (BOOL)handleDesktopResize:(rdpContext *)context {
    if (!context || !context->gdi || !context->settings) return FALSE;
    UINT32 newWidth = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
    UINT32 newHeight = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);

    if (!gdi_resize(context->gdi, newWidth, newHeight)) {
        return FALSE;
    }
    _pendingDirtyRect = CGRectNull;
    _hasUncommittedPaint = NO;
    id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate rdpBridgeDidResizeDesktopToWidth:(int)newWidth height:(int)newHeight];
    });
    return TRUE;
}

- (void)handleChannelConnected:(const ChannelConnectedEventArgs *)e {
    if (!e || !e->name || !_instance || !_instance->context) return;
    auto *ctx = (TeleFukuContext *)_instance->context;

    if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0) {
        ctx->gfx = (RdpgfxClientContext *)e->pInterface;
        if (_instance->context->gdi && ctx->gfx) {
            gdi_graphics_pipeline_init(_instance->context->gdi, ctx->gfx);
        }
        NSString *pipeline = [self detectPipelineNameForInstance:_instance gfxConnected:YES];
        id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate rdpBridgeDidUpdatePipelineName:pipeline];
        });
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        std::lock_guard<std::mutex> lock(_dispMutex);
        ctx->disp = (DispClientContext *)e->pInterface;
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        ctx->cliprdr = (CliprdrClientContext *)e->pInterface;
        [_clipboardBridge attachToCliprdrContext:ctx->cliprdr];
    }
}

- (void)handleChannelDisconnected:(const ChannelDisconnectedEventArgs *)e {
    if (!e || !e->name || !_instance || !_instance->context) return;
    auto *ctx = (TeleFukuContext *)_instance->context;

    if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0) {
        if (_instance->context->gdi && ctx->gfx) {
            gdi_graphics_pipeline_uninit(_instance->context->gdi, ctx->gfx);
        }
        ctx->gfx = NULL;
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        std::lock_guard<std::mutex> lock(_dispMutex);
        ctx->disp = NULL;
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        [_clipboardBridge detach];
        ctx->cliprdr = NULL;
    }
}

- (BOOL)handleAuthenticate:(freerdp *)instance
                  username:(char **)username
                  password:(char **)password
                    domain:(char **)domain {
    id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
    if (!delegate) return FALSE;

    const char *hostCStr = freerdp_settings_get_string(instance->context->settings, FreeRDP_ServerHostname);
    NSString *host = hostCStr ? [NSString stringWithUTF8String:hostCStr] : @"";
    NSString *initialUser = (username && *username) ? [NSString stringWithUTF8String:*username] : @"";

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL didAccept = NO;
    __block NSString *enteredUser = nil;
    __block NSString *enteredPass = nil;
    __block NSString *enteredDomain = nil;

    [delegate rdpBridgeRequestCredentialsForHost:host
                                 initialUsername:initialUser
                                      completion:^(BOOL accepted, NSString * _Nullable u, NSString * _Nullable p, NSString * _Nullable d) {
        didAccept = accepted;
        enteredUser = u;
        enteredPass = p;
        enteredDomain = d;
        dispatch_semaphore_signal(sem);
    }];

    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 120LL * NSEC_PER_SEC));
    if (!didAccept) return FALSE;

    if (username && enteredUser.length > 0) {
        free(*username);
        *username = strdup(enteredUser.UTF8String);
    }
    if (domain && enteredDomain.length > 0) {
        free(*domain);
        *domain = strdup(enteredDomain.UTF8String);
    }
    if (password && enteredPass) {
        if (*password) {
            size_t oldLen = strlen(*password);
            memset_s(*password, oldLen, 0, oldLen);
            free(*password);
        }
        *password = strdup(enteredPass.UTF8String);
    }
    return TRUE;
}

- (DWORD)handleVerifyCertificateHost:(const char *)host
                               port:(UINT16)port
                         commonName:(const char *)commonName
                            subject:(const char *)subject
                             issuer:(const char *)issuer
                        fingerprint:(const char *)fingerprint
                     oldFingerprint:(nullable const char *)oldFingerprint
                          isChanged:(BOOL)isChanged {
    id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
    if (!delegate) return 0;

    TeleFukuCertificatePrompt *prompt = [[TeleFukuCertificatePrompt alloc] init];
    prompt.host = host ? [NSString stringWithUTF8String:host] : @"";
    prompt.port = port;
    prompt.commonName = commonName ? [NSString stringWithUTF8String:commonName] : @"";
    prompt.subject = subject ? [NSString stringWithUTF8String:subject] : @"";
    prompt.issuer = issuer ? [NSString stringWithUTF8String:issuer] : @"";
    prompt.fingerprint = fingerprint ? [NSString stringWithUTF8String:fingerprint] : @"";
    prompt.oldFingerprint = oldFingerprint ? [NSString stringWithUTF8String:oldFingerprint] : nil;
    prompt.isChanged = isChanged;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block TeleFukuCertificateDecision userDecision = TeleFukuCertificateDecisionReject;

    [delegate rdpBridgeVerifyCertificate:prompt completion:^(TeleFukuCertificateDecision decision) {
        userDecision = decision;
        dispatch_semaphore_signal(sem);
    }];

    // Wait for user confirmation in UI (up to 120 seconds)
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 120LL * NSEC_PER_SEC));

    // FreeRDP VerifyCertificateEx return values: 1 = permanently accept, 2 = temporarily accept, 0 = reject
    return (DWORD)userDecision;
}

// MARK: - Single-Thread Event-Driven Adaptive Input Forwarding

- (uint64_t)currentMouseMoveIntervalNs {
    if (_isMouseButtonDragging.load(std::memory_order_relaxed)) {
        uint64_t smoothed = _smoothedFrameIntervalNs.load(std::memory_order_relaxed);
        return MAX(kDragMoveMinIntervalNs, MIN(kDragMoveMaxIntervalNs, smoothed));
    }
    return kMouseMoveMinIntervalNs;
}

- (void)recordCommittedFrameCadence {
    uint64_t now = telefuku_now_ns();
    uint64_t prev = _lastCommitFrameNs.exchange(now, std::memory_order_relaxed);
    if (prev > 0 && now > prev) {
        uint64_t delta = now - prev;
        // Only adapt during active motion bursts (ignore idle pauses > 150ms)
        if (delta >= 5ULL * 1000000ULL && delta <= 150ULL * 1000000ULL) {
            uint64_t clamped = MAX(kDragMoveMinIntervalNs, MIN(kDragMoveMaxIntervalNs, delta));
            uint64_t oldAvg = _smoothedFrameIntervalNs.load(std::memory_order_relaxed);
            uint64_t newAvg = (oldAvg * 3 + clamped) / 4;
            _smoothedFrameIntervalNs.store(newAvg, std::memory_order_relaxed);
        }
    }
}

- (void)drainPendingInputsOnSessionThread:(freerdp *)instance {
    if (!instance || !instance->context || !instance->context->input) return;

    // 1. Swap pending discrete input events first so we know if a click/keystroke requires immediate flush
    std::vector<TeleFukuPendingInput> batch;
    os_unfair_lock_lock(&_pendingInputLock);
    if (!_pendingInputs.empty()) {
        batch.swap(_pendingInputs);
    }
    _hasDiscreteInput.store(NO, std::memory_order_release);
    os_unfair_lock_unlock(&_pendingInputLock);

    uint64_t now = telefuku_now_ns();

    // 2. Adaptively pace mouse moves/drags so high-RTT VPN tunnels never accumulate a 5-frame drag backlog,
    // while clicks and keystrokes always execute immediately (0ms).
    if (_hasPendingMouseMove.load(std::memory_order_relaxed)) {
        uint64_t minInterval = [self currentMouseMoveIntervalNs];
        uint64_t last = _lastMouseMoveSentNs.load(std::memory_order_relaxed);
        if (!batch.empty() || last == 0 || (now - last) >= minInterval) {
            if (_hasPendingMouseMove.exchange(NO)) {
                uint16_t x = _pendingMouseX.load(std::memory_order_relaxed);
                uint16_t y = _pendingMouseY.load(std::memory_order_relaxed);
                freerdp_input_send_mouse_event(instance->context->input, PTR_FLAGS_MOVE, x, y);
                _lastMouseMoveSentNs.store(now, std::memory_order_relaxed);
            }
        }
    }

    // 3. Flush coalesced trackpad/mouse wheel scroll deltas (~50 Hz cap) to prevent flooding TCP VPN send buffers
    if (_hasPendingWheel.load(std::memory_order_relaxed)) {
        uint64_t lastWheel = _lastWheelSentNs.load(std::memory_order_relaxed);
        if (!batch.empty() || lastWheel == 0 || (now - lastWheel) >= kWheelCoalesceIntervalNs) {
            int32_t accX = 0;
            int32_t accY = 0;
            uint16_t wx = 0;
            uint16_t wy = 0;
            BOOL hadWheel = NO;
            os_unfair_lock_lock(&_pendingInputLock);
            if (_hasPendingWheel.load(std::memory_order_relaxed)) {
                accX = _pendingWheelDeltaX;
                accY = _pendingWheelDeltaY;
                wx = _pendingWheelX;
                wy = _pendingWheelY;
                _pendingWheelDeltaX = 0;
                _pendingWheelDeltaY = 0;
                _hasPendingWheel.store(NO, std::memory_order_release);
                hadWheel = YES;
            }
            os_unfair_lock_unlock(&_pendingInputLock);

            if (hadWheel) {
                while (accY != 0) {
                    int16_t step = (int16_t)MAX(-255, MIN(255, accY));
                    accY -= step;
                    UINT16 flags = PTR_FLAGS_WHEEL;
                    if (step < 0) {
                        flags |= PTR_FLAGS_WHEEL_NEGATIVE | ((UINT16)(step & WheelRotationMask));
                    } else {
                        flags |= ((UINT16)(step & WheelRotationMask));
                    }
                    freerdp_input_send_mouse_event(instance->context->input, flags, wx, wy);
                }
                while (accX != 0) {
                    int16_t step = (int16_t)MAX(-255, MIN(255, accX));
                    accX -= step;
                    UINT16 flags = PTR_FLAGS_HWHEEL;
                    if (step < 0) {
                        flags |= PTR_FLAGS_WHEEL_NEGATIVE | ((UINT16)(step & WheelRotationMask));
                    } else {
                        flags |= ((UINT16)(step & WheelRotationMask));
                    }
                    freerdp_input_send_mouse_event(instance->context->input, flags, wx, wy);
                }
                _lastWheelSentNs.store(now, std::memory_order_relaxed);
            }
        }
    }

    if (batch.empty()) return;

    auto *ctx = (TeleFukuContext *)instance->context;
    for (const auto &ev : batch) {
        switch (ev.kind) {
            case TeleFukuInputKind::Keyboard: {
                UINT16 flags = ev.d ? KBD_FLAGS_DOWN : KBD_FLAGS_RELEASE;
                if (ev.c) {
                    flags |= KBD_FLAGS_EXTENDED;
                }
                freerdp_input_send_keyboard_event(instance->context->input, flags, (UINT8)(ev.a & 0xFF));
                break;
            }
            case TeleFukuInputKind::MouseButton: {
                UINT16 flags = ev.a | (ev.c ? PTR_FLAGS_DOWN : 0);
                freerdp_input_send_mouse_event(instance->context->input, flags, ev.b, (uint16_t)ev.d);
                break;
            }
            case TeleFukuInputKind::DynamicResize: {
                std::lock_guard<std::mutex> lock(_dispMutex);
                if (ctx->disp && ctx->disp->SendMonitorLayout) {
                    DISPLAY_CONTROL_MONITOR_LAYOUT layout = {};
                    layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
                    layout.Left = 0;
                    layout.Top = 0;
                    layout.Width = ev.u1 - (ev.u1 % 2);
                    layout.Height = ev.u2;
                    layout.PhysicalWidth = layout.Width;
                    layout.PhysicalHeight = layout.Height;
                    layout.Orientation = ORIENTATION_LANDSCAPE;
                    layout.DesktopScaleFactor = MIN(200u, MAX(100u, ev.u3));
                    layout.DeviceScaleFactor = (ev.u3 >= 180) ? 180 : (ev.u3 >= 140 ? 140 : 100);
                    ctx->disp->SendMonitorLayout(ctx->disp, 1, &layout);
                }
                break;
            }
        }
    }
}

- (void)enqueueInput:(const TeleFukuPendingInput &)event {
    os_unfair_lock_lock(&_pendingInputLock);
    _pendingInputs.push_back(event);
    _hasDiscreteInput.store(YES, std::memory_order_release);
    os_unfair_lock_unlock(&_pendingInputLock);
    if (_inputEvent) {
        SetEvent(_inputEvent);
    }
}

- (void)sendKeyboardScancode:(uint16_t)scancode extended:(BOOL)extended keyDown:(BOOL)keyDown {
    if (!_connected.load()) return;
    TeleFukuPendingInput ev = {};
    ev.kind = TeleFukuInputKind::Keyboard;
    ev.a = scancode;
    ev.c = extended ? 1 : 0;
    ev.d = keyDown ? 1 : 0;
    [self enqueueInput:ev];
}

- (void)sendMouseMoveX:(uint16_t)x y:(uint16_t)y {
    if (!_connected.load()) return;
    _pendingMouseX.store(x, std::memory_order_relaxed);
    _pendingMouseY.store(y, std::memory_order_relaxed);
    _hasPendingMouseMove.store(YES, std::memory_order_release);

    uint64_t minInterval = [self currentMouseMoveIntervalNs];
    uint64_t now = telefuku_now_ns();
    uint64_t last = _lastMouseMoveSentNs.load(std::memory_order_relaxed);
    if (last == 0 || (now - last) >= minInterval) {
        if (_inputEvent) {
            SetEvent(_inputEvent);
        }
    }
}

- (void)sendMouseButtonFlags:(uint16_t)buttonFlags isDown:(BOOL)isDown x:(uint16_t)x y:(uint16_t)y {
    if (!_connected.load()) return;
    if (buttonFlags == PTR_FLAGS_BUTTON1) {
        _isMouseButtonDragging.store(isDown, std::memory_order_relaxed);
    }
    _hasPendingMouseMove.store(NO);
    TeleFukuPendingInput ev = {};
    ev.kind = TeleFukuInputKind::MouseButton;
    ev.a = buttonFlags;
    ev.b = x;
    ev.c = isDown ? 1 : 0;
    ev.d = (int16_t)y;
    [self enqueueInput:ev];
}

- (void)sendMouseWheelDeltaX:(int16_t)deltaX deltaY:(int16_t)deltaY x:(uint16_t)x y:(uint16_t)y {
    if (!_connected.load()) return;
    if (deltaX == 0 && deltaY == 0) return;

    uint64_t now = telefuku_now_ns();
    BOOL shouldWake = NO;
    os_unfair_lock_lock(&_pendingInputLock);
    _pendingWheelDeltaX = MAX(-2040, MIN(2040, _pendingWheelDeltaX + (int32_t)deltaX));
    _pendingWheelDeltaY = MAX(-2040, MIN(2040, _pendingWheelDeltaY + (int32_t)deltaY));
    _pendingWheelX = x;
    _pendingWheelY = y;
    _hasPendingWheel.store(YES, std::memory_order_release);
    uint64_t lastWheel = _lastWheelSentNs.load(std::memory_order_relaxed);
    shouldWake = (lastWheel == 0 || (now - lastWheel) >= kWheelCoalesceIntervalNs);
    os_unfair_lock_unlock(&_pendingInputLock);

    if (shouldWake && _inputEvent) {
        SetEvent(_inputEvent);
    }
}

// MARK: - Dynamic Resolution (DISP) & Outgoing File Transfer

- (void)requestDynamicResizeWidth:(uint32_t)width height:(uint32_t)height scaleFactor:(uint32_t)scaleFactor {
    if (!_connected.load()) return;
    TeleFukuPendingInput ev = {};
    ev.kind = TeleFukuInputKind::DynamicResize;
    ev.u1 = width;
    ev.u2 = height;
    ev.u3 = scaleFactor;
    [self enqueueInput:ev];
}

- (BOOL)stageOutgoingFileURLs:(NSArray<NSURL *> *)urls {
    if (!_connected.load() || urls.count == 0) return NO;
    return [_clipboardBridge stageOutgoingFileURLs:urls];
}

// MARK: - TeleFukuClipboardBridgeDelegate

- (void)clipboardBridgeDidUpdateFileTransfer:(TeleFukuFileTransferState *)state {
    [self.delegate rdpBridgeDidUpdateFileTransfer:state];
}

- (void)clipboardBridgeDidReceiveRemoteFiles:(NSArray<NSURL *> *)fileURLs {
    [self.delegate rdpBridgeDidReceiveRemoteFiles:fileURLs];
}

// MARK: - Error Formatting

- (void)notifyDisconnectWithCode:(uint32_t)code message:(nullable NSString *)message {
    id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate rdpBridgeDidDisconnect:self errorCode:code errorMessage:message];
    });
}

- (NSString *)friendlyMessageForErrorCode:(uint32_t)code fallbackCString:(nullable const char *)fallback {
    const char *errNameCStr = freerdp_get_last_error_name(code);
    NSString *errName = (errNameCStr && errNameCStr[0] != '\0')
        ? [NSString stringWithUTF8String:errNameCStr]
        : [NSString stringWithFormat:@"0x%08X", code];

    switch (code) {
        case FREERDP_ERROR_AUTHENTICATION_FAILED:
        case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
        case FREERDP_ERROR_CONNECT_WRONG_PASSWORD:
        case FREERDP_ERROR_CONNECT_ACCESS_DENIED:
        case FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS:
            return [NSString stringWithFormat:@"身分驗證失敗，請確認帳號、網域與密碼是否正確。(%@)", errName];
        case FREERDP_ERROR_CONNECT_FAILED:
        case FREERDP_ERROR_DNS_NAME_NOT_FOUND:
            return [NSString stringWithFormat:@"無法連線至遠端主機（%@）。若目標為區網 IP，請確認「系統設定 → 隱私權與安全性 → 區域網路」已允許 TeleFuku，並確認遠端桌面（連接埠 3389）與防火牆設定。", errName];
        case FREERDP_ERROR_TLS_CONNECT_FAILED:
            return [NSString stringWithFormat:@"TLS 安全交握失敗，遠端主機可能拒絕加密連線。(%@)", errName];
        case FREERDP_ERROR_CONNECT_CANCELLED:
            return @"連線已由使用者取消。";
        case FREERDP_ERROR_SECURITY_NEGO_CONNECT_FAILED:
        case FREERDP_ERROR_CONNECT_HYBRID_REQUIRED_BY_SERVER:
            return [NSString stringWithFormat:@"NLA 網路層級驗證交握失敗，請確認遠端主機 NLA 設定或在設定檔中切換 NLA 選項。(%@)", errName];
        case FREERDP_ERROR_CONNECT_TRANSPORT_FAILED:
            return [NSString stringWithFormat:@"連線傳輸層交握中斷（%@）。常見原因：密碼未填或錯誤、遠端主機強制要求 NLA（請於設定檔開啟 NLA）、或遠端主動中斷連線。", errName];
        default:
            if (fallback && fallback[0] != '\0') {
                return [NSString stringWithFormat:@"%s (%@ / 0x%08X)", fallback, errName, code];
            }
            return [NSString stringWithFormat:@"連線已中斷 (%@ / 0x%08X)", errName, code];
    }
}

@end

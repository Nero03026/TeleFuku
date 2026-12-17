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

static constexpr uint64_t kMouseMoveMinIntervalNs  = 14ULL * 1000000ULL;
static constexpr uint64_t kDragMoveMinIntervalNs   = 24ULL * 1000000ULL;
static constexpr uint64_t kDragMoveMaxIntervalNs   = 45ULL * 1000000ULL;
static constexpr uint64_t kWheelCoalesceIntervalNs = 20ULL * 1000000ULL;
static constexpr uint64_t kTileBurstDrainMaxNs     = 6ULL * 1000000ULL;
static constexpr uint64_t kMaxFrameHoldNs          = 33ULL * 1000000ULL;

static inline uint64_t telefuku_now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

@implementation TeleFukuSharedFolderConfig
@end
@implementation TeleFukuMonitorConfig
@end
@implementation TeleFukuCertificatePrompt
@end
@implementation TeleFukuFileTransferState
@end

@implementation TeleFukuConnectionConfig
- (instancetype)init {
    if ((self = [super init])) {
        _hostname = @""; _port = 3389; _domain = @""; _username = @""; _password = @"";
        _enableNLA = YES; _verifyCertificate = YES;
        _width = 1920; _height = 1080; _colorDepth = 32;
        _dynamicResolution = YES; _retinaOptimization = YES; _desktopScaleFactor = 100;
        _monitors = @[]; _sharedFolders = @[];
        _audioOutputMode = TeleFukuAudioOutputModeLocal;
        _enableClipboard = YES; _autoDetect = YES; _enableHardwareDecoding = YES;
        _graphicsCodecMode = TeleFukuGraphicsCodecModeAVC420;
        _showWallpaper = YES; _fontSmoothing = YES; _fullWindowDrag = YES; _persistentBitmapCache = YES;
    }
    return self;
}
@end

struct TeleFukuContext {
    rdpClientContext common;
    __unsafe_unretained TeleFukuClientBridge *bridge;
    DispClientContext *disp;
    RdpgfxClientContext *gfx;
    CliprdrClientContext *cliprdr;
};

struct TeleFukuPointer {
    rdpPointer pointer;
    CFTypeRef cursorRef;
};

enum class TeleFukuInputKind : uint8_t { Keyboard = 0, MouseButton = 1, DynamicResize = 2 };

struct TeleFukuPendingInput {
    TeleFukuInputKind kind;
    uint16_t a, b;
    int16_t c, d;
    uint32_t u1, u2, u3;
};

static void secure_zero_string(std::string &str) {
    if (!str.empty()) { memset_s(&str[0], str.size(), 0, str.size()); str.clear(); }
}

static void secure_wipe_freerdp_secrets(rdpSettings *settings) {
    if (!settings) return;
    if (const char *pwd = freerdp_settings_get_string(settings, FreeRDP_Password); pwd && pwd[0] != '\0') {
        memset_s((void *)pwd, strlen(pwd), 0, strlen(pwd));
    }
    freerdp_settings_set_string(settings, FreeRDP_Password, NULL);
}

@interface TeleFukuClientBridge () <TeleFukuClipboardBridgeDelegate> {
    freerdp *_instance;
    std::atomic<BOOL> _running, _connected, _stopRequested;
    std::mutex _inputMutex, _dispMutex;
    os_unfair_lock _pendingInputLock;
    std::vector<TeleFukuPendingInput> _pendingInputs;
    std::atomic<BOOL> _hasDiscreteInput, _hasPendingMouseMove, _isMouseButtonDragging, _hasPendingWheel;
    dispatch_queue_t _sessionQueue;
    std::atomic<uint32_t> _pendingMouseXY;
    std::atomic<uint64_t> _lastMouseMoveSentNs, _lastWheelSentNs, _lastCommitFrameNs, _smoothedFrameIntervalNs;
    int32_t _pendingWheelDeltaX, _pendingWheelDeltaY;
    uint16_t _pendingWheelX, _pendingWheelY;
    BOOL _inSurfaceFrame, _hasUncommittedPaint;
    uint64_t _surfaceFrameStartNs;
    CGRect _pendingDirtyRect;
    pSurfaceFrameMarker _origSurfaceFrameMarker;
    TeleFukuClipboardBridge *_clipboardBridge;
    HANDLE _stopEvent, _inputEvent;
    std::string _passwordBuffer;
}
- (BOOL)handlePreConnect:(freerdp *)instance;
- (BOOL)handlePostConnect:(freerdp *)instance;
- (void)handlePostDisconnect:(freerdp *)instance;
- (BOOL)handleEndPaint:(rdpContext *)context;
- (BOOL)handleSurfaceFrameMarker:(rdpContext *)context marker:(const SURFACE_FRAME_MARKER *)marker;
- (BOOL)handleDesktopResize:(rdpContext *)context;
- (void)handleChannelConnected:(const ChannelConnectedEventArgs *)e;
- (void)handleChannelDisconnected:(const ChannelDisconnectedEventArgs *)e;
- (BOOL)handleAuthenticate:(freerdp *)instance username:(char **)username password:(char **)password domain:(char **)domain;
- (DWORD)handleVerifyCertificateHost:(const char *)host port:(UINT16)port commonName:(const char *)cn
                             subject:(const char *)subj issuer:(const char *)iss fingerprint:(const char *)fp
                      oldFingerprint:(nullable const char *)oldFp isChanged:(BOOL)isChanged;
@end

// MARK: - FreeRDP C Callbacks

static BOOL telefuku_pre_connect(freerdp *i) { auto *c = (TeleFukuContext *)i->context; return (c && c->bridge) ? [c->bridge handlePreConnect:i] : FALSE; }
static BOOL telefuku_post_connect(freerdp *i) { auto *c = (TeleFukuContext *)i->context; return (c && c->bridge) ? [c->bridge handlePostConnect:i] : FALSE; }
static void telefuku_post_disconnect(freerdp *i) { auto *c = (TeleFukuContext *)i->context; if (c && c->bridge) [c->bridge handlePostDisconnect:i]; }
static BOOL telefuku_end_paint(rdpContext *ctx) { auto *c = (TeleFukuContext *)ctx; return (c && c->bridge) ? [c->bridge handleEndPaint:ctx] : TRUE; }
static BOOL telefuku_surface_frame_marker(rdpContext *ctx, const SURFACE_FRAME_MARKER *m) { auto *c = (TeleFukuContext *)ctx; return (c && c->bridge) ? [c->bridge handleSurfaceFrameMarker:ctx marker:m] : TRUE; }
static BOOL telefuku_desktop_resize(rdpContext *ctx) { auto *c = (TeleFukuContext *)ctx; return (c && c->bridge) ? [c->bridge handleDesktopResize:ctx] : TRUE; }
static void telefuku_on_channel_connected(void *ctx, const ChannelConnectedEventArgs *e) { auto *c = (TeleFukuContext *)ctx; if (c && c->bridge) [c->bridge handleChannelConnected:e]; }
static void telefuku_on_channel_disconnected(void *ctx, const ChannelDisconnectedEventArgs *e) { auto *c = (TeleFukuContext *)ctx; if (c && c->bridge) [c->bridge handleChannelDisconnected:e]; }

static DWORD telefuku_verify_certificate_ex(freerdp *i, const char *h, UINT16 p, const char *cn, const char *s, const char *iss, const char *fp, DWORD f) {
    (void)f;
    auto *c = (TeleFukuContext *)i->context;
    return (c && c->bridge) ? [c->bridge handleVerifyCertificateHost:h port:p commonName:cn subject:s issuer:iss fingerprint:fp oldFingerprint:nil isChanged:NO] : 0;
}

static DWORD telefuku_verify_changed_certificate_ex(freerdp *i, const char *h, UINT16 p, const char *cn, const char *s, const char *iss, const char *nfp, const char *os, const char *oi, const char *ofp, DWORD f) {
    (void)os; (void)oi; (void)f;
    auto *c = (TeleFukuContext *)i->context;
    return (c && c->bridge) ? [c->bridge handleVerifyCertificateHost:h port:p commonName:cn subject:s issuer:iss fingerprint:nfp oldFingerprint:ofp isChanged:YES] : 0;
}

static BOOL telefuku_authenticate_ex(freerdp *i, char **u, char **p, char **d, rdp_auth_reason r) {
    (void)r;
    auto *c = (TeleFukuContext *)i->context;
    return (c && c->bridge) ? [c->bridge handleAuthenticate:i username:u password:p domain:d] : FALSE;
}

// MARK: - Hardware Cursor (rdpPointer -> Native macOS NSCursor)

static BOOL telefuku_dispatch_cursor(rdpContext *context, NSCursor *cursor, BOOL hidden) {
    auto *ctx = (TeleFukuContext *)context;
    if (!ctx || !ctx->bridge) return TRUE;
    id<TeleFukuClientBridgeDelegate> delegate = ctx->bridge.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{ [delegate rdpBridgeDidUpdateCursor:cursor hidden:hidden]; });
    return TRUE;
}

static BOOL telefuku_pointer_new(rdpContext *context, rdpPointer *pointer) {
    if (!context || !pointer || !context->gdi) return FALSE;
    auto *macPtr = (TeleFukuPointer *)pointer;
    macPtr->cursorRef = NULL;
    UINT32 w = pointer->width, h = pointer->height;
    if (w == 0 || h == 0 || w > 512 || h > 512) return TRUE;

    std::vector<uint8_t> rgba((size_t)w * (size_t)h * 4, 0);
    if (!freerdp_image_copy_from_pointer_data(rgba.data(), PIXEL_FORMAT_RGBA32, 0, 0, 0, w, h,
                                              pointer->xorMaskData, pointer->lengthXorMask,
                                              pointer->andMaskData, pointer->lengthAndMask,
                                              pointer->xorBpp, &context->gdi->palette)) {
        return TRUE;
    }
    @autoreleasepool {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
            initWithBitmapDataPlanes:NULL pixelsWide:(NSInteger)w pixelsHigh:(NSInteger)h
                       bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
                      colorSpaceName:NSCalibratedRGBColorSpace bitmapFormat:NSBitmapFormatAlphaNonpremultiplied
                         bytesPerRow:(NSInteger)(w * 4) bitsPerPixel:32];
        if (rep && rep.bitmapData) {
            memcpy(rep.bitmapData, rgba.data(), rgba.size());
            NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(w, h)];
            [image addRepresentation:rep];
            macPtr->cursorRef = CFBridgingRetain([[NSCursor alloc] initWithImage:image hotSpot:NSMakePoint(MIN(pointer->xPos, w - 1), MIN(pointer->yPos, h - 1))]);
        }
    }
    return TRUE;
}

static void telefuku_pointer_free(rdpContext *c, rdpPointer *p) {
    (void)c;
    if (!p) return;
    auto *m = (TeleFukuPointer *)p;
    if (m->cursorRef) { CFRelease(m->cursorRef); m->cursorRef = NULL; }
}
static BOOL telefuku_pointer_set(rdpContext *c, rdpPointer *p) {
    if (!p) return TRUE;
    auto *m = (TeleFukuPointer *)p;
    return telefuku_dispatch_cursor(c, m->cursorRef ? (__bridge NSCursor *)m->cursorRef : [NSCursor arrowCursor], NO);
}
static BOOL telefuku_pointer_set_null(rdpContext *c) { return telefuku_dispatch_cursor(c, nil, YES); }
static BOOL telefuku_pointer_set_default(rdpContext *c) { return telefuku_dispatch_cursor(c, [NSCursor arrowCursor], NO); }
static BOOL telefuku_pointer_set_position(rdpContext *c, UINT32 x, UINT32 y) { (void)c; (void)x; (void)y; return TRUE; }

// MARK: - Implementation

@implementation TeleFukuClientBridge

+ (void)initialize {
    if (self == [TeleFukuClientBridge class]) winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT);
}

- (instancetype)initWithDelegate:(nullable id<TeleFukuClientBridgeDelegate>)delegate {
    if ((self = [super init])) {
        _delegate = delegate;
        _pendingInputLock = OS_UNFAIR_LOCK_INIT;
        _stopEvent = CreateEventA(NULL, TRUE, FALSE, NULL);
        _inputEvent = CreateEventA(NULL, FALSE, FALSE, NULL);
        _clipboardBridge = [[TeleFukuClipboardBridge alloc] init];
        _clipboardBridge.delegate = self;
        _sessionQueue = dispatch_queue_create("com.telefuku.freerdp.session",
                                              dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _smoothedFrameIntervalNs = kDragMoveMinIntervalNs;
        _pendingDirtyRect = CGRectNull;
    }
    return self;
}

- (void)dealloc {
    [self disconnect];
    secure_zero_string(_passwordBuffer);
    if (_stopEvent) { CloseHandle(_stopEvent); _stopEvent = NULL; }
    if (_inputEvent) { CloseHandle(_inputEvent); _inputEvent = NULL; }
}

- (BOOL)isConnected { return _connected.load(); }
+ (NSString *)freeRDPVersionString { return [NSString stringWithUTF8String:freerdp_get_version_string()]; }

+ (BOOL)verifyBuiltInMD4SelfTest {
    winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT);
    const BYTE input[3] = {'a', 'b', 'c'};
    BYTE digest[16] = {};
    static const BYTE expected[16] = {0xa4, 0x48, 0x01, 0x7a, 0xaf, 0x21, 0xd8, 0x52, 0x5f, 0xc1, 0x0a, 0xe8, 0x7a, 0xa6, 0x72, 0x9d};
    return winpr_Digest(WINPR_MD_MD4, input, sizeof(input), digest, sizeof(digest)) && memcmp(digest, expected, sizeof(expected)) == 0;
}

- (void)connectWithConfig:(TeleFukuConnectionConfig *)config {
    if (_running.exchange(YES)) return;
    _stopRequested = NO;
    if (_stopEvent) ResetEvent(_stopEvent);
    if (config.password.length > 0 && config.password.UTF8String) _passwordBuffer.assign(config.password.UTF8String);
    else secure_zero_string(_passwordBuffer);
    dispatch_async(_sessionQueue, ^{ [self runSessionLoopWithConfig:config]; });
}

- (void)disconnect {
    _stopRequested = YES;
    if (_stopEvent) SetEvent(_stopEvent);
    std::lock_guard<std::mutex> lock(_inputMutex);
    if (_instance && _instance->context) freerdp_abort_connect_context(_instance->context);
}

// MARK: - Session Worker Loop

- (void)runSessionLoopWithConfig:(TeleFukuConnectionConfig *)config {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ freerdp_register_addin_provider(freerdp_channels_load_static_addin_entry, 0); });

    freerdp *instance = freerdp_new();
    if (!instance) { _running = NO; [self notifyDisconnectWithCode:0 message:@"無法初始化 libfreerdp 執行個體。"]; return; }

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
    ctx->disp = NULL; ctx->gfx = NULL; ctx->cliprdr = NULL;
    { std::lock_guard<std::mutex> lock(_inputMutex); _instance = instance; }

    [self applyConfig:config toSettings:instance->context->settings];

    uint32_t lastErrorCode = 0;
    NSString *lastErrorMessage = nil;

    if (!freerdp_connect(instance)) {
        lastErrorCode = freerdp_get_last_error(instance->context);
        lastErrorMessage = [self friendlyMessageForErrorCode:lastErrorCode fallbackCString:freerdp_get_last_error_string(lastErrorCode)];
    } else {
        _connected = YES;
        int actualW = instance->context->gdi ? instance->context->gdi->width : (int)config.width;
        int actualH = instance->context->gdi ? instance->context->gdi->height : (int)config.height;
        int actualBpp = (int)config.colorDepth;
        id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
        NSString *initialPipeline = [self detectPipelineNameForInstance:instance gfxConnected:(ctx->gfx != NULL)];
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate rdpBridgeDidConnect:self width:actualW height:actualH colorDepth:actualBpp];
            [delegate rdpBridgeDidUpdatePipelineName:initialPipeline];
        });

        HANDLE handles[MAXIMUM_WAIT_OBJECTS];
        while (!_stopRequested.load() && !freerdp_shall_disconnect_context(instance->context)) {
            [self drainPendingInputsOnSessionThread:instance];

            DWORD count = 0;
            if (_stopEvent) handles[count++] = _stopEvent;
            if (_inputEvent) handles[count++] = _inputEvent;
            DWORD rdpStartIdx = count;
            DWORD rdpCount = freerdp_get_event_handles(instance->context, &handles[count], MAXIMUM_WAIT_OBJECTS - count);
            if (rdpCount == 0) break;
            count += rdpCount;

            DWORD waitTimeoutMs = 50;
            uint64_t now = telefuku_now_ns();
            auto tightenTimeout = [&](uint64_t last, uint64_t interval, uint64_t maxCap) {
                uint64_t elapsed = (now > last) ? (now - last) : 0;
                if (elapsed >= interval) waitTimeoutMs = 0;
                else waitTimeoutMs = MIN(waitTimeoutMs, (DWORD)MAX(1ULL, MIN(maxCap, (interval - elapsed + 999999ULL) / 1000000ULL)));
            };
            if (_hasPendingMouseMove.load(std::memory_order_relaxed)) tightenTimeout(_lastMouseMoveSentNs.load(std::memory_order_relaxed), [self currentMouseMoveIntervalNs], 45ULL);
            if (waitTimeoutMs > 0 && _hasPendingWheel.load(std::memory_order_relaxed)) tightenTimeout(_lastWheelSentNs.load(std::memory_order_relaxed), kWheelCoalesceIntervalNs, 20ULL);

            if (WaitForMultipleObjects(count, handles, FALSE, waitTimeoutMs) == WAIT_FAILED || _stopRequested.load()) break;

            [self drainPendingInputsOnSessionThread:instance];

            uint64_t burstStartNs = telefuku_now_ns();
            BOOL connectionBroken = NO;
            for (int rounds = 0; rounds < 24; rounds++) {
                if (!freerdp_check_event_handles(instance->context)) { connectionBroken = YES; break; }
                if (_hasDiscreteInput.load(std::memory_order_acquire)) [self drainPendingInputsOnSessionThread:instance];
                if (_stopRequested.load() || !_hasUncommittedPaint || (telefuku_now_ns() - burstStartNs) >= kTileBurstDrainMaxNs) break;
                DWORD rdpInner = freerdp_get_event_handles(instance->context, &handles[rdpStartIdx], MAXIMUM_WAIT_OBJECTS - rdpStartIdx);
                if (rdpInner == 0) break;
                DWORD poll = WaitForMultipleObjects(rdpInner, &handles[rdpStartIdx], FALSE, 0);
                if (poll == WAIT_TIMEOUT || poll == WAIT_FAILED) break;
            }
            if (connectionBroken) break;

            if (_hasUncommittedPaint) {
                BOOL timedOut = _inSurfaceFrame && ((telefuku_now_ns() - _surfaceFrameStartNs) >= kMaxFrameHoldNs);
                if (!_inSurfaceFrame || timedOut) {
                    if (timedOut) _inSurfaceFrame = NO;
                    [self flushPendingPaintOnSessionThread:instance->context];
                }
            }
        }

        lastErrorCode = freerdp_get_last_error(instance->context);
        if (!_stopRequested.load() && lastErrorCode != FREERDP_ERROR_SUCCESS) {
            lastErrorMessage = [self friendlyMessageForErrorCode:lastErrorCode fallbackCString:freerdp_get_last_error_string(lastErrorCode)];
        }
        freerdp_disconnect(instance);
    }

    _connected = NO;
    os_unfair_lock_lock(&_pendingInputLock);
    _pendingInputs.clear();
    _hasDiscreteInput.store(NO, std::memory_order_release);
    _hasPendingMouseMove.store(NO, std::memory_order_relaxed);
    _isMouseButtonDragging.store(NO, std::memory_order_relaxed);
    _pendingWheelDeltaX = _pendingWheelDeltaY = 0;
    _hasPendingWheel.store(NO, std::memory_order_release);
    os_unfair_lock_unlock(&_pendingInputLock);

    secure_wipe_freerdp_secrets(instance->context->settings);
    secure_zero_string(_passwordBuffer);
    { std::lock_guard<std::mutex> lock(_inputMutex); _instance = NULL; }

    freerdp_context_free(instance);
    freerdp_free(instance);
    _running = NO;
    [self notifyDisconnectWithCode:lastErrorCode message:lastErrorMessage];
}

// MARK: - FreeRDP Settings Configuration

- (void)applyConfig:(TeleFukuConnectionConfig *)config toSettings:(rdpSettings *)s {
    if (!s) return;
    if (NSURL *appSupport = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject) {
        NSURL *dir = [[appSupport URLByAppendingPathComponent:@"TeleFuku" isDirectory:YES] URLByAppendingPathComponent:@"freerdp" isDirectory:YES];
        [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
        if (const char *p = dir.path.UTF8String) {
            freerdp_settings_set_string(s, FreeRDP_HomePath, p);
            freerdp_settings_set_string(s, FreeRDP_ConfigPath, p);
        }
    }

    freerdp_settings_set_uint32(s, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH);
    freerdp_settings_set_uint32(s, FreeRDP_OsMinorType, OSMINORTYPE_MACINTOSH);
    freerdp_settings_set_uint32(s, FreeRDP_TcpConnectTimeout, 15000);
    freerdp_settings_set_bool(s, FreeRDP_SoftwareGdi, TRUE);
    freerdp_settings_set_string(s, FreeRDP_ServerHostname, config.hostname.UTF8String);
    freerdp_settings_set_uint32(s, FreeRDP_ServerPort, config.port);
    if (config.username.length > 0) freerdp_settings_set_string(s, FreeRDP_Username, config.username.UTF8String);
    if (config.domain.length > 0) freerdp_settings_set_string(s, FreeRDP_Domain, config.domain.UTF8String);
    if (!_passwordBuffer.empty()) freerdp_settings_set_string(s, FreeRDP_Password, _passwordBuffer.c_str());

    freerdp_settings_set_bool(s, FreeRDP_NlaSecurity, config.enableNLA);
    freerdp_settings_set_bool(s, FreeRDP_ExtSecurity, config.enableNLA);
    freerdp_settings_set_bool(s, FreeRDP_TlsSecurity, TRUE);
    freerdp_settings_set_bool(s, FreeRDP_RdpSecurity, TRUE);
    freerdp_settings_set_bool(s, FreeRDP_IgnoreCertificate, !config.verifyCertificate);

    freerdp_settings_set_uint32(s, FreeRDP_DesktopWidth, MAX(640u, config.width - (config.width % 2)));
    freerdp_settings_set_uint32(s, FreeRDP_DesktopHeight, MAX(480u, config.height));
    freerdp_settings_set_uint32(s, FreeRDP_ColorDepth, config.colorDepth);
    if (config.retinaOptimization && config.desktopScaleFactor > 100 && config.desktopScaleFactor <= 200) {
        freerdp_settings_set_uint32(s, FreeRDP_DesktopScaleFactor, config.desktopScaleFactor);
        freerdp_settings_set_uint32(s, FreeRDP_DeviceScaleFactor, config.desktopScaleFactor >= 180 ? 180 : 140);
    }
    freerdp_settings_set_bool(s, FreeRDP_SupportDisplayControl, config.dynamicResolution);
    freerdp_settings_set_bool(s, FreeRDP_DynamicResolutionUpdate, config.dynamicResolution);

    if (config.useAllMonitors && config.monitors.count > 1) {
        freerdp_settings_set_bool(s, FreeRDP_UseMultimon, TRUE);
        std::vector<rdpMonitor> monitors;
        monitors.reserve(config.monitors.count);
        for (TeleFukuMonitorConfig *m in config.monitors) {
            rdpMonitor mon = {};
            mon.x = m.x; mon.y = m.y; mon.width = (INT32)m.width; mon.height = (INT32)m.height;
            mon.is_primary = m.isPrimary ? 1 : 0;
            mon.attributes.desktopScaleFactor = m.scaleFactor;
            mon.attributes.deviceScaleFactor = m.scaleFactor >= 180 ? 180 : (m.scaleFactor >= 140 ? 140 : 100);
            monitors.push_back(mon);
        }
        freerdp_settings_set_monitor_def_array_sorted(s, monitors.data(), monitors.size());
    }

    freerdp_settings_set_bool(s, FreeRDP_AudioPlayback, config.audioOutputMode == TeleFukuAudioOutputModeLocal);
    freerdp_settings_set_bool(s, FreeRDP_RemoteConsoleAudio, config.audioOutputMode == TeleFukuAudioOutputModeRemote);
    freerdp_settings_set_bool(s, FreeRDP_AudioCapture, config.enableMicrophone);

    freerdp_settings_set_bool(s, FreeRDP_RedirectClipboard, config.enableClipboard);
    if (config.enableClipboard) freerdp_settings_set_uint32(s, FreeRDP_ClipboardFeatureMask, CLIPRDR_FLAG_DEFAULT_MASK);
    if (config.sharedFolders.count > 0) {
        freerdp_settings_set_bool(s, FreeRDP_DeviceRedirection, TRUE);
        for (TeleFukuSharedFolderConfig *folder in config.sharedFolders) {
            if (folder.alias.length == 0 || folder.path.length == 0) continue;
            const char *params[3] = {"drive", folder.alias.UTF8String, folder.path.UTF8String};
            freerdp_client_add_device_channel(s, 3, params);
        }
    }

    static const UINT32 kPresetMap[] = {
        CONNECTION_TYPE_AUTODETECT, CONNECTION_TYPE_LAN, CONNECTION_TYPE_BROADBAND_HIGH,
        CONNECTION_TYPE_WAN, CONNECTION_TYPE_BROADBAND_LOW
    };
    UINT32 connType = config.autoDetect ? CONNECTION_TYPE_AUTODETECT : kPresetMap[MIN((NSInteger)4, MAX((NSInteger)0, config.connectionPreset))];
    freerdp_set_connection_type(s, connType);

    freerdp_settings_set_bool(s, FreeRDP_FastPathOutput, TRUE);
    freerdp_settings_set_bool(s, FreeRDP_FastPathInput, TRUE);
    freerdp_settings_set_bool(s, FreeRDP_FrameMarkerCommandEnabled, TRUE);
    freerdp_settings_set_bool(s, FreeRDP_SurfaceFrameMarkerEnabled, TRUE);
    freerdp_settings_set_bool(s, FreeRDP_SupportHeartbeatPdu, TRUE);
    freerdp_settings_set_bool(s, FreeRDP_CompressionEnabled, TRUE);
    freerdp_settings_set_uint32(s, FreeRDP_LargePointerFlag, LARGE_POINTER_FLAG_96x96 | LARGE_POINTER_FLAG_384x384);
    freerdp_settings_set_bool(s, FreeRDP_TcpKeepAlive, TRUE);
    freerdp_settings_set_bool(s, FreeRDP_NetworkAutoDetect, config.autoDetect);
    freerdp_settings_set_bool(s, FreeRDP_SupportDynamicChannels, TRUE);

    BOOL is32 = (config.colorDepth == 32);
    BOOL useHW = is32 && config.enableHardwareDecoding;
    TeleFukuGraphicsCodecMode codecMode = (config.preferAVC444 && config.graphicsCodecMode == TeleFukuGraphicsCodecModeAVC420)
        ? TeleFukuGraphicsCodecModeAVC444 : config.graphicsCodecMode;
    BOOL useAVC444 = useHW && (codecMode == TeleFukuGraphicsCodecModeAVC444);
    BOOL useProg = is32 && (!useHW || codecMode == TeleFukuGraphicsCodecModeProgressive);

    freerdp_settings_set_bool(s, FreeRDP_SupportGraphicsPipeline, is32);
    freerdp_settings_set_bool(s, FreeRDP_GfxH264, useHW);
    freerdp_settings_set_bool(s, FreeRDP_GfxAVC444, useAVC444);
    freerdp_settings_set_bool(s, FreeRDP_GfxAVC444v2, useAVC444);
    freerdp_settings_set_bool(s, FreeRDP_GfxProgressive, useProg);
    freerdp_settings_set_bool(s, FreeRDP_GfxProgressiveV2, useProg);
    freerdp_settings_set_bool(s, FreeRDP_GfxPlanar, useProg);
    freerdp_settings_set_bool(s, FreeRDP_GfxSendQoeAck, is32);
    freerdp_settings_set_bool(s, FreeRDP_RemoteFxCodec, useProg);
    freerdp_settings_set_bool(s, FreeRDP_RemoteFxImageCodec, useHW && useProg);
    freerdp_settings_set_bool(s, FreeRDP_NSCodec, TRUE);

    freerdp_settings_set_bool(s, FreeRDP_DisableWallpaper, !config.showWallpaper);
    freerdp_settings_set_bool(s, FreeRDP_AllowFontSmoothing, config.fontSmoothing);
    freerdp_settings_set_bool(s, FreeRDP_DisableFullWindowDrag, !config.fullWindowDrag);
    freerdp_settings_set_bool(s, FreeRDP_DisableMenuAnims, !config.menuAnimations);
    freerdp_settings_set_bool(s, FreeRDP_AllowDesktopComposition, config.menuAnimations);
    freerdp_settings_set_bool(s, FreeRDP_DisableThemes, FALSE);

    UINT32 perfFlags = (!config.showWallpaper ? PERF_DISABLE_WALLPAPER : 0)
        | (config.fontSmoothing ? PERF_ENABLE_FONT_SMOOTHING : 0)
        | (!config.fullWindowDrag ? PERF_DISABLE_FULLWINDOWDRAG : 0)
        | (config.menuAnimations ? PERF_ENABLE_DESKTOP_COMPOSITION : PERF_DISABLE_MENUANIMATIONS);
    freerdp_settings_set_uint32(s, FreeRDP_PerformanceFlags, perfFlags);
    freerdp_settings_set_bool(s, FreeRDP_BitmapCachePersistEnabled, config.persistentBitmapCache);
}

// MARK: - FreeRDP Lifecycle Callbacks

- (BOOL)handlePreConnect:(freerdp *)instance {
    rdpSettings *settings = instance->context->settings;
    if (!settings) return FALSE;
    PubSub_SubscribeChannelConnected(instance->context->pubSub, telefuku_on_channel_connected);
    PubSub_SubscribeChannelDisconnected(instance->context->pubSub, telefuku_on_channel_disconnected);
    return freerdp_client_load_addins(instance->context->channels, settings);
}

- (BOOL)handlePostConnect:(freerdp *)instance {
    if (!gdi_init(instance, PIXEL_FORMAT_BGRA32)) return FALSE;
    if (instance->context->graphics) {
        rdpPointer ptr = {};
        ptr.size = sizeof(TeleFukuPointer);
        ptr.New = telefuku_pointer_new; ptr.Free = telefuku_pointer_free;
        ptr.Set = telefuku_pointer_set; ptr.SetNull = telefuku_pointer_set_null;
        ptr.SetDefault = telefuku_pointer_set_default; ptr.SetPosition = telefuku_pointer_set_position;
        graphics_register_pointer(instance->context->graphics, &ptr);
    }
    if (instance->context->update) {
        instance->context->update->EndPaint = telefuku_end_paint;
        instance->context->update->DesktopResize = telefuku_desktop_resize;
        _origSurfaceFrameMarker = instance->context->update->SurfaceFrameMarker;
        instance->context->update->SurfaceFrameMarker = telefuku_surface_frame_marker;
    }
    _inSurfaceFrame = _hasUncommittedPaint = NO;
    _pendingDirtyRect = CGRectNull;
    return TRUE;
}

- (void)handlePostDisconnect:(freerdp *)instance {
    [_clipboardBridge detach];
    if (!instance || !instance->context) return;
    PubSub_UnsubscribeChannelConnected(instance->context->pubSub, telefuku_on_channel_connected);
    PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub, telefuku_on_channel_disconnected);
    auto *ctx = (TeleFukuContext *)instance->context;
    if (ctx->gfx && instance->context->gdi) { gdi_graphics_pipeline_uninit(instance->context->gdi, ctx->gfx); ctx->gfx = NULL; }
    gdi_free(instance);
}

- (BOOL)handleEndPaint:(rdpContext *)context {
    if (!context || !context->gdi || !context->gdi->primary_buffer || context->gdi->suppressOutput) return TRUE;
    rdpGdi *gdi = context->gdi;
    CGRect dirtyRect = CGRectNull;
    HGDI_WND hwnd = (gdi->primary && gdi->primary->hdc) ? gdi->primary->hdc->hwnd : NULL;
    if (hwnd && hwnd->invalid) {
        if (hwnd->invalid->null && hwnd->ninvalid == 0) return TRUE;
        for (INT32 i = 0; hwnd->cinvalid && i < hwnd->ninvalid; i++) {
            const GDI_RGN &r = hwnd->cinvalid[i];
            if (!r.null && r.w > 0 && r.h > 0) {
                CGRect rect = CGRectMake(r.x, r.y, r.w, r.h);
                dirtyRect = CGRectIsNull(dirtyRect) ? rect : CGRectUnion(dirtyRect, rect);
            }
        }
        if (CGRectIsNull(dirtyRect) && !hwnd->invalid->null && hwnd->invalid->w > 0 && hwnd->invalid->h > 0) {
            dirtyRect = CGRectMake(hwnd->invalid->x, hwnd->invalid->y, hwnd->invalid->w, hwnd->invalid->h);
        }
        hwnd->invalid->null = TRUE;
        hwnd->ninvalid = 0;
    }
    if (CGRectIsNull(dirtyRect)) dirtyRect = CGRectMake(0, 0, gdi->width, gdi->height);
    _pendingDirtyRect = CGRectIsNull(_pendingDirtyRect) ? dirtyRect : CGRectUnion(_pendingDirtyRect, dirtyRect);
    _hasUncommittedPaint = YES;
    return TRUE;
}

- (void)flushPendingPaintOnSessionThread:(rdpContext *)context {
    if (!_hasUncommittedPaint) return;
    _hasUncommittedPaint = NO;
    CGRect dirtyRect = _pendingDirtyRect;
    _pendingDirtyRect = CGRectNull;
    if (!context || !context->gdi || !context->gdi->primary_buffer || context->gdi->suppressOutput) return;
    rdpGdi *gdi = context->gdi;
    if (gdi->width <= 0 || gdi->height <= 0) return;
    if (CGRectIsNull(dirtyRect)) dirtyRect = CGRectMake(0, 0, gdi->width, gdi->height);

    [self recordCommittedFrameCadence];
    if (id<TeleFukuClientBridgeDelegate> delegate = self.delegate) {
        [delegate rdpBridgeDidUpdateFramebuffer:gdi->primary_buffer width:(int)gdi->width height:(int)gdi->height
                                    bytesPerRow:(int)gdi->stride dirtyRect:dirtyRect commit:YES];
    }
}

- (BOOL)handleSurfaceFrameMarker:(rdpContext *)context marker:(const SURFACE_FRAME_MARKER *)marker {
    if (marker) {
        if (marker->frameAction == SURFACECMD_FRAMEACTION_BEGIN) {
            _inSurfaceFrame = YES;
            _surfaceFrameStartNs = telefuku_now_ns();
        } else if (marker->frameAction == SURFACECMD_FRAMEACTION_END) {
            _inSurfaceFrame = NO;
            if (_hasUncommittedPaint) [self flushPendingPaintOnSessionThread:context];
        }
    }
    return _origSurfaceFrameMarker ? _origSurfaceFrameMarker(context, marker) : TRUE;
}

- (NSString *)detectPipelineNameForInstance:(freerdp *)instance gfxConnected:(BOOL)gfxConnected {
    rdpSettings *s = (instance && instance->context) ? instance->context->settings : NULL;
    if (!s) return @"GDI Bitmap";
    if (gfxConnected) {
        if (freerdp_settings_get_bool(s, FreeRDP_GfxAVC444)) return @"RDPGFX · AVC444";
        if (freerdp_settings_get_bool(s, FreeRDP_GfxH264)) return @"RDPGFX · H.264 4:2:0";
        return @"RDPGFX · Progressive";
    }
    return freerdp_settings_get_bool(s, FreeRDP_RemoteFxCodec) ? @"RemoteFX" : @"GDI Bitmap";
}

- (BOOL)handleDesktopResize:(rdpContext *)context {
    if (!context || !context->gdi || !context->settings) return FALSE;
    UINT32 w = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
    UINT32 h = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
    if (!gdi_resize(context->gdi, w, h)) return FALSE;
    _pendingDirtyRect = CGRectNull;
    _hasUncommittedPaint = NO;
    id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{ [delegate rdpBridgeDidResizeDesktopToWidth:(int)w height:(int)h]; });
    return TRUE;
}

- (void)handleChannelConnected:(const ChannelConnectedEventArgs *)e {
    if (!e || !e->name || !_instance || !_instance->context) return;
    auto *ctx = (TeleFukuContext *)_instance->context;
    if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0) {
        ctx->gfx = (RdpgfxClientContext *)e->pInterface;
        if (_instance->context->gdi && ctx->gfx) gdi_graphics_pipeline_init(_instance->context->gdi, ctx->gfx);
        NSString *pipeline = [self detectPipelineNameForInstance:_instance gfxConnected:YES];
        id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
        dispatch_async(dispatch_get_main_queue(), ^{ [delegate rdpBridgeDidUpdatePipelineName:pipeline]; });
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
        if (_instance->context->gdi && ctx->gfx) gdi_graphics_pipeline_uninit(_instance->context->gdi, ctx->gfx);
        ctx->gfx = NULL;
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        std::lock_guard<std::mutex> lock(_dispMutex);
        ctx->disp = NULL;
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        [_clipboardBridge detach];
        ctx->cliprdr = NULL;
    }
}

- (BOOL)handleAuthenticate:(freerdp *)instance username:(char **)username password:(char **)password domain:(char **)domain {
    id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
    if (!delegate) return FALSE;
    const char *hostCStr = freerdp_settings_get_string(instance->context->settings, FreeRDP_ServerHostname);
    NSString *host = hostCStr ? [NSString stringWithUTF8String:hostCStr] : @"";
    NSString *initialUser = (username && *username) ? [NSString stringWithUTF8String:*username] : @"";

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL didAccept = NO;
    __block NSString *enteredUser = nil, *enteredPass = nil, *enteredDomain = nil;
    [delegate rdpBridgeRequestCredentialsForHost:host initialUsername:initialUser
                                      completion:^(BOOL ok, NSString *u, NSString *p, NSString *d) {
        didAccept = ok; enteredUser = u; enteredPass = p; enteredDomain = d;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 120LL * NSEC_PER_SEC));
    if (!didAccept) return FALSE;

    if (username && enteredUser.length > 0) { free(*username); *username = strdup(enteredUser.UTF8String); }
    if (domain && enteredDomain.length > 0) { free(*domain); *domain = strdup(enteredDomain.UTF8String); }
    if (password && enteredPass) {
        if (*password) { memset_s(*password, strlen(*password), 0, strlen(*password)); free(*password); }
        *password = strdup(enteredPass.UTF8String);
    }
    return TRUE;
}

- (DWORD)handleVerifyCertificateHost:(const char *)host port:(UINT16)port commonName:(const char *)cn
                             subject:(const char *)subj issuer:(const char *)iss fingerprint:(const char *)fp
                      oldFingerprint:(nullable const char *)oldFp isChanged:(BOOL)isChanged {
    id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
    if (!delegate) return 0;
    TeleFukuCertificatePrompt *prompt = [[TeleFukuCertificatePrompt alloc] init];
    prompt.host = host ? [NSString stringWithUTF8String:host] : @"";
    prompt.port = port;
    prompt.commonName = cn ? [NSString stringWithUTF8String:cn] : @"";
    prompt.subject = subj ? [NSString stringWithUTF8String:subj] : @"";
    prompt.issuer = iss ? [NSString stringWithUTF8String:iss] : @"";
    prompt.fingerprint = fp ? [NSString stringWithUTF8String:fp] : @"";
    prompt.oldFingerprint = oldFp ? [NSString stringWithUTF8String:oldFp] : nil;
    prompt.isChanged = isChanged;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block TeleFukuCertificateDecision decision = TeleFukuCertificateDecisionReject;
    [delegate rdpBridgeVerifyCertificate:prompt completion:^(TeleFukuCertificateDecision d) {
        decision = d; dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 120LL * NSEC_PER_SEC));
    return (DWORD)decision;
}

// MARK: - Single-Thread Adaptive Input Forwarding

- (uint64_t)currentMouseMoveIntervalNs {
    return _isMouseButtonDragging.load(std::memory_order_relaxed)
        ? MAX(kDragMoveMinIntervalNs, MIN(kDragMoveMaxIntervalNs, _smoothedFrameIntervalNs.load(std::memory_order_relaxed)))
        : kMouseMoveMinIntervalNs;
}

- (void)recordCommittedFrameCadence {
    uint64_t now = telefuku_now_ns(), prev = _lastCommitFrameNs.exchange(now, std::memory_order_relaxed);
    if (prev > 0 && now > prev) {
        uint64_t delta = now - prev;
        if (delta >= 5ULL * 1000000ULL && delta <= 150ULL * 1000000ULL) {
            uint64_t clamped = MAX(kDragMoveMinIntervalNs, MIN(kDragMoveMaxIntervalNs, delta));
            uint64_t oldAvg = _smoothedFrameIntervalNs.load(std::memory_order_relaxed);
            _smoothedFrameIntervalNs.store((oldAvg * 3 + clamped) / 4, std::memory_order_relaxed);
        }
    }
}

- (void)drainPendingInputsOnSessionThread:(freerdp *)instance {
    if (!instance || !instance->context || !instance->context->input) return;

    std::vector<TeleFukuPendingInput> batch;
    os_unfair_lock_lock(&_pendingInputLock);
    if (!_pendingInputs.empty()) batch.swap(_pendingInputs);
    _hasDiscreteInput.store(NO, std::memory_order_release);
    os_unfair_lock_unlock(&_pendingInputLock);

    uint64_t now = telefuku_now_ns();
    if (_hasPendingMouseMove.load(std::memory_order_relaxed)) {
        uint64_t last = _lastMouseMoveSentNs.load(std::memory_order_relaxed);
        if ((!batch.empty() || last == 0 || (now - last) >= [self currentMouseMoveIntervalNs]) && _hasPendingMouseMove.exchange(NO)) {
            uint32_t xy = _pendingMouseXY.load(std::memory_order_acquire);
            freerdp_input_send_mouse_event(instance->context->input, PTR_FLAGS_MOVE, (uint16_t)(xy >> 16), (uint16_t)(xy & 0xFFFF));
            _lastMouseMoveSentNs.store(now, std::memory_order_relaxed);
        }
    }

    if (_hasPendingWheel.load(std::memory_order_relaxed)) {
        uint64_t lastWheel = _lastWheelSentNs.load(std::memory_order_relaxed);
        if (!batch.empty() || lastWheel == 0 || (now - lastWheel) >= kWheelCoalesceIntervalNs) {
            int32_t accX = 0, accY = 0; uint16_t wx = 0, wy = 0; BOOL hadWheel = NO;
            os_unfair_lock_lock(&_pendingInputLock);
            if (_hasPendingWheel.load(std::memory_order_relaxed)) {
                accX = _pendingWheelDeltaX; accY = _pendingWheelDeltaY; wx = _pendingWheelX; wy = _pendingWheelY;
                _pendingWheelDeltaX = _pendingWheelDeltaY = 0;
                _hasPendingWheel.store(NO, std::memory_order_release);
                hadWheel = YES;
            }
            os_unfair_lock_unlock(&_pendingInputLock);
            if (hadWheel) {
                auto sendWheel = [&](UINT16 axis, int32_t acc) {
                    while (acc != 0) {
                        int16_t step = (int16_t)MAX(-255, MIN(255, acc));
                        acc -= step;
                        UINT16 flags = axis | (step < 0 ? PTR_FLAGS_WHEEL_NEGATIVE : 0) | ((UINT16)(step & WheelRotationMask));
                        freerdp_input_send_mouse_event(instance->context->input, flags, wx, wy);
                    }
                };
                sendWheel(PTR_FLAGS_WHEEL, accY);
                sendWheel(PTR_FLAGS_HWHEEL, accX);
                _lastWheelSentNs.store(now, std::memory_order_relaxed);
            }
        }
    }

    auto *ctx = (TeleFukuContext *)instance->context;
    for (const auto &ev : batch) {
        switch (ev.kind) {
            case TeleFukuInputKind::Keyboard:
                freerdp_input_send_keyboard_event(instance->context->input, (ev.d ? KBD_FLAGS_DOWN : KBD_FLAGS_RELEASE) | (ev.c ? KBD_FLAGS_EXTENDED : 0), (UINT8)(ev.a & 0xFF));
                break;
            case TeleFukuInputKind::MouseButton:
                freerdp_input_send_mouse_event(instance->context->input, ev.a | (ev.c ? PTR_FLAGS_DOWN : 0), ev.b, (uint16_t)ev.d);
                break;
            case TeleFukuInputKind::DynamicResize: {
                std::lock_guard<std::mutex> lock(_dispMutex);
                if (ctx->disp && ctx->disp->SendMonitorLayout) {
                    uint32_t w = MIN(8192u, MAX(200u, ev.u1)); w -= (w % 2);
                    uint32_t h = MIN(8192u, MAX(200u, ev.u2));
                    DISPLAY_CONTROL_MONITOR_LAYOUT layout = {
                        DISPLAY_CONTROL_MONITOR_PRIMARY, 0, 0, w, h, w, h, ORIENTATION_LANDSCAPE,
                        MIN(200u, MAX(100u, ev.u3)), (ev.u3 >= 180 ? 180u : (ev.u3 >= 140 ? 140u : 100u))
                    };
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
    if (_inputEvent) SetEvent(_inputEvent);
}

- (void)sendKeyboardScancode:(uint16_t)sc extended:(BOOL)ext keyDown:(BOOL)down {
    if (_connected.load()) [self enqueueInput:TeleFukuPendingInput{TeleFukuInputKind::Keyboard, sc, 0, (int16_t)ext, (int16_t)down, 0, 0, 0}];
}

- (void)sendMouseMoveX:(uint16_t)x y:(uint16_t)y {
    if (!_connected.load()) return;
    _pendingMouseXY.store(((uint32_t)x << 16) | (uint32_t)y, std::memory_order_release);
    _hasPendingMouseMove.store(YES, std::memory_order_release);
    uint64_t last = _lastMouseMoveSentNs.load(std::memory_order_relaxed);
    if ((last == 0 || (telefuku_now_ns() - last) >= [self currentMouseMoveIntervalNs]) && _inputEvent) SetEvent(_inputEvent);
}

- (void)sendMouseButtonFlags:(uint16_t)flags isDown:(BOOL)down x:(uint16_t)x y:(uint16_t)y {
    if (!_connected.load()) return;
    if (flags == PTR_FLAGS_BUTTON1) _isMouseButtonDragging.store(down, std::memory_order_relaxed);
    _hasPendingMouseMove.store(NO);
    [self enqueueInput:TeleFukuPendingInput{TeleFukuInputKind::MouseButton, flags, x, (int16_t)down, (int16_t)y, 0, 0, 0}];
}

- (void)sendMouseWheelDeltaX:(int16_t)dx deltaY:(int16_t)dy x:(uint16_t)x y:(uint16_t)y {
    if (!_connected.load() || (dx == 0 && dy == 0)) return;
    uint64_t now = telefuku_now_ns();
    os_unfair_lock_lock(&_pendingInputLock);
    _pendingWheelDeltaX = MAX(-2040, MIN(2040, _pendingWheelDeltaX + (int32_t)dx));
    _pendingWheelDeltaY = MAX(-2040, MIN(2040, _pendingWheelDeltaY + (int32_t)dy));
    _pendingWheelX = x; _pendingWheelY = y;
    _hasPendingWheel.store(YES, std::memory_order_release);
    uint64_t lastWheel = _lastWheelSentNs.load(std::memory_order_relaxed);
    BOOL shouldWake = (lastWheel == 0 || (now - lastWheel) >= kWheelCoalesceIntervalNs);
    os_unfair_lock_unlock(&_pendingInputLock);
    if (shouldWake && _inputEvent) SetEvent(_inputEvent);
}

- (void)requestDynamicResizeWidth:(uint32_t)w height:(uint32_t)h scaleFactor:(uint32_t)scale {
    if (_connected.load()) [self enqueueInput:TeleFukuPendingInput{TeleFukuInputKind::DynamicResize, 0, 0, 0, 0, w, h, scale}];
}

- (BOOL)stageOutgoingFileURLs:(NSArray<NSURL *> *)urls error:(NSString * _Nullable * _Nullable)errorOut {
    if (!_connected.load()) { if (errorOut) *errorOut = @"目前尚未連線至遠端主機。"; return NO; }
    if (urls.count == 0) { if (errorOut) *errorOut = @"未選取任何檔案。"; return NO; }
    return [_clipboardBridge stageOutgoingFileURLs:urls error:errorOut];
}

// MARK: - TeleFukuClipboardBridgeDelegate & Error Formatting

- (void)clipboardBridgeDidUpdateFileTransfer:(TeleFukuFileTransferState *)s { [self.delegate rdpBridgeDidUpdateFileTransfer:s]; }
- (void)clipboardBridgeDidReceiveRemoteFiles:(NSArray<NSURL *> *)urls { [self.delegate rdpBridgeDidReceiveRemoteFiles:urls]; }
- (void)clipboardBridgeDidAcknowledgeOutgoingFileList:(BOOL)ok errorMessage:(nullable NSString *)err { [self.delegate rdpBridgeDidAcknowledgeOutgoingFileList:ok errorMessage:err]; }
- (void)clipboardBridgeDidReportNotice:(NSString *)msg { [self.delegate rdpBridgeDidReportClipboardNotice:msg]; }

- (void)notifyDisconnectWithCode:(uint32_t)code message:(nullable NSString *)message {
    id<TeleFukuClientBridgeDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{ [delegate rdpBridgeDidDisconnect:self errorCode:code errorMessage:message]; });
}

- (NSString *)friendlyMessageForErrorCode:(uint32_t)code fallbackCString:(nullable const char *)fallback {
    const char *n = freerdp_get_last_error_name(code);
    NSString *errName = (n && n[0]) ? [NSString stringWithUTF8String:n] : [NSString stringWithFormat:@"0x%08X", code];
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
            return (fallback && fallback[0])
                ? [NSString stringWithFormat:@"%s (%@ / 0x%08X)", fallback, errName, code]
                : [NSString stringWithFormat:@"連線已中斷 (%@ / 0x%08X)", errName, code];
    }
}

@end

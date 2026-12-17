#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, TeleFukuConnectionPreset) {
    TeleFukuConnectionPresetAuto = 0,
    TeleFukuConnectionPresetLAN = 1,
    TeleFukuConnectionPresetBroadband = 2,
    TeleFukuConnectionPresetWAN = 3,
    TeleFukuConnectionPresetLowBandwidth = 4
};

typedef NS_ENUM(NSInteger, TeleFukuAudioOutputMode) {
    TeleFukuAudioOutputModeLocal = 0,
    TeleFukuAudioOutputModeRemote = 1,
    TeleFukuAudioOutputModeNone = 2
};

typedef NS_ENUM(NSInteger, TeleFukuCertificateDecision) {
    TeleFukuCertificateDecisionReject = 0,
    TeleFukuCertificateDecisionAcceptPermanently = 1,
    TeleFukuCertificateDecisionAcceptTemporarily = 2
};

typedef NS_ENUM(NSInteger, TeleFukuGraphicsCodecMode) {
    TeleFukuGraphicsCodecModeAVC420 = 0,
    TeleFukuGraphicsCodecModeAVC444 = 1,
    TeleFukuGraphicsCodecModeProgressive = 2
};

@interface TeleFukuSharedFolderConfig : NSObject
@property (nonatomic, copy) NSString *alias;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, assign) BOOL readOnly;
@end

@interface TeleFukuMonitorConfig : NSObject
@property (nonatomic, assign) int32_t x;
@property (nonatomic, assign) int32_t y;
@property (nonatomic, assign) uint32_t width;
@property (nonatomic, assign) uint32_t height;
@property (nonatomic, assign) BOOL isPrimary;
@property (nonatomic, assign) uint32_t scaleFactor; // 100..200
@end

@interface TeleFukuConnectionConfig : NSObject
@property (nonatomic, copy) NSString *hostname;
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, copy) NSString *domain;
@property (nonatomic, copy) NSString *username;
@property (nonatomic, copy) NSString *password;
@property (nonatomic, assign) BOOL enableNLA;
@property (nonatomic, assign) BOOL verifyCertificate;

// Display & Color Depth
@property (nonatomic, assign) uint32_t width;
@property (nonatomic, assign) uint32_t height;
@property (nonatomic, assign) uint32_t colorDepth; // 32, 24, 16
@property (nonatomic, assign) BOOL dynamicResolution;
@property (nonatomic, assign) BOOL retinaOptimization;
@property (nonatomic, assign) uint32_t desktopScaleFactor; // 100..200
@property (nonatomic, assign) BOOL useAllMonitors;
@property (nonatomic, copy) NSArray<TeleFukuMonitorConfig *> *monitors;

// Audio
@property (nonatomic, assign) TeleFukuAudioOutputMode audioOutputMode;
@property (nonatomic, assign) BOOL enableMicrophone;

// Resources
@property (nonatomic, assign) BOOL enableClipboard;
@property (nonatomic, copy) NSArray<TeleFukuSharedFolderConfig *> *sharedFolders;

// Experience & Performance
@property (nonatomic, assign) TeleFukuConnectionPreset connectionPreset;
@property (nonatomic, assign) BOOL autoDetect;
@property (nonatomic, assign) BOOL enableHardwareDecoding;
@property (nonatomic, assign) TeleFukuGraphicsCodecMode graphicsCodecMode;
@property (nonatomic, assign) BOOL preferAVC444;
@property (nonatomic, assign) BOOL showWallpaper;
@property (nonatomic, assign) BOOL fontSmoothing;
@property (nonatomic, assign) BOOL fullWindowDrag;
@property (nonatomic, assign) BOOL menuAnimations;
@property (nonatomic, assign) BOOL persistentBitmapCache;
@end

@interface TeleFukuCertificatePrompt : NSObject
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, copy) NSString *commonName;
@property (nonatomic, copy) NSString *subject;
@property (nonatomic, copy) NSString *issuer;
@property (nonatomic, copy) NSString *fingerprint;
@property (nonatomic, copy, nullable) NSString *oldFingerprint;
@property (nonatomic, assign) BOOL isChanged;
@end

typedef NS_ENUM(NSInteger, TeleFukuFileTransferDirection) {
    TeleFukuFileTransferDirectionDownload = 0, // Windows -> macOS
    TeleFukuFileTransferDirectionUpload = 1    // macOS -> Windows
};

@interface TeleFukuFileTransferState : NSObject
@property (nonatomic, assign) TeleFukuFileTransferDirection direction;
@property (nonatomic, assign) BOOL isActive;
@property (nonatomic, copy) NSString *currentFileName;
@property (nonatomic, assign) NSInteger completedFiles;
@property (nonatomic, assign) NSInteger totalFiles;
@property (nonatomic, assign) uint64_t transferredBytes;
@property (nonatomic, assign) uint64_t totalBytes;
@property (nonatomic, copy, nullable) NSString *errorMessage;
@end

@protocol TeleFukuClientBridgeDelegate <NSObject>
- (void)rdpBridgeDidConnect:(id)bridge width:(int)width height:(int)height colorDepth:(int)colorDepth;
- (void)rdpBridgeDidDisconnect:(id)bridge errorCode:(uint32_t)errorCode errorMessage:(nullable NSString *)message;
- (void)rdpBridgeDidUpdateFramebuffer:(const void *)baseAddress
                                width:(int)width
                               height:(int)height
                          bytesPerRow:(int)bytesPerRow
                            dirtyRect:(CGRect)dirtyRect
                               commit:(BOOL)commit;
- (void)rdpBridgeCommitFramebuffer;
- (void)rdpBridgeDidUpdatePipelineName:(NSString *)pipelineName;
- (void)rdpBridgeDidResizeDesktopToWidth:(int)width height:(int)height;

/// Called on the main thread when the remote Windows host changes the hardware mouse cursor.
/// `cursor` is nil to hide the cursor (SetNull) or an NSCursor instance (Set / SetDefault).
- (void)rdpBridgeDidUpdateCursor:(nullable NSCursor *)cursor hidden:(BOOL)hidden;

/// Called on the FreeRDP worker thread. Must invoke `completion` with the user's trust decision.
- (void)rdpBridgeVerifyCertificate:(TeleFukuCertificatePrompt *)prompt
                        completion:(void (^)(TeleFukuCertificateDecision decision))completion;

/// Called on the FreeRDP worker thread when NLA/RDP requires credentials interactively.
- (void)rdpBridgeRequestCredentialsForHost:(NSString *)host
                           initialUsername:(nullable NSString *)username
                                completion:(void (^)(BOOL accepted, NSString * _Nullable username, NSString * _Nullable password, NSString * _Nullable domain))completion;

/// Called on the main thread to update bidirectional clipboard file transfer progress.
- (void)rdpBridgeDidUpdateFileTransfer:(TeleFukuFileTransferState *)state;

/// Called on the main thread when remote Windows files finish downloading to local staging URLs
/// (also placed onto NSPasteboard so ⌘V works immediately, and ready for drag-out to Finder).
- (void)rdpBridgeDidReceiveRemoteFiles:(NSArray<NSURL *> *)fileURLs;

/// Called on the main thread when the remote server responds to our outgoing file FormatList PDU
/// (`CB_FORMAT_LIST_RESPONSE`), allowing the UI to send Ctrl+V only after Windows registers the files.
- (void)rdpBridgeDidAcknowledgeOutgoingFileList:(BOOL)accepted errorMessage:(nullable NSString *)errorMessage;

/// Called on the main thread for actionable clipboard notices (e.g., macOS Sandbox blocking Finder ⌘C file reads).
- (void)rdpBridgeDidReportClipboardNotice:(NSString *)message;
@end

NS_ASSUME_NONNULL_END

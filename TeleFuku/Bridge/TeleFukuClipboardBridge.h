#import <Foundation/Foundation.h>
#import "TeleFukuBridgeTypes.h"

#ifdef __cplusplus
extern "C" {
#endif
typedef struct s_cliprdr_client_context CliprdrClientContext;
#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_BEGIN

@protocol TeleFukuClipboardBridgeDelegate <NSObject>
- (void)clipboardBridgeDidUpdateFileTransfer:(TeleFukuFileTransferState *)state;
- (void)clipboardBridgeDidReceiveRemoteFiles:(NSArray<NSURL *> *)fileURLs;
- (void)clipboardBridgeDidAcknowledgeOutgoingFileList:(BOOL)accepted errorMessage:(nullable NSString *)errorMessage;
- (void)clipboardBridgeDidReportNotice:(NSString *)message;
@end

/// Bridges macOS NSPasteboard + Drag-and-Drop and FreeRDP `cliprdr` virtual channel
/// for bidirectional sync of plain text, RTF, HTML, bitmap images, and streaming files/folders.
@interface TeleFukuClipboardBridge : NSObject

@property (nonatomic, weak, nullable) id<TeleFukuClipboardBridgeDelegate> delegate;

- (instancetype)init;
- (void)attachToCliprdrContext:(CliprdrClientContext *)context;
- (void)detach;

/// Stages macOS local file/folder URLs as the active outgoing RDP file clipboard.
/// Retains security-scoped access to the URLs until transfer finishes or is replaced.
/// Returns NO and populates `errorOut` with a user-facing Traditional Chinese explanation on failure.
- (BOOL)stageOutgoingFileURLs:(NSArray<NSURL *> *)urls error:(NSString * _Nullable * _Nullable)errorOut;

/// Returns whether the cliprdr channel is currently attached and ready for file transfers.
@property (nonatomic, assign, readonly) BOOL isChannelAttached;
@property (nonatomic, assign, readonly) BOOL serverSupportsFileClip;

/// Sanitizes a Windows relative path from `FILEDESCRIPTORW` against path traversal, NUL/control/BiDi bytes,
/// extended prefixes (`\\?\`), and NTFS ADS / HFS colon aliasing.
+ (nullable NSString *)sanitizedRelativePathFromWindowsPath:(NSString *)windowsPath;

/// Idempotently normalizes line endings to Windows CRLF (`\r\n`) without ever doubling existing `\r\n` into `\r\r\n`.
+ (NSString *)normalizeToWindowsCRLF:(NSString *)text;

/// Idempotently normalizes line endings to macOS LF (`\n`).
+ (NSString *)normalizeToMacLF:(NSString *)text;

/// Overflow-safe Unix seconds -> Windows FILETIME (100ns ticks since 1601-01-01).
+ (uint64_t)windowsFileTimeFromUnixSeconds:(int64_t)unixSeconds;

/// Fast ASCII-path + NFC + UTF-16 surrogate-safe encoder for `FILEDESCRIPTORW.cFileName` (<=259 WCHARs + NUL).
+ (NSData *)encodeFileDescriptorNameUTF16LE:(NSString *)windowsRelativePath;

/// Overflow-safe saturating unsigned 64-bit addition.
+ (uint64_t)saturatingAddU64:(uint64_t)a with:(uint64_t)b;

/// Pure POSIX directory walker used by outgoing file staging (exposed for property testing & benchmarks).
+ (NSArray<NSDictionary<NSString *, id> *> *)collectOutgoingMetadataFromURLs:(NSArray<NSURL *> *)urls
                                                                      error:(NSString * _Nullable * _Nullable)errorOut;

/// Evaluates upload chunk accounting (monotonic high-water offset, duplicate-read immune completion).
/// Returns updated `{sentBytes, completedFiles, allDone, newlyCompleted}` dictionary for property testing.
+ (NSDictionary<NSString *, NSNumber *> *)simulateUploadSequenceFileSizes:(NSArray<NSNumber *> *)fileSizes
                                                            isDirectories:(NSArray<NSNumber *> *)isDirs
                                                            chunkRequests:(NSArray<NSArray<NSNumber *> *> *)chunks;

@end

NS_ASSUME_NONNULL_END

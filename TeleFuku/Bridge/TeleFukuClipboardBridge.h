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
@end

/// Bridges macOS NSPasteboard + Drag-and-Drop and FreeRDP `cliprdr` virtual channel
/// for bidirectional sync of plain text, RTF, HTML, bitmap images, and streaming files/folders.
@interface TeleFukuClipboardBridge : NSObject

@property (nonatomic, weak, nullable) id<TeleFukuClipboardBridgeDelegate> delegate;

- (instancetype)init;
- (void)attachToCliprdrContext:(CliprdrClientContext *)context;
- (void)detach;

/// Stages macOS local file/folder URLs as the active outgoing RDP file clipboard.
- (BOOL)stageOutgoingFileURLs:(NSArray<NSURL *> *)urls;

/// Sanitizes a Windows relative path from `FILEDESCRIPTORW` against path traversal, NUL/control bytes,
/// extended prefixes (`\\?\`), and NTFS ADS / HFS colon aliasing.
+ (nullable NSString *)sanitizedRelativePathFromWindowsPath:(NSString *)windowsPath;

/// Idempotently normalizes line endings to Windows CRLF (`\r\n`) without ever doubling existing `\r\n` into `\r\r\n`.
+ (NSString *)normalizeToWindowsCRLF:(NSString *)text;

/// Idempotently normalizes line endings to macOS LF (`\n`).
+ (NSString *)normalizeToMacLF:(NSString *)text;

@end

NS_ASSUME_NONNULL_END

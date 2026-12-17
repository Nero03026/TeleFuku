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
/// for bidirectional sync of plain text, RTF, HTML, bitmap images, AND streaming files/folders
/// (`FileGroupDescriptorW` + `FileContents`).
@interface TeleFukuClipboardBridge : NSObject

@property (nonatomic, weak, nullable) id<TeleFukuClipboardBridgeDelegate> delegate;

- (instancetype)init;
- (void)attachToCliprdrContext:(CliprdrClientContext *)context;
- (void)detach;

/// Stages macOS local file/folder URLs (from Drag & Drop or NSOpenPanel) as the active
/// outgoing RDP file clipboard and immediately announces `FileGroupDescriptorW` to Windows.
/// Returns YES if at least one file or folder was staged and announced.
- (BOOL)stageOutgoingFileURLs:(NSArray<NSURL *> *)urls;

/// Sanitizes a Windows relative path from `FILEDESCRIPTORW` against path traversal (`..`, absolute roots).
+ (nullable NSString *)sanitizedRelativePathFromWindowsPath:(NSString *)windowsPath;

@end

NS_ASSUME_NONNULL_END

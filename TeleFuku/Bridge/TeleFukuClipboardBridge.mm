#import "TeleFukuClipboardBridge.h"
#import <AppKit/AppKit.h>

#include <freerdp/client/cliprdr.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/utils/cliprdr_utils.h>
#include <winpr/clipboard.h>
#include <winpr/file.h>
#include <winpr/shell.h>
#include <winpr/wtypes.h>

#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <time.h>
#include <vector>

static constexpr uint32_t kFileDownloadChunkSize = 256 * 1024;
static constexpr uint64_t kProgressEmitMinIntervalNs = 50ULL * 1000000ULL; // <=20 Hz UI updates

static inline uint64_t clip_now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

struct OutgoingFileEntry {
    std::string localPath;
    std::string relativeWinPath;
    uint64_t fileSize;
    BOOL isDirectory;
};

struct IncomingFileEntry {
    uint32_t listIndex;
    std::string localPath;
    std::string displayName;
    uint64_t expectedSize;
    BOOL hasKnownSize;
    BOOL isDirectory;
};

@interface TeleFukuClipboardBridge () {
    CliprdrClientContext *_cliprdr;
    wClipboard *_systemClipboard;
    dispatch_source_t _pollTimer;
    NSInteger _lastChangeCount;

    uint32_t _requestedFormatId;
    uint32_t _remoteHtmlFormatId;
    uint32_t _remoteRtfFormatId;
    uint32_t _remotePngFormatId;
    uint32_t _remoteFileGroupFormatId;
    uint32_t _localFileGroupFormatId;
    BOOL _serverSupportsFileClip;

    // Outgoing (macOS -> Windows) streaming state with cached FILE* + scratch buffer (zero fopen/alloc churn per chunk)
    std::vector<OutgoingFileEntry> _outgoingFiles;
    std::vector<bool> _outgoingFileCompleted;
    uint64_t _outgoingTotalBytes;
    uint64_t _outgoingSentBytes;
    NSInteger _outgoingCompletedFiles;
    uint32_t _activeUploadIndex;
    FILE *_activeUploadFP;
    std::vector<uint8_t> _uploadScratchBuf;
    uint64_t _lastProgressEmitNs;

    // Incoming (Windows -> macOS) streaming download state
    std::vector<IncomingFileEntry> _incomingFiles;
    NSString *_incomingBatchDir;
    NSMutableArray<NSURL *> *_incomingTopLevelURLs;
    size_t _currentDownloadPos;
    uint64_t _currentFileOffset;
    uint64_t _currentFileSize;
    uint64_t _incomingTotalBytes;
    uint64_t _incomingReceivedBytes;
    NSInteger _incomingCompletedCount;
    FILE *_currentDownloadFP;
    uint32_t _nextStreamId;
    uint32_t _activeStreamId;
    BOOL _awaitingFileSize;
    BOOL _isDownloading;

    std::mutex _mutex;
}
- (UINT)handleMonitorReady:(const CLIPRDR_MONITOR_READY *)monitorReady;
- (UINT)handleServerCapabilities:(const CLIPRDR_CAPABILITIES *)capabilities;
- (UINT)handleServerFormatList:(const CLIPRDR_FORMAT_LIST *)formatList;
- (UINT)handleServerFormatListResponse:(const CLIPRDR_FORMAT_LIST_RESPONSE *)response;
- (UINT)handleServerFormatDataRequest:(const CLIPRDR_FORMAT_DATA_REQUEST *)request;
- (UINT)handleServerFormatDataResponse:(const CLIPRDR_FORMAT_DATA_RESPONSE *)response;
- (UINT)handleServerFileContentsRequest:(const CLIPRDR_FILE_CONTENTS_REQUEST *)request;
- (UINT)handleServerFileContentsResponse:(const CLIPRDR_FILE_CONTENTS_RESPONSE *)response;
@end

// MARK: - FreeRDP C Callbacks

#define CLIP_CB(fn, argType, sel) \
    static UINT fn(CliprdrClientContext *ctx, const argType *arg) { \
        TeleFukuClipboardBridge *b = (__bridge TeleFukuClipboardBridge *)ctx->custom; \
        return b ? [b sel arg] : CHANNEL_RC_OK; \
    }

CLIP_CB(telefuku_cliprdr_monitor_ready, CLIPRDR_MONITOR_READY, handleMonitorReady:)
CLIP_CB(telefuku_cliprdr_server_capabilities, CLIPRDR_CAPABILITIES, handleServerCapabilities:)
CLIP_CB(telefuku_cliprdr_server_format_list, CLIPRDR_FORMAT_LIST, handleServerFormatList:)
CLIP_CB(telefuku_cliprdr_server_format_list_response, CLIPRDR_FORMAT_LIST_RESPONSE, handleServerFormatListResponse:)
CLIP_CB(telefuku_cliprdr_server_format_data_request, CLIPRDR_FORMAT_DATA_REQUEST, handleServerFormatDataRequest:)
CLIP_CB(telefuku_cliprdr_server_format_data_response, CLIPRDR_FORMAT_DATA_RESPONSE, handleServerFormatDataResponse:)
CLIP_CB(telefuku_cliprdr_server_file_contents_request, CLIPRDR_FILE_CONTENTS_REQUEST, handleServerFileContentsRequest:)
CLIP_CB(telefuku_cliprdr_server_file_contents_response, CLIPRDR_FILE_CONTENTS_RESPONSE, handleServerFileContentsResponse:)

static NSString *utf16le_wchar_to_nsstring(const WCHAR *wstr, size_t maxChars) {
    size_t len = 0;
    while (len < maxChars && wstr[len] != 0) len++;
    if (len == 0) return @"";
    return [[NSString alloc] initWithBytes:wstr length:len * sizeof(WCHAR) encoding:NSUTF16LittleEndianStringEncoding] ?: @"";
}

@implementation TeleFukuClipboardBridge

- (instancetype)init {
    self = [super init];
    if (self) {
        _systemClipboard = ClipboardCreate();
        _localFileGroupFormatId = ClipboardRegisterFormat(_systemClipboard, "FileGroupDescriptorW");
        _lastChangeCount = [NSPasteboard generalPasteboard].changeCount;
        _serverSupportsFileClip = YES;
        _nextStreamId = 1;
        _activeUploadIndex = UINT32_MAX;
    }
    return self;
}

- (void)dealloc {
    [self detach];
    if (_systemClipboard) {
        ClipboardDestroy(_systemClipboard);
        _systemClipboard = NULL;
    }
}

+ (NSString *)normalizeToMacLF:(NSString *)text {
    if (text.length == 0) return @"";
    NSString *s = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    return [s stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
}

+ (NSString *)normalizeToWindowsCRLF:(NSString *)text {
    if (text.length == 0) return @"";
    return [[self normalizeToMacLF:text] stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"];
}

+ (nullable NSString *)sanitizedRelativePathFromWindowsPath:(NSString *)windowsPath {
    if (windowsPath.length == 0) return nil;
    // Reject embedded NUL or ASCII control characters (< 0x20) to prevent C-string truncation & control injection
    NSUInteger len = windowsPath.length;
    for (NSUInteger i = 0; i < len; i++) {
        unichar ch = [windowsPath characterAtIndex:i];
        if (ch < 0x20 || ch == 0x7F) return nil;
    }

    NSString *normalized = [windowsPath stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    // Strip Windows extended-length/device prefixes ("//?/" or "//./")
    if ([normalized hasPrefix:@"//?/"] || [normalized hasPrefix:@"//./"]) {
        normalized = [normalized substringFromIndex:4];
    }
    // Strip drive prefix like "C:"
    if (normalized.length >= 2 && [normalized characterAtIndex:1] == ':') {
        unichar drive = [normalized characterAtIndex:0];
        BOOL isAsciiLetter = (drive >= 'A' && drive <= 'Z') || (drive >= 'a' && drive <= 'z');
        if (!isAsciiLetter) return nil;
        normalized = [normalized substringFromIndex:2];
    }

    NSArray<NSString *> *parts = [normalized componentsSeparatedByString:@"/"];
    NSMutableArray<NSString *> *safeParts = [NSMutableArray arrayWithCapacity:parts.count];
    for (NSString *part in parts) {
        if (part.length == 0 || [part isEqualToString:@"."]) continue;
        if ([part isEqualToString:@".."]) return nil;
        // Reject colons inside segments (NTFS ADS streams & macOS Finder colon-to-slash aliasing)
        if ([part rangeOfString:@":" options:NSLiteralSearch].location != NSNotFound) return nil;
        [safeParts addObject:part];
    }
    return safeParts.count > 0 ? [safeParts componentsJoinedByString:@"/"] : nil;
}

- (void)closeActiveUploadFileLocked {
    if (_activeUploadFP) {
        fclose(_activeUploadFP);
        _activeUploadFP = NULL;
    }
    _activeUploadIndex = UINT32_MAX;
}

- (void)attachToCliprdrContext:(CliprdrClientContext *)context {
    std::lock_guard<std::mutex> lock(_mutex);
    _cliprdr = context;
    if (!_cliprdr) return;

    _cliprdr->custom = (__bridge void *)self;
    _cliprdr->MonitorReady = telefuku_cliprdr_monitor_ready;
    _cliprdr->ServerCapabilities = telefuku_cliprdr_server_capabilities;
    _cliprdr->ServerFormatList = telefuku_cliprdr_server_format_list;
    _cliprdr->ServerFormatListResponse = telefuku_cliprdr_server_format_list_response;
    _cliprdr->ServerFormatDataRequest = telefuku_cliprdr_server_format_data_request;
    _cliprdr->ServerFormatDataResponse = telefuku_cliprdr_server_format_data_response;
    _cliprdr->ServerFileContentsRequest = telefuku_cliprdr_server_file_contents_request;
    _cliprdr->ServerFileContentsResponse = telefuku_cliprdr_server_file_contents_response;

    [self startPasteboardPollingLocked];
}

- (void)detach {
    std::lock_guard<std::mutex> lock(_mutex);
    [self abortIncomingDownloadLocked];
    [self closeActiveUploadFileLocked];
    _outgoingFiles.clear();
    _outgoingFileCompleted.clear();
    _uploadScratchBuf.clear();
    if (_pollTimer) {
        dispatch_source_cancel(_pollTimer);
        _pollTimer = nil;
    }
    if (_cliprdr) {
        _cliprdr->custom = NULL;
        _cliprdr = NULL;
    }
}

- (void)startPasteboardPollingLocked {
    if (_pollTimer) {
        dispatch_source_cancel(_pollTimer);
        _pollTimer = nil;
    }
    __weak TeleFukuClipboardBridge *weakSelf = self;
    _pollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_pollTimer, dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), 400 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_pollTimer, ^{ [weakSelf checkLocalPasteboardChange]; });
    dispatch_resume(_pollTimer);
}

- (void)checkLocalPasteboardChange {
    NSInteger currentCount = [NSPasteboard generalPasteboard].changeCount;
    if (currentCount == _lastChangeCount) return;
    _lastChangeCount = currentCount;
    [self sendLocalFormatList];
}

// MARK: - Outgoing File Enumeration (macOS -> Windows)

- (BOOL)collectOutgoingFilesFromURLs:(NSArray<NSURL *> *)urls
                         intoEntries:(std::vector<OutgoingFileEntry> &)entries
                          totalBytes:(uint64_t &)totalBytes {
    NSFileManager *fm = [NSFileManager defaultManager];
    entries.clear();
    totalBytes = 0;

    for (NSURL *url in urls) {
        if (!url.isFileURL) continue;
        NSString *rootPath = url.path;
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:rootPath isDirectory:&isDir]) continue;
        NSString *rootName = rootPath.lastPathComponent;
        if (rootName.length == 0) continue;

        if (!isDir) {
            uint64_t size = [[fm attributesOfItemAtPath:rootPath error:nil][NSFileSize] unsignedLongLongValue];
            entries.push_back({rootPath.UTF8String, rootName.UTF8String, size, NO});
            totalBytes += size;
        } else {
            entries.push_back({rootPath.UTF8String, rootName.UTF8String, 0, YES});
            NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:url
                                                  includingPropertiesForKeys:@[NSURLIsDirectoryKey, NSURLFileSizeKey]
                                                                     options:0
                                                                errorHandler:nil];
            for (NSURL *childURL in enumerator) {
                NSString *childPath = childURL.path;
                if (![childPath hasPrefix:rootPath]) continue;
                NSString *subRel = [childPath substringFromIndex:rootPath.length];
                while ([subRel hasPrefix:@"/"]) subRel = [subRel substringFromIndex:1];
                if (subRel.length == 0) continue;
                NSString *winRel = [[NSString stringWithFormat:@"%@\\%@", rootName, subRel]
                                    stringByReplacingOccurrencesOfString:@"/" withString:@"\\"];

                NSNumber *isDirNum = nil;
                [childURL getResourceValue:&isDirNum forKey:NSURLIsDirectoryKey error:nil];
                BOOL childIsDir = isDirNum.boolValue;
                uint64_t childSize = 0;
                if (!childIsDir) {
                    NSNumber *sizeNum = nil;
                    [childURL getResourceValue:&sizeNum forKey:NSURLFileSizeKey error:nil];
                    childSize = sizeNum.unsignedLongLongValue;
                }
                entries.push_back({childPath.UTF8String, winRel.UTF8String, childSize, childIsDir});
                totalBytes += childSize;
            }
        }
    }
    return !entries.empty();
}

- (void)resetOutgoingLockedWithEntries:(std::vector<OutgoingFileEntry> &&)entries totalBytes:(uint64_t)totalBytes {
    [self closeActiveUploadFileLocked];
    _outgoingFiles = std::move(entries);
    _outgoingFileCompleted.assign(_outgoingFiles.size(), false);
    _outgoingTotalBytes = totalBytes;
    _outgoingSentBytes = 0;
    _outgoingCompletedFiles = 0;
    _lastProgressEmitNs = 0;
}

- (BOOL)stageOutgoingFileURLs:(NSArray<NSURL *> *)urls {
    if (urls.count == 0) return NO;
    std::vector<OutgoingFileEntry> entries;
    uint64_t totalBytes = 0;
    if (![self collectOutgoingFilesFromURLs:urls intoEntries:entries totalBytes:totalBytes]) return NO;

    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr || !_cliprdr->ClientFormatList) return NO;
    [self resetOutgoingLockedWithEntries:std::move(entries) totalBytes:totalBytes];

    CLIPRDR_FORMAT fileFmt = {_localFileGroupFormatId, (char *)"FileGroupDescriptorW"};
    CLIPRDR_FORMAT_LIST list = {};
    list.common.msgType = CB_FORMAT_LIST;
    list.numFormats = 1;
    list.formats = &fileFmt;
    _cliprdr->ClientFormatList(_cliprdr, &list);

    [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionUpload
                                        active:YES
                                      fileName:[NSString stringWithFormat:@"準備傳送 %zu 個項目...", _outgoingFiles.size()]
                                     completed:0
                                         total:(NSInteger)_outgoingFiles.size()
                                         bytes:0
                                    totalBytes:_outgoingTotalBytes
                                         error:nil
                                         force:YES];
    return YES;
}

- (void)sendLocalFormatList {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSArray<NSPasteboardType> *types = pb.types ?: @[];
    NSArray<NSURL *> *fileURLs = [pb readObjectsForClasses:@[[NSURL class]]
                                                   options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];

    std::vector<OutgoingFileEntry> stagedEntries;
    uint64_t stagedTotalBytes = 0;
    BOOL hasFiles = (fileURLs.count > 0) && [self collectOutgoingFilesFromURLs:fileURLs intoEntries:stagedEntries totalBytes:stagedTotalBytes];

    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr || !_cliprdr->ClientFormatList) return;

    std::vector<CLIPRDR_FORMAT> formats;
    if (hasFiles && _serverSupportsFileClip) {
        [self resetOutgoingLockedWithEntries:std::move(stagedEntries) totalBytes:stagedTotalBytes];
        formats.push_back({_localFileGroupFormatId, (char *)"FileGroupDescriptorW"});
    }
    if ([types containsObject:NSPasteboardTypeString]) {
        formats.push_back({CF_UNICODETEXT, NULL});
        formats.push_back({CF_TEXT, NULL});
    }
    if ([types containsObject:NSPasteboardTypeRTF]) {
        formats.push_back({ClipboardRegisterFormat(_systemClipboard, "Rich Text Format"), (char *)"Rich Text Format"});
    }
    if ([types containsObject:NSPasteboardTypeHTML]) {
        formats.push_back({ClipboardRegisterFormat(_systemClipboard, "HTML Format"), (char *)"HTML Format"});
    }
    if (!hasFiles && ([types containsObject:NSPasteboardTypePNG] || [types containsObject:NSPasteboardTypeTIFF])) {
        formats.push_back({ClipboardRegisterFormat(_systemClipboard, "PNG"), (char *)"PNG"});
        formats.push_back({CF_DIB, NULL});
    }
    if (formats.empty()) return;

    CLIPRDR_FORMAT_LIST list = {};
    list.common.msgType = CB_FORMAT_LIST;
    list.numFormats = (UINT32)formats.size();
    list.formats = formats.data();
    _cliprdr->ClientFormatList(_cliprdr, &list);
}

// MARK: - Protocol Handlers

- (UINT)handleServerCapabilities:(const CLIPRDR_CAPABILITIES *)capabilities {
    if (!capabilities) return CHANNEL_RC_OK;
    std::lock_guard<std::mutex> lock(_mutex);
    for (UINT32 i = 0; i < capabilities->cCapabilitiesSets; i++) {
        const CLIPRDR_CAPABILITY_SET *cap = &capabilities->capabilitySets[i];
        if (cap->capabilitySetType == CB_CAPSTYPE_GENERAL) {
            const auto *gen = (const CLIPRDR_GENERAL_CAPABILITY_SET *)cap;
            _serverSupportsFileClip = (gen->generalFlags & CB_STREAM_FILECLIP_ENABLED) != 0;
        }
    }
    return CHANNEL_RC_OK;
}

- (UINT)handleMonitorReady:(const CLIPRDR_MONITOR_READY *)monitorReady {
    (void)monitorReady;
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr) return CHANNEL_RC_OK;

    if (_cliprdr->ClientCapabilities) {
        CLIPRDR_GENERAL_CAPABILITY_SET generalCap = {};
        generalCap.capabilitySetType = CB_CAPSTYPE_GENERAL;
        generalCap.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
        generalCap.version = CB_CAPS_VERSION_2;
        generalCap.generalFlags = CB_USE_LONG_FORMAT_NAMES | CB_STREAM_FILECLIP_ENABLED | CB_FILECLIP_NO_FILE_PATHS;

        CLIPRDR_CAPABILITIES caps = {};
        caps.cCapabilitiesSets = 1;
        caps.capabilitySets = (CLIPRDR_CAPABILITY_SET *)&generalCap;
        _cliprdr->ClientCapabilities(_cliprdr, &caps);
    }

    dispatch_async(dispatch_get_main_queue(), ^{ [self sendLocalFormatList]; });
    return CHANNEL_RC_OK;
}

- (UINT)handleServerFormatList:(const CLIPRDR_FORMAT_LIST *)formatList {
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr) return CHANNEL_RC_OK;

    if (_cliprdr->ClientFormatListResponse) {
        CLIPRDR_FORMAT_LIST_RESPONSE resp = {};
        resp.common.msgType = CB_FORMAT_LIST_RESPONSE;
        resp.common.msgFlags = CB_RESPONSE_OK;
        _cliprdr->ClientFormatListResponse(_cliprdr, &resp);
    }
    if (!formatList || formatList->numFormats == 0) return CHANNEL_RC_OK;

    _remoteHtmlFormatId = _remoteRtfFormatId = _remotePngFormatId = _remoteFileGroupFormatId = 0;
    BOOL hasUnicodeText = NO, hasDib = NO;

    for (UINT32 i = 0; i < formatList->numFormats; i++) {
        const CLIPRDR_FORMAT &fmt = formatList->formats[i];
        if (fmt.formatId == CF_UNICODETEXT) hasUnicodeText = YES;
        else if (fmt.formatId == CF_DIB) hasDib = YES;
        else if (fmt.formatName) {
            if (strcasecmp(fmt.formatName, "FileGroupDescriptorW") == 0) _remoteFileGroupFormatId = fmt.formatId;
            else if (strcasecmp(fmt.formatName, "PNG") == 0) _remotePngFormatId = fmt.formatId;
            else if (strcasecmp(fmt.formatName, "HTML Format") == 0) _remoteHtmlFormatId = fmt.formatId;
            else if (strcasecmp(fmt.formatName, "Rich Text Format") == 0) _remoteRtfFormatId = fmt.formatId;
        }
    }

    uint32_t bestFormat = 0;
    if (_remoteFileGroupFormatId != 0) bestFormat = _remoteFileGroupFormatId;
    else if (_remotePngFormatId != 0 && !hasUnicodeText) bestFormat = _remotePngFormatId;
    else if (hasDib && !hasUnicodeText) bestFormat = CF_DIB;
    else if (hasUnicodeText) bestFormat = CF_UNICODETEXT;
    else if (_remoteRtfFormatId != 0) bestFormat = _remoteRtfFormatId;
    else if (_remoteHtmlFormatId != 0) bestFormat = _remoteHtmlFormatId;

    if (bestFormat != 0 && _cliprdr->ClientFormatDataRequest) {
        _requestedFormatId = bestFormat;
        CLIPRDR_FORMAT_DATA_REQUEST req = {};
        req.common.msgType = CB_FORMAT_DATA_REQUEST;
        req.requestedFormatId = bestFormat;
        _cliprdr->ClientFormatDataRequest(_cliprdr, &req);
    }
    return CHANNEL_RC_OK;
}

- (UINT)handleServerFormatListResponse:(const CLIPRDR_FORMAT_LIST_RESPONSE *)response {
    (void)response;
    return CHANNEL_RC_OK;
}

- (UINT)handleServerFormatDataRequest:(const CLIPRDR_FORMAT_DATA_REQUEST *)request {
    if (!request) return CHANNEL_RC_OK;
    uint32_t formatId = request->requestedFormatId;

    {
        std::lock_guard<std::mutex> lock(_mutex);
        if (formatId == _localFileGroupFormatId && !_outgoingFiles.empty()) {
            std::vector<FILEDESCRIPTORW> descriptors;
            descriptors.reserve(_outgoingFiles.size());

            for (const auto &entry : _outgoingFiles) {
                FILEDESCRIPTORW fd = {};
                fd.dwFlags = FD_ATTRIBUTES | FD_FILESIZE | FD_UNICODE;
                fd.dwFileAttributes = entry.isDirectory ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL;
                fd.nFileSizeHigh = (DWORD)(entry.fileSize >> 32);
                fd.nFileSizeLow = (DWORD)(entry.fileSize & 0xFFFFFFFFULL);

                NSString *relStr = [NSString stringWithUTF8String:entry.relativeWinPath.c_str()] ?: @"";
                NSData *utf16 = [relStr dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
                size_t copyBytes = MIN(utf16.length, (size_t)(259 * sizeof(WCHAR)));
                if (utf16.bytes && copyBytes > 0) memcpy(fd.cFileName, utf16.bytes, copyBytes);
                descriptors.push_back(fd);
            }

            BYTE *serialized = NULL;
            UINT32 serializedLen = 0;
            UINT status = cliprdr_serialize_file_list_ex(
                CB_STREAM_FILECLIP_ENABLED, descriptors.data(), (UINT32)descriptors.size(), &serialized, &serializedLen
            );

            CLIPRDR_FORMAT_DATA_RESPONSE resp = {};
            resp.common.msgType = CB_FORMAT_DATA_RESPONSE;
            if (status == CHANNEL_RC_OK && serialized && serializedLen > 0) {
                resp.common.msgFlags = CB_RESPONSE_OK;
                resp.common.dataLen = serializedLen;
                resp.requestedFormatData = serialized;
            } else {
                resp.common.msgFlags = CB_RESPONSE_FAIL;
            }
            UINT rc = (_cliprdr && _cliprdr->ClientFormatDataResponse)
                ? _cliprdr->ClientFormatDataResponse(_cliprdr, &resp)
                : CHANNEL_RC_OK;
            free(serialized);
            return rc;
        }
    }

    __block NSData *payload = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (formatId == CF_UNICODETEXT) {
            NSString *str = [pb stringForType:NSPasteboardTypeString];
            if (str) {
                NSString *crlf = [TeleFukuClipboardBridge normalizeToWindowsCRLF:str];
                NSMutableData *utf16 = [[crlf dataUsingEncoding:NSUTF16LittleEndianStringEncoding] mutableCopy];
                uint16_t nul = 0;
                [utf16 appendBytes:&nul length:sizeof(nul)];
                payload = utf16;
            }
        } else if (formatId == CF_TEXT) {
            NSString *str = [pb stringForType:NSPasteboardTypeString];
            if (str) {
                NSString *crlf = [TeleFukuClipboardBridge normalizeToWindowsCRLF:str];
                NSMutableData *utf8 = [[crlf dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
                uint8_t nul = 0;
                [utf8 appendBytes:&nul length:1];
                payload = utf8;
            }
        } else if (formatId == ClipboardGetFormatId(self->_systemClipboard, "Rich Text Format")) {
            payload = [pb dataForType:NSPasteboardTypeRTF];
        } else if (formatId == ClipboardGetFormatId(self->_systemClipboard, "HTML Format")) {
            NSData *htmlData = [pb dataForType:NSPasteboardTypeHTML];
            if (htmlData) {
                UINT32 htmlId = ClipboardGetFormatId(self->_systemClipboard, "text/html");
                if (htmlId != 0 && ClipboardSetData(self->_systemClipboard, htmlId, htmlData.bytes, (UINT32)htmlData.length)) {
                    UINT32 outSize = 0;
                    void *converted = ClipboardGetData(self->_systemClipboard, ClipboardGetFormatId(self->_systemClipboard, "HTML Format"), &outSize);
                    if (converted && outSize > 0) {
                        payload = [NSData dataWithBytes:converted length:outSize];
                        free(converted);
                    }
                }
            }
        } else if (formatId == ClipboardGetFormatId(self->_systemClipboard, "PNG")) {
            NSData *png = [pb dataForType:NSPasteboardTypePNG];
            if (!png) {
                if (NSData *tiff = [pb dataForType:NSPasteboardTypeTIFF]) {
                    png = [[NSBitmapImageRep imageRepWithData:tiff] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                }
            }
            payload = png;
        } else if (formatId == CF_DIB) {
            if (NSData *imgData = [pb dataForType:NSPasteboardTypeTIFF] ?: [pb dataForType:NSPasteboardTypePNG]) {
                NSData *bmp = [[NSBitmapImageRep imageRepWithData:imgData] representationUsingType:NSBitmapImageFileTypeBMP properties:@{}];
                if (bmp.length > 14) payload = [bmp subdataWithRange:NSMakeRange(14, bmp.length - 14)];
            }
        }
    });

    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr || !_cliprdr->ClientFormatDataResponse) return CHANNEL_RC_OK;

    CLIPRDR_FORMAT_DATA_RESPONSE resp = {};
    resp.common.msgType = CB_FORMAT_DATA_RESPONSE;
    if (payload && payload.length > 0) {
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.common.dataLen = (UINT32)payload.length;
        resp.requestedFormatData = (const BYTE *)payload.bytes;
    } else {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
    }
    return _cliprdr->ClientFormatDataResponse(_cliprdr, &resp);
}

// MARK: - Outgoing File Streaming (macOS -> Windows)

- (UINT)handleServerFileContentsRequest:(const CLIPRDR_FILE_CONTENTS_REQUEST *)request {
    if (!request) return CHANNEL_RC_OK;
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr || !_cliprdr->ClientFileContentsResponse) return CHANNEL_RC_OK;

    CLIPRDR_FILE_CONTENTS_RESPONSE resp = {};
    resp.common.msgType = CB_FILECONTENTS_RESPONSE;
    resp.streamId = request->streamId;

    if (request->listIndex >= _outgoingFiles.size()) {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        return _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);
    }

    const OutgoingFileEntry &entry = _outgoingFiles[request->listIndex];
    if (request->dwFlags & FILECONTENTS_SIZE) {
        uint64_t sizeLE = entry.fileSize;
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.cbRequested = sizeof(uint64_t);
        resp.requestedData = (const BYTE *)&sizeLE;
        return _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);
    }

    if (request->dwFlags & FILECONTENTS_RANGE) {
        uint64_t offset = ((uint64_t)request->nPositionHigh << 32) | (uint64_t)request->nPositionLow;
        uint32_t toRead = request->cbRequested;

        // Reuse cached FILE* across sequential chunks of the same file (eliminates per-chunk fopen/fclose syscalls)
        if (_activeUploadIndex != request->listIndex || !_activeUploadFP) {
            [self closeActiveUploadFileLocked];
            _activeUploadFP = fopen(entry.localPath.c_str(), "rb");
            if (!_activeUploadFP) {
                resp.common.msgFlags = CB_RESPONSE_FAIL;
                return _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);
            }
            _activeUploadIndex = request->listIndex;
        }

        if (_uploadScratchBuf.size() < toRead) {
            _uploadScratchBuf.resize(toRead);
        }
        size_t bytesRead = 0;
        if (toRead > 0 && fseeko(_activeUploadFP, (off_t)offset, SEEK_SET) == 0) {
            bytesRead = fread(_uploadScratchBuf.data(), 1, toRead, _activeUploadFP);
        }

        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.cbRequested = (UINT32)bytesRead;
        resp.requestedData = bytesRead > 0 ? _uploadScratchBuf.data() : NULL;
        UINT rc = _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);

        BOOL finishedThisFile = (offset + bytesRead >= entry.fileSize);
        if (finishedThisFile) {
            [self closeActiveUploadFileLocked];
            if (request->listIndex < _outgoingFileCompleted.size() && !_outgoingFileCompleted[request->listIndex]) {
                _outgoingFileCompleted[request->listIndex] = true;
                _outgoingCompletedFiles += 1;
            }
        }
        _outgoingSentBytes = MIN(_outgoingTotalBytes, _outgoingSentBytes + bytesRead);
        BOOL allDone = (_outgoingCompletedFiles >= (NSInteger)_outgoingFiles.size()) || (_outgoingTotalBytes > 0 && _outgoingSentBytes >= _outgoingTotalBytes);
        NSString *fname = [[NSString stringWithUTF8String:entry.relativeWinPath.c_str()] lastPathComponent] ?: @"檔案";

        [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionUpload
                                            active:!allDone
                                          fileName:allDone ? @"傳送完成" : fname
                                         completed:_outgoingCompletedFiles
                                             total:(NSInteger)_outgoingFiles.size()
                                             bytes:_outgoingSentBytes
                                        totalBytes:_outgoingTotalBytes
                                             error:nil
                                             force:allDone || finishedThisFile];
        return rc;
    }

    resp.common.msgFlags = CB_RESPONSE_FAIL;
    return _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);
}

// MARK: - Incoming File Streaming (Windows -> macOS)

- (UINT)handleServerFormatDataResponse:(const CLIPRDR_FORMAT_DATA_RESPONSE *)response {
    if (!response || (response->common.msgFlags & CB_RESPONSE_OK) == 0 || !response->requestedFormatData || response->common.dataLen == 0) {
        return CHANNEL_RC_OK;
    }

    uint32_t fmtId, rtfId, htmlId, pngId, fileGroupId;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        fmtId = _requestedFormatId;
        rtfId = _remoteRtfFormatId;
        htmlId = _remoteHtmlFormatId;
        pngId = _remotePngFormatId;
        fileGroupId = _remoteFileGroupFormatId;
    }

    if (fmtId == fileGroupId && fileGroupId != 0) {
        FILEDESCRIPTORW *descriptors = NULL;
        UINT32 count = 0;
        UINT parseRC = cliprdr_parse_file_list(response->requestedFormatData, response->common.dataLen, &descriptors, &count);
        if (parseRC != CHANNEL_RC_OK || !descriptors || count == 0) {
            free(descriptors);
            return CHANNEL_RC_OK;
        }
        std::lock_guard<std::mutex> lock(_mutex);
        [self startIncomingDownloadLockedWithDescriptors:descriptors count:count];
        free(descriptors);
        return CHANNEL_RC_OK;
    }

    NSData *rawData = [NSData dataWithBytes:response->requestedFormatData length:response->common.dataLen];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];

        if (fmtId == CF_UNICODETEXT) {
            NSString *str = [[NSString alloc] initWithData:rawData encoding:NSUTF16LittleEndianStringEncoding];
            str = [str stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\0"]];
            if (str) [pb setString:[TeleFukuClipboardBridge normalizeToMacLF:str] forType:NSPasteboardTypeString];
        } else if (fmtId == rtfId && rtfId != 0) {
            [pb setData:rawData forType:NSPasteboardTypeRTF];
        } else if (fmtId == htmlId && htmlId != 0) {
            [pb setData:rawData forType:NSPasteboardTypeHTML];
        } else if (fmtId == pngId && pngId != 0) {
            [pb setData:rawData forType:NSPasteboardTypePNG];
        } else if (fmtId == CF_DIB && rawData.length >= 40 && rawData.length <= (UINT32_MAX - 14)) {
            uint32_t headerSize = 0;
            [rawData getBytes:&headerSize length:sizeof(uint32_t)];
            if (headerSize >= 40 && headerSize <= rawData.length) {
                uint32_t fileSize = (uint32_t)(14 + rawData.length);
                uint32_t pixelOffset = 14 + headerSize;
                uint8_t bmpHeader[14] = {'B', 'M', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
                memcpy(&bmpHeader[2], &fileSize, 4);
                memcpy(&bmpHeader[10], &pixelOffset, 4);
                NSMutableData *bmpData = [NSMutableData dataWithCapacity:14 + rawData.length];
                [bmpData appendBytes:bmpHeader length:14];
                [bmpData appendData:rawData];
                if (NSImage *img = [[NSImage alloc] initWithData:bmpData]) [pb writeObjects:@[img]];
            }
        }
        // Main-queue synchronous update of _lastChangeCount avoids eating the user's next local ⌘C!
        self->_lastChangeCount = pb.changeCount;
    });
    return CHANNEL_RC_OK;
}

- (void)abortIncomingDownloadLocked {
    if (_currentDownloadFP) {
        fclose(_currentDownloadFP);
        _currentDownloadFP = NULL;
    }
    _isDownloading = NO;
    _incomingFiles.clear();
    _incomingTopLevelURLs = nil;
    _incomingBatchDir = nil;
}

- (void)startIncomingDownloadLockedWithDescriptors:(const FILEDESCRIPTORW *)descriptors count:(UINT32)count {
    [self abortIncomingDownloadLocked];

    NSArray<NSURL *> *cacheURLs = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask];
    NSURL *baseCache = cacheURLs.firstObject ?: [NSURL fileURLWithPath:NSTemporaryDirectory()];
    NSString *batchName = [NSString stringWithFormat:@"%.0f_%u", [[NSDate date] timeIntervalSince1970] * 1000.0, arc4random_uniform(9999)];
    NSURL *batchURL = [[[baseCache URLByAppendingPathComponent:@"TeleFuku" isDirectory:YES]
                         URLByAppendingPathComponent:@"Received" isDirectory:YES]
                        URLByAppendingPathComponent:batchName isDirectory:YES];

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm createDirectoryAtURL:batchURL withIntermediateDirectories:YES attributes:nil error:nil]) return;

    NSString *standardizedBatchPath = batchURL.URLByStandardizingPath.path;
    NSString *standardizedBatchPrefix = [standardizedBatchPath hasSuffix:@"/"]
        ? standardizedBatchPath : [standardizedBatchPath stringByAppendingString:@"/"];
    _incomingBatchDir = standardizedBatchPath;
    _incomingTopLevelURLs = [NSMutableArray array];
    NSMutableSet<NSString *> *seenTopLevel = [NSMutableSet set];
    _incomingTotalBytes = _incomingReceivedBytes = 0;
    _incomingCompletedCount = 0;
    _lastProgressEmitNs = 0;

    for (UINT32 i = 0; i < count; i++) {
        const FILEDESCRIPTORW &fd = descriptors[i];
        NSString *safeRel = [TeleFukuClipboardBridge sanitizedRelativePathFromWindowsPath:utf16le_wchar_to_nsstring(fd.cFileName, 260)];
        if (!safeRel) continue;

        NSURL *destURL = [batchURL URLByAppendingPathComponent:safeRel];
        NSString *stdDestPath = destURL.URLByStandardizingPath.path;
        if (![stdDestPath hasPrefix:standardizedBatchPrefix]) continue;

        NSString *topComponent = [[safeRel componentsSeparatedByString:@"/"] firstObject];
        if (topComponent.length > 0 && ![seenTopLevel containsObject:topComponent]) {
            [seenTopLevel addObject:topComponent];
            [_incomingTopLevelURLs addObject:[batchURL URLByAppendingPathComponent:topComponent]];
        }

        BOOL isDir = ((fd.dwFlags & FD_ATTRIBUTES) != 0) && ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0);
        if (isDir) {
            [fm createDirectoryAtURL:destURL withIntermediateDirectories:YES attributes:nil error:nil];
            continue;
        }
        [fm createDirectoryAtURL:[destURL URLByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];

        BOOL hasKnownSize = (fd.dwFlags & FD_FILESIZE) != 0;
        uint64_t size = hasKnownSize ? (((uint64_t)fd.nFileSizeHigh << 32) | (uint64_t)fd.nFileSizeLow) : 0;
        _incomingFiles.push_back({i, stdDestPath.UTF8String, safeRel.lastPathComponent.UTF8String, size, hasKnownSize, NO});
        _incomingTotalBytes += size;
    }

    if (_incomingFiles.empty()) {
        [self finishIncomingDownloadLocked];
        return;
    }
    _isDownloading = YES;
    _currentDownloadPos = 0;
    [self requestNextIncomingFileLocked];
}

- (void)requestNextIncomingFileLocked {
    if (!_isDownloading || !_cliprdr || !_cliprdr->ClientFileContentsRequest) {
        [self abortIncomingDownloadLocked];
        return;
    }
    if (_currentDownloadFP) {
        fclose(_currentDownloadFP);
        _currentDownloadFP = NULL;
    }
    if (_currentDownloadPos >= _incomingFiles.size()) {
        [self finishIncomingDownloadLocked];
        return;
    }

    const IncomingFileEntry &entry = _incomingFiles[_currentDownloadPos];
    _currentFileOffset = 0;
    _currentFileSize = entry.expectedSize;
    _activeStreamId = _nextStreamId++;

    [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionDownload
                                        active:YES
                                      fileName:[NSString stringWithUTF8String:entry.displayName.c_str()] ?: @"檔案"
                                     completed:_incomingCompletedCount
                                         total:(NSInteger)_incomingFiles.size()
                                         bytes:_incomingReceivedBytes
                                    totalBytes:_incomingTotalBytes
                                         error:nil
                                         force:YES];

    _awaitingFileSize = YES;
    CLIPRDR_FILE_CONTENTS_REQUEST req = {};
    req.common.msgType = CB_FILECONTENTS_REQUEST;
    req.streamId = _activeStreamId;
    req.listIndex = entry.listIndex;
    req.dwFlags = FILECONTENTS_SIZE;
    req.cbRequested = sizeof(uint64_t);
    _cliprdr->ClientFileContentsRequest(_cliprdr, &req);
}

- (void)requestNextChunkLocked {
    if (!_isDownloading || !_cliprdr || !_cliprdr->ClientFileContentsRequest || _currentDownloadPos >= _incomingFiles.size()) return;

    const IncomingFileEntry &entry = _incomingFiles[_currentDownloadPos];
    if (_currentFileOffset >= _currentFileSize) {
        _incomingCompletedCount += 1;
        _currentDownloadPos += 1;
        [self requestNextIncomingFileLocked];
        return;
    }

    uint32_t chunk = (uint32_t)MIN((uint64_t)kFileDownloadChunkSize, _currentFileSize - _currentFileOffset);
    _activeStreamId = _nextStreamId++;
    _awaitingFileSize = NO;

    CLIPRDR_FILE_CONTENTS_REQUEST req = {};
    req.common.msgType = CB_FILECONTENTS_REQUEST;
    req.streamId = _activeStreamId;
    req.listIndex = entry.listIndex;
    req.dwFlags = FILECONTENTS_RANGE;
    req.nPositionLow = (UINT32)(_currentFileOffset & 0xFFFFFFFFULL);
    req.nPositionHigh = (UINT32)(_currentFileOffset >> 32);
    req.cbRequested = chunk;
    _cliprdr->ClientFileContentsRequest(_cliprdr, &req);
}

- (UINT)handleServerFileContentsResponse:(const CLIPRDR_FILE_CONTENTS_RESPONSE *)response {
    if (!response) return CHANNEL_RC_OK;
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_isDownloading || response->streamId != _activeStreamId || _currentDownloadPos >= _incomingFiles.size()) {
        return CHANNEL_RC_OK;
    }

    if ((response->common.msgFlags & CB_RESPONSE_OK) == 0) {
        [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionDownload
                                            active:NO fileName:@"" completed:_incomingCompletedCount
                                             total:(NSInteger)_incomingFiles.size() bytes:_incomingReceivedBytes
                                        totalBytes:_incomingTotalBytes error:@"遠端主機拒絕或中斷檔案內容傳輸" force:YES];
        [self abortIncomingDownloadLocked];
        return CHANNEL_RC_OK;
    }

    IncomingFileEntry &entry = _incomingFiles[_currentDownloadPos];
    if (_awaitingFileSize) {
        if (response->cbRequested >= sizeof(uint64_t) && response->requestedData) {
            uint64_t actualSize = 0;
            memcpy(&actualSize, response->requestedData, sizeof(uint64_t));
            if (!entry.hasKnownSize) {
                _incomingTotalBytes += actualSize;
            } else if (actualSize != entry.expectedSize) {
                _incomingTotalBytes = (_incomingTotalBytes >= entry.expectedSize ? _incomingTotalBytes - entry.expectedSize : 0) + actualSize;
            }
            _currentFileSize = actualSize;
        }
        _currentDownloadFP = fopen(entry.localPath.c_str(), "wb");
        if (!_currentDownloadFP) {
            _currentDownloadPos += 1;
            [self requestNextIncomingFileLocked];
            return CHANNEL_RC_OK;
        }
        if (_currentFileSize == 0) {
            _incomingCompletedCount += 1;
            _currentDownloadPos += 1;
            [self requestNextIncomingFileLocked];
            return CHANNEL_RC_OK;
        }
        [self requestNextChunkLocked];
        return CHANNEL_RC_OK;
    }

    if (response->cbRequested > 0 && response->requestedData && _currentDownloadFP) {
        size_t written = fwrite(response->requestedData, 1, response->cbRequested, _currentDownloadFP);
        if (written != response->cbRequested) {
            [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionDownload
                                                active:NO fileName:@"" completed:_incomingCompletedCount
                                                 total:(NSInteger)_incomingFiles.size() bytes:_incomingReceivedBytes
                                            totalBytes:_incomingTotalBytes error:@"本機磁碟寫入失敗（空間不足或權限錯誤）" force:YES];
            [self abortIncomingDownloadLocked];
            return CHANNEL_RC_OK;
        }
        _currentFileOffset += written;
        _incomingReceivedBytes += written;
    } else if (response->cbRequested == 0) {
        _currentFileOffset = _currentFileSize;
    }

    [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionDownload
                                        active:YES
                                      fileName:[NSString stringWithUTF8String:entry.displayName.c_str()] ?: @"檔案"
                                     completed:_incomingCompletedCount
                                         total:(NSInteger)_incomingFiles.size()
                                         bytes:_incomingReceivedBytes
                                    totalBytes:MAX(_incomingTotalBytes, _incomingReceivedBytes)
                                         error:nil
                                         force:NO];
    [self requestNextChunkLocked];
    return CHANNEL_RC_OK;
}

- (void)finishIncomingDownloadLocked {
    if (_currentDownloadFP) {
        fclose(_currentDownloadFP);
        _currentDownloadFP = NULL;
    }
    _isDownloading = NO;

    NSArray<NSURL *> *readyURLs = [_incomingTopLevelURLs copy] ?: @[];
    NSInteger total = (NSInteger)MAX((size_t)readyURLs.count, _incomingFiles.size());
    uint64_t totalBytes = MAX(_incomingTotalBytes, _incomingReceivedBytes);

    [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionDownload
                                        active:NO fileName:@"已完成下載" completed:total total:total
                                         bytes:totalBytes totalBytes:totalBytes error:nil force:YES];
    if (readyURLs.count == 0) return;

    id<TeleFukuClipboardBridgeDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb writeObjects:readyURLs];
        self->_lastChangeCount = pb.changeCount;
        [delegate clipboardBridgeDidReceiveRemoteFiles:readyURLs];
    });
}

- (void)emitTransferStateLockedWithDirection:(TeleFukuFileTransferDirection)direction
                                      active:(BOOL)active
                                    fileName:(NSString *)fileName
                                   completed:(NSInteger)completed
                                       total:(NSInteger)total
                                       bytes:(uint64_t)bytes
                                  totalBytes:(uint64_t)totalBytes
                                       error:(nullable NSString *)error
                                       force:(BOOL)force {
    uint64_t now = clip_now_ns();
    if (!force && active && error == nil && (now - _lastProgressEmitNs) < kProgressEmitMinIntervalNs) {
        return;
    }
    _lastProgressEmitNs = now;

    TeleFukuFileTransferState *state = [[TeleFukuFileTransferState alloc] init];
    state.direction = direction;
    state.isActive = active;
    state.currentFileName = fileName ?: @"";
    state.completedFiles = completed;
    state.totalFiles = total;
    state.transferredBytes = bytes;
    state.totalBytes = totalBytes;
    state.errorMessage = error;

    id<TeleFukuClipboardBridgeDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate clipboardBridgeDidUpdateFileTransfer:state];
    });
}

@end

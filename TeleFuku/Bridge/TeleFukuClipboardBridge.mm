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
#include <vector>

static constexpr uint32_t kFileDownloadChunkSize = 256 * 1024; // 256 KB streaming chunks

struct OutgoingFileEntry {
    std::string localPath;
    std::string relativeWinPath; // Backslash-separated relative path for FILEDESCRIPTORW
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
    BOOL _suppressNextLocalChange;

    uint32_t _requestedFormatId;
    uint32_t _remoteHtmlFormatId;
    uint32_t _remoteRtfFormatId;
    uint32_t _remotePngFormatId;
    uint32_t _remoteFileGroupFormatId;
    uint32_t _localFileGroupFormatId;
    BOOL _serverSupportsFileClip;

    // Outgoing (macOS -> Windows) file clipboard state
    std::vector<OutgoingFileEntry> _outgoingFiles;
    uint64_t _outgoingTotalBytes;
    uint64_t _outgoingSentBytes;
    NSInteger _outgoingCompletedFiles;
    uint32_t _lastUploadedIndex;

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

static UINT telefuku_cliprdr_monitor_ready(CliprdrClientContext *context, const CLIPRDR_MONITOR_READY *monitorReady) {
    TeleFukuClipboardBridge *bridge = (__bridge TeleFukuClipboardBridge *)context->custom;
    return bridge ? [bridge handleMonitorReady:monitorReady] : CHANNEL_RC_OK;
}

static UINT telefuku_cliprdr_server_capabilities(CliprdrClientContext *context, const CLIPRDR_CAPABILITIES *capabilities) {
    TeleFukuClipboardBridge *bridge = (__bridge TeleFukuClipboardBridge *)context->custom;
    return bridge ? [bridge handleServerCapabilities:capabilities] : CHANNEL_RC_OK;
}

static UINT telefuku_cliprdr_server_format_list(CliprdrClientContext *context, const CLIPRDR_FORMAT_LIST *formatList) {
    TeleFukuClipboardBridge *bridge = (__bridge TeleFukuClipboardBridge *)context->custom;
    return bridge ? [bridge handleServerFormatList:formatList] : CHANNEL_RC_OK;
}

static UINT telefuku_cliprdr_server_format_list_response(CliprdrClientContext *context, const CLIPRDR_FORMAT_LIST_RESPONSE *response) {
    TeleFukuClipboardBridge *bridge = (__bridge TeleFukuClipboardBridge *)context->custom;
    return bridge ? [bridge handleServerFormatListResponse:response] : CHANNEL_RC_OK;
}

static UINT telefuku_cliprdr_server_format_data_request(CliprdrClientContext *context, const CLIPRDR_FORMAT_DATA_REQUEST *request) {
    TeleFukuClipboardBridge *bridge = (__bridge TeleFukuClipboardBridge *)context->custom;
    return bridge ? [bridge handleServerFormatDataRequest:request] : CHANNEL_RC_OK;
}

static UINT telefuku_cliprdr_server_format_data_response(CliprdrClientContext *context, const CLIPRDR_FORMAT_DATA_RESPONSE *response) {
    TeleFukuClipboardBridge *bridge = (__bridge TeleFukuClipboardBridge *)context->custom;
    return bridge ? [bridge handleServerFormatDataResponse:response] : CHANNEL_RC_OK;
}

static UINT telefuku_cliprdr_server_file_contents_request(CliprdrClientContext *context, const CLIPRDR_FILE_CONTENTS_REQUEST *request) {
    TeleFukuClipboardBridge *bridge = (__bridge TeleFukuClipboardBridge *)context->custom;
    return bridge ? [bridge handleServerFileContentsRequest:request] : CHANNEL_RC_OK;
}

static UINT telefuku_cliprdr_server_file_contents_response(CliprdrClientContext *context, const CLIPRDR_FILE_CONTENTS_RESPONSE *response) {
    TeleFukuClipboardBridge *bridge = (__bridge TeleFukuClipboardBridge *)context->custom;
    return bridge ? [bridge handleServerFileContentsResponse:response] : CHANNEL_RC_OK;
}

static NSString *utf16le_wchar_to_nsstring(const WCHAR *wstr, size_t maxChars) {
    size_t len = 0;
    while (len < maxChars && wstr[len] != 0) {
        len++;
    }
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
        _suppressNextLocalChange = NO;
        _requestedFormatId = 0;
        _remoteHtmlFormatId = 0;
        _remoteRtfFormatId = 0;
        _remotePngFormatId = 0;
        _remoteFileGroupFormatId = 0;
        _serverSupportsFileClip = YES;
        _currentDownloadFP = NULL;
        _nextStreamId = 1;
        _activeStreamId = 0;
        _isDownloading = NO;
        _lastUploadedIndex = UINT32_MAX;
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

+ (nullable NSString *)sanitizedRelativePathFromWindowsPath:(NSString *)windowsPath {
    if (windowsPath.length == 0) return nil;
    // Reject embedded NUL bytes to prevent C-string truncation path traversal (e.g. "sub/..\0foo")
    if ([windowsPath rangeOfString:@"\0" options:NSLiteralSearch].location != NSNotFound) {
        return nil;
    }
    NSString *normalized = [windowsPath stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    // Strip drive prefixes like "C:" or leading slashes
    if (normalized.length >= 2 && [normalized characterAtIndex:1] == ':') {
        normalized = [normalized substringFromIndex:2];
    }
    NSArray<NSString *> *parts = [normalized componentsSeparatedByString:@"/"];
    NSMutableArray<NSString *> *safeParts = [NSMutableArray array];
    for (NSString *part in parts) {
        if (part.length == 0 || [part isEqualToString:@"."]) continue;
        if ([part isEqualToString:@".."]) {
            return nil; // Reject path traversal outright
        }
        [safeParts addObject:part];
    }
    if (safeParts.count == 0) return nil;
    return [safeParts componentsJoinedByString:@"/"];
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
    _outgoingFiles.clear();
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
    dispatch_source_set_event_handler(_pollTimer, ^{
        [weakSelf checkLocalPasteboardChange];
    });
    dispatch_resume(_pollTimer);
}

- (void)checkLocalPasteboardChange {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSInteger currentCount = pb.changeCount;
    if (currentCount == _lastChangeCount) {
        return;
    }
    _lastChangeCount = currentCount;
    if (_suppressNextLocalChange) {
        _suppressNextLocalChange = NO;
        return;
    }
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
            NSDictionary *attrs = [fm attributesOfItemAtPath:rootPath error:nil];
            uint64_t size = [attrs[NSFileSize] unsignedLongLongValue];
            OutgoingFileEntry entry;
            entry.localPath = rootPath.UTF8String;
            entry.relativeWinPath = rootName.UTF8String;
            entry.fileSize = size;
            entry.isDirectory = NO;
            entries.push_back(std::move(entry));
            totalBytes += size;
        } else {
            // Add directory descriptor itself first
            OutgoingFileEntry dirEntry;
            dirEntry.localPath = rootPath.UTF8String;
            dirEntry.relativeWinPath = rootName.UTF8String;
            dirEntry.fileSize = 0;
            dirEntry.isDirectory = YES;
            entries.push_back(std::move(dirEntry));

            NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:url
                                                  includingPropertiesForKeys:@[NSURLIsDirectoryKey, NSURLFileSizeKey]
                                                                     options:0
                                                                errorHandler:nil];
            for (NSURL *childURL in enumerator) {
                NSString *childPath = childURL.path;
                if (![childPath hasPrefix:rootPath]) continue;
                NSString *subRel = [childPath substringFromIndex:rootPath.length];
                while ([subRel hasPrefix:@"/"]) {
                    subRel = [subRel substringFromIndex:1];
                }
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

                OutgoingFileEntry childEntry;
                childEntry.localPath = childPath.UTF8String;
                childEntry.relativeWinPath = winRel.UTF8String;
                childEntry.fileSize = childSize;
                childEntry.isDirectory = childIsDir;
                entries.push_back(std::move(childEntry));
                totalBytes += childSize;
            }
        }
    }

    return !entries.empty();
}

- (BOOL)stageOutgoingFileURLs:(NSArray<NSURL *> *)urls {
    if (urls.count == 0) return NO;

    std::vector<OutgoingFileEntry> entries;
    uint64_t totalBytes = 0;
    if (![self collectOutgoingFilesFromURLs:urls intoEntries:entries totalBytes:totalBytes]) {
        return NO;
    }

    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr || !_cliprdr->ClientFormatList) return NO;

    _outgoingFiles = std::move(entries);
    _outgoingTotalBytes = totalBytes;
    _outgoingSentBytes = 0;
    _outgoingCompletedFiles = 0;
    _lastUploadedIndex = UINT32_MAX;

    CLIPRDR_FORMAT fileFmt = {};
    fileFmt.formatId = _localFileGroupFormatId;
    fileFmt.formatName = (char *)"FileGroupDescriptorW";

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
                                         error:nil];
    return YES;
}

- (void)sendLocalFormatList {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSArray<NSPasteboardType> *types = pb.types ?: @[];

    // Check if user copied files/folders in macOS Finder (⌘C)
    NSArray<NSURL *> *fileURLs = [pb readObjectsForClasses:@[[NSURL class]]
                                                   options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];

    std::vector<OutgoingFileEntry> stagedEntries;
    uint64_t stagedTotalBytes = 0;
    BOOL hasFiles = (fileURLs.count > 0) && [self collectOutgoingFilesFromURLs:fileURLs intoEntries:stagedEntries totalBytes:stagedTotalBytes];

    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr || !_cliprdr->ClientFormatList) return;

    std::vector<CLIPRDR_FORMAT> formats;

    if (hasFiles && _serverSupportsFileClip) {
        _outgoingFiles = std::move(stagedEntries);
        _outgoingTotalBytes = stagedTotalBytes;
        _outgoingSentBytes = 0;
        _outgoingCompletedFiles = 0;
        _lastUploadedIndex = UINT32_MAX;

        CLIPRDR_FORMAT fileFmt = {};
        fileFmt.formatId = _localFileGroupFormatId;
        fileFmt.formatName = (char *)"FileGroupDescriptorW";
        formats.push_back(fileFmt);
    }

    if ([types containsObject:NSPasteboardTypeString]) {
        CLIPRDR_FORMAT unicodeFmt = {};
        unicodeFmt.formatId = CF_UNICODETEXT;
        unicodeFmt.formatName = NULL;
        formats.push_back(unicodeFmt);

        CLIPRDR_FORMAT textFmt = {};
        textFmt.formatId = CF_TEXT;
        textFmt.formatName = NULL;
        formats.push_back(textFmt);
    }

    if ([types containsObject:NSPasteboardTypeRTF]) {
        CLIPRDR_FORMAT rtfFmt = {};
        rtfFmt.formatId = ClipboardRegisterFormat(_systemClipboard, "Rich Text Format");
        rtfFmt.formatName = (char *)"Rich Text Format";
        formats.push_back(rtfFmt);
    }

    if ([types containsObject:NSPasteboardTypeHTML]) {
        CLIPRDR_FORMAT htmlFmt = {};
        htmlFmt.formatId = ClipboardRegisterFormat(_systemClipboard, "HTML Format");
        htmlFmt.formatName = (char *)"HTML Format";
        formats.push_back(htmlFmt);
    }

    if (!hasFiles && ([types containsObject:NSPasteboardTypePNG] || [types containsObject:NSPasteboardTypeTIFF])) {
        CLIPRDR_FORMAT pngFmt = {};
        pngFmt.formatId = ClipboardRegisterFormat(_systemClipboard, "PNG");
        pngFmt.formatName = (char *)"PNG";
        formats.push_back(pngFmt);

        CLIPRDR_FORMAT dibFmt = {};
        dibFmt.formatId = CF_DIB;
        dibFmt.formatName = NULL;
        formats.push_back(dibFmt);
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

    dispatch_async(dispatch_get_main_queue(), ^{
        [self sendLocalFormatList];
    });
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

    uint32_t bestFormat = 0;
    _remoteHtmlFormatId = 0;
    _remoteRtfFormatId = 0;
    _remotePngFormatId = 0;
    _remoteFileGroupFormatId = 0;

    BOOL hasUnicodeText = NO;
    BOOL hasDib = NO;

    for (UINT32 i = 0; i < formatList->numFormats; i++) {
        const CLIPRDR_FORMAT &fmt = formatList->formats[i];
        if (fmt.formatId == CF_UNICODETEXT) {
            hasUnicodeText = YES;
        } else if (fmt.formatId == CF_DIB) {
            hasDib = YES;
        } else if (fmt.formatName) {
            if (strcasecmp(fmt.formatName, "FileGroupDescriptorW") == 0) {
                _remoteFileGroupFormatId = fmt.formatId;
            } else if (strcasecmp(fmt.formatName, "PNG") == 0) {
                _remotePngFormatId = fmt.formatId;
            } else if (strcasecmp(fmt.formatName, "HTML Format") == 0) {
                _remoteHtmlFormatId = fmt.formatId;
            } else if (strcasecmp(fmt.formatName, "Rich Text Format") == 0) {
                _remoteRtfFormatId = fmt.formatId;
            }
        }
    }

    // Prioritize Windows file list (Ctrl+C on files in Windows Explorer!)
    if (_remoteFileGroupFormatId != 0) {
        bestFormat = _remoteFileGroupFormatId;
    } else if (_remotePngFormatId != 0 && !hasUnicodeText) {
        bestFormat = _remotePngFormatId;
    } else if (hasDib && !hasUnicodeText) {
        bestFormat = CF_DIB;
    } else if (hasUnicodeText) {
        bestFormat = CF_UNICODETEXT;
    } else if (_remoteRtfFormatId != 0) {
        bestFormat = _remoteRtfFormatId;
    } else if (_remoteHtmlFormatId != 0) {
        bestFormat = _remoteHtmlFormatId;
    }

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

    // 1. Handle outgoing FileGroupDescriptorW (macOS -> Windows)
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
                if (utf16.bytes && copyBytes > 0) {
                    memcpy(fd.cFileName, utf16.bytes, copyBytes);
                }
                descriptors.push_back(fd);
            }

            BYTE *serialized = NULL;
            UINT32 serializedLen = 0;
            UINT status = cliprdr_serialize_file_list_ex(
                CB_STREAM_FILECLIP_ENABLED,
                descriptors.data(),
                (UINT32)descriptors.size(),
                &serialized,
                &serializedLen
            );

            CLIPRDR_FORMAT_DATA_RESPONSE resp = {};
            resp.common.msgType = CB_FORMAT_DATA_RESPONSE;
            if (status == CHANNEL_RC_OK && serialized && serializedLen > 0) {
                resp.common.msgFlags = CB_RESPONSE_OK;
                resp.common.dataLen = serializedLen;
                resp.requestedFormatData = serialized;
            } else {
                resp.common.msgFlags = CB_RESPONSE_FAIL;
                resp.common.dataLen = 0;
                resp.requestedFormatData = NULL;
            }

            UINT rc = (_cliprdr && _cliprdr->ClientFormatDataResponse)
                ? _cliprdr->ClientFormatDataResponse(_cliprdr, &resp)
                : CHANNEL_RC_OK;
            free(serialized);
            return rc;
        }
    }

    // 2. Handle standard text/RTF/HTML/image formats from macOS NSPasteboard
    __block NSData *payload = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (formatId == CF_UNICODETEXT) {
            NSString *str = [pb stringForType:NSPasteboardTypeString];
            if (str) {
                NSString *crlf = [str stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"];
                NSMutableData *utf16 = [[crlf dataUsingEncoding:NSUTF16LittleEndianStringEncoding] mutableCopy];
                uint16_t nul = 0;
                [utf16 appendBytes:&nul length:sizeof(nul)];
                payload = utf16;
            }
        } else if (formatId == CF_TEXT) {
            NSString *str = [pb stringForType:NSPasteboardTypeString];
            if (str) {
                NSString *crlf = [str stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"];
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
                    UINT32 cfHtmlId = ClipboardGetFormatId(self->_systemClipboard, "HTML Format");
                    void *converted = ClipboardGetData(self->_systemClipboard, cfHtmlId, &outSize);
                    if (converted && outSize > 0) {
                        payload = [NSData dataWithBytes:converted length:outSize];
                        free(converted);
                    }
                }
            }
        } else if (formatId == ClipboardGetFormatId(self->_systemClipboard, "PNG")) {
            NSData *png = [pb dataForType:NSPasteboardTypePNG];
            if (!png) {
                NSData *tiff = [pb dataForType:NSPasteboardTypeTIFF];
                if (tiff) {
                    NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:tiff];
                    png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                }
            }
            payload = png;
        } else if (formatId == CF_DIB) {
            NSData *imgData = [pb dataForType:NSPasteboardTypeTIFF] ?: [pb dataForType:NSPasteboardTypePNG];
            if (imgData) {
                NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:imgData];
                NSData *bmp = [rep representationUsingType:NSBitmapImageFileTypeBMP properties:@{}];
                if (bmp.length > 14) {
                    payload = [bmp subdataWithRange:NSMakeRange(14, bmp.length - 14)];
                }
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
        resp.common.dataLen = 0;
        resp.requestedFormatData = NULL;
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

        FILE *fp = fopen(entry.localPath.c_str(), "rb");
        if (!fp) {
            resp.common.msgFlags = CB_RESPONSE_FAIL;
            return _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);
        }

        std::vector<uint8_t> buf(toRead);
        size_t bytesRead = 0;
        if (fseeko(fp, (off_t)offset, SEEK_SET) == 0 && toRead > 0) {
            bytesRead = fread(buf.data(), 1, toRead, fp);
        }
        fclose(fp);

        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.cbRequested = (UINT32)bytesRead;
        resp.requestedData = bytesRead > 0 ? buf.data() : NULL;
        UINT rc = _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);

        _outgoingSentBytes = MIN(_outgoingTotalBytes, _outgoingSentBytes + bytesRead);
        BOOL finishedThisFile = (offset + bytesRead >= entry.fileSize);
        if (finishedThisFile && _lastUploadedIndex != request->listIndex) {
            _lastUploadedIndex = request->listIndex;
            _outgoingCompletedFiles += 1;
        }
        BOOL allDone = (_outgoingSentBytes >= _outgoingTotalBytes && _outgoingTotalBytes > 0);
        NSString *fname = [[NSString stringWithUTF8String:entry.relativeWinPath.c_str()] lastPathComponent] ?: @"檔案";

        [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionUpload
                                            active:!allDone
                                          fileName:allDone ? @"傳送完成" : fname
                                         completed:_outgoingCompletedFiles
                                             total:(NSInteger)_outgoingFiles.size()
                                             bytes:_outgoingSentBytes
                                        totalBytes:_outgoingTotalBytes
                                             error:nil];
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

    // 1. Incoming FileGroupDescriptorW (Windows -> macOS!)
    if (_requestedFormatId == _remoteFileGroupFormatId && _remoteFileGroupFormatId != 0) {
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

    // 2. Standard text / RTF / HTML / bitmap clipboard
    NSData *rawData = [NSData dataWithBytes:response->requestedFormatData length:response->common.dataLen];
    uint32_t fmtId = _requestedFormatId;
    uint32_t rtfId = _remoteRtfFormatId;
    uint32_t htmlId = _remoteHtmlFormatId;
    uint32_t pngId = _remotePngFormatId;

    dispatch_async(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        self->_suppressNextLocalChange = YES;
        [pb clearContents];

        if (fmtId == CF_UNICODETEXT) {
            NSString *str = [[NSString alloc] initWithData:rawData encoding:NSUTF16LittleEndianStringEncoding];
            str = [str stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\0"]];
            str = [str stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
            if (str) {
                [pb setString:str forType:NSPasteboardTypeString];
            }
        } else if (fmtId == rtfId && rtfId != 0) {
            [pb setData:rawData forType:NSPasteboardTypeRTF];
        } else if (fmtId == htmlId && htmlId != 0) {
            [pb setData:rawData forType:NSPasteboardTypeHTML];
        } else if (fmtId == pngId && pngId != 0) {
            [pb setData:rawData forType:NSPasteboardTypePNG];
        } else if (fmtId == CF_DIB && rawData.length >= 40) {
            uint32_t fileSize = (uint32_t)(14 + rawData.length);
            uint32_t headerSize = 0;
            [rawData getBytes:&headerSize length:sizeof(uint32_t)];
            uint32_t pixelOffset = 14 + headerSize;
            uint8_t bmpHeader[14] = {'B', 'M', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
            memcpy(&bmpHeader[2], &fileSize, 4);
            memcpy(&bmpHeader[10], &pixelOffset, 4);
            NSMutableData *bmpData = [NSMutableData dataWithBytes:bmpHeader length:14];
            [bmpData appendData:rawData];
            NSImage *img = [[NSImage alloc] initWithData:bmpData];
            if (img) {
                [pb writeObjects:@[img]];
            }
        }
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
    if (![fm createDirectoryAtURL:batchURL withIntermediateDirectories:YES attributes:nil error:nil]) {
        return;
    }

    NSString *standardizedBatchPath = batchURL.URLByStandardizingPath.path;
    NSString *standardizedBatchPrefix = [standardizedBatchPath hasSuffix:@"/"]
        ? standardizedBatchPath
        : [standardizedBatchPath stringByAppendingString:@"/"];
    _incomingBatchDir = standardizedBatchPath;
    _incomingTopLevelURLs = [NSMutableArray array];
    NSMutableSet<NSString *> *seenTopLevel = [NSMutableSet set];
    _incomingTotalBytes = 0;
    _incomingReceivedBytes = 0;
    _incomingCompletedCount = 0;

    for (UINT32 i = 0; i < count; i++) {
        const FILEDESCRIPTORW &fd = descriptors[i];
        NSString *rawWinName = utf16le_wchar_to_nsstring(fd.cFileName, 260);
        NSString *safeRel = [TeleFukuClipboardBridge sanitizedRelativePathFromWindowsPath:rawWinName];
        if (!safeRel) continue;

        NSURL *destURL = [batchURL URLByAppendingPathComponent:safeRel];
        NSString *stdDestPath = destURL.URLByStandardizingPath.path;
        // Double-check strict containment inside batch directory (with trailing slash to prevent sibling-prefix bypass)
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

        // Ensure parent directory exists
        [fm createDirectoryAtURL:[destURL URLByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];

        uint64_t size = 0;
        BOOL hasKnownSize = (fd.dwFlags & FD_FILESIZE) != 0;
        if (hasKnownSize) {
            size = ((uint64_t)fd.nFileSizeHigh << 32) | (uint64_t)fd.nFileSizeLow;
        }

        IncomingFileEntry entry;
        entry.listIndex = i;
        entry.localPath = stdDestPath.UTF8String;
        entry.displayName = safeRel.lastPathComponent.UTF8String;
        entry.expectedSize = size;
        entry.hasKnownSize = hasKnownSize;
        entry.isDirectory = NO;
        _incomingFiles.push_back(std::move(entry));
        _incomingTotalBytes += size;
    }

    if (_incomingFiles.empty()) {
        // Only empty directories were copied — publish immediately!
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
                                         error:nil];

    // Always request exact FILECONTENTS_SIZE first per MS-RDPECLIP spec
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
    if (!_isDownloading || !_cliprdr || !_cliprdr->ClientFileContentsRequest) return;
    if (_currentDownloadPos >= _incomingFiles.size()) return;

    const IncomingFileEntry &entry = _incomingFiles[_currentDownloadPos];
    if (_currentFileOffset >= _currentFileSize) {
        _incomingCompletedCount += 1;
        _currentDownloadPos += 1;
        [self requestNextIncomingFileLocked];
        return;
    }

    uint64_t remaining = _currentFileSize - _currentFileOffset;
    uint32_t chunk = (uint32_t)MIN((uint64_t)kFileDownloadChunkSize, remaining);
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
                                            active:NO
                                          fileName:@""
                                         completed:_incomingCompletedCount
                                             total:(NSInteger)_incomingFiles.size()
                                             bytes:_incomingReceivedBytes
                                        totalBytes:_incomingTotalBytes
                                             error:@"遠端主機拒絕或中斷檔案內容傳輸"];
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
            // Empty 0-byte file already created cleanly
            _incomingCompletedCount += 1;
            _currentDownloadPos += 1;
            [self requestNextIncomingFileLocked];
            return CHANNEL_RC_OK;
        }
        [self requestNextChunkLocked];
        return CHANNEL_RC_OK;
    }

    // Received FILECONTENTS_RANGE chunk
    if (response->cbRequested > 0 && response->requestedData && _currentDownloadFP) {
        fwrite(response->requestedData, 1, response->cbRequested, _currentDownloadFP);
        _currentFileOffset += response->cbRequested;
        _incomingReceivedBytes += response->cbRequested;
    } else if (response->cbRequested == 0) {
        // EOF reached early
        _currentFileOffset = _currentFileSize;
    }

    [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionDownload
                                        active:YES
                                      fileName:[NSString stringWithUTF8String:entry.displayName.c_str()] ?: @"檔案"
                                     completed:_incomingCompletedCount
                                         total:(NSInteger)_incomingFiles.size()
                                         bytes:_incomingReceivedBytes
                                    totalBytes:MAX(_incomingTotalBytes, _incomingReceivedBytes)
                                         error:nil];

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
                                        active:NO
                                      fileName:@"已完成下載"
                                     completed:total
                                         total:total
                                         bytes:totalBytes
                                    totalBytes:totalBytes
                                         error:nil];

    if (readyURLs.count == 0) return;

    id<TeleFukuClipboardBridgeDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        // Place real file URLs onto macOS NSPasteboard so ⌘V in Finder works immediately!
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        self->_suppressNextLocalChange = YES;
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
                                       error:(nullable NSString *)error {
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

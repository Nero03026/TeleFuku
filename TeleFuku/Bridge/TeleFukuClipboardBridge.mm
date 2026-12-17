#import "TeleFukuClipboardBridge.h"
#import <AppKit/AppKit.h>

#include <freerdp/client/cliprdr.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/utils/cliprdr_utils.h>
#include <winpr/clipboard.h>
#include <winpr/file.h>
#include <winpr/shell.h>
#include <winpr/wtypes.h>

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <memory>
#include <mutex>
#include <os/log.h>
#include <set>
#include <string>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <utility>
#include <vector>

static constexpr uint32_t kFileDownloadChunkSize = 1024 * 1024; // 1 MB chunks (4x fewer VPN RTTs)
static constexpr uint64_t kProgressEmitMinIntervalNs = 50ULL * 1000000ULL;
static constexpr size_t kMaxLockedUploadSnapshots = 16;
static constexpr uint32_t kWinDropEffectCopy = 1;
static constexpr uint64_t kMaxFileTimeUnixSec = 910692730085ULL; // max Unix sec before uint64 FILETIME wraps

static inline uint64_t clip_now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static inline uint64_t saturating_add_u64(uint64_t a, uint64_t b) { return (b > UINT64_MAX - a) ? UINT64_MAX : (a + b); }
static inline uint64_t unix_sec_to_filetime_u64(int64_t sec) {
    uint64_t clamped = (sec <= 0) ? 0ULL : MIN((uint64_t)sec, kMaxFileTimeUnixSec);
    return (clamped + 11644473600ULL) * 10000000ULL;
}
static inline FILETIME unix_sec_to_filetime(time_t sec) {
    uint64_t t = unix_sec_to_filetime_u64((int64_t)sec);
    return {(DWORD)(t & 0xFFFFFFFFULL), (DWORD)(t >> 32)};
}
static os_log_t telefuku_clip_log(void) {
    static os_log_t logger = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ logger = os_log_create("com.telefuku.client", "cliprdr"); });
    return logger;
}

/// Zero-alloc ASCII fast-path + NFC + surrogate-safe UTF-16LE encoder for FILEDESCRIPTORW.cFileName (<=259 WCHARs + NUL).
static size_t encode_descriptor_filename(const char *utf8, size_t utf8Len, WCHAR out[260]) {
    memset(out, 0, 260 * sizeof(WCHAR));
    if (!utf8 || utf8Len == 0) return 0;
    bool pureAscii = true;
    for (size_t i = 0; i < utf8Len; i++) if ((uint8_t)utf8[i] >= 0x80) { pureAscii = false; break; }
    if (pureAscii) {
        size_t n = MIN(utf8Len, (size_t)259);
        for (size_t i = 0; i < n; i++) out[i] = (WCHAR)(uint8_t)utf8[i];
        return n;
    }
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:utf8 length:utf8Len encoding:NSUTF8StringEncoding];
        if (str.length == 0) return 0;
        NSString *nfc = str.precomposedStringWithCanonicalMapping;
        NSUInteger len = MIN(nfc.length, (NSUInteger)259);
        [nfc getCharacters:out range:NSMakeRange(0, len)];
        if (len > 0 && out[len - 1] >= 0xD800 && out[len - 1] <= 0xDBFF) out[--len] = 0; // drop dangling high surrogate
        return (size_t)len;
    }
}

/// SIMD memchr/memcpy UTF-8 line-ending normalizer (0x0A/0x0D never appear in UTF-8 continuation bytes).
static NSString *normalize_line_endings(NSString *text, BOOL toCRLF) {
    if (text.length == 0) return @"";
    const char *src = CFStringGetCStringPtr((__bridge CFStringRef)text, kCFStringEncodingUTF8);
    NSData *owned = nil;
    size_t len = 0;
    if (src) {
        len = [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    } else {
        owned = [text dataUsingEncoding:NSUTF8StringEncoding];
        src = (const char *)owned.bytes;
        len = owned.length;
    }
    if (!src || len == 0) return @"";

    const char *end = src + len;
    const char *firstCR = (const char *)memchr(src, '\r', len);
    if (!toCRLF) {
        if (!firstCR) return text;
        std::string out;
        out.reserve(len);
        const char *p = src, *cr = firstCR;
        while (cr) {
            out.append(p, (size_t)(cr - p));
            out.push_back('\n');
            p = (cr + 1 < end && cr[1] == '\n') ? (cr + 2) : (cr + 1);
            cr = (p < end) ? (const char *)memchr(p, '\r', (size_t)(end - p)) : NULL;
        }
        if (p < end) out.append(p, (size_t)(end - p));
        return [[NSString alloc] initWithBytes:out.data() length:out.size() encoding:NSUTF8StringEncoding] ?: @"";
    }

    const char *firstLF = (const char *)memchr(src, '\n', len);
    if (!firstCR && !firstLF) return text;
    std::string out;
    out.reserve(len + len / 16 + 16);
    const char *p = src;
    if (!firstCR) {
        // Common macOS LF -> Windows CRLF fast path: pure SIMD memchr + memcpy
        const char *nl = firstLF;
        while (nl) {
            out.append(p, (size_t)(nl - p));
            out.append("\r\n", 2);
            p = nl + 1;
            nl = (p < end) ? (const char *)memchr(p, '\n', (size_t)(end - p)) : NULL;
        }
        if (p < end) out.append(p, (size_t)(end - p));
    } else {
        BOOL changed = NO;
        while (p < end) {
            const char *cr = (const char *)memchr(p, '\r', (size_t)(end - p));
            const char *nl = (const char *)memchr(p, '\n', (size_t)(end - p));
            const char *hit = (cr && nl) ? MIN(cr, nl) : (cr ?: nl);
            if (!hit) { out.append(p, (size_t)(end - p)); break; }
            out.append(p, (size_t)(hit - p));
            if (*hit == '\r') {
                if (hit + 1 < end && hit[1] == '\n') { p = hit + 2; }
                else { changed = YES; p = hit + 1; }
            } else {
                changed = YES;
                p = hit + 1;
            }
            out.append("\r\n", 2);
        }
        if (!changed) return text;
    }
    return [[NSString alloc] initWithBytes:out.data() length:out.size() encoding:NSUTF8StringEncoding] ?: @"";
}

/// Retains a macOS file URL and its security-scoped sandbox token for the batch lifetime (RAII).
@interface TeleFukuScopedURLAccess : NSObject
@property (nonatomic, strong, readonly) NSURL *url;
@property (nonatomic, assign, readonly) BOOL didStartAccessing;
- (instancetype)initWithURL:(NSURL *)url didStartAccessing:(BOOL)started;
@end
@implementation TeleFukuScopedURLAccess
- (instancetype)initWithURL:(NSURL *)url didStartAccessing:(BOOL)started {
    if ((self = [super init])) { _url = url; _didStartAccessing = started; }
    return self;
}
- (void)dealloc { if (_didStartAccessing) [_url stopAccessingSecurityScopedResource]; }
@end

struct OutgoingFileEntry {
    std::string localPath, relativeWinPath;
    uint64_t fileSize;
    time_t lastWriteTime;
    BOOL isDirectory;
};

struct OutgoingUploadBatch {
    std::vector<OutgoingFileEntry> files;
    std::vector<uint64_t> highWaterOffset;
    std::vector<bool> fileCompleted;
    NSArray<TeleFukuScopedURLAccess *> *scopedURLs;
    uint64_t totalBytes = 0, sentBytes = 0;
    NSInteger regularFileCount = 0, completedFiles = 0;
    BOOL completionEmitted = NO;
    NSInteger displayTotal() const { return MAX((NSInteger)1, regularFileCount > 0 ? regularFileCount : (NSInteger)files.size()); }
};

/// Monotonic, duplicate-read-immune, overflow-safe upload progress accounting.
static bool account_upload_chunk(OutgoingUploadBatch &b, uint32_t idx, uint64_t offset, uint64_t bytesRead, bool eofReached) {
    if (idx >= b.files.size() || b.files[idx].isDirectory) return false;
    const auto &entry = b.files[idx];
    bool finished = false;
    if (entry.fileSize == 0) {
        finished = true;
    } else if (offset < entry.fileSize) {
        uint64_t endOff = MIN(entry.fileSize, saturating_add_u64(offset, bytesRead));
        if (endOff > b.highWaterOffset[idx]) {
            b.sentBytes = saturating_add_u64(b.sentBytes, endOff - b.highWaterOffset[idx]);
            b.highWaterOffset[idx] = endOff;
        }
        finished = eofReached || (endOff >= entry.fileSize);
    }
    if (finished && !b.fileCompleted[idx]) { b.fileCompleted[idx] = true; b.completedFiles += 1; }
    return finished;
}

/// Pure POSIX recursive directory walker: zero per-file ObjC allocations, symlink-cycle safe via (st_dev, st_ino).
static void walk_directory_posix(const std::string &localDir, const std::string &winPrefix,
                                 OutgoingUploadBatch &batch, std::set<std::pair<dev_t, ino_t>> &visitedDirs) {
    DIR *dir = opendir(localDir.c_str());
    if (!dir) return;
    int dfd = dirfd(dir);
    std::string childLocal, childWin;
    childLocal.reserve(localDir.size() + 64);
    childWin.reserve(winPrefix.size() + 64);
    while (struct dirent *ent = readdir(dir)) {
        const char *name = ent->d_name;
        if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) continue;
        struct stat st = {};
        if (fstatat(dfd, name, &st, 0) != 0) continue;
        bool isDir = S_ISDIR(st.st_mode);
        if (!isDir && !S_ISREG(st.st_mode)) continue;

        childLocal.assign(localDir);
        if (childLocal.empty() || childLocal.back() != '/') childLocal.push_back('/');
        childLocal.append(name);
        childWin.assign(winPrefix); childWin.push_back('\\'); childWin.append(name);

        if (isDir) {
            if (!visitedDirs.insert({st.st_dev, st.st_ino}).second) continue;
            batch.files.push_back({childLocal, childWin, 0, st.st_mtimespec.tv_sec, YES});
            walk_directory_posix(childLocal, childWin, batch, visitedDirs);
        } else {
            uint64_t sz = (st.st_size > 0) ? (uint64_t)st.st_size : 0;
            batch.files.push_back({childLocal, childWin, sz, st.st_mtimespec.tv_sec, NO});
            batch.totalBytes = saturating_add_u64(batch.totalBytes, sz);
            batch.regularFileCount += 1;
        }
    }
    closedir(dir);
}

struct IncomingFileEntry {
    uint32_t listIndex;
    std::string localPath, displayName;
    uint64_t expectedSize;
    BOOL hasKnownSize;
};

@interface TeleFukuClipboardBridge () {
    CliprdrClientContext *_cliprdr;
    wClipboard *_systemClipboard;
    dispatch_source_t _pollTimer;
    NSInteger _lastChangeCount, _lastSandboxNoticeChangeCount;
    uint32_t _requestedFormatId, _remoteHtmlFormatId, _remoteRtfFormatId, _remotePngFormatId, _remoteFileGroupFormatId;
    uint32_t _localFileGroupFormatId, _localDropEffectFormatId;
    BOOL _serverSupportsFileClip, _serverSupportsHugeFiles, _awaitingOutgoingFileListAck;

    std::shared_ptr<OutgoingUploadBatch> _currentOutgoing;
    std::vector<std::pair<uint32_t, std::shared_ptr<OutgoingUploadBatch>>> _lockedUploads;
    const OutgoingUploadBatch *_activeUploadBatchPtr;
    uint32_t _activeUploadIndex;
    int _activeUploadFD;
    std::vector<uint8_t> _uploadScratchBuf;
    uint64_t _lastProgressEmitNs;

    std::vector<IncomingFileEntry> _incomingFiles;
    NSMutableArray<NSURL *> *_incomingTopLevelURLs;
    size_t _currentDownloadPos;
    uint64_t _currentFileOffset, _currentFileSize, _incomingTotalBytes, _incomingReceivedBytes;
    NSInteger _incomingCompletedCount;
    FILE *_currentDownloadFP;
    uint32_t _nextStreamId, _activeStreamId;
    BOOL _awaitingFileSize, _isDownloading;
    std::mutex _mutex;
}
- (UINT)handleMonitorReady:(const CLIPRDR_MONITOR_READY *)arg;
- (UINT)handleServerCapabilities:(const CLIPRDR_CAPABILITIES *)arg;
- (UINT)handleServerFormatList:(const CLIPRDR_FORMAT_LIST *)arg;
- (UINT)handleServerFormatListResponse:(const CLIPRDR_FORMAT_LIST_RESPONSE *)arg;
- (UINT)handleServerLockClipboardData:(const CLIPRDR_LOCK_CLIPBOARD_DATA *)arg;
- (UINT)handleServerUnlockClipboardData:(const CLIPRDR_UNLOCK_CLIPBOARD_DATA *)arg;
- (UINT)handleServerFormatDataRequest:(const CLIPRDR_FORMAT_DATA_REQUEST *)arg;
- (UINT)handleServerFormatDataResponse:(const CLIPRDR_FORMAT_DATA_RESPONSE *)arg;
- (UINT)handleServerFileContentsRequest:(const CLIPRDR_FILE_CONTENTS_REQUEST *)arg;
- (UINT)handleServerFileContentsResponse:(const CLIPRDR_FILE_CONTENTS_RESPONSE *)arg;
@end

#define CLIP_CB(fn, argType, sel) \
    static UINT fn(CliprdrClientContext *ctx, const argType *arg) { \
        TeleFukuClipboardBridge *b = (__bridge TeleFukuClipboardBridge *)ctx->custom; \
        return b ? [b sel arg] : CHANNEL_RC_OK; \
    }
CLIP_CB(telefuku_cliprdr_monitor_ready, CLIPRDR_MONITOR_READY, handleMonitorReady:)
CLIP_CB(telefuku_cliprdr_server_capabilities, CLIPRDR_CAPABILITIES, handleServerCapabilities:)
CLIP_CB(telefuku_cliprdr_server_format_list, CLIPRDR_FORMAT_LIST, handleServerFormatList:)
CLIP_CB(telefuku_cliprdr_server_format_list_response, CLIPRDR_FORMAT_LIST_RESPONSE, handleServerFormatListResponse:)
CLIP_CB(telefuku_cliprdr_server_lock_clipboard_data, CLIPRDR_LOCK_CLIPBOARD_DATA, handleServerLockClipboardData:)
CLIP_CB(telefuku_cliprdr_server_unlock_clipboard_data, CLIPRDR_UNLOCK_CLIPBOARD_DATA, handleServerUnlockClipboardData:)
CLIP_CB(telefuku_cliprdr_server_format_data_request, CLIPRDR_FORMAT_DATA_REQUEST, handleServerFormatDataRequest:)
CLIP_CB(telefuku_cliprdr_server_format_data_response, CLIPRDR_FORMAT_DATA_RESPONSE, handleServerFormatDataResponse:)
CLIP_CB(telefuku_cliprdr_server_file_contents_request, CLIPRDR_FILE_CONTENTS_REQUEST, handleServerFileContentsRequest:)
CLIP_CB(telefuku_cliprdr_server_file_contents_response, CLIPRDR_FILE_CONTENTS_RESPONSE, handleServerFileContentsResponse:)

static NSString *utf16le_wchar_to_nsstring(const WCHAR *wstr, size_t maxChars) {
    size_t len = 0;
    while (len < maxChars && wstr[len] != 0) len++;
    return len ? ([[NSString alloc] initWithBytes:wstr length:len * sizeof(WCHAR) encoding:NSUTF16LittleEndianStringEncoding] ?: @"") : @"";
}

@implementation TeleFukuClipboardBridge

- (instancetype)init {
    if ((self = [super init])) {
        _systemClipboard = ClipboardCreate();
        _localFileGroupFormatId = ClipboardRegisterFormat(_systemClipboard, "FileGroupDescriptorW");
        _localDropEffectFormatId = ClipboardRegisterFormat(_systemClipboard, "Preferred DropEffect");
        _lastChangeCount = [NSPasteboard generalPasteboard].changeCount;
        _lastSandboxNoticeChangeCount = NSNotFound;
        _serverSupportsFileClip = YES;
        _nextStreamId = 1;
        _activeUploadIndex = UINT32_MAX;
        _activeUploadFD = -1;
    }
    return self;
}
- (void)dealloc { [self detach]; if (_systemClipboard) { ClipboardDestroy(_systemClipboard); _systemClipboard = NULL; } }
- (BOOL)isChannelAttached { std::lock_guard<std::mutex> lock(_mutex); return _cliprdr != NULL; }
- (BOOL)serverSupportsFileClip { std::lock_guard<std::mutex> lock(_mutex); return _serverSupportsFileClip; }

// MARK: - Pure Helpers & Property-Test Hooks

+ (uint64_t)windowsFileTimeFromUnixSeconds:(int64_t)unixSeconds { return unix_sec_to_filetime_u64(unixSeconds); }
+ (uint64_t)saturatingAddU64:(uint64_t)a with:(uint64_t)b { return saturating_add_u64(a, b); }
+ (NSString *)normalizeToMacLF:(NSString *)text { return normalize_line_endings(text, NO); }
+ (NSString *)normalizeToWindowsCRLF:(NSString *)text { return normalize_line_endings(text, YES); }

+ (NSData *)encodeFileDescriptorNameUTF16LE:(NSString *)windowsRelativePath {
    WCHAR buf[260];
    if (const char *ascii = CFStringGetCStringPtr((__bridge CFStringRef)windowsRelativePath, kCFStringEncodingASCII)) {
        size_t n = MIN(strlen(ascii), (size_t)259);
        for (size_t i = 0; i < n; i++) buf[i] = (WCHAR)(uint8_t)ascii[i];
        buf[n] = 0;
        return [NSData dataWithBytes:buf length:(n + 1) * sizeof(WCHAR)];
    }
    const char *utf8 = windowsRelativePath.UTF8String ?: "";
    size_t count = encode_descriptor_filename(utf8, strlen(utf8), buf);
    return [NSData dataWithBytes:buf length:(count + 1) * sizeof(WCHAR)];
}

+ (nullable NSString *)sanitizedRelativePathFromWindowsPath:(NSString *)windowsPath {
    NSUInteger len = windowsPath.length;
    if (len == 0) return nil;
    for (NSUInteger i = 0; i < len; i++) {
        unichar ch = [windowsPath characterAtIndex:i];
        if (ch < 0x20 || (ch >= 0x7F && ch <= 0x9F) || (ch >= 0x202A && ch <= 0x202E) || (ch >= 0x2066 && ch <= 0x2069)) return nil;
    }
    NSString *norm = [windowsPath stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    if ([norm hasPrefix:@"//?/"] || [norm hasPrefix:@"//./"]) norm = [norm substringFromIndex:4];
    if (norm.length >= 2 && [norm characterAtIndex:1] == ':') {
        unichar d = [norm characterAtIndex:0];
        if (!((d >= 'A' && d <= 'Z') || (d >= 'a' && d <= 'z'))) return nil;
        norm = [norm substringFromIndex:2];
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *p in [norm componentsSeparatedByString:@"/"]) {
        if (p.length == 0 || [p isEqualToString:@"."]) continue;
        if ([p isEqualToString:@".."] || [p rangeOfString:@":" options:NSLiteralSearch].location != NSNotFound) return nil;
        [parts addObject:p];
    }
    return parts.count > 0 ? [parts componentsJoinedByString:@"/"] : nil;
}

+ (std::shared_ptr<OutgoingUploadBatch>)collectOutgoingBatchFromURLs:(NSArray<NSURL *> *)urls
                                                        errorMessage:(NSString * _Nullable * _Nullable)errorOut
                                                       sandboxDenied:(BOOL * _Nullable)sandboxDeniedOut {
    auto batch = std::make_shared<OutgoingUploadBatch>();
    NSMutableArray<TeleFukuScopedURLAccess *> *scopedURLs = [NSMutableArray arrayWithCapacity:urls.count];
    std::set<std::pair<dev_t, ino_t>> visitedDirs;
    BOOL sawDenied = NO;
    NSString *firstErr = nil;

    for (NSURL *rawURL in urls) {
        if (!rawURL.isFileURL) continue;
        TeleFukuScopedURLAccess *scoped = [[TeleFukuScopedURLAccess alloc] initWithURL:rawURL didStartAccessing:[rawURL startAccessingSecurityScopedResource]];
        NSURL *pathURL = rawURL.filePathURL ?: rawURL;
        NSString *rootPath = (pathURL.URLByStandardizingPath ?: pathURL).path;
        if (rootPath.length == 0) { if (!firstErr) firstErr = @"無法解析檔案路徑。"; continue; }

        struct stat st = {};
        if (stat(rootPath.UTF8String, &st) != 0) {
            int err = errno;
            if (err == EACCES || err == EPERM) {
                sawDenied = YES;
                if (!firstErr) firstErr = [NSString stringWithFormat:@"沒有權限讀取「%@」（macOS 沙盒限制）。", rootPath.lastPathComponent];
            } else if (!firstErr) {
                firstErr = [NSString stringWithFormat:@"無法存取「%@」（%s）。", rootPath.lastPathComponent, strerror(err)];
            }
            continue;
        }
        bool isDir = S_ISDIR(st.st_mode);
        if (!isDir && access(rootPath.UTF8String, R_OK) != 0) {
            sawDenied = YES;
            if (!firstErr) firstErr = [NSString stringWithFormat:@"沒有權限讀取「%@」。", rootPath.lastPathComponent];
            continue;
        }
        NSString *rootName = rootPath.lastPathComponent;
        if (rootName.length == 0) continue;

        [scopedURLs addObject:scoped];
        std::string rootStr(rootPath.UTF8String), nameStr(rootName.UTF8String);
        if (!isDir) {
            uint64_t sz = (st.st_size > 0) ? (uint64_t)st.st_size : 0;
            batch->files.push_back({rootStr, nameStr, sz, st.st_mtimespec.tv_sec, NO});
            batch->totalBytes = saturating_add_u64(batch->totalBytes, sz);
            batch->regularFileCount += 1;
        } else {
            visitedDirs.insert({st.st_dev, st.st_ino});
            batch->files.push_back({rootStr, nameStr, 0, st.st_mtimespec.tv_sec, YES});
            walk_directory_posix(rootStr, nameStr, *batch, visitedDirs);
        }
    }
    if (sandboxDeniedOut) *sandboxDeniedOut = sawDenied;
    if (batch->files.empty()) { if (errorOut) *errorOut = firstErr ?: @"找不到可讀取的檔案。"; return nullptr; }
    batch->highWaterOffset.assign(batch->files.size(), 0);
    batch->fileCompleted.assign(batch->files.size(), false);
    batch->scopedURLs = [scopedURLs copy];
    return batch;
}

+ (NSArray<NSDictionary<NSString *, id> *> *)collectOutgoingMetadataFromURLs:(NSArray<NSURL *> *)urls
                                                                      error:(NSString * _Nullable * _Nullable)errorOut {
    auto batch = [self collectOutgoingBatchFromURLs:urls errorMessage:errorOut sandboxDenied:nil];
    if (!batch) return @[];
    NSMutableArray<NSDictionary<NSString *, id> *> *res = [NSMutableArray arrayWithCapacity:batch->files.size()];
    for (const auto &e : batch->files) {
        [res addObject:@{@"relativeWinPath": [NSString stringWithUTF8String:e.relativeWinPath.c_str()] ?: @"",
                         @"fileSize": @(e.fileSize), @"isDirectory": @(e.isDirectory)}];
    }
    return res;
}

+ (NSDictionary<NSString *, NSNumber *> *)simulateUploadSequenceFileSizes:(NSArray<NSNumber *> *)fileSizes
                                                            isDirectories:(NSArray<NSNumber *> *)isDirs
                                                            chunkRequests:(NSArray<NSArray<NSNumber *> *> *)chunks {
    OutgoingUploadBatch b;
    for (NSUInteger i = 0, n = MIN(fileSizes.count, isDirs.count); i < n; i++) {
        BOOL dir = isDirs[i].boolValue;
        uint64_t sz = dir ? 0 : fileSizes[i].unsignedLongLongValue;
        b.files.push_back({"", "", sz, 0, dir});
        b.totalBytes = saturating_add_u64(b.totalBytes, sz);
        if (!dir) b.regularFileCount += 1;
    }
    b.highWaterOffset.assign(b.files.size(), 0);
    b.fileCompleted.assign(b.files.size(), false);
    NSInteger emits = 0;
    for (NSArray<NSNumber *> *req in chunks) {
        if (req.count < 4) continue;
        account_upload_chunk(b, req[0].unsignedIntValue, req[1].unsignedLongLongValue, req[2].unsignedLongLongValue, req[3].boolValue);
        if (((b.regularFileCount == 0) || (b.completedFiles >= b.regularFileCount)) && !b.completionEmitted) {
            b.completionEmitted = YES; emits += 1;
        }
    }
    BOOL allDone = (b.regularFileCount == 0) || (b.completedFiles >= b.regularFileCount);
    return @{@"sentBytes": @(b.sentBytes), @"totalBytes": @(b.totalBytes), @"completedFiles": @(b.completedFiles),
             @"regularFileCount": @(b.regularFileCount), @"allDone": @(allDone), @"completionEmitCount": @(emits)};
}

// MARK: - Channel Lifecycle & Polling

- (void)closeActiveUploadFileLocked {
    if (_activeUploadFD >= 0) { close(_activeUploadFD); _activeUploadFD = -1; }
    _activeUploadBatchPtr = NULL; _activeUploadIndex = UINT32_MAX;
}

- (void)attachToCliprdrContext:(CliprdrClientContext *)context {
    std::lock_guard<std::mutex> lock(_mutex);
    _cliprdr = context;
    if (!_cliprdr) return;
    _serverSupportsFileClip = YES; _serverSupportsHugeFiles = NO; _awaitingOutgoingFileListAck = NO;
    _lastSandboxNoticeChangeCount = NSNotFound;

    _cliprdr->custom = (__bridge void *)self;
    _cliprdr->MonitorReady = telefuku_cliprdr_monitor_ready;
    _cliprdr->ServerCapabilities = telefuku_cliprdr_server_capabilities;
    _cliprdr->ServerFormatList = telefuku_cliprdr_server_format_list;
    _cliprdr->ServerFormatListResponse = telefuku_cliprdr_server_format_list_response;
    _cliprdr->ServerLockClipboardData = telefuku_cliprdr_server_lock_clipboard_data;
    _cliprdr->ServerUnlockClipboardData = telefuku_cliprdr_server_unlock_clipboard_data;
    _cliprdr->ServerFormatDataRequest = telefuku_cliprdr_server_format_data_request;
    _cliprdr->ServerFormatDataResponse = telefuku_cliprdr_server_format_data_response;
    _cliprdr->ServerFileContentsRequest = telefuku_cliprdr_server_file_contents_request;
    _cliprdr->ServerFileContentsResponse = telefuku_cliprdr_server_file_contents_response;

    if (_pollTimer) { dispatch_source_cancel(_pollTimer); _pollTimer = nil; }
    __weak TeleFukuClipboardBridge *weakSelf = self;
    _pollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_pollTimer, dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), 400 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_pollTimer, ^{ [weakSelf checkLocalPasteboardChange]; });
    dispatch_resume(_pollTimer);
}

- (void)detach {
    std::lock_guard<std::mutex> lock(_mutex);
    [self abortIncomingDownloadLocked];
    [self closeActiveUploadFileLocked];
    _currentOutgoing.reset(); _lockedUploads.clear(); _uploadScratchBuf.clear();
    _awaitingOutgoingFileListAck = NO;
    if (_pollTimer) { dispatch_source_cancel(_pollTimer); _pollTimer = nil; }
    if (_cliprdr) { _cliprdr->custom = NULL; _cliprdr = NULL; }
}

- (void)checkLocalPasteboardChange {
    NSInteger c = [NSPasteboard generalPasteboard].changeCount;
    if (c == _lastChangeCount) return;
    _lastChangeCount = c;
    [self sendLocalFormatList];
}

// MARK: - Outgoing Staging & Local Format List

- (BOOL)stageOutgoingFileURLs:(NSArray<NSURL *> *)urls error:(NSString * _Nullable * _Nullable)errorOut {
    if (urls.count == 0) { if (errorOut) *errorOut = @"未選取任何檔案。"; return NO; }
    {
        std::lock_guard<std::mutex> lock(_mutex);
        if (!_cliprdr || !_cliprdr->ClientFormatList) {
            if (errorOut) *errorOut = @"遠端剪貼簿通道（cliprdr）尚未就緒，請確認連線設定檔已開啟「雙向剪貼簿同步」且遠端 Windows 未停用剪貼簿重新導向。";
            os_log_error(telefuku_clip_log(), "stageOutgoingFileURLs failed: cliprdr channel not attached");
            return NO;
        }
        if (!_serverSupportsFileClip) {
            if (errorOut) *errorOut = @"遠端 Windows 主機未啟用剪貼簿檔案傳輸（CB_STREAM_FILECLIP_ENABLED），請檢查群組原則或改用共享資料夾。";
            return NO;
        }
    }
    NSString *collectErr = nil;
    auto batch = [TeleFukuClipboardBridge collectOutgoingBatchFromURLs:urls errorMessage:&collectErr sandboxDenied:nil];
    if (!batch) { if (errorOut) *errorOut = collectErr ?: @"無法讀取選取的檔案。"; return NO; }
    if ([NSThread isMainThread]) _lastChangeCount = [NSPasteboard generalPasteboard].changeCount;

    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr || !_cliprdr->ClientFormatList) { if (errorOut) *errorOut = @"遠端剪貼簿通道已中斷。"; return NO; }
    if (_activeUploadBatchPtr == _currentOutgoing.get()) [self closeActiveUploadFileLocked];
    _currentOutgoing = batch; _lastProgressEmitNs = 0; _awaitingOutgoingFileListAck = YES;

    CLIPRDR_FORMAT formats[2] = {{_localFileGroupFormatId, (char *)"FileGroupDescriptorW"}, {_localDropEffectFormatId, (char *)"Preferred DropEffect"}};
    CLIPRDR_FORMAT_LIST list = {{CB_FORMAT_LIST, 0, 0}, 2, formats};
    UINT rc = _cliprdr->ClientFormatList(_cliprdr, &list);
    if (rc != CHANNEL_RC_OK) {
        _awaitingOutgoingFileListAck = NO;
        if (errorOut) *errorOut = [NSString stringWithFormat:@"傳送檔案格式清單至遠端失敗（錯誤碼 %u）。", rc];
        return NO;
    }
    [self emitUploadBatch:*batch active:YES name:[NSString stringWithFormat:@"準備傳送 %zu 個項目...", batch->files.size()] error:nil force:YES];
    return YES;
}

- (void)sendLocalFormatList {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSInteger changeCount = pb.changeCount;
    NSArray<NSPasteboardType> *types = pb.types ?: @[];
    NSArray<NSURL *> *fileURLs = [pb readObjectsForClasses:@[[NSURL class]] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];

    BOOL sandboxDenied = NO;
    auto staged = fileURLs.count > 0 ? [TeleFukuClipboardBridge collectOutgoingBatchFromURLs:fileURLs errorMessage:nil sandboxDenied:&sandboxDenied] : nullptr;
    BOOL hasFiles = (staged != nullptr);
    if (fileURLs.count > 0 && !hasFiles && sandboxDenied && _lastSandboxNoticeChangeCount != changeCount) {
        _lastSandboxNoticeChangeCount = changeCount;
        id<TeleFukuClipboardBridgeDelegate> d = self.delegate;
        if (d) dispatch_async(dispatch_get_main_queue(), ^{
            [d clipboardBridgeDidReportNotice:@"受 macOS 沙盒限制，無法直接讀取 ⌘C 複製的檔案；請將檔案拖曳進遠端畫面，或點工具列「傳檔」選擇檔案。"];
        });
    }

    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr || !_cliprdr->ClientFormatList) return;
    std::vector<CLIPRDR_FORMAT> formats;
    if (hasFiles && _serverSupportsFileClip) {
        if (_activeUploadBatchPtr == _currentOutgoing.get()) [self closeActiveUploadFileLocked];
        _currentOutgoing = staged; _lastProgressEmitNs = 0;
        formats.push_back({_localFileGroupFormatId, (char *)"FileGroupDescriptorW"});
        formats.push_back({_localDropEffectFormatId, (char *)"Preferred DropEffect"});
    }
    if ([types containsObject:NSPasteboardTypeString]) { formats.push_back({CF_UNICODETEXT, NULL}); formats.push_back({CF_TEXT, NULL}); }
    if ([types containsObject:NSPasteboardTypeRTF]) formats.push_back({ClipboardRegisterFormat(_systemClipboard, "Rich Text Format"), (char *)"Rich Text Format"});
    if ([types containsObject:NSPasteboardTypeHTML]) formats.push_back({ClipboardRegisterFormat(_systemClipboard, "HTML Format"), (char *)"HTML Format"});
    if (!hasFiles && ([types containsObject:NSPasteboardTypePNG] || [types containsObject:NSPasteboardTypeTIFF])) {
        formats.push_back({ClipboardRegisterFormat(_systemClipboard, "PNG"), (char *)"PNG"});
        formats.push_back({CF_DIB, NULL});
    }
    if (formats.empty()) return;
    _awaitingOutgoingFileListAck = NO;
    CLIPRDR_FORMAT_LIST list = {{CB_FORMAT_LIST, 0, 0}, (UINT32)formats.size(), formats.data()};
    _cliprdr->ClientFormatList(_cliprdr, &list);
}

// MARK: - Protocol Handlers

- (UINT)handleServerCapabilities:(const CLIPRDR_CAPABILITIES *)caps {
    if (!caps) return CHANNEL_RC_OK;
    std::lock_guard<std::mutex> lock(_mutex);
    for (UINT32 i = 0; i < caps->cCapabilitiesSets; i++) {
        if (caps->capabilitySets[i].capabilitySetType == CB_CAPSTYPE_GENERAL) {
            const auto *g = (const CLIPRDR_GENERAL_CAPABILITY_SET *)&caps->capabilitySets[i];
            _serverSupportsFileClip = (g->generalFlags & CB_STREAM_FILECLIP_ENABLED) != 0;
            _serverSupportsHugeFiles = (g->generalFlags & CB_HUGE_FILE_SUPPORT_ENABLED) != 0;
        }
    }
    return CHANNEL_RC_OK;
}

- (UINT)handleMonitorReady:(const CLIPRDR_MONITOR_READY *)ready {
    (void)ready;
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr) return CHANNEL_RC_OK;
    if (_cliprdr->ClientCapabilities) {
        CLIPRDR_GENERAL_CAPABILITY_SET gen = {
            CB_CAPSTYPE_GENERAL, CB_CAPSTYPE_GENERAL_LEN, CB_CAPS_VERSION_2,
            CB_USE_LONG_FORMAT_NAMES | CB_STREAM_FILECLIP_ENABLED | CB_FILECLIP_NO_FILE_PATHS | CB_CAN_LOCK_CLIPDATA | CB_HUGE_FILE_SUPPORT_ENABLED
        };
        CLIPRDR_CAPABILITIES caps = {{CB_CLIP_CAPS, 0, 0}, 1, (CLIPRDR_CAPABILITY_SET *)&gen};
        _cliprdr->ClientCapabilities(_cliprdr, &caps);
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self sendLocalFormatList]; });
    return CHANNEL_RC_OK;
}

- (UINT)handleServerFormatList:(const CLIPRDR_FORMAT_LIST *)list {
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr) return CHANNEL_RC_OK;
    if (_cliprdr->ClientFormatListResponse) {
        CLIPRDR_FORMAT_LIST_RESPONSE resp = {{CB_FORMAT_LIST_RESPONSE, CB_RESPONSE_OK, 0}};
        _cliprdr->ClientFormatListResponse(_cliprdr, &resp);
    }
    if (!list || list->numFormats == 0) return CHANNEL_RC_OK;

    _remoteHtmlFormatId = _remoteRtfFormatId = _remotePngFormatId = _remoteFileGroupFormatId = 0;
    BOOL hasUnicodeText = NO, hasDib = NO;
    for (UINT32 i = 0; i < list->numFormats; i++) {
        const CLIPRDR_FORMAT &f = list->formats[i];
        if (f.formatId == CF_UNICODETEXT) hasUnicodeText = YES;
        else if (f.formatId == CF_DIB) hasDib = YES;
        else if (f.formatName) {
            if (strcasecmp(f.formatName, "FileGroupDescriptorW") == 0) _remoteFileGroupFormatId = f.formatId;
            else if (strcasecmp(f.formatName, "PNG") == 0) _remotePngFormatId = f.formatId;
            else if (strcasecmp(f.formatName, "HTML Format") == 0) _remoteHtmlFormatId = f.formatId;
            else if (strcasecmp(f.formatName, "Rich Text Format") == 0) _remoteRtfFormatId = f.formatId;
        }
    }
    uint32_t best = _remoteFileGroupFormatId ?: ((_remotePngFormatId && !hasUnicodeText) ? _remotePngFormatId
        : ((hasDib && !hasUnicodeText) ? CF_DIB : (hasUnicodeText ? CF_UNICODETEXT : (_remoteRtfFormatId ?: _remoteHtmlFormatId))));
    if (best != 0 && _cliprdr->ClientFormatDataRequest) {
        _requestedFormatId = best;
        CLIPRDR_FORMAT_DATA_REQUEST req = {{CB_FORMAT_DATA_REQUEST, 0, 0}, best};
        _cliprdr->ClientFormatDataRequest(_cliprdr, &req);
    }
    return CHANNEL_RC_OK;
}

- (UINT)handleServerFormatListResponse:(const CLIPRDR_FORMAT_LIST_RESPONSE *)resp {
    BOOL notify = NO, ok = NO;
    NSString *err = nil;
    id<TeleFukuClipboardBridgeDelegate> d = nil;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        if (_awaitingOutgoingFileListAck) {
            _awaitingOutgoingFileListAck = NO; notify = YES; d = self.delegate;
            ok = resp && (resp->common.msgFlags & CB_RESPONSE_OK) != 0;
            if (!ok) {
                err = @"遠端 Windows 拒絕剪貼簿檔案清單（rdpclip 異常或受群組原則限制）。";
                [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionUpload active:NO fileName:@"" completed:0 total:1 bytes:0 totalBytes:0 error:err force:YES];
            }
        }
    }
    if (notify && d) dispatch_async(dispatch_get_main_queue(), ^{ [d clipboardBridgeDidAcknowledgeOutgoingFileList:ok errorMessage:err]; });
    return CHANNEL_RC_OK;
}

- (UINT)handleServerLockClipboardData:(const CLIPRDR_LOCK_CLIPBOARD_DATA *)lockData {
    if (!lockData) return CHANNEL_RC_OK;
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_currentOutgoing) return CHANNEL_RC_OK;
    for (auto &kv : _lockedUploads) if (kv.first == lockData->clipDataId) { kv.second = _currentOutgoing; return CHANNEL_RC_OK; }
    if (_lockedUploads.size() >= kMaxLockedUploadSnapshots) {
        if (_activeUploadBatchPtr == _lockedUploads.front().second.get()) [self closeActiveUploadFileLocked];
        _lockedUploads.erase(_lockedUploads.begin()); // strict FIFO
    }
    _lockedUploads.emplace_back(lockData->clipDataId, _currentOutgoing);
    return CHANNEL_RC_OK;
}

- (UINT)handleServerUnlockClipboardData:(const CLIPRDR_UNLOCK_CLIPBOARD_DATA *)unlockData {
    if (!unlockData) return CHANNEL_RC_OK;
    std::lock_guard<std::mutex> lock(_mutex);
    for (auto it = _lockedUploads.begin(); it != _lockedUploads.end(); ++it) {
        if (it->first == unlockData->clipDataId) {
            if (_activeUploadBatchPtr == it->second.get()) [self closeActiveUploadFileLocked];
            _lockedUploads.erase(it);
            break;
        }
    }
    return CHANNEL_RC_OK;
}

- (UINT)sendFormatDataResponseLocked:(BOOL)ok bytes:(const void *)bytes length:(UINT32)len {
    if (!_cliprdr || !_cliprdr->ClientFormatDataResponse) return CHANNEL_RC_OK;
    CLIPRDR_FORMAT_DATA_RESPONSE resp = {{CB_FORMAT_DATA_RESPONSE, (UINT16)(ok ? CB_RESPONSE_OK : CB_RESPONSE_FAIL), ok ? len : 0}, ok ? (const BYTE *)bytes : NULL};
    return _cliprdr->ClientFormatDataResponse(_cliprdr, &resp);
}

- (UINT)handleServerFormatDataRequest:(const CLIPRDR_FORMAT_DATA_REQUEST *)request {
    if (!request) return CHANNEL_RC_OK;
    uint32_t fmtId = request->requestedFormatId;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        if (fmtId == _localDropEffectFormatId && _currentOutgoing && !_currentOutgoing->files.empty()) {
            uint32_t eff = kWinDropEffectCopy;
            return [self sendFormatDataResponseLocked:YES bytes:&eff length:sizeof(eff)];
        }
        if (fmtId == _localFileGroupFormatId && _currentOutgoing && !_currentOutgoing->files.empty()) {
            auto batch = _currentOutgoing;
            std::vector<FILEDESCRIPTORW> descriptors(batch->files.size());
            for (size_t i = 0; i < batch->files.size(); i++) {
                const auto &e = batch->files[i];
                FILEDESCRIPTORW &fd = descriptors[i]; fd = {};
                fd.dwFlags = e.isDirectory ? (FD_ATTRIBUTES | FD_WRITESTIME) : (FD_ATTRIBUTES | FD_FILESIZE | FD_WRITESTIME | FD_SHOWPROGRESSUI);
                fd.dwFileAttributes = e.isDirectory ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL;
                if (!e.isDirectory) { fd.nFileSizeHigh = (DWORD)(e.fileSize >> 32); fd.nFileSizeLow = (DWORD)(e.fileSize & 0xFFFFFFFFULL); }
                fd.ftLastWriteTime = unix_sec_to_filetime(e.lastWriteTime);
                encode_descriptor_filename(e.relativeWinPath.c_str(), e.relativeWinPath.size(), fd.cFileName);
            }
            UINT32 flags = CB_STREAM_FILECLIP_ENABLED | (_serverSupportsHugeFiles ? CB_HUGE_FILE_SUPPORT_ENABLED : 0);
            BYTE *serialized = NULL; UINT32 serializedLen = 0;
            UINT status = cliprdr_serialize_file_list_ex(flags, descriptors.data(), (UINT32)descriptors.size(), &serialized, &serializedLen);
            BOOL ok = (status == CHANNEL_RC_OK && serialized && serializedLen > 0);
            if (!ok) {
                NSString *err = (status == ERROR_FILE_TOO_LARGE)
                    ? @"遠端主機不支援超過 2 GB 的剪貼簿檔案傳輸，請改用共享資料夾。"
                    : [NSString stringWithFormat:@"無法建立遠端檔案清單（錯誤碼 %u）。", status];
                [self emitUploadBatch:*batch active:NO name:@"" error:err force:YES];
            }
            UINT rc = [self sendFormatDataResponseLocked:ok bytes:serialized length:serializedLen];
            free(serialized);
            if (rc == CHANNEL_RC_OK && ok && batch->regularFileCount == 0 && !batch->completionEmitted) {
                batch->completionEmitted = YES;
                NSInteger count = (NSInteger)batch->files.size();
                [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionUpload active:NO fileName:@"傳送完成"
                                                 completed:count total:MAX((NSInteger)1, count) bytes:0 totalBytes:0 error:nil force:YES];
            }
            return rc;
        }
    }

    __block NSData *payload = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (fmtId == CF_UNICODETEXT || fmtId == CF_TEXT) {
            if (NSString *s = [pb stringForType:NSPasteboardTypeString]) {
                NSString *crlf = normalize_line_endings(s, YES);
                NSMutableData *d = [[crlf dataUsingEncoding:(fmtId == CF_UNICODETEXT ? NSUTF16LittleEndianStringEncoding : NSUTF8StringEncoding)] mutableCopy];
                uint16_t nul = 0; [d appendBytes:&nul length:(fmtId == CF_UNICODETEXT ? 2 : 1)];
                payload = d;
            }
        } else if (fmtId == ClipboardGetFormatId(self->_systemClipboard, "Rich Text Format")) {
            payload = [pb dataForType:NSPasteboardTypeRTF];
        } else if (fmtId == ClipboardGetFormatId(self->_systemClipboard, "HTML Format")) {
            if (NSData *html = [pb dataForType:NSPasteboardTypeHTML]) {
                UINT32 htmlId = ClipboardGetFormatId(self->_systemClipboard, "text/html"), outSz = 0;
                if (htmlId && ClipboardSetData(self->_systemClipboard, htmlId, html.bytes, (UINT32)html.length)) {
                    if (void *conv = ClipboardGetData(self->_systemClipboard, ClipboardGetFormatId(self->_systemClipboard, "HTML Format"), &outSz)) {
                        if (outSz > 0) payload = [NSData dataWithBytes:conv length:outSz];
                        free(conv);
                    }
                }
            }
        } else if (fmtId == ClipboardGetFormatId(self->_systemClipboard, "PNG")) {
            payload = [pb dataForType:NSPasteboardTypePNG];
            if (!payload) if (NSData *t = [pb dataForType:NSPasteboardTypeTIFF]) payload = [[NSBitmapImageRep imageRepWithData:t] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        } else if (fmtId == CF_DIB) {
            if (NSData *img = [pb dataForType:NSPasteboardTypeTIFF] ?: [pb dataForType:NSPasteboardTypePNG]) {
                NSData *bmp = [[NSBitmapImageRep imageRepWithData:img] representationUsingType:NSBitmapImageFileTypeBMP properties:@{}];
                if (bmp.length > 14) payload = [bmp subdataWithRange:NSMakeRange(14, bmp.length - 14)];
            }
        }
    });
    std::lock_guard<std::mutex> lock(_mutex);
    return [self sendFormatDataResponseLocked:(payload.length > 0) bytes:payload.bytes length:(UINT32)payload.length];
}

// MARK: - Outgoing File Streaming (macOS -> Windows, raw POSIX pread)

- (UINT)failUploadLocked:(CLIPRDR_FILE_CONTENTS_RESPONSE &)resp batch:(const OutgoingUploadBatch &)b error:(NSString *)err {
    [self closeActiveUploadFileLocked];
    resp.common.msgFlags = CB_RESPONSE_FAIL;
    UINT rc = _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);
    [self emitUploadBatch:b active:NO name:@"" error:err force:YES];
    return rc;
}

- (UINT)handleServerFileContentsRequest:(const CLIPRDR_FILE_CONTENTS_REQUEST *)request {
    if (!request) return CHANNEL_RC_OK;
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_cliprdr || !_cliprdr->ClientFileContentsResponse) return CHANNEL_RC_OK;

    CLIPRDR_FILE_CONTENTS_RESPONSE resp = {{CB_FILECONTENTS_RESPONSE, 0, 0}, request->streamId, 0, NULL};
    std::shared_ptr<OutgoingUploadBatch> batch;
    if (request->haveClipDataId) for (const auto &kv : _lockedUploads) if (kv.first == request->clipDataId) { batch = kv.second; break; }
    if (!batch) batch = _currentOutgoing;
    if (!batch || request->listIndex >= batch->files.size()) {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        return _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);
    }

    const OutgoingFileEntry &entry = batch->files[request->listIndex];
    NSString *fname = [[NSString stringWithUTF8String:entry.relativeWinPath.c_str()] lastPathComponent] ?: @"檔案";

    if (request->dwFlags & FILECONTENTS_SIZE) {
        uint64_t sz = entry.fileSize;
        resp.common.msgFlags = CB_RESPONSE_OK; resp.cbRequested = sizeof(sz); resp.requestedData = (const BYTE *)&sz;
        UINT rc = _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);
        if (rc != CHANNEL_RC_OK) {
            [self emitUploadBatch:*batch active:NO name:@"" error:[NSString stringWithFormat:@"傳送檔案大小失敗（錯誤碼 %u）。", rc] force:YES];
        } else if (!entry.isDirectory && entry.fileSize == 0) {
            account_upload_chunk(*batch, request->listIndex, 0, 0, true);
            [self emitUploadProgressLocked:*batch fileName:fname finishedFile:YES];
        }
        return rc;
    }

    if (request->dwFlags & FILECONTENTS_RANGE) {
        if (entry.isDirectory) { resp.common.msgFlags = CB_RESPONSE_FAIL; return _cliprdr->ClientFileContentsResponse(_cliprdr, &resp); }
        uint64_t offset = ((uint64_t)request->nPositionHigh << 32) | (uint64_t)request->nPositionLow;
        uint32_t toRead = request->cbRequested;
        size_t bytesRead = 0; bool hitEOF = false;

        if (entry.fileSize > 0 && toRead > 0 && offset < entry.fileSize) {
            if (_activeUploadBatchPtr != batch.get() || _activeUploadIndex != request->listIndex || _activeUploadFD < 0) {
                [self closeActiveUploadFileLocked];
                _activeUploadFD = open(entry.localPath.c_str(), O_RDONLY);
                if (_activeUploadFD < 0) return [self failUploadLocked:resp batch:*batch error:[NSString stringWithFormat:@"無法讀取本機檔案「%@」（%s）。", fname, strerror(errno)]];
                fcntl(_activeUploadFD, F_RDAHEAD, 1);
                _activeUploadBatchPtr = batch.get(); _activeUploadIndex = request->listIndex;
            }
            if (_uploadScratchBuf.size() < toRead) _uploadScratchBuf.resize(toRead);
            while (bytesRead < toRead) {
                ssize_t n = pread(_activeUploadFD, _uploadScratchBuf.data() + bytesRead, toRead - bytesRead, (off_t)(offset + bytesRead));
                if (n > 0) { bytesRead += (size_t)n; continue; }
                if (n == 0) { hitEOF = true; break; }
                if (errno == EINTR) continue;
                return [self failUploadLocked:resp batch:*batch error:[NSString stringWithFormat:@"讀取本機檔案「%@」失敗（%s）。", fname, strerror(errno)]];
            }
        }
        resp.common.msgFlags = CB_RESPONSE_OK; resp.cbRequested = (UINT32)bytesRead;
        resp.requestedData = bytesRead > 0 ? _uploadScratchBuf.data() : NULL;
        UINT rc = _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);
        if (rc != CHANNEL_RC_OK) {
            [self closeActiveUploadFileLocked];
            [self emitUploadBatch:*batch active:NO name:@"" error:[NSString stringWithFormat:@"傳送檔案資料至遠端失敗（錯誤碼 %u）。", rc] force:YES];
            return rc;
        }
        bool finished = account_upload_chunk(*batch, request->listIndex, offset, bytesRead, hitEOF);
        if (finished && _activeUploadBatchPtr == batch.get() && _activeUploadIndex == request->listIndex) [self closeActiveUploadFileLocked];
        [self emitUploadProgressLocked:*batch fileName:fname finishedFile:finished];
        return rc;
    }
    resp.common.msgFlags = CB_RESPONSE_FAIL;
    return _cliprdr->ClientFileContentsResponse(_cliprdr, &resp);
}

// MARK: - Incoming File Streaming (Windows -> macOS)

- (UINT)handleServerFormatDataResponse:(const CLIPRDR_FORMAT_DATA_RESPONSE *)resp {
    if (!resp || (resp->common.msgFlags & CB_RESPONSE_OK) == 0 || !resp->requestedFormatData || resp->common.dataLen == 0) return CHANNEL_RC_OK;
    uint32_t fmtId, rtfId, htmlId, pngId, fileGroupId;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        fmtId = _requestedFormatId; rtfId = _remoteRtfFormatId; htmlId = _remoteHtmlFormatId; pngId = _remotePngFormatId; fileGroupId = _remoteFileGroupFormatId;
    }
    if (fmtId == fileGroupId && fileGroupId != 0) {
        FILEDESCRIPTORW *descs = NULL; UINT32 count = 0;
        if (cliprdr_parse_file_list(resp->requestedFormatData, resp->common.dataLen, &descs, &count) == CHANNEL_RC_OK && descs && count > 0) {
            std::lock_guard<std::mutex> lock(_mutex);
            [self startIncomingDownloadLockedWithDescriptors:descs count:count];
        }
        free(descs);
        return CHANNEL_RC_OK;
    }
    NSData *raw = [NSData dataWithBytes:resp->requestedFormatData length:resp->common.dataLen];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard]; [pb clearContents];
        if (fmtId == CF_UNICODETEXT) {
            NSString *s = [[[NSString alloc] initWithData:raw encoding:NSUTF16LittleEndianStringEncoding]
                           stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\0"]];
            if (s) [pb setString:normalize_line_endings(s, NO) forType:NSPasteboardTypeString];
        } else if (fmtId == rtfId && rtfId) [pb setData:raw forType:NSPasteboardTypeRTF];
        else if (fmtId == htmlId && htmlId) [pb setData:raw forType:NSPasteboardTypeHTML];
        else if (fmtId == pngId && pngId) [pb setData:raw forType:NSPasteboardTypePNG];
        else if (fmtId == CF_DIB && raw.length >= 40 && raw.length <= (UINT32_MAX - 14)) {
            uint32_t hdrSz = 0; [raw getBytes:&hdrSz length:4];
            if (hdrSz >= 40 && hdrSz <= raw.length) {
                uint32_t fSz = (uint32_t)(14 + raw.length), pxOff = 14 + hdrSz;
                uint8_t h[14] = {'B', 'M', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
                memcpy(&h[2], &fSz, 4); memcpy(&h[10], &pxOff, 4);
                NSMutableData *bmp = [NSMutableData dataWithCapacity:14 + raw.length];
                [bmp appendBytes:h length:14]; [bmp appendData:raw];
                if (NSImage *img = [[NSImage alloc] initWithData:bmp]) [pb writeObjects:@[img]];
            }
        }
        self->_lastChangeCount = pb.changeCount;
    });
    return CHANNEL_RC_OK;
}

- (void)abortIncomingDownloadLocked {
    if (_currentDownloadFP) { fclose(_currentDownloadFP); _currentDownloadFP = NULL; }
    _isDownloading = NO; _incomingFiles.clear(); _incomingTopLevelURLs = nil;
}

- (void)startIncomingDownloadLockedWithDescriptors:(const FILEDESCRIPTORW *)descs count:(UINT32)count {
    [self abortIncomingDownloadLocked];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *base = [fm URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject ?: [NSURL fileURLWithPath:NSTemporaryDirectory()];
    NSString *batchName = [NSString stringWithFormat:@"%.0f_%u", [[NSDate date] timeIntervalSince1970] * 1000.0, arc4random_uniform(9999)];
    NSURL *batchURL = [[[base URLByAppendingPathComponent:@"TeleFuku" isDirectory:YES] URLByAppendingPathComponent:@"Received" isDirectory:YES] URLByAppendingPathComponent:batchName isDirectory:YES];
    if (![fm createDirectoryAtURL:batchURL withIntermediateDirectories:YES attributes:nil error:nil]) return;

    NSString *stdBatch = batchURL.URLByStandardizingPath.path;
    NSString *stdPrefix = [stdBatch hasSuffix:@"/"] ? stdBatch : [stdBatch stringByAppendingString:@"/"];
    _incomingTopLevelURLs = [NSMutableArray array];
    NSMutableSet<NSString *> *seenTop = [NSMutableSet set];
    _incomingTotalBytes = _incomingReceivedBytes = _lastProgressEmitNs = 0; _incomingCompletedCount = 0;

    for (UINT32 i = 0; i < count; i++) {
        const FILEDESCRIPTORW &fd = descs[i];
        NSString *safeRel = [TeleFukuClipboardBridge sanitizedRelativePathFromWindowsPath:utf16le_wchar_to_nsstring(fd.cFileName, 260)];
        if (!safeRel) continue;
        NSURL *dest = [batchURL URLByAppendingPathComponent:safeRel];
        NSString *stdDest = dest.URLByStandardizingPath.path;
        if (![stdDest hasPrefix:stdPrefix]) continue;

        NSString *top = [[safeRel componentsSeparatedByString:@"/"] firstObject];
        if (top.length > 0 && ![seenTop containsObject:top]) { [seenTop addObject:top]; [_incomingTopLevelURLs addObject:[batchURL URLByAppendingPathComponent:top]]; }
        if ((fd.dwFlags & FD_ATTRIBUTES) && (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
            [fm createDirectoryAtURL:dest withIntermediateDirectories:YES attributes:nil error:nil]; continue;
        }
        [fm createDirectoryAtURL:[dest URLByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
        BOOL hasSz = (fd.dwFlags & FD_FILESIZE) != 0;
        uint64_t sz = hasSz ? (((uint64_t)fd.nFileSizeHigh << 32) | (uint64_t)fd.nFileSizeLow) : 0;
        _incomingFiles.push_back({i, stdDest.UTF8String, safeRel.lastPathComponent.UTF8String, sz, hasSz});
        _incomingTotalBytes = saturating_add_u64(_incomingTotalBytes, sz);
    }
    if (_incomingFiles.empty()) { [self finishIncomingDownloadLocked]; return; }
    _isDownloading = YES; _currentDownloadPos = 0;
    [self requestNextIncomingFileLocked];
}

- (void)requestNextIncomingFileLocked {
    if (!_isDownloading || !_cliprdr || !_cliprdr->ClientFileContentsRequest) { [self abortIncomingDownloadLocked]; return; }
    if (_currentDownloadFP) { fclose(_currentDownloadFP); _currentDownloadFP = NULL; }
    if (_currentDownloadPos >= _incomingFiles.size()) { [self finishIncomingDownloadLocked]; return; }
    const auto &e = _incomingFiles[_currentDownloadPos];
    _currentFileOffset = 0; _currentFileSize = e.expectedSize; _activeStreamId = _nextStreamId++; _awaitingFileSize = YES;
    [self emitDownloadActive:YES name:[NSString stringWithUTF8String:e.displayName.c_str()] ?: @"檔案" error:nil force:YES];
    CLIPRDR_FILE_CONTENTS_REQUEST req = {{CB_FILECONTENTS_REQUEST, 0, 0}, _activeStreamId, e.listIndex, FILECONTENTS_SIZE, 0, 0, sizeof(uint64_t), FALSE, 0};
    _cliprdr->ClientFileContentsRequest(_cliprdr, &req);
}

- (void)requestNextChunkLocked {
    if (!_isDownloading || !_cliprdr || !_cliprdr->ClientFileContentsRequest || _currentDownloadPos >= _incomingFiles.size()) return;
    const auto &e = _incomingFiles[_currentDownloadPos];
    if (_currentFileOffset >= _currentFileSize) { _incomingCompletedCount += 1; _currentDownloadPos += 1; [self requestNextIncomingFileLocked]; return; }
    uint32_t chunk = (uint32_t)MIN((uint64_t)kFileDownloadChunkSize, _currentFileSize - _currentFileOffset);
    _activeStreamId = _nextStreamId++; _awaitingFileSize = NO;
    CLIPRDR_FILE_CONTENTS_REQUEST req = {
        {CB_FILECONTENTS_REQUEST, 0, 0}, _activeStreamId, e.listIndex, FILECONTENTS_RANGE,
        (UINT32)(_currentFileOffset & 0xFFFFFFFFULL), (UINT32)(_currentFileOffset >> 32), chunk, FALSE, 0
    };
    _cliprdr->ClientFileContentsRequest(_cliprdr, &req);
}

- (UINT)handleServerFileContentsResponse:(const CLIPRDR_FILE_CONTENTS_RESPONSE *)resp {
    if (!resp) return CHANNEL_RC_OK;
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_isDownloading || resp->streamId != _activeStreamId || _currentDownloadPos >= _incomingFiles.size()) return CHANNEL_RC_OK;
    if ((resp->common.msgFlags & CB_RESPONSE_OK) == 0) {
        [self emitDownloadActive:NO name:@"" error:@"遠端主機拒絕或中斷檔案內容傳輸" force:YES];
        [self abortIncomingDownloadLocked];
        return CHANNEL_RC_OK;
    }
    IncomingFileEntry &e = _incomingFiles[_currentDownloadPos];
    if (_awaitingFileSize) {
        if (resp->cbRequested >= sizeof(uint64_t) && resp->requestedData) {
            uint64_t actual = 0; memcpy(&actual, resp->requestedData, sizeof(uint64_t));
            uint64_t base = e.hasKnownSize ? (_incomingTotalBytes >= e.expectedSize ? _incomingTotalBytes - e.expectedSize : 0) : _incomingTotalBytes;
            _incomingTotalBytes = saturating_add_u64(base, actual);
            _currentFileSize = actual;
        }
        _currentDownloadFP = fopen(e.localPath.c_str(), "wb");
        if (!_currentDownloadFP || _currentFileSize == 0) {
            if (_currentDownloadFP) _incomingCompletedCount += 1;
            _currentDownloadPos += 1; [self requestNextIncomingFileLocked]; return CHANNEL_RC_OK;
        }
        [self requestNextChunkLocked];
        return CHANNEL_RC_OK;
    }
    if (resp->cbRequested > 0 && resp->requestedData && _currentDownloadFP) {
        size_t w = fwrite(resp->requestedData, 1, resp->cbRequested, _currentDownloadFP);
        if (w != resp->cbRequested) {
            [self emitDownloadActive:NO name:@"" error:@"本機磁碟寫入失敗（空間不足或權限錯誤）" force:YES];
            [self abortIncomingDownloadLocked]; return CHANNEL_RC_OK;
        }
        _currentFileOffset = saturating_add_u64(_currentFileOffset, w);
        _incomingReceivedBytes = saturating_add_u64(_incomingReceivedBytes, w);
    } else if (resp->cbRequested == 0) {
        _currentFileOffset = _currentFileSize;
    }
    [self emitDownloadActive:YES name:[NSString stringWithUTF8String:e.displayName.c_str()] ?: @"檔案" error:nil force:NO];
    [self requestNextChunkLocked];
    return CHANNEL_RC_OK;
}

- (void)finishIncomingDownloadLocked {
    if (_currentDownloadFP) { fclose(_currentDownloadFP); _currentDownloadFP = NULL; }
    _isDownloading = NO;
    NSArray<NSURL *> *urls = [_incomingTopLevelURLs copy] ?: @[];
    NSInteger total = (NSInteger)MAX((size_t)urls.count, _incomingFiles.size());
    uint64_t totalBytes = MAX(_incomingTotalBytes, _incomingReceivedBytes);
    [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionDownload active:NO fileName:@"已完成下載"
                                     completed:total total:total bytes:totalBytes totalBytes:totalBytes error:nil force:YES];
    if (urls.count == 0) return;
    id<TeleFukuClipboardBridgeDelegate> d = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard]; [pb clearContents]; [pb writeObjects:urls];
        self->_lastChangeCount = pb.changeCount;
        [d clipboardBridgeDidReceiveRemoteFiles:urls];
    });
}

// MARK: - Progress Emission Helpers

- (void)emitUploadBatch:(const OutgoingUploadBatch &)b active:(BOOL)active name:(NSString *)name error:(nullable NSString *)err force:(BOOL)force {
    [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionUpload active:active fileName:name
                                     completed:b.completedFiles total:b.displayTotal() bytes:b.sentBytes totalBytes:b.totalBytes error:err force:force];
}

- (void)emitUploadProgressLocked:(OutgoingUploadBatch &)b fileName:(NSString *)fname finishedFile:(BOOL)finished {
    BOOL allDone = (b.regularFileCount == 0) || (b.completedFiles >= b.regularFileCount);
    if (!allDone || !b.completionEmitted) {
        if (allDone) b.completionEmitted = YES;
        [self emitUploadBatch:b active:!allDone name:(allDone ? @"傳送完成" : fname) error:nil force:(allDone || finished)];
    }
}

- (void)emitDownloadActive:(BOOL)active name:(NSString *)name error:(nullable NSString *)err force:(BOOL)force {
    [self emitTransferStateLockedWithDirection:TeleFukuFileTransferDirectionDownload active:active fileName:name
                                     completed:_incomingCompletedCount total:(NSInteger)_incomingFiles.size()
                                         bytes:_incomingReceivedBytes totalBytes:MAX(_incomingTotalBytes, _incomingReceivedBytes) error:err force:force];
}

- (void)emitTransferStateLockedWithDirection:(TeleFukuFileTransferDirection)direction active:(BOOL)active
                                    fileName:(NSString *)fileName completed:(NSInteger)completed total:(NSInteger)total
                                       bytes:(uint64_t)bytes totalBytes:(uint64_t)totalBytes
                                       error:(nullable NSString *)error force:(BOOL)force {
    uint64_t now = clip_now_ns();
    if (!force && active && !error && (now - _lastProgressEmitNs) < kProgressEmitMinIntervalNs) return;
    _lastProgressEmitNs = now;

    TeleFukuFileTransferState *s = [[TeleFukuFileTransferState alloc] init];
    s.direction = direction; s.isActive = active; s.currentFileName = fileName ?: @"";
    s.completedFiles = completed; s.totalFiles = total;
    s.transferredBytes = bytes; s.totalBytes = totalBytes; s.errorMessage = error;
    id<TeleFukuClipboardBridgeDelegate> d = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{ [d clipboardBridgeDidUpdateFileTransfer:s]; });
}

@end

import AppKit
import Foundation

/// Manages macOS Security-Scoped Bookmarks for local folder redirection.
public final class BookmarkManager {
    public struct ResolvedFolder {
        public let alias: String
        public let url: URL
        public let readOnly: Bool
        public let didStartAccessing: Bool
    }

    /// Presents an NSOpenPanel allowing the user to grant sandbox access to a local directory.
    @MainActor
    public static func selectFolderForRedirection() -> SharedFolder? {
        let panel = NSOpenPanel()
        panel.title = "選擇要重新導向至遠端 Windows 的本機資料夾"
        panel.prompt = "加入資料夾"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }

        let bookmarkBase64 = createBookmarkBase64(for: url)
        let defaultAlias = sanitizeAlias(url.lastPathComponent)
        return SharedFolder(
            alias: defaultAlias,
            path: url.path,
            readOnly: false,
            bookmarkDataBase64: bookmarkBase64
        )
    }

    public static func createBookmarkBase64(for url: URL, readOnly: Bool = false) -> String? {
        var options: URL.BookmarkCreationOptions = [.withSecurityScope]
        if readOnly {
            options.insert(.securityScopeAllowOnlyReadAccess)
        }
        if let data = try? url.bookmarkData(
            options: options,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            return data.base64EncodedString()
        }
        // Fallback when running outside App Sandbox (e.g., CLI/test environments)
        if let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            return data.base64EncodedString()
        }
        return nil
    }

    /// Resolves and activates security-scoped access for all configured shared folders.
    /// Caller MUST call `stopAccessing(_:)` when the RDP session disconnects.
    public static func startAccessingFolders(_ folders: [SharedFolder]) -> [ResolvedFolder] {
        var resolved: [ResolvedFolder] = []

        for folder in folders {
            let alias = sanitizeAlias(folder.alias.isEmpty ? URL(fileURLWithPath: folder.path).lastPathComponent : folder.alias)
            if let base64 = folder.bookmarkDataBase64,
               let bookmarkData = Data(base64Encoded: base64) {
                var isStale = false
                if let url = try? URL(
                    resolvingBookmarkData: bookmarkData,
                    options: [.withSecurityScope],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                ) {
                    let started = url.startAccessingSecurityScopedResource()
                    resolved.append(ResolvedFolder(alias: alias, url: url, readOnly: folder.readOnly, didStartAccessing: started))
                    continue
                }
            }

            // Fallback to direct path if bookmark unavailable or running unsandboxed
            let directURL = URL(fileURLWithPath: folder.path)
            if FileManager.default.fileExists(atPath: directURL.path) {
                resolved.append(ResolvedFolder(alias: alias, url: directURL, readOnly: folder.readOnly, didStartAccessing: false))
            }
        }

        return resolved
    }

    public static func stopAccessing(_ folders: [ResolvedFolder]) {
        for folder in folders where folder.didStartAccessing {
            folder.url.stopAccessingSecurityScopedResource()
        }
    }

    public static func sanitizeAlias(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return result.isEmpty ? "MacShare" : String(result.prefix(32))
    }
}

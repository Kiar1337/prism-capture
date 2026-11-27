import Foundation

/// Creates and resolves macOS security-scoped file bookmarks for user-selected external assets
/// (`.cube` LUTs and `.metal` shaders), falling back cleanly to plain file paths when unsandboxed
/// or when reading legacy presets.
public enum SecurityBookmark {
    /// Creates a read-only security-scoped bookmark (falling back to a standard bookmark if the
    /// process is not sandboxed and security-scoped creation is declined).
    public static func create(for url: URL) -> Data? {
        if let scoped = try? url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            return scoped
        }
        return try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    public struct ResolvedURL: Sendable {
        public let url: URL
        public let refreshedBookmark: Data?
        public let isSecurityScoped: Bool
    }

    /// Resolves a stored bookmark if present, or falls back to `fallbackPath`.
    /// Call `withAccessedURL` to ensure `stopAccessingSecurityScopedResource()` is always balanced.
    public static func resolve(bookmark: Data?, fallbackPath: String?) -> ResolvedURL? {
        if let bookmark {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let refreshed = isStale ? create(for: url) : nil
                return ResolvedURL(url: url, refreshedBookmark: refreshed, isSecurityScoped: true)
            }
            isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let refreshed = isStale ? create(for: url) : nil
                return ResolvedURL(url: url, refreshedBookmark: refreshed, isSecurityScoped: false)
            }
        }
        if let fallbackPath, !fallbackPath.isEmpty {
            return ResolvedURL(
                url: URL(fileURLWithPath: fallbackPath),
                refreshedBookmark: nil,
                isSecurityScoped: false
            )
        }
        return nil
    }

    /// Resolves the bookmark/path, starts security-scoped access if needed, executes `body`,
    /// and stops access before returning.
    public static func withAccessedURL<T>(
        bookmark: Data?,
        fallbackPath: String?,
        body: (URL) throws -> T
    ) rethrows -> (value: T, resolvedPath: String, refreshedBookmark: Data?)? {
        guard let resolved = resolve(bookmark: bookmark, fallbackPath: fallbackPath) else {
            return nil
        }
        let didStart = resolved.isSecurityScoped ? resolved.url.startAccessingSecurityScopedResource() : false
        defer {
            if didStart {
                resolved.url.stopAccessingSecurityScopedResource()
            }
        }
        let value = try body(resolved.url)
        return (value, resolved.url.path, resolved.refreshedBookmark)
    }
}

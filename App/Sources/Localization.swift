import BrainNotesKit
import Foundation

/// BiDi isolation and localized display helpers for `BrainNotesKit` values, keeping `BrainNotesKit` pure and
/// locale-agnostic while centralizing 100% of UI copy in `App/Resources/Localizable.xcstrings`.
enum L10n {
    /// Isolates a technical left-to-right token (`@handle`, `owner/repo`, `.md`, URL) inside RTL prose
    /// so punctuation and slashes never reorder around Hebrew words.
    nonisolated static func ltr(_ value: String) -> String {
        "\u{2066}\(value)\u{2069}"
    }

    /// Isolates a dynamic run (localized date, snippet, or note title) using its own first strong character
    /// so mixed Hebrew/English runs on the same line never scramble timestamps or punctuation.
    nonisolated static func isolate(_ value: String) -> String {
        "\u{2068}\(value)\u{2069}"
    }
}

extension HighlightColor {
    var localizedLabel: String {
        switch self {
        case .mint: String(localized: "Mint")
        case .purple: String(localized: "Purple")
        case .pink: String(localized: "Pink")
        case .orange: String(localized: "Orange")
        case .amber: String(localized: "Amber")
        }
    }
}

extension RepoTarget {
    nonisolated static var localizedPublicRepoMessage: String {
        String(localized: "This notes repository is public, so anyone on the internet can read it. Inkwell only opens private ones. Make it private on GitHub, then try again.")
    }
}

extension DiscoveryResult {
    nonisolated static var localizedTruncatedMessage: String {
        String(localized: "GitHub returned too many repositories to list them all. On GitHub, configure Inkwell with Only select repositories and choose your notes repository.")
    }
}

extension RepoTooLarge {
    nonisolated var localizedMessage: String {
        let countText = max.formatted(.number)
        switch limit {
        case .download:
            let size = Self.localizedSize(max)
            return String(localized: "This repository is too large for Brain Notes (limit: a \(size) download).")
        case .extracted:
            let size = Self.localizedSize(max)
            return String(localized: "This repository is too large for Brain Notes (limit: \(size) of files).")
        case .entries:
            return String(localized: "This repository is too large for Brain Notes (limit: \(countText) files and folders).")
        case .entry:
            let size = Self.localizedSize(max)
            return String(localized: "This repository is too large for Brain Notes (limit: \(size) for one file).")
        }
    }

    private nonisolated static func localizedSize(_ bytes: Int) -> String {
        if bytes >= 1 << 20 {
            let mb = (bytes >> 20).formatted(.number)
            return String(localized: "\(mb) MB")
        }
        let count = bytes.formatted(.number)
        return String(localized: "\(count) bytes")
    }
}

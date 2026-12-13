//
//  Archive.swift
//  Aidoku
//
//  Created by Pietro Baiguini on 8/9/26.
//

import ZIPFoundation

extension Archive {
    /// Looks up an entry by path, tolerating the variations archives use for the same file.
    ///
    /// The subscript requires an exact match, so entries written with a `./` prefix or with
    /// percent-encoded characters (common when file names contain spaces or non-ASCII
    /// characters) fail to resolve. This falls back to a case-insensitive comparison against
    /// both the normalised and the percent-decoded path.
    func entry(at path: String) -> Entry? {
        if let entry = self[path] { return entry }
        return first { entry in
            let rawPath = entry.path
            let stripped: Substring = rawPath.hasPrefix("./") ? rawPath.dropFirst(2) : rawPath[...]
            if stripped.caseInsensitiveCompare(path) == .orderedSame {
                return true
            }
            if stripped.utf8.contains(UInt8(ascii: "%")),
               let decoded = stripped.removingPercentEncoding {
                return decoded.caseInsensitiveCompare(path) == .orderedSame
            }
            return false
        }
    }
}

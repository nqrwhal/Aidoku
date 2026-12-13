//
//  LogEntry.swift
//  Aidoku
//
//  Created by Skitty on 11/17/25.
//

import Foundation

struct LogEntry {
    let date: Date
    let type: LogType
    let message: String

    func formatted() -> String {
        let timestamp = DateFormatterCache.formatter(forFormat: "MM/dd HH:mm:ss.SSS").string(from: date)
        return "[\(timestamp)] \(type != .default ? "[\(type.toString())] " : "")\(message)"
    }
}

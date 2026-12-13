//
//  LogViewController.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 5/24/22.
//

import UIKit

class LogViewController: UIViewController {
    private static let logFont = UIFont(name: "Menlo", size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let messageAttributes: [NSAttributedString.Key: Any] = [
        .font: logFont,
        .foregroundColor: UIColor.label
    ]
    private static let infoPrefix = NSAttributedString(
        string: "[INFO] ",
        attributes: [.font: logFont, .foregroundColor: UIColor.systemBlue]
    )
    private static let debugPrefix = NSAttributedString(
        string: "[DEBUG] ",
        attributes: [.font: logFont, .foregroundColor: UIColor.label]
    )
    private static let warningPrefix = NSAttributedString(
        string: "[WARN] ",
        attributes: [.font: logFont, .foregroundColor: UIColor.systemYellow]
    )
    private static let errorPrefix = NSAttributedString(
        string: "[ERROR] ",
        attributes: [.font: logFont, .foregroundColor: UIColor.systemRed]
    )

    private let textView = UITextView()
    private var entries: [LogEntry] = []

    private var logTask: Task<Void, Never>?

    deinit {
        logTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = NSLocalizedString("LOGS")

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: NSLocalizedString("CLEAR"),
            style: .plain,
            target: self,
            action: #selector(clearLog)
        )

        textView.attributedText = NSAttributedString(string: "Log is empty")
        textView.font = Self.logFont
        textView.textColor = .label
        textView.isEditable = false
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)

        textView.topAnchor.constraint(equalTo: view.topAnchor).isActive = true
        textView.bottomAnchor.constraint(equalTo: view.bottomAnchor).isActive = true
        textView.leadingAnchor.constraint(equalTo: view.leadingAnchor).isActive = true
        textView.trailingAnchor.constraint(equalTo: view.trailingAnchor).isActive = true

        logTask = Task { [weak self] in
            let initialEntries = await LogManager.logger.store.entries
            guard !Task.isCancelled else { return }
            if let self {
                self.entries = initialEntries
                self.loadLog()
            } else {
                return
            }
            let stream = await LogManager.logger.store.logStream()
            for await entry in stream {
                guard !Task.isCancelled, let self else { break }
                self.entries.append(entry)
                self.logEntry(entry: entry)
            }
        }
    }

    private func appendFormatted(_ entry: LogEntry, to string: NSMutableAttributedString) {
        switch entry.type {
            case .default:
                break
            case .info:
                string.append(Self.infoPrefix)
            case .debug:
                string.append(Self.debugPrefix)
            case .warning:
                string.append(Self.warningPrefix)
            case .error:
                string.append(Self.errorPrefix)
        }
        string.append(NSAttributedString(string: entry.message + "\n", attributes: Self.messageAttributes))
    }

    func loadLog() {
        let combined = NSMutableAttributedString()
        combined.beginEditing()
        for entry in entries {
            appendFormatted(entry, to: combined)
        }
        combined.endEditing()
        textView.attributedText = combined
    }

    @MainActor
    func logEntry(entry: LogEntry) {
        let storage = textView.textStorage
        storage.beginEditing()
        appendFormatted(entry, to: storage)
        storage.endEditing()
    }

    @objc func clearLog() {
        entries = []
        textView.attributedText = NSMutableAttributedString()
        Task {
            await LogManager.logger.store.clear()
        }
    }
}

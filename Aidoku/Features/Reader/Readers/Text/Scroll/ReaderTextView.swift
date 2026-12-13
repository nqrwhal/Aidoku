//
//  ReaderTextView.swift
//  Aidoku
//
//  Created by skitty on 3/16/26.
//

import AidokuRunner
import SwiftUI
import ZIPFoundation

struct ReaderTextView: View {
   let source: AidokuRunner.Source?
   let text: String?
   let fontFamily: String
   let fontSize: Double
   let lineSpacing: Double
   let horizontalPadding: Double
   let textColor: Color

    init(
        source: AidokuRunner.Source?,
        text: String?,
        fontFamily: String,
        fontSize: Double,
        lineSpacing: Double,
        horizontalPadding: Double,
        textColor: Color
    ) {
        self.source = source
        self.text = text
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.horizontalPadding = horizontalPadding
        self.textColor = textColor
    }

    init(
        source: AidokuRunner.Source?,
        page: Page?,
        fontFamily: String,
        fontSize: Double,
        lineSpacing: Double,
        horizontalPadding: Double,
        textColor: Color
    ) {
        self.init(
            source: source,
            text: page.flatMap(Self.loadText),
            fontFamily: fontFamily,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            horizontalPadding: horizontalPadding,
            textColor: textColor
        )
    }

    nonisolated static func loadText(page: Page) -> String? {
        if let text = page.text {
            return text
        }
        guard
            let zipURL = page.zipURL.flatMap({ URL(string: $0) }),
            let filePath = page.imageURL
        else {
            return nil
        }
        do {
            var data = Data()
            let archive = try Archive(url: zipURL, accessMode: .read)
            guard let entry = archive.entry(at: filePath) else {
                return nil
            }
            _ = try archive.extract(
                entry,
                consumer: { readData in
                    data.append(readData)
                }
            )
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

   var body: some View {
       if let text {
           MarkdownView(
               text,
               fontFamily: fontFamily,
               fontSize: fontSize,
               lineSpacing: lineSpacing,
               horizontalPadding: horizontalPadding,
               textColor: textColor
           )
           .frame(maxWidth: .infinity, alignment: .leading)
           .ignoresSafeArea()
       }
   }
}

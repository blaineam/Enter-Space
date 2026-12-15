//
//  TheaterSubtitleStyle.swift
//  EnterSpaceShared
//
//  Subtitles in a modern sans-serif. A subtitle track that names no font
//  (mov_text from most tools) is drawn by AVFoundation in a serif face,
//  which reads as dated on a TV. A style rule with the generic sans-serif
//  family renders it in the system font instead.
//

import AVFoundation
import CoreMedia

enum TheaterSubtitleStyle {
    static var rules: [AVTextStyleRule] {
        let attributes: [String: Any] = [
            kCMTextMarkupAttribute_GenericFontFamilyName as String: kCMTextMarkupGenericFontName_SansSerif,
        ]
        return AVTextStyleRule(textMarkupAttributes: attributes).map { [$0] } ?? []
    }

    static func apply(to item: AVPlayerItem) {
        item.textStyleRules = rules
    }
}

package packs

import (
	"regexp"
	"strings"
	"unicode/utf8"
)

// Sidecar subtitles (movie.srt, movie.en.srt, movie.vtt) are served to the
// player as WebVTT, which is what a <track> element understands.

// Sub is one subtitle file beside a video.
type Sub struct {
	Path  string `json:"path"`
	Label string `json:"label"` // "English", or the language code, or "Subtitles"
	Lang  string `json:"lang,omitempty"`
}

var subExt = map[string]bool{"srt": true, "vtt": true}

var langNames = map[string]string{
	"en": "English", "de": "Deutsch", "es": "Español", "fr": "Français", "it": "Italiano",
	"ja": "日本語", "ko": "한국어", "pt": "Português", "zh": "中文", "ru": "Русский", "nl": "Nederlands",
	"sv": "Svenska", "pl": "Polski", "tr": "Türkçe", "ar": "العربية", "hi": "हिन्दी",
}

// subFor reports whether file belongs to the video called base (no extension):
// "Film.srt", "Film.en.srt", "Film.en.forced.srt". It returns the label.
func subFor(base, file string) (Sub, bool) {
	x := ext(file)
	if !subExt[x] {
		return Sub{}, false
	}
	stem := file[:len(file)-len(x)-1]
	if !strings.EqualFold(stem, base) && !(len(stem) > len(base)+1 && strings.EqualFold(stem[:len(base)], base) && stem[len(base)] == '.') {
		return Sub{}, false
	}
	rest := strings.Trim(stem[min(len(stem), len(base)):], ".")
	s := Sub{Label: "Subtitles"}
	if rest != "" {
		parts := strings.Split(strings.ToLower(rest), ".")
		code := parts[0]
		if n, ok := langNames[code[:min(2, len(code))]]; ok && len(code) <= 3 {
			s.Lang, s.Label = code, n
		} else {
			s.Label = rest
		}
		for _, p := range parts[1:] {
			if p == "forced" || p == "sdh" || p == "cc" {
				s.Label += " (" + p + ")"
			}
		}
	}
	return s, true
}

var (
	reSRTTime = regexp.MustCompile(`(\d{1,2}:\d\d:\d\d),(\d{1,3})`)
	reTag     = regexp.MustCompile(`</?(font|FONT)[^>]*>`)
)

// ToVTT turns subtitle file contents (SRT or VTT, UTF-8 or Latin-1) into WebVTT.
func ToVTT(raw []byte) string {
	if len(raw) >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF {
		raw = raw[3:]
	}
	var s string
	if utf8.Valid(raw) {
		s = string(raw)
	} else { // Latin-1 is the usual legacy encoding
		r := make([]rune, len(raw))
		for i, b := range raw {
			r[i] = rune(b)
		}
		s = string(r)
	}
	s = strings.ReplaceAll(strings.ReplaceAll(s, "\r\n", "\n"), "\r", "\n")
	if strings.HasPrefix(strings.TrimSpace(s), "WEBVTT") {
		return s
	}
	s = reSRTTime.ReplaceAllStringFunc(s, func(m string) string {
		g := reSRTTime.FindStringSubmatch(m)
		ms := (g[2] + "00")[:3]
		return g[1] + "." + ms
	})
	s = reTag.ReplaceAllString(s, "")
	return "WEBVTT\n\n" + strings.TrimSpace(s) + "\n"
}

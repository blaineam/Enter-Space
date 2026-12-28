//go:build play

package ui

import "embed"

// The Google Play edition carries only its own files, so the app bundle can be
// checked for the others (android/tools/play-words.mjs).
//
//go:embed web/index.html web/app.js web/play.js web/style.css web/icon.png web/licenses.txt
var files embed.FS

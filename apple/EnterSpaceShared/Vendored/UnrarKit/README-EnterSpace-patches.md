# Vendored UnrarKit (local SPM package)

UnrarKit's upstream `swiftpm` branch ships absolute symlinks pointing at
the original maintainer's machine (`/Users/dfrankel/Source Code/...`),
making the SPM checkout unusable on any other system. We vendor a
patched copy here so we can reference it via `XCLocalSwiftPackageReference`
in `EnterSpace.xcodeproj`.

Source: https://github.com/abbeycode/UnrarKit @ swiftpm (cad59aa)

Patches we apply on top of the swiftpm branch:
- Replace broken absolute symlinks in `Classes/public-headers/*` and
  `Libraries/unrar/public-headers/*` with file copies of the real headers.
- Rewrite framework-style `#import <UnrarKit/Foo.h>` to quoted
  `#import "Foo.h"` so SPM in-target compilation can find the headers
  (no umbrella module map at compile time).
- Add `cSettings`/`cxxSettings` header search paths to `Package.swift`
  pointing at `Classes/`, `Classes/Categories/`, and
  `../Libraries/unrar` so the quoted imports resolve.
- Rename `Classes/URKFileInfo.m` to `.mm` (the file transitively
  includes C++ headers that need Obj-C++ compilation).
- Cast the `URKCompressionMethod` / `URKHostOS` int→enum assignments in
  `URKFileInfo.mm` explicitly — Obj-C++ doesn't accept the implicit
  conversion the original `.m` did.
- Prepend `#include "raros.hpp"` plus `<stddef.h>` / `<wchar.h>` to
  `Libraries/unrar/public-headers/dll.hpp` so it's self-sufficient when
  SPM scans it as a module header.

When updating from upstream, re-apply these patches (or just maintain a
delta in a follow-up commit).

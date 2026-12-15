// swift-tools-version: 5.6
import PackageDescription

let package = Package(
    name: "UnrarKit",
    defaultLocalization: "en",
    products: [
        .library(
            name: "UnrarKit",
            targets: ["UnrarKit"]),
    ],
    targets: [
        .target(
            name: "UnrarKit",
            dependencies: ["unrar-lib"],
            path: "Classes",
            publicHeadersPath: "public-headers",
            cSettings: [
                // UnrarKit's source originally imports its sibling and the
                // unrar-lib headers via the framework-style
                // `#import <UnrarKit/Foo.h>` form. SPM doesn't set up a
                // self-referencing umbrella import for in-target compilation,
                // so we patched the imports to quoted form and point clang at
                // (a) this folder for the Obj-C headers, (b) Categories/ for
                // NSString+UnrarKit.h, and (c) the unrar-lib root for
                // `raros.hpp` / `dll.hpp`.
                .headerSearchPath("."),
                .headerSearchPath("Categories"),
                .headerSearchPath("../Libraries/unrar")
            ],
            cxxSettings: [
                .headerSearchPath("."),
                .headerSearchPath("Categories"),
                .headerSearchPath("../Libraries/unrar")
            ],
            linkerSettings: [
//                .linkedLibrary("c++"),
                .linkedLibrary("z")
            ]),
        .target(
            name: "unrar-lib",
            dependencies: [],
            path: "Libraries/unrar",
            sources: [
                "rar.cpp",
                "strlist.cpp",
                "strfn.cpp",
                "pathfn.cpp",
                "smallfn.cpp",
                "global.cpp",
                "file.cpp",
                "filefn.cpp",
                "filcreat.cpp",
                "archive.cpp",
                "arcread.cpp",
                "unicode.cpp",
                "system.cpp",
                "isnt.cpp",
                "crypt.cpp",
                "crc.cpp",
                "rawread.cpp",
                "encname.cpp",
                "resource.cpp",
                "match.cpp",
                "timefn.cpp",
                "rdwrfn.cpp",
                "consio.cpp",
                "options.cpp",
                "errhnd.cpp",
                "rarvm.cpp",
                "secpassword.cpp",
                "rijndael.cpp",
                "getbits.cpp",
                "sha1.cpp",
                "sha256.cpp",
                "blake2s.cpp",
                "hash.cpp",
                "extinfo.cpp",
                "extract.cpp",
                "volume.cpp",
                "find.cpp",
                "unpack.cpp",
                "headers.cpp",
                "threadpool.cpp",
                "rs16.cpp",
                "cmddata.cpp",
                "ui.cpp",
                "filestr.cpp",
                "recvol.cpp",
                "rs.cpp",
                "scantree.cpp",
                "qopen.cpp",
                "dll.cpp"],
            publicHeadersPath: "public-headers",
            cSettings: [
                .unsafeFlags([
                    "-Wno-return-type",
                    "-Wno-logical-op-parentheses",
                    "-Wno-conversion",
                    "-Wno-parentheses",
                    "-Wno-unused-function",
                    "-Wno-unused-variable",
                    "-Wno-switch",
                    "-Wno-unused-command-line-argument",
                    "-Wno-strict-prototypes",
                    "-Wno-conditional-uninitialized"]),
                .headerSearchPath(".")],
            cxxSettings: [
                .define("SILENT"),
                .define("RARDLL"),
                .headerSearchPath(".")],
            linkerSettings: [.linkedLibrary("c++")]),
        // Note: upstream's `UnrarKitTests` test target was dropped here —
        // its `Tests/` and `Tests-Bridging-Header.h` are removed from the
        // vendored copy to keep the repo small. See README-EnterSpace-patches.md.
    ]
)

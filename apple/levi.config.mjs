// levi.config.mjs — localization surfaces for Enter Space.
//
// Levi auto-discovers the .xcstrings catalogs and appstore-metadata files.
// This file pins what it can't guess: the deep audit's build settings.
// Run:   node ../../_shared/levi/levi.mjs audit "Enter Space" --deep
export default {
  name: 'Enter Space',

  // Deep audit (levi audit "Enter Space" --deep): the Mac app is the scheme
  // that builds every macOS target (app, Files/Share/Widgets extensions) and
  // the KeyStone/MediaStream/MillerKit packages they link.
  audit: { project: 'EnterSpace.xcodeproj', scheme: 'EnterSpace', destination: 'generic/platform=macOS' },
};

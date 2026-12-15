EnterSpaceShare — iOS Share Extension
=====================================

This folder contains the source files for an iOS Share Extension that adds
"Open in Enter Space" entries to the iOS / iPadOS share sheet.

The Xcode target itself has NOT been added to EnterSpace.xcodeproj in this
commit because EnterSpace.xcodeproj uses PBXFileSystemSynchronizedRootGroup
and adding a new app-extension target reliably from outside Xcode requires
hand-editing several pbxproj sections (PBXBuildFile, PBXContainerItemProxy,
PBXCopyFilesBuildPhase, PBXFileReference, PBXNativeTarget, PBXProject.targets,
XCBuildConfiguration, XCConfigurationList) plus matching the
fileSystemSynchronizedGroups pattern. Doing that here without Xcode would risk
silent corruption.

Manual activation (one-time):

  1. Open EnterSpace.xcodeproj in Xcode.
  2. File → New → Target → iOS → Share Extension.
       Product Name:        EnterSpaceShare
       Bundle Identifier:   com.blainemiller.ReSpace.EnterSpaceShare
       Embed In Application: EnterSpace
  3. Xcode generates a new EnterSpaceShare folder. Delete its
       ShareViewController.swift, Info.plist, and MainInterface.storyboard.
  4. In Finder, drag this folder's contents into the new target group:
       - Info.plist
       - EnterSpaceShare.entitlements
       - ShareViewController.swift
     Choose "Create folder references" and add to the EnterSpaceShare target.
  5. In the EnterSpaceShare target's Build Settings:
       - INFOPLIST_FILE = EnterSpaceShare/Info.plist
       - CODE_SIGN_ENTITLEMENTS = EnterSpaceShare/EnterSpaceShare.entitlements
  6. Add `EnterSpaceShared/SharedData.swift` to the EnterSpaceShare target's
     Compile Sources (already in the synchronized group; just check the box).

After activation the share sheet entry "Enter Space" will appear when the user
shares one or more files. The user picks an action button; the extension
copies items into the App Group's `ShareInbox/` directory and queues a
`PendingShareAction` record. The main app drains the queue on
`applicationDidBecomeActive` via `ShareEntryDispatcher.drainPendingShareActions()`.

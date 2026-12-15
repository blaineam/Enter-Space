# Provider Icons Setup Guide

## Overview
This guide explains how to add branded SVG icons for cloud providers to the Enter Space app.

## Asset Catalog Setup

### Step 1: Create the Icon Asset Folder

1. Open the project in Xcode
2. Navigate to `Assets.xcassets` in the project navigator
3. Right-click and select "New Folder"
4. Name it `ProviderIcons`

### Step 2: Add Provider Icons

For each cloud provider, you'll add an SVG icon as an image asset.

#### Finding Icons

**Recommended Sources:**
- [Simple Icons](https://simpleicons.org/) - 3000+ free SVG brand icons
- [DevIcon](https://devicon.dev/) - Developer-focused brand icons
- Official brand press kits/media assets

#### Naming Convention

Icon assets must follow this naming pattern: `provider-{type}`

Where `{type}` is the lowercase provider name as returned by rclone (matches `remote.type`).

**Examples:**
- `provider-s3` for Amazon S3
- `provider-dropbox` for Dropbox
- `provider-drive` for Google Drive
- `provider-onedrive` for Microsoft OneDrive
- `provider-b2` for Backblaze B2
- `provider-azureblob` for Azure Blob Storage
- `provider-gcs` for Google Cloud Storage

#### Adding an Icon to Xcode

1. Download the SVG file from your icon source
2. In Xcode, right-click on the `ProviderIcons` folder
3. Select "New Image Set"
4. Name it following the pattern above (e.g., `provider-s3`)
5. Drag the SVG file into the "Universal" slot
6. Configure the asset:
   - **Preserve Vector Data**: ✓ Yes (supports all sizes)
   - **Single Scale**: ✓ Yes (SVG is resolution-independent)
   - **Render As**: Choose based on icon:
     - **Template Image**: For dynamic coloring (grayscale icons)
     - **Original Image**: For branded colors (recommended for most providers)

### Step 3: Update the Known Providers List

If you add icons for new providers, update the `hasBrandedIcon` function in `EnterSpaceShared/Providers.swift`:

```swift
static func hasBrandedIcon(for providerName: String) -> Bool {
    let knownBrandedProviders = [
        "s3", "drive", "dropbox", "onedrive", "box", "mega",
        "pcloud", "b2", "azureblob", "swift", "gcs",
        "sharepoint", "webdav", "ftp", "sftp",
        // Add your new providers here
    ]
    return knownBrandedProviders.contains(providerName.lowercased())
}
```

## Priority Providers

### High Priority (Most Common)
1. **Amazon S3** - `provider-s3`
2. **Google Drive** - `provider-drive`
3. **Dropbox** - `provider-dropbox`
4. **Microsoft OneDrive** - `provider-onedrive`
5. **Box** - `provider-box`
6. **Backblaze B2** - `provider-b2`
7. **Azure Blob Storage** - `provider-azureblob`
8. **Google Cloud Storage** - `provider-gcs`
9. **Mega** - `provider-mega`
10. **pCloud** - `provider-pcloud`

### Medium Priority
11. **WebDAV** - `provider-webdav`
12. **FTP** - `provider-ftp`
13. **SFTP** - `provider-sftp`
14. **SharePoint** - `provider-sharepoint`
15. **Swift (OpenStack)** - `provider-swift`
16. **Wasabi** - `provider-wasabi`

### Low Priority (Use SF Symbol Fallbacks)
These providers use built-in SF Symbols and don't need branded icons:
- Local (`internaldrive`)
- SMB/NFS (`network`)
- Crypt (`lock.shield`)
- Compress (`archivebox`)
- Union (`arrow.triangle.merge`)
- HTTP (`globe`)
- Unknown providers (`cloud`)

## Fallback System

The app uses a three-tier fallback system:

1. **Branded SVG Asset**: If available in `Assets.xcassets/ProviderIcons/`
2. **SF Symbol Fallback**: For providers without branding (see `fallbackIcon` in `Providers.swift`)
3. **Generic Cloud Icon**: Ultimate fallback for unknown providers

This ensures the UI always has an appropriate icon.

## Testing

After adding icons:

1. **Build the app** for both iOS and macOS
2. **Test NewRemoteView**:
   - Tap/click "+" to add a remote
   - Verify branded icons appear in the provider picker
   - Check that fallback SF Symbols work for providers without icons
3. **Test Main Remotes List**:
   - Add remotes of different types
   - Verify each shows the correct icon
   - iOS: Check icon color changes based on File Provider status
   - macOS: Check icon appears next to checkbox

## Troubleshooting

### Icon Not Appearing
- Verify the asset name matches the pattern: `provider-{type}`
- Check that the provider type is in the `knownBrandedProviders` list
- Ensure "Preserve Vector Data" is enabled
- Try cleaning the build folder (Cmd+Shift+K)

### Icon Wrong Size/Stretched
- Verify "Single Scale" is enabled
- Check "Preserve Vector Data" is enabled
- Ensure the SVG has proper viewBox dimensions

### Icon Wrong Color
- For dynamic coloring: Set "Render As" to "Template Image"
- For branded colors: Set "Render As" to "Original Image"

## Files Modified

This implementation touched the following files:

1. **EnterSpace/Views/ProviderIcon.swift** - Reusable icon component (NEW)
2. **EnterSpaceShared/Providers.swift** - Icon mapping extension
3. **EnterSpace/RemoteManager/NewRemoteView.swift** - Provider picker with icons
4. **EnterSpace/ContentView.swift** - Remotes list with icons (iOS & macOS)

# Provider Icons - SVG Files

This directory contains SVG icons for various cloud storage providers. These files are ready to be added to your Xcode Assets.xcassets as image sets.

## Available Icons

The following provider icons have been sourced and are ready to use:

### High Priority Cloud Storage Providers ✅

1. **provider-s3.svg** - Amazon S3 (from Simple Icons)
2. **provider-drive.svg** - Google Drive (from Simple Icons)
3. **provider-dropbox.svg** - Dropbox (from Simple Icons)
4. **provider-onedrive.svg** - Microsoft OneDrive (Microsoft logo from Simple Icons)
5. **provider-box.svg** - Box (from Simple Icons)
6. **provider-b2.svg** - Backblaze B2 (from Simple Icons)
7. **provider-azureblob.svg** - Microsoft Azure Blob Storage (from Simple Icons)
8. **provider-gcs.svg** - Google Cloud Storage (from Simple Icons)
9. **provider-mega.svg** - MEGA (from Simple Icons)
10. **provider-pcloud.svg** - pCloud (from UXWing)
11. **provider-wasabi.svg** - Wasabi (from Simple Icons)

### Self-Hosted & Open Source Solutions ✅

12. **provider-nextcloud.svg** - Nextcloud (from Simple Icons)
13. **provider-owncloud.svg** - ownCloud (from Simple Icons)
14. **provider-seafile.svg** - Seafile (from Simple Icons)

### Microsoft Enterprise ✅

15. **provider-sharepoint.svg** - SharePoint (from UXWing)

### International Providers ✅

16. **provider-yandex.svg** - Yandex Disk (from Simple Icons)

### Cloud Infrastructure Providers ✅

17. **provider-alibabacloud.svg** - Alibaba Cloud Object Storage (from Simple Icons)
18. **provider-oracleobjectstorage.svg** - Oracle Cloud Object Storage (from Simple Icons)
19. **provider-digitaloceanspaces.svg** - DigitalOcean Spaces (from Simple Icons)
20. **provider-akamai.svg** - Akamai NetStorage (from Simple Icons)

### Archive & Specialty Storage ✅

21. **provider-internetarchive.svg** - Internet Archive (from Simple Icons)

### File Transfer Protocols ✅

22. **provider-ftp.svg** - FTP (FileZilla icon from Simple Icons)
23. **provider-sftp.svg** - SFTP (FileZilla icon from Simple Icons)
24. **provider-swift.svg** - Swift/OpenStack (OpenStack icon from Simple Icons)

## How to Add to Xcode

1. Open your Xcode project
2. Navigate to `Assets.xcassets`
3. Create a folder named `ProviderIcons` (if not already created)
4. For each SVG file in this directory:
   - Right-click on `ProviderIcons` folder → "New Image Set"
   - Name it exactly as shown above (e.g., `provider-s3`)
   - Drag the corresponding SVG file into the "Universal" slot
   - Configure the asset:
     - ✅ **Preserve Vector Data**: Yes
     - ✅ **Single Scale**: Yes
     - **Render As**: Original Image (for branded colors)

## Icons Not Available (Using SF Symbol Fallbacks)

The following providers don't have dedicated brand icons and will use SF Symbol fallbacks:

- **WebDAV** - Uses SF Symbol fallback (globe)
- **Jottacloud** - No reliable icon source found (uses cloud fallback)
- **Mail.ru** - Not available in icon libraries (uses cloud fallback)
- **Koofr** - Small provider without public brand assets (uses cloud fallback)
- **QingStor** - No icon available (uses cloud fallback)
- Local, SMB, NFS - Use SF Symbol fallbacks (internaldrive, network)
- Crypt, Compress, Union, HTTP, Memory, Alias, Cache - Use SF Symbol fallbacks

## Icon Sources & Licenses

All icons are from free, open-source collections:

- **Simple Icons** (simpleicons.org) - CC0 1.0 Universal license
- **UXWing** (uxwing.com) - Free for commercial use, no attribution required

### References

- [Simple Icons](https://simpleicons.org/)
- [Simple Icons GitHub](https://github.com/simple-icons/simple-icons)
- [UXWing pCloud Icon](https://uxwing.com/pcloud-icon/)

## Testing

After adding these icons to Assets.xcassets:

1. Build the project for both iOS and macOS
2. Test the provider picker in NewRemoteView
3. Test the main remotes list in ContentView
4. Verify all icons display correctly at different sizes
5. Check that fallback SF Symbols work for providers without icons

## Need More Icons?

If you need icons for additional providers:

1. Visit [Simple Icons](https://simpleicons.org/) and search for the provider
2. Use the slug name format: `provider-{name}` (e.g., `provider-nextcloud`)
3. Download the SVG from jsdelivr CDN: `https://cdn.jsdelivr.net/npm/simple-icons@latest/icons/{slug}.svg`
4. Add the icon following the steps above
5. Update `Providers.swift` to add the provider name to `knownBrandedProviders` array

## Current Implementation Status

✅ Code implementation complete:
- ProviderIcon.swift component created
- Providers.swift extension added
- NewRemoteView picker updated
- ContentView (iOS & macOS) updated

⏳ Pending:
- Add SVG files to Assets.xcassets in Xcode (manual step)
- Build and test the app

Once you add these SVGs to your Xcode asset catalog, the app will automatically use them!

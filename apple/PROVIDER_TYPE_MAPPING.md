# rclone Provider Type Mapping

This document maps rclone's internal type values to their human-readable descriptions shown in the "Add Remote" picker.

## Format

| rclone Type | Icon File | Human-Readable Description |
|-------------|-----------|----------------------------|

## Cloud Storage Providers

### Major Cloud Storage

| rclone Type | Icon File | Human-Readable Description |
|-------------|-----------|----------------------------|
| `s3` | `provider-s3.svg` | Amazon S3 Compliant Storage Providers |
| `drive` | `provider-drive.svg` | Google Drive |
| `dropbox` | `provider-dropbox.svg` | Dropbox |
| `onedrive` | `provider-onedrive.svg` | Microsoft OneDrive |
| `box` | `provider-box.svg` | Box |
| `mega` | `provider-mega.svg` | Mega |
| `pcloud` | `provider-pcloud.svg` | pCloud |

### Cloud Infrastructure Providers

| rclone Type | Icon File | Human-Readable Description |
|-------------|-----------|----------------------------|
| `b2` | `provider-b2.svg` | Backblaze B2 |
| `azureblob` | `provider-azureblob.svg` | Microsoft Azure Blob Storage |
| `gcs` | `provider-gcs.svg` | Google Cloud Storage |
| `swift` | `provider-swift.svg` | OpenStack Swift (Object Storage) |
| `wasabi` | `provider-wasabi.svg` | Wasabi Object Storage |
| `alibabacloud` | `provider-alibabacloud.svg` | Alibaba Cloud Object Storage (OSS) |
| `oracleobjectstorage` | `provider-oracleobjectstorage.svg` | Oracle Cloud Infrastructure Object Storage |
| `digitaloceanspaces` | `provider-digitaloceanspaces.svg` | DigitalOcean Spaces |
| `akamai` | `provider-akamai.svg` | Akamai NetStorage |

## Self-Hosted Solutions

| rclone Type | Icon File | Human-Readable Description |
|-------------|-----------|----------------------------|
| `nextcloud` | `provider-nextcloud.svg` | Nextcloud |
| `owncloud` | `provider-owncloud.svg` | ownCloud |
| `seafile` | `provider-seafile.svg` | Seafile |
| `webdav` | *(SF Symbol: globe)* | WebDAV |

## Microsoft Enterprise

| rclone Type | Icon File | Human-Readable Description |
|-------------|-----------|----------------------------|
| `sharepoint` | `provider-sharepoint.svg` | Microsoft SharePoint |

## International Providers

| rclone Type | Icon File | Human-Readable Description |
|-------------|-----------|----------------------------|
| `yandex` | `provider-yandex.svg` | Yandex Disk |
| `mailru` | *(SF Symbol: cloud)* | Mail.ru Cloud |

## Archive & Specialty Storage

| rclone Type | Icon File | Human-Readable Description |
|-------------|-----------|----------------------------|
| `internetarchive` | `provider-internetarchive.svg` | Internet Archive |
| `jottacloud` | *(SF Symbol: cloud)* | Jottacloud |
| `koofr` | *(SF Symbol: cloud)* | Koofr |
| `qingstor` | *(SF Symbol: cloud)* | QingCloud Object Storage |

## File Transfer Protocols

| rclone Type | Icon File | Human-Readable Description |
|-------------|-----------|----------------------------|
| `ftp` | `provider-ftp.svg` | FTP |
| `sftp` | `provider-sftp.svg` | SSH/SFTP |
| `http` | *(SF Symbol: globe)* | HTTP |
| `https` | *(SF Symbol: globe)* | HTTPS |

## Network File Systems

| rclone Type | Icon File | Human-Readable Description |
|-------------|-----------|----------------------------|
| `local` | *(SF Symbol: internaldrive)* | Local Filesystem |
| `smb` | *(SF Symbol: network)* | SMB / CIFS |
| `nfs` | *(SF Symbol: network)* | NFS |

## Virtual/Wrapper Remotes

These are rclone virtual backends that wrap other remotes:

| rclone Type | Icon File | Human-Readable Description |
|-------------|-----------|----------------------------|
| `crypt` | *(SF Symbol: lock.shield)* | Encrypt/Decrypt a remote |
| `compress` | *(SF Symbol: archivebox)* | Compress a remote |
| `cache` | *(SF Symbol: arrow.clockwise)* | Cache a remote |
| `chunker` | *(SF Symbol: square.split.2x2)* | Chunk large files |
| `union` | *(SF Symbol: arrow.triangle.merge)* | Union of multiple remotes |
| `alias` | *(SF Symbol: link)* | Alias for an existing remote |
| `memory` | *(SF Symbol: memorychip)* | In memory object storage |

## Common rclone Types You Might See

Some providers have multiple type names or aliases:

- **Amazon S3 Ecosystem:**
  - `s3` - Generic S3-compatible storage
  - `aws` - AWS S3 (may appear in some configs)

- **Google Ecosystem:**
  - `drive` - Google Drive (consumer)
  - `google cloud storage` or `gcs` - Google Cloud Storage (enterprise)

- **Microsoft Ecosystem:**
  - `onedrive` - OneDrive (consumer)
  - `sharepoint` - SharePoint (enterprise)
  - `azureblob` - Azure Blob Storage (cloud infrastructure)

## How to Find the Type Value

The rclone type is stored in two places:

1. **In rclone config file** (`~/.config/rclone/rclone.conf`):
   ```ini
   [my-remote-name]
   type = s3
   ```

2. **In the Provider struct** (`EnterSpaceShared/Providers.swift`):
   ```swift
   let name: String        // This is the rclone type ("s3", "drive", etc.)
   let description: String // This is the human-readable name
   ```

3. **In the Remote struct** (returned by rclone):
   ```swift
   let type: String        // The rclone type value
   ```

## Adding New Provider Icons

When adding a new provider icon:

1. **Find the rclone type:**
   - Run `rclone config` and check the type field
   - Or check the rclone documentation

2. **Name the SVG file:**
   ```
   provider-{rclone-type}.svg
   ```
   Examples:
   - `s3` → `provider-s3.svg`
   - `drive` → `provider-drive.svg`
   - `azureblob` → `provider-azureblob.svg`

3. **Add to Xcode Assets:**
   - Create image set named: `provider-{rclone-type}`
   - Add SVG to Universal slot
   - Enable "Preserve Vector Data"

4. **Update Providers.swift:**
   - Add the type name to `knownBrandedProviders` array in the `hasBrandedIcon` function

## Notes

- rclone type names are **case-insensitive** in config files
- Our code normalizes them to **lowercase** for matching
- Icon asset names in Xcode should be **lowercase**
- The human-readable descriptions come from rclone's provider definitions
- Some providers may have slightly different descriptions across rclone versions

## References

- [rclone Documentation](https://rclone.org/)
- [rclone Supported Providers List](https://rclone.org/#providers)
- Provider definitions: Fetched via `rclone config providers` command

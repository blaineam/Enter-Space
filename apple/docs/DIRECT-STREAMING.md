# Direct (in-process) media streaming

Remote audio is streamed to AVPlayer **without a localhost server** so playback
survives iOS backgrounding.

## Path

```
AVPlayer ─ espace-direct:///<remote>/<path>
   └ MediaStream: DirectStreamingResourceLoader (AVAssetResourceLoaderDelegate)
        ├ contentInformationRequest → MediaStreamConfiguration.directSizeProvider
        └ dataRequest ranges (256 KB growing to 2 MB chunks, cancellable)
             → MediaStreamConfiguration.directRangeReader
                └ DirectRcloneInterface.readRange / fileSize   (concurrent Go lane)
                     └ Go: rclone.ReadRange → obj.Open(fs.RangeOption)
```

* Go: `EnterSpaceShared/rclone/rclone.go` `ReadRange(remotePath, offset, length)`.
  Capped at `MaxReadRangeBytes` (8 MB); at/after EOF returns zero bytes, straddling
  EOF returns the tail; the reader is always closed. Tests: `readrange_test.go`.
* Swift: `DirectRcloneInterface.readRange` / `fileSize` run on the **concurrent**
  lane (`goConcurrentQueue`, 40 wide), not the serial `goOperationsQueue`: a player
  issues overlapping ranges and seeks cancel/reissue them, and a slow remote read on
  the serial queue would stall every listing behind it. A ranged read holds no
  app-group file lock, so it is safe across suspension (see `AppSuspensionGate`).
* App: `RemoteFileAudioMediaItem.loadAudioURL()` returns the direct URL while
  `MediaStreamConfiguration.backgroundAudioEnabled` is true (it is false when
  "encrypt downloads" is on, which keeps the RC route). Video still uses RC.
* `MediaDownloadManager` downloads `espace-direct://` sources through the same reader.

Requires a MediaStream release containing `DirectStreamingResourceLoader`
(branch `feat/direct-ranged-loader`).

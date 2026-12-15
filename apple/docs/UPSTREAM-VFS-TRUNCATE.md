# Upstream draft: VFS cache re-extends a file shrunk before it was cached

Status: **draft, not filed.** Fixed in the Enter Space rclone fork
(`vfs/vfscache/item.go`, `WriteAtNoOverwrite`). Checked against
`rclone/rclone` master at `4f19e9cd6` (2026-10-09): not fixed there; nothing
on master touches the path.

---

## Issue

**Title:** vfs: truncating an uncached file with `--vfs-cache-mode full` is undone on close

### What happens

With `--vfs-cache-mode full` (also `writes`), shrinking a file none of whose
bytes are in the VFS cache does not stick. `truncate -s 4 file` on a mount of a
10-byte file reports success, but the object on the remote is still 10 bytes,
with the original content, once the file is closed and written back.

### Reproduce

```go
opt := vfscommon.Opt
opt.CacheMode = vfscommon.CacheModeFull
r, vfs := newTestVFSOpt(t, &opt)
r.WriteObject(ctx, "file1", "0123456789", t1)

node, _ := vfs.Stat("file1")
_ = node.Truncate(4)
vfs.WaitForWriters(10 * time.Second)
// remote "file1" is still "0123456789", want "0123"
```

Reproduces with any `--vfs-read-ahead`, with `--vfs-write-back 0` and the
default 5s, against `local` and `alias` remotes.

### Why

1. `File.Truncate` with no open writers opens the file and calls
   `Item.Truncate(4)`. The cache file is truncated to 4 bytes (sparse, nothing
   downloaded), `item.info.Rs` is clipped to `[0,4)` (empty), and the item is
   marked dirty.
2. On close, `_actualClose` sees a dirty item and calls `_ensure(0, 4)` to bring
   in the bytes it does not have.
3. The downloader it starts reads the object from offset 0 and keeps going past
   4: it reads in chunks and read-ahead, not to the requested end.
4. `Item.WriteAtNoOverwrite` writes every byte it is handed into any range not
   already present. Everything is absent, so it writes all 10 bytes, extending
   the cache file back to its original size.
5. That file is what gets uploaded.

### Fix

`WriteAtNoOverwrite` should never write past the size of a **dirty** item. A
dirty item's size is the size the user gave it, so the remote's bytes beyond it
are by definition stale. The bytes past the size are reported as processed but
skipped, which is how the downloader already treats present data, so it stops
on its own.

Clean items are left alone: their size can be unknown (`-1`) or stale relative
to the object, and nothing past it is ever the user's.

```diff
--- a/vfs/vfscache/item.go
+++ b/vfs/vfscache/item.go
@@ func (item *Item) WriteAtNoOverwrite(b []byte, off int64) (n int, skipped int, err error) {
 		nn int
 	)
 
+	// A dirty item's size is the size the user gave it, so the remote's
+	// bytes beyond it must never land in the cache file. Without this a
+	// file shrunk by Truncate before any of it was cached was silently
+	// re-extended.
+	//
+	// The bytes past the size are reported processed-but-skipped, so the
+	// downloader stops on its own as it would for already present data.
+	beyond := 0
+	if item.info.Dirty && item.info.Size >= 0 && off+int64(len(b)) > item.info.Size {
+		keep := max(item.info.Size-off, 0)
+		beyond = len(b) - int(keep)
+		b = b[:keep]
+		r.Size = keep
+		foundRanges = item.info.Rs.FindAll(r)
+	}
+
 	// Write the range out ignoring already written chunks
@@
 	}
+	if err == nil {
+		n += beyond
+		skipped += beyond
+	}
 	item.mu.Unlock()
 	return n, skipped, err
 }
```

`item.info.Size` is kept current under `item.mu` by `_truncate` and by
`WriteAt` when it extends the file, and `WriteAtNoOverwrite` holds the same
lock, so a truncate racing a running downloader is clipped correctly too.

## PR

**Title:** `vfs: fix truncate of an uncached file being undone on close`

**Body:**

> With `--vfs-cache-mode full`, shrinking a file none of whose bytes were cached
> was undone when the file was closed: `_actualClose` calls `_ensure(0, size)`,
> the downloader reads past `size`, and `WriteAtNoOverwrite` wrote the remote's
> old tail back over the truncation, so the original file was uploaded again.
>
> `WriteAtNoOverwrite` now never writes past the size of a dirty item; the
> excess is reported as skipped so the downloader stops as it does for present
> data. Clean items are unchanged.
>
> Test: `TestRWFileHandleTruncateUncached` in `vfs/read_write_test.go`
> (`--vfs-write-back 0` and the test write-back delay). It fails before the fix
> with the remote still holding `0123456789` and passes after.
> `go test ./vfs/...` passes.

In the fork the test is `vfs/truncate_uncached_test.go`
(`TestTruncateUncachedFileShrinks`); upstream's convention puts it in
`vfs/read_write_test.go`, so move it there for the PR. The Enter Space bridge
test `TestSetAttrTruncateOfUncachedFile` (`librclone/vfsbridge`) covers the
same path through FSKit's `setattr(size)` and is no longer skipped.

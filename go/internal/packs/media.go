package packs

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"image"
	"image/jpeg"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"sync"
)

// Opener reads a byte range of a stored file. count < 0 means to the end.
// The in-process rclone provides it; tests fake it.
type Opener interface {
	Open(ctx context.Context, fsName, p string, offset, count int64) (io.ReadCloser, int64, error)
}

// RangeFile adapts an Opener to io.ReadSeeker so http.ServeContent can answer
// Range requests (seeking in a song or a movie) without downloading the file.
type RangeFile struct {
	ctx      context.Context
	open     Opener
	fs, path string
	size     int64
	pos      int64
	cur      io.ReadCloser
}

// NewRangeFile opens p for reading; size comes from the index.
func NewRangeFile(ctx context.Context, o Opener, fsName, p string, size int64) *RangeFile {
	return &RangeFile{ctx: ctx, open: o, fs: fsName, path: p, size: size}
}

func (r *RangeFile) Read(b []byte) (int, error) {
	if r.pos >= r.size {
		return 0, io.EOF
	}
	if r.cur == nil {
		rc, _, err := r.open.Open(r.ctx, r.fs, r.path, r.pos, -1)
		if err != nil {
			return 0, err
		}
		r.cur = rc
	}
	n, err := r.cur.Read(b)
	r.pos += int64(n)
	return n, err
}

// Seek moves the read position; the next Read reopens at the new offset.
func (r *RangeFile) Seek(off int64, whence int) (int64, error) {
	var p int64
	switch whence {
	case io.SeekStart:
		p = off
	case io.SeekCurrent:
		p = r.pos + off
	case io.SeekEnd:
		p = r.size + off
	default:
		return 0, errors.New("bad whence")
	}
	if p < 0 {
		return 0, errors.New("negative position")
	}
	if p != r.pos && r.cur != nil {
		_ = r.cur.Close()
		r.cur = nil
	}
	r.pos = p
	return p, nil
}

// Close ends the open transfer.
func (r *RangeFile) Close() error {
	if r.cur != nil {
		err := r.cur.Close()
		r.cur = nil
		return err
	}
	return nil
}

// Thumbs makes and caches small JPEGs of stored pictures.
type Thumbs struct {
	Dir  string // cache folder
	Max  int64  // largest source picture to download
	mu   sync.Mutex
	busy map[string]chan struct{}
}

// Get returns a JPEG no larger than side pixels. A cached one costs no download.
func (t *Thumbs) Get(ctx context.Context, o Opener, fsName, p string, size int64, mod int64, side int) ([]byte, error) {
	if side < 32 || side > 1024 {
		side = 320
	}
	if t.Max <= 0 {
		t.Max = 60 << 20
	}
	if size > t.Max {
		return nil, errors.New("picture too large for a preview")
	}
	sum := sha256.Sum256([]byte(fsName + "\x00" + p + "\x00" + strconv.FormatInt(size, 10) + "\x00" + strconv.FormatInt(mod, 10) + "\x00" + strconv.Itoa(side)))
	key := hex.EncodeToString(sum[:16])
	file := filepath.Join(t.Dir, key+".jpg")
	if b, err := os.ReadFile(file); err == nil {
		return b, nil
	}
	// One download per picture even when the page asks for it twice.
	t.mu.Lock()
	if t.busy == nil {
		t.busy = map[string]chan struct{}{}
	}
	if ch, ok := t.busy[key]; ok {
		t.mu.Unlock()
		select {
		case <-ch:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
		return os.ReadFile(file)
	}
	ch := make(chan struct{})
	t.busy[key] = ch
	t.mu.Unlock()
	defer func() { t.mu.Lock(); delete(t.busy, key); t.mu.Unlock(); close(ch) }()

	rc, _, err := o.Open(ctx, fsName, p, 0, -1)
	if err != nil {
		return nil, err
	}
	defer func() { _ = rc.Close() }()
	img, done, err := decodePicture(io.LimitReader(rc, t.Max))
	if err != nil {
		return nil, err
	}
	defer done()
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, shrink(img, side), &jpeg.Options{Quality: 75}); err != nil {
		return nil, err
	}
	if os.MkdirAll(t.Dir, 0o700) == nil {
		_ = os.WriteFile(file, buf.Bytes(), 0o600)
	}
	return buf.Bytes(), nil
}

// shrink box-filters img down so its longest side is at most side.
func shrink(img image.Image, side int) image.Image {
	b := img.Bounds()
	w, h := b.Dx(), b.Dy()
	if w <= side && h <= side {
		return img
	}
	nw, nh := side, side
	if w > h {
		nh = max(1, h*side/w)
	} else {
		nw = max(1, w*side/h)
	}
	out := image.NewRGBA(image.Rect(0, 0, nw, nh))
	for y := 0; y < nh; y++ {
		y0, y1 := b.Min.Y+y*h/nh, b.Min.Y+(y+1)*h/nh
		if y1 <= y0 {
			y1 = y0 + 1
		}
		for x := 0; x < nw; x++ {
			x0, x1 := b.Min.X+x*w/nw, b.Min.X+(x+1)*w/nw
			if x1 <= x0 {
				x1 = x0 + 1
			}
			var r, g, bl, a, n uint64
			for yy := y0; yy < y1; yy++ {
				for xx := x0; xx < x1; xx++ {
					cr, cg, cb, ca := img.At(xx, yy).RGBA()
					r, g, bl, a, n = r+uint64(cr), g+uint64(cg), bl+uint64(cb), a+uint64(ca), n+1
				}
			}
			o := out.PixOffset(x, y)
			out.Pix[o], out.Pix[o+1], out.Pix[o+2], out.Pix[o+3] = uint8(r/n>>8), uint8(g/n>>8), uint8(bl/n>>8), uint8(a/n>>8)
		}
	}
	return out
}

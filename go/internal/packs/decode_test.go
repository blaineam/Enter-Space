package packs

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"hash/crc32"
	"os"
	"path/filepath"
	"sync"
	"testing"

	"github.com/blaineam/enter-space/go/internal/packs/fakeremote"
)

// statingSize returns b, a PNG, with another width and height in its header.
func statingSize(b []byte, w, h uint32) []byte {
	b = bytes.Clone(b)
	binary.BigEndian.PutUint32(b[16:], w)
	binary.BigEndian.PutUint32(b[20:], h)
	binary.BigEndian.PutUint32(b[29:], crc32.ChecksumIEEE(b[12:29]))
	return b
}

func TestAPictureWithTooManyPixelsIsNotDecoded(t *testing.T) {
	small := encPNG(pic(40, 30, 0))
	for _, d := range [][2]uint32{{20_000, 20_000}, {1 << 30, 1}, {1<<31 - 1, 1<<31 - 1}} {
		if _, _, err := decodePicture(bytes.NewReader(statingSize(small, d[0], d[1]))); err == nil {
			t.Errorf("%dx%d was opened", d[0], d[1])
		}
	}
	big := statingSize(small, 11_000, 10_001)
	p := filepath.Join(t.TempDir(), "x.png")
	_ = os.WriteFile(p, big, 0o600)
	if _, err := PerceptualHashFile(p); !errors.Is(err, errTooManyPixels) {
		t.Errorf("compare: %v", err)
	}
	r := fakeremote.New()
	r.Put("x.png", big, t0, "")
	if _, err := (&Thumbs{Dir: t.TempDir()}).Get(context.Background(), r, "r:", "x.png", int64(len(big)), 1, 200); !errors.Is(err, errTooManyPixels) {
		t.Errorf("preview: %v", err)
	}
}

func TestPicturesShareOneAllowance(t *testing.T) {
	for name, b := range map[string][]byte{"png": encPNG(pic(300, 200, 0)), "jpg": encJPG(pic(300, 200, 1))} {
		img, done, err := decodePicture(bytes.NewReader(b))
		if err != nil || img.Bounds().Dx() != 300 || img.Bounds().Dy() != 200 {
			t.Fatalf("%s: %v", name, err)
		}
		if decoded.pixels != 300*200 {
			t.Errorf("%s: %d pixels counted", name, decoded.pixels)
		}
		done()
	}
	// With nearly all of it in use the next one waits its turn, and a broken one gives its share back.
	decoded.Lock()
	decoded.pixels = maxPixels - 10
	decoded.Unlock()
	var wg sync.WaitGroup
	started, finished := make(chan struct{}), make(chan struct{})
	wg.Go(func() {
		close(started)
		_, done, err := decodePicture(bytes.NewReader(encPNG(pic(300, 200, 0))))
		if err != nil {
			t.Error(err)
			return
		}
		decoded.Lock()
		if decoded.pixels > maxPixels {
			t.Errorf("%d pixels open at once", decoded.pixels)
		}
		decoded.Unlock()
		close(finished)
		done()
	})
	<-started
	decoded.Lock()
	decoded.pixels = 0
	decoded.Unlock()
	decoded.free.Broadcast()
	<-finished
	wg.Wait()
	whole := encPNG(pic(300, 200, 0))
	if _, _, err := decodePicture(bytes.NewReader(whole[:len(whole)/2])); err == nil || decoded.pixels != 0 {
		t.Errorf("a cut-off picture: %v, %d pixels still counted", err, decoded.pixels)
	}
}

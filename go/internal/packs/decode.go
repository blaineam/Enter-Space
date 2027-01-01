package packs

import (
	"bytes"
	"errors"
	"image"
	"io"
	"sync"
)

// maxPixels is the largest picture opened, and how much is open at once: a
// decoded picture takes 4 to 8 bytes a pixel, whatever its file size. It covers
// 108-megapixel phone photos.
const maxPixels = 110_000_000

var errTooManyPixels = errors.New("picture has too many pixels to open")

// decoded counts the pixels open right now.
var decoded = struct {
	sync.Mutex
	free   *sync.Cond
	pixels int64
}{}

func init() { decoded.free = sync.NewCond(&decoded.Mutex) }

// decodePicture reads the size a picture states before decoding it, refuses one
// above maxPixels, and waits while others fill the allowance. Call done once
// the picture is no longer needed.
func decodePicture(r io.Reader) (img image.Image, done func(), err error) {
	var head bytes.Buffer
	cfg, _, err := image.DecodeConfig(io.TeeReader(r, &head))
	if err != nil {
		return nil, nil, err
	}
	if cfg.Width <= 0 || cfg.Height <= 0 || int64(cfg.Width) > maxPixels/int64(cfg.Height) {
		return nil, nil, errTooManyPixels
	}
	n := int64(cfg.Width) * int64(cfg.Height)
	decoded.Lock()
	for decoded.pixels+n > maxPixels {
		decoded.free.Wait()
	}
	decoded.pixels += n
	decoded.Unlock()
	done = func() {
		decoded.Lock()
		decoded.pixels -= n
		decoded.Unlock()
		decoded.free.Broadcast()
	}
	img, _, err = image.Decode(io.MultiReader(&head, r))
	if err != nil {
		done()
		return nil, nil, err
	}
	return img, done, nil
}

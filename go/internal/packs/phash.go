package packs

import (
	"errors"
	"image"
	"image/draw"
	"math"
	"math/bits"
	"os"
	"strings"

	// Decoders for the formats people keep photos in.
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"

	_ "golang.org/x/image/bmp"
	_ "golang.org/x/image/tiff"
	_ "golang.org/x/image/webp"
)

// IsImage says whether the name is a picture this build can compare.
func IsImage(name string) bool {
	switch strings.ToLower(name[strings.LastIndex(name, ".")+1:]) {
	case "jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp":
		return strings.Contains(name, ".")
	}
	return false
}

// Distance is the number of differing bits between two perceptual hashes.
func Distance(a, b uint64) int { return bits.OnesCount64(a ^ b) }

// PerceptualHashFile decodes a picture and returns its 64-bit hash.
func PerceptualHashFile(p string) (uint64, error) {
	f, err := os.Open(p)
	if err != nil {
		return 0, err
	}
	defer func() { _ = f.Close() }()
	img, done, err := decodePicture(f)
	if err != nil {
		return 0, err
	}
	defer done()
	return PerceptualHash(img)
}

const hashSide = 32

// PerceptualHash is the classic DCT hash: shrink to 32x32 grey, take the 8x8
// lowest frequencies, set a bit where a coefficient is above the median. Resizing,
// re-compression and mild colour changes barely move it.
func PerceptualHash(img image.Image) (uint64, error) {
	b := img.Bounds()
	if b.Dx() < 2 || b.Dy() < 2 {
		return 0, errors.New("picture too small")
	}
	// Flatten onto white so transparency does not decide the hash, then box-filter down.
	rgba := image.NewRGBA(b)
	draw.Draw(rgba, b, image.White, image.Point{}, draw.Src)
	draw.Draw(rgba, b, img, b.Min, draw.Over)
	var grey [hashSide][hashSide]float64
	for y := 0; y < hashSide; y++ {
		y0, y1 := b.Min.Y+y*b.Dy()/hashSide, b.Min.Y+(y+1)*b.Dy()/hashSide
		if y1 <= y0 {
			y1 = y0 + 1
		}
		for x := 0; x < hashSide; x++ {
			x0, x1 := b.Min.X+x*b.Dx()/hashSide, b.Min.X+(x+1)*b.Dx()/hashSide
			if x1 <= x0 {
				x1 = x0 + 1
			}
			var sum float64
			var n int
			for yy := y0; yy < y1 && yy < b.Max.Y; yy++ {
				for xx := x0; xx < x1 && xx < b.Max.X; xx++ {
					o := rgba.PixOffset(xx, yy)
					sum += 0.299*float64(rgba.Pix[o]) + 0.587*float64(rgba.Pix[o+1]) + 0.114*float64(rgba.Pix[o+2])
					n++
				}
			}
			grey[y][x] = sum / float64(n)
		}
	}
	// Separable 2D DCT-II, only the 8x8 corner is kept.
	var cosT [8][hashSide]float64
	for u := 0; u < 8; u++ {
		for x := 0; x < hashSide; x++ {
			cosT[u][x] = math.Cos(float64(2*x+1) * float64(u) * math.Pi / (2 * hashSide))
		}
	}
	var rows [hashSide][8]float64
	for y := 0; y < hashSide; y++ {
		for u := 0; u < 8; u++ {
			var s float64
			for x := 0; x < hashSide; x++ {
				s += grey[y][x] * cosT[u][x]
			}
			rows[y][u] = s
		}
	}
	var dct [64]float64
	for v := 0; v < 8; v++ {
		for u := 0; u < 8; u++ {
			var s float64
			for y := 0; y < hashSide; y++ {
				s += rows[y][u] * cosT[v][y]
			}
			dct[v*8+u] = s
		}
	}
	// Median of all but the DC term, which only says how bright the picture is.
	rest := append([]float64(nil), dct[1:]...)
	med := median(rest)
	var h uint64
	for i, v := range dct {
		if v > med {
			h |= 1 << uint(i)
		}
	}
	return h, nil
}

func median(v []float64) float64 {
	for i := 1; i < len(v); i++ { // 63 values: insertion sort is plenty
		for j := i; j > 0 && v[j] < v[j-1]; j-- {
			v[j], v[j-1] = v[j-1], v[j]
		}
	}
	return v[len(v)/2]
}

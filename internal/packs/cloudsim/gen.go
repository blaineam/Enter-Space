package cloudsim

import (
	"bytes"
	"encoding/binary"
	"image"
	"image/color"
	"image/png"
	"math"
	"math/rand"
)

// Picture draws a textured greyscale PNG: many soft waves, like the big shapes
// of a photograph. The same seed at another size is a look-alike of the first.
func Picture(w, h int, seed int64) []byte {
	rng := rand.New(rand.NewSource(seed))
	type wave struct{ fx, fy, ph, amp float64 }
	var ws []wave
	for i := 0; i < 24; i++ {
		ws = append(ws, wave{rng.Float64() * 3.5, rng.Float64() * 3.5, rng.Float64() * 6.28, 8 + rng.Float64()*14})
	}
	im := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			u, v := float64(x)/float64(w), float64(y)/float64(h)
			l := 128.0
			for _, k := range ws {
				l += k.amp * math.Sin(2*math.Pi*(k.fx*u+k.fy*v)+k.ph)
			}
			c := uint8(math.Max(0, math.Min(255, l)))
			im.Set(x, y, color.RGBA{c, c, c, 255})
		}
	}
	var b bytes.Buffer
	_ = png.Encode(&b, im)
	return b.Bytes()
}

// WAV is a quiet 440 Hz tone of the given length that a browser can play.
func WAV(secs int) []byte {
	const rate = 8000
	n := rate * secs
	var b bytes.Buffer
	b.WriteString("RIFF")
	_ = binary.Write(&b, binary.LittleEndian, uint32(36+n*2))
	b.WriteString("WAVEfmt ")
	for _, v := range []any{uint32(16), uint16(1), uint16(1), uint32(rate), uint32(rate * 2), uint16(2), uint16(16)} {
		_ = binary.Write(&b, binary.LittleEndian, v)
	}
	b.WriteString("data")
	_ = binary.Write(&b, binary.LittleEndian, uint32(n*2))
	for i := 0; i < n; i++ {
		_ = binary.Write(&b, binary.LittleEndian, int16(800*math.Sin(2*math.Pi*440*float64(i)/rate)))
	}
	return b.Bytes()
}

// SampleSRT is a subtitle file with one cue early in the sample video.
const SampleSRT = "1\r\n00:00:00,500 --> 00:00:05,000\r\nSubtitle line one.\r\n\r\n2\r\n00:00:05,200 --> 00:00:05,900\r\nTwo.\r\n"

// TaggedMP3 is a file that carries ID3v2.3 tags (title, artist, album, track)
// followed by filler. It is good for tag reading and listing, not for playing.
func TaggedMP3(title, artist, album, track string) []byte {
	frame := func(id, text string) []byte {
		body := append([]byte{0}, text...)
		n := len(body)
		return append(append([]byte(id), byte(n>>24), byte(n>>16), byte(n>>8), byte(n), 0, 0), body...)
	}
	var fr []byte
	for _, f := range [][2]string{{"TIT2", title}, {"TPE1", artist}, {"TALB", album}, {"TRCK", track}} {
		fr = append(fr, frame(f[0], f[1])...)
	}
	n := len(fr)
	hdr := []byte{'I', 'D', '3', 3, 0, 0, byte(n >> 21 & 0x7f), byte(n >> 14 & 0x7f), byte(n >> 7 & 0x7f), byte(n & 0x7f)}
	return append(append(hdr, fr...), make([]byte, 2048)...)
}

package engine

import (
	"context"
	"io"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/hash"
)

// hashMatches compares in with o's checksum. checked is false when the server
// has none.
func hashMatches(ctx context.Context, in io.Reader, o fs.Object) (match, checked bool, err error) {
	ht := o.Fs().Hashes().GetOne()
	if ht == hash.None {
		return false, false, nil
	}
	want, err := o.Hash(ctx, ht)
	if err != nil || want == "" {
		return false, false, nil
	}
	h, err := hash.NewMultiHasherTypes(hash.NewHashSet(ht))
	if err != nil {
		return false, false, err
	}
	if _, err := io.Copy(h, in); err != nil {
		return false, false, err
	}
	got, err := h.SumString(ht, false)
	if err != nil {
		return false, false, err
	}
	return got == want, true, nil
}

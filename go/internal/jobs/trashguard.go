package jobs

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/walk"

	"github.com/blaineam/enter-space/go/internal/settings"
)

// A drive keeps deleted files in a hidden folder on its server, and backups
// keep their records beside it. Every job's first filter rule leaves both
// alone, so options that get round that rule are refused:
//
//   - include rules are applied ahead of it;
//   - a "!" in a "filter_from" file clears every rule before it;
//   - "_config" and "_filter" replace settings wholesale;
//   - "delete_excluded" deletes excluded files at the destination, and rclone
//     can't protect any from it, so such a job doesn't run where there are
//     deleted files.

const trashDir = ".enterspace/trash/"

// optionName is a job option's key in one spelling.
func optionName(k string) string {
	return strings.ToLower(strings.ReplaceAll(strings.TrimLeft(strings.TrimSpace(k), "-"), "-", "_"))
}

func deletesExcluded(j settings.Job) bool {
	for k, v := range j.Options {
		if optionName(k) == "delete_excluded" {
			switch strings.ToLower(strings.TrimSpace(v)) {
			case "false", "0":
			default:
				return true
			}
		}
	}
	return false
}

func checkOptions(j settings.Job) error {
	for k := range j.Options {
		switch optionName(k) {
		case "include", "include_from", "includerule", "includefrom", "filter_from", "filterfrom", "_config", "_filter":
			return fmt.Errorf("the option %q would let this sync delete Enter Space's own folders (deleted files and backup records). Remove it, and use filter rules (“+ …” and “- …”) instead", k)
		}
	}
	return nil
}

var errFound = errors.New("found")

// holdsTrash looks through everything at remote for kept deleted files: any
// drive, on any computer, may have put some at any depth. Not knowing is an
// error.
func holdsTrash(ctx context.Context, remote string) (bool, error) {
	f, err := fs.NewFs(ctx, remote)
	if errors.Is(err, fs.ErrorIsFile) {
		return false, nil // one file: nothing else can be touched
	}
	if err != nil {
		return false, err
	}
	// The destination may itself be inside a trash.
	root := strings.ReplaceAll(remote, `\`, "/") + "/"
	if strings.Contains(root, "/"+trashDir) || strings.Contains(root, ":"+trashDir) {
		return true, nil
	}
	err = walk.ListR(ctx, f, "", true, -1, walk.ListObjects, func(entries fs.DirEntries) error {
		for _, en := range entries {
			if strings.Contains("/"+en.Remote(), "/"+trashDir) {
				return errFound
			}
		}
		return nil
	})
	switch {
	case errors.Is(err, errFound):
		return true, nil
	case errors.Is(err, fs.ErrorDirNotFound):
		return false, nil
	}
	return false, err
}

// guardTrash refuses a run that could destroy what is kept at dest.
func guardTrash(ctx context.Context, j settings.Job, dest string) error {
	if err := checkOptions(j); err != nil {
		return err
	}
	if !deletesExcluded(j) {
		return nil
	}
	found, err := holdsTrash(ctx, dest)
	if err != nil {
		return fmt.Errorf("couldn't check %s for deleted files (%w), so nothing was run", dest, err)
	}
	if found {
		return fmt.Errorf("%s holds files a drive deleted and is keeping, which “delete_excluded” would destroy. Remove that option from this sync, or empty the drive's Deleted files first", dest)
	}
	return nil
}

//go:build !(windows && (amd64 || arm64))

package cloudfiles

import (
	"context"
	"errors"
)

// Register does nothing: Cloud Files only exist on Windows.
func Register(Config) {}

// Assign does nothing off Windows.
func Assign(mountPoint string, o Options) {}

var errNotWindows = errors.New("Windows only")

// DeletedFiles is a Windows drive's trash.
func DeletedFiles(ctx context.Context, mountPoint string) (DeletedList, error) {
	return DeletedList{}, errNotWindows
}

// RestoreDeleted puts a deleted file back.
func RestoreDeleted(ctx context.Context, mountPoint, id string) (string, error) {
	return "", errNotWindows
}

// EmptyDeleted destroys everything in the trash.
func EmptyDeleted(ctx context.Context, mountPoint string) (int, error) { return 0, errNotWindows }

// Remove does nothing off Windows.
func Remove(driveID string) (kept []string, err error) { return nil, nil }

// RemoveAll does nothing off Windows.
func RemoveAll() (kept []string, err error) { return nil, nil }

// DriveStatus reports nothing off Windows.
func DriveStatus(mountPoint string) (Status, bool) { return Status{}, false }

// Supported explains that this isn't Windows.
func Supported(dir string) error { return errors.New("Windows only") }

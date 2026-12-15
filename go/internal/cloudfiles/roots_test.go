package cloudfiles

import (
	"os"
	"path/filepath"
	"testing"
)

func TestClaimRootProtectsExistingFiles(t *testing.T) {
	state, base := t.TempDir(), t.TempDir()
	mine := filepath.Join(base, "Documents")
	if err := os.MkdirAll(mine, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(mine, "taxes.pdf"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := claimRoot(state, mine, "cloud:", "d1"); err == nil {
		t.Fatal("adopted a folder with someone's files in it")
	}
	drive := filepath.Join(base, "Cloud")
	dir, err := claimRoot(state, drive, "cloud:", "d1")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(drive, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(drive, "placeholder"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := claimRoot(state, drive, "cloud:", "d1"); err != nil {
		t.Fatal("couldn't reconnect to its own folder:", err)
	}
	if _, err := claimRoot(state, drive, "othercloud:", "d1"); err == nil {
		t.Fatal("another remote took over the folder")
	}
	// Emptied: free for anything, with no old records.
	if err := os.WriteFile(filepath.Join(dir, itemsFile), []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(drive, "placeholder")); err != nil {
		t.Fatal(err)
	}
	if _, err := claimRoot(state, drive, "othercloud:", "d2"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, itemsFile)); err == nil {
		t.Fatal("kept stale records")
	}
	if len(owned(state, "d2")) != 1 || len(owned(state, "d1")) != 0 {
		t.Fatal("ownership")
	}
}

func TestOneDrivePerFolder(t *testing.T) {
	root := filepath.Join(t.TempDir(), "Cloud")
	free, err := reserve(root)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := reserve(root + string(filepath.Separator)); err == nil {
		t.Fatal("two drives got one folder")
	}
	free()
	free() // harmless twice
	again, err := reserve(root)
	if err != nil {
		t.Fatal(err)
	}
	again()
}

func TestADriveKeepsItsTrashMark(t *testing.T) {
	dir := t.TempDir()
	first, err := trashIDFor(dir, "drive-1", t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if again, err := trashIDFor(dir, "drive-1", t.TempDir()); err != nil || again != first {
		t.Fatalf("%q then %q (%v)", first, again, err)
	}
	if other, err := trashIDFor(dir, "drive-2", t.TempDir()); err != nil || other == first {
		t.Fatalf("two drives share %q (%v)", other, err)
	}
}

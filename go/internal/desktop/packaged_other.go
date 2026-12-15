//go:build !windows

package desktop

// Packaged is true only for the Microsoft Store build on Windows.
func Packaged() bool { return false }

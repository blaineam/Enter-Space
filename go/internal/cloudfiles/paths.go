package cloudfiles

import "strings"

// relativeTo returns full's path inside root ("" for root itself), with "/"
// between names. Windows paths compare without regard to case.
func relativeTo(root, full string) (string, bool) {
	if strings.EqualFold(full, root) {
		return "", true
	}
	if len(full) > len(root)+1 && strings.EqualFold(full[:len(root)], root) && full[len(root)] == '\\' {
		return strings.ReplaceAll(full[len(root)+1:], `\`, "/"), true
	}
	return "", false
}

// expand applies longName to as much of p as exists: the rest (the target of
// a rename, an item just deleted) is kept as given.
func expand(p string, longName func(string) string) string {
	for end := len(p); end > 0; end = strings.LastIndexByte(p[:end], '\\') {
		if full := longName(p[:end]); full != p[:end] {
			return full + p[end:]
		}
	}
	return p
}

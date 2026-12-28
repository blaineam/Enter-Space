// Package entitle decides what the free tier covers. The rules are pure so
// every platform build and every test applies exactly the same ones.
//
// Free: ONE storage account ("remote"), with any number of encryption,
// alias, compress, chunker, cache or hasher layers stacked on it. Reading,
// downloading and restoring your own data is always free. Paid: a second
// storage account, saved sync jobs and backups, and anything that runs on
// its own (schedules, start-up runs, drive-plugged runs). Encryption itself
// is never gated.
//
// The open-source build can be recompiled without these checks; the official
// builds enforce them with a licence from the Licensing service. See
// docs/FREE-TIER.md.
package entitle

import (
	"errors"
	"sort"
	"strings"
	"time"

	"github.com/blaineam/enter-space/go/internal/license"
	"github.com/blaineam/enter-space/go/internal/settings"
)

// Conf reads the rclone configuration. Implemented over rclone's loaded
// config by the daemon and over a map in tests.
type Conf interface {
	// Type is the backend type of a configured remote.
	Type(name string) (typ string, ok bool)
	// Get is one option of a configured remote ("" when unset).
	Get(name, key string) string
}

// The paid features beyond the packs (see license.Core).
const (
	FeatureRemotes    = license.FeatureRemotes
	FeatureSync       = license.FeatureSync
	FeatureAutomation = license.FeatureAutomation
)

// wrappers add a layer over another remote and are never counted as a
// remote of their own; "remote" names what they wrap.
var wrappers = map[string]bool{
	"crypt": true, "alias": true, "chunker": true, "compress": true,
	"hasher": true, "cache": true,
}

// merges combine several remotes into one view ("upstreams").
var merges = map[string]bool{"union": true, "combine": true}

// SplitName returns "gdrive" for "gdrive:Photos" and "" for a local path or
// an on-the-fly ":s3,key=x:" remote (those are resolved by ConnectionRoots).
func SplitName(spec string) string {
	i := strings.Index(spec, ":")
	if i <= 0 {
		return ""
	}
	if i == 1 && (len(spec) == 2 || spec[2] == '\\' || spec[2] == '/') { // C:\ or C:
		return ""
	}
	if name := spec[:i]; !strings.ContainsAny(name, `/\`) {
		return name
	}
	return ""
}

// Roots returns the storage accounts a path really talks to: wrappers are
// followed to what they wrap, union/combine to every upstream, and local
// folders count as none (a USB drive or the home folder is not a storage
// account). The result is sorted and has no duplicates. A name that is not
// in the configuration resolves to itself, so a typo or a deleted remote
// still counts as a remote.
func Roots(spec string, conf Conf) []string {
	set := map[string]bool{}
	resolve(spec, conf, set, map[string]bool{}, 0)
	out := make([]string, 0, len(set))
	for k := range set {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func resolve(spec string, conf Conf, set, seen map[string]bool, depth int) {
	spec = strings.TrimSpace(spec)
	if strings.HasPrefix(spec, ":") { // on-the-fly: ":s3,provider=x:bucket"
		end := inlineEnd(spec)
		if end < 0 {
			return
		}
		inline := spec[1:end]
		typ := inline
		if c := strings.Index(inline, ","); c >= 0 {
			typ = inline[:c]
		}
		if typ == "local" || typ == "" {
			return
		}
		if wrappers[typ] {
			// the wrapped remote is an inline option; count it from the text
			for _, part := range strings.Split(inline, ",")[1:] {
				if k, v, ok := strings.Cut(part, "="); ok && k == "remote" {
					resolve(strings.Trim(v, `'"`), conf, set, seen, depth+1)
				}
			}
			return
		}
		set[":"+typ] = true
		return
	}
	name := SplitName(spec)
	if name == "" || depth > 8 {
		return
	}
	typ, ok := conf.Type(name)
	if !ok {
		set[name] = true
		return
	}
	if typ == "local" {
		return
	}
	switch {
	case wrappers[typ]:
		if seen[name] {
			return
		}
		seen[name] = true
		resolve(conf.Get(name, "remote"), conf, set, seen, depth+1)
	case merges[typ]:
		if seen[name] {
			return
		}
		seen[name] = true
		for _, up := range strings.Fields(conf.Get(name, "upstreams")) {
			if i := strings.Index(up, "="); i >= 0 && typ == "combine" {
				up = up[i+1:]
			}
			for _, sfx := range []string{":ro", ":nc", ":writeback"} {
				up = strings.TrimSuffix(up, sfx)
			}
			resolve(up, conf, set, seen, depth+1)
		}
	default:
		set[name] = true
	}
}

// inlineEnd finds the colon that ends ":type,opt=value:" connection text,
// skipping quoted values; -1 when unterminated.
func inlineEnd(spec string) int {
	var q byte
	for i := 1; i < len(spec); i++ {
		c := spec[i]
		switch {
		case q != 0:
			if c == q {
				q = 0
			}
		case c == '\'' || c == '"':
			q = c
		case c == ':':
			return i
		}
	}
	return -1
}

// Verdict is the answer to "may this use these remotes?".
type Verdict struct {
	OK      bool
	Feature license.Feature // what to buy when !OK
	// Claim is the storage account the free allowance should now be pinned
	// to ("" when nothing new is claimed).
	Claim string
	// Reason is a plain sentence for the UI.
	Reason string
}

// OneAccount is the one-account limit in the Google Play edition's words.
const OneAccount = "Enter Space works with one storage account at a time. You can switch it once a day."

// say picks the sentence for this build. The Google Play edition has nothing
// to buy, so its sentence states the limit and stops: no "free", no "paid".
func say(direct, play string) string {
	if license.NoPurchases() {
		return play
	}
	return direct
}

// SecondAccount refuses setting up another storage account.
func SecondAccount() Verdict {
	return Verdict{Feature: FeatureRemotes, Reason: say(
		"The free app works with one storage account. Another account is a paid feature.",
		"Enter Space works with one storage account at a time, and you can switch it once a day. To use another, delete the current remote first.")}
}

// KeptLimit refuses widening a drive or job that predates the free tier.
func KeptLimit() Verdict {
	return Verdict{Feature: FeatureRemotes, Reason: say(
		"This was set up before the free tier and keeps working as it is. Pointing it at another storage account or making it run by itself is a paid feature.",
		"This was set up in an earlier version and keeps working as it is. It can't move to another storage account or be given a schedule.")}
}

// TooSoon is ErrTooSoon in this build's words.
func TooSoon() string {
	return say(ErrTooSoon.Error(), "You can switch the storage account once a day.")
}

// Remotes judges a use of the given roots. free is the account the free
// allowance is already pinned to ("" if none yet). paid means the licence
// grants FeatureRemotes. The first account ever used is pinned as the free
// one; after that any other account is paid.
func Remotes(free string, roots []string, paid bool) Verdict {
	if paid || len(roots) == 0 {
		return Verdict{OK: true}
	}
	if free == "" {
		if len(roots) == 1 {
			return Verdict{OK: true, Claim: roots[0]}
		}
		return Verdict{Feature: FeatureRemotes, Reason: say("Using more than one storage account together is a paid feature.", OneAccount)}
	}
	for _, r := range roots {
		if r != free {
			return Verdict{Feature: FeatureRemotes, Reason: say(
				"The free app works with one storage account ("+display(free)+"). Another account is a paid feature.",
				"Enter Space works with one storage account at a time ("+display(free)+"). You can switch it once a day.")}
		}
	}
	return Verdict{OK: true}
}

func display(s string) string { return strings.TrimPrefix(s, ":") }

// IsAutomation reports whether anything in the triggers runs without the
// user pressing a button. A job with no automatic trigger is manual.
func IsAutomation(t settings.Triggers) bool {
	return t.OnStart || t.Every != "" || t.Daily != "" || t.OnVolume != nil
}

// Job judges a job. A job run by hand is free (the remote limit still
// applies, checked by Remotes). Anything that runs by itself is the paid
// automation feature, and a versioned backup is the paid sync feature.
// paid is the licence's check for a feature.
func Job(j settings.Job, paid func(license.Feature) bool) Verdict {
	if IsAutomation(j.Triggers) && !paid(FeatureAutomation) {
		return Verdict{Feature: FeatureAutomation, Reason: say("Anything that runs by itself is a paid feature.", "Syncs run when you start them, not on a schedule.")}
	}
	if j.Backup != nil && !paid(FeatureSync) {
		return Verdict{Feature: FeatureSync, Reason: say("Backups with version history are a paid feature.", "This app opens and restores backups. It doesn't make them.")}
	}
	return Verdict{OK: true}
}

// FreeJobLimit is how many saved manual jobs the free tier holds. More jobs
// are the paid sync feature.
const FreeJobLimit = 2

// MoreJobs judges adding a job when n jobs already exist.
func MoreJobs(n int, paid func(license.Feature) bool) Verdict {
	if n < FreeJobLimit || paid(FeatureSync) {
		return Verdict{OK: true}
	}
	return Verdict{Feature: FeatureSync, Reason: say("The free app keeps up to two saved jobs. More are a paid feature.", "Enter Space keeps up to two saved syncs. Delete one to add another.")}
}

// ManualRunInterval is the shortest time between two runs of one saved job in
// the free tier. Running more often is the paid automation feature.
const ManualRunInterval = 24 * time.Hour

// ManualRun judges a manual run of a job whose last run started at last
// (zero if never). It also returns when the next free run is allowed.
func ManualRun(last, now time.Time, paid func(license.Feature) bool) (Verdict, time.Time) {
	if last.IsZero() || now.Sub(last) >= ManualRunInterval || paid(FeatureAutomation) {
		return Verdict{OK: true}, time.Time{}
	}
	return Verdict{Feature: FeatureAutomation, Reason: say("The free app runs each saved job once a day. Running it more often is a paid feature.", "Each saved sync can run once a day.")}, last.Add(ManualRunInterval)
}

// FreeRemoteCooldown is how often the free account may be changed.
const FreeRemoteCooldown = 24 * time.Hour

// ErrTooSoon is returned when the free account was changed less than a day ago.
var ErrTooSoon = errors.New("the free storage account can be changed once a day")

// Pin is the account the free allowance is pinned to and when it was set.
type Pin struct {
	Name  string
	Since time.Time
}

// Effective is the pinned account to enforce right now. When the pinned
// account no longer exists in the configuration (deleted, or renamed to dodge
// the rule) it stays enforced until the cooldown has passed, then the
// allowance is free to pin again; that stops delete-and-recreate swapping.
func Effective(p Pin, conf Conf, now time.Time) string {
	if p.Name == "" || strings.HasPrefix(p.Name, ":") {
		return p.Name
	}
	if _, ok := conf.Type(p.Name); ok {
		return p.Name
	}
	if now.Sub(p.Since) >= FreeRemoteCooldown {
		return ""
	}
	return p.Name
}

// Repin moves the allowance to another account: allowed when nothing is pinned
// or the last change was at least a day ago.
func Repin(p Pin, to string, now time.Time) (Pin, error) {
	if p.Name == to {
		return p, nil
	}
	if p.Name != "" && now.Sub(p.Since) < FreeRemoteCooldown {
		return p, ErrTooSoon
	}
	return Pin{Name: to, Since: now}, nil
}

// NextChange is when the free account may next be changed (zero = now).
func NextChange(p Pin, now time.Time) time.Time {
	if p.Name == "" || now.Sub(p.Since) >= FreeRemoteCooldown {
		return time.Time{}
	}
	return p.Since.Add(FreeRemoteCooldown)
}

// KeptEditOK says whether an edit to a kept (pre-free-tier) drive or job is
// allowed: it may not reach an account it did not use before, and a manual
// job may not gain automation. Kept items keep working as they are; they are
// not a way to add new paid things.
func KeptEditOK(oldRoots, newRoots []string, oldAuto, newAuto bool) bool {
	if newAuto && !oldAuto {
		return false
	}
	have := map[string]bool{}
	for _, r := range oldRoots {
		have[r] = true
	}
	for _, r := range newRoots {
		if !have[r] {
			return false
		}
	}
	return true
}

// MountReadOnly says whether a drive must be read-only because its storage
// account is not covered. Reading your own data is never taken away, so a
// drive over an uncovered account still opens, read-only.
func MountReadOnly(m settings.Mount, free string, conf Conf, paid bool) bool {
	if paid {
		return false
	}
	return !Remotes(free, Roots(m.Remote, conf), false).OK
}

// Lister is implemented by a Conf that can list its remotes.
type Lister interface{ Names() []string }

// Accounts lists the distinct storage accounts the configuration holds:
// every remote that is not a wrapper, a merge or a local folder.
func Accounts(conf Conf) []string {
	l, ok := conf.(Lister)
	if !ok {
		return nil
	}
	var out []string
	for _, n := range l.Names() {
		typ, ok := conf.Type(n)
		if ok && typ != "local" && !wrappers[typ] && !merges[typ] {
			out = append(out, n)
		}
	}
	sort.Strings(out)
	return out
}

// Hidden returns the names of configured remotes that a lapsed subscriber
// cannot use: every remote (of any type) whose path reaches an account other
// than the free one. Their configuration is remembered, not deleted.
func Hidden(conf Conf, free string) map[string]bool {
	out := map[string]bool{}
	l, ok := conf.(Lister)
	if !ok {
		return out
	}
	for _, n := range l.Names() {
		for _, r := range Roots(n+":", conf) {
			if r != free {
				out[n] = true
			}
		}
	}
	return out
}

// FirstAccount is the account chosen for someone who lapsed and did not pick
// one: the first in the configuration.
func FirstAccount(conf Conf) string {
	l, ok := conf.(Lister)
	if !ok {
		return ""
	}
	for _, n := range l.Names() {
		if typ, ok := conf.Type(n); ok && typ != "local" && !wrappers[typ] && !merges[typ] {
			return n
		}
	}
	return ""
}

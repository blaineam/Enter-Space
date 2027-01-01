package license

import (
	"crypto/ed25519"
	_ "embed"
	"encoding/json"
	"errors"
	"strings"
)

// endpoints.json is a copy of the Licensing service's clients/endpoints.json
// (the one switch every client shares): `active` picks test or live, each
// environment has a base URL and the public keys its licences are verified
// against. Flipping `active` needs no code change.
//
//go:embed endpoints.json
var endpointsJSON []byte

// App is the licence `p` claim and the `app` the service is asked for.
const App = Product

// ServiceProduct is the product id in the Licensing catalog (kept separate from App).
const ServiceProduct = "enterspace-light"

// Env is one Licensing environment.
type Env struct {
	Name      string
	BaseURL   string
	PublicKey []string
}

type endpointsDoc struct {
	Active       string `json:"active"`
	Environments map[string]struct {
		BaseURL    string   `json:"baseUrl"`
		PublicKeys []string `json:"publicKeys"`
	} `json:"environments"`
	Paths map[string]string `json:"paths"`
}

// ErrNotConfigured means the active environment has no pinned signing key,
// so a licence it issued could not be verified: nothing is sent to the service.
var ErrNotConfigured = errors.New("purchases are not available in this build yet")

func envOverride() string {
	if v := devSetting("ESL_LICENSING_ENV"); v != "" {
		return v
	}
	return devSetting("LICENSING_ENV") // the name the other clients honour
}

// ActiveEnv returns the environment in force: the file's `active`. In a
// development build ESL_LICENSING_ENV (test|live) goes over it, and
// ESL_LICENSING_URL replaces the base URL; a released build ignores both.
func ActiveEnv() (Env, error) {
	return activeEnv(endpointsJSON, envOverride(), URLOverride())
}

// Overridden reports whether a developer pointed the app at an environment or
// URL by hand (ESL_LICENSING_ENV, LICENSING_ENV or ESL_LICENSING_URL). Never
// true in a released build.
func Overridden() bool {
	return envOverride() != "" || URLOverride() != ""
}

func activeEnv(doc []byte, override, urlOverride string) (Env, error) {
	var d endpointsDoc
	if err := json.Unmarshal(doc, &d); err != nil {
		return Env{}, err
	}
	name := d.Active
	if override == "test" || override == "live" {
		name = override
	}
	e, ok := d.Environments[name]
	if !ok {
		return Env{}, errors.New("license: unknown licensing environment " + name)
	}
	base := strings.TrimRight(e.BaseURL, "/")
	if urlOverride != "" {
		base = strings.TrimRight(urlOverride, "/")
	}
	return Env{Name: name, BaseURL: base, PublicKey: e.PublicKeys}, nil
}

// Keys parses the environment's pinned public keys.
func (e Env) Keys() []ed25519.PublicKey {
	var out []ed25519.PublicKey
	for _, s := range e.PublicKey {
		if k, err := ParseKey(s); err == nil {
			out = append(out, k)
		}
	}
	return out
}

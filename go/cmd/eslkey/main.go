// Command eslkey is the issuer's tool for license keys: generate a signing
// key, mint a key (gifts, support, tests), verify one, and sign a revocation
// list. The private key is read from the ESL_SIGNING_KEY environment variable
// only, never from a flag, so it does not land in shell history.
package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/blaineam/enter-space/go/internal/license"
)

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	switch os.Args[1] {
	case "gen":
		pub, priv, err := ed25519.GenerateKey(rand.Reader)
		die(err)
		fmt.Println("public:", license.EncodeKey(pub))
		fmt.Println("private (store in a keychain or worker secret, never in the repo):", base64.RawURLEncoding.EncodeToString(priv.Seed()))
	case "sign":
		fs := flag.NewFlagSet("sign", flag.ExitOnError)
		id := fs.String("id", "", "order or gift id (required)")
		feats := fs.String("features", "all", "comma list: all,theater,photos,music,doppel,inspector")
		holder := fs.String("holder", "", "name or masked email shown in the app")
		days := fs.Int("days", 0, "valid for this many days; 0 = never expires")
		_ = fs.Parse(os.Args[2:])
		c := license.Claims{ID: *id, Holder: *holder}
		for _, f := range strings.Split(*feats, ",") {
			c.Features = append(c.Features, license.Feature(strings.TrimSpace(f)))
		}
		if *days > 0 {
			c.Expires = time.Now().AddDate(0, 0, *days).Unix()
		}
		tok, err := license.Sign(privFromEnv(), c)
		die(err)
		fmt.Println(tok)
	case "verify":
		if len(os.Args) != 3 {
			usage()
		}
		c, err := license.Verify(os.Args[2], license.TrustedKeys(), time.Now())
		if err != nil {
			fmt.Fprintln(os.Stderr, "invalid:", err)
			os.Exit(1)
		}
		fmt.Printf("valid: id=%s holder=%q features=%v expires=%d\n", c.ID, c.Holder, c.Features, c.Expires)
	case "revoke":
		ids := os.Args[2:]
		doc, err := license.SignRevocations(privFromEnv(), license.Revocations{Issued: time.Now().Unix(), IDs: ids})
		die(err)
		fmt.Println(doc)
	default:
		usage()
	}
}

func privFromEnv() ed25519.PrivateKey {
	seed, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(os.Getenv("ESL_SIGNING_KEY")))
	if err != nil || len(seed) != ed25519.SeedSize {
		die(fmt.Errorf("set ESL_SIGNING_KEY to the private key from `eslkey gen`"))
	}
	return ed25519.NewKeyFromSeed(seed)
}

func die(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "eslkey:", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: eslkey gen | sign -id ID [-features a,b] [-holder H] [-days N] | verify TOKEN | revoke ID...")
	os.Exit(2)
}

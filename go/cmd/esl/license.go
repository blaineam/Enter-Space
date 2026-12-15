package main

import (
	"fmt"
	"net/http"
	"os"

	"github.com/blaineam/enter-space/go/internal/client"
	"github.com/blaineam/enter-space/go/internal/license"
)

type licenseDoc struct {
	license.Status
	BuyURL  string         `json:"buyUrl"`
	Catalog []license.Info `json:"catalog"`
}

// cmdLicense: `esl license` shows the packs, `esl license KEY` unlocks, `esl license remove` forgets the key.
func cmdLicense(args []string) int {
	c, err := client.Connect()
	if err != nil {
		return fail(err)
	}
	var doc licenseDoc
	switch {
	case len(args) == 0:
		err = c.Do(http.MethodGet, "/api/license", nil, &doc)
	case len(args) == 1 && args[0] == "remove":
		err = c.Do(http.MethodDelete, "/api/license", nil, &doc)
	case len(args) == 1:
		err = c.Do(http.MethodPut, "/api/license", map[string]string{"key": args[0]}, &doc)
	default:
		fmt.Fprintln(os.Stderr, "usage: esl license [KEY|remove]")
		return 2
	}
	if err != nil {
		return fail(err)
	}
	have := map[license.Feature]bool{}
	for _, f := range doc.Features {
		have[f] = true
	}
	for _, e := range doc.Catalog {
		state := "locked"
		if have[e.Feature] {
			state = "unlocked"
		}
		fmt.Printf("%-16s %s\n", e.Title, state)
	}
	if doc.Problem != "" {
		fmt.Println("\nYour license key is not active:", doc.Problem)
	}
	if !doc.Licensed {
		fmt.Println("\nGet packs:", doc.BuyURL)
	}
	return 0
}

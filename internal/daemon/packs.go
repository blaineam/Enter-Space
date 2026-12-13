package daemon

import (
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/blaineam/enter-space-light/internal/license"
	"github.com/blaineam/enter-space-light/internal/packs"
	"github.com/blaineam/enter-space-light/internal/paths"
)

// The paid tools (Doppel, Space Inspector). Every route is behind `requires`;
// the free core never reaches this file.

// scanTarget reads fs and path from a scan request. A path with a ".." is
// refused so a request cannot reach outside the folder the person chose.
func scanTarget(w http.ResponseWriter, r *http.Request) (fsName, dir string, visual, ok bool) {
	var body struct {
		FS     string `json:"fs"`
		Path   string `json:"path"`
		Visual bool   `json:"visual"`
	}
	if err := readJSON(r, &body); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return "", "", false, false
	}
	if strings.TrimSpace(body.FS) == "" {
		httpErr(w, http.StatusBadRequest, "fs is required")
		return "", "", false, false
	}
	if !packs.Within("", body.Path) {
		httpErr(w, http.StatusBadRequest, "bad path")
		return "", "", false, false
	}
	return body.FS, body.Path, body.Visual, true
}

// ---- Space Inspector ----

func (d *Daemon) inspectorScan(w http.ResponseWriter, r *http.Request) {
	fsName, dir, _, ok := scanTarget(w, r)
	if !ok {
		return
	}
	d.insp.Start(d.rc, fsName, dir)
	writeJSON(w, d.insp.State())
}

func (d *Daemon) inspectorState(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, d.insp.State())
}

func (d *Daemon) inspectorStop(w http.ResponseWriter, _ *http.Request) {
	d.insp.Stop()
	writeJSON(w, d.insp.State())
}

func (d *Daemon) inspectorLevel(w http.ResponseWriter, r *http.Request) {
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 || limit > 1000 {
		limit = 200
	}
	lv, ok := d.insp.Level(r.URL.Query().Get("path"), limit)
	if !ok {
		httpErr(w, http.StatusNotFound, "scan a folder first")
		return
	}
	writeJSON(w, lv)
}

func (d *Daemon) inspectorDelete(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Items []struct {
			Path  string `json:"path"`
			IsDir bool   `json:"isDir"`
		} `json:"items"`
	}
	if err := readJSON(r, &body); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	fsName, root, ok := d.insp.Root()
	if !ok || len(body.Items) == 0 {
		httpErr(w, http.StatusBadRequest, "nothing to delete")
		return
	}
	for _, it := range body.Items {
		p := strings.Trim(it.Path, "/")
		// Never the scan root itself, never outside it.
		if p == "" || p == root || !packs.Within(root, p) {
			httpErr(w, http.StatusBadRequest, "can only delete inside the scanned folder: "+it.Path)
			return
		}
	}
	var freed int64
	for _, it := range body.Items {
		if err := packs.Delete(r.Context(), d.rc, fsName, strings.Trim(it.Path, "/"), it.IsDir); err != nil {
			httpErr(w, http.StatusBadGateway, it.Path+": "+err.Error())
			return
		}
		freed += d.insp.Forget(it.Path)
	}
	writeJSON(w, map[string]int64{"freed": freed})
}

// ---- Doppel ----

func (d *Daemon) doppelScan(w http.ResponseWriter, r *http.Request) {
	fsName, dir, visual, ok := scanTarget(w, r)
	if !ok {
		return
	}
	tmp := filepath.Join(paths.StateDir(), "doppel-tmp")
	_ = os.MkdirAll(tmp, 0o700)
	d.dop.TempDir = tmp
	d.dop.CachePath = filepath.Join(paths.StateDir(), "doppel-hashes.json")
	d.dop.Start(d.rc, fsName, dir, packs.DoppelOptions{Visual: visual})
	writeJSON(w, d.dop.State())
}

func (d *Daemon) doppelState(w http.ResponseWriter, _ *http.Request) { writeJSON(w, d.dop.State()) }

func (d *Daemon) doppelStop(w http.ResponseWriter, _ *http.Request) {
	d.dop.Stop()
	writeJSON(w, d.dop.State())
}

func (d *Daemon) doppelGroups(w http.ResponseWriter, r *http.Request) {
	rule := r.URL.Query().Get("keep")
	if rule != "" && !packs.ValidRule(rule) {
		httpErr(w, http.StatusBadRequest, "unknown keep rule")
		return
	}
	writeJSON(w, map[string]any{"state": d.dop.State(), "groups": d.dop.Groups(rule)})
}

func (d *Daemon) doppelDelete(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Paths []string `json:"paths"`
	}
	if err := readJSON(r, &body); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	freed, err := d.dop.Remove(r.Context(), d.rc, body.Paths)
	if err != nil {
		code := http.StatusBadGateway
		if strings.Contains(err.Error(), packs.ErrWouldEmptyGroup.Error()) || strings.Contains(err.Error(), packs.ErrNotDuplicate.Error()) || err.Error() == "nothing selected" {
			code = http.StatusConflict
		}
		httpErr(w, code, err.Error())
		return
	}
	writeJSON(w, map[string]int64{"freed": freed})
}

// registerPacks mounts the paid routes. Kept together so the gate is easy to audit.
func (d *Daemon) registerPacks(api *http.ServeMux) {
	d.registerLibraries(api)
	api.HandleFunc("POST /api/inspector/scan", d.requires(license.FeatureInspector, d.inspectorScan))
	api.HandleFunc("GET /api/inspector/state", d.requires(license.FeatureInspector, d.inspectorState))
	api.HandleFunc("POST /api/inspector/stop", d.requires(license.FeatureInspector, d.inspectorStop))
	api.HandleFunc("GET /api/inspector/level", d.requires(license.FeatureInspector, d.inspectorLevel))
	api.HandleFunc("POST /api/inspector/delete", d.requires(license.FeatureInspector, d.inspectorDelete))

	api.HandleFunc("POST /api/doppel/scan", d.requires(license.FeatureDoppel, d.doppelScan))
	api.HandleFunc("GET /api/doppel/state", d.requires(license.FeatureDoppel, d.doppelState))
	api.HandleFunc("POST /api/doppel/stop", d.requires(license.FeatureDoppel, d.doppelStop))
	api.HandleFunc("GET /api/doppel/groups", d.requires(license.FeatureDoppel, d.doppelGroups))
	api.HandleFunc("POST /api/doppel/delete", d.requires(license.FeatureDoppel, d.doppelDelete))
}

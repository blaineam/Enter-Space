package daemon

import (
	"net/http"

	"github.com/blaineam/enter-space/go/internal/cloudfiles"
	"github.com/blaineam/enter-space/go/internal/mounts"
)

// The deleted files a connected built-in Windows drive keeps on its server.

func (d *Daemon) drivePoint(w http.ResponseWriter, r *http.Request) (string, bool) {
	st, ok := d.mounts.Get(r.PathValue("id"))
	if !ok || st.Status != mounts.StatusMounted || st.MountPoint == "" {
		httpErr(w, http.StatusConflict, "connect the drive first")
		return "", false
	}
	return st.MountPoint, true
}

func (d *Daemon) deletedFiles(w http.ResponseWriter, r *http.Request) {
	mp, ok := d.drivePoint(w, r)
	if !ok {
		return
	}
	list, err := cloudfiles.DeletedFiles(r.Context(), mp)
	if err != nil {
		httpErr(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, list)
}

func (d *Daemon) restoreDeleted(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ID string `json:"id"`
	}
	if err := readJSON(r, &body); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	mp, ok := d.drivePoint(w, r)
	if !ok {
		return
	}
	to, err := cloudfiles.RestoreDeleted(r.Context(), mp, body.ID)
	if err != nil {
		httpErr(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, map[string]string{"path": to})
}

func (d *Daemon) emptyDeleted(w http.ResponseWriter, r *http.Request) {
	mp, ok := d.drivePoint(w, r)
	if !ok {
		return
	}
	n, err := cloudfiles.EmptyDeleted(r.Context(), mp)
	if err != nil {
		httpErr(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, map[string]int{"removed": n})
}

package cfapi

import (
	"bufio"
	"os"
	"strconv"
	"strings"
	"testing"
	"unsafe"
)

// testdata/layout.txt comes from Microsoft's header (see testdata/layout.c).
func TestLayoutsMatchTheHeader(t *testing.T) {
	var (
		bi  basicInfo
		md  fsMetadata
		pc  placeholderCreateInfo
		sp  syncPolicies
		sr  syncRegistration
		ci  callbackInfo
		fd  fetchDataParams
		cn  cancelParams
		rn  renameParams
		rc  renameCompletionParams
		fl  flagParams
		oi  operationInfo
		td  transferDataOp
		tp  transferPlaceholdersOp
		ack ackOp
		cr  callbackRegistration
		si  standardInfo
	)
	// The size of a union member as cfapi counts ParamSize: up to the end of
	// its last field.
	got := map[string]uintptr{
		"FILE_BASIC_INFO":                      unsafe.Sizeof(bi),
		"CF_FS_METADATA":                       unsafe.Sizeof(md),
		"CF_FS_METADATA.FileSize":              unsafe.Offsetof(md.FileSize),
		"CF_PLACEHOLDER_CREATE_INFO":           unsafe.Sizeof(pc),
		"CF_PLACEHOLDER_CREATE_INFO.Metadata":  unsafe.Offsetof(pc.Metadata),
		"CF_PLACEHOLDER_CREATE_INFO.Identity":  unsafe.Offsetof(pc.FileIdentity),
		"CF_PLACEHOLDER_CREATE_INFO.Flags":     unsafe.Offsetof(pc.Flags),
		"CF_PLACEHOLDER_CREATE_INFO.Result":    unsafe.Offsetof(pc.Result),
		"CF_PLACEHOLDER_CREATE_INFO.CreateUsn": unsafe.Offsetof(pc.CreateUsn),
		"CF_SYNC_POLICIES":                     unsafe.Sizeof(sp),
		"CF_SYNC_POLICIES.Population":          unsafe.Offsetof(sp.PopulationPrimary),
		"CF_SYNC_POLICIES.InSync":              unsafe.Offsetof(sp.InSync),
		"CF_SYNC_POLICIES.PlaceholderMgmt":     unsafe.Offsetof(sp.PlaceholderManagement),
		"CF_SYNC_REGISTRATION":                 unsafe.Sizeof(sr),
		"CF_SYNC_REGISTRATION.ProviderName":    unsafe.Offsetof(sr.ProviderName),
		"CF_SYNC_REGISTRATION.FileIdentity":    unsafe.Offsetof(sr.FileIdentity),
		"CF_SYNC_REGISTRATION.ProviderId":      unsafe.Offsetof(sr.ProviderID),
		"CF_CALLBACK_INFO":                     unsafe.Sizeof(ci),
		"CF_CALLBACK_INFO.ConnectionKey":       unsafe.Offsetof(ci.ConnectionKey),
		"CF_CALLBACK_INFO.CallbackContext":     unsafe.Offsetof(ci.CallbackContext),
		"CF_CALLBACK_INFO.VolumeDosName":       unsafe.Offsetof(ci.VolumeDosName),
		"CF_CALLBACK_INFO.FileSize":            unsafe.Offsetof(ci.FileSize),
		"CF_CALLBACK_INFO.NormalizedPath":      unsafe.Offsetof(ci.NormalizedPath),
		"CF_CALLBACK_INFO.TransferKey":         unsafe.Offsetof(ci.TransferKey),
		"CF_CALLBACK_INFO.ProcessInfo":         unsafe.Offsetof(ci.ProcessInfo),
		"CF_CALLBACK_INFO.RequestKey":          unsafe.Offsetof(ci.RequestKey),
		"PARAMS.Flags":                         unsafe.Offsetof(fl.Flags),
		"PARAMS.FetchData.RequiredFileOffset":  unsafe.Offsetof(fd.RequiredFileOffset),
		"PARAMS.FetchData.RequiredLength":      unsafe.Offsetof(fd.RequiredLength),
		"PARAMS.Cancel.FileOffset":             unsafe.Offsetof(cn.FileOffset),
		"PARAMS.Rename.TargetPath":             unsafe.Offsetof(rn.TargetPath),
		"PARAMS.RenameCompletion.SourcePath":   unsafe.Offsetof(rc.SourcePath),
		"CF_OPERATION_INFO":                    unsafe.Sizeof(oi),
		"CF_OPERATION_INFO.ConnectionKey":      unsafe.Offsetof(oi.ConnectionKey),
		"CF_OPERATION_INFO.RequestKey":         unsafe.Offsetof(oi.RequestKey),
		"OP.TransferData.CompletionStatus":     unsafe.Offsetof(td.CompletionStatus),
		"OP.TransferData.Buffer":               unsafe.Offsetof(td.Buffer),
		"OP.TransferData.Size":                 unsafe.Sizeof(td),
		"OP.TransferPlaceholders.Array":        unsafe.Offsetof(tp.PlaceholderArray),
		"OP.TransferPlaceholders.Processed":    unsafe.Offsetof(tp.EntriesProcessed),
		"OP.TransferPlaceholders.Size":         unsafe.Sizeof(tp),
		"OP.AckDelete.Size":                    unsafe.Sizeof(ack),
		"OP.AckRename.Size":                    unsafe.Sizeof(ack),
		"CF_CALLBACK_REGISTRATION":             unsafe.Sizeof(cr),
		"CF_CALLBACK_REGISTRATION.Callback":    unsafe.Offsetof(cr.Callback),
		"STANDARD_INFO.PinState":               unsafe.Offsetof(si.PinState),
		"STANDARD_INFO.InSyncState":            unsafe.Offsetof(si.InSyncState),
		"STANDARD_INFO.FileIdentity":           unsafe.Offsetof(si.FileIdentity),
		"CONST.CallbackNotifyRenameCompletion": CallbackNotifyRenameCompletion,
		"CONST.CallbackNotifyDelete":           CallbackNotifyDelete,
		"CONST.CallbackFetchPlaceholders":      CallbackFetchPlaceholders,
		"CONST.OpTransferPlaceholders":         opTransferPlaceholders,
		"CONST.OpAckRename":                    opAckRename,
	}
	f, err := os.Open("testdata/layout.txt")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	seen := 0
	for s := bufio.NewScanner(f); s.Scan(); {
		name, value, ok := strings.Cut(strings.TrimSpace(s.Text()), " ")
		if !ok {
			continue
		}
		want, err := strconv.Atoi(value)
		if err != nil {
			t.Fatal(err)
		}
		v, known := got[name]
		if !known {
			t.Errorf("%s isn't checked", name)
		} else if int(v) != want {
			t.Errorf("%s is %d, the header says %d", name, v, want)
		}
		seen++
	}
	if seen != len(got) {
		t.Errorf("the header output has %d entries, %d are checked", seen, len(got))
	}
}

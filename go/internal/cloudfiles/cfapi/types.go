// Package cfapi is the part of the Windows Cloud Files API (cfapi.h) that
// Enter Space Light uses. It ships with Windows 10 1709 and later: there is
// no driver to install and no third-party code.
//
// The structures here are for 64-bit Windows. testdata/layout.c prints their sizes
// and field offsets from Microsoft's header; CI compiles it and compares the
// result with testdata/layout.txt, and layout_test.go (which runs on any
// machine) compares these definitions with the same file.
package cfapi

// Callback types (CF_CALLBACK_TYPE).
const (
	CallbackFetchData              = 0
	CallbackCancelFetchData        = 2
	CallbackFetchPlaceholders      = 3
	CallbackNotifyDelete           = 9
	CallbackNotifyDeleteCompletion = 10
	CallbackNotifyRename           = 11
	CallbackNotifyRenameCompletion = 12
	callbackNone                   = 0xffffffff
)

// Callback flags.
const (
	DeleteIsDirectory = 0x1
	DeleteIsUndelete  = 0x2

	RenameIsDirectory   = 0x1
	RenameSourceInScope = 0x2
	RenameTargetInScope = 0x4
)

// Operation types (CF_OPERATION_TYPE).
const (
	opTransferData         = 0
	opTransferPlaceholders = 4
	opAckDelete            = 6
	opAckRename            = 7
)

const (
	transferPlaceholdersDisableOnDemandPopulation = 0x2

	registerUpdate           = 0x1
	registerMarkInSyncOnRoot = 0x4

	hydrationProgressive    = 1
	hydrationAutoDehydrate  = 0x0004
	populationPartial       = 0
	connectRequireFullPath  = 0x00000004
	createFlagMarkInSync    = 0x00000002
	convertMarkInSync       = 0x00000001
	updateVerifyInSync      = 0x00000001
	updateMarkInSync        = 0x00000002
	updateDehydrate         = 0x00000004
	updateDisablePopulation = 0x00000010
	placeholderInfoStandard = 1
)

// In-sync and pin states.
const (
	InSync = 1

	PinPinned   = 1
	PinUnpinned = 2
)

type basicInfo struct {
	CreationTime   int64
	LastAccessTime int64
	LastWriteTime  int64
	ChangeTime     int64
	FileAttributes uint32
	_              uint32
}

type fsMetadata struct {
	Basic    basicInfo
	FileSize int64
}

type placeholderCreateInfo struct {
	RelativeFileName   *uint16
	Metadata           fsMetadata
	FileIdentity       *byte
	FileIdentityLength uint32
	Flags              uint32
	Result             int32
	_                  uint32
	CreateUsn          int64
}

type syncPolicies struct {
	StructSize            uint32
	HydrationPrimary      uint16
	HydrationModifier     uint16
	PopulationPrimary     uint16
	PopulationModifier    uint16
	InSync                uint32
	HardLink              uint32
	PlaceholderManagement uint32
}

type syncRegistration struct {
	StructSize             uint32
	ProviderName           *uint16
	ProviderVersion        *uint16
	SyncRootIdentity       *byte
	SyncRootIdentityLength uint32
	FileIdentity           *byte
	FileIdentityLength     uint32
	ProviderID             [4]uint32 // a GUID
}

type callbackInfo struct {
	StructSize             uint32
	ConnectionKey          int64
	CallbackContext        uintptr
	VolumeGUIDName         *uint16
	VolumeDosName          *uint16
	VolumeSerialNumber     uint32
	SyncRootFileID         int64
	SyncRootIdentity       *byte
	SyncRootIdentityLength uint32
	FileID                 int64
	FileSize               int64
	FileIdentity           *byte
	FileIdentityLength     uint32
	NormalizedPath         *uint16
	TransferKey            int64
	PriorityHint           uint8
	CorrelationVector      uintptr
	ProcessInfo            uintptr
	RequestKey             int64
}

// CF_CALLBACK_PARAMETERS is a size followed by a union; these are the
// members read here.
type fetchDataParams struct {
	ParamSize          uint32
	_                  uint32
	Flags              uint32
	_                  uint32
	RequiredFileOffset int64
	RequiredLength     int64
}

type cancelParams struct {
	ParamSize  uint32
	_          uint32
	Flags      uint32
	_          uint32
	FileOffset int64
	Length     int64
}

type flagParams struct {
	ParamSize uint32
	_         uint32
	Flags     uint32
}

type renameParams struct {
	ParamSize  uint32
	_          uint32
	Flags      uint32
	_          uint32
	TargetPath *uint16
}

type renameCompletionParams struct {
	ParamSize  uint32
	_          uint32
	Flags      uint32
	_          uint32
	SourcePath *uint16
}

type operationInfo struct {
	StructSize        uint32
	Type              uint32
	ConnectionKey     int64
	TransferKey       int64
	CorrelationVector uintptr
	SyncStatus        uintptr
	RequestKey        int64
}

// CF_OPERATION_PARAMETERS, one struct per union member used.
type transferDataOp struct {
	ParamSize        uint32
	_                uint32
	Flags            uint32
	CompletionStatus uint32
	Buffer           *byte
	Offset           int64
	Length           int64
}

type transferPlaceholdersOp struct {
	ParamSize             uint32
	_                     uint32
	Flags                 uint32
	CompletionStatus      uint32
	PlaceholderTotalCount int64
	PlaceholderArray      *placeholderCreateInfo
	PlaceholderCount      uint32
	EntriesProcessed      uint32
}

type ackOp struct {
	ParamSize        uint32
	_                uint32
	Flags            uint32
	CompletionStatus uint32
}

type callbackRegistration struct {
	Type     uint32
	Callback uintptr
}

type standardInfo struct {
	OnDiskDataSize     int64
	ValidatedDataSize  int64
	ModifiedDataSize   int64
	PropertiesSize     int64
	PinState           uint32
	InSyncState        uint32
	FileID             int64
	SyncRootFileID     int64
	FileIdentityLength uint32
	FileIdentity       [1]byte
}

// Prints the layouts types.go must match, from Microsoft's own header.
//   cl /nologo layout.c && layout.exe > layout.txt
#include <windows.h>
#include <cfapi.h>
#include <stddef.h>
#include <stdio.h>

#define V(name, v) printf("%s %d\n", name, (int)(v))
#define SZ(name, t) V(name, sizeof(t))
#define OFF(name, t, f) V(name, offsetof(t, f))
#define P(name, f) OFF(name, CF_CALLBACK_PARAMETERS, f)
#define O(name, f) V(name, offsetof(CF_OPERATION_PARAMETERS, f))
#define OPSIZE(name, m) \
    V(name, offsetof(CF_OPERATION_PARAMETERS, m) + sizeof(((CF_OPERATION_PARAMETERS *)0)->m))

int main(void) {
    SZ("FILE_BASIC_INFO", FILE_BASIC_INFO);
    SZ("CF_FS_METADATA", CF_FS_METADATA);
    OFF("CF_FS_METADATA.FileSize", CF_FS_METADATA, FileSize);
    SZ("CF_PLACEHOLDER_CREATE_INFO", CF_PLACEHOLDER_CREATE_INFO);
    OFF("CF_PLACEHOLDER_CREATE_INFO.Metadata", CF_PLACEHOLDER_CREATE_INFO, FsMetadata);
    OFF("CF_PLACEHOLDER_CREATE_INFO.Identity", CF_PLACEHOLDER_CREATE_INFO, FileIdentity);
    OFF("CF_PLACEHOLDER_CREATE_INFO.Flags", CF_PLACEHOLDER_CREATE_INFO, Flags);
    OFF("CF_PLACEHOLDER_CREATE_INFO.Result", CF_PLACEHOLDER_CREATE_INFO, Result);
    OFF("CF_PLACEHOLDER_CREATE_INFO.CreateUsn", CF_PLACEHOLDER_CREATE_INFO, CreateUsn);
    SZ("CF_SYNC_POLICIES", CF_SYNC_POLICIES);
    OFF("CF_SYNC_POLICIES.Population", CF_SYNC_POLICIES, Population);
    OFF("CF_SYNC_POLICIES.InSync", CF_SYNC_POLICIES, InSync);
    OFF("CF_SYNC_POLICIES.PlaceholderMgmt", CF_SYNC_POLICIES, PlaceholderManagement);
    SZ("CF_SYNC_REGISTRATION", CF_SYNC_REGISTRATION);
    OFF("CF_SYNC_REGISTRATION.ProviderName", CF_SYNC_REGISTRATION, ProviderName);
    OFF("CF_SYNC_REGISTRATION.FileIdentity", CF_SYNC_REGISTRATION, FileIdentity);
    OFF("CF_SYNC_REGISTRATION.ProviderId", CF_SYNC_REGISTRATION, ProviderId);
    SZ("CF_CALLBACK_INFO", CF_CALLBACK_INFO);
    OFF("CF_CALLBACK_INFO.ConnectionKey", CF_CALLBACK_INFO, ConnectionKey);
    OFF("CF_CALLBACK_INFO.CallbackContext", CF_CALLBACK_INFO, CallbackContext);
    OFF("CF_CALLBACK_INFO.VolumeDosName", CF_CALLBACK_INFO, VolumeDosName);
    OFF("CF_CALLBACK_INFO.FileSize", CF_CALLBACK_INFO, FileSize);
    OFF("CF_CALLBACK_INFO.NormalizedPath", CF_CALLBACK_INFO, NormalizedPath);
    OFF("CF_CALLBACK_INFO.TransferKey", CF_CALLBACK_INFO, TransferKey);
    OFF("CF_CALLBACK_INFO.ProcessInfo", CF_CALLBACK_INFO, ProcessInfo);
    OFF("CF_CALLBACK_INFO.RequestKey", CF_CALLBACK_INFO, RequestKey);
    P("PARAMS.Flags", Delete.Flags);
    P("PARAMS.FetchData.RequiredFileOffset", FetchData.RequiredFileOffset);
    P("PARAMS.FetchData.RequiredLength", FetchData.RequiredLength);
    P("PARAMS.Cancel.FileOffset", Cancel.FetchData.FileOffset);
    P("PARAMS.Rename.TargetPath", Rename.TargetPath);
    P("PARAMS.RenameCompletion.SourcePath", RenameCompletion.SourcePath);
    SZ("CF_OPERATION_INFO", CF_OPERATION_INFO);
    OFF("CF_OPERATION_INFO.ConnectionKey", CF_OPERATION_INFO, ConnectionKey);
    OFF("CF_OPERATION_INFO.RequestKey", CF_OPERATION_INFO, RequestKey);
    O("OP.TransferData.CompletionStatus", TransferData.CompletionStatus);
    O("OP.TransferData.Buffer", TransferData.Buffer);
    OPSIZE("OP.TransferData.Size", TransferData);
    O("OP.TransferPlaceholders.Array", TransferPlaceholders.PlaceholderArray);
    O("OP.TransferPlaceholders.Processed", TransferPlaceholders.EntriesProcessed);
    OPSIZE("OP.TransferPlaceholders.Size", TransferPlaceholders);
    OPSIZE("OP.AckDelete.Size", AckDelete);
    OPSIZE("OP.AckRename.Size", AckRename);
    SZ("CF_CALLBACK_REGISTRATION", CF_CALLBACK_REGISTRATION);
    OFF("CF_CALLBACK_REGISTRATION.Callback", CF_CALLBACK_REGISTRATION, Callback);
    OFF("STANDARD_INFO.PinState", CF_PLACEHOLDER_STANDARD_INFO, PinState);
    OFF("STANDARD_INFO.InSyncState", CF_PLACEHOLDER_STANDARD_INFO, InSyncState);
    OFF("STANDARD_INFO.FileIdentity", CF_PLACEHOLDER_STANDARD_INFO, FileIdentity);
    V("CONST.CallbackNotifyRenameCompletion", CF_CALLBACK_TYPE_NOTIFY_RENAME_COMPLETION);
    V("CONST.CallbackNotifyDelete", CF_CALLBACK_TYPE_NOTIFY_DELETE);
    V("CONST.CallbackFetchPlaceholders", CF_CALLBACK_TYPE_FETCH_PLACEHOLDERS);
    V("CONST.OpTransferPlaceholders", CF_OPERATION_TYPE_TRANSFER_PLACEHOLDERS);
    V("CONST.OpAckRename", CF_OPERATION_TYPE_ACK_RENAME);
    return 0;
}

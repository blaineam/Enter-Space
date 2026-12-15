# Rclone Provider Extra Configuration Steps Audit

This document catalogs all rclone providers that require interactive configuration
steps beyond simple key-value parameter entry and standard OAuth. These providers
need special UI handling in Enter Space's add/edit remote flow.

## Status Key

| Status | Meaning |
|--------|---------|
| **HANDLED** | Already implemented in Enter Space |
| **NEEDS HANDLING** | Requires new UI implementation |
| **LOW PRIORITY** | Extra steps exist but are optional or rarely used |
| **EXCLUDED** | Provider is excluded from the app |

---

## Tier 1: Providers with Mandatory Post-Auth Selection Steps

These providers require interactive selection steps AFTER OAuth or credential
entry that the user cannot reasonably skip.

### 1. OneDrive — **HANDLED**

- **rclone type:** `onedrive`
- **Implementation:** `OneDriveDriveSelectorView.swift`
- **Extra steps after OAuth:**
  1. Select connection type (Personal / SharePoint root / SharePoint URL / Search / Manual ID)
  2. Select specific drive from list (fetched via Microsoft Graph API)
  3. Sets `drive_type` and `drive_id` config parameters
- **API used:** Microsoft Graph API (`/me/drives`, `/sites?search=`)
- **Config method:** `updateRemoteConfigDirect()` (avoids re-triggering OAuth)

### 2. Zoho WorkDrive — **NEEDS HANDLING**

- **rclone type:** `zoho`
- **Extra steps after OAuth:**
  1. **Select Team** — rclone lists available teams, user picks one (sets `team_id` or equivalent)
  2. **Select Workspace** — rclone lists workspaces within the chosen team, user picks one
- **API:** Zoho WorkDrive API (team listing + workspace listing endpoints, authenticated via OAuth token)
- **Config parameters:** Team ID, Workspace ID
- **Priority:** HIGH — without these selections the remote doesn't know which workspace to access
- **Complexity:** Medium — two sequential selection steps, similar to OneDrive pattern

### 3. Google Drive (Team/Shared Drives) — **NEEDS HANDLING**

- **rclone type:** `drive`
- **Extra steps after OAuth:**
  1. "Configure this as a Shared Drive (Team Drive)?" — Yes/No prompt
  2. If Yes: lists available Shared Drives, user selects one (sets `team_drive` parameter)
- **API:** Google Drive API (`/drives` endpoint to list shared drives, authenticated via OAuth token)
- **Config parameters:** `team_drive` (drive ID)
- **Priority:** HIGH — Shared Drives are very common in business/enterprise Google Workspace
- **Complexity:** Low — single optional selection step
- **Note:** Personal Drive users can skip this entirely (answer "No")

### 4. Jottacloud — **NEEDS HANDLING**

- **rclone type:** `jottacloud`
- **Extra steps after OAuth:**
  1. Authentication type selection: Standard (personal login token) / Legacy (username+password)
  2. "Use a non-standard device/mountpoint?" — Yes/No
  3. If Yes: select **device** (e.g., "Jotta", or a custom device name)
  4. If Yes: select **mountpoint** (e.g., "Archive", "Sync", "Backup", "Latest", "Links", "Shared", "Trash")
- **Config parameters:** `device`, `mountpoint`
- **Defaults:** device=`Jotta`, mountpoint=`Archive`
- **API:** Jottacloud internal API (device listing, mountpoint listing — endpoints not publicly documented, rclone uses internal Jottacloud API calls)
- **Priority:** HIGH — the default device/mountpoint works for most users, but Backup/Sync users need the selection
- **Complexity:** Medium — two selection steps, but defaults work for the common case
- **Strategy:** Could default to Jotta/Archive and offer an "Advanced: Choose device/mountpoint" option

---

## Tier 2: Providers with Optional/Situational Extra Steps

These providers have extra interactive steps that only apply in certain
configurations or can reasonably use defaults.

### 5. Seafile — **LOW PRIORITY**

- **rclone type:** `seafile`
- **Extra steps:**
  1. Optional: select specific library name (or leave blank for all non-encrypted libraries)
  2. Optional: 2FA code entry (if account has 2FA enabled)
  3. Optional: library password (for encrypted libraries)
- **Config parameters:** `library`, `library_key`, `2fa`
- **Priority:** LOW — blank library name accesses all libraries, 2FA is entered as a parameter
- **Note:** These can be handled as regular text fields in the existing options UI

### 6. Citrix ShareFile — **EXCLUDED**

- **rclone type:** `sharefile`
- **Extra steps:** Root folder selection from predefined list (Personal Folders / Favorites / Shared Folders / Connectors / All)
- **Currently:** Excluded from app (`excludedProviderTypes`)
- **Note:** If ever un-excluded, would need a simple picker for root folder type

### 7. Proton Drive — **EXCLUDED**

- **rclone type:** `protondrive`
- **Extra steps:** Requires pre-generated encryption keys (must log in via browser first), optional 2FA code, optional mailbox password
- **Currently:** Excluded from app (`excludedProviderTypes`)
- **Note:** Special auth flow (not standard OAuth), complex prerequisite

---

## Tier 3: Providers with Standard OAuth Only (No Extra Steps)

These providers use OAuth but have NO post-auth interactive selections.

| Provider | rclone type | Notes |
|----------|-------------|-------|
| Dropbox | `dropbox` | No post-auth steps. Team namespaces are advanced config only. |
| Box | `box` | No post-auth steps. See Box OAuth section below. |
| pCloud | `pcloud` | No post-auth steps. |
| Yandex Disk | `yandex` | No post-auth steps. |
| HiDrive | `hidrive` | No post-auth steps. |
| PikPak | `pikpak` | Username/password auth, no extra steps. |
| MEGA | `mega` | Username/password auth, no extra steps. |
| put.io | `putio` | OAuth only, no extra steps. |
| Premiumize.me | `premiumizeme` | OAuth only, no extra steps. |
| Koofr | `koofr` | Username/password, no extra steps. |
| Mail.ru Cloud | `mailru` | Username/password, no extra steps. |
| Quatrix | `quatrix` | API key + host, no extra steps. |
| SugarSync | `sugarsync` | Username/password for token, no extra steps. |
| 1Fichier | `fichier` | API key, no extra steps. |
| Internet Archive | `internetarchive` | Access key/secret, no extra steps. |
| OpenDrive | `opendrive` | Username/password, no extra steps. |

---

## Box Custom OAuth / Okta Investigation

### Question: Can Box accounts use custom OAuth providers like Okta?

**Finding:** Box itself supports SSO via Okta/SAML at the Box admin level, but this
is transparent to the OAuth flow — the user gets redirected to their Okta login page
as part of Box's standard OAuth authorization URL. Rclone's Box backend does expose
`auth_url` and `token_url` advanced parameters that could theoretically point to
custom endpoints, but this is NOT how Okta+Box integration works.

### How Box + Okta Actually Works

1. **Box Admin configures SSO** with Okta in the Box Admin Console
2. When a user goes through Box's standard OAuth flow, Box detects the user's
   domain and redirects to Okta for authentication
3. After Okta auth, the user is redirected back to Box, which completes the
   OAuth token exchange normally
4. **The OAuth endpoints stay the same** — Box handles the Okta redirect internally

### Box Config Parameters Available

| Parameter | Purpose | Default |
|-----------|---------|---------|
| `client_id` | Custom OAuth app client ID | rclone's built-in |
| `client_secret` | Custom OAuth app client secret | rclone's built-in |
| `auth_url` | Custom auth endpoint | Box default |
| `token_url` | Custom token endpoint | Box default |
| `box_config_file` | JWT auth config file (service accounts) | none |
| `box_sub_type` | `user` or `enterprise` (JWT only) | `user` |

---

## Box + Okta OAuth "Cancelled by User" Bug

### Reported Issue

Box users with Okta SSO report: "Config failed to refresh token - oauth flow was
cancelled by user." The OAuth never completes and the user can't authenticate.

### Root Cause Analysis

The issue is caused by **`ASWebAuthenticationSession` with `callbackURLScheme: nil`**
failing to handle Okta's multi-domain redirect chain properly.

**Normal Box OAuth redirect chain:**
```
Box auth page -> User logs in -> Redirect to localhost:53682
```

**Box + Okta SSO redirect chain:**
```
Box auth page -> Redirect to Okta -> Okta login -> Redirect back to Box -> Redirect to localhost:53682
```

**Why this fails:**

1. `ASWebAuthenticationSession` with `callbackURLScheme: nil` cannot auto-complete
   on HTTP/HTTPS redirects — it only auto-completes on custom URL schemes. The final
   redirect to `http://localhost:53682` is never intercepted as a "callback".

2. The app relies on a polling mechanism (checking `Rclone.getInstance().authState`
   every 200ms) to detect when rclone's local server receives the code. But with
   Okta in the chain, the multi-domain redirects may cause:
   - The `ASWebAuthenticationSession` to drop/fail during Okta's redirect
   - The session to report `canceledLogin` due to navigation issues
   - The polling timer to prematurely detect "completion" and call `.cancel()`

3. When the session is cancelled (either by the user or programmatically), the app
   calls `Rclone.getInstance().cancelPendingAuth()`, which shuts down rclone's
   localhost OAuth server before it receives the authorization code.

### Recommended Fixes (Priority Order)

**Fix 1 (Quick Win): Use WKWebView for SSO-prone providers**

The app already has `OAuthWebView.swift` (WKWebView-based) that handles multi-redirect
chains correctly. For Box and other SSO-prone providers, use this instead of
`ASWebAuthenticationSession`:

```swift
// In RemoteOptionsView/EditRemoteView:
let ssoProneProviders = ["box"]  // Add others as discovered
if ssoProneProviders.contains(providerName) {
    // Use OAuthWebViewContainer sheet instead of ASWebAuthenticationSession
} else {
    // Use ASWebAuthenticationSession as current
}
```

**Fix 2 (Better UX): Custom URL scheme callback**

As outlined in `OAUTH_HTTPS_PLAN.md` "Option C", use `enterspace://oauth/callback`
as the `callbackURLScheme`. This lets `ASWebAuthenticationSession` properly detect
the final redirect regardless of how many intermediate SSO redirects occur.
Requires rclone fork changes to inject a custom `redirect_uri`.

**Fix 3 (User Workaround): Documentation**

Box Enterprise SSO users can create a Box-specific password in:
Box Settings > Account > Authentication. This bypasses Okta during rclone OAuth.
Add a help text link in the UI when configuring Box.

### Key Files

- `RemoteOptionsView.swift:306-308` — `callbackURLScheme: nil` is set here
- `EditRemoteView.swift:491-493` — Same pattern in edit/re-auth flow
- `OAuthWebView.swift` — Existing WKWebView fallback that handles redirects correctly
- `rclone/OAUTH_HTTPS_PLAN.md` — Existing analysis of OAuth approach options

---

## Reusable Post-Auth Configuration System — IMPLEMENTED

### Problem

OneDrive's post-auth drive selection was implemented as a one-off
`OneDriveDriveSelectorView`. Adding support for Zoho, Google Drive, and
Jottacloud required a reusable pattern.

### Implementation Files

| File | Purpose |
|------|---------|
| `EnterSpaceShared/PostAuthConfigStep.swift` | Protocol, types, and `PostAuthFlowRegistry` |
| `EnterSpaceShared/PostAuthSteps/OneDriveSteps.swift` | OneDrive drive type + drive selection steps |
| `EnterSpaceShared/PostAuthSteps/GoogleDriveSteps.swift` | Google Drive shared drive selection step |
| `EnterSpaceShared/PostAuthSteps/JottacloudSteps.swift` | Jottacloud token + device + mountpoint steps |
| `EnterSpaceShared/PostAuthSteps/ZohoSteps.swift` | Zoho WorkDrive team + workspace steps |
| `EnterSpace/RemoteManager/PostAuthConfigView.swift` | Generic UI for all post-auth config flows |

### Architecture: `PostAuthConfigStep` Protocol

```swift
/// Defines a single post-auth configuration step for a provider
protocol PostAuthConfigStep {
    /// Unique identifier for this step
    var stepId: String { get }

    /// Display title for the step (e.g., "Select Team", "Choose Drive")
    var title: String { get }

    /// Description text shown to the user
    var description: String { get }

    /// Whether this step can be skipped (has a sensible default)
    var isOptional: Bool { get }

    /// The rclone config parameter this step sets
    var configKey: String { get }

    /// Load available options for this step
    /// Takes the remote name to access existing config (e.g., OAuth tokens)
    func loadOptions(remoteName: String, rcloneManager: RcloneManager) async throws -> [SelectionOption]

    /// Default value if step is skipped
    var defaultValue: String? { get }
}

/// A selectable option in a post-auth step
struct SelectionOption: Identifiable, Hashable {
    let id: String          // The value to save to config
    let title: String       // Display name
    let subtitle: String?   // Secondary info (type, owner, URL, etc.)
}
```

### Proposed Architecture: `PostAuthConfigFlow`

```swift
/// Defines the complete post-auth configuration flow for a provider
struct PostAuthConfigFlow {
    let providerType: String              // e.g., "onedrive", "zoho", "drive"
    let steps: [any PostAuthConfigStep]   // Ordered list of steps
    let useDirectConfigUpdate: Bool       // Use updateRemoteConfigDirect() vs updateRemoteConfig()
}
```

### Proposed Architecture: `PostAuthConfigView` (Generic UI)

```swift
/// A generic view that walks the user through post-auth config steps
struct PostAuthConfigView: View {
    let remoteName: String
    let flow: PostAuthConfigFlow
    let onComplete: () -> Void
    let onCancel: () -> Void

    @State private var currentStepIndex = 0
    @State private var selections: [String: String] = [:]  // stepId -> selected value
    @State private var options: [SelectionOption] = []
    @State private var isLoading = true
    @State private var error: String?

    // Renders:
    // - Progress indicator (step X of Y)
    // - Current step title + description
    // - List of selectable options (loaded async)
    // - "Skip" button if step is optional
    // - "Next" / "Done" button
    // - Saves all selections via updateRemoteConfigDirect()
}
```

### Provider Step Implementations

#### OneDrive Steps (refactored from OneDriveDriveSelectorView)

```swift
struct OneDriveDriveTypeStep: PostAuthConfigStep {
    let stepId = "drive_type"
    let title = "Connection Type"
    let configKey = "drive_type"
    let isOptional = false
    // Returns: personal, documentLibrary, etc.
    // Static options, no API call needed
}

struct OneDriveDriveSelectionStep: PostAuthConfigStep {
    let stepId = "drive_id"
    let title = "Select Drive"
    let configKey = "drive_id"
    let isOptional = false
    // Calls Microsoft Graph API /me/drives
}
```

#### Google Drive Steps

```swift
struct GoogleDriveSharedDriveStep: PostAuthConfigStep {
    let stepId = "team_drive"
    let title = "Shared Drive"
    let description = "Configure this as a Shared Drive (Team Drive)?"
    let configKey = "team_drive"
    let isOptional = true  // Most users use personal drive
    let defaultValue = ""  // Empty = personal drive
    // Calls Google Drive API /drives to list shared drives
}
```

#### Zoho WorkDrive Steps

```swift
struct ZohoTeamStep: PostAuthConfigStep {
    let stepId = "team_id"
    let title = "Select Team"
    let configKey = "team_id"  // Actual rclone param TBD
    let isOptional = false
    // Calls Zoho WorkDrive API to list teams
}

struct ZohoWorkspaceStep: PostAuthConfigStep {
    let stepId = "workspace_id"
    let title = "Select Workspace"
    let configKey = "workspace_id"  // Actual rclone param TBD
    let isOptional = false
    // Calls Zoho WorkDrive API to list workspaces for selected team
}
```

#### Jottacloud Steps

```swift
struct JottacloudDeviceStep: PostAuthConfigStep {
    let stepId = "device"
    let title = "Select Device"
    let configKey = "device"
    let isOptional = true  // Default "Jotta" works for most
    let defaultValue = "Jotta"
    // Calls Jottacloud API to list devices
}

struct JottacloudMountpointStep: PostAuthConfigStep {
    let stepId = "mountpoint"
    let title = "Select Mountpoint"
    let configKey = "mountpoint"
    let isOptional = true  // Default "Archive" works for most
    let defaultValue = "Archive"
    // Calls Jottacloud API to list mountpoints for selected device
}
```

### Provider Registration

```swift
/// Registry mapping provider types to their post-auth flows
enum PostAuthFlowRegistry {
    static func flow(for providerType: String) -> PostAuthConfigFlow? {
        switch providerType {
        case "onedrive":
            return PostAuthConfigFlow(
                providerType: "onedrive",
                steps: [OneDriveDriveTypeStep(), OneDriveDriveSelectionStep()],
                useDirectConfigUpdate: true
            )
        case "drive":
            return PostAuthConfigFlow(
                providerType: "drive",
                steps: [GoogleDriveSharedDriveStep()],
                useDirectConfigUpdate: true
            )
        case "zoho":
            return PostAuthConfigFlow(
                providerType: "zoho",
                steps: [ZohoTeamStep(), ZohoWorkspaceStep()],
                useDirectConfigUpdate: true
            )
        case "jottacloud":
            return PostAuthConfigFlow(
                providerType: "jottacloud",
                steps: [JottacloudDeviceStep(), JottacloudMountpointStep()],
                useDirectConfigUpdate: true
            )
        default:
            return nil  // No post-auth steps needed
        }
    }

    /// Check if a provider needs post-auth configuration
    static func needsPostAuthConfig(_ providerType: String) -> Bool {
        return flow(for: providerType) != nil
    }
}
```

### Integration with RemoteOptionsView

The key change in `RemoteOptionsView.swift` would replace the OneDrive-specific
check with a generic post-auth flow check:

```swift
// BEFORE (current code, line ~219):
if providerName == "onedrive" && !oneDriveFlowHandled {
    oneDriveFlowHandled = true
    createdRemoteName = chosenName
    showingOneDriveSelector = true
}

// AFTER (proposed):
if let flow = PostAuthFlowRegistry.flow(for: providerName),
   !postAuthFlowHandled {
    postAuthFlowHandled = true
    createdRemoteName = chosenName
    activePostAuthFlow = flow
    showingPostAuthConfig = true
}
```

### Dependent Steps

Some flows have steps that depend on previous selections (e.g., Zoho workspace
depends on team selection). The `loadOptions` method receives the `remoteName`
so it can read the current config including previous step selections saved via
`updateRemoteConfigDirect()`. Each step saves its selection immediately, so
subsequent steps can read prior selections from the remote config.

### Text Entry Steps

For steps that need free-text input rather than selection (e.g., OneDrive manual
drive ID, SharePoint URL), the `SelectionOption` list would be empty and the
view would show a text field instead. This can be indicated by an additional
property on the step:

```swift
enum StepInputType {
    case selection       // Pick from a list
    case textEntry       // Free-form text input
    case staticOptions   // Pick from hardcoded options (not API-loaded)
}
```

---

## Implementation Status

| Item | Status | Notes |
|------|--------|-------|
| Reusable `PostAuthConfigView` framework | DONE | Generic step-based UI with progress bar |
| OneDrive steps (drive type + drive selection) | DONE | Refactored into `OneDriveSteps.swift` |
| Google Drive shared drive selection | DONE | `GoogleDriveSteps.swift` — paginated drive listing |
| Jottacloud token + device + mountpoint | DONE | `JottacloudSteps.swift` — PAT flow with link, XML parsing |
| Zoho WorkDrive team + workspace | DONE | `ZohoSteps.swift` — multi-region support |
| Integration into RemoteOptionsView | DONE | Generic `PostAuthFlowRegistry` check replaces OneDrive-specific code |
| Integration into EditRemoteView | DONE | Re-auth flow supports all post-auth providers |
| Box/Okta OAuth investigation | DONE | Root cause identified, fix recommendations documented |

## Remaining Work

1. **Box OAuth Fix:** Implement Fix 1 (WKWebView for SSO-prone providers) to resolve
   the Okta redirect issue. The `OAuthWebView.swift` already exists and handles
   multi-redirect chains correctly.

2. **Jottacloud Token Exchange:** The `JottacloudTokenStep` captures the personal
   login token, but the actual token exchange (base64 decode -> OAuth endpoint
   discovery -> token exchange) needs to be implemented in a completion handler.
   This requires understanding the exact rclone token exchange flow from the
   `backend/jottacloud/jottacloud.go` source.

3. **Jottacloud API Authentication:** Verify that the JFS API
   (`https://jfs.jottacloud.com/jfs/`) accepts Bearer token auth for device/mountpoint
   listing. May need to use a different auth method.

4. **Testing:** All provider flows need real-account testing. The Jottacloud XML
   parsing and Zoho multi-region API calls should be tested with actual accounts.

5. **OneDrive Migration:** The existing `OneDriveDriveSelectorView` continues to work
   via the legacy `isOneDrive` checks in `EditRemoteView`. A future cleanup could
   migrate all OneDrive flows to use `PostAuthConfigView` exclusively.

## API Reference

### Jottacloud JFS API (from rclone source)
- **Base URL:** `https://jfs.jottacloud.com/jfs/`
- **List devices:** `GET /{username}` — returns XML with `<devices><device>` elements
- **List mountpoints:** `GET /{username}/{device}` — returns XML with `<mountPoints><mountPoint>` elements
- **Auth:** Bearer token from OAuth
- **Structs:** `JottaDevice` (name, display_name, type, sid, size), `JottaMountPoint` (name, size, device)

### Zoho WorkDrive API (from rclone source)
- **Base URL:** `https://workdrive.zoho.{region}/api/v1` (regions: com, eu, in, com.au, jp, com.cn)
- **Get user info:** `GET /users/me` — returns ZUID
- **List teams:** `GET /users/{zuid}/teams` — returns TeamWorkspace array
- **List workspaces:** `GET /teams/{teamId}/workspaces` — returns TeamWorkspace array
- **Auth header:** `Zoho-oauthtoken {access_token}`
- **Accept header:** `application/vnd.api+json`

### Google Drive API
- **List shared drives:** `GET https://www.googleapis.com/drive/v3/drives?pageSize=100`
- **Auth:** Bearer token from OAuth
- **Pagination:** `nextPageToken` in response, `pageToken` param in request

# OAuth HTTPS Support Plan for Enter Space

## Executive Summary

This document outlines strategies for handling OAuth authentication in Enter Space, addressing iOS HTTP deprecation concerns and exploring alternative approaches using deep links and `ASWebAuthenticationSession`.

---

## Current State

### How rclone OAuth Currently Works

1. **Local HTTP Server**: rclone starts a local HTTP server on `http://localhost:53682/`
2. **Browser Redirect**: User is sent to provider (Google, Dropbox, etc.) OAuth page
3. **Callback**: Provider redirects back to `http://localhost:53682/auth?code=xxx&state=xxx`
4. **Token Exchange**: rclone exchanges code for tokens and saves to config

### Enter Space's Current Implementation

- Uses `GetAuthState()` to poll for the pending OAuth URL from rclone
- Opens the URL in a WebView or `ASWebAuthenticationSession`
- rclone's HTTP server receives the callback
- Tokens are stored in `rclone.conf`

---

## iOS HTTP Deprecation Concerns

### What's Actually Deprecated?

**Good News**: HTTP to `localhost`/`127.0.0.1` is **NOT deprecated** on iOS.

Per [Apple Developer Forums](https://developer.apple.com/forums/thread/671565):
- App Transport Security (ATS) applies only to **public host names**
- Local connections are exempt from ATS requirements
- The "HTTP deprecation" messaging refers to **public internet** connections, not localhost

### Known Limitations

1. **IP Address in Info.plist**: Using `127.0.0.1` in ATS exception domains doesn't work reliably - use `localhost` instead ([Apple Forums](https://developer.apple.com/forums/thread/66417))
2. **Universal Links**: `ASWebAuthenticationSession` doesn't auto-complete on `http(s)://` redirects - only custom URL schemes

---

## Available Approaches

### Option A: Continue Using rclone's HTTP Server (Current)

**Status**: Working, no changes needed

**Pros**:
- Already implemented and working
- Full rclone compatibility
- Token exchange handled by rclone

**Cons**:
- Relies on localhost HTTP (but this IS allowed)
- WebView or `SFSafariViewController` required to capture redirect

**Recommendation**: This approach remains valid. Localhost HTTP is not being deprecated.

---

### Option B: rclone HTTPS Auth Server

**Status**: Supported but complex

rclone supports HTTPS for its RC server via `--rc-cert` and `--rc-key` flags. However, for OAuth callbacks:

**Challenges**:
1. **Self-signed certificates**: Browsers show scary warnings
2. **Certificate trust**: iOS won't trust self-signed certs without manual installation
3. **OAuth providers**: Most require `localhost` or registered domains (not `https://localhost`)
4. **No real benefit**: Localhost is already secure (loopback never leaves device)

**Recommendation**: Not worth the complexity. HTTPS for localhost provides no security benefit.

---

### Option C: Deep Link / Custom URL Scheme Approach (Best Alternative)

**Status**: Requires rclone modifications but offers best UX

This approach uses `ASWebAuthenticationSession` with a custom URL scheme callback, completely bypassing the HTTP server for the OAuth callback.

#### How It Would Work

```
1. Swift: Call rclone Go function to get OAuth URL with custom redirect_uri
2. rclone Go: Generate OAuth URL with redirect_uri = "enterspace://oauth/callback"
3. Swift: Open URL in ASWebAuthenticationSession
4. User: Authenticates with provider
5. Provider: Redirects to enterspace://oauth/callback?code=xxx&state=xxx
6. iOS: Opens Enter Space via deep link
7. Swift: Extracts code from URL, passes to rclone Go
8. rclone Go: Exchanges code for token, saves to config
```

#### Required rclone Modifications

**New Go Functions Needed**:

```go
// GetOAuthURL returns the OAuth authorization URL with a custom redirect_uri
// provider: e.g., "drive", "dropbox", "onedrive"
// customRedirectURI: e.g., "enterspace://oauth/callback"
// Returns: The full OAuth URL to open in browser
func GetOAuthURL(provider string, customRedirectURI string) (string, error)

// CompleteOAuthWithCode exchanges the authorization code for tokens
// provider: e.g., "drive", "dropbox", "onedrive"
// code: The authorization code from the OAuth callback
// state: The state parameter for CSRF validation
// customRedirectURI: Must match the one used in GetOAuthURL
// remoteName: Name for the new remote in rclone.conf
// Returns: error if token exchange fails
func CompleteOAuthWithCode(provider string, code string, state string, customRedirectURI string, remoteName string) error
```

#### Swift Implementation

```swift
// 1. Register URL scheme in Info.plist
// URL Types: enterspace
// URL Schemes: enterspace

// 2. Start OAuth flow
func startOAuth(for provider: String, remoteName: String) {
    let redirectURI = "enterspace://oauth/callback"

    guard let authURL = Rclone.getOAuthURL(provider, redirectURI) else {
        return
    }

    let session = ASWebAuthenticationSession(
        url: URL(string: authURL)!,
        callbackURLScheme: "enterspace"
    ) { callbackURL, error in
        guard let callbackURL = callbackURL else { return }

        // Extract code and state from URL
        let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)
        let code = components?.queryItems?.first(where: { $0.name == "code" })?.value
        let state = components?.queryItems?.first(where: { $0.name == "state" })?.value

        // Complete OAuth in rclone
        if let code = code, let state = state {
            Rclone.completeOAuthWithCode(provider, code, state, redirectURI, remoteName)
        }
    }

    session.presentationContextProvider = self
    session.prefersEphemeralWebBrowserSession = true
    session.start()
}
```

#### Benefits

- No HTTP server needed for callback
- Native iOS authentication UI
- Works with Face ID / Touch ID autofill
- Cleaner user experience
- No port conflicts

#### Challenges

1. **Custom Client IDs**: Some providers (Google, Microsoft) require registering custom OAuth apps with the deep link redirect URI
2. **rclone core changes**: Requires modifying `lib/oauthutil` to support external code exchange
3. **Per-provider differences**: Each OAuth provider has different requirements

---

### Option D: Universal Links (Most Secure)

**Status**: Maximum effort, maximum security

Universal Links use HTTPS URLs that iOS verifies against your domain's `apple-app-site-association` file.

#### Requirements

1. Own a domain (e.g., `auth.enterspace.app`)
2. Host `apple-app-site-association` file
3. Register redirect URI with OAuth providers
4. Handle incoming Universal Links in app

**Pros**:
- Most secure (no URL scheme hijacking risk)
- Professional appearance
- Can show web fallback if app not installed

**Cons**:
- Requires server infrastructure
- Domain registration and maintenance
- More complex setup with OAuth providers

**Recommendation**: Consider for v2.0 if deep links prove insufficient.

---

## Provider-Specific Considerations

### Google Drive
- Supports custom URL schemes for mobile apps
- Requires creating OAuth credentials in Google Cloud Console
- Can use `com.googleusercontent.apps.{CLIENT_ID}:/oauthredirect`

### Dropbox
- Supports custom URL schemes
- Format: `db-{APP_KEY}://1/connect`

### OneDrive / Microsoft
- Supports custom URL schemes for mobile
- Requires Azure AD app registration
- Format: `msauth.{bundle_id}://auth`

### Box
- Supports custom URL schemes
- Requires Box Developer Console setup

### Backblaze B2
- Uses key-based auth, no OAuth needed

---

## Recommended Implementation Plan

### Phase 1: Validate Current Approach (Now)
- [x] Confirm localhost HTTP works on iOS 17/18
- [ ] Test with various providers
- [ ] Document any edge cases

### Phase 2: Add Deep Link Support (Future)
1. Register `enterspace://` URL scheme in Info.plist
2. Add new rclone Go functions:
   - `GetOAuthURL(provider, customRedirectURI) -> string`
   - `CompleteOAuthWithCode(provider, code, state, redirectURI, remoteName) -> error`
3. Implement `ASWebAuthenticationSession` flow in Swift
4. Test with major providers (Google, Dropbox, OneDrive)

### Phase 3: Provider-Specific OAuth Apps (Optional)
- Register custom OAuth apps with major providers
- Use Enter Space's own client IDs
- Benefits: Custom branding, higher rate limits, no "unverified app" warnings

---

## Technical References

### rclone OAuth Code Locations

- Main OAuth utility: `lib/oauthutil/oauthutil.go`
- Provider configs: `backend/{provider}/{provider}.go`
- Token storage: `fs/config/config.go`

### Key rclone Functions to Study

```go
// lib/oauthutil/oauthutil.go
func ConfigOAuth(ctx context.Context, name string, ...) error
func GetToken(name string) (*oauth2.Token, error)
func PutToken(name string, token *oauth2.Token, newSection bool) error
```

### iOS Documentation

- [ASWebAuthenticationSession](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession)
- [Universal Links](https://developer.apple.com/documentation/xcode/allowing-apps-and-websites-to-link-to-your-content)
- [Custom URL Schemes](https://developer.apple.com/documentation/xcode/defining-a-custom-url-scheme-for-your-app)

---

## Summary

| Approach | Complexity | Security | UX | Recommendation |
|----------|------------|----------|-----|----------------|
| A. HTTP localhost | Low | Good* | Good | **Keep current** |
| B. HTTPS localhost | Medium | Same* | Same | Not recommended |
| C. Deep Links | Medium | Good | **Best** | **Implement next** |
| D. Universal Links | High | **Best** | Best | Future consideration |

*Localhost is inherently secure as traffic never leaves the device.

**Bottom Line**: The current HTTP localhost approach is fine and not being deprecated. For improved UX, implement Option C (Deep Links with `ASWebAuthenticationSession`) as a future enhancement.

---

## Appendix: Code Snippets

### Checking if rclone supports custom redirect URIs

Look in `lib/oauthutil/oauthutil.go` for:
```go
RedirectURL: config.RedirectURL  // This is where we'd inject custom URI
```

### Example ASWebAuthenticationSession

```swift
import AuthenticationServices

class OAuthHandler: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        return UIApplication.shared.windows.first { $0.isKeyWindow }!
    }

    func authenticate(url: URL, scheme: String, completion: @escaping (URL?, Error?) -> Void) {
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme, completionHandler: completion)
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = true
        session.start()
    }
}
```

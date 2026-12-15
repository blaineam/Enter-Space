# AppStore/

`privacy-policy-text.<locale>.txt` — the tvOS listing's Privacy Policy TEXT
(App Store Connect `appInfoLocalizations.privacyPolicyText`; required for
Apple TV apps in every locale). en-US is the source; the others were
translated with the loc glossary rules (app/provider/Apple nouns untranslated).
Applied to ASC via the API on 2026-08-08 for the 6.3.0 appInfo. If a locale's
text changes, edit here first, then PATCH each appInfoLocalization — rocket's
`meta` does not push this field.

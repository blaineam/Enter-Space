# Phase 4 — Localization

**Can start any time. Cheapest before three UIs exist.**

---

## The actual current state

Worth stating plainly, because it's easy to assume otherwise:

**Enter Space's UI is not localized.**

- `EnterSpaceShared/Localizable.xcstrings` holds **2,001 keys** and the only
  `localizations` entry anywhere in the file is `en`, on 88 keys.
- The Xcode project declares 9 `knownRegions`: `zh-Hans`, `ja`, `de`, `fr`,
  `es`, `ko`, `pt-BR`, `it`, `en`.
- App Store **metadata** is written in all 9 (`appstore-metadata.*.md`).
- Only **23 files** call `String(localized:)`.

So the scaffolding and the store listings exist; the translations don't. Most UI
strings are still literals in Swift.

Two consequences:

1. "Localization parity" for Windows and Android is currently **free** — there
   is nothing to match.
2. If real localization is wanted, **now** is the moment. Building the pipeline
   once, cross-platform, costs a fraction of retrofitting three UIs later.

---

## `L10N-01` — Source of truth and generation

**Steps**

1. Pick the canonical format. Recommendation: keep
   `EnterSpaceShared/Localizable.xcstrings` as the source of truth — it's
   already populated with 2,001 keys, Xcode edits it natively, and it supports
   plurals and device variants.
2. Write `Scripts/gen-localizations.mjs` to emit, from the catalog:
   - Apple: the catalog itself, unchanged
   - Android: `android/app/src/main/res/values-<lang>/strings.xml`
   - Windows: `windows/locales/<lang>.json` (Tauri) or `.resw`
3. Handle the format mismatches explicitly — they are where this breaks:
   - **Plurals.** xcstrings variations → Android `<plurals>` → ICU MessageFormat
     for Tauri. Not a 1:1 mapping; encode the rules in the generator.
   - **Placeholders.** `%@` and `%lld` → `%s`/`%d` → `{0}`. Positional
     arguments must survive reordering, which translators will do.
   - **Escaping.** Android XML needs `\'` and `&amp;`; JSON needs its own.
   - **Key naming.** xcstrings keys are English source strings. Android
     resource names must be valid identifiers — derive a stable slug and record
     the mapping so it doesn't drift.
4. Run the generator in CI and **fail if output differs from what's committed**.
   Generated files must never be hand-edited.

**Done when**

```bash
node Scripts/gen-localizations.mjs && git diff --exit-code
```

- All three platforms build against generated files.
- CI fails on a hand-edit to any generated file.

---

## `L10N-02` — Extract hardcoded strings

**Steps**

1. Audit for user-facing string literals in SwiftUI views. With only 23 files
   using `String(localized:)` across a 140k-line app, the majority are literals.
2. Extract to the catalog with context comments. Translators need to know
   whether "Open" is a verb on a button or a noun in a menu — without that, they
   guess, and they guess wrong.
3. Prioritize by surface area: onboarding, remote setup, errors, settings,
   destructive-action confirmations. Deep configuration screens can wait.
4. Add a lint that flags new literal strings in view bodies, so the backlog
   doesn't regrow while you're working it.

**Done when**

- Catalog covers every string on the prioritized surfaces.
- Lint is wired into CI.
- A pseudo-locale run (`en-XA` or a doubled-length pseudolocale) shows no
  untranslated literals on those surfaces and no clipped layouts.

---

## `L10N-03` — Translate and wire

**Steps**

1. Translate into the 9 declared regions.
2. Wire runtime locale selection on each platform:
   - Apple: automatic
   - Android: `values-<lang>` plus per-app language preferences (`AppCompat`
     locale APIs)
   - Windows: Tauri locale detection with a manual override in settings
3. RTL: none of the 9 target languages is RTL, so RTL layout is **out of scope**
   — but don't hardcode leading/trailing as left/right, so adding Arabic or
   Hebrew later is a translation job rather than a layout rewrite.
4. Verify layouts under the longest translations. German and Portuguese expand
   significantly over English; buttons and labels clip.
5. Localize dates, numbers, and file sizes through platform formatters, never by
   string concatenation.

**Done when**

- Each of the 9 locales renders correctly on all three platforms.
- Screenshots in each locale for at least the primary surfaces.
- No clipping or truncation in German or Portuguese.

---

## Scope note

If localization isn't actually wanted, **say so and close this phase** rather
than leaving it perpetually unchecked. The app has shipped English-only to this
point, and the 9-language store metadata already covers discoverability.

`L10N-01` alone still has value even in that case: it makes the string catalog
the single source of truth for all three platforms, so if translation ever
happens it's a data task rather than an engineering project.

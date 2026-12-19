# Microsoft Store: how Enter Space ships there

Decision (owner, 2026-12-13): the Windows app ships through the Microsoft Store, and paid
features are sold with our own licensing service (Stripe, `licensed.wemiller.com`) **instead of
Microsoft Store billing**, so the Store submission API can keep publishing updates. Nothing here
has been submitted; submitting and going live wait for the owner's go.

## What Microsoft's policy says (Microsoft Store Policies v7.20, published 2026-09-15, effective
2026-10-22: <https://learn.microsoft.com/en-us/windows/apps/publish/store-policies>)

- **10.8.1** Only games and Xbox console products must use the Store's purchase APIs. A non-game
  PC product "may either use a secure third-party purchase API or the Microsoft Store in-product
  purchase API" for digital items or services used in the product. Enter Space is not a game.
- **10.8.6** Subscriptions to digital goods in non-game PC products may use a secure third-party
  API or Microsoft's recurring billing. Value may be added to a subscription, not removed from
  earlier buyers; a discontinued subscription keeps working until it expires.
- **10.8.2 (third-party API conditions)** The product must identify the commerce transaction
  provider (we say "Stripe" next to the buttons), authenticate the user and get confirmation at the
  time of the transaction (Stripe Checkout, where the buyer confirms and pays; nothing is charged
  from the app), meet current PCI DSS (Stripe hosts the card form; the app never sees card data),
  and do registration or payment *at install* in the in-app experience (we do not require either;
  after install the buyer may be sent to a browser). **The use of a third-party purchase API must be
  noted in Partner Center during submission** (the owner's step 4 below).
- **10.8.4** The product and the metadata must state the types of in-product purchases and the
  range of prices, be clear that the user is starting a purchase, and state the scope and terms of
  any trial. The listing text carries a price line (`--prices`) and the 7-day trial is shown on the
  buttons and in the app before checkout.
- **10.8.7** Pricing must comply with law (FTC Guides Against Deceptive Pricing).
- **10.8.3** A product that needs financial account information must be submitted from a company
  account; ours collects none (Stripe does), so an individual account is fine.
- **10.5.1** A privacy policy is required when personal information is accessed, collected or
  sent; Win32/desktop products always need one. URL: <https://wemiller.com/privacy/>.
- **10.1.1** Metadata must accurately describe features and limits; **10.1.3** no pricing terms in
  search terms (ours are plain topic words).
- Age rating is **section 11.11** (IARC questionnaire in Partner Center). This and the sections not
  in the part of the page I could read verbatim are marked "from a summary": the page was 54k
  characters and the tail came as a summary. **I found no Partner Center help page for the checkbox;
  10.8.2 is the rule it implements.** Re-read the live page when submitting.

Not found in the policy text: any rule against linking out to an external purchase page for a
non-game product, or any tax rule. Stripe Managed Payments is the merchant of record and handles
tax; confirm with the owner that this satisfies his accounting.

## Names that stay "EnterSpaceLight"

The product is called Enter Space everywhere a person reads it (Store title, `DisplayName`, tile, startup
task, installer, shortcuts). The technical identifiers keep the old spelling because changing them after
the fact would orphan installs: the MSIX identity name `BlaineMiller.EnterSpaceLight`, its publisher and
family name, `EnterSpaceLight.exe`, the application id, the AppUserModelID, the Run key value, the
`%APPDATA%`/`%LOCALAPPDATA%` folders and the keychain service.

## What the owner clicks in Partner Center (the lead can drive it in the built-in browser once he
is signed in; every step needs his sign-in and his go)

1. **Reserve the name.** Apps and games → New product → MSIX or PWA app → name **Enter Space**
   → Reserve. (The name is held for 3 months.) If it is taken, pick "Enter Space for Windows"
   and change the title in `listings.json`.
2. **Copy the identity.** Product management → Product identity: three values. Put them in the
   GitHub repo variables (Settings → Secrets and variables → Actions → Variables) of
   `blaineam/enter-space-light`:
   - `ESL_MSIX_NAME` = Package/Identity/Name (like `12345Name.EnterSpaceLight`)
   - `ESL_MSIX_PUBLISHER` = Package/Identity/Publisher (`CN=...`)
   - `ESL_MSIX_PUBLISHER_DISPLAY` = Package/Properties/PublisherDisplayName
   Then run the *Windows Store* workflow; the bundle is built with that identity.
3. **Pricing and availability:** Free. Markets: as wanted. No Store add-ons (we do not use
   Microsoft billing).
4. **Properties → Third-party commerce.** Declare that the product uses a secure third-party
   purchase API (policy 10.8.2). The checkbox's exact label is unverified: I could not read it.
   Category: Utilities & tools (or Productivity). Privacy policy URL: `https://wemiller.com/privacy/`.
5. **Age rating (IARC questionnaire):** utility app; no violence, sexual content, profanity,
   gambling, drugs or user-generated content shared with others; no location sharing; no chat;
   in-app purchases: yes (optional, via third-party); web access: yes (connects to the user's own
   storage). Expected result: 3+/Everyone.
6. **Listings:** Store listings → Export listings; then
   `node packaging/windows/store/make-import-csv.mjs <export.csv> --prices "<monthly>|<yearly>|<lifetime>" --version <X.Y.Z>`
   and Import listings with the generated CSV (the `ms-store-submit` skill has the upload quirks).
   Screenshots (three, 1366x768 or larger): see "Still open".
7. **Packages:** upload the `.msixbundle` from the Windows Store workflow.
8. **Submit for certification** is the owner's click.

## Review notes for the certification team (paste into "Notes for certification")

Enter Space is a free utility. Optional extra features are sold through our own licensing
service with Stripe Checkout (policy 10.8.1 and 10.8.2: non-game app, secure third-party purchase
API; the use is declared in this submission). The app opens the checkout in the user's browser
after the user presses a clearly labelled button; nothing is charged in the app, no card data is
handled by the app, nothing is required at install. Free features (cloud drives, syncs, backups)
need no purchase. No test account is needed for the free features.

## Prices for the listing

`--prices` takes one sentence such as "monthly, yearly or one-time" plus the real amounts from the
Licensing repo's `docs/PRICING.md` (private). They are deliberately not in this repo.

## Still open

- **Screenshots** at Store sizes, captured in a silent guest (not on the owner's Mac): a staged
  File Explorer with a drive, the syncs/backups view and the Packs card. Not made yet.
- **The app shows no price range**, only the trial and "Stripe" wording; the listing carries the
  range. For 10.8.4 inside the app too, the Licensing service's plans list would need to return
  display prices; asked of the Licensing session.
- App text outside the optional-support note is English only for now.
- The unsigned installer is not used for the Store route; the Store signs the package.

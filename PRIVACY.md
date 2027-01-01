# Privacy policy

This program will not transfer any information to other networked systems unless specifically requested by the user or the person installing or operating it.

- No accounts, no analytics, no telemetry, no crash reporting and no automatic update checks.
- Enter Space connects to the storage you configure (your cloud accounts and servers) to mount, sync, back up and restore. When you sign in to a provider through your browser, rclone's sign-in flow talks to that provider. What those services do with your data is covered by their own privacy policies.
- If you buy a plan on Windows, Linux or Android, you pay on Stripe's own page. Stripe is the seller and handles the payment, the tax and the receipt. The app then gets its licence from a small licence service run by the developer, hosted at Cloudflare. It sends the plan or your code, a random number made for this copy of the app, and your device's name, so that you can tell your devices apart. The service keeps those together with a random account number, what you bought and when, and Stripe's own numbers for the purchase. It does not keep your name, email address or card.
- With a licence, the app contacts that service every few hours to keep the licence up to date. Without one, it contacts it when you open the plans screen, to show prices, and for up to seven days after you opened a payment page, to collect your plan once it is paid. The edition on Google Play never contacts it.
- Purchase records are kept until you ask for them to be deleted: write to policies@wemiller.com. More in [Buying outside the app stores](https://wemiller.com/privacy/#buying).
- Settings, logs, caches and `rclone.conf` stay on your computer. A saved configuration password is kept in Windows Credential Manager or your Linux keyring.
- On Android, the app asks for network access, to run in the background and start with the phone, and to post notifications. "All files access" is optional and used only for backing up or syncing files on the phone and its USB drives. Connected drives are offered to other apps through Android's file picker: an app gets only what you pick there. A saved configuration password is encrypted with a key in the Android Keystore. App data is excluded from Android's cloud backup.
- Backups write a record of each run (file names, sizes, dates and checksums) into the backup destination you chose.

Questions: [open an issue](https://github.com/blaineam/enter-space/issues), without personal data.

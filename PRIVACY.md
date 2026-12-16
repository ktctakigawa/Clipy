# Privacy Policy

Last updated: December 15, 2026

Clipy is a clipboard extension app for macOS. Clipboard data can contain
sensitive information, so Clipy will never transmit clipboard contents or
snippet contents to external services without the user's consent.

This policy clarifies whether Clipy collects personally identifying information,
whether Clipy collects copied contents, and what network communication Clipy
performs.

## Optional Clipy Context helper

The sections below describe the Clipy clipboard manager. This fork also
includes a separate, optional macOS app called Clipy Context. Building or
running Clipy does not start the helper.

Clipy Context uses Accessibility permission to read the focused text field
when you press Command-Shift-R and to replace the text if you confirm.
The rewrite service uses selected text instead. The menu lets you choose
Codex (the default), Apple on-device processing, Claude, or Gemini.
You can change the provider and model in the rewrite dialogs. Codex and Claude
also offer reasoning effort when supported by the model. These dialog choices
apply only to the current rewrite session. The model refresh button rereads the
local Codex model cache. For Claude and Gemini it requests model metadata from
the selected provider without sending the source text or glossary.
For Codex or Claude, confirming submission sends the text and eligible
glossary names and definitions through your signed-in account for that
provider. Gemini sends the same data to Google using a dedicated key from
the helper's environment. Only the selected provider is used. Apple ranks
the eligible entries locally and processes the text with at most one
definition on your Mac.

Eligible snippets are enabled entries in any enabled folder
whose single-line text starts with their title followed by a full-width colon
(`：`). An optional `★` on the title is ignored. This can include snippets
unrelated to the rewrite request. If the glossary
exceeds the limit, only selected relevant entries are sent. Before submitting,
review the source text and use the glossary preview to see the exact names and
definitions included in that request. Cancel before sending if any of that
information should stay on your Mac. Canceling after submission does not undo
it. If you edit the source and regenerate, Clipy recalculates the glossary
selection and asks for confirmation with the edited source and chosen provider
before generating again.

When the rewrite offers a choice between investigating and fixing an issue,
selecting a scope or removing its added text updates the draft on your Mac.
With a supported Codex model, you can choose to refine the current draft.
The confirmation shows the source text, current draft (including manual edits
and accepted additions), and the eligible glossary names and definitions.
Confirming sends these to Codex in a new isolated, temporary conversation
using the same model with high reasoning effort. Cache reuse can vary.

The interactive snippet test also asks before sending. The noninteractive
`--rewrite` command processes each supplied input immediately without a
confirmation dialog. It defaults to Codex regardless of the menu selection.
Use `--provider apple` to keep that command on device. The separate
on-device term suggestion service also runs locally.

The helper's menu can show why a rewrite did or did not include a
supplement. It keeps only the latest shortcut or rewrite service attempt
in memory, including the selected provider, time, outcome, and predefined
reason codes. When available, it also includes the built-in model name,
reasoning effort, elapsed generation time, and Codex token counts (input,
cached input, output, and reasoning). It excludes custom model names,
source text, model responses, glossary entries, credentials, and raw error
messages. The helper neither writes
the record to disk nor sends it anywhere. Quitting clears it.

## Summary

- Clipy does not ask users to provide names, email addresses, account
  information, or other directly identifying personal information.
- Clipy does not transmit clipboard text, clipboard images, snippets, or other
  copied contents to Clipy servers, Firebase, or any other third-party service.
- Clipy's intended network communication is limited to update checks via
  `clipy-app.com` and diagnostics/usage measurement via Firebase.
- Firebase Analytics / Firebase Crashlytics are enabled by default and can be
  disabled in Clipy's Preferences.

## Data Stored Locally

Clipy stores clipboard history, snippets, preferences, and related app data
locally on your Mac.

Clipboard contents and snippets are not sent to external services by Clipy.
However, clipboard managers can store sensitive information locally. We
recommend excluding password managers and other sensitive apps from Clipy's
history recording when possible.

Clipy encrypts its clipboard history, saved tabs and their contents, and
private snippets using AES-256-GCM. The encryption key stays in this Mac's
login Keychain with synchronization disabled. Clipy migrates its active
SQLite history on the first launch after updating and removes the legacy
history index from that database. If the key is unavailable or protected
data fails verification, Clipy locks the protected store and keeps its data.
Losing the key prevents recovery of encrypted data. Regular snippets still
use the user-selected snippets file.

Pasting makes the content available through the macOS pasteboard. Saved
items and private snippets pasted by Clipy are excluded from its history
capture. Older Realm archives, legacy clipboard files and existing backups
remain outside the scope of this encryption.

## Screenshot Shortcuts

Pressing Command–Shift–6 or Command–Shift–7 starts an interactive macOS screen
capture. macOS may request screen recording permission. Clipy saves the capture
to the Desktop and copies either its absolute path or its image to the macOS
pasteboard. Clipy processes these captures on your Mac.

## Network Communication

Clipy's intended network communication is limited to the following services:

- `clipy-app.com`: used by Sparkle to check for app updates.
- Firebase: used for analytics and crash reporting.

Clipy does not intentionally use other network services.

## Firebase Analytics

Clipy uses Firebase Analytics to understand basic app usage, such as the number
of users, app launches, app version, macOS version, language, and general feature
usage.

Firebase Analytics is enabled by default. You can disable analytics in Clipy's
Preferences.

Clipy does not use Firebase Analytics to collect user-created or copied content,
including clipboard contents, snippet contents, file contents, copied secrets,
or personal information entered by the user.

## Firebase Crashlytics

Clipy uses Firebase Crashlytics to collect crash reports and error diagnostics.
Crash reports help us understand and fix stability problems.

Crash reports may include information such as:

- App version
- macOS version
- Device model or architecture
- Stack traces
- Crash timestamps
- Firebase installation identifiers
- Diagnostic logs added by Clipy

Clipy does not intentionally include clipboard contents or snippet contents in
Crashlytics logs, custom keys, or error reports.

You can disable crash reporting in Clipy's Preferences.

## Update Checks

Clipy uses Sparkle to check for updates from `clipy-app.com`. Update checks may
send standard request information such as the app version, macOS version, and IP
address to the update server.

## Third-Party Processing

Firebase is provided by Google. Data sent to Firebase is processed according to
Google's Firebase terms and privacy documentation.

Sparkle is used for update checks. The update feed is hosted by Clipy on
`clipy-app.com`.

## User Controls

You can enable or disable analytics and crash reporting from Clipy's Preferences.

When disabled, Clipy will stop intentionally sending analytics and crash
diagnostic data from future app usage. Some previously sent data may remain in
Firebase according to Firebase's retention policies.

## Changes

This privacy policy may be updated when Clipy's behavior or third-party services
change.

## Contact

For privacy or security questions, please open an issue on GitHub.

GitHub: https://github.com/Clipy/Clipy

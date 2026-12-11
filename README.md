# Delta Save Sync

**Delta Emulator native Dropbox sync for DraStic and melonDS.**

- Latest built releases: https://gitlab.com/octospacc/DeltaSaveSync/-/releases/permalink/latest/

<table><tr>
<td><a href="https://gitlab.com/octospacc/DeltaSaveSync"><b>GitLab.com</b></a></td>
<td><a href="https://github.com/octospacc/DeltaSaveSync">GitHub</a></td>
</tr></table>

A cross-platform Flutter utility for syncing Nintendo DS ROMs and battery saves
between **DraStic** or **melonDS** folders and **Delta Emulator's native Dropbox
sync records**.

The app reads and writes Delta's own `/Delta Emulator` Dropbox layout (Harmony
JSON records + Harmony file-property metadata), so games and saves synced here
appear in Delta's library and vice versa — no intermediate exchange directory.

- **Package identifier:** `org.eu.octt.deltasavesync`
- **Display name:** Delta Save Sync

<p align="center">
  <img src="screenshots/main_light.jpg" width="270">
  <img src="screenshots/import_light.jpg" width="270">
</p>

## Features

- **Native Delta Dropbox format.** Creates and updates Harmony records under
  `/Delta Emulator` using Delta's own record types (`Game`, `GameSave`,
  `GameCollection`), attachments (`game`, `gameSave`), and Harmony properties.
- **OAuth 2 with PKCE and refresh tokens.** Sign in once; the app silently
  refreshes its access token in the background. No static access token to paste
  or rotate.
- **Two-way, upload-only, and download-only sync** against a single Delta
  library.
- **Import games from Dropbox.** Browse Delta DS games with ROM attachments and
  download the ROM plus any linked battery save — including games not yet on
  this device. Games already present locally are marked.
- **Export games to Dropbox.** Browse local `.nds` ROMs and push selected ones
  to Delta as new `Game` records with their ROM and battery-save attachments.
  Games already present in Dropbox are marked.
- **ROM identity is Delta's SHA-1.** Local `.nds` files are matched to Delta
  games by SHA-1, not by filename, so renames don't break the link.
- **Saves are matched by filename stem** to the local ROM, then linked to the
  corresponding Delta `GameSave` record.
- **Delta-style download naming.** Newly downloaded ROMs and saves are written
  as `<name>.<sha1>.nds` / `<name>.<sha1>.dsv` so they are instantly
  identifiable both in Drastic's listing and to the sync engine.
- **Battery-save normalisation.** DraStic `.dsv` files are trimmed to the
  underlying power-of-two DS save and stripped of any trailing DeSmuME footer
  before upload, so Delta receives a clean save. `.sav` files are passed
  through unchanged.
- **Conflict preservation.** When both sides changed since the last sync, both
  versions are preserved. Nothing is deleted.
- **Harmony template auto-provisioning.** If Delta's property template is
  missing fields, the app extends it (up to Dropbox's 32-field limit).
- **Android Storage Access Framework.** Uses SAF for any provider the picker
  exposes; falls back to plain file I/O on desktop. Folder access is verified
  **before** any network operation begins.
- **Cancellable operations.** A **Cancel** button is available during Sync,
  Import, and Export. Any transfers that completed before cancellation are
  kept, and the next run resumes from where it stopped.
- **Full interaction lockout during operations.** All buttons and dropdowns
  are disabled while an operation is running, preventing the user from queuing
  contradictory actions.
- **System light/dark mode.** Follows the device theme setting.
- **Secure credential storage.** The refresh token is stored in the platform
  keychain/keystore via `flutter_secure_storage`. Folder selections and sync
  baselines are stored in the app's private `SharedPreferences`.

## Delta compatibility

The app targets Delta Emulator for iOS and mirrors its own Dropbox layout so
records are fully interoperable.

| Delta concept                 | How this app handles it                                                   |
| ----------------------------- | ------------------------------------------------------------------------- |
| `/Delta Emulator` folder      | Created if missing; all records and attachments live here.                |
| `Game` Harmony record         | Created for new local DS ROMs; updated when a ROM or metadata changes.    |
| `GameCollection` (DS)         | Created once if missing, using Delta's real identifier                    |
|                               | `com.rileytestut.delta.game.ds`, so Delta shows one DS library.           |
| `GameSave` Harmony record     | Created per game (linked by `game` relationship); reused if present.      |
| ROM attachment (`game`)       | Uploaded as `Game-<sha1>-game` (Delta's flat naming).                     |
| Battery save (`gameSave`)     | Uploaded as `GameSave-<gameid>-gameSave`.                                 |
| Attachment properties         | `harmony_relationshipIdentifier = game` for ROMs, `gameSave` for saves;   |
|                               | `harmony_sha1Hash = <sha1 of the payload>`.                               |
| Record properties             | Full `harmony_*` set plus `gameID` / `gameName`, written on every upload. |
| `GameSave.record.sha1`        | SHA-1 of the save file. Delta 1.5+ uses this to detect redundant uploads. |
| `GameSave.record.modifiedDate`| Taken from the save file's modification time, not the sync wall clock.    |
| Harmony template              | Auto-created (or extended) with all required fields on first sync.        |

Games are matched to local ROMs by **SHA-1**, falling back to Delta's filename
only for legacy records that predate SHA-1 identifiers. Saves are matched by
**filename stem** to the local ROM (e.g. `Pokemon.sav` ↔ `Pokemon.nds`).

Save states, deletions, and games without a matching ROM are **not** synced.

### Save-format normalisation

Battery-save files are normalised on read but written back unchanged on disk:

- **`.dsv` (DraStic)** — if the file ends with a DeSmuME footer
  (`|-DESMUME SAVE-|`), the footer is stripped before hashing and uploading.
  Otherwise, any trailing padding is trimmed down to the nearest power of two
  (512 B, 8 KB, 64 KB, 512 KB), which is the size DS cartridges actually
  produce. A cleaned `.dsv` is still valid for DraStic.
- **`.sav` (melonDS, Delta)** — passed through unchanged.

This is what allows a DraStic save to arrive at Delta with the same SHA-1 Delta
would compute for the same game state, and what allows Delta's clean save to
arrive at DraStic and load without renaming.

Because bytes are still not *rewritten* into the other emulator's format, the
gameplay payload must already be mutually compatible. For DS battery saves this
is the case for the vast majority of titles; a small number of games keep
emulator-specific bookkeeping (RTC bytes, save counters) that will differ, but
that difference is in fields both emulators ignore on load.

### Delta's `GameSave` conflict policy

Delta’s `GameSave.resolveConflict` short-circuits any record that already
carries a `sha1` field to `.conflict`; it never merges or picks a winner by
date. Two Delta instances usually avoid this by *adopting* each other's records
wholesale. An external writer cannot adopt — it can only regenerate — so if
both Drastic and Delta produce saves for the same game, Delta will ask once
per regeneration. That is by design and is not something an external client
can change.

The app therefore never regenerates a `GameSave` it did not author unless the
underlying save content actually changed. When it does upload, it uses the
file's modification time for `modifiedDate` and preserves all other record
fields so Delta can at least see a legitimate successor.

## How sync works

For each file (ROM or save) associated with a Delta game, the app compares the
local and remote SHA-1 values.

- **Upload to Dropbox** — local file is always sent. If a remote copy exists
  with different content, it is preserved before overwriting.
- **Download from Dropbox** — remote file is always fetched. If a local copy
  exists with different content, it is preserved before overwriting.
- **Two-way** — compares both sides against the last-known baseline stored per
  path:
  - only local changed → upload, update baseline
  - only remote changed → download, update baseline
  - both changed → preserve both, **do not update baseline** (the conflict
    is re-reported on the next sync until you resolve it)
  - identical on both sides → skip, refresh baseline

Baselines are keyed by Delta record type, record identifier, and attachment
identifier, so a renamed local file does not desynchronise state.

If a conflict copy cannot be preserved on one side, the app does **not**
overwrite the original and moves on to the next file, so the sync never aborts
because of one conflict.

### Import and export are explicit

Plain **Sync now** only touches games that exist on *both* sides. New local
ROMs are not uploaded automatically, and Dropbox-only games are not downloaded
automatically. To add a game on either side, use the matching action:

- **Import games from Dropbox** — lists Delta DS games with a valid ROM
  attachment, marks those already present locally with a green check, and
  downloads the selected ones.
- **Export games to Dropbox** — lists local `.nds` ROMs, marks those already
  in Dropbox with a cloud icon, and creates Delta `Game` / `GameSave` records
  and attachments for the selected ones.

Both dialogs let you pick an arbitrary subset; nothing outside your selection
is touched.

## Setup

### 1. Create a Dropbox app

1. Open the [Dropbox App Console](https://www.dropbox.com/developers/apps).
2. Choose **Create app**.
3. Select:
   - **Choose an API**: *Scoped access*
   - **Choose the type of access you need**: **Full Dropbox**
   - **Name your app**: e.g. `delta-save-sync-yourname`
4. Open the app's **Permissions** tab and enable:
   - `files.content.read`
   - `files.content.write`
   - `files.metadata.read`
   - `files.metadata.write`
5. Click **Submit** to apply permission changes.
6. Open the app's **Settings** tab, and under **OAuth 2 → Redirect URIs** add:

   ```
   savesync://callback
   ```

   (This is the scheme the app registers with the operating system. If you
   rebuild under a different scheme, update `lib/dropbox_auth.dart` and re-add
   the URI here.)
7. Note the **App key** shown at the top of the Settings tab.

### 2. Build the app with your App key

The App key is compiled into the binary via a Dart define, not stored on disk:

```sh
flutter run \
  --dart-define=DROPBOX_APP_KEY=your_app_key_here
```

or, for a release build:

```sh
flutter build apk --split-per-abi \
  --dart-define=DROPBOX_APP_KEY=your_app_key_here
```

If you omit `--dart-define`, the app builds with a placeholder key and Dropbox
sign-in will fail with an error message from Dropbox. That's intentional: it
forces a real key to be supplied at build time rather than being checked in.

### 3. Sign in

Tap **Sign in** on the main screen. The system browser opens the Dropbox
authorization page. Approve the app; the browser redirects to
`savesync://callback?code=...` and the app captures the code, exchanges it for
a refresh token, and stores that token in the platform keychain/keystore.

After this one-time step the app refreshes its own access token in the
background. You will not need to sign in again unless you tap **Sign out** or
clear the app's keychain data.

### 4. Choose folders

Pick the folder DraStic or melonDS uses for ROMs and for battery saves. On
Android, the system file picker grants persistent read/write access to the
chosen folder so downloads can be written directly into it.

If the grant is later revoked (for example because the app's data was cleared
or the provider re-issued its tree URI), the app detects it on the next action
and prompts you to re-select the folder, **before** attempting any network I/O.

### 5. Sync

Pick a direction and tap **Sync now**. The first sync creates the
`/Delta Emulator` folder, ensures the Harmony template exists, then begins
transferring files for games that exist on both sides.

To add games, use **Import games from Dropbox** or **Export games to Dropbox**.

## Using the app

### Choosing the emulator

The **Emulator** dropdown selects which folder preferences to use. It also
controls which save extensions are scanned and written:

- **DraStic**: `.dsv` (also reads existing `.sav` files)
- **melonDS**: `.sav`

Each platform keeps its own folder selections. The dropdown is disabled while
an operation is running.

### Sync directions

- **Two-way** — reconcile both sides using per-path baselines (recommended).
- **Upload to Dropbox** — always push local files; back up any existing remote
  version first.
- **Download from Dropbox** — always fetch remote files; back up any existing
  local version first.

### Cancelling

While a Sync, Import, or Export is running, a **Cancel** button is shown below
the action buttons. Clicking it:

1. Sets a cancellation flag that the sync engine checks at safe boundaries
   (between games, between files, between remote record fetches).
2. Any file transfer that has already started runs to completion (a partial
   file on one side would be worse than waiting for it).
3. Files that already transferred stay transferred; the next sync resumes from
   where it stopped.

The button changes to **Cancelling…** until the operation unwinds.

### Conflicts

When both sides changed since the last successful sync, the app preserves
both versions and does **not** pick a winner. The preserved copies land:

- On **local folders** under `_conflicts/` — except inside Drastic's custom
  SAF provider, which rejects subdirectory creation; there, conflict copies
  are written as flat siblings with a `-conflict-<hash>` suffix.
- On **Dropbox** under `/Delta Emulator/_conflicts/`.

The sync result screen shows a conflict count. Resolve by picking the correct
file manually, then sync again. Because the baseline is not advanced during a
conflict, the sync will keep reporting the conflict until you resolve it.

### Deletions

Never synced. Removing a file on one side does not delete it on the other.

## Android storage limitations

Android prevents one app from reading another app's private internal storage.
DraStic and melonDS may keep saves in a private directory; in that case, export
or copy the files into a shared folder first, then select that shared folder
here.

The SAF picker requests persistent read/write access. Some providers:

- grant read-only access,
- revoke access when app data is cleared,
- restrict `Android/data`,
- implement only a subset of `DocumentsContract` (DraStic's custom provider is
  the known offender — it accepts flat files but rejects subdirectory creation,
  which the app detects and works around).

If access is lost, re-select the folder. The app checks the grant at the start
of every action, so you will be told immediately rather than after a long
network step.

## Security and privacy

- **Credentials:** the Dropbox refresh token is stored in the platform's
  secure storage (`flutter_secure_storage`, which uses Keychain on iOS/macOS
  and EncryptedSharedPreferences on Android). The access token is held only
  in memory and short-lived.
- **Scope:** the app requests **Full Dropbox** access because Delta's sync
  records live under `/Delta Emulator` at the root. Delta itself uses the same
  scope. If Dropbox App Folder access becomes viable in the future (i.e. Delta
  moves its records under an app folder), the scope can be narrowed.
- **Clearing data:** clearing the app's data removes the refresh token, folder
  preferences, and sync baselines. It does not touch Dropbox contents.
- **Network:** no data is sent anywhere except `api.dropboxapi.com`,
  `content.dropboxapi.com`, and `www.dropbox.com` (authorization). No telemetry.

## Building and running

### Prerequisites

- Flutter SDK 3.22 or later (Dart 3.3+)
- For Android: Android SDK/NDK, a JDK, and `minSdkVersion 21`
- For iOS: Xcode 15+, an iOS 13+ device or simulator

### Install dependencies

```sh
flutter pub get
```

### Desktop (macOS / Linux / Windows)

```sh
flutter run -d macos \
  --dart-define=DROPBOX_APP_KEY=your_app_key_here
```

On desktop the app uses plain `dart:io` for folder access, so no special
permissions are needed. The OAuth callback still uses `savesync://callback`,
which macOS and Linux route through the app's `Info.plist` / `.desktop` URL
registration (already configured in the default Flutter template).

### Android

```sh
flutter build apk --split-per-abi \
  --dart-define=DROPBOX_APP_KEY=your_app_key_here
```

Install the APK matching the device ABI. On first launch, the file picker
grants SAF access to the chosen folder.

### Tests

```sh
flutter test
```

Covers PKCE generation and challenge, token parsing and refresh, record JSON
round-tripping and hashing, DSV normalisation, the sync engine's baseline and
conflict logic, path cleaning and conflict naming, cancellation, and Dropbox
client parsing/pagination.

### Running in debug mode with verbose Dropbox logs

The Dropbox client returns structured errors (e.g. `path/conflict/file`,
`path/not_found`) that are surfaced verbatim in the UI. If a sync fails, the
error dialog shows the Dropbox error summary.

## Project layout

```
lib/
├── main.dart           # Flutter UI: sign-in, folder pickers, sync controls
├── dropbox_auth.dart   # OAuth 2 PKCE flow, refresh-token management
├── pkce.dart           # PKCE verifier/challenge helpers
├── token_storage.dart  # Abstract + secure + in-memory token storage
├── dropbox_client.dart # Dropbox v2 API client (list, download, upload, templates)
├── models.dart         # Harmony record model, canonical JSON, SHA-1 hashing
├── store.dart          # Store interface + IoStore (desktop) + SafStore (Android)
├── sync_engine.dart    # Generic bidirectional sync (baselines, conflicts)
├── delta_sync.dart     # Delta-specific: record sync, game/ROM matching, import
├── dsv.dart            # Battery-save normalisation (footer strip, power-of-2)
└── cancellation.dart   # Cooperative CancellationToken for sync operations
```

High-level flow of a sync:

1. `_preflight()` verifies the Dropbox sign-in and SAF grants.
2. `DropboxClient.accessToken()` returns a valid token, refreshing if needed.
3. `DeltaSyncer.sync()` calls `DropboxClient.listWithProperties()` to fetch
   every Harmony record under `/Delta Emulator`, using a small concurrency
   pool (6 workers) for the per-record downloads.
4. Records are classified into games, game saves, and collections.
5. Local ROMs are hashed and matched to games by SHA-1.
6. For each game, ROM and save files are reconciled using `_syncFile()`,
   which consults `state` (the baseline map) exactly like the generic
   `SyncEngine` does. `CancellationToken.throwIfCancelled()` is checked at the
   top of each game and each file.
7. Uploads write attachment properties (`harmony_relationshipIdentifier`,
   `harmony_sha1Hash`) and update the `Game` / `GameSave` record in a
   consistent order.
8. `state` is serialised to `SharedPreferences` — including after a cancel,
   so progress is not lost.

## Verification checklist

A quick way to sanity-check an install:

1. Sign in to Dropbox and choose ROM / save folders.
2. **Export games to Dropbox** and pick one local ROM plus its save.
3. Open Delta on iOS, sync, and confirm the game appears in the DS library
   with its ROM and battery save.
4. Play and save in Delta.
5. **Import games from Dropbox** in the app and pick the game; confirm the
   save loads in Drastic.

If step 5 downloads a clean `.dsv` that Drastic refuses to open, that is a
save-format incompatibility for that specific title, not a sync bug — see
*Save-format normalisation* above.

## Known limitations

- **No byte-level emulator-format conversion.** DraStic and Delta both write
  DS battery saves, but the bookkeeping bytes around the actual gameplay data
  (RTC, save counters) can differ. The app normalises the *size* (power-of-two
  trim, DeSmuME footer strip) but does not rewrite the payload.
- **Delta's `GameSave` conflict policy is external.** Delta asks the user to
  resolve any `sha1`-bearing `GameSave` that diverges from its local copy.
  Two Delta instances avoid this by adopting each other's records; an external
  writer cannot, because it can only regenerate records with new hashes. The
  app mitigates this by only regenerating a `GameSave` when the save content
  actually changed and by preserving the file's modification time, but
  Drastic-initiated saves will still trigger one Delta conflict per play
  session unless the user resolves them manually.
- **Single Dropbox account per device.** Baselines are keyed per refresh-token
  identity and per folder pair, so switching accounts effectively resets state.
- **No conflict-merge UI.** Conflicts are preserved as files; resolution is
  manual.
- **No deletions.** Removing a file on one side does not remove it on the
  other.
- **SAF metadata.** `writeFileStream` creates a new document on every write
  (after deleting any previous one with the same name), which is fine because
  the sync key is the filename, but filesystem timestamps are not preserved
  across writes.
- **iOS 16+ required for large uploads over cellular.** Dropbox returns
  `413 Request Entity Too Large` from some carriers; the app surfaces this
  verbatim.

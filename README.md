# Delta Save Sync (Flutter)

An Android-first (with desktop support) Flutter utility for syncing Nintendo DS
ROMs and battery saves between **DraStic** or **melonDS** folders and **Delta
Emulator's native Dropbox sync records**.

The app reads and writes Delta's own `/Delta Emulator` Dropbox layout (Harmony
JSON records + Harmony file‑property metadata), so games and saves synced here
appear in Delta's library and vice versa — no intermediate exchange directory.

---

## Features

- **Native Delta Dropbox format.** Creates and updates Harmony records under
  `/Delta Emulator` using Delta's own record types (`Game`, `GameSave`,
  `GameCollection`), attachments (`game`, `gameSave`) and Harmony properties.
- **Two‑way, upload‑only, and download‑only sync** against a single Delta
  library.
- **Import games from Dropbox.** Browse Delta DS games with ROM attachments and
  download the ROM plus any linked battery save — including games not yet on
  this device.
- **ROM identity is Delta's SHA‑1.** Local `.nds` files are matched to Delta
  games by SHA‑1, not by filename, so renames don't break the link.
- **Saves are matched by filename stem** to the local ROM, then linked to the
  corresponding Delta `GameSave` record.
- **Conflict preservation.** When both sides changed since the last sync, both
  versions are copied into `_conflicts/` and the conflict is re‑reported on
  the next sync until you resolve it. Nothing is deleted.
- **Harmony template auto‑provisioning.** If Delta's property template is
  missing fields, the app extends it (up to Dropbox's 32‑field limit).
- **Android Storage Access Framework.** Uses SAF for any provider the picker
  exposes; falls back to plain file I/O on desktop.
- **Token, folders, and sync state stored in the app's private preferences.**

---

## Delta compatibility

The app targets Delta Emulator for iOS and mirrors its own Dropbox layout so
records are fully interoperable.

| Delta concept                | How this app handles it                                             |
| ---------------------------- | ------------------------------------------------------------------- |
| `/Delta Emulator` folder     | Created if missing; all records and attachments live here.          |
| `Game` Harmony record        | Created for new local DS ROMs; updated when a ROM or metadata changes. |
| `GameCollection` (DS)        | Created once if missing, so new `Game` records land in Delta's DS library. |
| `GameSave` Harmony record    | Created per game (linked to the `Game` by relationship); reused if present. |
| ROM attachment (`game`)      | Uploaded as `<sha1>.nds` (Delta's naming). SHA‑1 in `harmony_sha1Hash`. |
| Battery save (`gameSave`)    | Uploaded as `<gameid>/gameSave`; SHA‑1 stored on the `GameSave` record. |
| Harmony properties           | Full set of `harmony_*` fields plus `gameID` / `gameName`, written on every upload. |
| Harmony template             | Auto‑created (or extended) with all required fields on first sync. |

Games are matched to local ROMs by **SHA‑1**, falling back to Delta's filename
only for legacy records that predate SHA‑1 identifiers. Saves are matched by
**filename stem** to the local ROM (e.g. `Pokemon.sav` ↔ `Pokemon.nds`).

Save states, deletions, and games without a matching ROM are **not** synced.

### Save-format compatibility (⚠️ read this)

The app treats save files as **opaque bytes** and only renames them (`.dsv` ↔
`.sav`). No byte-level format conversion is performed.

That means:

- DraStic → DraStic (via Dropbox) — bytes round-trip correctly.
- DraStic → melonDS / Delta — the copied bytes still contain DraStic's
  DeSmuME-style footer, which melonDS/Delta may not accept.
- melonDS / Delta → DraStic — the copied bytes are a clean `.sav` renamed to
  `.dsv`; DraStic may reject the missing footer.

If cross-emulator battery saves don't load, that is the cause. A future
enhancement would optionally strip the DeSmuME footer on upload and restore it
on download, but that is deliberately not done today to keep bytes verbatim.

---

## How sync works

For each file (ROM or save) associated with a Delta game, the app compares the
local and remote SHA‑1 values.

- **Upload to Dropbox** — local file is always sent. If a remote copy exists
  with different content, it is preserved to `_conflicts/` first.
- **Download from Dropbox** — remote file is always fetched. If a local copy
  exists with different content, it is preserved to `_conflicts/` first.
- **Two-way** — compares both sides against the last-known baseline stored per
  path:
  - only local changed → upload, update baseline
  - only remote changed → download, update baseline
  - both changed → preserve both to `_conflicts/`, **do not update baseline**
    (the conflict is re-reported on the next sync)
  - identical on both sides → skip, refresh baseline

Baselines are keyed by Delta record type, record identifier, and attachment
identifier, so a renamed local file does not desynchronise state.

### "Import games from Dropbox"

A one-shot download-only sync that:

1. Lists Delta DS games with a valid ROM attachment.
2. Shows a multi-select dialog.
3. Downloads each selected ROM into the chosen ROM folder and its linked
   battery save (if any) into the save folder.
4. Never uploads unrelated local files.

---

## Setup

### 1. Create a Dropbox app

1. Open the [Dropbox App Console](https://www.dropbox.com/developers/apps)
   (there's a button for this in the app's UI).
2. Choose **Create app**.
3. Select:
   - **Choose an API**: *Scoped access*
   - **Choose the type of access you need**: **Full Dropbox**
   - **Name your app**: e.g. `saves-sync-yourname`
4. Open the app's **Permissions** tab and enable:
   - `files.content.read`
   - `files.content.write`
   - `files.metadata.read`
   - `files.metadata.write`
5. Click **Submit** to apply permission changes.

### 2. Generate an access token

On the app's **Settings** tab, scroll to **OAuth 2 → Generated access token**
and click **Generate**. Copy the token.

> ⚠️ A generated access token is a long-lived secret tied to your Dropbox
> account. Anyone who has it can read and write your full Dropbox. The app
> stores it in its private preferences **unencrypted**; clearing app data
> removes it. For production use, replace it with OAuth 2 + refresh tokens.

### 3. Paste the token into the app

Paste the token into the **Access token** field. It is saved automatically.

### 4. Choose folders

Pick the folder DraStic or melonDS uses for ROMs and for battery saves. On
Android, the file picker grants persistent read/write access to the chosen
folder so imports can be written directly into it.

### 5. Sync

Pick a direction and tap **Sync now**. The first sync will create the
`/Delta Emulator` folder, ensure the Harmony template exists, and then begin
transferring files.

---

## Using the app

### Choosing the emulator

The **Emulator** dropdown selects which folder preferences to use. It also
controls which save extensions are scanned:

- **DraStic**: `.dsv`, `.sav`
- **melonDS**: `.sav`

Each platform keeps its own folder selections.

### Sync directions

- **Two-way** — reconcile both sides using per-path baselines (recommended).
- **Upload to Dropbox** — always push local files; back up any existing remote
  version to `_conflicts/` first.
- **Download from Dropbox** — always fetch remote files; back up any existing
  local version to `_conflicts/` first.

### Import games from Dropbox

Use this to install Delta games that aren't on this device yet. Pick ROM and
save folders first, then tap **Import games from Dropbox** and choose one or
more games. Import runs in download-only mode.

### Conflicts

Both versions are written under `_conflicts/<name>.<hash10><ext>` on the side
that didn't hold the winner. Resolve by picking the correct file manually, then
sync again. Because the baseline is not advanced during a conflict, the sync
result will keep reporting the conflict until you resolve it.

### Deletions

Never synced. Removing a file on one side does not delete it on the other.

---

## Android storage limitations

Android prevents one app from reading another app's private internal storage.
DraStic and melonDS may keep saves in a private directory; in that case, export
or copy the files into a shared folder first, then select that shared folder
here.

The SAF picker requests persistent read/write access. Some providers:

- grant read-only access,
- revoke access when app data is cleared,
- restrict `Android/data`.

If access is lost, re-select the folder.

---

## Security and privacy

- The Dropbox access token is stored in `SharedPreferences`, **unencrypted**.
  It is scoped to your whole Dropbox because the app uses *Full Dropbox*
  access. Treat it as a password.
- Clearing the app's data removes the token, folder preferences, and sync
  baselines.
- No data is sent anywhere except `api.dropboxapi.com` and
  `content.dropboxapi.com`.

For a hardened deployment, replace the generated token with a proper OAuth 2
flow (`token_access_type=offline`) that stores the refresh token and uses short
lived access tokens. The `DropboxClient` API is structured so this can be added
behind the existing constructor.

---

## Building and running

### Prerequisites

- Flutter SDK 3.22 or later (Dart 3.3+)
- For Android: Android SDK/NDK, a JDK, and `minSdkVersion 21`

### Install dependencies

```sh
flutter pub get
```

### Desktop (macOS / Linux / Windows)

```sh
flutter run -d macos      # or linux / windows
```

On desktop the app uses plain `dart:io` for folder access, so no special
permissions are needed.

### Android

```sh
flutter build apk --split-per-abi
```

Install the APK matching the device ABI. On first launch, the file picker
grants SAF access to the chosen folder.

### Running in debug mode with verbose Dropbox logs

The Dropbox client returns structured errors (e.g. `path/conflict/file`,
`path/not_found`) that are surfaced verbatim in the UI. If a sync fails, the
error dialog shows the Dropbox error summary.

---

## Project layout

```
lib/
├── main.dart           # Flutter UI: setup, folder pickers, sync controls
├── models.dart         # Harmony record model, canonical JSON, SHA-1 hashing
├── dropbox_client.dart # Dropbox v2 API client (list, download, upload, templates)
├── store.dart          # Store interface + IoStore (desktop) + SafStore (Android)
├── sync_engine.dart    # Generic bidirectional sync (baselines, conflicts)
└── delta_sync.dart     # Delta-specific: record sync, game/ROM matching, import
```

High-level flow of a sync:

1. `DeltaSyncer.sync()` calls `DropboxClient.listWithProperties()` to fetch
   every Harmony record under `/Delta Emulator`.
2. It classifies records into games, game saves, and collections.
3. Local ROMs are hashed and matched to games by SHA-1.
4. For each game, ROM and save files are reconciled using `_syncFile()`,
   which consults `state` (the baseline map) exactly like the generic
   `SyncEngine` does.
5. Any change to the remote side is written as a new Harmony record with a
   fresh property group, incrementing `harmony_previousVersionIdentifier`
   so Delta's history view stays coherent.
6. State is serialised to `SharedPreferences` after a successful run.

---

## Verification checklist

A quick way to sanity-check an install:

1. Sync a fresh DraStic save up.
2. Open Delta on iOS, sync, and confirm the game appears with the save.
3. Play and save in Delta.
4. Sync back to DraStic and confirm the battery save loads.

If step 3 gives a save that DraStic refuses to load, see **Save-format
compatibility** above — the bytes contain Delta's clean `.sav` payload but
DraStic expects a `.dsv` footer.

---

## Known limitations

- **No byte-level save conversion.** Saves are renamed (`.dsv` ↔ `.sav`) but
  not rewritten. See *Save-format compatibility*.
- **No OAuth 2 refresh flow.** Only a static generated access token is
  supported. Rotate tokens manually, or extend `DropboxClient` to refresh.
- **Single Dropbox account per device.** Baselines are keyed per token and per
  folder pair, so switching accounts effectively resets state.
- **No conflict-merge UI.** Conflicts are preserved as files; resolution is
  manual.
- **No deletions.** Removing a file on one side does not remove it on the
  other.
- **SAF `writeFileStream`** creates new documents on each write; that's fine
  because the sync key is the filename, but existing metadata (e.g.
  file-modified timestamps) is not preserved on Android.

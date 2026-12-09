import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:saf/saf.dart';

import 'delta_sync.dart';
import 'dropbox_client.dart';
import 'store.dart';
import 'sync_engine.dart';
import 'saf_holder.dart';

void main() => runApp(const SaveSyncApp());

class SaveSyncApp extends StatelessWidget {
  const SaveSyncApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Delta Save Sync',
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        home: const HomePage(),
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _saf = Saf();
  final _token = TextEditingController();
  final _status = ValueNotifier('Choose folders you can access, then sync.');
  var _platform = 'DraStic';
  var _direction = Direction.bidirectional;
  String? _romUri;
  String? _saveUri;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    _token.text = prefs.getString('dropbox.token') ?? '';
    _platform = prefs.getString('platform') ?? 'DraStic';
    _romUri = prefs.getString('folder.$_platform.roms');
    _saveUri = prefs.getString('folder.$_platform.saves');
    if (mounted) setState(() {});
  }

  Future<void> _pickFolder(bool rom) async {
    String? uri;
    if (Platform.isAndroid) {
      final dir = await _saf.pickDirectory(persistablePermission: true);
      if (dir == null) return;
      uri = dir.uri;
    } else {
      uri = await FilePicker.getDirectoryPath(
        dialogTitle: rom ? 'Choose ROM folder' : 'Choose battery save folder',
      );
      if (uri == null) return;
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('folder.$_platform.${rom ? 'roms' : 'saves'}', uri);
    setState(() {
      if (rom) {
        _romUri = uri;
      } else {
        _saveUri = uri;
      }
    });
  }

  Store _store(String uri, Set<String> extensions) {
    if (kIsWeb) throw UnsupportedError('Web is not supported');
    if (Platform.isAndroid) {
      return SafStore(uri, saf: globalSaf, extensions: extensions);
    }
    return IoStore(Directory(uri), extensions: extensions);
  }

  Future<void> _handleSafError(Object e) async {
    final romOk = _romUri == null || await _grantIsUsable(_romUri!);
    final saveOk = _saveUri == null || await _grantIsUsable(_saveUri!);

    if (romOk && saveOk) {
      // Both grants are still valid: this was a transient failure.
      _status.value = 'Sync failed (transient). Try again.';
      _error(
        'Sync failed but the folder access is still valid. '
        'Try again. If it keeps failing, reselect the folders.\n\nDetails: $e',
      );
      return;
    }

    setState(() {
      if (!romOk) _romUri = null;
      if (!saveOk) _saveUri = null;
    });
    final prefs = await SharedPreferences.getInstance();
    if (!romOk) await prefs.remove('folder.$_platform.roms');
    if (!saveOk) await prefs.remove('folder.$_platform.saves');
    _status.value =
        'Folder access was revoked. Please choose the folders again.';
    _error(
      'Android revoked access to one or more folders. Reselect them.\n\n'
      'Details: $e',
    );
  }

  /// Returns true if the SAF grant for [uri] still works. Walks one level
  /// with a short timeout: cheap, and a walk that completes (even for an
  /// empty folder) proves the grant is intact.
  Future<bool> _grantIsUsable(String uri) async {
    try {
      await _saf.walk(uri).take(1).toList().timeout(
            const Duration(seconds: 5),
            onTimeout: () => throw TimeoutException('walk timed out'),
          );
      return true; // empty folder is still valid access
    } catch (_) {
      return false;
    }
  }

Future<void> _sync({
  Set<String>? onlyGameIds,
  Set<String>? exportSha1s,
}) async {
  if (_token.text.trim().isEmpty) {
    _error('Paste a Dropbox access token first.');
    return;
  }
  if (_romUri == null || _saveUri == null) {
    _error('Choose both a ROM folder and a battery save folder.');
    return;
  }

  final Direction dir;
  if (exportSha1s != null) {
    dir = Direction.upload;
  } else if (onlyGameIds != null) {
    dir = Direction.download;
  } else {
    dir = _direction;
  }

  setState(() => _busy = true);
  _status.value = exportSha1s != null
      ? 'Exporting games to Dropbox…'
      : onlyGameIds != null
          ? 'Importing games from Dropbox…'
          : 'Syncing Delta records and attachments…';

  try {
    final prefs = await SharedPreferences.getInstance();
    final token = _token.text.trim();
    await prefs.setString('dropbox.token', token);

    final client = DropboxClient(token);
    final romStore = _store(_romUri!, {'.nds'});
    final saveExts = _platform == 'DraStic' ? {'.dsv', '.sav'} : {'.sav'};
    final saveStore = _store(_saveUri!, saveExts);

    // Key state per (token, romUri, saveUri), hashed so prefs keys stay small.
    final identity = '$token\x00$_romUri\x00$_saveUri';
    final stateKey =
        'sync.native.$_platform.${sha256.convert(utf8.encode(identity))}';

    final state = <String, SyncState>{};
    final raw = prefs.getString(stateKey);
    if (raw != null) {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      for (final e in decoded.entries) {
        state[e.key] = SyncState.fromJson(
            Map<String, dynamic>.from(e.value as Map));
      }
    }

    final syncer = DeltaSyncer(
      client: client,
      roms: romStore,
      saves: saveStore,
      direction: dir,
      state: state,
      onlyGameIds: onlyGameIds,
      exportSha1s: exportSha1s,
      saveExtension: _platform == 'DraStic' ? '.dsv' : '.sav',
    );

    // One automatic retry absorbs transient SAF / provider hiccups.
    DeltaResult? result;
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        result = await syncer.sync();
        lastError = null;
        break;
      } on Exception catch (e) {
        lastError = e;
        final retryable = e is SafException || e is StateError;
        if (attempt == 0 && retryable) {
          _status.value = 'Retrying after a transient error…';
          await Future<void>.delayed(const Duration(milliseconds: 500));
        } else {
          rethrow;
        }
      }
    }
    if (result == null) {
      throw lastError ?? StateError('sync returned no result');
    }

    await prefs.setString(
        stateKey, jsonEncode(state.map((k, v) => MapEntry(k, v.toJson()))));

    _status.value =
        'Done: ${result.copied} copied, ${result.skipped} unchanged, '
        '${result.conflicts} conflicts preserved, '
        '${result.unmatchedROMs} ROMs and ${result.unmatchedSaves} saves unmatched.';
  } on SafException catch (e) {
    await _handleSafError(e);
  } catch (e) {
    _status.value = 'Sync stopped. No files were deleted.';
    _error(e.toString());
  } finally {
    if (mounted) setState(() => _busy = false);
  }
}

Future<void> _browse() async {
  if (_token.text.trim().isEmpty) {
    _error('Paste a Dropbox access token first.');
    return;
  }
  if (_romUri == null || _saveUri == null) {
    _error('Choose both a ROM folder and a battery save folder.');
    return;
  }

  setState(() => _busy = true);
  _status.value = 'Loading Nintendo DS games from Dropbox…';

  Set<String>? pendingSelection;

  try {
    final client = DropboxClient(_token.text.trim());
    final romStore = _store(_romUri!, {'.nds'});
    final saveExts = _platform == 'DraStic' ? {'.dsv', '.sav'} : {'.sav'};
    final saveStore = _store(_saveUri!, saveExts);

    final syncer = DeltaSyncer(
      client: client,
      roms: romStore,
      saves: saveStore,
      direction: Direction.download,
      state: {},
      saveExtension: _platform == 'DraStic' ? '.dsv' : '.sav',
    );

    GameBrowserInfo? info;
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        info = await syncer.browse();
        lastError = null;
        break;
      } on Exception catch (e) {
        lastError = e;
        final retryable = e is SafException || e is StateError;
        if (attempt == 0 && retryable) {
          _status.value = 'Retrying after a transient error…';
          await Future<void>.delayed(const Duration(milliseconds: 500));
        } else {
          rethrow;
        }
      }
    }
    if (info == null) {
      throw lastError ?? StateError('listing returned no result');
    }

    if (info.remoteGames.isEmpty) {
      _status.value = 'No downloadable Nintendo DS games found in Dropbox.';
      return;
    }

    final selected = <String>{};
    _status.value = 'Choose games to import.';

    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) => AlertDialog(
          title: const Text('Import games from Dropbox'),
          content: SizedBox(
            width: 480,
            height: 480,
            child: ListView(
              children: [
                for (final g in info!.remoteGames)
                  Builder(builder: (_) {
                    final imported =
                        info!.localSha1s.contains(g.id.toLowerCase());
                    return CheckboxListTile(
                      secondary: imported
                          ? const Icon(Icons.check_circle,
                              color: Colors.green)
                          : null,
                      title: Text(g.name),
                      subtitle: Text(
                        imported
                            ? '${g.filename}  ·  already imported'
                            : g.filename,
                      ),
                      value: selected.contains(g.id),
                      onChanged: (v) => setDialog(() {
                        if (v == true) {
                          selected.add(g.id);
                        } else {
                          selected.remove(g.id);
                        }
                      }),
                    );
                  }),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: selected.isEmpty
                  ? null
                  : () {
                      pendingSelection = Set<String>.from(selected);
                      Navigator.pop(ctx);
                    },
              child: const Text('Import selected'),
            ),
          ],
        ),
      ),
    );

    // Run the sync outside the dialog, awaited, so _busy is managed by
    // exactly one function at a time.
    if (pendingSelection != null && pendingSelection!.isNotEmpty) {
      await _sync(onlyGameIds: pendingSelection);
    }
  } on SafException catch (e) {
    await _handleSafError(e);
  } catch (e) {
    _status.value = 'Could not list Dropbox games.';
    _error(e.toString());
  } finally {
    if (mounted) setState(() => _busy = false);
  }
}

  Future<void> _exportGames() async {
    if (_token.text.trim().isEmpty)
      return _error('Paste a Dropbox access token first.');
    if (_romUri == null || _saveUri == null)
      return _error('Choose both folders.');
    setState(() => _busy = true);
    try {
      final syncer = DeltaSyncer(
        client: DropboxClient(_token.text.trim()),
        roms: _store(_romUri!, {'.nds'}),
        saves: _store(_saveUri!, {'.sav', '.dsv'}),
        direction: Direction.upload,
        state: {},
        saveExtension: _platform == 'DraStic' ? '.dsv' : '.sav',
      );
      final info = await syncer.browse();
      if (info.localGames.isEmpty) {
        _status.value = 'No local Nintendo DS ROMs found.';
        return;
      }
      final selected = <String>{};
      await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialog) => AlertDialog(
            title: const Text('Export local games to Dropbox'),
            content: SizedBox(
              width: 480,
              height: 480,
              child: ListView(
                children: [
                  for (final g in info.localGames)
                    Builder(builder: (_) {
                      final present = info.remoteSha1s.contains(g.sha1);
                      return CheckboxListTile(
                        secondary: present
                            ? const Icon(Icons.cloud_done, color: Colors.green)
                            : null,
                        title: Text(g.name),
                        subtitle: Text(present
                            ? '${g.filename}  ·  already in Dropbox'
                            : g.filename),
                        value: selected.contains(g.sha1),
                        onChanged: (v) => setDialog(() {
                          if (v == true) {
                            selected.add(g.sha1);
                          } else {
                            selected.remove(g.sha1);
                          }
                        }),
                      );
                    }),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: selected.isEmpty
                    ? null
                    : () {
                        Navigator.pop(ctx);
                        _sync(exportSha1s: selected);
                      },
                child: const Text('Export selected'),
              ),
            ],
          ),
        ),
      );
    } catch (e) {
      _error(e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _error(String message) {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Error'),
        content: Text(message),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('OK'))
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Delta Save Sync')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('Dropbox', style: TextStyle(fontWeight: FontWeight.bold)),
          TextField(
            controller: _token,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'Access token',
              helperText:
                  'Full Dropbox app · files.content.read/write · files.metadata.read/write',
            ),
            onChanged: (v) => SharedPreferences.getInstance()
                .then((p) => p.setString('dropbox.token', v.trim())),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              OutlinedButton.icon(
                icon: const Icon(Icons.open_in_new),
                label: const Text('Open Dropbox App Console'),
                onPressed: () => launchUrl(
                  Uri.parse('https://www.dropbox.com/developers/apps'),
                  mode: LaunchMode.externalApplication,
                ),
              ),
              TextButton.icon(
                icon: const Icon(Icons.help_outline),
                label: const Text('How do I get a token?'),
                onPressed: _showTokenHelp,
              ),
            ],
          ),
          const SizedBox(height: 16),
          DropdownButtonFormField<String>(
            value: _platform,
            decoration: const InputDecoration(labelText: 'Emulator'),
            items: const [
              DropdownMenuItem(value: 'DraStic', child: Text('DraStic')),
              DropdownMenuItem(value: 'melonDS', child: Text('melonDS')),
            ],
            onChanged: (v) async {
              if (v == null) return;
              setState(() => _platform = v);
              final p = await SharedPreferences.getInstance();
              await p.setString('platform', v);
              setState(() {
                _romUri = p.getString('folder.$v.roms');
                _saveUri = p.getString('folder.$v.saves');
              });
            },
          ),
          const SizedBox(height: 8),
          ListTile(
            title: Text(_romUri ?? 'No ROM folder selected'),
            trailing: OutlinedButton(
                onPressed: _busy ? null : () => _pickFolder(true),
                child: const Text('Choose ROM folder')),
          ),
          ListTile(
            title: Text(_saveUri ?? 'No save folder selected'),
            trailing: OutlinedButton(
                onPressed: _busy ? null : () => _pickFolder(false),
                child: const Text('Choose save folder')),
          ),
          DropdownButtonFormField<Direction>(
            value: _direction,
            decoration: const InputDecoration(labelText: 'Direction'),
            items: Direction.values
                .map((d) => DropdownMenuItem(value: d, child: Text(d.name)))
                .toList(),
            onChanged: (v) => setState(() => _direction = v ?? _direction),
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _busy ? null : () => _sync(),
            child: Text(_busy ? 'Working…' : 'Sync now'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: _busy ? null : _browse,
            child: const Text('Import games from Dropbox'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: _busy ? null : _exportGames,
            child: const Text('Export games to Dropbox'),
          ),
          const SizedBox(height: 16),
          ValueListenableBuilder(
            valueListenable: _status,
            builder: (_, v, __) => Text(v),
          ),
          const Divider(height: 32),
          const Text(
            'This app reads and updates Delta’s native Harmony records under '
            '/Delta Emulator. New local .nds ROMs are added as Delta DS games '
            'using Delta’s SHA-1 identifiers. Battery saves are linked by filename '
            'stem. Save states and deletions are not synced. No byte-level save '
            'conversion is performed.',
            style: TextStyle(fontSize: 12),
          ),
        ],
      ),
    );
  }

  void _showTokenHelp() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Generate a Dropbox access token'),
        content: const SingleChildScrollView(
          child: Text(
            '1. Tap “Open Dropbox App Console”.\n'
            '2. Create an app with:\n'
            '   • Scoped access\n'
            '   • Full Dropbox\n'
            '3. On the Permissions tab enable:\n'
            '   • files.content.read\n'
            '   • files.content.write\n'
            '   • files.metadata.read\n'
            '   • files.metadata.write\n'
            '   and click Submit.\n'
            '4. On the Settings tab, under “OAuth 2 → Generated access token”,'
            ' tap Generate.\n'
            '5. Copy the token and paste it into the Access token field.\n\n'
            'The token is a long-lived secret tied to your whole Dropbox '
            'account. It is stored unencrypted in this app’s preferences. '
            'Clearing app data removes it.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}

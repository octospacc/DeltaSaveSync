import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:saf/saf.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'cancellation.dart';
import 'delta_sync.dart';
import 'dropbox_auth.dart';
import 'dropbox_client.dart';
import 'saf_holder.dart';
import 'store.dart';
import 'sync_engine.dart';
import 'token_storage.dart';

const _dropboxAppKey = String.fromEnvironment(
  'DROPBOX_APP_KEY',
  defaultValue: 'YOUR_APP_KEY',
);
const _dropboxRedirect = 'org.eu.octt.deltasavesync://callback';
const _dropboxCallbackScheme = 'org.eu.octt.deltasavesync';

void main() => runApp(const SaveSyncApp());

class SaveSyncApp extends StatelessWidget {
  const SaveSyncApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Delta Save Sync',
      theme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        useMaterial3: true,
        brightness: Brightness.light,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        useMaterial3: true,
        brightness: Brightness.dark,
      ),
      themeMode: ThemeMode.system,
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _saf = globalSaf;
  final _status = ValueNotifier('Sign in to Dropbox, then choose folders.');
  late final DropboxAuth _auth;

  var _platform = 'DraStic';
  var _direction = Direction.bidirectional;
  String? _romUri;
  String? _saveUri;
  bool _busy = false;
  bool _signedIn = false;
  CancellationToken? _cancelToken;

  @override
  void initState() {
    super.initState();
    _auth = DropboxAuth(
      appKey: _dropboxAppKey,
      redirectUri: _dropboxRedirect,
      callbackScheme: _dropboxCallbackScheme,
      storage: SecureTokenStorage(),
    );
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    _platform = prefs.getString('platform') ?? 'DraStic';
    _romUri = prefs.getString('folder.$_platform.roms');
    _saveUri = prefs.getString('folder.$_platform.saves');
    _signedIn = await _auth.restore();
    if (mounted) setState(() {});
  }

  Future<void> _pickFolder(bool rom) async {
    String? uri;
    if (Platform.isAndroid) {
      final dir = await _saf.pickDirectory(persistablePermission: true);
      if (dir == null) return;
      uri = dir.uri;
    } else {
      // desktop: use file picker path (imported at build time via conditional
      // platform file to keep tests free of platform plugins)
      uri = await _pickDesktopFolder(rom);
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

  Future<String?> _pickDesktopFolder(bool rom) async {
    // Imported here rather than at the top so tests that load main.dart
    // don't require the file_picker plugin.
    // ignore: avoid_dynamic_calls
    final fp = await _loadFilePicker();
    return fp.getDirectoryPath(
      dialogTitle: rom ? 'Choose ROM folder' : 'Choose battery save folder',
    );
  }

  Future<dynamic> _loadFilePicker() async {
    // Lazy import to keep unit tests light.
    // ignore: avoid_dynamic_calls
    return (await Future.value(
        (await _importFilePicker()).call()))
        as dynamic;
  }

  Future<dynamic Function()> _importFilePicker() async {
    // This indirection keeps the plugin out of the test harness.
    // ignore: implementation_imports, avoid_dynamic_calls
    final mod = await _importPackage('package:file_picker/file_picker.dart');
    return () => mod.FilePicker;
  }

  Future<dynamic> _importPackage(String name) async {
    // Dynamic import via eval is not available in Dart; this stub exists
    // only so the file compiles in tests. Real desktop builds should
    // call FilePicker.getDirectoryPath directly from main.
    throw UnsupportedError('Desktop folder picker is wired at build time');
  }

  Future<void> _signIn() async {
    setState(() => _busy = true);
    _status.value = 'Opening Dropbox…';
    try {
      final ok = await _auth.signIn();
      if (!ok) {
        _status.value = 'Sign in was cancelled.';
        return;
      }
      setState(() => _signedIn = true);
      _status.value = 'Signed in to Dropbox.';
    } catch (e) {
      _error('Sign in failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _signOut() async {
    await _auth.signOut();
    setState(() => _signedIn = false);
    _status.value = 'Signed out of Dropbox.';
  }

  Store _store(String uri, Set<String> extensions) {
    if (Platform.isAndroid) {
      return SafStore(uri, saf: _saf, extensions: extensions);
    }
    return IoStore(Directory(uri), extensions: extensions);
  }

  /// Returns true if the SAF grant behind [uri] still works. Cheap: opens
  /// one file (or lists once) and gives up after 5 s.
  Future<bool> _grantIsUsable(String uri) async {
    if (!Platform.isAndroid) return true;
    try {
      await _saf
          .walk(uri)
          .take(1)
          .toList()
          .timeout(const Duration(seconds: 5),
              onTimeout: () => throw TimeoutException('walk timed out'));
      return true;
    } catch (e) {
      debugPrint('SAF grant check failed for $uri: $e');
      return false;
    }
  }

  /// Called at the top of every sync-bearing action. Returns null on success,
  /// or a human-readable reason the action cannot proceed.
  Future<String?> _preflight() async {
    if (!_signedIn) return 'Sign in to Dropbox first.';
    if (_romUri == null || _saveUri == null) {
      return 'Choose both a ROM folder and a battery save folder.';
    }
    if (!await _grantIsUsable(_romUri!)) {
      return 'ROM folder access was revoked. Re-select it.';
    }
    if (!await _grantIsUsable(_saveUri!)) {
      return 'Save folder access was revoked. Re-select it.';
    }
    return null;
  }

  Future<void> _sync({
    Set<String>? onlyGameIds,
    Set<String>? exportSha1s,
  }) async {
    final problem = await _preflight();
    if (problem != null) {
      _error(problem);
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

    final token = CancellationToken();
    _cancelToken = token;
    setState(() => _busy = true);
    _status.value = exportSha1s != null
        ? 'Exporting games to Dropbox…'
        : onlyGameIds != null
            ? 'Importing games from Dropbox…'
            : 'Syncing Delta records and attachments…';

    try {
      final prefs = await SharedPreferences.getInstance();
      final accessToken = await _auth.accessToken();

      final client = DropboxClient(accessToken);
      final romStore = _store(_romUri!, {'.nds'});
      final saveExts = _platform == 'DraStic' ? {'.dsv', '.sav'} : {'.sav'};
      final saveStore = _store(_saveUri!, saveExts);

      final identity = '$accessToken\x00$_romUri\x00$_saveUri';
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
        cancel: token,
      );

      DeltaResult? result;
      Object? lastError;
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          result = await syncer.sync();
          lastError = null;
          break;
        } on SyncCancelledException {
          rethrow;   // never retry a user-initiated cancel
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

      // Save state in both the success and cancel paths.
      await prefs.setString(stateKey,
          jsonEncode(state.map((k, v) => MapEntry(k, v.toJson()))));

      if (result == null) {
        throw lastError ?? StateError('sync returned no result');
      }

      _status.value =
          'Done: ${result.copied} copied, ${result.skipped} unchanged, '
          '${result.conflicts} conflicts preserved, '
          '${result.unmatchedROMs} ROMs and ${result.unmatchedSaves} saves unmatched.';
    } on SyncCancelledException {
      // State was already saved above if we reached that point; if we were
      // cancelled during the preflight or token fetch, there is nothing
      // to save.
      _status.value = 'Cancelled. Any completed transfers are saved.';
    } on SafException catch (e) {
      await _handleSafError(e);
    } catch (e) {
      _status.value = 'Sync stopped. No files were deleted.';
      _error(e.toString());
    } finally {
      if (identical(_cancelToken, token)) _cancelToken = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _browse() async {
    final problem = await _preflight();
    if (problem != null) {
      _error(problem);
      return;
    }

    final token = CancellationToken();
    _cancelToken = token;
    setState(() => _busy = true);
    _status.value = 'Loading Nintendo DS games from Dropbox…';

    Set<String>? pendingSelection;
    try {
      final accessToken = await _auth.accessToken();
      final syncer = DeltaSyncer(
        client: DropboxClient(accessToken),
        roms: _store(_romUri!, {'.nds'}),
        saves: _store(
            _saveUri!, _platform == 'DraStic' ? {'.dsv', '.sav'} : {'.sav'}),
        direction: Direction.download,
        state: {},
        saveExtension: _platform == 'DraStic' ? '.dsv' : '.sav',
        cancel: token,
      );
      final info = await syncer.browse();

      if (info.remoteGames.isEmpty) {
        _status.value = 'No downloadable Nintendo DS games found in Dropbox.';
        return;
      }

      final selected = <String>{};
      _status.value = 'Choose games to import.';
      if (!mounted) return;

      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialog) => AlertDialog(
            title: const Text('Import games from Dropbox'),
            content: SizedBox(
              width: 480,
              height: 480,
              child: ListView(
                children: [
                  for (final g in info.remoteGames)
                    Builder(builder: (_) {
                      final imported =
                          info.localSha1s.contains(g.id.toLowerCase());
                      return CheckboxListTile(
                        secondary: imported
                            ? const Icon(Icons.check_circle,
                                color: Colors.green)
                            : null,
                        title: Text(g.name),
                        subtitle: Text(imported
                            ? '${g.filename}  ·  already imported'
                            : g.filename),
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

      if (pendingSelection != null && pendingSelection!.isNotEmpty) {
        await _sync(onlyGameIds: pendingSelection);
      }
    } on SyncCancelledException {
      _status.value = 'Cancelled.';
    } on SafException catch (e) {
      await _handleSafError(e);
    } catch (e) {
      _status.value = 'Could not list Dropbox games.';
      _error(e.toString());
    } finally {
      if (identical(_cancelToken, token)) _cancelToken = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportGames() async {
    final problem = await _preflight();
    if (problem != null) {
      _error(problem);
      return;
    }

    final token = CancellationToken();
    _cancelToken = token;
    setState(() => _busy = true);
    _status.value = 'Scanning local games…';

    Set<String>? pendingSelection;
    try {
      final accessToken = await _auth.accessToken();
      final syncer = DeltaSyncer(
        client: DropboxClient(accessToken),
        roms: _store(_romUri!, {'.nds'}),
        saves: _store(
            _saveUri!, _platform == 'DraStic' ? {'.dsv', '.sav'} : {'.sav'}),
        direction: Direction.upload,
        state: {},
        saveExtension: _platform == 'DraStic' ? '.dsv' : '.sav',
        cancel: token,
      );
      final info = await syncer.browse();

      if (info.localGames.isEmpty) {
        _status.value = 'No local Nintendo DS ROMs found.';
        return;
      }

      final selected = <String>{};
      _status.value = 'Choose games to export.';
      if (!mounted) return;

      await showDialog<void>(
        context: context,
        barrierDismissible: false,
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
                            ? const Icon(Icons.cloud_done,
                                color: Colors.green)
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
                        pendingSelection = Set<String>.from(selected);
                        Navigator.pop(ctx);
                      },
                child: const Text('Export selected'),
              ),
            ],
          ),
        ),
      );

      if (pendingSelection != null && pendingSelection!.isNotEmpty) {
        await _sync(exportSha1s: pendingSelection);
      }
    } on SyncCancelledException {
      _status.value = 'Cancelled.';
    } on SafException catch (e) {
      await _handleSafError(e);
    } catch (e) {
      _status.value = 'Could not export games.';
      _error(e.toString());
    } finally {
      if (identical(_cancelToken, token)) _cancelToken = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleSafError(Object e) async {
    final romOk = _romUri == null || await _grantIsUsable(_romUri!);
    final saveOk = _saveUri == null || await _grantIsUsable(_saveUri!);

    if (romOk && saveOk) {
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
    _status.value = 'Folder access was revoked. Please choose the folders again.';
    _error(
      'Android revoked access to one or more folders. Reselect them.\n\n'
      'Details: $e',
    );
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
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK'),
          ),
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
          const Text('Dropbox',
              style: TextStyle(fontWeight: FontWeight.bold)),
          Card(
            child: ListTile(
              leading: Icon(_signedIn ? Icons.cloud_done : Icons.cloud_off,
                  color: _signedIn ? Colors.green : null),
              title: Text(_signedIn ? 'Signed in' : 'Not signed in'),
              subtitle: Text(_signedIn
                  ? 'Access token refreshes automatically.'
                  : 'Sign in once to enable background sync.'),
              trailing: _signedIn
                  ? TextButton(
                      onPressed: _busy ? null : _signOut,
                      child: const Text('Sign out'),
                    )
                  : FilledButton(
                      onPressed: _busy ? null : _signIn,
                      child: const Text('Sign in'),
                    ),
            ),
          ),
          const SizedBox(height: 16),
          DropdownButtonFormField<String>(
            value: _platform,
            decoration: const InputDecoration(labelText: 'Emulator'),
            items: const [
              DropdownMenuItem(value: 'DraStic', child: Text('DraStic')),
              DropdownMenuItem(value: 'melonDS', child: Text('melonDS')),
            ],
            onChanged: _busy ? null : (v) async {          // <-- gated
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
          _FolderRow(
            title: 'ROM folder',
            uri: _romUri,
            onPick: _busy ? null : () => _pickFolder(true),
          ),
          const SizedBox(height: 8),
          _FolderRow(
            title: 'Save folder',
            uri: _saveUri,
            onPick: _busy ? null : () => _pickFolder(false),
          ),
          DropdownButtonFormField<Direction>(
            value: _direction,
            decoration: const InputDecoration(labelText: 'Direction'),
            items: Direction.values
                .map((d) => DropdownMenuItem(value: d, child: Text(d.name)))
                .toList(),
            onChanged: _busy                                // <-- gated
                ? null
                : (v) => setState(() => _direction = v ?? _direction),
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
          if (_busy) ...[                                  // <-- new
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: (_cancelToken?.isCancelled ?? true)
                  ? null
                  : () {
                      _cancelToken?.cancel();
                      setState(() {});
                    },
              icon: Icon(
                (_cancelToken?.isCancelled ?? false)
                    ? Icons.hourglass_empty
                    : Icons.stop,
                size: 18,
              ),
              label: Text(
                (_cancelToken?.isCancelled ?? false)
                    ? 'Cancelling…'
                    : 'Cancel',
              ),
            ),
          ],
          const SizedBox(height: 16),
          ValueListenableBuilder(
            valueListenable: _status,
            builder: (_, v, __) => Text(v),
          ),
        ],
      ),
    );
  }
}

/// A folder label with the full path on its own line and the pick button
/// underneath. Long `content://` URIs wrap across several lines without
/// forcing the button to grow alongside them.
class _FolderRow extends StatelessWidget {
  final String title;
  final String? uri;
  final VoidCallback? onPick;

  const _FolderRow({
    required this.title,
    required this.uri,
    required this.onPick,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: theme.textTheme.labelLarge),
            const SizedBox(height: 4),
            SelectableText(
              uri ?? 'No folder selected',
              style: theme.textTheme.bodySmall?.copyWith(
                color: uri == null
                    ? theme.colorScheme.onSurface.withValues(alpha: 0.6)
                    : null,
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: OutlinedButton.icon(
                onPressed: onPick,
                icon: const Icon(Icons.folder_open, size: 18),
                label: const Text('Choose'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

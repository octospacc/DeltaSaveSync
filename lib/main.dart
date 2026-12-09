import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
      return SafStore(uri, extensions: extensions);
    }
    return IoStore(Directory(uri), extensions: extensions);
  }

  Future<void> _handleSafError(Object e) async {
    setState(() {
      _romUri = null;
      _saveUri = null;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('folder.$_platform.roms');
    await prefs.remove('folder.$_platform.saves');
    _status.value =
        'Folder access was revoked. Please choose the folders again.';
    _error(
      'Android has revoked access to the selected folder(s). '
      'Please reselect them.\n\nDetails: $e',
    );
  }

  Future<void> _sync({Set<String>? onlyGameIds}) async {
    if (_token.text.trim().isEmpty)
      return _error('Paste a Dropbox access token first.');
    if (_romUri == null || _saveUri == null)
      return _error('Choose both folders.');

    setState(() => _busy = true);
    _status.value = 'Syncing Delta records and attachments…';
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('dropbox.token', _token.text.trim());
      final client = DropboxClient(_token.text.trim());
      final romStore = _store(_romUri!, {'.nds'});
      final saveExt = _platform == 'DraStic' ? {'.dsv', '.sav'} : {'.sav'};
      final saveStore = _store(_saveUri!, saveExt);
      final stateKey =
          'sync.native.$_platform.${base64Url.encode(utf8.encode('${_token.text}\x00$_romUri\x00$_saveUri'))}';
      final raw = prefs.getString(stateKey);
      final state = <String, SyncState>{};
      if (raw != null) {
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        for (final e in decoded.entries) {
          state[e.key] =
              SyncState.fromJson(Map<String, dynamic>.from(e.value as Map));
        }
      }

      final syncer = DeltaSyncer(
        client: client,
        roms: romStore,
        saves: saveStore,
        direction: onlyGameIds != null ? Direction.download : _direction,
        state: state,
        onlyGameIds: onlyGameIds,
        saveExtension: _platform == 'DraStic' ? '.dsv' : '.sav',
      );
      final result = await syncer.sync();
      await prefs.setString(
          stateKey, jsonEncode(state.map((k, v) => MapEntry(k, v.toJson()))));
      _status.value =
          'Done: ${result.copied} copied, ${result.skipped} unchanged, '
          '${result.conflicts} conflicts preserved, '
          '${result.unmatchedROMs} ROMs and ${result.unmatchedSaves} saves unmatched.';
    } on SafException catch (e) {
      await _handleSafError(e);
    } on StateError catch (e) {
      // Some SAF implementations throw StateError('SAF file not found: …')
      // when the grant is gone and the tree walk yields nothing.
      if (e.toString().contains('SAF file not found')) {
        await _handleSafError(e);
      } else {
        _error(e.toString());
      }
    } catch (e) {
      _status.value = 'Sync stopped. No files were deleted.';
      _error(e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _browse() async {
    if (_token.text.trim().isEmpty)
      return _error('Paste a Dropbox access token first.');
    setState(() => _busy = true);
    try {
      final client = DropboxClient(_token.text.trim());
      final games = await DeltaSyncer(
        client: client,
        roms: _store(_romUri!, {'.nds'}),
        saves: _store(_saveUri!, {'.sav', '.dsv'}),
        direction: Direction.download,
        state: {},
        saveExtension: _platform == 'DraStic' ? '.dsv' : '.sav',
      ).listRemoteGames();
      if (games.isEmpty) {
        _status.value = 'No downloadable Nintendo DS games found in Dropbox.';
        return;
      }
      final selected = <String>{};
      await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialog) => AlertDialog(
            title: const Text('Choose Dropbox games'),
            content: SizedBox(
              width: 400,
              height: 420,
              child: ListView(
                children: [
                  for (final g in games)
                    CheckboxListTile(
                      title: Text(g.name),
                      subtitle: Text(g.filename),
                      value: selected.contains(g.id),
                      onChanged: (v) => setDialog(() {
                        if (v == true) {
                          selected.add(g.id);
                        } else {
                          selected.remove(g.id);
                        }
                      }),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Cancel')),
              FilledButton(
                onPressed: selected.isEmpty
                    ? null
                    : () {
                        Navigator.pop(ctx);
                        _sync(onlyGameIds: selected);
                      },
                child: const Text('Import selected'),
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

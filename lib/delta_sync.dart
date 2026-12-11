import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pool/pool.dart';
import 'package:flutter/foundation.dart';

import 'cancellation.dart';
import 'dropbox_client.dart';
import 'models.dart';
import 'store.dart';
import 'sync_engine.dart';

const _metadataRecordType = 'harmony_recordedObjectType';
const _metadataRecordIdentifier = 'harmony_recordedObjectIdentifier';
const _metadataRelationship = 'harmony_relationshipIdentifier';
const _metadataSHA1 = 'harmony_sha1Hash';
const _metadataAuthor = 'harmony_author';
const _metadataLocalizedName = 'harmony_localizedName';
const _metadataLocked = 'harmony_locked';
const _metadataPreviousVersion = 'harmony_previousVersionIdentifier';
const _metadataPreviousDate = 'harmony_previousVersionDate';

const _harmonyPropertyNames = [
  _metadataRecordType,
  _metadataRecordIdentifier,
  _metadataRelationship,
  _metadataLocked,
  _metadataPreviousVersion,
  _metadataPreviousDate,
  _metadataSHA1,
  _metadataAuthor,
  _metadataLocalizedName,
  'gameID',
  'gameName',
];

class DeltaResult {
  int copied = 0;
  int skipped = 0;
  int conflicts = 0;
  int unmatchedROMs = 0;
  int unmatchedSaves = 0;
}

class RemoteGame {
  final String id;
  final String name;
  final String filename;
  final int size;
  RemoteGame(this.id, this.name, this.filename, this.size);
}

class LocalGame {
  final String sha1;
  final String path;
  final String name;
  final String filename;
  final int size;
  LocalGame({
    required this.sha1,
    required this.path,
    required this.name,
    required this.filename,
    required this.size,
  });
}

class GameBrowserInfo {
  final List<RemoteGame> remoteGames;
  final List<LocalGame> localGames;
  final Set<String> remoteSha1s;
  final Set<String> localSha1s;
  GameBrowserInfo({
    required this.remoteGames,
    required this.localGames,
    required this.remoteSha1s,
    required this.localSha1s,
  });
}

class DeltaSyncer {
  final DropboxClient client;
  final String dropboxRoot;
  final Store roms;
  final Store saves;
  final Direction direction;
  final Map<String, SyncState> state;
  final Set<String>? onlyGameIds;
  final Set<String>? exportSha1s;
  final CancellationToken? cancel;

  /// ".dsv" for DraStic, ".sav" for melonDS.
  final String saveExtension;

  String templateId = '';

  DeltaSyncer({
    required this.client,
    this.dropboxRoot = '/Delta Emulator',
    required this.roms,
    required this.saves,
    required this.direction,
    required this.state,
    this.onlyGameIds,
    this.exportSha1s,
    this.cancel,
    required this.saveExtension,
  });

  // ---------------------------------------------------------------------------
  // Sync
  // ---------------------------------------------------------------------------
  Future<DeltaResult> sync() async {
    cancel?.throwIfCancelled();
    final records = await _remoteRecords();
    final games = <String, _RemoteRecord>{};
    final gameSaves = <String, _RemoteRecord>{};
    final collections = <String, _RemoteRecord>{};

    for (final r in records) {
      switch (r.data.type) {
        case gameRecordType:
          if (r.data.isDsGame()) {
            if (games.containsKey(r.data.identifier)) {
              throw StateError('duplicate Delta game ${r.data.identifier}');
            }
            games[r.data.identifier] = r;
          }
          break;
        case gameCollectionType:
          collections[r.data.identifier] = r;
          break;
        case gameSaveRecordType:
          final gameId = r.gameId.isNotEmpty ? r.gameId : r.data.identifier;
          gameSaves[gameId] = _preferSave(gameSaves[gameId], r);
          break;
      }
    }

    if (onlyGameIds != null) {
      for (final id in onlyGameIds!) {
        final g = games[id];
        if (g == null) {
          throw StateError('selected game $id is no longer available');
        }
        final rom = g.data.file(gameRomFileId);
        final romSha1 = rom?.sha1Hash ?? '';
        if (!_isSha1(romSha1) && !_isSha1(g.data.identifier)) {
          throw StateError('selected game $id has no downloadable ROM');
        }
      }
    }

    final romEntries = await _sorted(roms);
    final romByName = <String, List<Entry>>{};
    final localRomHashes = <String, String>{};
    final localRomSizes = <String, int>{};
    for (final e in romEntries) {
      romByName.putIfAbsent(p.basename(e.path).toLowerCase(), () => []).add(e);
      localRomHashes[e.path] = e.hash;
      localRomSizes[e.path] = e.size;
    }

    // Match local ROMs to existing Delta games (the intersection).
    final localRomByGame = <String, Entry>{};
    final usedRoms = <String>{};
    for (final gameId in games.keys.toList()..sort()) {
      final game = games[gameId]!;
      final romName = p.basename(game.data.stringField('filename'));
      final match =
          _matchLocalRom(romName, game, romByName, romEntries, localRomHashes);
      if (match == null) continue;
      if (usedRoms.contains(match.path)) {
        throw StateError(
            'local ROM ${match.path} matches multiple Delta games');
      }
      localRomByGame[gameId] = match;
      usedRoms.add(match.path);
    }

    // Export mode: only create Delta records for explicitly selected SHA-1s.
    if (exportSha1s != null) {
      final wanted = exportSha1s!.map((s) => s.toLowerCase()).toSet();
      final present = romEntries.map((e) => e.hash.toLowerCase()).toSet();
      for (final s in wanted) {
        if (!present.contains(s)) {
          throw StateError('local game with SHA-1 $s is no longer available');
        }
      }
      for (final e in romEntries) {
        final sha = e.hash.toLowerCase();
        if (!wanted.contains(sha)) continue;
        if (usedRoms.contains(e.path)) continue;

        if (games.containsKey(sha)) {
          localRomByGame[sha] = e;
          usedRoms.add(e.path);
          continue;
        }
        if (!collections.containsKey(dsCollectionIdentifier)) {
          final c = _RemoteRecord(data: newDsGameCollectionRecord());
          await _uploadRecord(c);
          collections[dsCollectionIdentifier] = c;
        }
        final name = p.basenameWithoutExtension(e.path);
        final g = _RemoteRecord(data: newDsGameRecord(sha, name));
        games[sha] = g;
        localRomByGame[sha] = e;
        usedRoms.add(e.path);
      }
    }

    final saveEntries = await _sorted(saves);
    final saveByStem = <String, List<Entry>>{};
    for (final e in saveEntries) {
      final stem = p.basenameWithoutExtension(e.path).toLowerCase();
      saveByStem.putIfAbsent(stem, () => []).add(e);
    }
    final usedSaves = <String>{};
    final result = DeltaResult();
    final usedDest = <String>{for (final e in romEntries) e.path.toLowerCase()};

    // Which games to process.
    List<String> gameIds;
    if (exportSha1s != null) {
      final wanted = exportSha1s!.map((s) => s.toLowerCase()).toSet();
      gameIds = localRomByGame.keys
          .where((id) => wanted.contains(id.toLowerCase()))
          .toList()
        ..sort();
    } else if (onlyGameIds != null) {
      gameIds = <String>{...localRomByGame.keys, ...onlyGameIds!}.toList()
        ..sort();
    } else {
      // Regular sync: intersection only.
      gameIds = localRomByGame.keys.toList()..sort();
    }

    for (final gameId in gameIds) {
      cancel?.throwIfCancelled();
      if (onlyGameIds != null && !onlyGameIds!.contains(gameId)) continue;
      final game = games[gameId]!;
      final localRom = localRomByGame[gameId];
      final String romLocalName = localRom?.path ??
          desiredRomFilename(
              game.data.identifier, game.data.gameName(), usedDest);
      final remoteRom = game.data.file(gameRomFileId);

      if (localRom != null || remoteRom != null) {
        final r = await _syncFile(
          store: roms,
          local: localRom,
          localHash:
              localRom != null ? (localRomHashes[localRom.path] ?? '') : '',
          localSize: localRom != null ? localRomSizes[localRom.path] ?? 0 : 0,
          remote: remoteRom,
          remoteHash: remoteRom?.sha1Hash ?? '',
          record: game,
          recordType: gameRecordType,
          gameName: game.data.gameName(),
          localName: romLocalName,
        );
        if (localRom == null && r.copied > 0) {
          usedDest.add(romLocalName.toLowerCase());
        }
        _add(result, r);
      }

      final saveRecord = gameSaves[gameId];
      final saveLocalName =
          p.basenameWithoutExtension(romLocalName) + saveExtension;
      final localSave = _findSave(saveLocalName, saveByStem);
      if (localSave != null) usedSaves.add(localSave.path);
      final remoteSave = saveRecord?.data.file(gameSaveFileId);
      if (localSave == null && remoteSave == null) continue;

      var record = saveRecord;
      if (record == null &&
          localSave != null &&
          direction != Direction.download) {
        record = _RemoteRecord(
          data: newGameSaveRecord(
            gameId,
            DateTime.now(),
            '',
            FileReference(identifier: gameSaveFileId),
          ),
        )..gameId = gameId;
        gameSaves[gameId] = record;
      }
      if (record == null) continue;

      String localSaveHash = '';
      int localSaveSize = 0;
      if (localSave != null) {
        localSaveHash = await sha1OfStream(await saves.open(localSave.path));
        localSaveSize = localSave.size;
      }
      final sr = await _syncFile(
        store: saves,
        local: localSave,
        localHash: localSaveHash,
        localSize: localSaveSize,
        remote: remoteSave,
        remoteHash: remoteSave?.sha1Hash ?? '',
        record: record,
        recordType: gameSaveRecordType,
        gameName: game.data.gameName(),
        localName: saveLocalName,
      );
      _add(result, sr);
    }

    for (final e in romEntries) {
      if (!usedRoms.contains(e.path)) result.unmatchedROMs++;
    }
    for (final e in saveEntries) {
      if (!usedSaves.contains(e.path)) result.unmatchedSaves++;
    }
    return result;
  }

  // ---------------------------------------------------------------------------
  // Browse (both sides, no transfer)
  // ---------------------------------------------------------------------------
  Future<GameBrowserInfo> browse() async {
    cancel?.throwIfCancelled();
    final records = await _remoteRecords();

    final remoteGames = <RemoteGame>[];
    final remoteSha1s = <String>{};
    for (final r in records) {
      if (r.data.type != gameRecordType || !r.data.isDsGame()) continue;
      final rom = r.data.file(gameRomFileId);
      var sha1 = rom?.sha1Hash ?? '';
      if (sha1.isEmpty && _isSha1(r.data.identifier)) {
        sha1 = r.data.identifier;
      }
      if (!_isSha1(sha1)) continue;
      remoteSha1s.add(sha1.toLowerCase());
      remoteGames.add(RemoteGame(
        r.data.identifier,
        r.data.gameName(),
        r.data.stringField('filename'),
        rom?.size ?? 0,
      ));
    }
    remoteGames.sort((a, b) {
      final n = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      return n != 0 ? n : a.id.compareTo(b.id);
    });

    final romEntries = await _sorted(roms);
    final localGames = <LocalGame>[];
    final localSha1s = <String>{};
    for (final e in romEntries) {
      final sha1 = e.hash.toLowerCase();
      localSha1s.add(sha1);
      localGames.add(LocalGame(
        sha1: sha1,
        path: e.path,
        name: p.basenameWithoutExtension(e.path),
        filename: p.basename(e.path),
        size: e.size,
      ));
    }
    localGames
        .sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    return GameBrowserInfo(
      remoteGames: remoteGames,
      localGames: localGames,
      remoteSha1s: remoteSha1s,
      localSha1s: localSha1s,
    );
  }

  // ---------------------------------------------------------------------------
  // Per-file sync
  // ---------------------------------------------------------------------------
  Future<DeltaResult> _syncFile({
    required Store store,
    required Entry? local,
    required String localHash,
    required int localSize,
    required FileReference? remote,
    required String remoteHash,
    required _RemoteRecord record,
    required String recordType,
    required String gameName,
    required String localName,
  }) async {
    cancel?.throwIfCancelled();
    final result = DeltaResult();
    final fileId =
        recordType == gameRecordType ? gameRomFileId : gameSaveFileId;
    final key = '$recordType/${record.data.identifier}/$fileId';

    if (local != null && localHash.isEmpty) {
      throw StateError('missing SHA-1 for local file ${local.path}');
    }

    // A FileReference created by newDsGameRecord / newGameSaveRecord has a
    // sha1Hash but no remoteIdentifier / versionIdentifier. That means the
    // file has never been uploaded; treat it as absent so uploadFile runs.
    final remoteIsReal =
        remote != null && (remote.remoteIdentifier?.isNotEmpty ?? false);
    final hasRemote = remote != null && remoteIsReal;

    if (hasRemote && remoteHash.isEmpty) {
      throw StateError(
          'missing SHA-1 for Delta attachment ${remote!.identifier}');
    }

    if (local == null && !hasRemote) {
      return result;
    }

    if (local == null) {
      if (direction == Direction.upload) {
        result.skipped++;
        return result;
      }
      await _downloadFile(store, record, remote!, recordType, localName, key);
      result.copied++;
      return result;
    }

    if (!hasRemote) {
      if (direction == Direction.download) {
        result.skipped++;
        return result;
      }
      await _uploadFile(store, local, localHash, localSize, record, recordType,
          gameName, key);
      result.copied++;
      return result;
    }

    if (localHash == remoteHash) {
      state[key] = SyncState(localHash, remoteHash);
      result.skipped++;
      return result;
    }

    switch (direction) {
      case Direction.upload:
        await _uploadFile(store, local, localHash, localSize, record,
            recordType, gameName, key);
        result.copied++;
        break;
      case Direction.download:
        if (!await _preserveLocal(store, local, localHash)) {
          result.skipped++;
          return result;
        }
        await _downloadFile(store, record, remote!, recordType, localName, key);
        result.copied++;
        result.conflicts++;
        break;
      case Direction.bidirectional:
        final baseline = state[key];
        if (baseline != null &&
            localHash == baseline.localHash &&
            remoteHash == baseline.remoteHash) {
          result.skipped++;
          return result;
        }
        final localChanged =
            baseline != null && localHash != baseline.localHash;
        final remoteChanged =
            baseline != null && remoteHash != baseline.remoteHash;
        if (localChanged && !remoteChanged) {
          await _uploadFile(store, local, localHash, localSize, record,
              recordType, gameName, key);
          result.copied++;
        } else if (remoteChanged && !localChanged) {
          if (!await _preserveLocal(store, local, localHash)) {
            result.skipped++;
            return result;
          }
          await _downloadFile(
              store, record, remote!, recordType, localName, key);
          result.copied++;
        } else {
          final okLocal = await _preserveLocal(store, local, localHash);
          final okRemote = await _preserveRemote(record, remote!);
          if (okLocal || okRemote) {
            result.conflicts++;
          } else {
            result.skipped++;
          }
        }
        break;
    }
    return result;
  }

  Future<void> _uploadFile(
    Store store,
    Entry local,
    String localHash,
    int localSize,
    _RemoteRecord record,
    String recordType,
    String gameName,
    String key,
  ) async {
    if (record.metadata[_metadataLocked] == 'true') {
      throw StateError('Delta record ${record.data.identifier} is locked');
    }
    final fileId =
        recordType == gameRecordType ? gameRomFileId : gameSaveFileId;
    final remotePath = _attachmentPath(
        recordType, record.data.identifier, fileId, record.data.file(fileId));

    final digestOut = _DigestOut();
    final source = await store.open(local.path);
    final teed = teeWithSha1(source, digestOut);
    final uploaded = await client.uploadStream(
      remotePath,
      teed,
      localSize,
      UploadOptions(
        mode: const WriteMode(tag: 'overwrite'),
        clientTime: local.modTime ?? DateTime.now(),
        propertyGroups: [
          PropertyGroup(templateId: templateId, fields: [
            PropertyField(
                name: _metadataRelationship,
                value: fileId), // ← fileId, not gameRomFileId
            PropertyField(name: _metadataSHA1, value: localHash),
          ]),
        ],
      ),
    );

    final actual = digestOut.value.toString();
    if (actual != localHash) {
      throw StateError('local file ${local.path} changed during sync; retry');
    }

    if (recordType == gameSaveRecordType) {
      record.data.setStringField('sha1', actual);
      final saveTime = local.modTime ?? DateTime.now();
      record.data.setDateField('modifiedDate', appleReferenceTime(saveTime));
    }

    record.data.setFile(FileReference(
      identifier: fileId,
      sha1Hash: actual,
      remoteIdentifier: uploaded.pathLower,
      versionIdentifier: uploaded.rev,
      size: localSize,
    ));
    if (record.gameName.isEmpty) record.gameName = gameName;
    await _uploadRecord(record);
    state[key] = SyncState(actual, actual);
  }

  Future<void> _downloadFile(
    Store store,
    _RemoteRecord record,
    FileReference remote,
    String recordType,
    String localName,
    String key,
  ) async {
    final remotePath =
        _downloadTargetPath(recordType, record.data.identifier, remote);
    final stream =
        await client.downloadStream(remotePath, rev: remote.versionIdentifier);
    final temp = await _spoolToTemp(stream, remote.sha1Hash, remotePath);
    try {
      await store.write(
        localName,
        temp.openRead(),
        temp.lengthSync(),
        record.file?.clientTime ?? DateTime.now(),
      );
      state[key] = SyncState(remote.sha1Hash, remote.sha1Hash);
    } finally {
      await temp.delete().catchError((_) => temp);
    }
  }

  Future<File> _spoolToTemp(
      Stream<List<int>> stream, String expectedSha1, String label) async {
    final temp = File(
        '${Directory.systemTemp.path}/savesync-${DateTime.now().microsecondsSinceEpoch}');
    final sink = temp.openWrite();
    final digestOut = _DigestOut();
    final hasher = sha1.startChunkedConversion(digestOut);
    try {
      await for (final chunk in stream) {
        hasher.add(chunk);
        sink.add(chunk);
      }
      await sink.close();
      hasher.close();
      final actual = digestOut.value.toString();
      if (actual.toLowerCase() != expectedSha1.toLowerCase()) {
        throw StateError('Delta attachment $label failed SHA-1 check');
      }
      return temp;
    } catch (e) {
      await sink.close().catchError((_) {});
      await temp.delete().catchError((_) => temp);
      rethrow;
    }
  }

  Future<bool> _preserveLocal(Store store, Entry local, String hash) async {
    final conflict = store.conflictPath(local.path, hash);
    if (await _existsLocal(store, conflict)) return true;
    try {
      final stream = await store.open(local.path);
      await store.write(
          conflict, stream, local.size, local.modTime ?? DateTime.now());
      return true;
    } catch (e) {
      debugPrint('Could not preserve local conflict $conflict: $e');
      return false;
    }
  }

  Future<bool> _existsLocal(Store store, String name) async {
    try {
      final s = await store.open(name);
      await s.drain<void>();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _preserveRemote(
      _RemoteRecord record, FileReference remote) async {
    if (remote.versionIdentifier?.isEmpty ?? true) return false;

    final remotePath =
        _downloadTargetPath(record.data.type, record.data.identifier, remote);
    final conflict = _conflictPath(remotePath, remote.sha1Hash);

    try {
      // Cheap existence check: attempt to list the conflict path.
      final stream = await client
          .downloadStream(conflict, rev: remote.versionIdentifier)
          .catchError((_) => const Stream<List<int>>.empty());
      // If we got here without throwing, check if we actually have data:
      // Dropbox returns 200 for a HEAD-like call only if the revision
      // path exists, so a non-empty stream means the file is there.
      // We're conservative: always try to preserve.
      await stream.drain<void>();
    } catch (_) {
      // Fall through — will attempt to upload below.
    }

    try {
      final stream = await client.downloadStream(remotePath,
          rev: remote.versionIdentifier);
      final temp = await _spoolToTemp(stream, remote.sha1Hash, remotePath);
      try {
        await client.uploadStream(
          conflict,
          temp.openRead(),
          temp.lengthSync(),
          UploadOptions(mode: const WriteMode(tag: 'add')),
        );
        return true;
      } finally {
        await temp.delete().catchError((_) => temp);
      }
    } catch (e) {
      debugPrint('Could not preserve remote conflict $conflict: $e');
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Remote Harmony records
  // ---------------------------------------------------------------------------
  Future<List<_RemoteRecord>> _remoteRecords() async {
    await client.ensureFolder(dropboxRoot);

    templateId = await client.ensureHarmonyTemplate(_harmonyPropertyNames);

    final files = await client.listWithProperties(dropboxRoot, templateId);

    cancel?.throwIfCancelled();

    // Phase 1: cheap local filtering.
    final candidates = <_RecordCandidate>[];
    for (final file in files) {
      final metadata = _propertyValues(file.propertyGroups, templateId);

      // Attachments declare a relationship; they are never records.
      final relationship = metadata[_metadataRelationship] ?? '';
      if (relationship.isNotEmpty) continue;

      // Harmony JSON records are tiny.
      if (file.size > 2 * 1024 * 1024) continue;

      final recordType = metadata[_metadataRecordType];
      final fromMetadata = recordType != null && recordType.isNotEmpty;
      if (fromMetadata &&
          recordType != gameRecordType &&
          recordType != gameCollectionType &&
          recordType != gameSaveRecordType) {
        continue;
      }
      if (!fromMetadata && !_isCandidateHarmonyFile(file)) continue;

      candidates.add(_RecordCandidate(file, metadata, fromMetadata));
    }

    // Phase 2: fetch bodies with bounded concurrency.
    final pool = Pool(6);
    final decoded = await Future.wait(
      candidates.map((c) => pool.withResource(() => _fetchRecord(c))),
    );
    await pool.close();

    return decoded.whereType<_RemoteRecord>().toList();
  }

  Future<_RemoteRecord?> _fetchRecord(_RecordCandidate c) async {
    cancel?.throwIfCancelled();
    try {
      final stream =
          await client.downloadStream(c.file.pathDisplay, rev: c.file.rev);
      final bytes = await _collect(stream);
      if (!c.fromMetadata && !_isJson(bytes)) return null;

      final record = LocalRecord.fromJson(
          jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);

      if (c.fromMetadata) {
        if (record.type != c.metadata[_metadataRecordType] ||
            record.identifier != c.metadata[_metadataRecordIdentifier]) {
          throw StateError('metadata mismatch for ${c.file.pathDisplay}');
        }
      } else {
        if (record.type != gameRecordType &&
            record.type != gameCollectionType &&
            record.type != gameSaveRecordType) {
          return null;
        }
        if (p.basename(c.file.pathDisplay) !=
            '${record.type}-${record.identifier}') {
          return null;
        }
      }

      String gameId = '';
      if (record.type == gameSaveRecordType) {
        final rel = record.relationships['game'] as Map?;
        if (rel == null ||
            rel['type'] != gameRecordType ||
            (rel['identifier'] as String? ?? '').isEmpty) {
          throw StateError(
              'GameSave ${c.file.pathDisplay} has an invalid game relationship');
        }
        gameId = rel['identifier'] as String;
      }

      final name = c.metadata[_metadataLocalizedName] ??
          c.metadata['gameName'] ??
          record.gameName();
      return _RemoteRecord(
        file: c.file,
        metadata: c.metadata,
        data: record,
        gameName: name,
        gameId: gameId,
      );
    } catch (_) {
      if (!c.fromMetadata) return null;
      rethrow;
    }
  }

  Future<void> _uploadRecord(_RemoteRecord record) async {
    if (record.metadata[_metadataLocked] == 'true') {
      throw StateError('Delta record ${record.data.identifier} is locked');
    }
    record.data.refreshSha1Hash();
    final metadata = Map<String, String>.from(record.metadata);
    metadata[_metadataRecordType] = record.data.type;
    metadata[_metadataRecordIdentifier] = record.data.identifier;
    metadata[_metadataSHA1] = record.data.sha1Hash!;
    metadata[_metadataAuthor] = 'Delta Save Sync';
    var localized = record.data.gameName();
    if (localized.isEmpty) localized = record.gameName;
    metadata[_metadataLocalizedName] = localized;
    if (record.data.type == gameSaveRecordType) {
      metadata['gameID'] =
          record.gameId.isNotEmpty ? record.gameId : record.data.identifier;
      metadata['gameName'] = localized;
    }

    if (record.metadata[_metadataLocked] != 'true' &&
        (record.file?.rev.isNotEmpty ?? false)) {
      metadata[_metadataPreviousVersion] = record.file!.rev;
      final prevTime = record.file!.clientTime ?? DateTime.now();
      metadata[_metadataPreviousDate] = appleReferenceTime(prevTime).toString();
    }

    String remotePath;
    UploadOptions options;
    if (record.file != null && record.file!.pathDisplay.isNotEmpty) {
      remotePath = record.file!.pathDisplay;
      options = UploadOptions(
        mode: WriteMode(tag: 'update', rev: record.file!.rev),
        clientTime: DateTime.now(),
        strictConflict: true,
      );
    } else {
      remotePath =
          '${DropboxClient.cleanPath(dropboxRoot)}/${record.data.type}-${record.data.identifier}';
      options = UploadOptions(
        mode: const WriteMode(tag: 'add'),
        clientTime: DateTime.now(),
        strictConflict: true,
      );
    }
    options.propertyGroups = [
      PropertyGroup(
        templateId: templateId,
        fields: metadata.entries
            .map((e) => PropertyField(name: e.key, value: e.value))
            .toList(),
      ),
    ];
    final body = utf8.encode(jsonEncode(record.data.toJson()));
    final uploaded = await client.uploadStream(
      remotePath,
      Stream.value(body),
      body.length,
      options,
    );
    record.file = uploaded;
    record.metadata = metadata;
  }

  // ---------------------------------------------------------------------------
  // Matching helpers
  // ---------------------------------------------------------------------------
  Entry? _matchLocalRom(
    String name,
    _RemoteRecord game,
    Map<String, List<Entry>> byName,
    List<Entry> entries,
    Map<String, String> hashes,
  ) {
    final byHash = _findRomByHash(entries, hashes, game.data.identifier);
    if (byHash != null) return byHash;
    final remote = game.data.file(gameRomFileId);
    if (remote != null && remote.sha1Hash.isNotEmpty) {
      return _findRomByHash(entries, hashes, remote.sha1Hash);
    }
    if (_isSha1(game.data.identifier)) return null;
    final candidates = byName[p.basename(name).toLowerCase()];
    if (candidates != null && candidates.length == 1) return candidates.first;
    if (candidates != null && candidates.length > 1) {
      throw StateError('multiple local ROMs match Delta filename "$name"');
    }
    return null;
  }

  Entry? _findRomByHash(
      List<Entry> entries, Map<String, String> hashes, String expected) {
    if (expected.isEmpty) return null;
    Entry? match;
    for (final e in entries) {
      if (hashes[e.path]?.toLowerCase() == expected.toLowerCase()) {
        if (match != null) {
          throw StateError('multiple local ROMs match SHA-1 $expected');
        }
        match = e;
      }
    }
    return match;
  }

  Entry? _findSave(String name, Map<String, List<Entry>> byStem) {
    final stem = p.basenameWithoutExtension(name).toLowerCase();
    final candidates = byStem[stem];
    if (candidates != null && candidates.length == 1) return candidates.first;
    if (candidates != null && candidates.length > 1) {
      throw StateError('multiple local saves match game "$name"');
    }
    return null;
  }

  /// Builds `<sanitized-name>.<sha1>.nds`, matching Delta’s convention and the
  /// `<name>.<id>.nds` pattern the user asked for.
  static String desiredRomFilename(
      String identifier, String name, Set<String> used) {
    final safe = _sanitizeName(name.trim().isEmpty ? 'Game' : name.trim());
    var candidate = '$safe.$identifier.nds';
    if (!used.contains(candidate.toLowerCase())) return candidate;

    for (var i = 2; ; i++) {
      final alt = '$safe ($i).$identifier.nds';
      if (!used.contains(alt.toLowerCase())) return alt;
    }
  }

  /// Filesystem-safe: keep alphanumerics, spaces, dashes, underscores.
  static String _sanitizeName(String name) {
    final cleaned = name.replaceAll(RegExp(r'[^A-Za-z0-9 _\-]'), '_').trim();
    return cleaned.isEmpty ? 'Game' : cleaned;
  }

  /// Exposed for unit tests.
  static bool isSha1(String v) =>
      v.length == 40 && RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(v);

  // ---------------------------------------------------------------------------
  // Delta path conventions
  // ---------------------------------------------------------------------------
  static String _attachmentPath(
      String type, String id, String fileId, FileReference? remote) {
    if (remote?.remoteIdentifier != null &&
        remote!.remoteIdentifier!.isNotEmpty) {
      return remote.remoteIdentifier!;
    }
    final root = '/Delta Emulator';
    switch (type) {
      case gameRecordType:
        return '$root/Game-$id-game';
      case gameSaveRecordType:
        return '$root/GameSave-$id-gameSave';
      default:
        return '$root/$type-$id-${fileId.isEmpty ? "file" : fileId}';
    }
  }

  static String _downloadTargetPath(
      String type, String id, FileReference remote) {
    if (remote.remoteIdentifier != null &&
        remote.remoteIdentifier!.isNotEmpty) {
      return remote.remoteIdentifier!;
    }
    final root = '/Delta Emulator';
    switch (type) {
      case gameRecordType:
        return '$root/Game-$id-game';
      case gameSaveRecordType:
        return '$root/GameSave-$id-gameSave';
      default:
        return '$root/$type-$id-${remote.identifier}';
    }
  }

  static String _conflictPath(String original, String hash) {
    final ext = p.posix.extension(original);
    final base = ext.isEmpty
        ? original
        : original.substring(0, original.length - ext.length);
    final dir = p.posix.dirname(original);
    final name = p.posix.basename(base);
    return p.posix
        .join(dir, '_conflicts', '$name.${hash.substring(0, 10)}$ext');
  }

  // ---------------------------------------------------------------------------
  // Small helpers
  // ---------------------------------------------------------------------------
  static bool _isSha1(String v) =>
      v.length == 40 && RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(v);

  static bool _isJson(List<int> bytes) {
    try {
      jsonDecode(utf8.decode(bytes));
      return true;
    } catch (_) {
      return false;
    }
  }

  static bool _isCandidateHarmonyFile(DropboxFileMetadata f) {
    final base = p.basename(f.pathDisplay).toLowerCase();
    return base.startsWith('game-') ||
        base.startsWith('gamesave-') ||
        base.startsWith('gamecollection-');
  }

  static Map<String, String> _propertyValues(
      List<PropertyGroup> groups, String templateId) {
    final map = <String, String>{};
    for (final g in groups) {
      if (g.templateId != templateId) continue;
      for (final f in g.fields) {
        map[f.name] = f.value;
      }
    }
    return map;
  }

  static _RemoteRecord _preferSave(_RemoteRecord? a, _RemoteRecord b) {
    if (a == null) return b;
    final da = a.data.record['modifiedDate'] as num? ?? 0;
    final db = b.data.record['modifiedDate'] as num? ?? 0;
    return db > da ? b : a;
  }

  Future<List<Entry>> _sorted(Store store) async {
    final entries = await store.list();
    entries.sort((a, b) => a.path.compareTo(b.path));
    return entries;
  }

  static void _add(DeltaResult target, DeltaResult r) {
    target.copied += r.copied;
    target.skipped += r.skipped;
    target.conflicts += r.conflicts;
  }

  static Future<List<int>> _collect(Stream<List<int>> s) async {
    final b = BytesBuilder(copy: false);
    await for (final c in s) {
      b.add(c);
    }
    return b.takeBytes();
  }
}

class _RemoteRecord {
  DropboxFileMetadata? file;
  Map<String, String> metadata;
  LocalRecord data;
  String gameName;
  String gameId;

  _RemoteRecord({
    this.file,
    Map<String, String>? metadata,
    required this.data,
    this.gameName = '',
    this.gameId = '',
  }) : metadata = metadata ?? {};
}

class _RecordCandidate {
  final DropboxFileMetadata file;
  final Map<String, String> metadata;
  final bool fromMetadata;
  _RecordCandidate(this.file, this.metadata, this.fromMetadata);
}

class _DigestOut implements Sink<Digest> {
  Digest? _value;
  Digest get value => _value!;
  @override
  void add(Digest data) => _value = data;
  @override
  void close() {}
}

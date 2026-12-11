import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';

const gameRecordType = 'Game';
const gameSaveRecordType = 'GameSave';
const gameCollectionType = 'GameCollection';
const gameRomFileId = 'game';
const gameSaveFileId = 'gameSave';
const dsGameType = 'ds';
const dsCollectionIdentifier = 'com.rileytestut.delta.game.ds';

// Base64-encoded NSKeyedArchiver payload whose archive contains
// "com.rileytestut.delta.game.ds". Byte-for-byte identical to what Delta
// writes into record.type; Delta round-trips records through this blob.
const _dsTypeArchive =
    'YnBsaXN0MDDUAQIDBAUGBwpYJHZlcnNpb25ZJGFyY2hpdmVyVCR0b3BYJG9iamVjdHMS'
    'AAGGoF8QD05TS2V5ZWRBcmNoaXZlctEICVRyb290gAGiCwxVJG51bGxfEB1jb20ucmls'
    'ZXl0ZXN0dXQuZGVsdGEuZ2FtZS5kcwgRGiQpMjdJTFFTVlwAAAAAAAABAQAAAAAAAAAN'
    'AAAAAAAAAAAAAAAAAAAAfA==';

class FileReference {
  String identifier;
  String sha1Hash;
  String? remoteIdentifier;
  String? versionIdentifier;
  int size;

  FileReference({
    required this.identifier,
    this.sha1Hash = '',
    this.remoteIdentifier,
    this.versionIdentifier,
    this.size = 0,
  });

  Map<String, dynamic> toJson() => {
        'identifier': identifier,
        if (sha1Hash.isNotEmpty) 'sha1Hash': sha1Hash,
        if (remoteIdentifier != null) 'remoteIdentifier': remoteIdentifier,
        if (versionIdentifier != null) 'versionIdentifier': versionIdentifier,
        if (size > 0) 'size': size,
      };

  factory FileReference.fromJson(Map<String, dynamic> j) => FileReference(
        identifier: j['identifier'] as String,
        sha1Hash: j['sha1Hash'] as String? ?? '',
        remoteIdentifier: j['remoteIdentifier'] as String?,
        versionIdentifier: j['versionIdentifier'] as String?,
        size: (j['size'] as num?)?.toInt() ?? 0,
      );
}

class LocalRecord {
  String type;
  String identifier;
  Map<String, dynamic> record;
  List<FileReference> files;
  Map<String, dynamic> relationships;
  String? sha1Hash;

  /// All top-level fields not covered by the known fields above, preserved
  /// so unknown Delta additions survive a read/write cycle.
  final Map<String, dynamic> extra;

  LocalRecord({
    required this.type,
    required this.identifier,
    required this.record,
    this.files = const [],
    this.relationships = const {},
    this.sha1Hash,
    Map<String, dynamic>? extra,
  }) : extra = extra ?? {};

  factory LocalRecord.fromJson(Map<String, dynamic> j) {
    final known = {'type', 'identifier', 'record', 'files', 'relationships', 'sha1Hash'};
    final extra = <String, dynamic>{};
    for (final e in j.entries) {
      if (!known.contains(e.key)) extra[e.key] = e.value;
    }
    return LocalRecord(
      type: j['type'] as String? ?? '',
      identifier: j['identifier'] as String? ?? '',
      record: Map<String, dynamic>.from(j['record'] as Map? ?? {}),
      files: (j['files'] as List? ?? [])
          .map((f) => FileReference.fromJson(Map<String, dynamic>.from(f as Map)))
          .toList(),
      relationships: Map<String, dynamic>.from(j['relationships'] as Map? ?? {}),
      sha1Hash: j['sha1Hash'] as String?,
      extra: extra,
    );
  }

  Map<String, dynamic> toJson({bool includeSha1 = true}) => {
        'type': type,
        'identifier': identifier,
        'record': record,
        'files': files.map((f) => f.toJson()).toList(),
        'relationships': relationships,
        if (includeSha1 && sha1Hash != null) 'sha1Hash': sha1Hash,
        ...extra,
      };

  FileReference? file(String id) {
    for (final f in files) {
      if (f.identifier == id) return f;
    }
    return null;
  }

  void setFile(FileReference ref) {
    files.removeWhere((f) => f.identifier == ref.identifier);
    files.add(ref);
  }

  String stringField(String key) => (record[key] as String?) ?? '';

  void setStringField(String key, String value) => record[key] = value;

  void setDateField(String key, num value) => record[key] = value;

  String gameName() {
    final name = record['name'] as String?;
    if (name != null && name.isNotEmpty) return name;
    final filename = record['filename'] as String?;
    if (filename != null && filename.isNotEmpty) {
      return filename.replaceAll(RegExp(r'\.[^.]+$'), '');
    }
    return '';
  }

  bool isDsGame() {
    // Accept "ds" and reverse-DNS identifiers ending in ".ds" such as
    // "com.rileytestut.delta.game.ds", which is what Delta actually writes.
    final t = (record['type'] as String? ?? '').toLowerCase();
    if (t == 'ds' || t.endsWith('.ds')) return true;

    // Fall back to the ROM filename for legacy records that carry no type.
    final filename = (record['filename'] as String? ?? '').toLowerCase();
    return filename.endsWith('.nds');
  }

  /// Canonical JSON: keys sorted recursively, compact, no HTML escaping.
  /// This matches the way Delta / Harmony computes the record SHA-1.
  static String canonicalJson(dynamic value) {
    if (value is Map) {
      final keys = value.keys.map((k) => k.toString()).toList()..sort();
      final parts = <String>[];
      for (final k in keys) {
        parts.add('${jsonEncode(k)}:${canonicalJson(value[k])}');
      }
      return '{${parts.join(',')}}';
    }
    if (value is List) {
      return '[${value.map(canonicalJson).join(',')}]';
    }
    return jsonEncode(value);
  }

  String computeSha1Hash() {
    final data = canonicalJson(toJson(includeSha1: false));
    return sha1.convert(utf8.encode(data)).toString();
  }

  void refreshSha1Hash() {
    sha1Hash = computeSha1Hash();
  }
}

/// Apple reference date: seconds since 2001-01-01T00:00:00Z.
num appleReferenceTime(DateTime t) {
  final dur = t.toUtc().difference(DateTime.utc(2001));
  return dur.inMicroseconds / 1e6;
}

DateTime fromAppleReferenceTime(num seconds) =>
    DateTime.utc(2001).add(Duration(milliseconds: (seconds * 1000).round()));

String newUuid() {
  final r = Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  String h(int x) => x.toRadixString(16).padLeft(2, '0');
  return '${b.sublist(0, 4).map(h).join()}-'
      '${b.sublist(4, 6).map(h).join()}-'
      '${b.sublist(6, 8).map(h).join()}-'
      '${b.sublist(8, 10).map(h).join()}-'
      '${b.sublist(10).map(h).join()}';
}

LocalRecord newDsGameRecord(String sha1Identifier, String name) => LocalRecord(
      type: gameRecordType,
      identifier: sha1Identifier,
      record: {
        'type': _dsTypeArchive,
        'name': name,
        'filename': '$sha1Identifier.nds',
        'isFavorite': false,
      },
      files: [
        FileReference(identifier: gameRomFileId, sha1Hash: sha1Identifier),
      ],
      relationships: {
        'gameCollection': {
          'type': gameCollectionType,
          'identifier': dsCollectionIdentifier,
        },
      },
    );

LocalRecord newDsGameCollectionRecord() => LocalRecord(
      type: gameCollectionType,
      identifier: dsCollectionIdentifier,
      record: {'index': 2004},
    );

LocalRecord newGameSaveRecord(
  String gameId,
  DateTime modified,
  String saveSha1,
  FileReference saveFile,
) =>
    LocalRecord(
      type: gameSaveRecordType,
      identifier: newUuid(),
      record: {
        'modifiedDate': appleReferenceTime(modified),
        'sha1': saveSha1,
      },
      files: [saveFile],
      relationships: {
        'game': {'type': gameRecordType, 'identifier': gameId},
      },
    );
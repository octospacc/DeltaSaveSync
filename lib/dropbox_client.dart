import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

const _apiBase = 'https://api.dropboxapi.com/2';
const _contentBase = 'https://content.dropboxapi.com/2';
const _chunkSize = 8 << 20;

class DropboxFileMetadata {
  final String tag;
  final String id;
  final String name;
  final String pathDisplay;
  final String pathLower;
  final String rev;
  final int size;
  final DateTime? clientTime;
  final String contentHash;
  final List<PropertyGroup> propertyGroups;
  final bool isDeleted;

  DropboxFileMetadata({
    required this.tag,
    required this.id,
    required this.name,
    required this.pathDisplay,
    required this.pathLower,
    required this.rev,
    required this.size,
    this.clientTime,
    required this.contentHash,
    this.propertyGroups = const [],
    this.isDeleted = false,
  });

  factory DropboxFileMetadata.fromJson(Map<String, dynamic> j) =>
      DropboxFileMetadata(
        tag: j['.tag'] as String? ?? '',
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        pathDisplay: j['path_display'] as String? ?? '',
        pathLower: j['path_lower'] as String? ?? '',
        rev: j['rev'] as String? ?? '',
        size: (j['size'] as num?)?.toInt() ?? 0,
        clientTime: j['client_modified'] != null
            ? DateTime.tryParse(j['client_modified'] as String)
            : null,
        contentHash: j['content_hash'] as String? ?? '',
        propertyGroups: (j['property_groups'] as List? ?? [])
            .map((g) =>
                PropertyGroup.fromJson(Map<String, dynamic>.from(g as Map)))
            .toList(),
        isDeleted: j['is_deleted'] as bool? ?? false,
      );
}

class PropertyGroup {
  final String templateId;
  final List<PropertyField> fields;
  const PropertyGroup({required this.templateId, required this.fields});

  factory PropertyGroup.fromJson(Map<String, dynamic> j) => PropertyGroup(
        templateId: j['template_id'] as String,
        fields: (j['fields'] as List? ?? [])
            .map((f) =>
                PropertyField.fromJson(Map<String, dynamic>.from(f as Map)))
            .toList(),
      );

  Map<String, dynamic> toJson() => {
        'template_id': templateId,
        'fields': fields.map((f) => f.toJson()).toList(),
      };
}

class PropertyField {
  final String name;
  final String value;
  const PropertyField({required this.name, required this.value});

  factory PropertyField.fromJson(Map<String, dynamic> j) =>
      PropertyField(name: j['name'] as String, value: j['value'] as String);

  Map<String, dynamic> toJson() => {'name': name, 'value': value};
}

class WriteMode {
  final String tag;
  final String? rev;
  const WriteMode({required this.tag, this.rev});

  Map<String, dynamic> toJson() => {
        '.tag': tag,
        if (tag == 'update') 'update': rev,
      };
}

class UploadOptions {
  WriteMode mode;
  DateTime? clientTime;
  List<PropertyGroup> propertyGroups;
  bool strictConflict;
  String? contentHash;

  UploadOptions({
    this.mode = const WriteMode(tag: 'overwrite'),
    this.clientTime,
    this.propertyGroups = const [],
    this.strictConflict = false,
    this.contentHash,
  });
}

class DropboxClient {
  final String token;
  final http.Client _http;

  DropboxClient(this.token, {http.Client? httpClient})
      : _http = httpClient ?? http.Client();

  Map<String, String> get _auth => {'Authorization': 'Bearer $token'};

  // ---------------------------------------------------------------------------
  // Content hash (Dropbox style: SHA-256 of concatenated block SHA-256s)
  // ---------------------------------------------------------------------------
  static Future<String> contentHashOfStream(Stream<List<int>> stream) async {
    final whole = _BytesBuilder();
    final block = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      block.add(chunk);
      while (block.length >= 4 << 20) {
        final data = block.takeBytes();
        final first = data.sublist(0, 4 << 20);
        final rest = data.sublist(4 << 20);
        whole.add(sha256.convert(first).bytes);
        block.add(rest);
      }
    }
    if (block.length > 0) whole.add(sha256.convert(block.takeBytes()).bytes);
    return sha256.convert(whole.takeBytes()).toString();
  }

  // ---------------------------------------------------------------------------
  // List folder
  // ---------------------------------------------------------------------------
  Future<List<DropboxFileMetadata>> listFolder(String root) async {
    root = cleanPath(root);
    final body = jsonEncode({'path': root, 'recursive': true});
    final files = <DropboxFileMetadata>[];
    String? cursor;
    while (true) {
      final url = cursor == null
          ? '$_apiBase/files/list_folder'
          : '$_apiBase/files/list_folder/continue';
      final reqBody = cursor == null ? body : jsonEncode({'cursor': cursor});
      final res = await _postJson(url, reqBody);
      for (final e in (res['entries'] as List? ?? [])) {
        final m =
            DropboxFileMetadata.fromJson(Map<String, dynamic>.from(e as Map));
        if (m.tag == 'file' && !m.isDeleted) files.add(m);
      }
      if (res['has_more'] != true) break;
      cursor = res['cursor'] as String?;
      if (cursor == null || cursor.isEmpty) break;
    }
    return files;
  }

  Future<List<DropboxFileMetadata>> listWithProperties(
      String root, String templateId) async {
    root = cleanPath(root);
    final request = <String, dynamic>{
      'path': root,
      'recursive': true,
      'include_deleted': false,
    };
    if (templateId.isNotEmpty) {
      request['include_property_groups'] = {
        '.tag': 'filter_some',
        'filter_some': [templateId],
      };
    }
    final body = jsonEncode(request);
    final files = <DropboxFileMetadata>[];
    String? cursor;
    while (true) {
      final url = cursor == null
          ? '$_apiBase/files/list_folder'
          : '$_apiBase/files/list_folder/continue';
      final reqBody = cursor == null ? body : jsonEncode({'cursor': cursor});
      final res = await _postJson(url, reqBody);
      for (final e in (res['entries'] as List? ?? [])) {
        final m =
            DropboxFileMetadata.fromJson(Map<String, dynamic>.from(e as Map));
        if (m.tag == 'file' && !m.isDeleted && m.pathDisplay.isNotEmpty) {
          files.add(m);
        }
      }
      if (res['has_more'] != true) break;
      cursor = res['cursor'] as String?;
    }
    return files;
  }

  // ---------------------------------------------------------------------------
  // Download
  // ---------------------------------------------------------------------------
  Future<Stream<List<int>>> downloadStream(String remotePath,
      {String? rev}) async {
    final target =
        rev != null && rev.isNotEmpty ? 'rev:$rev' : cleanPath(remotePath);
    final arg = _apiArg({'path': target});
    final req =
        http.Request('POST', Uri.parse('$_contentBase/files/download'));
    req.headers.addAll(_auth);
    req.headers['Dropbox-API-Arg'] = arg;
    final res = await _http.send(req);
    if (res.statusCode != 200) {
      throw await _responseError('Dropbox download', res);
    }
    return res.stream;
  }

  // ---------------------------------------------------------------------------
  // Upload (small + session)
  // ---------------------------------------------------------------------------
  Future<DropboxFileMetadata> uploadStream(
    String remotePath,
    Stream<List<int>> source,
    int size,
    UploadOptions options,
  ) async {
    if (size <= _chunkSize) {
      return _uploadSmall(remotePath, source, options);
    }
    return _uploadSession(remotePath, source, options);
  }

  Future<DropboxFileMetadata> _uploadSmall(
      String remotePath, Stream<List<int>> source, UploadOptions options) async {
    final data = await _collect(source);
    final req = http.Request('POST', Uri.parse('$_contentBase/files/upload'));
    req.headers.addAll(_auth);
    req.headers['Content-Type'] = 'application/octet-stream';
    req.headers['Dropbox-API-Arg'] = _apiArg(_uploadArg(remotePath, options));
    req.bodyBytes = data;
    final res = await http.Response.fromStream(await _http.send(req));
    if (res.statusCode != 200) throw _errorFromResponse('Dropbox upload', res);
    return DropboxFileMetadata.fromJson(
        jsonDecode(res.body) as Map<String, dynamic>);
  }

  /// Streams the source in 8 MiB chunks. Uses `upload_session/start` for the
  /// first chunk, `append_v2` for subsequent ones, and `finish` for commit.
  Future<DropboxFileMetadata> _uploadSession(
    String remotePath,
    Stream<List<int>> source,
    UploadOptions options,
  ) async {
    final buffer = BytesBuilder(copy: false);
    String? sessionId;
    var offset = 0;

    await for (final chunk in source) {
      buffer.add(chunk);
      while (buffer.length >= _chunkSize) {
        final all = buffer.takeBytes();
        final slice = all.sublist(0, _chunkSize);
        final rest = all.sublist(_chunkSize);
        if (sessionId == null) {
          sessionId = await _startSession(slice);
        } else {
          await _appendSession(sessionId, offset, slice);
        }
        offset += slice.length;
        buffer.add(rest);
      }
    }
    if (buffer.length > 0) {
      final slice = buffer.takeBytes();
      if (sessionId == null) {
        sessionId = await _startSession(slice);
      } else {
        await _appendSession(sessionId, offset, slice);
      }
      offset += slice.length;
    }
    if (sessionId == null) {
      // Empty stream — treat as zero-byte upload.
      return _uploadSmall(remotePath, const Stream.empty(), options);
    }
    return _finishSession(sessionId, offset, remotePath, options);
  }

  Future<String> _startSession(List<int> data) async {
    final req = http.Request(
        'POST', Uri.parse('$_contentBase/files/upload_session/start'));
    req.headers.addAll(_auth);
    req.headers['Content-Type'] = 'application/octet-stream';
    req.headers['Dropbox-API-Arg'] = '{"close":false}';
    req.bodyBytes = data;
    final res = await http.Response.fromStream(await _http.send(req));
    if (res.statusCode != 200) throw _errorFromResponse('start session', res);
    return (jsonDecode(res.body) as Map)['session_id'] as String;
  }

  Future<void> _appendSession(
      String sessionId, int offset, List<int> data) async {
    final arg = _apiArg({
      'cursor': {'session_id': sessionId, 'offset': offset},
      'close': false,
    });
    final req = http.Request('POST',
        Uri.parse('$_contentBase/files/upload_session/append_v2'));
    req.headers.addAll(_auth);
    req.headers['Content-Type'] = 'application/octet-stream';
    req.headers['Dropbox-API-Arg'] = arg;
    req.bodyBytes = data;
    final res = await http.Response.fromStream(await _http.send(req));
    if (res.statusCode != 200) throw _errorFromResponse('append session', res);
  }

  Future<DropboxFileMetadata> _finishSession(String sessionId, int offset,
      String remotePath, UploadOptions options) async {
    final arg = _apiArg({
      'cursor': {'session_id': sessionId, 'offset': offset},
      'commit': _uploadArg(remotePath, options),
    });
    final req = http.Request(
        'POST', Uri.parse('$_contentBase/files/upload_session/finish'));
    req.headers.addAll(_auth);
    req.headers['Content-Type'] = 'application/octet-stream';
    req.headers['Dropbox-API-Arg'] = arg;
    final res = await http.Response.fromStream(await _http.send(req));
    if (res.statusCode != 200) throw _errorFromResponse('finish session', res);
    return DropboxFileMetadata.fromJson(
        jsonDecode(res.body) as Map<String, dynamic>);
  }

  // ---------------------------------------------------------------------------
  // Folders / templates
  // ---------------------------------------------------------------------------
  Future<void> ensureFolder(String folder) async {
    folder = cleanPath(folder);
    if (folder.isEmpty) return;
    try {
      await _postJson(
          '$_apiBase/files/create_folder_v2', jsonEncode({'path': folder}));
    } catch (e) {
      if (!e.toString().contains('path/conflict/folder')) rethrow;
    }
  }

  Future<String> ensureHarmonyTemplate(List<String> fieldNames) async {
    final listed = await _postJson(
        '$_apiBase/file_properties/templates/list_for_user', '{}');
    final ids = (listed['template_ids'] as List? ?? []).cast<String>();
    String? templateId;
    Map<String, dynamic>? template;
    for (final id in ids) {
      final candidate = await _postJson(
          '$_apiBase/file_properties/templates/get_for_user',
          jsonEncode({'template_id': id}));
      if (candidate['name'] == 'Harmony') {
        templateId = id;
        template = candidate;
        break;
      }
    }
    if (templateId == null) {
      final fields = fieldNames
          .map((n) => {
                'name': n,
                'description': n,
                'type': {'.tag': 'string'},
              })
          .toList();
      final created = await _postJson(
          '$_apiBase/file_properties/templates/add_for_user',
          jsonEncode({
            'name': 'Harmony',
            'description': 'Harmony sync metadata',
            'fields': fields,
          }));
      return created['template_id'] as String;
    }
    final existing = (template!['fields'] as List? ?? [])
        .map((f) => (f as Map)['name'] as String)
        .toSet();
    final missing = fieldNames
        .where((n) => !existing.contains(n))
        .map((n) => {
              'name': n,
              'description': n,
              'type': {'.tag': 'string'},
            })
        .toList();
    if (missing.isNotEmpty) {
      if (existing.length + missing.length > 32) {
        throw StateError('Harmony template has no room for required fields');
      }
      await _postJson(
          '$_apiBase/file_properties/templates/update_for_user',
          jsonEncode({'template_id': templateId, 'add_fields': missing}));
    }
    return templateId;
  }

  // ---------------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------------
  Map<String, dynamic> _uploadArg(String remotePath, UploadOptions o) {
    final arg = <String, dynamic>{
      'path': cleanPath(remotePath),
      'mode': o.mode.toJson(),
      'autorename': false,
      'mute': true,
      'client_modified':
          (o.clientTime ?? DateTime.now()).toUtc().toIso8601String(),
    };
    if (o.propertyGroups.isNotEmpty) {
      arg['property_groups'] = o.propertyGroups.map((g) => g.toJson()).toList();
    }
    if (o.strictConflict) arg['strict_conflict'] = true;
    if (o.contentHash != null) arg['content_hash'] = o.contentHash;
    return arg;
  }

  Future<Map<String, dynamic>> _postJson(String url, String body) async {
    final res = await _http.post(
      Uri.parse(url),
      headers: {..._auth, 'Content-Type': 'application/json'},
      body: body,
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw _errorFromResponse('Dropbox API', res);
    }
    if (res.body.isEmpty) return {};
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<List<int>> _collect(Stream<List<int>> s) async {
    final b = BytesBuilder(copy: false);
    await for (final c in s) b.add(c);
    return b.takeBytes();
  }

  static String cleanPath(String value) {
    var v = value.trim().replaceAll('\\', '/');
    if (v.isEmpty || v == '/') return '';
    final parts = <String>[];
    for (final p in v.split('/')) {
      if (p.isEmpty || p == '.') continue;
      if (p == '..') {
        if (parts.isNotEmpty) parts.removeLast();
        continue;
      }
      parts.add(p);
    }
    return '/${parts.join('/')}';
  }

  static String _apiArg(Map<String, dynamic> value) {
    final encoded = jsonEncode(value);
    final out = StringBuffer();
    for (final r in encoded.runes) {
      if (r < 0x7f) {
        out.writeCharCode(r);
      } else if (r <= 0xffff) {
        out.write('\\u${r.toRadixString(16).padLeft(4, '0')}');
      } else {
        final r1 = 0xd800 + ((r - 0x10000) >> 10);
        final r2 = 0xdc00 + ((r - 0x10000) & 0x3ff);
        out.write('\\u${r1.toRadixString(16).padLeft(4, '0')}');
        out.write('\\u${r2.toRadixString(16).padLeft(4, '0')}');
      }
    }
    return out.toString();
  }

  static Exception _errorFromResponse(String action, http.Response res) {
    String? summary;
    try {
      final j = jsonDecode(res.body);
      summary = j['error_summary'] as String?;
    } catch (_) {}
    return Exception(
        '$action failed (${res.statusCode})${summary != null ? ': $summary' : ''}');
  }

  static Future<Exception> _responseError(
      String action, http.StreamedResponse res) async {
    final body = await res.stream.bytesToString();
    String? summary;
    try {
      summary = (jsonDecode(body) as Map)['error_summary'] as String?;
    } catch (_) {}
    return Exception(
        '$action failed (${res.statusCode})${summary != null ? ': $summary' : ''}');
  }
}

class _BytesBuilder {
  final BytesBuilder _b = BytesBuilder(copy: false);
  void add(List<int> data) => _b.add(data);
  List<int> takeBytes() => _b.takeBytes();
  int get length => _b.length;
}
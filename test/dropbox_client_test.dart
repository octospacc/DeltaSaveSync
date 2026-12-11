import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saves_sync/dropbox_client.dart';

void main() {
  group('DropboxClient.cleanPath', () {
    test('normalises and strips trailing slashes', () {
      expect(DropboxClient.cleanPath('/a/b/'), '/a/b');
      expect(DropboxClient.cleanPath('a/b'), '/a/b');
      expect(DropboxClient.cleanPath(''), '');
      expect(DropboxClient.cleanPath('/'), '');
    });

    test('resolves dot components', () {
      expect(DropboxClient.cleanPath('/a/./b'), '/a/b');
      expect(DropboxClient.cleanPath('/a/b/../c'), '/a/c');
    });

    test('converts backslashes to slashes', () {
      expect(DropboxClient.cleanPath('a\\b'), '/a/b');
    });
  });

  group('DropboxFileMetadata.fromJson', () {
    test('parses a standard file entry', () {
      final m = DropboxFileMetadata.fromJson({
        '.tag': 'file',
        'id': 'id:abc',
        'name': 'x',
        'path_display': '/Delta Emulator/x',
        'path_lower': '/delta emulator/x',
        'rev': 'rev1',
        'size': 100,
        'client_modified': '2026-01-02T03:04:05Z',
        'content_hash': 'abc',
        'property_groups': [
          {
            'template_id': 't1',
            'fields': [
              {'name': 'k', 'value': 'v'}
            ],
          }
        ],
      });
      expect(m.tag, 'file');
      expect(m.rev, 'rev1');
      expect(m.clientTime, DateTime.utc(2026, 1, 2, 3, 4, 5));
      expect(m.propertyGroups.first.fields.first.name, 'k');
    });
  });

  group('DropboxClient.listWithProperties', () {
    test('paginates via list_folder/continue', () async {
      var call = 0;
      final httpClient = MockClient((req) async {
        call++;
        if (call == 1) {
          return http.Response(
            jsonEncode({
              'entries': [
                {
                  '.tag': 'file',
                  'name': 'a',
                  'path_display': '/root/a',
                  'path_lower': '/root/a',
                  'rev': 'r1',
                  'size': 1,
                  'content_hash': 'h',
                }
              ],
              'cursor': 'c1',
              'has_more': true,
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'entries': [
              {
                '.tag': 'file',
                'name': 'b',
                'path_display': '/root/b',
                'path_lower': '/root/b',
                'rev': 'r2',
                'size': 2,
                'content_hash': 'h2',
              }
            ],
            'cursor': 'c2',
            'has_more': false,
          }),
          200,
        );
      });

      final client =
          DropboxClient('tok', httpClient: httpClient);
      final files =
          await client.listWithProperties('/root', 'template-1');
      expect(files.map((f) => f.name), ['a', 'b']);
    });
  });

  group('DropboxClient.listFolder', () {
    test('ignores deleted entries', () async {
      final httpClient = MockClient((req) async => http.Response(
            jsonEncode({
              'entries': [
                {
                  '.tag': 'file',
                  'name': 'live',
                  'path_display': '/root/live',
                  'path_lower': '/root/live',
                  'rev': 'r',
                  'size': 1,
                  'content_hash': 'h',
                },
                {
                  '.tag': 'file',
                  'name': 'gone',
                  'path_display': '/root/gone',
                  'path_lower': '/root/gone',
                  'rev': 'r',
                  'size': 1,
                  'content_hash': 'h',
                  'is_deleted': true,
                }
              ],
              'cursor': 'c',
              'has_more': false,
            }),
            200,
          ));
      final client = DropboxClient('tok', httpClient: httpClient);
      final files = await client.listFolder('/root');
      expect(files.map((f) => f.name), ['live']);
    });
  });
}
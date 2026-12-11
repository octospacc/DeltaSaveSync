import 'dart:typed_data';

const _footerSize = 40;
const _footerCookie = '|-DESMUME SAVE-|';
const _snipMarker = '|<--Snip above here';

/// Normalises a battery-save file for Delta Sync:
///   * strips a trailing DeSmuME footer if present
///   * trims DraStic .dsv padding down to the previous power of two
List<int> normalizeSave(List<int> data, {required String extension}) {
  if (extension.toLowerCase() != '.dsv') return data;

  // DeSmuME footer path.
  if (data.length >= _footerSize) {
    final cookieStart = data.length - _footerCookie.length;
    if (_bytesEqualAt(data, cookieStart, _footerCookie.codeUnits)) {
      final footerStart = data.length - _footerSize;
      final paddedSize = _leU32(data, footerStart + 4);
      if (paddedSize > 0 && paddedSize <= footerStart) {
        if (paddedSize == footerStart ||
            _bytesEqualAt(data, paddedSize, _snipMarker.codeUnits)) {
          return data.sublist(0, paddedSize);
        }
      }
      final searchStart = footerStart - 256 < 0 ? 0 : footerStart - 256;
      final idx =
          _indexOf(data, _snipMarker.codeUnits, searchStart, footerStart);
      if (idx >= 0) return data.sublist(0, searchStart + idx);
    }
  }

  // DraStic padding path: round down to the previous power of two.
  final pow2 = _floorPow2(data.length);
  if (pow2 >= 512 && pow2 < data.length) {
    return data.sublist(0, pow2);
  }

  return data;
}

/// Backwards-compatible alias for older call sites.
@Deprecated('Use normalizeSave(data, extension: …)')
List<int> normalizeDSV(List<int> data) =>
    normalizeSave(data, extension: '.dsv');

int _leU32(List<int> d, int o) =>
    (d[o] & 0xff) |
    ((d[o + 1] & 0xff) << 8) |
    ((d[o + 2] & 0xff) << 16) |
    ((d[o + 3] & 0xff) << 24);

int _floorPow2(int n) {
  var p = 1;
  while (p * 2 <= n) {
    p *= 2;
  }
  return p;
}

bool _bytesEqualAt(List<int> data, int offset, List<int> pattern) {
  if (offset < 0 || offset + pattern.length > data.length) return false;
  for (var i = 0; i < pattern.length; i++) {
    if (data[offset + i] != pattern[i]) return false;
  }
  return true;
}

int _indexOf(List<int> data, List<int> pattern, int start, int end) {
  if (pattern.isEmpty) return start;
  for (var i = start; i + pattern.length <= end; i++) {
    var ok = true;
    for (var j = 0; j < pattern.length; j++) {
      if (data[i + j] != pattern[j]) {
        ok = false;
        break;
      }
    }
    if (ok) return i;
  }
  return -1;
}
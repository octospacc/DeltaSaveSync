import 'dart:typed_data';

const _footerSize = 40;
const _footerCookie = '|-DESMUME SAVE-|';
const _snipMarker = '|<--Snip above here';

/// Strips a trailing DeSmuME / DraStic .dsv footer when present.
/// Returns the input unchanged if no footer marker is found.
List<int> normalizeDSV(List<int> data) {
  if (data.length < _footerSize) return data;

  // The footer's last 16 bytes are the cookie. Check them first.
  final cookieBytes = _footerCookie.codeUnits;
  final cookieStart = data.length - cookieBytes.length;
  if (!_bytesEqualAt(data, cookieStart, cookieBytes)) return data;

  final footerStart = data.length - _footerSize;
  if (footerStart + 8 > data.length) return data;

  // Little-endian Uint32 at footerStart + 4.
  final paddedSize = (data[footerStart + 4] & 0xff) |
      ((data[footerStart + 5] & 0xff) << 8) |
      ((data[footerStart + 6] & 0xff) << 16) |
      ((data[footerStart + 7] & 0xff) << 24);

  if (paddedSize > 0 && paddedSize <= footerStart) {
    if (paddedSize == footerStart ||
        _bytesEqualAt(data, paddedSize, _snipMarker.codeUnits)) {
      return data.sublist(0, paddedSize);
    }
  }

  // Fallback: locate the snip marker in the 256 bytes before the footer.
  var searchStart = footerStart - 256;
  if (searchStart < 0) searchStart = 0;
  final idx = _indexOf(data, _snipMarker.codeUnits, searchStart, footerStart);
  if (idx >= 0 && searchStart + idx > 0) {
    return data.sublist(0, searchStart + idx);
  }
  return data;
}

bool _bytesEqualAt(List<int> data, int offset, List<int> pattern) {
  if (offset < 0 || offset + pattern.length > data.length) return false;
  for (var i = 0; i < pattern.length; i++) {
    if (data[offset + i] != pattern[i]) return false;
  }
  return true;
}

/// Returns the absolute index of [pattern] within data[start..end) or -1.
int _indexOf(List<int> data, List<int> pattern, int start, int end) {
  if (pattern.isEmpty) return start;
  for (var i = start; i + pattern.length <= end; i++) {
    var match = true;
    for (var j = 0; j < pattern.length; j++) {
      if (data[i + j] != pattern[j]) {
        match = false;
        break;
      }
    }
    if (match) return i;
  }
  return -1;
}
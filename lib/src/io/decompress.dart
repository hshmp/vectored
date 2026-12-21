// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

export 'zstd.dart' show unzstd;

/// The bytes of Snappy-compressed [data], in raw block form as Parquet
/// stores them; written into [into] when it is long enough, and a view of
/// it returned.
@pragma('vm:unsafe:no-bounds-checks')
Uint8List unsnappy(Uint8List data, [int start = 0, int? end, Uint8List? into]) {
  end ??= data.length;
  var at = start;
  // the uncompressed length, as a varint
  var length = 0;
  var shift = 0;
  while (true) {
    if (at >= end) throw const FormatException('Snappy data is cut short');
    final byte = data[at++];
    length |= (byte & 0x7F) << shift;
    if (byte < 0x80) break;
    shift += 7;
    if (shift > 28) throw const FormatException('Snappy data is corrupt');
  }
  // three bytes copy at most 64: a stated length past that is damage
  if (length > (end - start) * 22 + 64) {
    throw const FormatException('Snappy data is corrupt');
  }
  final out = into != null && into.length >= length ? into : Uint8List(length);
  var used = 0;
  while (at < end) {
    final tag = data[at++];
    final type = tag & 3;
    if (type == 0) {
      // literal
      var size = tag >> 2;
      if (size >= 60) {
        final bytes = size - 59;
        size = 0;
        for (var i = 0; i < bytes; i++) {
          size |= data[at++] << (8 * i);
        }
      }
      size++;
      if (used + size > length || at + size > end) {
        throw const FormatException('Snappy data is corrupt');
      }
      if (size <= 16) {
        for (var i = 0; i < size; i++) {
          out[used++] = data[at++];
        }
      } else {
        out.setRange(used, used + size, data, at);
        used += size;
        at += size;
      }
      continue;
    }
    int size;
    int offset;
    if (type == 1) {
      size = ((tag >> 2) & 7) + 4;
      offset = ((tag >> 5) << 8) | data[at++];
    } else if (type == 2) {
      size = (tag >> 2) + 1;
      offset = data[at] | (data[at + 1] << 8);
      at += 2;
    } else {
      size = (tag >> 2) + 1;
      offset = data[at] |
          (data[at + 1] << 8) |
          (data[at + 2] << 16) |
          (data[at + 3] << 24);
      at += 4;
    }
    if (offset == 0 || offset > used || used + size > length) {
      throw const FormatException('Snappy data is corrupt');
    }
    // copies may overlap themselves, so short or overlapping ones go
    // byte by byte
    if (offset >= size && size > 16) {
      out.setRange(used, used + size, out, used - offset);
      used += size;
    } else {
      var from = used - offset;
      for (var i = 0; i < size; i++) {
        out[used++] = out[from++];
      }
    }
  }
  if (used != length) throw const FormatException('Snappy data is cut short');
  return out.length == length ? out : Uint8List.sublistView(out, 0, length);
}

/// The bytes of an LZ4 block, without frame, holding [length] bytes;
/// written into [into] when it is long enough, and a view of it returned.
Uint8List unlz4(Uint8List data, int length,
    [int start = 0, int? end, Uint8List? into]) {
  end ??= data.length;
  final out = into != null && into.length >= length ? into : Uint8List(length);
  final used = _lz4Block(data, start, end, out, 0, length);
  if (used != length) throw const FormatException('LZ4 data is cut short');
  return out.length == length ? out : Uint8List.sublistView(out, 0, length);
}

/// The bytes of LZ4 frames in `data[start, end)`, as Arrow compresses
/// buffers, holding [length] bytes in all.
Uint8List unlz4Frame(Uint8List data, int length, [int start = 0, int? end]) {
  end ??= data.length;
  final out = Uint8List(length);
  var at = start;
  var used = 0;
  int u32(int at) {
    if (at + 4 > end!) throw const FormatException('LZ4 data is cut short');
    return data[at] |
        (data[at + 1] << 8) |
        (data[at + 2] << 16) |
        (data[at + 3] << 24);
  }

  while (at < end) {
    final magic = u32(at);
    at += 4;
    if (magic & 0xFFFFFFF0 == 0x184D2A50) {
      at += 4 + u32(at); // a skippable frame
      continue;
    }
    if (magic != 0x184D2204) throw const FormatException('Not LZ4 frame data');
    if (at + 2 > end) throw const FormatException('LZ4 data is cut short');
    final flags = data[at];
    at += 2; // the flags and the block size byte
    if (flags >> 6 != 1) {
      throw const FormatException('LZ4 frame version is not supported');
    }
    final blockChecksums = flags & 0x10 != 0;
    if (flags & 0x08 != 0) at += 8; // the content size
    if (flags & 0x01 != 0) {
      throw const FormatException('LZ4 frames with dictionaries are not '
          'supported');
    }
    at++; // the header checksum
    // the frame's start, which blocks may refer back to
    final frameStart = used;
    while (true) {
      final size = u32(at);
      at += 4;
      if (size == 0) break; // the end mark
      final stored = size & 0x80000000 != 0;
      final count = size & 0x7FFFFFFF;
      if (at + count > end) {
        throw const FormatException('LZ4 data is cut short');
      }
      if (stored) {
        if (used + count > length) {
          throw const FormatException('LZ4 data is corrupt');
        }
        out.setRange(used, used + count, data, at);
        used += count;
      } else {
        used = _lz4Block(data, at, at + count, out, used, length,
            from: frameStart);
      }
      at += count;
      if (blockChecksums) at += 4;
    }
    if (flags & 0x04 != 0) at += 4; // the content checksum
  }
  if (used != length) throw const FormatException('LZ4 data is cut short');
  return out;
}

/// Decodes the LZ4 block in `data[at, end)` into [out] from [used], no
/// further than [limit], copies reaching back no further than [from];
/// where the output ends.
int _lz4Block(
    Uint8List data, int at, int end, Uint8List out, int used, int limit,
    {int from = 0}) {
  // reads past the end throw a RangeError: data is bounds checked here
  while (at < end) {
    final token = data[at++];
    var literals = token >> 4;
    if (literals == 15) {
      while (true) {
        final next = data[at++];
        literals += next;
        if (next != 255) break;
      }
    }
    if (used + literals > limit || at + literals > end) {
      throw const FormatException('LZ4 data is corrupt');
    }
    out.setRange(used, used + literals, data, at);
    used += literals;
    at += literals;
    if (at >= end) break; // the last sequence has literals only
    final offset = data[at] | (data[at + 1] << 8);
    at += 2;
    var size = token & 15;
    if (size == 15) {
      while (true) {
        final next = data[at++];
        size += next;
        if (next != 255) break;
      }
    }
    size += 4;
    if (offset == 0 || offset > used - from || used + size > limit) {
      throw const FormatException('LZ4 data is corrupt');
    }
    if (offset >= size) {
      out.setRange(used, used + size, out, used - offset);
      used += size;
    } else {
      for (var i = 0; i < size; i++) {
        out[used] = out[used - offset];
        used++;
      }
    }
  }
  return used;
}

/// Thrift compact protocol, read into plain values: a struct is a map
/// from field id to value, lists are lists, binary fields are bytes.
final class ThriftReader {
  final Uint8List data;
  int at;

  ThriftReader(this.data, this.at);

  int _byte() {
    if (at >= data.length) {
      throw const FormatException('Thrift data is cut short');
    }
    return data[at++];
  }

  int _varint() {
    var value = 0;
    var shift = 0;
    while (true) {
      final byte = _byte();
      value |= (byte & 0x7F) << shift;
      if (byte < 0x80) return value;
      shift += 7;
    }
  }

  int _zigzag() {
    final value = _varint();
    return (value >>> 1) ^ -(value & 1);
  }

  Map<int, Object?> struct() {
    final fields = <int, Object?>{};
    var id = 0;
    while (true) {
      final header = _byte();
      if (header == 0) return fields;
      final delta = header >> 4;
      final type = header & 15;
      id = delta == 0 ? _zigzag() : id + delta;
      fields[id] = switch (type) {
        1 => true,
        2 => false,
        _ => _value(type),
      };
    }
  }

  Object? _value(int type) {
    switch (type) {
      case 1:
        return true;
      case 2:
        return false;
      case 3:
        return _byte().toSigned(8);
      case 4 || 5 || 6:
        return _zigzag();
      case 7:
        final value =
            ByteData.sublistView(data, at, at + 8).getFloat64(0, Endian.little);
        at += 8;
        return value;
      case 8:
        final length = _varint();
        // a copy, not a view: a view would keep, and send to workers, the
        // whole buffer the metadata was read from
        final bytes = data.sublist(at, at + length);
        at += length;
        return bytes;
      case 9 || 10:
        final header = _byte();
        var size = header >> 4;
        final element = header & 15;
        if (size == 15) size = _varint();
        return [
          for (var i = 0; i < size; i++)
            element == 1 || element == 2 ? _byte() == 1 : _value(element),
        ];
      case 11:
        final size = _varint();
        if (size == 0) return <Object?, Object?>{};
        final types = _byte();
        return {
          for (var i = 0; i < size; i++) _value(types >> 4): _value(types & 15),
        };
      case 12:
        return struct();
      default:
        throw FormatException('Unknown Thrift type $type');
    }
  }
}

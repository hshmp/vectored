// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

// A Zstandard decoder (RFC 8878), following the structure of the
// reference educational decoder. Frames without dictionaries are read;
// checksums are not checked.

/// The bytes of Zstandard-compressed [data], every frame in turn; written
/// into [into] when it is long enough, and a view of it returned, so a
/// caller decoding many pages reuses one buffer. Data that would grow
/// past [limit] bytes is refused as damaged.
Uint8List unzstd(Uint8List data, [Uint8List? into, int? limit]) {
  final out = _Output(into, limit);
  var at = 0;
  while (at + 4 <= data.length) {
    final magic = data[at] |
        (data[at + 1] << 8) |
        (data[at + 2] << 16) |
        (data[at + 3] << 24);
    at += 4;
    if (magic == 0xFD2FB528) {
      at = _Frame(data, at, out).decode();
    } else if (magic & 0xFFFFFFF0 == 0x184D2A50) {
      final size = data[at] |
          (data[at + 1] << 8) |
          (data[at + 2] << 16) |
          (data[at + 3] << 24);
      at += 4 + size; // a skippable frame
    } else {
      throw const FormatException('Not Zstandard data');
    }
  }
  return out.bytes();
}

Never _corrupt([String what = 'is corrupt']) =>
    throw FormatException('Zstandard data $what');

int _highestBit(int value) => value.bitLength - 1;

/// A growing output buffer that matches copy from.
final class _Output {
  Uint8List data;
  int length = 0;

  // the most bytes the data may hold, when its size is known: damaged
  // data must not grow past it
  final int? limit;

  _Output([Uint8List? into, this.limit]) : data = into ?? Uint8List(1 << 16);

  void _room(int more) {
    if (length + more <= data.length) return;
    if (limit case final limit? when length + more > limit) {
      _corrupt('holds more than its stated size');
    }
    var size = data.length < 1024 ? 2048 : data.length * 2;
    while (size < length + more) {
      size *= 2;
    }
    data = Uint8List(size)..setRange(0, length, data);
  }

  @pragma('vm:unsafe:no-bounds-checks')
  void addAll(Uint8List source, int start, int end) {
    final count = end - start;
    _room(count);
    if (count <= 16) {
      final data = this.data;
      for (var i = start; i < end; i++) {
        data[length++] = source[i];
      }
      return;
    }
    data.setRange(length, length + count, source, start);
    length += count;
  }

  void fill(int byte, int count) {
    _room(count);
    data.fillRange(length, length + count, byte);
    length += count;
  }

  /// Copies [count] bytes from [offset] back; the copy may overlap itself.
  @pragma('vm:unsafe:no-bounds-checks')
  void copyBack(int offset, int count, int frameStart) {
    if (offset > length - frameStart || offset == 0) {
      _corrupt('refers back past its start');
    }
    _room(count);
    final data = this.data;
    var from = length - offset;
    if (offset >= count && count > 16) {
      data.setRange(length, length + count, data, from);
      length += count;
      return;
    }
    for (var i = 0; i < count; i++) {
      data[length++] = data[from++];
    }
  }

  Uint8List bytes() => Uint8List.sublistView(data, 0, length);
}

/// Bits read forwards, lowest first.
final class _ForwardBits {
  final Uint8List data;
  int bit;
  final int end; // in bytes

  _ForwardBits(this.data, int start, this.end) : bit = start * 8;

  int read(int count) {
    var value = 0;
    for (var i = 0; i < count; i++) {
      final byte = bit >> 3;
      if (byte >= end) _corrupt('is cut short');
      value |= ((data[byte] >> (bit & 7)) & 1) << i;
      bit++;
    }
    return value;
  }

  void rewind(int count) => bit -= count;

  /// The byte after the last one read from.
  int get alignedByte => (bit + 7) >> 3;
}

/// Bits read backwards from the end of `data[start, end)`, as Zstandard
/// bitstreams are. Reading before the start gives zeros.
final class _BackwardBits {
  final Uint8List data;
  final ByteData _view;
  final int start;
  int offset; // the bit position just past the next bits to read

  _BackwardBits(this.data, this.start, int end)
      : _view = ByteData.sublistView(data),
        offset = 0 {
    if (end <= start || data[end - 1] == 0) _corrupt();
    final padding = 8 - _highestBit(data[end - 1]);
    offset = (end - start) * 8 - padding;
  }

  @pragma('vm:prefer-inline')
  int read(int count) {
    if (count == 0) return 0;
    offset -= count;
    var position = offset;
    var bits = count;
    if (position < 0) {
      bits += position;
      position = 0;
    }
    var value = 0;
    if (bits > 0) value = _bitsAt(position, bits);
    if (offset < 0) value = -offset >= 64 ? 0 : value << -offset;
    return value;
  }

  @pragma('vm:unsafe:no-bounds-checks')
  @pragma('vm:prefer-inline')
  int _bitsAt(int position, int count) {
    final first = start + (position >> 3);
    if (count <= 56 && first + 8 <= data.length) {
      final word = _view.getUint64(first, Endian.little);
      return (word >>> (position & 7)) & ((1 << count) - 1);
    }
    var value = 0;
    var got = 0;
    var bit = position;
    while (got < count) {
      final byte = start + (bit >> 3);
      final shift = bit & 7;
      final take = 8 - shift < count - got ? 8 - shift : count - got;
      value |= ((data[byte] >> shift) & ((1 << take) - 1)) << got;
      got += take;
      bit += take;
    }
    return value;
  }
}

/// A finite state entropy decoding table.
final class _FseTable {
  final int log;
  final Uint8List symbols;
  final Uint8List bits;
  final Int32List bases;

  _FseTable(this.log)
      : symbols = Uint8List(1 << log),
        bits = Uint8List(1 << log),
        bases = Int32List(1 << log);

  /// A table built from normalized [frequencies], -1 meaning below one.
  factory _FseTable.of(List<int> frequencies, int log) {
    final size = 1 << log;
    final table = _FseTable(log);
    final next = Int32List(frequencies.length);
    var high = size;
    for (var s = 0; s < frequencies.length; s++) {
      if (frequencies[s] == -1) {
        table.symbols[--high] = s;
        next[s] = 1;
      }
    }
    final step = (size >> 1) + (size >> 3) + 3;
    final mask = size - 1;
    var position = 0;
    for (var s = 0; s < frequencies.length; s++) {
      if (frequencies[s] <= 0) continue;
      next[s] = frequencies[s];
      for (var i = 0; i < frequencies[s]; i++) {
        table.symbols[position] = s;
        do {
          position = (position + step) & mask;
        } while (position >= high);
      }
    }
    if (position != 0) _corrupt();
    for (var i = 0; i < size; i++) {
      final symbol = table.symbols[i];
      final state = next[symbol]++;
      final bits = log - _highestBit(state);
      table.bits[i] = bits;
      table.bases[i] = (state << bits) - size;
    }
    return table;
  }

  /// A table that always gives [symbol] and reads no bits.
  factory _FseTable.single(int symbol) => _FseTable(0)..symbols[0] = symbol;

  /// A table whose description is read from [input], at most [maxLog].
  factory _FseTable.read(_ForwardBits input, int maxLog) {
    final log = 5 + input.read(4);
    if (log > maxLog) _corrupt();
    var remaining = 1 << log;
    final frequencies = <int>[];
    while (remaining > 0 && frequencies.length < 256) {
      final bits = _highestBit(remaining + 1) + 1;
      var value = input.read(bits);
      final lowMask = (1 << (bits - 1)) - 1;
      final threshold = (1 << bits) - 1 - (remaining + 1);
      if (value & lowMask < threshold) {
        input.rewind(1);
        value &= lowMask;
      } else if (value > lowMask) {
        value -= threshold;
      }
      final probability = value - 1;
      remaining -= probability < 0 ? -probability : probability;
      frequencies.add(probability);
      if (probability == 0) {
        var repeat = input.read(2);
        while (true) {
          for (var i = 0; i < repeat && frequencies.length < 256; i++) {
            frequencies.add(0);
          }
          if (repeat != 3) break;
          repeat = input.read(2);
        }
      }
    }
    if (remaining != 0) _corrupt();
    return _FseTable.of(frequencies, log);
  }

  int initial(_BackwardBits bits) => bits.read(log);

  @pragma('vm:prefer-inline')
  int update(int state, _BackwardBits stream) =>
      bases[state] + stream.read(bits[state]);
}

/// A Huffman decoding table for literals.
final class _HuffmanTable {
  final int maxBits;
  final Uint8List symbols;
  final Uint8List bits;

  _HuffmanTable(this.maxBits)
      : symbols = Uint8List(1 << maxBits),
        bits = Uint8List(1 << maxBits);

  /// The table described at `data[at]`, and where the description ends.
  static (_HuffmanTable, int) read(Uint8List data, int at, int end) {
    final header = data[at++];
    final weights = <int>[];
    if (header >= 128) {
      final count = header - 127;
      for (var i = 0; i < count; i++) {
        final byte = data[at + (i >> 1)];
        weights.add(i.isEven ? byte >> 4 : byte & 15);
      }
      at += (count + 1) >> 1;
    } else {
      // the weights are FSE compressed, in [header] bytes
      final stop = at + header;
      if (stop > end) _corrupt();
      final input = _ForwardBits(data, at, stop);
      final table = _FseTable.read(input, 6);
      final stream = _BackwardBits(data, input.alignedByte, stop);
      var one = table.initial(stream);
      var two = table.initial(stream);
      while (true) {
        weights.add(table.symbols[one]);
        one = table.update(one, stream);
        if (stream.offset < 0) {
          weights.add(table.symbols[two]);
          break;
        }
        weights.add(table.symbols[two]);
        two = table.update(two, stream);
        if (stream.offset < 0) {
          weights.add(table.symbols[one]);
          break;
        }
        if (weights.length > 255) _corrupt();
      }
      at = stop;
    }
    var sum = 0;
    for (final weight in weights) {
      if (weight > 11) _corrupt();
      if (weight > 0) sum += 1 << (weight - 1);
    }
    final maxBits = _highestBit(sum) + 1;
    final leftOver = (1 << maxBits) - sum;
    if (leftOver & (leftOver - 1) != 0) _corrupt();
    final lastWeight = _highestBit(leftOver) + 1;
    final lengths = [
      for (final weight in weights) weight > 0 ? maxBits + 1 - weight : 0,
      maxBits + 1 - lastWeight,
    ];
    final table = _HuffmanTable(maxBits);
    final rankCount = Int32List(maxBits + 2);
    for (final length in lengths) {
      rankCount[length]++;
    }
    final rankStart = Int32List(maxBits + 2);
    rankStart[maxBits] = 0;
    for (var i = maxBits; i >= 1; i--) {
      rankStart[i - 1] = rankStart[i] + rankCount[i] * (1 << (maxBits - i));
      table.bits.fillRange(rankStart[i], rankStart[i - 1], i);
    }
    for (var symbol = 0; symbol < lengths.length; symbol++) {
      final length = lengths[symbol];
      if (length == 0) continue;
      final code = rankStart[length];
      final span = 1 << (maxBits - length);
      table.symbols.fillRange(code, code + span, symbol);
      rankStart[length] += span;
    }
    return (table, at);
  }

  /// Decodes one stream `data[start, end)` into [out] from [at], up to
  /// [count] symbols.
  void decode(
      Uint8List data, int start, int end, Uint8List out, int at, int count) {
    final stream = _BackwardBits(data, start, end);
    final mask = (1 << maxBits) - 1;
    var state = stream.read(maxBits);
    final stop = at + count;
    while (stream.offset > -maxBits) {
      if (at >= stop) _corrupt();
      out[at++] = symbols[state];
      final width = bits[state];
      state = ((state << width) + stream.read(width)) & mask;
    }
    if (at != stop || stream.offset != -maxBits) _corrupt();
  }
}

// the default distributions of sequence codes
const _literalLengthDefault = [
  4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, //
  2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1,
];
const _matchLengthDefault = [
  1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, //
  1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1,
  -1, -1, -1, -1, -1,
];
const _offsetDefault = [
  1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, //
  -1, -1, -1, -1, -1,
];

const _literalLengthBase = [
  0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, //
  24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384,
  32768, 65536,
];
const _literalLengthExtra = [
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, //
  4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
];
const _matchLengthBase = [
  3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, //
  23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 37, 39, 41, 43, 47,
  51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771,
  65539,
];
const _matchLengthExtra = [
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
  0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11,
  12, 13, 14, 15, 16,
];

final _literalLengthTable = _FseTable.of(_literalLengthDefault, 6);
final _matchLengthTable = _FseTable.of(_matchLengthDefault, 6);
final _offsetTable = _FseTable.of(_offsetDefault, 5);

Uint8List _literals = Uint8List(1 << 17);

/// One frame being decoded.
final class _Frame {
  final Uint8List data;
  int at;
  final _Output out;
  final int frameStart;

  _HuffmanTable? huffman;
  _FseTable? literalLengths;
  _FseTable? offsets;
  _FseTable? matchLengths;
  final repeats = [1, 4, 8];
  // a block holds at most 128 KiB of literals, so one buffer for each
  // isolate serves every frame
  Uint8List get literals => _literals;
  set literals(Uint8List value) => _literals = value;

  _Frame(this.data, this.at, this.out) : frameStart = out.length;

  int _u8() {
    if (at >= data.length) _corrupt('is cut short');
    return data[at++];
  }

  int decode() {
    final descriptor = _u8();
    final sizeFlag = descriptor >> 6;
    final singleSegment = (descriptor >> 5) & 1 == 1;
    final checksum = (descriptor >> 2) & 1 == 1;
    final dictionaryFlag = descriptor & 3;
    if (!singleSegment) at++; // the window descriptor
    final dictionaryBytes = const [0, 1, 2, 4][dictionaryFlag];
    var dictionary = 0;
    for (var i = 0; i < dictionaryBytes; i++) {
      dictionary |= _u8() << (8 * i);
    }
    if (dictionary != 0) {
      throw const FormatException(
          'Zstandard data made with a dictionary is not supported');
    }
    at +=
        sizeFlag == 0 ? (singleSegment ? 1 : 0) : const [0, 2, 4, 8][sizeFlag];
    while (true) {
      final header = _u8() | (_u8() << 8) | (_u8() << 16);
      final last = header & 1 == 1;
      final type = (header >> 1) & 3;
      final size = header >> 3;
      switch (type) {
        case 0:
          if (at + size > data.length) _corrupt('is cut short');
          out.addAll(data, at, at + size);
          at += size;
        case 1:
          out.fill(_u8(), size);
        case 2:
          if (at + size > data.length) _corrupt('is cut short');
          _block(at, at + size);
          at += size;
        default:
          _corrupt();
      }
      if (last) break;
    }
    if (checksum) at += 4;
    return at;
  }

  /// Decodes a compressed block `data[start, end)`.
  void _block(int start, int end) {
    var at = start;
    // literals
    final b0 = data[at];
    final literalType = b0 & 3;
    final sizeFormat = (b0 >> 2) & 3;
    int literalCount;
    if (literalType <= 1) {
      int headerBytes;
      switch (sizeFormat) {
        case 0 || 2:
          literalCount = b0 >> 3;
          headerBytes = 1;
        case 1:
          literalCount = (b0 >> 4) | (data[at + 1] << 4);
          headerBytes = 2;
        default:
          literalCount = (b0 >> 4) | (data[at + 1] << 4) | (data[at + 2] << 12);
          headerBytes = 3;
      }
      at += headerBytes;
      if (literals.length < literalCount) literals = Uint8List(literalCount);
      if (literalType == 0) {
        literals.setRange(0, literalCount, data, at);
        at += literalCount;
      } else {
        literals.fillRange(0, literalCount, data[at++]);
      }
    } else {
      int headerBytes;
      int compressedSize;
      var streams = 4;
      switch (sizeFormat) {
        case 0 || 1:
          if (sizeFormat == 0) streams = 1;
          final bits = b0 | (data[at + 1] << 8) | (data[at + 2] << 16);
          literalCount = (bits >> 4) & 0x3FF;
          compressedSize = (bits >> 14) & 0x3FF;
          headerBytes = 3;
        case 2:
          final bits = b0 |
              (data[at + 1] << 8) |
              (data[at + 2] << 16) |
              (data[at + 3] << 24);
          literalCount = (bits >> 4) & 0x3FFF;
          compressedSize = (bits >> 18) & 0x3FFF;
          headerBytes = 4;
        default:
          final bits = b0 |
              (data[at + 1] << 8) |
              (data[at + 2] << 16) |
              (data[at + 3] << 24) |
              (data[at + 4] << 32);
          literalCount = (bits >> 4) & 0x3FFFF;
          compressedSize = (bits >> 22) & 0x3FFFF;
          headerBytes = 5;
      }
      at += headerBytes;
      final literalsEnd = at + compressedSize;
      if (literalsEnd > end) _corrupt();
      if (literalType == 2) {
        final (table, after) = _HuffmanTable.read(data, at, literalsEnd);
        huffman = table;
        at = after;
      }
      final table = huffman ?? _corrupt('reuses a table it never had');
      if (literals.length < literalCount) literals = Uint8List(literalCount);
      if (streams == 1) {
        table.decode(data, at, literalsEnd, literals, 0, literalCount);
      } else {
        final size1 = data[at] | (data[at + 1] << 8);
        final size2 = data[at + 2] | (data[at + 3] << 8);
        final size3 = data[at + 4] | (data[at + 5] << 8);
        final s1 = at + 6;
        final s2 = s1 + size1;
        final s3 = s2 + size2;
        final s4 = s3 + size3;
        if (s4 > literalsEnd) _corrupt();
        final each = (literalCount + 3) >> 2;
        table.decode(data, s1, s2, literals, 0, each);
        table.decode(data, s2, s3, literals, each, each);
        table.decode(data, s3, s4, literals, each * 2, each);
        table.decode(
            data, s4, literalsEnd, literals, each * 3, literalCount - each * 3);
      }
      at = literalsEnd;
    }

    // sequences
    if (at >= end) {
      out.addAll(literals, 0, literalCount);
      return;
    }
    var sequences = data[at++];
    if (sequences == 0) {
      out.addAll(literals, 0, literalCount);
      return;
    }
    if (sequences >= 128) {
      if (sequences < 255) {
        sequences = ((sequences - 128) << 8) + data[at++];
      } else {
        sequences = data[at] + (data[at + 1] << 8) + 0x7F00;
        at += 2;
      }
    }
    final modes = data[at++];
    final input = _ForwardBits(data, at, end);
    _FseTable table(
        int mode, _FseTable? previous, _FseTable defaults, int maxLog) {
      switch (mode) {
        case 0:
          return defaults;
        case 1:
          final symbol = data[input.alignedByte];
          input.bit = (input.alignedByte + 1) * 8;
          return _FseTable.single(symbol);
        case 2:
          final read = _FseTable.read(input, maxLog);
          input.bit = input.alignedByte * 8;
          return read;
        default:
          return previous ?? _corrupt('reuses a table it never had');
      }
    }

    final literalLengths = this.literalLengths =
        table(modes >> 6, this.literalLengths, _literalLengthTable, 9);
    final offsets =
        this.offsets = table((modes >> 4) & 3, this.offsets, _offsetTable, 8);
    final matchLengths = this.matchLengths =
        table((modes >> 2) & 3, this.matchLengths, _matchLengthTable, 9);

    final stream = _BackwardBits(data, input.alignedByte, end);
    var literalState = literalLengths.initial(stream);
    var offsetState = offsets.initial(stream);
    var matchState = matchLengths.initial(stream);
    var literalAt = 0;
    for (var i = 0; i < sequences; i++) {
      final offsetCode = offsets.symbols[offsetState];
      final literalCode = literalLengths.symbols[literalState];
      final matchCode = matchLengths.symbols[matchState];
      if (literalCode >= _literalLengthBase.length ||
          matchCode >= _matchLengthBase.length ||
          offsetCode > 31) {
        _corrupt();
      }
      var offset = (1 << offsetCode) + stream.read(offsetCode);
      final matchLength = _matchLengthBase[matchCode] +
          stream.read(_matchLengthExtra[matchCode]);
      final literalLength = _literalLengthBase[literalCode] +
          stream.read(_literalLengthExtra[literalCode]);
      if (i < sequences - 1) {
        literalState = literalLengths.update(literalState, stream);
        matchState = matchLengths.update(matchState, stream);
        offsetState = offsets.update(offsetState, stream);
      }
      // repeated offsets
      if (offset <= 3) {
        var index = offset - 1;
        if (literalLength == 0) index++;
        if (index == 0) {
          offset = repeats[0];
        } else {
          offset = index < 3 ? repeats[index] : repeats[0] - 1;
          if (index > 1) repeats[2] = repeats[1];
          repeats[1] = repeats[0];
          repeats[0] = offset;
        }
      } else {
        offset -= 3;
        repeats[2] = repeats[1];
        repeats[1] = repeats[0];
        repeats[0] = offset;
      }
      if (literalAt + literalLength > literalCount) _corrupt();
      out.addAll(literals, literalAt, literalAt + literalLength);
      literalAt += literalLength;
      out.copyBack(offset, matchLength, frameStart);
    }
    out.addAll(literals, literalAt, literalCount);
  }
}

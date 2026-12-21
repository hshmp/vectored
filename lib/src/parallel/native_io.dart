// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

// Native memory and synchronisation for multi-core work, on platforms with
// dart:ffi. Everything here is reached through native.dart, which swaps in
// native_web.dart where dart:ffi doesn't exist.
import 'dart:ffi';
import 'dart:typed_data';

/// Whether native memory and cross-isolate waiting are available.
const bool nativeAvailable = true;

final bool _windows = Abi.current().toString().startsWith('windows');

// C's allocator: ucrtbase on Windows, the process's own libc elsewhere
final DynamicLibrary _libc =
    _windows ? DynamicLibrary.open('ucrtbase.dll') : DynamicLibrary.process();

final Pointer<Void> Function(int) _malloc = _libc.lookupFunction<
    Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>('malloc');

final Pointer<NativeFunction<Void Function(Pointer<Void>)>> _freePointer =
    _libc.lookup('free');

// native addresses of typed lists this library allocated
final Expando<int> _addresses = Expando('native address');

Pointer<Void> _allocate(int bytes) {
  final pointer = _malloc(bytes < 1 ? 1 : bytes);
  if (pointer.address == 0) throw StateError('Out of native memory');
  return pointer;
}

/// Where [list]'s values live in native memory, or `null` when they live
/// in Dart memory.
int? addressOf(TypedData list) => _addresses[list];

/// A new list in native memory, freed when the list is no longer used;
/// zeroed unless [zeroed] is false, for callers that fill every value.
Int32List ownedInt32(int length, {bool zeroed = true}) {
  final pointer = _allocate(length * 4).cast<Int32>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  if (zeroed) list.fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A new list in native memory, freed when the list is no longer used;
/// zeroed unless [zeroed] is false, for callers that fill every value.
Int64List ownedInt64(int length, {bool zeroed = true}) {
  final pointer = _allocate(length * 8).cast<Int64>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  if (zeroed) list.fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A new list in native memory, freed when the list is no longer used;
/// zeroed unless [zeroed] is false, for callers that fill every value.
Float32List ownedFloat32(int length, {bool zeroed = true}) {
  final pointer = _allocate(length * 4).cast<Float>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  if (zeroed) list.fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A new list in native memory, freed when the list is no longer used;
/// zeroed unless [zeroed] is false, for callers that fill every value.
Float64List ownedFloat64(int length, {bool zeroed = true}) {
  final pointer = _allocate(length * 8).cast<Double>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  if (zeroed) list.fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A new list in native memory, freed when the list is no longer used;
/// zeroed unless [zeroed] is false, for callers that fill every value.
Uint32List ownedUint32(int length, {bool zeroed = true}) {
  final pointer = _allocate(length * 4).cast<Uint32>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  if (zeroed) list.fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A new list in native memory, freed when the list is no longer used;
/// zeroed unless [zeroed] is false, for callers that fill every value.
Uint8List ownedUint8(int length, {bool zeroed = true}) {
  final pointer = _allocate(length).cast<Uint8>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  if (zeroed) list.fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// [bytes] of native memory nothing frees yet, for a worker to fill and
/// another isolate to take over with [adoptBytes]; its address.
int allocateRaw(int bytes) => _allocate(bytes).address;

/// The [length] bytes at [address], from [allocateRaw], freed once the
/// list and every view of it are no longer used.
Uint8List adoptBytes(int address, int length) {
  final pointer = Pointer<Uint8>.fromAddress(address);
  final list = pointer.asTypedList(length < 1 ? 1 : length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  _addresses[list] = address;
  return length < 1 ? Uint8List.sublistView(list, 0, 0) : list;
}

/// Records that [view], a view into a list this library owns, starts at
/// [address], so [addressOf] finds it; the view keeps that list alive.
void markAddress(TypedData view, int address) => _addresses[view] = address;

// views onto memory another isolate owns; they never free it

Int32List viewInt32(int address, int length) =>
    Pointer<Int32>.fromAddress(address).asTypedList(length);

Int64List viewInt64(int address, int length) =>
    Pointer<Int64>.fromAddress(address).asTypedList(length);

Float32List viewFloat32(int address, int length) =>
    Pointer<Float>.fromAddress(address).asTypedList(length);

Float64List viewFloat64(int address, int length) =>
    Pointer<Double>.fromAddress(address).asTypedList(length);

Uint32List viewUint32(int address, int length) =>
    Pointer<Uint32>.fromAddress(address).asTypedList(length);

Uint8List viewUint8(int address, int length) =>
    Pointer<Uint8>.fromAddress(address).asTypedList(length);

// copying chosen rows between native addresses, for workers: nothing is
// allocated, so workers never pause each other for garbage collection

/// Copies the 4-byte values at [rows] of [source] to [target], in order.
void gather32(int source, int target, Int32List rows, int count) {
  final from = Pointer<Int32>.fromAddress(source);
  final to = Pointer<Int32>.fromAddress(target);
  for (var j = 0; j < count; j++) {
    to[j] = from[rows[j]];
  }
}

/// Copies the 8-byte values at [rows] of [source] to [target], in order.
void gather64(int source, int target, Int32List rows, int count) {
  final from = Pointer<Int64>.fromAddress(source);
  final to = Pointer<Int64>.fromAddress(target);
  for (var j = 0; j < count; j++) {
    to[j] = from[rows[j]];
  }
}

/// Copies the flag bits at [rows] of the words at [source] into the words
/// at [target], in order, writing whole words, unused high bits clear.
void gatherBits(int source, int target, Int32List rows, int count) {
  final from = Pointer<Uint32>.fromAddress(source);
  final to = Pointer<Uint32>.fromAddress(target);
  var word = 0;
  for (var j = 0; j < count; j++) {
    final row = rows[j];
    if ((from[row >> 5] >> (row & 31)) & 1 != 0) word |= 1 << (j & 31);
    if (j & 31 == 31) {
      to[j >> 5] = word;
      word = 0;
    }
  }
  if (count & 31 != 0) to[count >> 5] = word;
}

/// The UTF-8 bytes the text at [rows] takes, with row offsets at
/// [offsets].
int textBytes(int offsets, Int32List rows, int count) {
  final at = Pointer<Int32>.fromAddress(offsets);
  var total = 0;
  for (var j = 0; j < count; j++) {
    final row = rows[j];
    total += at[row + 1] - at[row];
  }
  return total;
}

/// Copies the text at [rows], packed as [byteLength] bytes at [bytes] with
/// row offsets at [offsets], into [targetBytes], writing its row offsets,
/// from 0, to [targetOffsets].
void gatherText(int bytes, int offsets, int byteLength, Int32List rows,
    int count, int targetBytes, int targetOffsets) {
  final at = Pointer<Int32>.fromAddress(offsets);
  final from = Pointer<Uint8>.fromAddress(bytes).asTypedList(byteLength);
  final ends = Pointer<Int32>.fromAddress(targetOffsets);
  var total = 0;
  for (var j = 0; j < count; j++) {
    final row = rows[j];
    total += at[row + 1] - at[row];
  }
  final to = Pointer<Uint8>.fromAddress(targetBytes).asTypedList(total);
  var out = 0;
  ends[0] = 0;
  for (var j = 0; j < count; j++) {
    final row = rows[j];
    final start = at[row];
    final end = at[row + 1];
    if (end - start < 16) {
      for (var b = start; b < end; b++) {
        to[out++] = from[b];
      }
    } else {
      to.setRange(out, out + end - start, from, start);
      out += end - start;
    }
    ends[j + 1] = out;
  }
}

// grouping into slots, one per key value, for workers: plain loops over
// native addresses, so a worker allocates nothing per chunk

@pragma('vm:prefer-inline')
bool _flagAt(Pointer<Uint32> words, int row) =>
    (words[row >> 5] >> (row & 31)) & 1 != 0;

/// Each of [length] rows' slot from its key at [keys], 8-byte [longKeys]
/// or 4-byte, minus [low], plus [base]: [span] for a missing key (flags at
/// [keyNulls], or 0), -1 for a deleted row (flags at [deleted], or 0).
/// A slot first seen here gets its first row, [start] plus the row, in
/// [firsts] and is listed in [fresh]; returns how many were.
int slotPlaces(
    int keys,
    bool longKeys,
    int length,
    int keyNulls,
    int deleted,
    int low,
    int span,
    int base,
    int firsts,
    int start,
    Int32List places,
    Int32List fresh) {
  final ints = Pointer<Int32>.fromAddress(keys);
  final longs = Pointer<Int64>.fromAddress(keys);
  final missing = Pointer<Uint32>.fromAddress(keyNulls);
  final gone = Pointer<Uint32>.fromAddress(deleted);
  final first = Pointer<Int32>.fromAddress(firsts);
  var count = 0;
  for (var r = 0; r < length; r++) {
    if (deleted != 0 && _flagAt(gone, r)) {
      places[r] = -1;
      continue;
    }
    final slot = keyNulls != 0 && _flagAt(missing, r)
        ? span
        : (longKeys ? longs[r] : ints[r]) - low;
    final place = base + slot;
    places[r] = place;
    if (first[place] < 0) {
      first[place] = start + r;
      fresh[count++] = place;
    }
  }
  return count;
}

/// Zeroes the [fresh] places, [count] of them, of each array that is not 0:
/// 8-byte [wholes] and [errors] and [counts], 1-byte [seen].
void clearPlaces(
    Int32List fresh, int count, int wholes, int errors, int counts, int seen) {
  final a = Pointer<Int64>.fromAddress(wholes);
  final b = Pointer<Int64>.fromAddress(errors);
  final c = Pointer<Int64>.fromAddress(counts);
  final d = Pointer<Uint8>.fromAddress(seen);
  for (var i = 0; i < count; i++) {
    final place = fresh[i];
    if (wholes != 0) a[place] = 0;
    if (errors != 0) b[place] = 0;
    if (counts != 0) c[place] = 0;
    if (seen != 0) d[place] = 0;
  }
}

/// Counts each row at its place in [counts]; with [nulls] not 0, only rows
/// holding a value.
void slotCount(Int32List places, int length, int nulls, int counts) {
  final missing = Pointer<Uint32>.fromAddress(nulls);
  final c = Pointer<Int64>.fromAddress(counts);
  for (var r = 0; r < length; r++) {
    final place = places[r];
    if (place < 0 || (nulls != 0 && _flagAt(missing, r))) continue;
    c[place]++;
  }
}

/// Adds each row's whole-number value at [values], 8-byte [longValues] or
/// 4-byte, to its place in [totals], counting it in [counts].
void slotSumWhole(Int32List places, int length, int values, bool longValues,
    int nulls, int totals, int counts) {
  final ints = Pointer<Int32>.fromAddress(values);
  final longs = Pointer<Int64>.fromAddress(values);
  final missing = Pointer<Uint32>.fromAddress(nulls);
  final t = Pointer<Int64>.fromAddress(totals);
  final c = Pointer<Int64>.fromAddress(counts);
  for (var r = 0; r < length; r++) {
    final place = places[r];
    if (place < 0 || (nulls != 0 && _flagAt(missing, r))) continue;
    t[place] += longValues ? longs[r] : ints[r];
    c[place]++;
  }
}

/// Adds each row's decimal value at [values], 4-byte [floatValues] or
/// 8-byte, to its place in [totals], keeping the rounding error each
/// addition drops in [errors] (Knuth's TwoSum), counting it in [counts].
void slotSumDecimal(Int32List places, int length, int values, bool floatValues,
    int nulls, int totals, int errors, int counts) {
  final floats = Pointer<Float>.fromAddress(values);
  final doubles = Pointer<Double>.fromAddress(values);
  final missing = Pointer<Uint32>.fromAddress(nulls);
  final t = Pointer<Double>.fromAddress(totals);
  final e = Pointer<Double>.fromAddress(errors);
  final c = Pointer<Int64>.fromAddress(counts);
  for (var r = 0; r < length; r++) {
    final place = places[r];
    if (place < 0 || (nulls != 0 && _flagAt(missing, r))) continue;
    final value = floatValues ? floats[r] : doubles[r];
    final sum = t[place];
    final total = sum + value;
    final virtual = total - sum;
    e[place] += (sum - (total - virtual)) + (value - virtual);
    t[place] = total;
    c[place]++;
  }
}

/// Keeps each place's smallest, or with [smaller] false largest, whole
/// number in [best], marking it in [seen].
void slotExtremeWhole(Int32List places, int length, int values, bool longValues,
    int nulls, int best, int seen, bool smaller) {
  final ints = Pointer<Int32>.fromAddress(values);
  final longs = Pointer<Int64>.fromAddress(values);
  final missing = Pointer<Uint32>.fromAddress(nulls);
  final b = Pointer<Int64>.fromAddress(best);
  final s = Pointer<Uint8>.fromAddress(seen);
  for (var r = 0; r < length; r++) {
    final place = places[r];
    if (place < 0 || (nulls != 0 && _flagAt(missing, r))) continue;
    final value = longValues ? longs[r] : ints[r];
    if (s[place] == 0) {
      s[place] = 1;
      b[place] = value;
    } else if (smaller ? value < b[place] : value > b[place]) {
      b[place] = value;
    }
  }
}

/// Keeps each place's smallest, or with [smaller] false largest, decimal
/// in [best], marking it in [seen].
void slotExtremeDecimal(Int32List places, int length, int values,
    bool floatValues, int nulls, int best, int seen, bool smaller) {
  final floats = Pointer<Float>.fromAddress(values);
  final doubles = Pointer<Double>.fromAddress(values);
  final missing = Pointer<Uint32>.fromAddress(nulls);
  final b = Pointer<Double>.fromAddress(best);
  final s = Pointer<Uint8>.fromAddress(seen);
  for (var r = 0; r < length; r++) {
    final place = places[r];
    if (place < 0 || (nulls != 0 && _flagAt(missing, r))) continue;
    final value = floatValues ? floats[r] : doubles[r];
    if (s[place] == 0) {
      s[place] = 1;
      b[place] = value;
    } else if (smaller ? value < b[place] : value > b[place]) {
      b[place] = value;
    }
  }
}

/// Sets [count] 4-byte values from [address] to [value].
void fillInt32(int address, int count, int value) {
  final values = Pointer<Int32>.fromAddress(address);
  for (var i = 0; i < count; i++) {
    values[i] = value;
  }
}

// copying rows by a join's plan, for workers: output row i is row
// rows[i] of source chunk sources[i], a negative source meaning no row;
// each source chunk's arrays start at an address listed per chunk

/// Output rows [from] to [to] of 4-byte values into [target], from the
/// chunk arrays listed at [dataOf]; rows with no source get 0.
void plannedGather32(
    int sources, int rows, int from, int to, int dataOf, int target) {
  final source = Pointer<Int32>.fromAddress(sources);
  final row = Pointer<Int32>.fromAddress(rows);
  final data = Pointer<Int64>.fromAddress(dataOf);
  final out = Pointer<Int32>.fromAddress(target);
  for (var i = from; i < to; i++) {
    final chunk = source[i];
    out[i - from] =
        chunk < 0 ? 0 : Pointer<Int32>.fromAddress(data[chunk])[row[i]];
  }
}

/// Output rows [from] to [to] of 8-byte values into [target], as
/// [plannedGather32] does.
void plannedGather64(
    int sources, int rows, int from, int to, int dataOf, int target) {
  final source = Pointer<Int32>.fromAddress(sources);
  final row = Pointer<Int32>.fromAddress(rows);
  final data = Pointer<Int64>.fromAddress(dataOf);
  final out = Pointer<Int64>.fromAddress(target);
  for (var i = from; i < to; i++) {
    final chunk = source[i];
    out[i - from] =
        chunk < 0 ? 0 : Pointer<Int64>.fromAddress(data[chunk])[row[i]];
  }
}

/// Output rows [from] to [to] as flag bits into the words at [target],
/// row [from] at bit 0, from the chunk flag words listed at [flagsOf];
/// returns whether any bit is set. With [missing], a row with no source
/// also sets its bit, so the flags mark missing values.
bool plannedBits(int sources, int rows, int from, int to, int flagsOf,
    int target, bool missing) {
  final source = Pointer<Int32>.fromAddress(sources);
  final row = Pointer<Int32>.fromAddress(rows);
  final flags = Pointer<Int64>.fromAddress(flagsOf);
  final out = Pointer<Uint32>.fromAddress(target);
  var word = 0;
  var any = false;
  for (var i = from; i < to; i++) {
    final j = i - from;
    final chunk = source[i];
    bool set;
    if (chunk < 0) {
      set = missing;
    } else {
      final words = flags[chunk];
      final r = row[i];
      set = words != 0 &&
          (Pointer<Uint32>.fromAddress(words)[r >> 5] >> (r & 31)) & 1 != 0;
    }
    if (set) {
      word |= 1 << (j & 31);
      any = true;
    }
    if (j & 31 == 31) {
      out[j >> 5] = word;
      word = 0;
    }
  }
  final count = to - from;
  if (count & 31 != 0) out[count >> 5] = word;
  return any;
}

/// The UTF-8 bytes output rows [from] to [to] take, from the chunk row
/// offsets listed at [offsetsOf].
int plannedTextBytes(int sources, int rows, int from, int to, int offsetsOf) {
  final source = Pointer<Int32>.fromAddress(sources);
  final row = Pointer<Int32>.fromAddress(rows);
  final offsets = Pointer<Int64>.fromAddress(offsetsOf);
  var total = 0;
  for (var i = from; i < to; i++) {
    final chunk = source[i];
    if (chunk < 0) continue;
    final at = Pointer<Int32>.fromAddress(offsets[chunk]);
    final r = row[i];
    total += at[r + 1] - at[r];
  }
  return total;
}

/// Output rows [from] to [to] of text into [targetBytes], with row
/// offsets from 0 into [targetOffsets], from the chunk bytes and row
/// offsets listed at [bytesOf] and [offsetsOf]; a row with no source is
/// empty.
void plannedGatherText(int sources, int rows, int from, int to, int bytesOf,
    int offsetsOf, int targetBytes, int targetOffsets) {
  final source = Pointer<Int32>.fromAddress(sources);
  final row = Pointer<Int32>.fromAddress(rows);
  final bytes = Pointer<Int64>.fromAddress(bytesOf);
  final offsets = Pointer<Int64>.fromAddress(offsetsOf);
  final out = Pointer<Uint8>.fromAddress(targetBytes);
  final ends = Pointer<Int32>.fromAddress(targetOffsets);
  var at = 0;
  ends[0] = 0;
  for (var i = from; i < to; i++) {
    final chunk = source[i];
    if (chunk >= 0) {
      final starts = Pointer<Int32>.fromAddress(offsets[chunk]);
      final text = Pointer<Uint8>.fromAddress(bytes[chunk]);
      final r = row[i];
      final end = starts[r + 1];
      for (var b = starts[r]; b < end; b++) {
        out[at++] = text[b];
      }
    }
    ends[i - from + 1] = at;
  }
}

// planning a join, for workers: each row of a chunk has a key id, -1 for
// a deleted row and -2 for a missing key; [starts] lists, per key id
// below [known], where its matches begin in the other table's match list

/// How many result rows [length] key ids at [ids] give: each row's
/// matches, or one row for no match unless [onlyMatches]. Marks each
/// matched id in the bytes at [seen] when it is not 0.
int planCount(
    int ids, int length, int starts, int known, bool onlyMatches, int seen) {
  final id = Pointer<Int32>.fromAddress(ids);
  final start = Pointer<Int32>.fromAddress(starts);
  final marks = Pointer<Uint8>.fromAddress(seen);
  var count = 0;
  for (var r = 0; r < length; r++) {
    final key = id[r];
    if (key == -1) continue;
    final matches = key >= 0 && key < known ? start[key + 1] - start[key] : 0;
    if (matches > 0) {
      count += matches;
      if (seen != 0) marks[key] = 1;
    } else if (!onlyMatches) {
      count++;
    }
  }
  return count;
}

/// Writes the result rows of chunk [chunk]'s [length] key ids at [ids]
/// from result row [at]: each match in order, as a chunk and row of the
/// other table from [matchChunk] and [matchRow], or no row.
void planFill(
    int ids,
    int length,
    int chunk,
    int starts,
    int matchChunk,
    int matchRow,
    int known,
    bool onlyMatches,
    int at,
    int leftSource,
    int leftRow,
    int rightSource,
    int rightRow) {
  final id = Pointer<Int32>.fromAddress(ids);
  final start = Pointer<Int32>.fromAddress(starts);
  final otherChunk = Pointer<Int32>.fromAddress(matchChunk);
  final otherRow = Pointer<Int32>.fromAddress(matchRow);
  final ls = Pointer<Int32>.fromAddress(leftSource);
  final lr = Pointer<Int32>.fromAddress(leftRow);
  final rs = Pointer<Int32>.fromAddress(rightSource);
  final rr = Pointer<Int32>.fromAddress(rightRow);
  for (var r = 0; r < length; r++) {
    final key = id[r];
    if (key == -1) continue;
    final first = key >= 0 && key < known ? start[key] : 0;
    final last = key >= 0 && key < known ? start[key + 1] : 0;
    if (first == last) {
      if (onlyMatches) continue;
      ls[at] = chunk;
      lr[at] = r;
      rs[at++] = -1;
      continue;
    }
    for (var match = first; match < last; match++) {
      ls[at] = chunk;
      lr[at] = r;
      rs[at] = otherChunk[match];
      rr[at++] = otherRow[match];
    }
  }
}

// looking text keys up in a finished hash table, for workers: the table
// has [mask] + 1 slots of four numbers, a key's hash, where its bytes
// start in the key bytes, their length, and its id, or -1 for an empty
// slot. Hashes match the key encoder's: the same mix, read four bytes at
// a time, keeping 31 bits.

/// The id of the text from [start] to [end] of [text], which [data]
/// views, in the table at [slots] with key bytes [keys], viewed by
/// [keyData]; -3 when the table lacks it.
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:prefer-inline')
int _textId(Uint8List text, ByteData data, int start, int end,
    Pointer<Int32> slots, int mask, Uint8List keys, ByteData keyData) {
  // the key encoder's hash, kept to 31 bits
  var h = (end - start) * 0x9e3779b97f4a7c15;
  var at = start;
  while (at + 4 <= end) {
    h = (h ^ data.getUint32(at, Endian.little)) * 0xff51afd7ed558ccd;
    h ^= h >>> 29;
    at += 4;
  }
  var tail = 0;
  var shift = 0;
  while (at < end) {
    tail |= text[at++] << shift;
    shift += 8;
  }
  h = (h ^ tail) * 0xc4ceb9fe1a85ec53;
  h ^= h >>> 32;
  final hash = h & 0x7fffffff;
  final keyLength = end - start;
  var slot = hash & mask;
  while (true) {
    final at = slot * 4;
    final found = slots[at + 3];
    if (found < 0) return -3;
    if (slots[at] == hash && slots[at + 2] == keyLength) {
      var a = start;
      var k = slots[at + 1];
      var same = true;
      while (a + 4 <= end) {
        if (data.getUint32(a, Endian.little) !=
            keyData.getUint32(k, Endian.little)) {
          same = false;
          break;
        }
        a += 4;
        k += 4;
      }
      while (same && a < end) {
        if (text[a++] != keys[k++]) same = false;
      }
      if (same) return found;
    }
    slot = (slot + 1) & mask;
  }
}

/// Writes the key id of each of [length] text rows, bytes at [bytes] with
/// [length] + 1 offsets at [offsets], to [out]: -1 for a deleted row
/// (flags at [deleted], or 0), -2 for a missing key (flags at [nulls], or
/// 0), -3 for a key the table at [table], with key bytes at [arena], lacks.
@pragma('vm:unsafe:no-bounds-checks')
void lookupText(int bytes, int offsets, int length, int nulls, int deleted,
    int table, int mask, int arena, int arenaLength, int out) {
  final offset = Pointer<Int32>.fromAddress(offsets);
  final byteLength = offset[length];
  final text = Pointer<Uint8>.fromAddress(bytes).asTypedList(byteLength);
  final data = text.buffer.asByteData(text.offsetInBytes, byteLength);
  final keys = Pointer<Uint8>.fromAddress(arena).asTypedList(arenaLength);
  final keyData = keys.buffer.asByteData(keys.offsetInBytes, arenaLength);
  final slots = Pointer<Int32>.fromAddress(table);
  final gone = Pointer<Uint32>.fromAddress(deleted);
  final missing = Pointer<Uint32>.fromAddress(nulls);
  final ids = Pointer<Int32>.fromAddress(out);
  for (var row = 0; row < length; row++) {
    if (deleted != 0 && _flagAt(gone, row)) {
      ids[row] = -1;
    } else if (nulls != 0 && _flagAt(missing, row)) {
      ids[row] = -2;
    } else {
      ids[row] = _textId(
          text, data, offset[row], offset[row + 1], slots, mask, keys, keyData);
    }
  }
}

/// Sets the flag in [words] of each of [length] text rows, bytes at
/// [bytes] with [length] + 1 offsets at [offsets], whose text the table
/// at [table], with key bytes at [arena], has. Rows flagged missing at
/// [nulls], unless it is 0, stay unset.
@pragma('vm:unsafe:no-bounds-checks')
void foundText(int bytes, int offsets, int length, int nulls, int table,
    int mask, int arena, int arenaLength, Uint32List words) {
  final offset = Pointer<Int32>.fromAddress(offsets);
  final byteLength = offset[length];
  final text = Pointer<Uint8>.fromAddress(bytes).asTypedList(byteLength);
  final data = text.buffer.asByteData(text.offsetInBytes, byteLength);
  final keys = Pointer<Uint8>.fromAddress(arena).asTypedList(arenaLength);
  final keyData = keys.buffer.asByteData(keys.offsetInBytes, arenaLength);
  final slots = Pointer<Int32>.fromAddress(table);
  final missing = Pointer<Uint32>.fromAddress(nulls);
  for (var row = 0; row < length; row++) {
    if (nulls != 0 && _flagAt(missing, row)) continue;
    final id = _textId(
        text, data, offset[row], offset[row + 1], slots, mask, keys, keyData);
    if (id >= 0) words[row >> 5] |= 1 << (row & 31);
  }
}

// the OS's own lock and condition variable

const int _lockBytes = 128;
const int _errorBytes = 2048;

final class _Windows {
  static final DynamicLibrary _kernel = DynamicLibrary.open('kernel32.dll');
  static final initLock = _kernel.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('InitializeSRWLock');
  static final lock = _kernel.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('AcquireSRWLockExclusive');
  static final unlock = _kernel.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('ReleaseSRWLockExclusive');
  static final initCondition = _kernel.lookupFunction<
      Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('InitializeConditionVariable');
  static final wait = _kernel.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Void>, Uint32, Uint32),
      int Function(
          Pointer<Void>, Pointer<Void>, int, int)>('SleepConditionVariableSRW');
  static final wakeAll = _kernel.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('WakeAllConditionVariable');
}

final class _Posix {
  static final initLock = _libc.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Void>),
      int Function(Pointer<Void>, Pointer<Void>)>('pthread_mutex_init');
  static final lock = _libc.lookupFunction<Int32 Function(Pointer<Void>),
      int Function(Pointer<Void>)>('pthread_mutex_lock');
  static final unlock = _libc.lookupFunction<Int32 Function(Pointer<Void>),
      int Function(Pointer<Void>)>('pthread_mutex_unlock');
  static final initCondition = _libc.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Void>),
      int Function(Pointer<Void>, Pointer<Void>)>('pthread_cond_init');
  static final wait = _libc.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Void>),
      int Function(Pointer<Void>, Pointer<Void>)>('pthread_cond_wait');
  static final wakeAll = _libc.lookupFunction<Int32 Function(Pointer<Void>),
      int Function(Pointer<Void>)>('pthread_cond_broadcast');
}

/// A countdown one isolate waits on while others count it down, in native
/// memory so every isolate can reach it by [address].
///
/// The lock also orders memory: whatever a worker wrote before counting
/// down is visible to the waiter once [wait] returns.
final class Latch {
  /// Where the latch lives; pass it to other isolates and rebuild it there
  /// with [Latch.at].
  final int address;

  Latch._(this.address);

  /// A new latch. It is never freed; a pool keeps one for its lifetime.
  factory Latch() {
    final memory = _allocate(2 * _lockBytes + 16 + _errorBytes);
    final latch = Latch._(memory.address);
    if (_windows) {
      _Windows.initLock(latch._lock);
      _Windows.initCondition(latch._condition);
    } else {
      _Posix.initLock(latch._lock, nullptr);
      _Posix.initCondition(latch._condition, nullptr);
    }
    latch._count.value = 0;
    latch._errorLength.value = 0;
    return latch;
  }

  /// The latch at [address], made by another isolate.
  factory Latch.at(int address) => Latch._(address);

  Pointer<Void> get _lock => Pointer<Void>.fromAddress(address);

  Pointer<Void> get _condition =>
      Pointer<Void>.fromAddress(address + _lockBytes);

  Pointer<Int64> get _count =>
      Pointer<Int64>.fromAddress(address + 2 * _lockBytes);

  // the first failure's message, as UTF-8
  Pointer<Int64> get _errorLength =>
      Pointer<Int64>.fromAddress(address + 2 * _lockBytes + 8);

  Uint8List get _error =>
      Pointer<Uint8>.fromAddress(address + 2 * _lockBytes + 16)
          .asTypedList(_errorBytes);

  void _acquire() => _windows ? _Windows.lock(_lock) : _Posix.lock(_lock);

  void _release() => _windows ? _Windows.unlock(_lock) : _Posix.unlock(_lock);

  /// Sets the count before handing out [count] jobs.
  void reset(int count) {
    _acquire();
    _count.value = count;
    _errorLength.value = 0;
    _release();
  }

  /// Counts one job done, waking the waiter after the last. A job that
  /// failed passes its [error], and the first one is kept for [wait].
  void countDown({List<int>? error}) {
    _acquire();
    if (error != null && _errorLength.value == 0) {
      final length = error.length < _errorBytes ? error.length : _errorBytes;
      _error.setRange(0, length, error);
      _errorLength.value = length;
    }
    final left = --_count.value;
    if (left == 0) {
      _windows ? _Windows.wakeAll(_condition) : _Posix.wakeAll(_condition);
    }
    _release();
  }

  /// Blocks this isolate until the count reaches zero; returns the first
  /// failure's message, as UTF-8, or `null` when every job succeeded.
  Uint8List? wait() {
    _acquire();
    while (_count.value > 0) {
      if (_windows) {
        _Windows.wait(_condition, _lock, 0xFFFFFFFF, 0);
      } else {
        _Posix.wait(_condition, _lock);
      }
    }
    final length = _errorLength.value;
    final error =
        length == 0 ? null : Uint8List.fromList(_error.sublist(0, length));
    _release();
    return error;
  }
}

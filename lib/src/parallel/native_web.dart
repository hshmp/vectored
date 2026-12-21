// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

// Stands in for native_io.dart where dart:ffi doesn't exist, such as on
// the web: there is no native memory, so work stays on one core.
import 'dart:typed_data';

/// Whether native memory and cross-isolate waiting are available.
const bool nativeAvailable = false;

Never _unsupported() =>
    throw UnsupportedError('Worker pools need dart:ffi, which the web lacks');

int? addressOf(TypedData list) => null;

Int32List ownedInt32(int length, {bool zeroed = true}) => _unsupported();
Int64List ownedInt64(int length, {bool zeroed = true}) => _unsupported();
Float32List ownedFloat32(int length, {bool zeroed = true}) => _unsupported();
Float64List ownedFloat64(int length, {bool zeroed = true}) => _unsupported();
Uint32List ownedUint32(int length, {bool zeroed = true}) => _unsupported();
Uint8List ownedUint8(int length, {bool zeroed = true}) => _unsupported();

void markAddress(TypedData view, int address) => _unsupported();

Int32List viewInt32(int address, int length) => _unsupported();
Int64List viewInt64(int address, int length) => _unsupported();
Float32List viewFloat32(int address, int length) => _unsupported();
Float64List viewFloat64(int address, int length) => _unsupported();
Uint32List viewUint32(int address, int length) => _unsupported();
Uint8List viewUint8(int address, int length) => _unsupported();
int allocateRaw(int bytes) => _unsupported();
Uint8List adoptBytes(int address, int length) => _unsupported();

void gather32(int source, int target, Int32List rows, int count) =>
    _unsupported();
void gather64(int source, int target, Int32List rows, int count) =>
    _unsupported();
void gatherBits(int source, int target, Int32List rows, int count) =>
    _unsupported();
int textBytes(int offsets, Int32List rows, int count) => _unsupported();
void gatherText(int bytes, int offsets, int byteLength, Int32List rows,
        int count, int targetBytes, int targetOffsets) =>
    _unsupported();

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
        Int32List fresh) =>
    _unsupported();
void clearPlaces(Int32List fresh, int count, int wholes, int errors, int counts,
        int seen) =>
    _unsupported();
void slotCount(Int32List places, int length, int nulls, int counts) =>
    _unsupported();
void slotSumWhole(Int32List places, int length, int values, bool longValues,
        int nulls, int totals, int counts) =>
    _unsupported();
void slotSumDecimal(Int32List places, int length, int values, bool floatValues,
        int nulls, int totals, int errors, int counts) =>
    _unsupported();
void slotExtremeWhole(Int32List places, int length, int values, bool longValues,
        int nulls, int best, int seen, bool smaller) =>
    _unsupported();
void slotExtremeDecimal(Int32List places, int length, int values,
        bool floatValues, int nulls, int best, int seen, bool smaller) =>
    _unsupported();
void fillInt32(int address, int count, int value) => _unsupported();

void plannedGather32(
        int sources, int rows, int from, int to, int dataOf, int target) =>
    _unsupported();
void plannedGather64(
        int sources, int rows, int from, int to, int dataOf, int target) =>
    _unsupported();
bool plannedBits(int sources, int rows, int from, int to, int flagsOf,
        int target, bool missing) =>
    _unsupported();
int plannedTextBytes(int sources, int rows, int from, int to, int offsetsOf) =>
    _unsupported();
void plannedGatherText(int sources, int rows, int from, int to, int bytesOf,
        int offsetsOf, int targetBytes, int targetOffsets) =>
    _unsupported();

int planCount(int ids, int length, int starts, int known, bool onlyMatches,
        int seen) =>
    _unsupported();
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
        int rightRow) =>
    _unsupported();

void lookupText(int bytes, int offsets, int length, int nulls, int deleted,
        int table, int mask, int arena, int arenaLength, int out) =>
    _unsupported();

void foundText(int bytes, int offsets, int length, int nulls, int table,
        int mask, int arena, int arenaLength, Uint32List words) =>
    _unsupported();

final class Latch {
  final int address = 0;

  factory Latch() => _unsupported();

  factory Latch.at(int address) => _unsupported();

  void reset(int count) => _unsupported();

  void countDown({List<int>? error}) => _unsupported();

  Uint8List? wait() => _unsupported();
}

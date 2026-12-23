import 'dart:async';
import 'dart:math' as math;

import 'package:jaspr/jaspr.dart';
import 'package:vectored/vectored.dart';

import 'md_button.dart';
import 'md_checkbox.dart';
import 'md_icon.dart';
import 'md_select.dart';
import 'md_switch.dart';
import 'table_flip.dart';

enum _SortField { problem, lang, accepted, runtime, memory, compute }

class _DisplayRow {
  final int id;
  final int liveIndex;
  final String problem;
  final String lang;
  final bool accepted;
  final double runtime;
  final double memory;

  const _DisplayRow({
    required this.id,
    required this.liveIndex,
    required this.problem,
    required this.lang,
    required this.accepted,
    required this.runtime,
    required this.memory,
  });

  double get mbSeconds => (runtime * memory) / 1000.0;
}

const _languages = ['Dart', 'Rust', 'C++', 'Python'];
const _rangeAggNames = ['Sum', 'Mean', 'Max', 'Min', 'Spread', 'Std dev'];
const _scalePresets = [10000, 50000, 100000];
const _pageSize = 10;

const _problems = [
  'Two Sum',
  'LRU Cache',
  'Trapping Rain Water',
  'Merge K Sorted Lists',
  'Median of Two Sorted Arrays',
  'Word Ladder',
  'Edit Distance',
  'Valid Parentheses',
  'Course Schedule',
  'Longest Palindromic Substring',
  'Serialize and Deserialize Binary Tree',
  'Regular Expression Matching',
  'Sliding Window Maximum',
  'Binary Tree Maximum Path Sum',
  'Burst Balloons',
  'N-Queens',
];

final _idCol = Column.ints('id');
final _problemCol = Column.strings('problem');
final _langCol = Column.strings('lang');
final _acceptedCol = Column.bools('accepted');
final _runtimeCol = Column.doubles('runtime_ms');
final _memoryCol = Column.doubles('memory_mb');
final _mbSecondsExpr = (_runtimeCol * _memoryCol) / 1000.0;
final _meanRuntimeAgg = _runtimeCol.mean();
final _rowCountAgg = Agg.count();

/// O(1) invertible algebraic CommGroup counting `true` values in [_acceptedCol].
final _acceptedCountMonoid = CommGroup<bool, int, int>.of(
  identity: 0,
  lift: (v) => v ? 1 : 0,
  combine: (a, b) => a + b,
  inverse: (a) => -a,
  result: (s) => s,
);
final _acceptedCountAgg = _acceptedCountMonoid.over(_acceptedCol);

/// Live Material Design 2 LeetCode submissions workbench backed by
/// `package:vectored` in WebAssembly (10k to 100k rows).
class EditableWorkbench extends StatefulComponent {
  final bool compact;

  const EditableWorkbench({this.compact = false, super.key});

  @override
  State<EditableWorkbench> createState() => _EditableWorkbenchState();
}

class _EditableWorkbenchState extends State<EditableWorkbench> {
  static const _tableId = 'vectored-workbench-table';

  late DataFrame _frame;
  late LiveGroupBy _liveGroups;
  final Map<String, RangeTotals<num?>> _rangeTrees = {};
  late SortedIndex<double?> _computeIndex;
  late SortedIndex<double?> _runtimeIndex;
  late SortedIndex<double?> _memoryIndex;

  // Sorted list of deleted original ordinals (id - 1) for O(log D) id -> liveIndex.
  final List<int> _deletedOrdinals = [];
  final Set<int> _selectedIds = {};
  final Set<int> _deletingIds = {};

  int _rowPreset = 50000;
  int _nextId = 1;
  int _page = 0;
  String _search = '';
  String? _langFilter;
  String _rangeAggName = 'Mean';
  bool _rangeAggMenuOpen = false;
  _SortField _sortField = _SortField.compute;
  bool _sortDesc = true;
  int _rangeStart = 0;
  int _rangeEnd = 24999;
  int _revision = 0;
  int _tableTransitionTick = 0;
  String _tableTransitionKind = '';
  int? _lastEditedRowId;
  int? _openSelectRowId;
  String _lastTimingLabel = '';
  String _snackbarText = '';
  bool _snackbarVisible = false;
  Timer? _snackbarTimer;

  // Cached cross-filtered metrics (invalidated on filter or data revision).
  String _cachedFilterSig = '';
  int _filteredRowCount = 0;
  double _filteredTotalMbSec = 0.0;
  double _filteredMeanRuntime = 0.0;
  double _filteredAcceptedPct = 0.0;

  @override
  void initState() {
    super.initState();
    _initFrame(_rowPreset);
  }

  @override
  void dispose() {
    _snackbarTimer?.cancel();
    super.dispose();
  }

  void _initFrame(int count) {
    final sw = Stopwatch()..start();
    final ids = List<int>.filled(count, 0);
    final problems = List<String>.filled(count, '');
    final langs = List<String>.filled(count, '');
    final acceptedList = List<bool>.filled(count, false);
    final runtimes = List<double>.filled(count, 0.0);
    final memories = List<double>.filled(count, 0.0);

    var seed = 0x4F29B7C;
    for (var i = 0; i < count; i++) {
      seed = (seed * 1664525 + 1013904223) & 0x7FFFFFFF;
      final problem = _problems[(seed >> 5) % _problems.length];
      final langIdx = (seed >> 13) % _languages.length;
      final lang = _languages[langIdx];

      // Gentle contest-rush wave across submission order so the 24 segment-tree
      // slices show realistic peaks and troughs.
      final phase = (i / count) * math.pi * 6.0;
      final wave = 0.78 + 0.36 * (0.5 + 0.5 * math.sin(phase));

      final rJitter = ((seed >> 2) % 1000) / 1000.0;
      final mJitter = ((seed >> 17) % 1000) / 1000.0;
      final accRoll = ((seed >> 9) % 1000) / 1000.0;

      final (baseRt, spanRt, baseMem, spanMem, accRate) = switch (langIdx) {
        0 => (12.0, 58.0, 14.0, 20.0, 0.72), // Dart
        1 => (4.0, 32.0, 2.5, 11.0, 0.68), // Rust
        2 => (6.0, 38.0, 4.5, 14.0, 0.61), // C++
        _ => (48.0, 210.0, 18.0, 30.0, 0.57), // Python
      };

      final rt = ((baseRt + spanRt * rJitter * wave) * 10).round() / 10.0;
      final mem = ((baseMem + spanMem * mJitter) * 10).round() / 10.0;

      ids[i] = i + 1;
      problems[i] = problem;
      langs[i] = lang;
      acceptedList[i] = accRoll < accRate;
      runtimes[i] = rt;
      memories[i] = mem;
    }

    _frame = DataFrame.of(
      [
        _idCol.of(ids),
        _problemCol.of(problems),
        _langCol.of(langs),
        _acceptedCol.of(acceptedList),
        _runtimeCol.of(runtimes),
        _memoryCol.of(memories),
      ],
      chunkSize: 1024,
      tracked: [_runtimeCol, _memoryCol],
    );

    _frame.track(_mbSecondsExpr);
    _frame.track(_acceptedCountAgg);
    _liveGroups = _frame.groupBy([_langCol]).live([_rowCountAgg, _meanRuntimeAgg]);
    _rangeTrees.clear();
    _computeIndex = _frame.index(_mbSecondsExpr);
    _runtimeIndex = _frame.index(_runtimeCol);
    _memoryIndex = _frame.index(_memoryCol);

    // Warm all live structures once.
    _frame.sum(_mbSecondsExpr);
    _frame.mean(_runtimeCol);
    _frame.compute(_acceptedCountAgg);
    _liveGroups.toFrame();
    _activeRangeTree().over(0, count - 1);
    _computeIndex.highest(_pageSize);

    sw.stop();

    _rowPreset = count;
    _nextId = count + 1;
    _deletedOrdinals.clear();
    _selectedIds.clear();
    _deletingIds.clear();
    _openSelectRowId = null;
    _rangeAggMenuOpen = false;
    _lastEditedRowId = null;
    _cachedFilterSig = '';
    _page = 0;
    _rangeStart = (count * 0.2).round();
    _rangeEnd = (count * 0.7).round();
    _lastTimingLabel =
        'Loaded ${_formatInt(count)} submissions + warmed live indexes in ${_formatUs(sw.elapsedMicroseconds)}';
  }

  RangeTotals<num?> _activeRangeTree() {
    return _rangeTrees.putIfAbsent(_rangeAggName, () {
      return switch (_rangeAggName) {
        'Mean' => _frame.ranges(_mbSecondsExpr.mean()),
        'Max' => _frame.ranges(_mbSecondsExpr.max()),
        'Min' => _frame.ranges(_mbSecondsExpr.min()),
        'Spread' => _frame.ranges(_mbSecondsExpr.max() - _mbSecondsExpr.min()),
        'Std dev' => _frame.ranges(_mbSecondsExpr.standardDeviation()),
        _ => _frame.ranges(_mbSecondsExpr.sum()),
      };
    });
  }

  /// Exact live row index of [id] in [_frame] in O(log(#deletes)).
  int _liveIndexOf(int id) {
    final ord = id - 1;
    var lo = 0;
    var hi = _deletedOrdinals.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_deletedOrdinals[mid] < ord) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return ord - lo;
  }

  void _recordDeletedOrdinal(int id) {
    final ord = id - 1;
    var lo = 0;
    var hi = _deletedOrdinals.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_deletedOrdinals[mid] < ord) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    _deletedOrdinals.insert(lo, ord);
  }

  void _notify(String message) {
    _snackbarTimer?.cancel();
    setState(() {
      _snackbarText = message;
      _snackbarVisible = true;
    });
    _snackbarTimer = Timer(const Duration(milliseconds: 2600), () {
      if (mounted) {
        setState(() => _snackbarVisible = false);
      }
    });
  }

  void _withFlip(VoidCallback mutate, {String transitionKind = ''}) {
    final prev = captureTableRowPositions(_tableId);
    setState(() {
      mutate();
      if (transitionKind.isNotEmpty) {
        _tableTransitionKind = transitionKind;
        _tableTransitionTick++;
      }
    });
    animateTableRowReorder(_tableId, prev);
  }

  void _switchScale(int count) {
    if (count == _rowPreset && _deletedOrdinals.isEmpty) return;
    _withFlip(
      () {
        _search = '';
        _langFilter = null;
        _initFrame(count);
        _revision++;
      },
      transitionKind: 'dissolve',
    );
    _notify('Loaded ${_formatInt(count)} submissions into Vectored');
  }

  void _toggleSort(_SortField field) {
    _withFlip(
      () {
        _openSelectRowId = null;
        _page = 0;
        if (_sortField == field) {
          _sortDesc = !_sortDesc;
        } else {
          _sortField = field;
          _sortDesc = field != _SortField.problem && field != _SortField.lang;
        }
      },
      transitionKind: 'dissolve',
    );
  }

  void _addRow() {
    final id = _nextId++;
    final lang = _languages[id % _languages.length];
    final problem = _problems[id % _problems.length];
    final rt = 24.0 + (id * 11) % 140;
    final mem = 12.5 + (id * 5) % 24;

    final sw = Stopwatch()..start();
    _withFlip(() {
      _frame.add((row) => row
        ..set(_idCol, id)
        ..set(_problemCol, problem)
        ..set(_langCol, lang)
        ..set(_acceptedCol, true)
        ..set(_runtimeCol, rt)
        ..set(_memoryCol, mem));
      _frame.sum(_mbSecondsExpr);
      _frame.mean(_runtimeCol);
      _frame.compute(_acceptedCountAgg);
      _clampRanges();
      _lastEditedRowId = id;
      _revision++;
      sw.stop();
      _lastTimingLabel =
          'Added submission + updated ${_formatInt(_frame.length)} rows in ${_formatUs(sw.elapsedMicroseconds)}';
    });
    _notify('Added "$problem" ($lang) in ${_formatUs(sw.elapsedMicroseconds)}');
  }

  void _burstEdits() {
    final total = _frame.length;
    if (total == 0) return;
    const edits = 250;
    final step = math.max(1, total ~/ edits);

    final sw = Stopwatch()..start();
    _withFlip(() {
      for (var k = 0; k < edits; k++) {
        final idx = (k * step + _revision * 13) % total;
        final curRt = _frame.get(_runtimeCol, idx);
        final nextRt = (((curRt + 27.5) % 260.0) + 5.0);
        _frame.set(_runtimeCol, idx, (nextRt * 10).round() / 10.0);
        if (k % 3 == 0) {
          _frame.set(_acceptedCol, idx, !_frame.get(_acceptedCol, idx));
        }
      }
      _frame.sum(_mbSecondsExpr);
      _frame.mean(_runtimeCol);
      _frame.compute(_acceptedCountAgg);
      _liveGroups.toFrame();
      _activeRangeTree().buckets(24);
      _revision++;
      sw.stop();
      final perEdit = sw.elapsedMicroseconds / edits;
      _lastTimingLabel =
          '$edits live edits across ${_formatInt(total)} rows in ${_formatUs(sw.elapsedMicroseconds)} (${_formatUs(perEdit)}/edit)';
    });
    _notify(
      '$edits edits across ${_formatInt(total)} rows in ${_formatUs(sw.elapsedMicroseconds)}',
    );
  }

  void _deleteRow(_DisplayRow row) {
    if (_deletingIds.contains(row.id)) return;
    setState(() {
      _deletingIds.add(row.id);
      if (_openSelectRowId == row.id) _openSelectRowId = null;
    });

    Timer(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      final sw = Stopwatch()..start();
      _withFlip(() {
        _deletingIds.remove(row.id);
        final liveIdx = _liveIndexOf(row.id);
        _frame.deleteRow(liveIdx);
        _recordDeletedOrdinal(row.id);
        _selectedIds.remove(row.id);
        _frame.sum(_mbSecondsExpr);
        _frame.compute(_acceptedCountAgg);
        _clampRanges();
        _revision++;
        sw.stop();
        _lastTimingLabel =
            'Deleted submission + updated ${_formatInt(_frame.length)} rows in ${_formatUs(sw.elapsedMicroseconds)}';
      });
      _notify('Removed "${row.problem}"');
    });
  }

  void _deleteSelected() {
    if (_selectedIds.isEmpty) return;
    final ids = _selectedIds.toList()..sort((a, b) => b.compareTo(a));
    final count = ids.length;
    setState(() {
      _deletingIds.addAll(ids);
      _openSelectRowId = null;
    });

    Timer(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      final sw = Stopwatch()..start();
      _withFlip(() {
        for (final id in ids) {
          _deletingIds.remove(id);
          final liveIdx = _liveIndexOf(id);
          _frame.deleteRow(liveIdx);
          _recordDeletedOrdinal(id);
        }
        _selectedIds.clear();
        _frame.sum(_mbSecondsExpr);
        _frame.compute(_acceptedCountAgg);
        _clampRanges();
        _revision++;
        sw.stop();
        _lastTimingLabel =
            'Deleted $count rows + updated ${_formatInt(_frame.length)} rows in ${_formatUs(sw.elapsedMicroseconds)}';
      });
      _notify('Removed $count selected ${count == 1 ? 'submission' : 'submissions'}');
    });
  }

  void _resetRows() {
    _withFlip(() {
      _search = '';
      _langFilter = null;
      _initFrame(_rowPreset);
      _revision++;
    });
    _notify('Reset ${_formatInt(_rowPreset)} submissions');
  }

  void _editProblem(_DisplayRow row, String value) {
    final sw = Stopwatch()..start();
    _withFlip(() {
      _frame.set(_problemCol, _liveIndexOf(row.id), value);
      _lastEditedRowId = row.id;
      _revision++;
      sw.stop();
      _lastTimingLabel =
          'Edited problem in ${_formatInt(_frame.length)}-row table in ${_formatUs(sw.elapsedMicroseconds)}';
    });
  }

  void _editLang(_DisplayRow row, String value) {
    final sw = Stopwatch()..start();
    _withFlip(() {
      _frame.set(_langCol, _liveIndexOf(row.id), value);
      _liveGroups.toFrame();
      _openSelectRowId = null;
      _lastEditedRowId = row.id;
      _revision++;
      sw.stop();
      _lastTimingLabel =
          'Changed language + updated live groupBy across ${_formatInt(_frame.length)} rows in ${_formatUs(sw.elapsedMicroseconds)}';
    });
  }

  void _toggleAccepted(_DisplayRow row) {
    final sw = Stopwatch()..start();
    _withFlip(() {
      _frame.set(_acceptedCol, _liveIndexOf(row.id), !row.accepted);
      _frame.compute(_acceptedCountAgg);
      _lastEditedRowId = row.id;
      _revision++;
      sw.stop();
      _lastTimingLabel =
          'Toggled accepted + updated CommGroup across ${_formatInt(_frame.length)} rows in ${_formatUs(sw.elapsedMicroseconds)}';
    });
  }

  void _editRuntime(_DisplayRow row, String value) {
    final parsed = double.tryParse(value);
    if (parsed == null || parsed < 0) return;
    final sw = Stopwatch()..start();
    _withFlip(() {
      _frame.set(_runtimeCol, _liveIndexOf(row.id), parsed);
      _frame.sum(_mbSecondsExpr);
      _frame.mean(_runtimeCol);
      _liveGroups.toFrame();
      _lastEditedRowId = row.id;
      _revision++;
      sw.stop();
      _lastTimingLabel =
          'Edited runtime + updated totals/groups/index across ${_formatInt(_frame.length)} rows in ${_formatUs(sw.elapsedMicroseconds)}';
    });
  }

  void _editMemory(_DisplayRow row, String value) {
    final parsed = double.tryParse(value);
    if (parsed == null || parsed < 0) return;
    final sw = Stopwatch()..start();
    _withFlip(() {
      _frame.set(_memoryCol, _liveIndexOf(row.id), parsed);
      _frame.sum(_mbSecondsExpr);
      _lastEditedRowId = row.id;
      _revision++;
      sw.stop();
      _lastTimingLabel =
          'Edited memory + updated MB-seconds across ${_formatInt(_frame.length)} rows in ${_formatUs(sw.elapsedMicroseconds)}';
    });
  }

  void _clampRanges() {
    final len = _frame.length;
    if (len == 0) {
      _rangeStart = 0;
      _rangeEnd = 0;
    } else {
      _rangeEnd = math.min(_rangeEnd, len - 1);
      _rangeStart = math.min(_rangeStart, _rangeEnd);
    }
  }

  (List<_DisplayRow>, int) _queryPage() {
    final query = _search.trim();
    final hasFilter = _langFilter != null || query.isNotEmpty;
    final start = _page * _pageSize;

    if (!hasFilter &&
        (_sortField == _SortField.compute ||
            _sortField == _SortField.runtime ||
            _sortField == _SortField.memory)) {
      final total = _frame.length;
      if (total == 0) return (const [], 0);
      final take = math.min(total, start + _pageSize);
      final DataFrameView view = switch (_sortField) {
        _SortField.compute => _sortDesc
            ? _computeIndex.highest(take)
            : _computeIndex.lowest(take),
        _SortField.runtime => _sortDesc
            ? _runtimeIndex.highest(take)
            : _runtimeIndex.lowest(take),
        _SortField.memory => _sortDesc
            ? _memoryIndex.highest(take)
            : _memoryIndex.lowest(take),
        _ => _computeIndex.highest(take),
      };
      return (_sliceView(view, start), total);
    }

    DataFrame source = _frame;
    if (hasFilter) {
      Condition? cond;
      if (_langFilter != null) {
        cond = _langCol.eq(_langFilter!);
      }
      if (query.isNotEmpty) {
        final searchCond =
            _problemCol.contains(query) | _langCol.contains(query);
        cond = cond == null ? searchCond : (cond & searchCond);
      }
      source = _frame.filter(cond!);
    }

    final total = source.length;
    if (total == 0) return (const [], 0);

    final sortKey = switch (_sortField) {
      _SortField.problem => _sortDesc ? _problemCol.desc : _problemCol.asc,
      _SortField.lang => _sortDesc ? _langCol.desc : _langCol.asc,
      _SortField.accepted => _sortDesc ? _acceptedCol.desc : _acceptedCol.asc,
      _SortField.runtime => _sortDesc ? _runtimeCol.desc : _runtimeCol.asc,
      _SortField.memory => _sortDesc ? _memoryCol.desc : _memoryCol.asc,
      _SortField.compute => _sortDesc ? _mbSecondsExpr.desc : _mbSecondsExpr.asc,
    };

    final take = math.min(total, start + _pageSize);
    final topDf = source.top(take, [sortKey]);
    final rows = <_DisplayRow>[];
    for (var i = start; i < topDf.length; i++) {
      final id = topDf.get(_idCol, i);
      rows.add(_DisplayRow(
        id: id,
        liveIndex: _liveIndexOf(id),
        problem: topDf.get(_problemCol, i),
        lang: topDf.get(_langCol, i),
        accepted: topDf.get(_acceptedCol, i),
        runtime: topDf.get(_runtimeCol, i),
        memory: topDf.get(_memoryCol, i),
      ));
    }
    return (rows, total);
  }

  List<_DisplayRow> _sliceView(DataFrameView view, int start) {
    final rows = <_DisplayRow>[];
    for (var i = start; i < view.length; i++) {
      final id = view.get(_idCol, i);
      rows.add(_DisplayRow(
        id: id,
        liveIndex: _liveIndexOf(id),
        problem: view.get(_problemCol, i),
        lang: view.get(_langCol, i),
        accepted: view.get(_acceptedCol, i),
        runtime: view.get(_runtimeCol, i),
        memory: view.get(_memoryCol, i),
      ));
    }
    return rows;
  }

  void _toggleSelectAll(List<_DisplayRow> visible) {
    final visibleIds = [for (final r in visible) r.id];
    final allSelected =
        visibleIds.isNotEmpty && visibleIds.every(_selectedIds.contains);
    setState(() {
      if (allSelected) {
        _selectedIds.removeAll(visibleIds);
      } else {
        _selectedIds.addAll(visibleIds);
      }
    });
  }

  void _toggleRowSelection(int id) {
    setState(() {
      if (!_selectedIds.remove(id)) {
        _selectedIds.add(id);
      }
    });
  }

  String _formatInt(int value) {
    final s = '$value';
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
      buf.write(s[i]);
    }
    return buf.toString();
  }

  String _formatFixed(double value, int digits) {
    final fixed = value.toStringAsFixed(digits);
    final dot = fixed.indexOf('.');
    final whole = dot == -1 ? fixed : fixed.substring(0, dot);
    final frac = dot == -1 ? '' : fixed.substring(dot);
    final buf = StringBuffer();
    for (var i = 0; i < whole.length; i++) {
      if (i > 0 && (whole.length - i) % 3 == 0 && whole[i - 1] != '-') {
        buf.write(',');
      }
      buf.write(whole[i]);
    }
    buf.write(frac);
    return buf.toString();
  }

  String _formatMbSec(double value) {
    if (value >= 1e6) return '${(value / 1e6).toStringAsFixed(2)}M';
    if (value >= 1e4) return '${(value / 1e3).toStringAsFixed(1)}k';
    return _formatFixed(value, 2);
  }

  String _formatMs(double value) => '${_formatFixed(value, 1)} ms';

  String _formatUs(num us) {
    if (us < 1000) return '${us.round()} \u00B5s';
    if (us < 100000) return '${(us / 1000).toStringAsFixed(2)} ms';
    if (us < 1000000) return '${(us / 1000).toStringAsFixed(1)} ms';
    return '${(us / 1000000).toStringAsFixed(2)} s';
  }

  void _syncFilteredMetrics() {
    final query = _search.trim();
    final hasFilter = _langFilter != null || query.isNotEmpty;
    if (!hasFilter) return;

    final sig = '$_revision|${_langFilter ?? ''}|$query';
    if (_cachedFilterSig == sig) return;
    _cachedFilterSig = sig;

    Condition? cond;
    if (_langFilter != null) {
      cond = _langCol.eq(_langFilter!);
    }
    if (query.isNotEmpty) {
      final searchCond =
          _problemCol.contains(query) | _langCol.contains(query);
      cond = cond == null ? searchCond : (cond & searchCond);
    }

    final filtered = _frame.filter(cond!);
    _filteredRowCount = filtered.length;
    if (_filteredRowCount == 0) {
      _filteredTotalMbSec = 0.0;
      _filteredMeanRuntime = 0.0;
      _filteredAcceptedPct = 0.0;
    } else {
      _filteredTotalMbSec = (filtered.sum(_mbSecondsExpr) as num).toDouble();
      _filteredMeanRuntime = filtered.mean(_runtimeCol) ?? 0.0;
      final accCount = filtered.compute(_acceptedCountAgg);
      _filteredAcceptedPct = (accCount / _filteredRowCount) * 100.0;
    }
  }

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final (visible, matchedTotal) = _queryPage();
    final totalRows = _frame.length;
    final maxPage = matchedTotal == 0 ? 0 : (matchedTotal - 1) ~/ _pageSize;
    if (_page > maxPage) _page = maxPage;

    final visibleSelectedCount =
        visible.where((r) => _selectedIds.contains(r.id)).length;
    final allVisibleSelected =
        visible.isNotEmpty && visibleSelectedCount == visible.length;
    final someVisibleSelected =
        visibleSelectedCount > 0 && visibleSelectedCount < visible.length;

    // O(1) tracked totals across ALL rows in the DataFrame.
    final allTotalMbSec = totalRows == 0
        ? 0.0
        : (_frame.sum(_mbSecondsExpr) as num).toDouble();
    final allMeanRuntime =
        totalRows == 0 ? 0.0 : (_frame.mean(_runtimeCol) ?? 0.0);
    final allAcceptedCount =
        totalRows == 0 ? 0 : _frame.compute(_acceptedCountAgg);
    final allAcceptedPct =
        totalRows == 0 ? 0.0 : (allAcceptedCount / totalRows) * 100.0;

    // Cross-filtered totals for the top 4 metric tiles.
    final query = _search.trim();
    final isCrossFiltered = _langFilter != null || query.isNotEmpty;
    _syncFilteredMetrics();

    final cardRows = isCrossFiltered ? _filteredRowCount : totalRows;
    final cardMbSec = isCrossFiltered ? _filteredTotalMbSec : allTotalMbSec;
    final cardMeanRuntime =
        isCrossFiltered ? _filteredMeanRuntime : allMeanRuntime;
    final cardAcceptedPct =
        isCrossFiltered ? _filteredAcceptedPct : allAcceptedPct;

    final filterScope = _langFilter != null && query.isNotEmpty
        ? '$_langFilter + search'
        : (_langFilter ?? 'Search filter');
    final rowSharePct = totalRows > 0
        ? (cardRows / totalRows * 100).toStringAsFixed(1)
        : '0.0';
    final mbSecSharePct = allTotalMbSec > 0
        ? (cardMbSec / allTotalMbSec * 100).toStringAsFixed(1)
        : '0.0';

    final rowsCaption = isCrossFiltered
        ? '$filterScope ($rowSharePct% of ${_formatInt(totalRows)})'
        : 'All languages';
    final mbSecCaption = isCrossFiltered
        ? '$filterScope ($mbSecSharePct% of total)'
        : 'All languages';
    final scopeCaption = isCrossFiltered ? filterScope : 'All languages';

    // Live grouped mean runtime by language across ALL rows.
    final groupFrame = _liveGroups.toFrame();
    final byLang = <String, (int, double)>{
      for (final l in _languages) l: (0, 0.0),
    };
    for (var i = 0; i < groupFrame.length; i++) {
      final langName = groupFrame.get(_langCol, i);
      final count = groupFrame.get(_rowCountAgg.column, i);
      final meanRt =
          (groupFrame.get(_meanRuntimeAgg.column, i) as num?)?.toDouble() ??
              0.0;
      byLang[langName] = (count, meanRt);
    }
    final maxGroupVal = byLang.values
        .map((v) => v.$2)
        .fold<double>(1.0, math.max);

    // Live segment-tree range query + 24 slices across submission order.
    final maxIdx = totalRows == 0 ? 0 : totalRows - 1;
    final safeStart = math.min(_rangeStart, maxIdx);
    final safeEnd = math.max(safeStart, math.min(_rangeEnd, maxIdx));

    final activeTree = _activeRangeTree();
    final rangeSw = Stopwatch()..start();
    final rangeVal = totalRows == 0
        ? 0.0
        : ((activeTree.over(safeStart, safeEnd) ?? 0.0).toDouble());
    rangeSw.stop();
    final rangeQueryUs = rangeSw.elapsedMicroseconds;

    const bucketCount = 24;
    final rawBuckets = totalRows == 0
        ? List<double>.filled(bucketCount, 0.0)
        : [
            for (final v in activeTree.buckets(bucketCount))
              (v ?? 0.0).toDouble(),
          ];
    final maxBucket = rawBuckets.fold<double>(1.0, math.max);
    final minBucket = rawBuckets.isEmpty ? 0.0 : rawBuckets.reduce(math.min);
    final useTightScale =
        _rangeAggName != 'Sum' && (maxBucket - minBucket) > 1e-6;
    final startBucket = totalRows == 0
        ? 0
        : ((safeStart / totalRows) * bucketCount)
            .floor()
            .clamp(0, bucketCount - 1);
    final endBucket = totalRows == 0
        ? 0
        : ((safeEnd / totalRows) * bucketCount)
            .floor()
            .clamp(0, bucketCount - 1);
    final formattedRangeVal = '${_formatMbSec(rangeVal)} MB·s';

    final hasSelection = _selectedIds.isNotEmpty;
    final pageFrom = matchedTotal == 0 ? 0 : _page * _pageSize + 1;
    final pageTo = math.min(matchedTotal, (_page + 1) * _pageSize);

    yield div([
      div(classes: 'md-card md-card--elevated workbench', [
        // Top Toolbar
        div(
          classes: hasSelection
              ? 'workbench__toolbar workbench__toolbar--selected'
              : 'workbench__toolbar',
          [
            if (hasSelection) ...[
              div(classes: 'workbench__toolbar-group', [
                span(classes: 'workbench__selection-count', [
                  text('${_selectedIds.length} selected'),
                ]),
              ]),
              div(classes: 'workbench__toolbar-group', [
                MdButton(
                  label: 'Clear',
                  variant: MdButtonVariant.text,
                  dense: true,
                  onPressed: () => setState(() => _selectedIds.clear()),
                ),
                MdButton(
                  label: 'Delete selected',
                  icon: 'delete',
                  variant: MdButtonVariant.tonal,
                  dense: true,
                  danger: true,
                  onPressed: _deleteSelected,
                ),
              ]),
            ] else ...[
              div(classes: 'workbench__toolbar-group workbench__toolbar-search', [
                div(classes: 'md-search', [
                  const MdIcon('search', size: 18),
                  input(
                    [],
                    classes: 'md-search__input',
                    type: InputType.text,
                    value: _search,
                    attributes: {
                      'placeholder': 'Filter ${_formatInt(totalRows)} submissions',
                      'aria-label': 'Filter submissions',
                    },
                    onInput: (value) => _withFlip(() {
                      _search = value.toString();
                      _page = 0;
                    }),
                  ),
                ]),
              ]),
              div(classes: 'workbench__toolbar-group', [
                MdButton(
                  label: 'Burst 250 edits',
                  icon: 'speed',
                  variant: MdButtonVariant.tonal,
                  dense: true,
                  onPressed: _burstEdits,
                ),
                MdButton(
                  label: 'Add row',
                  icon: 'add',
                  variant: MdButtonVariant.contained,
                  dense: true,
                  onPressed: _addRow,
                ),
                MdButton(
                  label: 'Reset',
                  icon: 'refresh',
                  variant: MdButtonVariant.outlined,
                  dense: true,
                  onPressed: _resetRows,
                ),
              ]),
            ],
          ],
        ),

        // Dataset scale chips + language filter chips
        div(classes: 'md-chips md-chips--split', [
          div(classes: 'md-chips__group', [
            const MdIcon('table_chart', size: 18),
            for (final preset in _scalePresets)
              _buildChip(
                '${preset ~/ 1000}k rows',
                _rowPreset == preset,
                () => _switchScale(preset),
              ),
          ]),
          div(classes: 'md-chips__group', [
            const MdIcon('filter_list', size: 18),
            _buildChip('All languages', _langFilter == null, () {
              _withFlip(() {
                _langFilter = null;
                _page = 0;
              });
            }),
            for (final lang in _languages)
              _buildChip(lang, _langFilter == lang, () {
                _withFlip(() {
                  _langFilter = _langFilter == lang ? null : lang;
                  _page = 0;
                });
              }),
          ]),
        ]),

        // Live telemetry strip
        div(classes: 'telemetry-bar', [
          const MdIcon('speed', size: 16),
          span(classes: 'telemetry-bar__text', [text(_lastTimingLabel)]),
        ]),

        // Live cross-filtering summary metric strip
        div(classes: 'metrics-grid', [
          _metricTile(
            'Submissions',
            _formatInt(cardRows),
            'table_chart',
            caption: rowsCaption,
            filtered: isCrossFiltered,
          ),
          _metricTile(
            'Space-time',
            '${_formatMbSec(cardMbSec)} MB·s',
            'functions',
            caption: mbSecCaption,
            filtered: isCrossFiltered,
          ),
          _metricTile(
            'Mean runtime',
            _formatMs(cardMeanRuntime),
            'tune',
            caption: scopeCaption,
            filtered: isCrossFiltered,
          ),
          _metricTile(
            'Accepted',
            '${cardAcceptedPct.toStringAsFixed(1)}%',
            'check',
            caption: scopeCaption,
            filtered: isCrossFiltered,
          ),
        ]),

        // MUI-aligned Editable Submissions Table
        div(classes: 'table-wrap', [
          table(id: _tableId, classes: 'md-table', [
            thead([
              tr([
                th(classes: 'col-checkbox', [
                  MdCheckbox(
                    checked: allVisibleSelected,
                    indeterminate: someVisibleSelected,
                    ariaLabel: 'Select all submissions on this page',
                    onChanged: () => _toggleSelectAll(visible),
                  ),
                ]),
                _sortHeader('Problem', _SortField.problem, extraClass: 'col-problem'),
                _sortHeader('Language', _SortField.lang, extraClass: 'col-lang'),
                _sortHeader('Accepted', _SortField.accepted, extraClass: 'col-accepted'),
                _sortHeader('Runtime (ms)', _SortField.runtime, numeric: true, extraClass: 'col-runtime'),
                _sortHeader('Memory (MB)', _SortField.memory, numeric: true, extraClass: 'col-memory'),
                _sortHeader('MB·s', _SortField.compute, numeric: true, extraClass: 'col-compute'),
                th(classes: 'col-action', []),
              ]),
            ]),
            tbody(
              key: ValueKey('tbody-$_tableTransitionKind-$_tableTransitionTick'),
              classes: _tableTransitionKind.isEmpty
                  ? null
                  : 'md-tbody--$_tableTransitionKind',
              [
                if (visible.isEmpty)
                  tr([
                    td(
                      attributes: {'colspan': '8'},
                      styles: Styles(raw: {
                        'text-align': 'center',
                        'padding': '28px 16px',
                        'color': 'var(--md-ink-secondary)',
                      }),
                      [text('No submissions match the current filter.')],
                    ),
                  ])
                else
                  for (var i = 0; i < visible.length; i++)
                    _buildRow(
                      visible[i],
                      openMenuUp: i >= visible.length - 3 && visible.length >= 4,
                    ),
              ],
            ),
          ]),
        ]),

        // MUI Table Pagination Footer
        div(classes: 'table-pagination', [
          span(classes: 'table-pagination__info', [
            text('Showing '),
            span(classes: 'num', [text('$pageFrom-$pageTo')]),
            text(' of '),
            span(classes: 'num', [text(_formatInt(matchedTotal))]),
            text(' matching submissions'),
          ]),
          div(classes: 'table-pagination__controls', [
            MdButton(
              icon: 'chevron_left',
              variant: MdButtonVariant.icon,
              dense: true,
              tooltip: 'Previous page',
              onPressed: _page > 0
                  ? () => _withFlip(
                        () {
                          _openSelectRowId = null;
                          _page--;
                        },
                        transitionKind: 'slide-prev',
                      )
                  : null,
            ),
            span(classes: 'num table-pagination__page', [
              text('Page ${_page + 1} / ${maxPage + 1}'),
            ]),
            MdButton(
              icon: 'chevron_right',
              variant: MdButtonVariant.icon,
              dense: true,
              tooltip: 'Next page',
              onPressed: _page < maxPage
                  ? () => _withFlip(
                        () {
                          _openSelectRowId = null;
                          _page++;
                        },
                        transitionKind: 'slide-next',
                      )
                  : null,
            ),
          ]),
        ]),

        // Live companion panels: LiveGroupBy mean runtime + Live segment tree
        div(classes: 'workbench__panels', [
          div(classes: 'subpanel subpanel--group', [
            div(classes: 'subpanel__header', [
              h3(classes: 'subpanel__title', [
                const MdIcon('bar_chart', size: 20, classes: 'subpanel__title-icon'),
                text('Mean runtime by language'),
              ]),
              span(classes: 'subpanel__meta num', [
                text('${_formatInt(totalRows)} rows'),
              ]),
            ]),
            p(classes: 'subpanel__hint', [
              text('Maintained live by '),
              code(classes: 'md-inline-code', [text('groupBy([lang]).live([runtime.mean()])')]),
              text('.'),
            ]),
            div(classes: 'group-bar-list', [
              for (final entry in byLang.entries)
                div(
                  classes: _langFilter != null && _langFilter != entry.key
                      ? 'group-bar-item group-bar-item--dim'
                      : 'group-bar-item',
                  [
                    div(classes: 'group-bar__head', [
                      div(classes: 'group-bar__name', [
                        span([text(entry.key)]),
                        span(
                          classes: 'num group-bar__count',
                          [text('${_formatInt(entry.value.$1)} runs')],
                        ),
                      ]),
                      div(classes: 'group-bar__metrics', [
                        span(
                          classes: 'num group-bar__val',
                          [text(_formatMs(entry.value.$2))],
                        ),
                      ]),
                    ]),
                    div(classes: 'group-bar__track', [
                      div(
                        classes: 'group-bar__fill',
                        styles: Styles(raw: {
                          'width':
                              '${(entry.value.$2 / maxGroupVal * 100).clamp(0, 100).toStringAsFixed(1)}%',
                        }),
                        [],
                      ),
                    ]),
                  ],
                ),
            ]),
          ]),
          div(classes: 'subpanel subpanel--segtree', [
            div(classes: 'subpanel__header', [
              h3(classes: 'subpanel__title', [
                const MdIcon('tune', size: 20, classes: 'subpanel__title-icon'),
                text('Live segment tree'),
              ]),
              MdSelect(
                value: _rangeAggName,
                options: _rangeAggNames,
                open: _rangeAggMenuOpen,
                ariaLabel: 'Segment tree aggregation',
                onToggle: () => setState(
                  () => _rangeAggMenuOpen = !_rangeAggMenuOpen,
                ),
                onClose: () => setState(() => _rangeAggMenuOpen = false),
                onSelected: (aggName) {
                  final sw = Stopwatch()..start();
                  setState(() {
                    _rangeAggName = aggName;
                    _rangeAggMenuOpen = false;
                    _openSelectRowId = null;
                    _activeRangeTree().over(safeStart, safeEnd);
                    sw.stop();
                    _lastTimingLabel =
                        'Switched segment tree to $aggName across ${_formatInt(totalRows)} rows in ${_formatUs(sw.elapsedMicroseconds)}';
                  });
                },
              ),
            ]),
            p(classes: 'subpanel__hint', [
              text('24 equal slices of '),
              code(classes: 'md-inline-code', [text('MB·s')]),
              text(' ('),
              code(classes: 'md-inline-code', [text('runtime * memory / 1000')]),
              text(') in submission order.'),
            ]),
            div(classes: 'segtree-readout', [
              div(classes: 'segtree-readout__slice', [
                span(classes: 'segtree-readout__label', [text('Rows')]),
                span(classes: 'segtree-readout__range num', [
                  text('${_formatInt(safeStart + 1)} to ${_formatInt(safeEnd + 1)}'),
                ]),
              ]),
              div(classes: 'segtree-readout__result', [
                span(classes: 'segtree-readout__val num', [text(formattedRangeVal)]),
                span(classes: 'segtree-readout__time num', [text(_formatUs(rangeQueryUs))]),
              ]),
            ]),
            div(classes: 'range-controls', [
              label(classes: 'slider-field', [
                div(classes: 'slider-field__top', [
                  span([text('Start row')]),
                  span(classes: 'num slider-field__num', [text(_formatInt(safeStart + 1))]),
                ]),
                input(
                  [],
                  classes: 'md-slider',
                  type: InputType.range,
                  value: '$safeStart',
                  attributes: {
                    'min': '0',
                    'max': '$maxIdx',
                    'step': '${math.max(1, totalRows ~/ 500)}',
                  },
                  onInput: (val) {
                    final parsed = int.tryParse(val.toString()) ?? 0;
                    setState(() {
                      _rangeStart = parsed;
                      if (_rangeStart > _rangeEnd) _rangeEnd = _rangeStart;
                    });
                  },
                ),
              ]),
              label(classes: 'slider-field', [
                div(classes: 'slider-field__top', [
                  span([text('End row')]),
                  span(classes: 'num slider-field__num', [text(_formatInt(safeEnd + 1))]),
                ]),
                input(
                  [],
                  classes: 'md-slider',
                  type: InputType.range,
                  value: '$safeEnd',
                  attributes: {
                    'min': '0',
                    'max': '$maxIdx',
                    'step': '${math.max(1, totalRows ~/ 500)}',
                  },
                  onInput: (val) {
                    final parsed = int.tryParse(val.toString()) ?? maxIdx;
                    setState(() {
                      _rangeEnd = parsed;
                      if (_rangeEnd < _rangeStart) _rangeStart = _rangeEnd;
                    });
                  },
                ),
              ]),
            ]),
            div(classes: 'bucket-chart', [
              for (var i = 0; i < rawBuckets.length; i++)
                div(
                  classes: (i >= startBucket && i <= endBucket)
                      ? 'bucket-bar bucket-bar--active'
                      : 'bucket-bar',
                  attributes: {
                    'title':
                        'Slice ${i + 1} ($_rangeAggName): ${_formatMbSec(rawBuckets[i])} MB·s',
                  },
                  styles: Styles(raw: {
                    'height':
                        '${(useTightScale ? (20 + ((rawBuckets[i] - minBucket) / (maxBucket - minBucket) * 80)) : (maxBucket > 0 ? (rawBuckets[i] / maxBucket * 100) : 12)).clamp(12, 100).toStringAsFixed(1)}%',
                  }),
                  [],
                ),
            ]),
          ]),
        ]),
      ]),

      // MD2 Snackbar
      div(
        classes: _snackbarVisible
            ? 'md-snackbar md-snackbar--visible'
            : 'md-snackbar',
        attributes: {'role': 'status', 'aria-live': 'polite'},
        [
          const MdIcon('check', size: 18),
          span([text(_snackbarText)]),
        ],
      ),
    ]);
  }

  Component _buildChip(String labelText, bool selected, VoidCallback onTap) {
    return button(
      type: ButtonType.button,
      classes: selected
          ? 'md-chip md-chip--selected md-ripple-host'
          : 'md-chip md-ripple-host',
      events: {
        'click': (_) => onTap(),
      },
      [
        span(classes: 'md-chip__check', [
          const MdIcon('check', size: 16),
        ]),
        span([text(labelText)]),
      ],
    );
  }

  Component _metricTile(
    String title,
    String value,
    String icon, {
    required String caption,
    required bool filtered,
  }) {
    final classes = [
      'metric-tile',
      if (filtered) 'metric-tile--filtered',
      if (_revision > 0) 'metric-tile--pulse',
    ].join(' ');

    return div(
      key: ValueKey('$title-$_revision'),
      classes: classes,
      [
        div(classes: 'metric-tile__label', [
          span([text(title)]),
          MdIcon(icon, size: 18, classes: 'metric-tile__icon-glyph'),
        ]),
        div(classes: 'metric-tile__value', [text(value)]),
        div(classes: 'metric-tile__caption', [text(caption)]),
      ],
    );
  }

  Component _sortHeader(
    String labelText,
    _SortField field, {
    bool numeric = false,
    String? extraClass,
  }) {
    final active = _sortField == field;
    final btnClasses = [
      'md-sort-btn',
      'md-ripple-host',
      if (numeric) 'md-sort-btn--numeric',
      if (active) 'md-sort-btn--active',
    ].join(' ');
    final thClasses = [
      if (numeric) 'is-numeric',
      if (extraClass != null) extraClass,
    ].join(' ');

    return th(classes: thClasses.isEmpty ? null : thClasses, [
      button(
        type: ButtonType.button,
        classes: btnClasses,
        events: {
          'click': (_) => _toggleSort(field),
        },
        [
          span([text(labelText)]),
          MdIcon(
            'arrow_upward',
            size: 16,
            classes: [
              'md-sort-btn__icon',
              if (active) 'md-sort-btn__icon--visible',
              if (active && _sortDesc) 'md-sort-btn__icon--desc',
            ].join(' '),
          ),
        ],
      ),
    ]);
  }

  Component _buildRow(
    _DisplayRow row, {
    required bool openMenuUp,
  }) {
    final isSelected = _selectedIds.contains(row.id);
    final isDeleting = _deletingIds.contains(row.id);
    final isMenuOpen = _openSelectRowId == row.id;

    final classes = [
      if (isSelected) 'is-selected',
      if (isDeleting) 'is-deleting',
      if (_lastEditedRowId == row.id) 'is-highlighted',
      if (isMenuOpen) 'is-menu-open',
    ].join(' ');

    return tr(
      key: ValueKey('row-${row.id}'),
      classes: classes.isEmpty ? null : classes,
      attributes: {'data-row-id': '${row.id}'},
      [
        td(classes: 'col-checkbox', [
          MdCheckbox(
            checked: isSelected,
            ariaLabel: 'Select ${row.problem}',
            onChanged: () => _toggleRowSelection(row.id),
          ),
        ]),
        td([
          input(
            [],
            classes: 'cell-input',
            type: InputType.text,
            value: row.problem,
            attributes: {'aria-label': 'Problem title'},
            onChange: (val) => _editProblem(row, val.toString()),
          ),
        ]),
        td([
          MdSelect(
            value: row.lang,
            options: _languages,
            open: isMenuOpen,
            openUp: openMenuUp,
            ariaLabel: 'Language',
            onToggle: () => setState(() {
              _openSelectRowId = isMenuOpen ? null : row.id;
            }),
            onClose: () => setState(() => _openSelectRowId = null),
            onSelected: (value) => _editLang(row, value),
          ),
        ]),
        td(classes: 'col-accepted', [
          MdSwitch(
            checked: row.accepted,
            ariaLabel: 'Toggle accepted for ${row.problem}',
            onChanged: () => _toggleAccepted(row),
          ),
        ]),
        td(classes: 'is-numeric', [
          input(
            [],
            classes: 'cell-input cell-input--num',
            type: InputType.number,
            value: row.runtime.toStringAsFixed(1),
            attributes: {'step': '1', 'min': '0', 'aria-label': 'Runtime in milliseconds'},
            onInput: (val) => _editRuntime(row, val.toString()),
          ),
        ]),
        td(classes: 'is-numeric', [
          input(
            [],
            classes: 'cell-input cell-input--num',
            type: InputType.number,
            value: row.memory.toStringAsFixed(1),
            attributes: {'step': '0.5', 'min': '0', 'aria-label': 'Memory in megabytes'},
            onInput: (val) => _editMemory(row, val.toString()),
          ),
        ]),
        td(classes: 'is-numeric', [
          span(classes: 'computed-cell', [text(_formatMbSec(row.mbSeconds))]),
        ]),
        td(classes: 'col-action', [
          MdButton(
            icon: 'delete',
            variant: MdButtonVariant.icon,
            dense: true,
            danger: true,
            tooltip: 'Delete submission',
            onPressed: () => _deleteRow(row),
          ),
        ]),
      ],
    );
  }
}

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:jaspr/jaspr.dart';
import 'package:vectored/vectored.dart';

import 'dart_code_block.dart';
import 'file_io.dart';
import 'md_button.dart';
import 'md_icon.dart';
import 'md_select.dart';
import 'md_switch.dart';
import 'studio_codecs.dart';

enum _StageKind { filter, compute, groupBy, sort, topK, distinct }

class _GroupAggSpec {
  final int id;
  String metric; // 'mean', 'sum', 'min', 'max', 'median', 'stdDev', 'count'
  String column;

  _GroupAggSpec({
    required this.id,
    required this.metric,
    required this.column,
  });
}

class _PipelineStage {
  final int id;
  final _StageKind kind;
  bool enabled = true;

  // Filter fields
  String column;
  String op;
  String value;

  // Compute fields
  String newColumn;
  String leftColumn;
  String mathOp;
  String rightMode; // 'Column' or 'Number'
  String rightColumn;
  String rightNumber;

  // GroupBy fields (supports multiple keys & multiple aggregations in one pass)
  List<String> groupKeys;
  List<_GroupAggSpec> groupAggs;

  // Sort / Top-K fields
  bool descending;
  int topK;

  // Distinct field ('All columns' or column name)
  String distinctColumn;

  _PipelineStage({
    required this.id,
    required this.kind,
    this.column = '',
    this.op = '>',
    this.value = '',
    this.newColumn = 'computed',
    this.leftColumn = '',
    this.mathOp = '*',
    this.rightMode = 'Column',
    this.rightColumn = '',
    this.rightNumber = '1',
    List<String>? groupKeys,
    List<_GroupAggSpec>? groupAggs,
    this.descending = true,
    this.topK = 25,
    this.distinctColumn = 'All columns',
  })  : groupKeys = groupKeys ?? [],
        groupAggs = groupAggs ?? [];
}

class _StageRunResult {
  final int stageId;
  final Schema inputSchema;
  final int rowsIn;
  final int rowsOut;
  final int elapsedUs;
  final String? error;

  const _StageRunResult({
    required this.stageId,
    required this.inputSchema,
    required this.rowsIn,
    required this.rowsOut,
    required this.elapsedUs,
    this.error,
  });
}

class _PipelineRun {
  final DataFrame output;
  final List<_StageRunResult> stageResults;
  final int totalUs;

  const _PipelineRun({
    required this.output,
    required this.stageResults,
    required this.totalUs,
  });
}

const _sampleIds = ['orders', 'weather', 'leetcode'];
const _sampleLabels = {
  'orders': 'SaaS orders (40k)',
  'weather': 'City weather (25k)',
  'leetcode': 'LeetCode runs (50k)',
};

const _numericOps = ['>', '>=', '<', '<=', '=', '!='];
const _textOps = ['contains', 'starts with', 'ends with', 'equals', 'not equals'];
const _nullOps = ['is null', 'is not null'];
const _boolMatchOptions = ['true', 'false'];
const _mathOps = ['*', '/', '+', '-'];
const _aggMetrics = ['mean', 'sum', 'min', 'max', 'median', 'stdDev', 'count'];
const _topKPresets = ['10', '25', '50', '100', '500'];
const _previewPageSize = 10;

/// Interactive WebAssembly Data Studio: drop any CSV/JSON/Parquet/Arrow/.vctr
/// file, build a visual `package:vectored` pipeline, inspect live output and
/// generated Dart code, and export to Parquet, Arrow, .vctr, CSV, or JSON.
class PipelineStudio extends StatefulComponent {
  const PipelineStudio({super.key});

  @override
  State<PipelineStudio> createState() => _PipelineStudioState();
}

class _PipelineStudioState extends State<PipelineStudio> {
  static const _dropZoneId = 'vectored-studio-dropzone';
  static const _acceptedExts =
      '.csv,.tsv,.json,.jsonl,.ndjson,.parquet,.arrow,.feather,.ipc,.vctr';

  late DecodedDataset _dataset;
  String? _activeSampleId;
  final List<_PipelineStage> _stages = [];
  int _nextStageId = 1;
  int _page = 0;
  bool _dragging = false;
  String? _importError;
  String? _openMenuKey;
  String _lastExportFormat = 'parquet';

  String _snackbarText = '';
  bool _snackbarVisible = false;
  Timer? _snackbarTimer;
  void Function()? _detachDropZone;

  late _PipelineRun _run;

  @override
  void initState() {
    super.initState();
    _loadSample('orders', notify: false);
    _attachDropLater();
  }

  void _attachDropLater() {
    Timer(Duration.zero, () {
      if (!mounted) return;
      _detachDropZone?.call();
      _detachDropZone = attachFileDropZone(
        _dropZoneId,
        onDragChange: (dragging) {
          if (mounted && _dragging != dragging) {
            setState(() => _dragging = dragging);
          }
        },
        onFileDropped: _handleIncomingFile,
        onError: (msg) {
          if (mounted) setState(() => _importError = msg);
        },
      );
    });
  }

  @override
  void dispose() {
    _snackbarTimer?.cancel();
    _detachDropZone?.call();
    super.dispose();
  }

  void _notify(String message) {
    _snackbarTimer?.cancel();
    setState(() {
      _snackbarText = message;
      _snackbarVisible = true;
    });
    _snackbarTimer = Timer(const Duration(milliseconds: 2800), () {
      if (mounted) setState(() => _snackbarVisible = false);
    });
  }

  void _handleIncomingFile(String name, Uint8List bytes) {
    try {
      final decoded = decodeFileToFrame(name, bytes);
      setState(() {
        _dataset = decoded;
        _activeSampleId = null;
        _importError = null;
        _stages.clear();
        _page = 0;
        _openMenuKey = null;
        _seedDefaultStagesForSchema(decoded.frame.schema);
        _run = _executePipeline();
      });
      final noteSuffix = decoded.note == null ? '' : ' (${decoded.note})';
      _notify(
        'Decoded $name (${_formatInt(decoded.frame.length)} rows, ${decoded.format}) in ${_formatUs(decoded.decodeUs)}$noteSuffix',
      );
    } catch (e) {
      setState(() {
        _importError = 'Could not decode "$name": $e';
      });
    }
  }

  void _loadSample(String sampleId, {bool notify = true}) {
    final sw = Stopwatch()..start();
    late DataFrame frame;
    late String name;
    late String loaderCode;

    if (sampleId == 'orders') {
      const count = 40000;
      final orderId = Column.ints('order_id');
      final plan = Column.strings('plan');
      final region = Column.strings('region');
      final seats = Column.ints('seats');
      final price = Column.doubles('price');
      final annual = Column.bools('annual');

      const plans = ['Starter', 'Team', 'Business', 'Enterprise'];
      const regions = ['US-East', 'EU-West', 'AP-South', 'US-West'];
      final ids = List<int>.filled(count, 0);
      final pVals = List<String>.filled(count, '');
      final rVals = List<String>.filled(count, '');
      final sVals = List<int>.filled(count, 0);
      final prVals = List<double>.filled(count, 0);
      final aVals = List<bool>.filled(count, false);

      var seed = 0x51A7E29;
      for (var i = 0; i < count; i++) {
        seed = (seed * 1664525 + 1013904223) & 0x7FFFFFFF;
        final pi = (seed >> 7) % plans.length;
        final ri = (seed >> 13) % regions.length;
        final basePrice = switch (pi) {
          0 => 15.0,
          1 => 42.0,
          2 => 95.0,
          _ => 210.0,
        };
        final seatCount = switch (pi) {
          0 => 1 + (seed >> 3) % 5,
          1 => 4 + (seed >> 3) % 20,
          2 => 15 + (seed >> 3) % 60,
          _ => 50 + (seed >> 3) % 200,
        };
        ids[i] = 100001 + i;
        pVals[i] = plans[pi];
        rVals[i] = regions[ri];
        sVals[i] = seatCount;
        prVals[i] = ((basePrice + ((seed >> 18) % 15)) * 100).round() / 100.0;
        aVals[i] = ((seed >> 11) % 100) < (pi >= 2 ? 74 : 48);
      }

      frame = DataFrame.of([
        orderId.of(ids),
        plan.of(pVals),
        region.of(rVals),
        seats.of(sVals),
        price.of(prVals),
        annual.of(aVals),
      ]);
      name = 'saas_orders.parquet';
      loaderCode = "final table = DataFrame.fromParquet(bytes);";
    } else if (sampleId == 'weather') {
      const count = 25000;
      final city = Column.strings('city');
      final country = Column.strings('country');
      final tempC = Column.doubles('temp_c');
      final humidity = Column.ints('humidity');
      final windKph = Column.doubles('wind_kph');
      final raining = Column.bools('raining');

      const cities = [
        ('Sydney', 'AU', 22.0),
        ('Melbourne', 'AU', 17.5),
        ('Tokyo', 'JP', 16.0),
        ('London', 'UK', 11.5),
        ('Zurich', 'CH', 10.0),
        ('Singapore', 'SG', 29.5),
        ('Seattle', 'US', 12.5),
        ('Austin', 'US', 24.5),
      ];
      final cVals = List<String>.filled(count, '');
      final coVals = List<String>.filled(count, '');
      final tVals = List<double>.filled(count, 0);
      final hVals = List<int>.filled(count, 0);
      final wVals = List<double>.filled(count, 0);
      final rainVals = List<bool>.filled(count, false);

      var seed = 0x2C9F113;
      for (var i = 0; i < count; i++) {
        seed = (seed * 1664525 + 1013904223) & 0x7FFFFFFF;
        final entry = cities[(seed >> 6) % cities.length];
        final delta = (((seed >> 12) % 180) - 90) / 10.0;
        final hum = 35 + (seed >> 17) % 62;
        cVals[i] = entry.$1;
        coVals[i] = entry.$2;
        tVals[i] = ((entry.$3 + delta) * 10).round() / 10.0;
        hVals[i] = hum;
        wVals[i] = (40 + (seed >> 4) % 380) / 10.0;
        rainVals[i] = hum > 76 && ((seed >> 9) % 10) < 6;
      }

      frame = DataFrame.of([
        city.of(cVals),
        country.of(coVals),
        tempC.of(tVals),
        humidity.of(hVals),
        windKph.of(wVals),
        raining.of(rainVals),
      ]);
      name = 'city_weather.csv';
      loaderCode = '''final table = DataFrame.fromCsv(bytes, [
  Column.strings('city'),
  Column.strings('country'),
  Column.doubles('temp_c'),
  Column.ints('humidity'),
  Column.doubles('wind_kph'),
  Column.bools('raining'),
]);''';
    } else {
      const count = 50000;
      final id = Column.ints('id');
      final problem = Column.strings('problem');
      final lang = Column.strings('lang');
      final accepted = Column.bools('accepted');
      final runtime = Column.doubles('runtime_ms');
      final memory = Column.doubles('memory_mb');

      const probs = [
        'Two Sum',
        'LRU Cache',
        'Trapping Rain Water',
        'Merge K Sorted Lists',
        'Edit Distance',
        'Word Ladder',
        'Course Schedule',
        'N-Queens',
      ];
      const langs = ['Dart', 'Rust', 'C++', 'Python'];
      final ids = List<int>.filled(count, 0);
      final pVals = List<String>.filled(count, '');
      final lVals = List<String>.filled(count, '');
      final aVals = List<bool>.filled(count, false);
      final rVals = List<double>.filled(count, 0);
      final mVals = List<double>.filled(count, 0);

      var seed = 0x4F29B7C;
      for (var i = 0; i < count; i++) {
        seed = (seed * 1664525 + 1013904223) & 0x7FFFFFFF;
        final li = (seed >> 13) % langs.length;
        final (br, sr, bm, sm, ar) = switch (li) {
          0 => (12.0, 58.0, 14.0, 20.0, 72),
          1 => (4.0, 32.0, 2.5, 11.0, 68),
          2 => (6.0, 38.0, 4.5, 14.0, 61),
          _ => (48.0, 210.0, 18.0, 30.0, 57),
        };
        ids[i] = i + 1;
        pVals[i] = probs[(seed >> 5) % probs.length];
        lVals[i] = langs[li];
        aVals[i] = ((seed >> 9) % 100) < ar;
        rVals[i] = ((br + sr * (((seed >> 2) % 1000) / 1000.0)) * 10).round() / 10.0;
        mVals[i] = ((bm + sm * (((seed >> 17) % 1000) / 1000.0)) * 10).round() / 10.0;
      }

      frame = DataFrame.of([
        id.of(ids),
        problem.of(pVals),
        lang.of(lVals),
        accepted.of(aVals),
        runtime.of(rVals),
        memory.of(mVals),
      ]);
      name = 'leetcode_runs.arrow';
      loaderCode = "final table = DataFrame.fromArrow(bytes);";
    }

    sw.stop();
    final approxBytes = frame.length * frame.schema.length * 8;
    _dataset = DecodedDataset(
      name: name,
      format: sampleId == 'orders'
          ? 'Parquet'
          : (sampleId == 'weather' ? 'CSV' : 'Arrow'),
      byteLength: approxBytes,
      decodeUs: sw.elapsedMicroseconds,
      frame: frame,
      loaderDartCode: loaderCode,
    );
    _activeSampleId = sampleId;
    _importError = null;
    _page = 0;
    _openMenuKey = null;
    _stages.clear();

    if (sampleId == 'orders') {
      _stages.addAll([
        _PipelineStage(
          id: _nextStageId++,
          kind: _StageKind.compute,
          newColumn: 'mrr',
          leftColumn: 'price',
          mathOp: '*',
          rightMode: 'Column',
          rightColumn: 'seats',
        ),
        _PipelineStage(
          id: _nextStageId++,
          kind: _StageKind.filter,
          column: 'annual',
          op: 'true',
        ),
        _PipelineStage(
          id: _nextStageId++,
          kind: _StageKind.groupBy,
          groupKeys: ['plan'],
          groupAggs: [
            _GroupAggSpec(id: _nextStageId++, metric: 'sum', column: 'mrr'),
            _GroupAggSpec(id: _nextStageId++, metric: 'mean', column: 'seats'),
          ],
        ),
        _PipelineStage(
          id: _nextStageId++,
          kind: _StageKind.sort,
          column: 'mrr_sum',
          descending: true,
        ),
      ]);
    } else if (sampleId == 'weather') {
      _stages.addAll([
        _PipelineStage(
          id: _nextStageId++,
          kind: _StageKind.filter,
          column: 'temp_c',
          op: '>=',
          value: '15',
        ),
        _PipelineStage(
          id: _nextStageId++,
          kind: _StageKind.groupBy,
          groupKeys: ['city'],
          groupAggs: [
            _GroupAggSpec(id: _nextStageId++, metric: 'mean', column: 'temp_c'),
            _GroupAggSpec(id: _nextStageId++, metric: 'mean', column: 'humidity'),
          ],
        ),
        _PipelineStage(
          id: _nextStageId++,
          kind: _StageKind.sort,
          column: 'temp_c_mean',
          descending: true,
        ),
      ]);
    } else {
      _stages.addAll([
        _PipelineStage(
          id: _nextStageId++,
          kind: _StageKind.filter,
          column: 'accepted',
          op: 'true',
        ),
        _PipelineStage(
          id: _nextStageId++,
          kind: _StageKind.groupBy,
          groupKeys: ['lang'],
          groupAggs: [
            _GroupAggSpec(id: _nextStageId++, metric: 'mean', column: 'runtime_ms'),
            _GroupAggSpec(id: _nextStageId++, metric: 'mean', column: 'memory_mb'),
          ],
        ),
        _PipelineStage(
          id: _nextStageId++,
          kind: _StageKind.sort,
          column: 'runtime_ms_mean',
          descending: false,
        ),
      ]);
    }

    _run = _executePipeline();
    if (notify) {
      setState(() {});
      _notify(
        'Loaded ${_sampleLabels[sampleId]} (${_formatInt(frame.length)} rows) in ${_formatUs(sw.elapsedMicroseconds)}',
      );
    }
  }

  void _seedDefaultStagesForSchema(Schema schema) {
    final sortable = [
      for (final c in schema)
        if (c.kind != ColumnKind.bytes) c,
    ];
    if (sortable.isEmpty) return;
    final numeric = [for (final c in sortable) if (c.kind.isNumeric) c];
    final sortCol = numeric.isNotEmpty ? numeric.first : sortable.first;
    _stages.add(
      _PipelineStage(
        id: _nextStageId++,
        kind: _StageKind.sort,
        column: sortCol.name,
        descending: true,
      ),
    );
  }

  void _recompute({bool resetPage = false}) {
    setState(() {
      if (resetPage) _page = 0;
      _run = _executePipeline();
    });
  }

  _PipelineRun _executePipeline() {
    var current = _dataset.frame;
    final results = <_StageRunResult>[];
    var totalUs = 0;

    for (final stage in _stages) {
      final inputSchema = current.schema;
      final rowsIn = current.length;
      if (!stage.enabled) {
        results.add(_StageRunResult(
          stageId: stage.id,
          inputSchema: inputSchema,
          rowsIn: rowsIn,
          rowsOut: rowsIn,
          elapsedUs: 0,
        ));
        continue;
      }

      final sw = Stopwatch()..start();
      try {
        current = _applyStage(current, stage);
        sw.stop();
        totalUs += sw.elapsedMicroseconds;
        results.add(_StageRunResult(
          stageId: stage.id,
          inputSchema: inputSchema,
          rowsIn: rowsIn,
          rowsOut: current.length,
          elapsedUs: sw.elapsedMicroseconds,
        ));
      } catch (e) {
        sw.stop();
        results.add(_StageRunResult(
          stageId: stage.id,
          inputSchema: inputSchema,
          rowsIn: rowsIn,
          rowsOut: rowsIn,
          elapsedUs: sw.elapsedMicroseconds,
          error: e.toString().replaceFirst('Bad state: ', '').replaceFirst('ArgumentError: ', ''),
        ));
      }
    }

    return _PipelineRun(
      output: current,
      stageResults: results,
      totalUs: totalUs,
    );
  }

  DataFrame _applyStage(DataFrame frame, _PipelineStage stage) {
    final schema = frame.schema;
    switch (stage.kind) {
      case _StageKind.filter:
        final col = schema[stage.column];
        if (col == null) {
          throw StateError('Column "${stage.column}" is not in upstream schema.');
        }
        final cond = _buildCondition(col, stage.op, stage.value);
        if (cond == null) return frame;
        return frame.filter(cond);

      case _StageKind.compute:
        final left = schema[stage.leftColumn];
        if (left == null || !left.kind.isNumeric) {
          throw StateError('Pick a numeric left column.');
        }
        final targetName = stage.newColumn.trim();
        if (targetName.isEmpty) {
          throw StateError('Enter a name for the new column.');
        }
        if (schema[targetName] != null) {
          throw StateError('Column "$targetName" already exists.');
        }
        final Expr<double?> leftD = _asDoubleExpr(left);
        final Object rightOperand;
        if (stage.rightMode == 'Number') {
          final parsed = double.tryParse(stage.rightNumber.trim());
          if (parsed == null) {
            throw StateError('Enter a valid number for the right operand.');
          }
          rightOperand = parsed;
        } else {
          final right = schema[stage.rightColumn];
          if (right == null || !right.kind.isNumeric) {
            throw StateError('Pick a numeric right column.');
          }
          rightOperand = _asDoubleExpr(right);
        }

        final Expr<double?> expr = switch (stage.mathOp) {
          '+' => leftD + rightOperand,
          '-' => leftD - rightOperand,
          '/' => leftD / rightOperand,
          _ => leftD * rightOperand,
        };
        // Zero-copy clone so the imported source frame stays untouched.
        final clone = frame.concat(DataFrame(frame.schema.toList()));
        clone.addColumnFrom<double?>(Column.doubles(targetName).nullable, expr);
        return clone;

      case _StageKind.groupBy:
        if (stage.groupKeys.isEmpty) {
          throw StateError('Pick at least one group-by key column.');
        }
        final keys = <Column<Object?>>[];
        final usedNames = <String>{};
        for (final keyName in stage.groupKeys) {
          final key = schema[keyName];
          if (key == null) {
            throw StateError('Column "$keyName" is not in upstream schema.');
          }
          if (usedNames.add(key.name)) {
            keys.add(key);
          }
        }
        final aggs = <Agg<Object?>>[Agg.count()];
        usedNames.add('count');

        for (final spec in stage.groupAggs) {
          if (spec.metric == 'count') continue;
          final target = schema[spec.column];
          if (target == null || !target.kind.isNumeric) {
            throw StateError(
              'Column "${spec.column}" is not a numeric column in upstream schema.',
            );
          }
          final suffix = switch (spec.metric) {
            'sum' => 'sum',
            'min' => 'min',
            'max' => 'max',
            'median' => 'median',
            'stdDev' => 'sd',
            _ => 'mean',
          };
          var outName = '${target.name}_$suffix';
          var n = 2;
          while (!usedNames.add(outName)) {
            outName = '${target.name}_${suffix}_$n';
            n++;
          }
          final customAs = outName == '${target.name}_$suffix' ? null : outName;
          final Agg<Object?> metric = switch (spec.metric) {
            'sum' => (target.kind == ColumnKind.ints ||
                    target.kind == ColumnKind.longs)
                ? _asIntCol(target).sum(as: customAs)
                : _asDoubleCol(target).sum(as: customAs),
            'min' => (target.kind == ColumnKind.ints ||
                    target.kind == ColumnKind.longs)
                ? _asIntCol(target).min(as: customAs)
                : _asDoubleCol(target).min(as: customAs),
            'max' => (target.kind == ColumnKind.ints ||
                    target.kind == ColumnKind.longs)
                ? _asIntCol(target).max(as: customAs)
                : _asDoubleCol(target).max(as: customAs),
            'median' => _asNumCol(target).median(as: customAs),
            'stdDev' => _asNumCol(target).standardDeviation(as: customAs),
            _ => _asNumCol(target).mean(as: customAs),
          };
          aggs.add(metric);
        }
        return frame.groupBy(keys).agg(aggs);

      case _StageKind.sort:
        final col = schema[stage.column];
        if (col == null) {
          throw StateError('Column "${stage.column}" is not in upstream schema.');
        }
        return frame.sort([stage.descending ? col.desc : col.asc]);

      case _StageKind.topK:
        final col = schema[stage.column];
        if (col == null) {
          throw StateError('Column "${stage.column}" is not in upstream schema.');
        }
        final k = stage.topK.clamp(1, 100000);
        return frame.top(k, [stage.descending ? col.desc : col.asc]);

      case _StageKind.distinct:
        if (stage.distinctColumn == 'All columns') {
          return frame.distinct();
        }
        final col = schema[stage.distinctColumn];
        if (col == null) {
          throw StateError('Column "${stage.distinctColumn}" is not in upstream schema.');
        }
        return frame.distinct(on: [col]);
    }
  }

  Column<int?> _asIntCol(Column<Object?> col) {
    final base = col.kind == ColumnKind.longs
        ? Column.longs(col.name)
        : Column.ints(col.name);
    return col.isNullable ? base.nullable : base;
  }

  Column<double?> _asDoubleCol(Column<Object?> col) {
    final base = col.kind == ColumnKind.floats
        ? Column.floats(col.name)
        : Column.doubles(col.name);
    return col.isNullable ? base.nullable : base;
  }

  Column<String?> _asStringCol(Column<Object?> col) {
    final base = Column.strings(col.name);
    return col.isNullable ? base.nullable : base;
  }

  Column<bool?> _asBoolCol(Column<Object?> col) {
    final base = Column.bools(col.name);
    return col.isNullable ? base.nullable : base;
  }

  Expr<num?> _asNumCol(Column<Object?> col) {
    if (col.kind == ColumnKind.ints || col.kind == ColumnKind.longs) {
      return _asIntCol(col);
    }
    if (col.kind == ColumnKind.floats || col.kind == ColumnKind.doubles) {
      return _asDoubleCol(col);
    }
    throw StateError('Column "${col.name}" is not numeric.');
  }

  Expr<double?> _asDoubleExpr(Column<Object?> col) {
    if (col.kind == ColumnKind.ints || col.kind == ColumnKind.longs) {
      return _asIntCol(col).toDouble();
    }
    if (col.kind == ColumnKind.floats || col.kind == ColumnKind.doubles) {
      return _asDoubleCol(col);
    }
    throw StateError('Column "${col.name}" is not numeric.');
  }

  Condition? _buildCondition(Column<Object?> col, String op, String rawVal) {
    if (op == 'is null') return col.isNull;
    if (op == 'is not null') return col.isNotNull;

    if (col.kind == ColumnKind.bools) {
      final flagCol = _asBoolCol(col);
      if (op == 'true' || op == 'isTrue') return flagCol.isTrue;
      if (op == 'false' || op == 'isFalse') return flagCol.isFalse;
      return null;
    }

    if (col.kind.isNumeric) {
      final numCol = _asNumCol(col);
      final trimmed = rawVal.trim();
      if (trimmed.isEmpty) return null;
      final parsed = (col.kind == ColumnKind.ints || col.kind == ColumnKind.longs)
          ? (int.tryParse(trimmed) ?? double.tryParse(trimmed))
          : double.tryParse(trimmed);
      if (parsed == null) {
        throw StateError('Enter a numeric value for "${col.name}".');
      }
      return switch (op) {
        '>' => numCol.gt(parsed),
        '>=' => numCol.gte(parsed),
        '<' => numCol.lt(parsed),
        '<=' => numCol.lte(parsed),
        '=' || '==' => numCol.eq(parsed),
        '!=' => numCol.neq(parsed),
        _ => numCol.gt(parsed),
      };
    }

    if (col.kind == ColumnKind.strings) {
      final textCol = _asStringCol(col);
      if (rawVal.isEmpty &&
          (op == 'contains' || op == 'starts with' || op == 'ends with')) {
        return null;
      }
      return switch (op) {
        'contains' => textCol.contains(rawVal),
        'starts with' => textCol.startsWith(rawVal),
        'ends with' => textCol.endsWith(rawVal),
        'equals' || '==' => textCol.eq(rawVal),
        'not equals' || '!=' => textCol.neq(rawVal),
        _ => textCol.contains(rawVal),
      };
    }

    return null;
  }

  void _addStage(_StageKind kind) {
    final schema = _run.output.schema;
    final cols = schema.columns;
    final numCols = [for (final c in cols) if (c.kind.isNumeric) c];
    final first = cols.first;
    final firstNum = numCols.isNotEmpty ? numCols.first : first;
    final secondNum = numCols.length > 1 ? numCols[1] : firstNum;
    final firstNonNum = cols.firstWhere(
      (c) => !c.kind.isNumeric,
      orElse: () => first,
    );

    final id = _nextStageId++;
    late _PipelineStage stage;

    switch (kind) {
      case _StageKind.filter:
        final ops = _opsForColumn(first);
        stage = _PipelineStage(
          id: id,
          kind: kind,
          column: first.name,
          op: ops.first,
          value: first.kind.isNumeric ? '0' : '',
        );
      case _StageKind.compute:
        var candidate = 'metric';
        var suffix = 2;
        while (schema[candidate] != null) {
          candidate = 'metric_$suffix';
          suffix++;
        }
        stage = _PipelineStage(
          id: id,
          kind: kind,
          newColumn: candidate,
          leftColumn: firstNum.name,
          mathOp: '*',
          rightMode: numCols.length > 1 ? 'Column' : 'Number',
          rightColumn: secondNum.name,
          rightNumber: '2',
        );
      case _StageKind.groupBy:
        stage = _PipelineStage(
          id: id,
          kind: kind,
          groupKeys: [firstNonNum.name],
          groupAggs: [
            _GroupAggSpec(
              id: _nextStageId++,
              metric: numCols.isNotEmpty ? 'mean' : 'count',
              column: firstNum.name,
            ),
          ],
        );
      case _StageKind.sort:
        stage = _PipelineStage(
          id: id,
          kind: kind,
          column: firstNum.name,
          descending: true,
        );
      case _StageKind.topK:
        stage = _PipelineStage(
          id: id,
          kind: kind,
          column: firstNum.name,
          descending: true,
          topK: 25,
        );
      case _StageKind.distinct:
        stage = _PipelineStage(
          id: id,
          kind: kind,
          distinctColumn: 'All columns',
        );
    }

    _stages.add(stage);
    _openMenuKey = null;
    _recompute(resetPage: true);
  }

  void _moveStage(int index, int delta) {
    final target = index + delta;
    if (target < 0 || target >= _stages.length) return;
    final item = _stages.removeAt(index);
    _stages.insert(target, item);
    _openMenuKey = null;
    _recompute(resetPage: true);
  }

  void _removeStage(int index) {
    _stages.removeAt(index);
    _openMenuKey = null;
    _recompute(resetPage: true);
  }

  void _exportOutput(String format) {
    final output = _run.output;
    final baseName = _dataset.name.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final outBase = '${baseName}_pipeline';

    final sw = Stopwatch()..start();
    late Uint8List bytes;
    late String ext;
    late String mime;

    try {
      switch (format) {
        case 'parquet':
          bytes = output.toParquet();
          ext = 'parquet';
          mime = 'application/vnd.apache.parquet';
        case 'arrow':
          bytes = output.toArrow();
          ext = 'arrow';
          mime = 'application/vnd.apache.arrow.file';
        case 'vctr':
          bytes = output.toVectored();
          ext = 'vctr';
          mime = 'application/octet-stream';
        case 'json':
          bytes = encodeFrameToJson(output);
          ext = 'json';
          mime = 'application/json';
        default:
          bytes = encodeFrameToCsv(output);
          ext = 'csv';
          mime = 'text/csv;charset=utf-8';
      }
      sw.stop();
      setState(() => _lastExportFormat = format);
      downloadBrowserFile('$outBase.$ext', bytes, mime);
      _notify(
        'Exported $outBase.$ext (${formatByteSize(bytes.length)}) in ${_formatUs(sw.elapsedMicroseconds)}',
      );
    } catch (e) {
      _notify('Export failed: $e');
    }
  }

  List<String> _opsForColumn(Column<Object?>? col) {
    if (col == null) return const [];
    final nullSuffix = col.isNullable ? _nullOps : const <String>[];
    if (col.kind == ColumnKind.bools) return [..._boolMatchOptions, ...nullSuffix];
    if (col.kind.isNumeric) return [..._numericOps, ...nullSuffix];
    if (col.kind == ColumnKind.strings) return [..._textOps, ...nullSuffix];
    return nullSuffix;
  }

  String _generateDartCode() {
    final buf = StringBuffer();
    buf.writeln("import 'package:vectored/vectored.dart';");
    buf.writeln();
    buf.writeln(_dataset.loaderDartCode);

    final activeStages = [for (final s in _stages) if (s.enabled) s];
    if (activeStages.isEmpty) {
      buf.writeln();
      buf.writeln(_exportCodeLine('table'));
      return buf.toString();
    }

    buf.writeln();
    buf.writeln('var current = table;');

    for (var i = 0; i < _stages.length; i++) {
      final stage = _stages[i];
      if (!stage.enabled) continue;
      final res = i < _run.stageResults.length ? _run.stageResults[i] : null;
      if (res?.error != null) continue;
      final schema = res?.inputSchema ?? _dataset.frame.schema;

      switch (stage.kind) {
        case _StageKind.filter:
          final col = schema[stage.column];
          if (col == null) continue;
          final cRef = _colHandle(col);
          final expr = _filterCode(cRef, col, stage.op, stage.value);
          if (expr != null) {
            buf.writeln('current = current.filter($expr);');
          }
        case _StageKind.compute:
          final left = schema[stage.leftColumn];
          if (left == null) continue;
          final lRef = left.kind == ColumnKind.ints || left.kind == ColumnKind.longs
              ? '${_colHandle(left)}.toDouble()'
              : _colHandle(left);
          final rRef = stage.rightMode == 'Number'
              ? stage.rightNumber.trim()
              : _colHandle(schema[stage.rightColumn]!);
          buf.writeln(
            "current.addColumnFrom(Column.doubles('${stage.newColumn.trim()}').nullable, $lRef ${stage.mathOp} $rRef);",
          );
        case _StageKind.groupBy:
          final keyCodes = <String>[];
          final seenKeys = <String>{};
          for (final k in stage.groupKeys) {
            final col = schema[k];
            if (col != null && seenKeys.add(col.name)) {
              keyCodes.add(_colHandle(col));
            }
          }
          if (keyCodes.isEmpty) continue;

          final aggCodes = <String>['Agg.count()'];
          final usedNames = <String>{...seenKeys, 'count'};
          for (final spec in stage.groupAggs) {
            if (spec.metric == 'count') continue;
            final target = schema[spec.column];
            if (target == null) continue;
            final suffix = switch (spec.metric) {
              'sum' => 'sum',
              'min' => 'min',
              'max' => 'max',
              'median' => 'median',
              'stdDev' => 'sd',
              _ => 'mean',
            };
            var outName = '${target.name}_$suffix';
            var n = 2;
            while (!usedNames.add(outName)) {
              outName = '${target.name}_${suffix}_$n';
              n++;
            }
            final asArg = outName == '${target.name}_$suffix' ? '' : "as: '$outName'";
            final fnName = spec.metric == 'stdDev' ? 'standardDeviation' : spec.metric;
            aggCodes.add('${_colHandle(target)}.$fnName($asArg)');
          }
          if (keyCodes.length == 1 && aggCodes.length <= 2) {
            buf.writeln(
              'current = current.groupBy([${keyCodes.first}]).agg([${aggCodes.join(', ')}]);',
            );
          } else {
            buf.writeln('current = current.groupBy([');
            for (final kc in keyCodes) {
              buf.writeln('  $kc,');
            }
            buf.writeln(']).agg([');
            for (final ac in aggCodes) {
              buf.writeln('  $ac,');
            }
            buf.writeln(']);');
          }
        case _StageKind.sort:
          final col = schema[stage.column];
          if (col == null) continue;
          final dir = stage.descending ? 'desc' : 'asc';
          buf.writeln('current = current.sort([${_colHandle(col)}.$dir]);');
        case _StageKind.topK:
          final col = schema[stage.column];
          if (col == null) continue;
          final dir = stage.descending ? 'desc' : 'asc';
          buf.writeln(
            'current = current.top(${stage.topK}, [${_colHandle(col)}.$dir]);',
          );
        case _StageKind.distinct:
          if (stage.distinctColumn == 'All columns') {
            buf.writeln('current = current.distinct();');
          } else {
            final col = schema[stage.distinctColumn];
            if (col == null) continue;
            buf.writeln('current = current.distinct(on: [${_colHandle(col)}]);');
          }
      }
    }

    buf.writeln();
    buf.writeln(_exportCodeLine('current'));
    return buf.toString();
  }

  String _exportCodeLine(String varName) {
    return switch (_lastExportFormat) {
      'arrow' => 'final outBytes = $varName.toArrow();',
      'vctr' => 'final outBytes = $varName.toVectored();',
      'csv' => '// Exported as RFC 4180 CSV (${_formatInt(_run.output.length)} rows)',
      'json' => '// Exported as JSON (${_formatInt(_run.output.length)} rows)',
      _ => 'final outBytes = $varName.toParquet();',
    };
  }

  String _colHandle(Column<Object?> col) {
    final ctor = switch (col.kind) {
      ColumnKind.ints => 'ints',
      ColumnKind.longs => 'longs',
      ColumnKind.floats => 'floats',
      ColumnKind.doubles => 'doubles',
      ColumnKind.strings => 'strings',
      ColumnKind.bools => 'bools',
      ColumnKind.dateTimes => 'dateTimes',
      ColumnKind.dates => 'dates',
      ColumnKind.durations => 'durations',
      ColumnKind.bytes => 'bytes',
    };
    final nullable = col.resultNullable ? '.nullable' : '';
    return "Column.$ctor('${col.name}')$nullable";
  }

  String? _filterCode(
    String colRef,
    Column<Object?> col,
    String op,
    String rawVal,
  ) {
    if (op == 'is null') return '$colRef.isNull';
    if (op == 'is not null') return '$colRef.isNotNull';
    if (col.kind == ColumnKind.bools) {
      return (op == 'false' || op == 'isFalse')
          ? '$colRef.isFalse'
          : '$colRef.isTrue';
    }
    if (col.kind.isNumeric) {
      final v = rawVal.trim();
      if (v.isEmpty) return null;
      return switch (op) {
        '>' => '$colRef.gt($v)',
        '>=' => '$colRef.gte($v)',
        '<' => '$colRef.lt($v)',
        '<=' => '$colRef.lte($v)',
        '=' || '==' => '$colRef.eq($v)',
        '!=' => '$colRef.neq($v)',
        _ => '$colRef.gt($v)',
      };
    }
    final escaped = rawVal.replaceAll("'", r"\'");
    return switch (op) {
      'contains' => rawVal.isEmpty ? null : "$colRef.contains('$escaped')",
      'starts with' => rawVal.isEmpty ? null : "$colRef.startsWith('$escaped')",
      'ends with' => rawVal.isEmpty ? null : "$colRef.endsWith('$escaped')",
      'equals' || '==' => "$colRef.eq('$escaped')",
      'not equals' || '!=' => "$colRef.neq('$escaped')",
      _ => null,
    };
  }

  String _formatInt(int value) {
    final s = '$value';
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0 && s[i - 1] != '-') buf.write(',');
      buf.write(s[i]);
    }
    return buf.toString();
  }

  String _formatUs(num us) {
    if (us < 1000) return '${us.round()} \u00B5s';
    if (us < 100000) return '${(us / 1000).toStringAsFixed(2)} ms';
    if (us < 1000000) return '${(us / 1000).toStringAsFixed(1)} ms';
    return '${(us / 1000000).toStringAsFixed(2)} s';
  }

  String _formatCell(Object? val, ColumnKind kind) {
    if (val == null) return 'null';
    if (val is Uint8List) return '<${val.length} bytes>';
    if (val is double) {
      if (val.isNaN || val.isInfinite) return val.toString();
      if (val.abs() >= 1000) return _formatDouble(val, 1);
      return _formatDouble(val, 2);
    }
    if (val is int) return _formatInt(val);
    if (val is bool) return val ? 'true' : 'false';
    if (val is DateTime) return val.toUtc().toIso8601String();
    if (val is Duration) return _formatUs(val.inMicroseconds);
    return val.toString();
  }

  String _formatDouble(double value, int digits) {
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

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final srcFrame = _dataset.frame;
    final outFrame = _run.output;
    final outCols = outFrame.schema.columns;
    final outRows = outFrame.length;
    final maxPage = outRows == 0 ? 0 : (outRows - 1) ~/ _previewPageSize;
    if (_page > maxPage) _page = maxPage;
    final startRow = _page * _previewPageSize;
    final endRow = math.min(outRows, startRow + _previewPageSize);

    yield div(classes: 'studio-stack', [
      // 1. Drop Zone + Sample Datasets + Schema Card
      div(classes: 'md-card md-card--elevated studio-card', [
        div(
          id: _dropZoneId,
          classes: _dragging
              ? 'studio-dropzone studio-dropzone--active'
              : 'studio-dropzone',
          [
            div(classes: 'studio-dropzone__copy', [
              const MdIcon('upload_file', size: 28, classes: 'studio-dropzone__icon'),
              div(classes: 'studio-dropzone__text', [
                div(classes: 'studio-dropzone__title', [
                  text('Drop a Parquet, Arrow, CSV, JSON, or .vctr file'),
                ]),
                div(classes: 'studio-dropzone__sub', [
                  text('Decoded 100% locally in Dart WebAssembly. Files never leave your device.'),
                ]),
              ]),
            ]),
            MdButton(
              label: 'Choose file',
              icon: 'upload_file',
              variant: MdButtonVariant.contained,
              onPressed: () => pickBrowserFile(
                _acceptedExts,
                _handleIncomingFile,
                onError: (msg) {
                  if (mounted) setState(() => _importError = msg);
                },
              ),
            ),
          ],
        ),
        if (_importError != null)
          div(classes: 'studio-error-banner', [
            span([text(_importError!)]),
            MdButton(
              icon: 'close',
              variant: MdButtonVariant.icon,
              dense: true,
              tooltip: 'Dismiss',
              onPressed: () => setState(() => _importError = null),
            ),
          ]),
        div(classes: 'md-chips md-chips--split studio-samples', [
          div(classes: 'md-chips__group', [
            const MdIcon('table_chart', size: 18),
            for (final id in _sampleIds)
              button(
                type: ButtonType.button,
                classes: _activeSampleId == id
                    ? 'md-chip md-chip--selected md-ripple-host'
                    : 'md-chip md-ripple-host',
                events: {'click': (_) => _loadSample(id)},
                [
                  span(classes: 'md-chip__check', [
                    const MdIcon('check', size: 16),
                  ]),
                  span([text(_sampleLabels[id]!)]),
                ],
              ),
          ]),
          span(classes: 'studio-source-meta num', [
            text(
              '${_dataset.name} · ${_dataset.format} · ${formatByteSize(_dataset.byteLength)}',
            ),
          ]),
        ]),
        div(classes: 'telemetry-bar', [
          const MdIcon('speed', size: 16),
          span(classes: 'telemetry-bar__text', [
            text(
              'Loaded ${_formatInt(srcFrame.length)} rows × ${srcFrame.schema.length} cols in ${_formatUs(_dataset.decodeUs)}',
            ),
          ]),
        ]),
        div(classes: 'studio-schema-strip', [
          for (final col in srcFrame.schema)
            span(classes: 'studio-schema-chip', [
              span(classes: 'studio-schema-chip__name', [text(col.name)]),
              span(classes: 'studio-schema-chip__type num', [
                text('${col.kind.label}${col.resultNullable ? '?' : ''}'),
              ]),
            ]),
        ]),
      ]),

      // 2. Visual Pipeline Card
      div(classes: 'md-card md-card--elevated studio-card studio-pipeline', [
        div(classes: 'studio-card__head', [
          div(classes: 'studio-card__title-group', [
            const MdIcon('layers', size: 20, classes: 'subpanel__title-icon'),
            h2(classes: 'studio-card__title', [text('Visual pipeline')]),
            span(classes: 'studio-card__meta num', [
              text(
                '${_stages.where((s) => s.enabled).length} active · ${_formatUs(_run.totalUs)}',
              ),
            ]),
          ]),
          div(classes: 'studio-stage-adders', [
            MdButton(
              label: 'Filter',
              icon: 'filter_list',
              variant: MdButtonVariant.outlined,
              dense: true,
              onPressed: () => _addStage(_StageKind.filter),
            ),
            MdButton(
              label: 'Compute',
              icon: 'functions',
              variant: MdButtonVariant.outlined,
              dense: true,
              tooltip: _run.output.schema.any((c) => c.kind.isNumeric)
                  ? 'Add computed numeric column'
                  : 'Needs a numeric column in the table',
              onPressed: _run.output.schema.any((c) => c.kind.isNumeric)
                  ? () => _addStage(_StageKind.compute)
                  : null,
            ),
            MdButton(
              label: 'Group',
              icon: 'bar_chart',
              variant: MdButtonVariant.outlined,
              dense: true,
              onPressed: () => _addStage(_StageKind.groupBy),
            ),
            MdButton(
              label: 'Sort',
              icon: 'sort',
              variant: MdButtonVariant.outlined,
              dense: true,
              onPressed: () => _addStage(_StageKind.sort),
            ),
            MdButton(
              label: 'Top-K',
              icon: 'tune',
              variant: MdButtonVariant.outlined,
              dense: true,
              onPressed: () => _addStage(_StageKind.topK),
            ),
            MdButton(
              label: 'Distinct',
              icon: 'layers',
              variant: MdButtonVariant.outlined,
              dense: true,
              onPressed: () => _addStage(_StageKind.distinct),
            ),
            if (_stages.isNotEmpty)
              MdButton(
                label: 'Clear',
                variant: MdButtonVariant.text,
                dense: true,
                danger: true,
                onPressed: () {
                  _stages.clear();
                  _openMenuKey = null;
                  _recompute(resetPage: true);
                },
              ),
          ]),
        ]),
        if (_stages.isEmpty)
          div(classes: 'studio-empty-pipeline', [
            text(
              'No stages yet. Add Filter, Compute, Group, Sort, Top-K, or Distinct above to transform the dataset live.',
            ),
          ])
        else
          div(classes: 'studio-stage-list', [
            for (var i = 0; i < _stages.length; i++)
              _buildStageCard(i, _stages[i], _run.stageResults[i]),
          ]),
      ]),

      // 3. Output Preview & Multi-Format Export Card
      div(classes: 'md-card md-card--elevated studio-card studio-output', [
        div(classes: 'studio-card__head studio-export-bar', [
          div(classes: 'studio-card__title-group', [
            const MdIcon('table_chart', size: 20, classes: 'subpanel__title-icon'),
            h2(classes: 'studio-card__title', [text('Output')]),
            span(classes: 'studio-card__meta num', [
              text('${_formatInt(outRows)} rows × ${outCols.length} cols'),
            ]),
          ]),
          div(classes: 'studio-export-actions', [
            MdButton(
              label: 'Parquet',
              icon: 'download',
              variant: MdButtonVariant.contained,
              dense: true,
              onPressed: () => _exportOutput('parquet'),
            ),
            MdButton(
              label: 'Arrow',
              icon: 'download',
              variant: MdButtonVariant.tonal,
              dense: true,
              onPressed: () => _exportOutput('arrow'),
            ),
            MdButton(
              label: '.vctr',
              icon: 'download',
              variant: MdButtonVariant.tonal,
              dense: true,
              onPressed: () => _exportOutput('vctr'),
            ),
            MdButton(
              label: 'CSV',
              icon: 'download',
              variant: MdButtonVariant.outlined,
              dense: true,
              onPressed: () => _exportOutput('csv'),
            ),
            MdButton(
              label: 'JSON',
              icon: 'download',
              variant: MdButtonVariant.outlined,
              dense: true,
              onPressed: () => _exportOutput('json'),
            ),
          ]),
        ]),
        div(classes: 'studio-table-wrap', [
          table(classes: 'md-table studio-table', [
            thead([
              tr([
                for (final col in outCols)
                  th(
                    classes: col.kind.isNumeric ? 'is-numeric' : null,
                    [
                      div(
                        classes: col.kind.isNumeric
                            ? 'studio-th studio-th--num'
                            : 'studio-th',
                        [
                          span([text(col.name)]),
                          span(classes: 'studio-th__type num', [
                            text('${col.kind.label}${col.resultNullable ? '?' : ''}'),
                          ]),
                        ],
                      ),
                    ],
                  ),
              ]),
            ]),
            tbody([
              if (outRows == 0)
                tr([
                  td(
                    attributes: {'colspan': '${math.max(1, outCols.length)}'},
                    classes: 'studio-empty-cell',
                    [text('Pipeline produced 0 rows.')],
                  ),
                ])
              else
                for (var r = startRow; r < endRow; r++)
                  tr([
                    for (final col in outCols)
                      _buildOutputCell(outFrame.get(col, r), col.kind),
                  ]),
            ]),
          ]),
        ]),
        div(classes: 'table-pagination', [
          span(classes: 'table-pagination__info', [
            text('Showing '),
            span(classes: 'num', [
              text(outRows == 0 ? '0' : '${startRow + 1}-$endRow'),
            ]),
            text(' of '),
            span(classes: 'num', [text(_formatInt(outRows))]),
            text(' output rows'),
          ]),
          div(classes: 'table-pagination__controls', [
            MdButton(
              icon: 'chevron_left',
              variant: MdButtonVariant.icon,
              dense: true,
              tooltip: 'Previous page',
              onPressed: _page > 0 ? () => setState(() => _page--) : null,
            ),
            span(classes: 'num table-pagination__page', [
              text('Page ${_page + 1} / ${maxPage + 1}'),
            ]),
            MdButton(
              icon: 'chevron_right',
              variant: MdButtonVariant.icon,
              dense: true,
              tooltip: 'Next page',
              onPressed:
                  _page < maxPage ? () => setState(() => _page++) : null,
            ),
          ]),
        ]),
      ]),

      // 4. Live Generated Dart Code Card
      DartCodeBlock(
        title: 'Generated Dart pipeline',
        filename: 'lib/pipeline.dart',
        source: _generateDartCode(),
      ),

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

  Component _buildOutputCell(Object? val, ColumnKind kind) {
    if (val == null) {
      return td(
        classes: kind.isNumeric ? 'is-numeric studio-null-cell' : 'studio-null-cell',
        [text('null')],
      );
    }
    if (kind.isNumeric) {
      return td(classes: 'is-numeric num', [text(_formatCell(val, kind))]);
    }
    if (kind == ColumnKind.bools) {
      final isTrue = val == true;
      return td([
        span(
          classes: isTrue
              ? 'studio-bool studio-bool--true num'
              : 'studio-bool studio-bool--false num',
          [text(isTrue ? 'true' : 'false')],
        ),
      ]);
    }
    return td([text(_formatCell(val, kind))]);
  }

  Component _buildStageCard(
    int index,
    _PipelineStage stage,
    _StageRunResult result,
  ) {
    final isMenuOpen = _openMenuKey != null &&
        _openMenuKey!.startsWith('s${stage.id}-');
    final (iconName, kindLabel) = switch (stage.kind) {
      _StageKind.filter => ('filter_list', 'Filter'),
      _StageKind.compute => ('functions', 'Compute column'),
      _StageKind.groupBy => ('bar_chart', 'Group & aggregate'),
      _StageKind.sort => ('sort', 'Sort'),
      _StageKind.topK => ('tune', 'Top-K'),
      _StageKind.distinct => ('layers', 'Distinct'),
    };

    final classes = [
      'pipe-stage',
      if (!stage.enabled) 'pipe-stage--disabled',
      if (result.error != null) 'pipe-stage--error',
      if (isMenuOpen) 'pipe-stage--menu-open',
    ].join(' ');

    return div(key: ValueKey('stage-${stage.id}'), classes: classes, [
      div(classes: 'pipe-stage__top', [
        div(classes: 'pipe-stage__ident', [
          span(classes: 'pipe-stage__num num', [text('${index + 1}')]),
          MdIcon(iconName, size: 18, classes: 'pipe-stage__icon'),
          span(classes: 'pipe-stage__kind', [text(kindLabel)]),
        ]),
        div(classes: 'pipe-stage__metrics', [
          if (stage.enabled && result.error == null) ...[
            span(classes: 'pipe-stage__rows num', [
              text('${_formatInt(result.rowsIn)} -> ${_formatInt(result.rowsOut)}'),
            ]),
            span(classes: 'pipe-stage__time num', [
              text(_formatUs(result.elapsedUs)),
            ]),
          ] else if (!stage.enabled)
            span(classes: 'pipe-stage__time', [text('Bypassed')]),
        ]),
        div(classes: 'pipe-stage__actions', [
          MdSwitch(
            checked: stage.enabled,
            ariaLabel: 'Toggle $kindLabel stage',
            onChanged: () {
              stage.enabled = !stage.enabled;
              _recompute(resetPage: true);
            },
          ),
          MdButton(
            icon: 'arrow_upward',
            variant: MdButtonVariant.icon,
            dense: true,
            tooltip: 'Move stage up',
            onPressed: index > 0 ? () => _moveStage(index, -1) : null,
          ),
          MdButton(
            icon: 'arrow_downward',
            variant: MdButtonVariant.icon,
            dense: true,
            tooltip: 'Move stage down',
            onPressed:
                index < _stages.length - 1 ? () => _moveStage(index, 1) : null,
          ),
          MdButton(
            icon: 'delete',
            variant: MdButtonVariant.icon,
            dense: true,
            danger: true,
            tooltip: 'Remove stage',
            onPressed: () => _removeStage(index),
          ),
        ]),
      ]),
      div(classes: 'pipe-stage__controls', _buildStageControls(stage, result.inputSchema)),
      if (result.error != null)
        div(classes: 'pipe-stage__err-text', [text(result.error!)]),
    ]);
  }

  List<Component> _buildStageControls(_PipelineStage stage, Schema schema) {
    final allColNames = schema.names;
    final numColNames = [for (final c in schema) if (c.kind.isNumeric) c.name];

    switch (stage.kind) {
      case _StageKind.filter:
        final col = schema[stage.column] ?? schema.columns.first;
        final ops = _opsForColumn(col);
        final activeOp = ops.isEmpty
            ? ''
            : (ops.contains(stage.op) ? stage.op : ops.first);

        if (col.kind == ColumnKind.bools && !col.isNullable) {
          final wantTrue = activeOp != 'false';
          return [
            _stageSelect(
              menuKey: 's${stage.id}-col',
              label: 'Column',
              value: allColNames.contains(stage.column)
                  ? stage.column
                  : allColNames.first,
              options: allColNames,
              onSelected: (v) {
                stage.column = v;
                final nextOps = _opsForColumn(schema[v]);
                stage.op = nextOps.isEmpty ? '' : nextOps.first;
                _recompute(resetPage: true);
              },
            ),
            div(classes: 'studio-field studio-field--narrow', [
              span(classes: 'studio-field__label', [text('Keep')]),
              div(classes: 'studio-bool-toggle', [
                MdSwitch(
                  checked: wantTrue,
                  ariaLabel: 'Keep ${wantTrue ? 'true' : 'false'} rows',
                  onChanged: () {
                    stage.op = wantTrue ? 'false' : 'true';
                    _recompute(resetPage: true);
                  },
                ),
                span(classes: 'studio-bool-toggle__val num', [
                  text(wantTrue ? 'true' : 'false'),
                ]),
              ]),
            ]),
          ];
        }

        if (ops.isEmpty) {
          return [
            _stageSelect(
              menuKey: 's${stage.id}-col',
              label: 'Column',
              value: allColNames.contains(stage.column)
                  ? stage.column
                  : allColNames.first,
              options: allColNames,
              onSelected: (v) {
                stage.column = v;
                final nextOps = _opsForColumn(schema[v]);
                stage.op = nextOps.isEmpty ? '' : nextOps.first;
                _recompute(resetPage: true);
              },
            ),
            div(classes: 'studio-field', [
              span(classes: 'studio-field__label', [text('Filter')]),
              span(classes: 'studio-field__hint', [
                text('No predicate for non-nullable ${col.kind.label}'),
              ]),
            ]),
          ];
        }

        final isBool = col.kind == ColumnKind.bools;
        final needsValue = !isBool &&
            activeOp != 'is null' &&
            activeOp != 'is not null';

        return [
          _stageSelect(
            menuKey: 's${stage.id}-col',
            label: 'Column',
            value: allColNames.contains(stage.column)
                ? stage.column
                : allColNames.first,
            options: allColNames,
            onSelected: (v) {
              stage.column = v;
              final nextOps = _opsForColumn(schema[v]);
              if (nextOps.isNotEmpty && !nextOps.contains(stage.op)) {
                stage.op = nextOps.first;
              }
              _recompute(resetPage: true);
            },
          ),
          _stageSelect(
            menuKey: 's${stage.id}-op',
            label: isBool ? 'Keep' : 'Condition',
            value: activeOp,
            options: ops,
            onSelected: (v) {
              stage.op = v;
              _recompute(resetPage: true);
            },
          ),
          if (needsValue)
            div(classes: 'studio-field', [
              span(classes: 'studio-field__label', [text('Value')]),
              input(
                [],
                classes: col.kind.isNumeric
                    ? 'studio-input studio-input--num'
                    : 'studio-input',
                type: InputType.text,
                value: stage.value,
                attributes: {
                  'placeholder': col.kind.isNumeric ? 'e.g. 50' : 'text...',
                  'aria-label': 'Filter value',
                },
                onInput: (val) {
                  stage.value = val.toString();
                  _recompute(resetPage: true);
                },
              ),
            ]),
        ];

      case _StageKind.compute:
        final safeNumCols = numColNames.isNotEmpty ? numColNames : allColNames;
        return [
          div(classes: 'studio-field', [
            span(classes: 'studio-field__label', [text('New column')]),
            input(
              [],
              classes: 'studio-input',
              type: InputType.text,
              value: stage.newColumn,
              attributes: {'aria-label': 'New column name'},
              onInput: (val) {
                stage.newColumn = val.toString();
                _recompute(resetPage: true);
              },
            ),
          ]),
          _stageSelect(
            menuKey: 's${stage.id}-left',
            label: 'Left',
            value: safeNumCols.contains(stage.leftColumn)
                ? stage.leftColumn
                : safeNumCols.first,
            options: safeNumCols,
            onSelected: (v) {
              stage.leftColumn = v;
              _recompute(resetPage: true);
            },
          ),
          _stageSelect(
            menuKey: 's${stage.id}-math',
            label: 'Op',
            value: stage.mathOp,
            options: _mathOps,
            narrow: true,
            onSelected: (v) {
              stage.mathOp = v;
              _recompute(resetPage: true);
            },
          ),
          _stageSelect(
            menuKey: 's${stage.id}-rmode',
            label: 'Right type',
            value: stage.rightMode,
            options: const ['Column', 'Number'],
            onSelected: (v) {
              stage.rightMode = v;
              _recompute(resetPage: true);
            },
          ),
          if (stage.rightMode == 'Column')
            _stageSelect(
              menuKey: 's${stage.id}-right',
              label: 'Right',
              value: safeNumCols.contains(stage.rightColumn)
                  ? stage.rightColumn
                  : safeNumCols.first,
              options: safeNumCols,
              onSelected: (v) {
                stage.rightColumn = v;
                _recompute(resetPage: true);
              },
            )
          else
            div(classes: 'studio-field', [
              span(classes: 'studio-field__label', [text('Constant')]),
              input(
                [],
                classes: 'studio-input studio-input--num',
                type: InputType.text,
                value: stage.rightNumber,
                attributes: {'aria-label': 'Numeric constant'},
                onInput: (val) {
                  stage.rightNumber = val.toString();
                  _recompute(resetPage: true);
                },
              ),
            ]),
        ];

      case _StageKind.groupBy:
        final safeNumCols = numColNames.isNotEmpty ? numColNames : allColNames;
        final unusedKeyCols = [
          for (final c in allColNames)
            if (!stage.groupKeys.contains(c)) c,
        ];
        return [
          div(classes: 'studio-group-builder', [
            div(classes: 'studio-group-section', [
              div(classes: 'studio-group-row', [
                for (var ki = 0; ki < stage.groupKeys.length; ki++)
                  div(classes: 'studio-group-item', [
                    _stageSelect(
                      menuKey: 's${stage.id}-gkey-$ki',
                      label: ki == 0 ? 'Group by' : 'Then by',
                      value: allColNames.contains(stage.groupKeys[ki])
                          ? stage.groupKeys[ki]
                          : allColNames.first,
                      options: allColNames,
                      onSelected: (v) {
                        stage.groupKeys[ki] = v;
                        _recompute(resetPage: true);
                      },
                    ),
                    if (stage.groupKeys.length > 1)
                      MdButton(
                        icon: 'close',
                        variant: MdButtonVariant.icon,
                        dense: true,
                        tooltip: 'Remove group key',
                        onPressed: () {
                          stage.groupKeys.removeAt(ki);
                          _openMenuKey = null;
                          _recompute(resetPage: true);
                        },
                      ),
                  ]),
                if (unusedKeyCols.isNotEmpty)
                  MdButton(
                    label: 'Add key',
                    icon: 'add',
                    variant: MdButtonVariant.text,
                    dense: true,
                    onPressed: () {
                      stage.groupKeys.add(unusedKeyCols.first);
                      _openMenuKey = null;
                      _recompute(resetPage: true);
                    },
                  ),
              ]),
            ]),
            div(classes: 'studio-group-section studio-group-metrics', [
              for (var ai = 0; ai < stage.groupAggs.length; ai++)
                div(classes: 'studio-group-row', [
                  _stageSelect(
                    menuKey: 's${stage.id}-agg-${stage.groupAggs[ai].id}',
                    label: ai == 0 ? 'Aggregation' : 'And',
                    value: stage.groupAggs[ai].metric,
                    options: numColNames.isNotEmpty
                        ? _aggMetrics
                        : const ['count'],
                    narrow: true,
                    onSelected: (v) {
                      stage.groupAggs[ai].metric = v;
                      _recompute(resetPage: true);
                    },
                  ),
                  if (stage.groupAggs[ai].metric != 'count')
                    _stageSelect(
                      menuKey: 's${stage.id}-acol-${stage.groupAggs[ai].id}',
                      label: ai == 0 ? 'Metric column' : 'Column',
                      value: safeNumCols.contains(stage.groupAggs[ai].column)
                          ? stage.groupAggs[ai].column
                          : safeNumCols.first,
                      options: safeNumCols,
                      onSelected: (v) {
                        stage.groupAggs[ai].column = v;
                        _recompute(resetPage: true);
                      },
                    ),
                  if (stage.groupAggs.length > 1)
                    MdButton(
                      icon: 'close',
                      variant: MdButtonVariant.icon,
                      dense: true,
                      tooltip: 'Remove metric',
                      onPressed: () {
                        stage.groupAggs.removeAt(ai);
                        _openMenuKey = null;
                        _recompute(resetPage: true);
                      },
                    ),
                ]),
              if (numColNames.isNotEmpty)
                div(classes: 'studio-group-add-row', [
                  MdButton(
                    label: 'Add metric',
                    icon: 'add',
                    variant: MdButtonVariant.tonal,
                    dense: true,
                    onPressed: () {
                      final usedCols = {
                        for (final a in stage.groupAggs) a.column,
                      };
                      final nextCol = numColNames.firstWhere(
                        (c) => !usedCols.contains(c),
                        orElse: () => numColNames.first,
                      );
                      stage.groupAggs.add(
                        _GroupAggSpec(
                          id: _nextStageId++,
                          metric: 'mean',
                          column: nextCol,
                        ),
                      );
                      _openMenuKey = null;
                      _recompute(resetPage: true);
                    },
                  ),
                ]),
            ]),
          ]),
        ];

      case _StageKind.sort:
        return [
          _stageSelect(
            menuKey: 's${stage.id}-scol',
            label: 'Column',
            value: allColNames.contains(stage.column)
                ? stage.column
                : allColNames.first,
            options: allColNames,
            onSelected: (v) {
              stage.column = v;
              _recompute(resetPage: true);
            },
          ),
          _stageSelect(
            menuKey: 's${stage.id}-sdir',
            label: 'Order',
            value: stage.descending ? 'Descending' : 'Ascending',
            options: const ['Descending', 'Ascending'],
            onSelected: (v) {
              stage.descending = v == 'Descending';
              _recompute(resetPage: true);
            },
          ),
        ];

      case _StageKind.topK:
        return [
          _stageSelect(
            menuKey: 's${stage.id}-tk',
            label: 'Rows',
            value: _topKPresets.contains('${stage.topK}')
                ? '${stage.topK}'
                : '25',
            options: _topKPresets,
            narrow: true,
            onSelected: (v) {
              stage.topK = int.tryParse(v) ?? 25;
              _recompute(resetPage: true);
            },
          ),
          _stageSelect(
            menuKey: 's${stage.id}-tdir',
            label: 'Pick',
            value: stage.descending ? 'Highest' : 'Lowest',
            options: const ['Highest', 'Lowest'],
            onSelected: (v) {
              stage.descending = v == 'Highest';
              _recompute(resetPage: true);
            },
          ),
          _stageSelect(
            menuKey: 's${stage.id}-tcol',
            label: 'By column',
            value: allColNames.contains(stage.column)
                ? stage.column
                : allColNames.first,
            options: allColNames,
            onSelected: (v) {
              stage.column = v;
              _recompute(resetPage: true);
            },
          ),
        ];

      case _StageKind.distinct:
        final distinctOptions = ['All columns', ...allColNames];
        return [
          _stageSelect(
            menuKey: 's${stage.id}-dcol',
            label: 'Unique on',
            value: distinctOptions.contains(stage.distinctColumn)
                ? stage.distinctColumn
                : 'All columns',
            options: distinctOptions,
            onSelected: (v) {
              stage.distinctColumn = v;
              _recompute(resetPage: true);
            },
          ),
        ];
    }
  }

  Component _stageSelect({
    required String menuKey,
    required String label,
    required String value,
    required List<String> options,
    required void Function(String) onSelected,
    bool narrow = false,
  }) {
    final open = _openMenuKey == menuKey;
    return div(
      classes: narrow ? 'studio-field studio-field--narrow' : 'studio-field',
      [
        span(classes: 'studio-field__label', [text(label)]),
        MdSelect(
          value: value,
          options: options,
          open: open,
          ariaLabel: label,
          onToggle: () => setState(() {
            _openMenuKey = open ? null : menuKey;
          }),
          onClose: () => setState(() => _openMenuKey = null),
          onSelected: (v) {
            _openMenuKey = null;
            onSelected(v);
          },
        ),
      ],
    );
  }
}

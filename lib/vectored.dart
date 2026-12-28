// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:vectored/src/long_tensor.dart';

import 'src/double_tensor.dart';
import 'src/float_tensor.dart';
import 'src/int_tensor.dart';

export 'src/float_tensor.dart';
export 'src/int_tensor.dart';
export 'src/double_tensor.dart';
export 'src/long_tensor.dart';
export 'src/fenwick_tree.dart';
export 'src/mirror_segment_tree.dart';
export 'src/parallel/pool.dart' show WorkerPool;
export 'src/series.dart';
export 'src/text_series.dart';
export 'src/bitset.dart';
export 'src/accurate_sum.dart' show DecimalTotal;
export 'src/condition.dart'
    show
        Condition,
        Conditions,
        FlagConditions,
        NumberConditions,
        TextConditions;
export 'src/data_frame.dart'
    show DataFrame, DataFrameColumn, DataFrameView, DataFrameViewColumn;
export 'src/derived.dart' show Derived;
export 'src/expr.dart'
    show
        Agg,
        AggregationOver,
        Aggregations,
        Choices,
        Column,
        DecimalAggArithmetic,
        DecimalExpressions,
        Expr,
        Fallbacks,
        NumberAggregations,
        OrderedAggregations,
        Trackable,
        WholeAggArithmetic,
        WholeExpressions;
export 'src/group_by.dart' show GroupBy;
export 'src/constraint.dart'
    show Constraint, ConstraintViolation, FrameConstraints;
export 'src/history.dart' show FrameHistory;
export 'src/spatial_index.dart'
    show
        BoxIndex,
        FrameSpatial,
        GridIndex,
        PointIndex,
        SegmentIndex,
        SpatialIndex;
export 'src/ingest.dart' show FrameIngest;
export 'src/index.dart' show SortedIndex;
export 'src/join.dart' show Keep, Lookups, SetLogic;
export 'src/live_group_by.dart' show LiveGroupBy;
export 'src/monoid.dart'
    show
        Aggregation,
        CommGroup,
        CommMonoid,
        Monoid,
        MonoidLawError,
        Monoids,
        Selective;
export 'src/range_totals.dart' show RangeTotals;
export 'src/schema.dart' show ColumnData, ColumnKind, RowBuilder, Schema;
export 'src/sort.dart' show SortKey;
export 'src/time.dart'
    show
        DateTimeExpressions,
        DateTimeFormat,
        DurationConditions,
        DurationExpressions,
        TextTimeExpressions,
        TimeAggArithmetic,
        TimeConditions,
        TimeUnit,
        WholeTimeExpressions,
        ZonedTime;
export 'src/vectored_file.dart'
    show
        VectoredFile,
        VectoredFiles,
        VectoredFollower,
        VectoredStream,
        VectoredWriter;
export 'src/write_arrow.dart' show ArrowFiles;
export 'src/write_parquet.dart' show ParquetFiles;
export 'src/simd_ops.dart';
export 'src/running_quantile.dart' show RunningMedian, RunningQuantile;
export 'src/multiset.dart';
export 'src/running_top.dart';
export 'src/vector.dart';
export 'src/vector_frame.dart';
export 'src/watch.dart'
    show
        ChangeDetail,
        Delivery,
        FrameChange,
        FrameWatch,
        RowEdited,
        RowStep,
        RowValues,
        RowsAdded,
        RowsRemoved;
export 'src/sliding_window.dart';
export 'src/console_table.dart';

typedef TensorF = FloatTensor;
typedef TensorI = IntTensor;
typedef TensorD = DoubleTensor;
typedef TensorL = LongTensor;

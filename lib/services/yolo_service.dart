import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

import '../constants/app_constants.dart';
import '../models/detection_result.dart';

/// YOLOv8 モデルを使った物体検出サービス
///
/// 推論エンジンは flutter_onnxruntime（公式 ONNX Runtime の Android AAR を利用）。
/// 旧 onnxruntime パッケージ（1.4.1）は同梱ネイティブライブラリが
/// 16KB ページサイズ非対応のため置き換えた。
class YoloService {
  final OnnxRuntime _ort = OnnxRuntime();
  OrtSession? _session;
  bool _isInitialized = false;

  bool get isInitialized => _isInitialized;

  /// モデルを読み込みセッションを初期化する
  Future<void> initialize() async {
    if (_isInitialized) return;

    final sessionOptions = OrtSessionOptions(intraOpNumThreads: 4);

    // セッション生成はネイティブ側で行われるため UI スレッドはブロックされない。
    // アセットは一時ディレクトリに展開されてから読み込まれる。
    _session = await _ort.createSessionFromAsset(
      AppConstants.modelAssetPath,
      options: sessionOptions,
    );

    _isInitialized = true;
  }

  /// 前処理済み画像データから検出を行う
  ///
  /// [inputData] は [1, 3, 640, 640] 形式の Float32List
  /// [letterbox] はレターボックス情報（座標変換用）
  Future<List<DetectionResult>> detect(
    Float32List inputData,
    LetterboxInfo letterbox,
  ) async {
    final session = _session;
    if (!_isInitialized || session == null) return [];

    final inputTensor = await OrtValue.fromList(
      inputData,
      [1, 3, AppConstants.modelInputSize, AppConstants.modelInputSize],
    );

    Map<String, OrtValue> outputs = const {};
    try {
      outputs = await session.run({session.inputNames.first: inputTensor});
      if (outputs.isEmpty) return [];

      final outputTensor = outputs[session.outputNames.first] ?? outputs.values.first;
      final outputShape = outputTensor.shape;
      final outputData = await outputTensor.asFlattenedList();

      // YOLOv8 出力をパースして DetectionResult に変換
      final detections = _parseOutput(outputData, outputShape, letterbox);

      debugPrint('[yolo] detections after NMS: ${detections.length}');

      return detections;
    } finally {
      // リソース解放
      await inputTensor.dispose();
      for (final output in outputs.values) {
        await output.dispose();
      }
    }
  }

  /// YOLOv8 出力 [1, (4+numClasses), numBoxes] を解析
  ///
  /// [flat] は出力テンソルを 1 次元に並べたもの。
  /// 要素 (feature f, box i) は flat[f * numBoxes + i] にある。
  List<DetectionResult> _parseOutput(
    List<dynamic> flat,
    List<int> shape,
    LetterboxInfo letterbox,
  ) {
    // shape: [1, 10, 8400]
    final int numFeatures = shape[1]; // 10
    final int numClasses = AppConstants.labels.length; // 6
    final int numBoxes = shape[2]; // 8400

    assert(numFeatures == 4 + numClasses,
        'Model output features ($numFeatures) != 4 + $numClasses');

    double at(int feature, int box) =>
        (flat[feature * numBoxes + box] as num).toDouble();

    final List<DetectionResult> results = [];
    final int inputSize = AppConstants.modelInputSize;
    double globalMaxScore = 0;

    for (int i = 0; i < numBoxes; i++) {
      // バウンディングボックス (model 座標系 0..640)
      final double cx = at(0, i);
      final double cy = at(1, i);
      final double w = at(2, i);
      final double h = at(3, i);

      // 最大クラスを検索
      double maxScore = 0;
      int maxClassIdx = 0;
      for (int c = 0; c < numClasses; c++) {
        final double score = at(4 + c, i);
        if (score > maxScore) {
          maxScore = score;
          maxClassIdx = c;
        }
      }

      if (maxScore > globalMaxScore) globalMaxScore = maxScore;
      if (maxScore < AppConstants.confidenceThreshold) continue;

      // モデル座標からレターボックス除去 → 正規化座標 [0, 1] に変換
      final double x1 = ((cx - w / 2) - letterbox.padX) / (inputSize - 2 * letterbox.padX);
      final double y1 = ((cy - h / 2) - letterbox.padY) / (inputSize - 2 * letterbox.padY);
      final double x2 = ((cx + w / 2) - letterbox.padX) / (inputSize - 2 * letterbox.padX);
      final double y2 = ((cy + h / 2) - letterbox.padY) / (inputSize - 2 * letterbox.padY);

      results.add(DetectionResult(
        boundingBox: Rect.fromLTRB(
          x1.clamp(0.0, 1.0),
          y1.clamp(0.0, 1.0),
          x2.clamp(0.0, 1.0),
          y2.clamp(0.0, 1.0),
        ),
        classIndex: maxClassIdx,
        label: AppConstants.labels[maxClassIdx],
        confidence: maxScore,
        score: AppConstants.scores[maxClassIdx],
      ));
    }

    debugPrint('[parse] numBoxes=$numBoxes globalMaxScore=${globalMaxScore.toStringAsFixed(4)} passed=${results.length}');
    // NMS 適用
    return _nms(results);
  }

  /// Non-Maximum Suppression
  List<DetectionResult> _nms(List<DetectionResult> detections) {
    if (detections.isEmpty) return [];

    // 信頼度の降順でソート
    detections.sort((a, b) => b.confidence.compareTo(a.confidence));

    final List<DetectionResult> kept = [];
    final suppressed = List<bool>.filled(detections.length, false);

    for (int i = 0; i < detections.length; i++) {
      if (suppressed[i]) continue;
      kept.add(detections[i]);

      for (int j = i + 1; j < detections.length; j++) {
        if (suppressed[j]) continue;
        if (_iou(detections[i].boundingBox, detections[j].boundingBox) >
            AppConstants.iouThreshold) {
          suppressed[j] = true;
        }
      }
    }

    return kept;
  }

  /// IoU (Intersection over Union) を計算
  double _iou(Rect a, Rect b) {
    final intersection = a.intersect(b);
    if (intersection.isEmpty || intersection.width <= 0 || intersection.height <= 0) {
      return 0.0;
    }

    final intersectionArea = intersection.width * intersection.height;
    final unionArea = a.width * a.height + b.width * b.height - intersectionArea;

    return unionArea > 0 ? intersectionArea / unionArea : 0.0;
  }

  /// リソースの解放
  ///
  /// Riverpod の onDispose から呼ばれるため同期メソッドのままにし、
  /// セッションのクローズは待たずに実行する。
  void dispose() {
    final session = _session;
    _session = null;
    _isInitialized = false;
    if (session != null) {
      unawaited(session.close());
    }
  }
}

import 'package:camera/camera.dart';
import 'package:tflite_flutter/tflite_flutter.dart';
import 'package:steermate/services/trip_logger_service.dart';
import 'package:image/image.dart' as img;

class MLService {
  Interpreter? _interpreter;
  bool _isInitialized = false;

  // Model configuration
  static const String modelPath = 'assets/models/traffic_sign_model.tflite';

  // These are read dynamically from the model at init time.
  int _inputSize = 224;
  List<int> _outputShape = [];
  bool _isFloat32Input = true; // false for int8/uint8 quantized models

  // All 43 GTSRB traffic sign classes (indices match class IDs)
  static const List<String> labels = [
    'speed_limit_20',                       // 0
    'speed_limit_30',                       // 1
    'speed_limit_50',                       // 2
    'speed_limit_60',                       // 3
    'speed_limit_70',                       // 4
    'speed_limit_80',                       // 5
    'end_speed_limit_80',                   // 6
    'speed_limit_100',                      // 7
    'speed_limit_120',                      // 8
    'no_passing',                           // 9
    'no_passing_vehicles_over_3.5t',        // 10
    'right_of_way_next_intersection',       // 11
    'priority_road',                        // 12
    'yield',                                // 13
    'stop',                                 // 14
    'no_vehicles',                          // 15
    'vehicles_over_3.5t_prohibited',        // 16
    'no_entry',                             // 17
    'general_caution',                      // 18
    'dangerous_curve_left',                 // 19
    'dangerous_curve_right',                // 20
    'double_curve',                         // 21
    'bumpy_road',                           // 22
    'slippery_road',                        // 23
    'road_narrows_right',                   // 24
    'road_work',                            // 25
    'traffic_signals',                      // 26
    'pedestrians',                          // 27
    'children_crossing',                    // 28
    'bicycles_crossing',                    // 29
    'beware_ice_snow',                      // 30
    'wild_animals_crossing',                // 31
    'end_all_limits',                       // 32
    'turn_right_ahead',                     // 33
    'turn_left_ahead',                      // 34
    'ahead_only',                           // 35
    'go_straight_or_right',                 // 36
    'go_straight_or_left',                  // 37
    'keep_right',                           // 38
    'keep_left',                            // 39
    'roundabout_mandatory',                 // 40
    'end_no_passing',                       // 41
    'end_no_passing_vehicles_over_3.5t',    // 42
  ];

  Future<bool> initialize() async {
    try {
      // Load model
      _interpreter = await Interpreter.fromAsset(modelPath);

      // Read actual input shape from the model (e.g. [1, 640, 640, 3])
      var inputTensors = _interpreter!.getInputTensors();
      var outputTensors = _interpreter!.getOutputTensors();

      if (inputTensors.isNotEmpty) {
        final inputTensor = inputTensors.first;
        final inputShape = inputTensor.shape; // e.g. [1, 640, 640, 3]
        if (inputShape.length >= 3) {
          _inputSize = inputShape[1]; // height dimension
        }

        // Detect whether model expects float32 or uint8/int8 input.
        // TfLiteType: float32=1, int8=9, uint8=3
        final inputType = inputTensor.type;
        _isFloat32Input = (inputType.toString().contains('float'));
        print('  Input tensor type: $inputType (float32=$_isFloat32Input)');
      }

      if (outputTensors.isNotEmpty) {
        _outputShape = List<int>.from(outputTensors.first.shape);
      }

      print('Model loaded.');
      print('  Input size (dynamic): $_inputSize x $_inputSize');
      print('  Output shape: $_outputShape');

      _isInitialized = true;
      return true;
    } catch (e) {
      print('Error initializing ML model: $e');
      print('Note: Place a trained TFLite model at $modelPath');
      _isInitialized = false;
      return false;
    }
  }

  Future<SignDetection?> detectSign(CameraImage cameraImage) async {
    if (!_isInitialized || _interpreter == null) {
      return null;
    }

    try {
      // Convert camera image to format expected by model
      final input = _preprocessImage(cameraImage);

      // Allocate output buffer matching the actual model output shape.
      final output = _allocateOutput();
      _interpreter!.run(input, output);

      // Parse the best class from the output.
      final result = _parseOutput(output);
      if (result != null) {
        return result;
      }

      return null;
    } catch (e) {
      print('Error during inference: $e');
      return null;
    }
  }

  /// Allocate an output buffer that matches [_outputShape].
  dynamic _allocateOutput() {
    if (_outputShape.isEmpty) {
      // Fallback: assume simple classification [1, num_classes]
      return List.generate(1, (_) => List.filled(labels.length, 0.0));
    }

    // Build a nested list matching _outputShape, filled with 0.0.
    dynamic _buildList(List<int> shape, int dim) {
      if (dim == shape.length - 1) {
        return List.filled(shape[dim], 0.0);
      }
      return List.generate(shape[dim], (_) => _buildList(shape, dim + 1));
    }

    return _buildList(_outputShape, 0);
  }

  /// Parse model output for both classification and detection shapes.
  SignDetection? _parseOutput(dynamic output) {
    // --- Case 1: Classification model: [1, num_classes] ---
    if (_outputShape.length == 2) {
      final numClasses = _outputShape[1];
      final row = output[0] as List;
      return _bestClass(row, numClasses);
    }

    // --- Case 2: YOLOv8-style detection with 3-D output ---
    // PyTorch native: [1, 4+num_classes, num_detections]  e.g. [1, 47, 8400]
    // TFLite export:  [1, num_detections, 4+num_classes]  e.g. [1, 8400, 47]
    if (_outputShape.length == 3) {
      final dim1 = _outputShape[1];
      final dim2 = _outputShape[2];
      final expectedFeatures = 4 + labels.length; // e.g. 47

      bool transposed;
      int numDetections;
      int numClasses;

      if (dim2 == expectedFeatures || (dim2 > 4 && dim2 <= expectedFeatures && dim1 > dim2)) {
        // TFLite transposed format: [1, detections, features]
        transposed = true;
        numDetections = dim1;
        numClasses = dim2 - 4;
      } else if (dim1 == expectedFeatures || (dim1 > 4 && dim1 <= expectedFeatures && dim2 > dim1)) {
        // PyTorch native format: [1, features, detections]
        transposed = false;
        numDetections = dim2;
        numClasses = dim1 - 4;
      } else {
        // Fallback: guess by which dim is smaller
        if (dim2 < dim1) {
          transposed = true;
          numDetections = dim1;
          numClasses = dim2 - 4;
        } else {
          transposed = false;
          numDetections = dim2;
          numClasses = dim1 - 4;
        }
      }

      if (numClasses <= 0 || numClasses > labels.length) {
        print('YOLOv8 parse: unexpected numClasses=$numClasses (shape=$_outputShape)');
        return null;
      }

      double bestConf = 0.0;
      int bestClassIdx = -1;

      for (int d = 0; d < numDetections; d++) {
        for (int c = 0; c < numClasses; c++) {
          final double conf;
          if (transposed) {
            // [1, detections, features] → output[0][d][4+c]
            conf = ((output[0][d][4 + c]) as num).toDouble();
          } else {
            // [1, features, detections] → output[0][4+c][d]
            conf = ((output[0][4 + c][d]) as num).toDouble();
          }
          if (conf > bestConf) {
            bestConf = conf;
            bestClassIdx = c;
          }
        }
      }

      if (bestConf > 0.5 && bestClassIdx >= 0 && bestClassIdx < labels.length) {
        return SignDetection(
          timestamp: DateTime.now(),
          className: labels[bestClassIdx],
          confidence: bestConf,
          bbox: {},
        );
      }
      return null;
    }

    // Unknown shape — try treating output[0] as flat scores.
    try {
      final row = output[0] as List;
      return _bestClass(row, row.length);
    } catch (_) {
      return null;
    }
  }

  /// Pick the highest-confidence class from a flat [row] of scores.
  SignDetection? _bestClass(List row, int numClasses) {
    double maxConf = 0.0;
    int bestIdx = -1;
    final count = numClasses < labels.length ? numClasses : labels.length;
    for (int i = 0; i < count; i++) {
      final c = (row[i] as num).toDouble();
      if (c > maxConf) {
        maxConf = c;
        bestIdx = i;
      }
    }
    if (maxConf > 0.5 && bestIdx >= 0) {
      return SignDetection(
        timestamp: DateTime.now(),
        className: labels[bestIdx],
        confidence: maxConf,
        bbox: {},
      );
    }
    return null;
  }

  /// Preprocess camera frame into the shape/type the model expects.
  /// Returns [1, H, W, 3] with either float [0,1] or int [0,255].
  dynamic _preprocessImage(CameraImage cameraImage) {
    // Convert YUV420 camera frame to RGB image.
    final rgbImage = _convertYUV420ToImage(cameraImage);
    if (rgbImage == null) {
      // Fallback: neutral gray input
      final fillVal = _isFloat32Input ? 0.5 : 128;
      return List.generate(
        1,
        (_) => List.generate(
          _inputSize,
          (_) => List.generate(
            _inputSize,
            (_) => List.filled(3, fillVal),
          ),
        ),
      );
    }

    // Android camera frames are landscape; rotate 90° clockwise so the
    // model sees an upright image (matching GTSRB training data).
    final rotated = img.copyRotate(rgbImage, angle: 90);

    // Resize to model input size (dynamically read).
    final resized = img.copyResize(
      rotated,
      width: _inputSize,
      height: _inputSize,
      interpolation: img.Interpolation.linear,
    );

    if (_isFloat32Input) {
      // Float32 model — normalize to [0, 1]
      return List.generate(
        1,
        (_) => List.generate(
          _inputSize,
          (y) => List.generate(
            _inputSize,
            (x) {
              final p = resized.getPixel(x, y);
              return <double>[p.r / 255.0, p.g / 255.0, p.b / 255.0];
            },
          ),
        ),
      );
    } else {
      // Int8/Uint8 quantized model — keep raw 0-255 values
      return List.generate(
        1,
        (_) => List.generate(
          _inputSize,
          (y) => List.generate(
            _inputSize,
            (x) {
              final p = resized.getPixel(x, y);
              return <int>[p.r.toInt(), p.g.toInt(), p.b.toInt()];
            },
          ),
        ),
      );
    }
  }

  img.Image? _convertYUV420ToImage(CameraImage image) {
    if (image.format.group != ImageFormatGroup.yuv420) {
      return null;
    }

    final width = image.width;
    final height = image.height;

    final planeY = image.planes[0];
    final planeU = image.planes[1];
    final planeV = image.planes[2];

    final yBytes = planeY.bytes;
    final uBytes = planeU.bytes;
    final vBytes = planeV.bytes;

    final yRowStride = planeY.bytesPerRow;
    final uvRowStride = planeU.bytesPerRow;
    final uvPixelStride = planeU.bytesPerPixel ?? 1;

    final out = img.Image(width: width, height: height);

    for (int y = 0; y < height; y++) {
      final yRowOffset = yRowStride * y;
      final uvRowOffset = uvRowStride * (y >> 1);

      for (int x = 0; x < width; x++) {
        final yIndex = yRowOffset + x;
        final uvIndex = uvRowOffset + (x >> 1) * uvPixelStride;

        final yp = yBytes[yIndex];
        final up = uBytes[uvIndex];
        final vp = vBytes[uvIndex];

        final yf = yp.toDouble();
        final uf = (up - 128).toDouble();
        final vf = (vp - 128).toDouble();

        int r = (yf + 1.402 * vf).round();
        int g = (yf - 0.344136 * uf - 0.714136 * vf).round();
        int b = (yf + 1.772 * uf).round();

        if (r < 0) r = 0;
        if (r > 255) r = 255;
        if (g < 0) g = 0;
        if (g > 255) g = 255;
        if (b < 0) b = 0;
        if (b > 255) b = 255;

        out.setPixelRgba(x, y, r, g, b, 255);
      }
    }

    return out;
  }

  /// Returns the speed limit in km/h, or null.
  /// Returns 0.0 for "end" signs (end_speed_limit_80, end_all_limits) so the
  /// caller can clear the current limit.
  double? extractSpeedLimit(String className) {
    // End-of-limit signs → return 0 to signal "clear limit"
    if (className == 'end_speed_limit_80' || className == 'end_all_limits') {
      return 0;
    }
    if (className.startsWith('speed_limit_')) {
      final speedStr = className.replaceAll('speed_limit_', '');
      return double.tryParse(speedStr);
    }
    return null;
  }

  void dispose() {
    _interpreter?.close();
    _interpreter = null;
    _isInitialized = false;
  }
}

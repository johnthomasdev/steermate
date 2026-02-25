import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:steermate/providers/trip_provider.dart';
import 'package:steermate/services/sensor_service.dart';
import 'package:steermate/services/ekf_service.dart';
import 'package:steermate/services/alert_service.dart';
import 'package:steermate/services/trip_logger_service.dart';
import 'package:steermate/services/ml_service.dart';
import 'package:steermate/services/camera_service.dart';
import 'package:steermate/services/api_service.dart';
import 'package:steermate/screens/trip/trip_report_screen.dart';

class TripActiveScreen extends StatefulWidget {
  const TripActiveScreen({super.key});

  @override
  State<TripActiveScreen> createState() => _TripActiveScreenState();
}

class _TripActiveScreenState extends State<TripActiveScreen> {
  final SensorService _sensorService = SensorService();
  final EKFService _ekfService = EKFService();
  final AlertService _alertService = AlertService();
  final TripLoggerService _tripLogger = TripLoggerService();
  final MLService _mlService = MLService();
  final CameraService _cameraService = CameraService();

  StreamSubscription? _sensorSubscription;
  StreamSubscription? _alertSubscription;

  bool _isTripActive = false;
  double _currentSpeed = 0.0;
  double? _speedLimit;
  int _unsafeEvents = 0;
  String _statusText = 'Ready to start trip';

  // Detected sign
  String _lastDetectedSign = 'No sign detected';

  // Sensor readings
  double _accelX = 0, _accelY = 0, _accelZ = 0;
  double _gyroX = 0, _gyroY = 0, _gyroZ = 0;

  @override
  void initState() {
    super.initState();
    _initializeServices();
  }

  Future<void> _initializeServices() async {
    await _mlService.initialize();
    await _alertService.initialize();
    _alertService.setSpeedLimit(_speedLimit);
  }

  Future<void> _startTrip() async {
    final tripProvider = Provider.of<TripProvider>(context, listen: false);
    try {
      await _sensorService.start();

      if (!mounted) return;

      // Camera + ML detection (best-effort)
      final cameraOk = await _cameraService.initialize();
      if (cameraOk) {
        await _cameraService.startCapture((detection) {
          _tripLogger.logSignDetection(detection);
          setState(() {
            _lastDetectedSign =
                detection.className.replaceAll('_', ' ').toUpperCase();
          });
          final limit = _mlService.extractSpeedLimit(detection.className);
          if (limit != null) {
            setState(() {
              _speedLimit = limit > 0 ? limit : null;
            });
            _alertService.setSpeedLimit(limit > 0 ? limit : null);
          }
        });
      }

      _sensorSubscription = _sensorService.sensorStream.listen((sensorData) {
        final ekfOutput = _ekfService.processSensorData(sensorData);
        if (ekfOutput != null) {
          _tripLogger.logEKFOutput(ekfOutput);
          _alertService.checkEKFOutput(
            ekfOutput,
            sensorData.lat,
            sensorData.lon,
          );

          setState(() {
            final gpsSpeedKmh = (sensorData.speed ?? 0.0) * 3.6;
            final ekfSpeedKmh = ekfOutput.speed * 3.6;
            _currentSpeed = gpsSpeedKmh > 0 ? gpsSpeedKmh : ekfSpeedKmh;

            _accelX = sensorData.accelX ?? 0;
            _accelY = sensorData.accelY ?? 0;
            _accelZ = sensorData.accelZ ?? 0;
            _gyroX = sensorData.gyroX ?? 0;
            _gyroY = sensorData.gyroY ?? 0;
            _gyroZ = sensorData.gyroZ ?? 0;
          });
        }
      });

      _alertSubscription = _alertService.alertStream.listen((alert) {
        _tripLogger.logAlert(alert);
        setState(() {
          _unsafeEvents++;
        });
        _showAlert(alert);
      });

      _tripLogger.startTrip();
      tripProvider.startTrip();

      setState(() {
        _isTripActive = true;
        _statusText = 'Trip in progress';
        _unsafeEvents = 0;
        _lastDetectedSign = 'No sign detected';
      });
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error starting trip: $e')),
      );
    }
  }

  Future<void> _endTrip() async {
    final tripProvider = Provider.of<TripProvider>(context, listen: false);
    _sensorSubscription?.cancel();
    _alertSubscription?.cancel();
    _sensorService.stop();
    await _cameraService.stopCapture();

    final trip = _tripLogger.endTrip();
    tripProvider.endTrip();

    if (trip != null) {
      try {
        final tripJson = _tripLogger.tripToJson(trip);
        final response = await ApiService.uploadTrip(tripJson);

        if (response.statusCode == 201) {
          final tripId = response.data['id'];

          if (mounted) {
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => TripReportScreen(tripId: tripId),
              ),
            );
          }
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Error uploading trip: $e')),
          );
        }
      }
    }

    setState(() {
      _isTripActive = false;
      _statusText = 'Trip ended';
      _currentSpeed = 0.0;
      _accelX = 0;
      _accelY = 0;
      _accelZ = 0;
      _gyroX = 0;
      _gyroY = 0;
      _gyroZ = 0;
    });
  }

  void _showAlert(AlertEvent alert) {
    String message;
    switch (alert.type) {
      case AlertType.hardBrake:
        message = 'Hard braking detected!';
        break;
      case AlertType.harshAccel:
        message = 'Harsh acceleration detected!';
        break;
      case AlertType.unsafeCurve:
        message = 'Unsafe cornering detected!';
        break;
      case AlertType.overspeed:
        message = 'Overspeed detected!';
        break;
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: Colors.red,
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  void dispose() {
    _sensorSubscription?.cancel();
    _alertSubscription?.cancel();
    _sensorService.dispose();
    _alertService.dispose();
    _mlService.dispose();
    _cameraService.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            return SingleChildScrollView(
              padding: const EdgeInsets.all(24.0),
              child: ConstrainedBox(
                constraints:
                    BoxConstraints(minHeight: constraints.maxHeight - 48),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Center(
                      child: Icon(
                        Icons.directions_car,
                        size: 100,
                        color: Colors.blue,
                      ),
                    ),
                    const SizedBox(height: 32),
                    Text(
                      _statusText,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 48),
                    if (_isTripActive) ...[
                      Center(child: _buildSpeedDisplay()),
                      const SizedBox(height: 16),
                      Center(child: _buildSpeedLimitSelector()),
                      const SizedBox(height: 16),
                      _buildDetectedSign(),
                      const SizedBox(height: 16),
                      _buildStats(),
                    ],
                    const SizedBox(height: 48),
                    Center(
                      child: ElevatedButton.icon(
                        onPressed: _isTripActive ? _endTrip : _startTrip,
                        icon:
                            Icon(_isTripActive ? Icons.stop : Icons.play_arrow),
                        label:
                            Text(_isTripActive ? 'End Trip' : 'Start Trip'),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 32,
                            vertical: 16,
                          ),
                          backgroundColor:
                              _isTripActive ? Colors.red : Colors.green,
                          foregroundColor: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildSpeedDisplay() {
    return Container(
      padding: const EdgeInsets.all(32),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: Colors.blue, width: 4),
      ),
      child: Column(
        children: [
          Text(
            _currentSpeed.toStringAsFixed(0),
            style: const TextStyle(
              fontSize: 48,
              fontWeight: FontWeight.bold,
            ),
          ),
          const Text(
            'km/h',
            style: TextStyle(fontSize: 16),
          ),
          if (_speedLimit != null) ...[
            const SizedBox(height: 8),
            Text(
              'Limit: ${_speedLimit!.toStringAsFixed(0)} km/h',
              style: TextStyle(
                fontSize: 14,
                color:
                    _currentSpeed > _speedLimit! ? Colors.red : Colors.grey,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSpeedLimitSelector() {
    final limits = <double?>[null, 20, 30, 50, 60, 70, 80, 100, 120];
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.speed, size: 20, color: Colors.orange),
        const SizedBox(width: 8),
        const Text('Speed Limit:', style: TextStyle(fontSize: 14)),
        const SizedBox(width: 8),
        DropdownButton<double?>(
          value: _speedLimit,
          underline: Container(height: 2, color: Colors.orange),
          items: limits.map((limit) {
            return DropdownMenuItem<double?>(
              value: limit,
              child: Text(
                limit == null ? 'None' : '${limit.toInt()} km/h',
                style: const TextStyle(fontSize: 14),
              ),
            );
          }).toList(),
          onChanged: (value) {
            setState(() {
              _speedLimit = value;
            });
            _alertService.setSpeedLimit(value);
          },
        ),
      ],
    );
  }

  Widget _buildDetectedSign() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          children: [
            const Icon(Icons.signpost, size: 32, color: Colors.orange),
            const SizedBox(height: 8),
            Text(
              _lastDetectedSign,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              'Traffic Sign Detection',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStats() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          children: [
            // Unsafe events
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _buildStatItem('Unsafe Events', _unsafeEvents.toString()),
              ],
            ),
            const SizedBox(height: 12),
            // Accelerometer
            const Text(
              'Accelerometer (m/s²)',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _buildStatItem('X', _accelX.toStringAsFixed(1)),
                _buildStatItem('Y', _accelY.toStringAsFixed(1)),
                _buildStatItem('Z', _accelZ.toStringAsFixed(1)),
              ],
            ),
            const SizedBox(height: 12),
            // Gyroscope
            const Text(
              'Gyroscope (rad/s)',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _buildStatItem('X', _gyroX.toStringAsFixed(2)),
                _buildStatItem('Y', _gyroY.toStringAsFixed(2)),
                _buildStatItem('Z', _gyroZ.toStringAsFixed(2)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatItem(String label, String value) {
    return Column(
      children: [
        Text(
          value,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.bold,
          ),
        ),
        Text(
          label,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 12, color: Colors.grey),
        ),
      ],
    );
  }
}

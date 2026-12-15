import 'dart:async';

import 'package:ax25_ble/ax25_ble.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mail_core/mail_core.dart';

import '../ble.dart';
import '../providers.dart';

/// Lists nearby Bluetooth devices for [linkKind] and returns the one picked.
class BleDevicePickerScreen extends ConsumerStatefulWidget {
  const BleDevicePickerScreen({super.key, required this.linkKind, this.scanTimeout = const Duration(seconds: 10)});

  final LinkKind linkKind;
  final Duration scanTimeout;

  static Future<BleScannedDevice?> show(BuildContext context, LinkKind linkKind) => Navigator.of(context)
      .push<BleScannedDevice>(
        MaterialPageRoute<BleScannedDevice>(builder: (_) => BleDevicePickerScreen(linkKind: linkKind)),
      );

  @override
  ConsumerState<BleDevicePickerScreen> createState() => _BleDevicePickerScreenState();
}

enum _Problem { off, denied, failed, noneFound }

class _BleDevicePickerScreenState extends ConsumerState<BleDevicePickerScreen> {
  late final BleBackend _central;
  final _devices = <String, BleScannedDevice>{};
  StreamSubscription<BleScannedDevice>? _sub;
  Timer? _timeout;
  var _scanning = true;
  _Problem? _problem;

  @override
  void initState() {
    super.initState();
    _central = ref.read(bleBackendProvider);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_startScan());
    });
  }

  @override
  void dispose() {
    _timeout?.cancel();
    _sub?.cancel();
    unawaited(_stopQuietly());
    super.dispose();
  }

  Future<void> _stopQuietly() async {
    try {
      await _central.stopScan();
    } catch (_) {
      // Nothing to tell the user about a scan that is already stopping.
    }
  }

  bool _matches(BleScannedDevice device) => switch (widget.linkKind) {
    LinkKind.tdbl1 => device.name == tdBl1AdvertisedName,
    LinkKind.bleKiss => device.serviceUuids.contains(kissBleServiceUuid),
    _ => false,
  };

  Future<void> _startScan() async {
    _timeout?.cancel();
    _timeout = null;
    unawaited(_sub?.cancel());
    _sub = null;
    if (!mounted) return;
    setState(() {
      _devices.clear();
      _scanning = true;
      _problem = null;
    });
    _sub = _central.scanResults.listen((device) {
      if (!mounted || !_matches(device)) return;
      setState(() => _devices[device.deviceId] = device);
    }, onError: (Object error, StackTrace _) => _failed(error));
    try {
      await _central.startScan(
        withServices: widget.linkKind == LinkKind.bleKiss ? const <String>[kissBleServiceUuid] : const <String>[],
        namePrefix: widget.linkKind == LinkKind.tdbl1 ? tdBl1AdvertisedName : null,
      );
    } on Object catch (error) {
      if (mounted) _failed(error);
      return;
    }
    if (!mounted) return;
    _timeout = Timer(widget.scanTimeout, _onTimeout);
  }

  void _failed(Object error) {
    _timeout?.cancel();
    _timeout = null;
    unawaited(_sub?.cancel());
    _sub = null;
    unawaited(_stopQuietly());
    if (!mounted) return;
    setState(() {
      _scanning = false;
      _problem = switch (classifyBleProblem(error)) {
        BleProblem.off => _Problem.off,
        BleProblem.denied => _Problem.denied,
        BleProblem.failed => _Problem.failed,
      };
    });
  }

  void _onTimeout() {
    if (!mounted) return;
    _sub?.cancel();
    _sub = null;
    unawaited(_stopQuietly());
    setState(() {
      _scanning = false;
      if (_devices.isEmpty) _problem = _Problem.noneFound;
    });
  }

  void _pick(BleScannedDevice device) {
    _timeout?.cancel();
    _timeout = null;
    unawaited(_sub?.cancel());
    _sub = null;
    unawaited(_stopQuietly());
    Navigator.of(context).pop(device);
  }

  String _message(_Problem problem) => switch (problem) {
    _Problem.off => 'Bluetooth is off. Turn it on and try again.',
    _Problem.denied => 'Packet Mail needs Bluetooth permission. Allow it in Settings and try again.',
    _Problem.failed => 'Could not scan for devices. Try again.',
    _Problem.noneFound => 'No devices found. Check the device is on and nearby.',
  };

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Choose a device')),
      body: Column(
        children: [
          if (_scanning) const LinearProgressIndicator(minHeight: 2),
          Expanded(child: _body(text)),
        ],
      ),
    );
  }

  Widget _body(TextTheme text) {
    final problem = _problem;
    if (problem != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_message(problem), textAlign: TextAlign.center, style: text.bodyMedium),
              const SizedBox(height: 12),
              if (problem == _Problem.denied) ...[
                FilledButton(
                  key: const ValueKey('ble-open-settings'),
                  onPressed: () => unawaited(ref.read(appSettingsOpenerProvider)()),
                  child: const Text('Open settings'),
                ),
                const SizedBox(height: 8),
              ],
              OutlinedButton(
                key: const ValueKey('ble-scan-again'),
                onPressed: _startScan,
                child: Text(problem == _Problem.noneFound ? 'Scan again' : 'Try again'),
              ),
            ],
          ),
        ),
      );
    }
    if (_devices.isEmpty) {
      return Center(child: Text(_scanning ? 'Scanning...' : 'No devices found.', style: text.bodyMedium));
    }
    final devices = _devices.values.toList();
    return ListView.separated(
      itemCount: devices.length + (_scanning ? 0 : 1),
      separatorBuilder: (_, _) => const Divider(indent: 24),
      itemBuilder: (context, i) {
        if (i == devices.length) {
          return Padding(
            padding: const EdgeInsets.all(16),
            child: Center(
              child: TextButton(onPressed: _startScan, child: const Text('Scan again')),
            ),
          );
        }
        final device = devices[i];
        final name = device.name?.trim() ?? '';
        return ListTile(
          key: ValueKey('ble-device-${device.deviceId}'),
          contentPadding: const EdgeInsets.symmetric(horizontal: 24),
          title: Text(name.isEmpty ? device.deviceId : name, style: text.titleMedium),
          subtitle: name.isEmpty ? null : Text(device.deviceId, style: text.bodySmall),
          onTap: () => _pick(device),
        );
      },
    );
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ax25/ax25.dart';
import 'package:modem_host/modem_host.dart';
import 'package:modem_host/tcp.dart';

import 'radio_connection.dart';
import 'transport.dart';

/// Why a radio connection failed, in terms the problems text can explain.
enum RadioProblem {
  /// The far end refused the AX.25 connection (DM).
  refused,

  /// No connection or no BBS prompt came in time.
  noAnswer,

  /// The radio link or modem closed under us.
  linkLost,

  /// Bluetooth is off or unavailable on the phone.
  bluetoothOff,

  /// Bluetooth permission was refused on the phone.
  bluetoothDenied,
}

/// One radio connection failure. Plain words are chosen by `problems.dart`.
class RadioLinkException implements Exception {
  const RadioLinkException(this.problem, [this.detail]);

  final RadioProblem problem;
  final String? detail;

  @override
  String toString() => 'RadioLinkException(${problem.name})${detail == null ? '' : ': $detail'}';
}

/// The end of a BBS prompt line over AX.25: text ending in `>` followed by CR.
/// Matches LinBPQ's `de CALL>` and a new user's `>`, and XRouter's `[n] ... >`.
final Pattern defaultAx25BbsPrompt = RegExp(r'(?:^|[\r\n])[^\r\n]*>\r');

/// Link timing for a 1200 baud packet link: one frame in flight, ten second
/// retry, five tries and a short delayed acknowledgement.
const radioLinkOptions = Ax25LinkOptions(
  n1: 256,
  k: 1,
  t1: Duration(seconds: 10),
  n2: 5,
  t2: Duration(milliseconds: 500),
);

/// A [Transport] over one connected AX.25 session to a BBS.
///
/// The [PacketModem] is injected, so `mail_core` stays free of Flutter and Bluetooth
/// code. [connect] builds the station from our callsign, connects to the BBS
/// callsign through the digipeater path, sends the optional post-connect
/// command and waits for the BBS prompt before handing the byte stream to a
/// driver. A driver over radio logs in by callsign only, with no password.
class Ax25Transport implements Transport {
  Ax25Transport._(this._session, this._station, this._clock);

  final Ax25Session _session;
  final Ax25Station _station;
  final Clock _clock;
  final _incoming = StreamController<List<int>>();

  Completer<void>? _ready;
  final StringBuffer _beforePrompt = StringBuffer();
  ClockTimer? _promptTimer;
  StreamSubscription<Uint8List>? _subscription;
  bool _closed = false;
  bool _closingByUs = false;

  /// Connects to [remote] over [modem] from [local], through [via], sends
  /// [connectCommand] if given and waits for [prompt] before returning.
  ///
  /// Throws [RadioLinkException] for a refused connection, no answer, a lost
  /// link or a rejected command.
  static Future<Ax25Transport> connect({
    required PacketModem modem,
    required Callsign local,
    required Callsign remote,
    List<Callsign> via = const [],
    String? connectCommand,
    Pattern? prompt,
    Duration timeout = const Duration(seconds: 30),
    Ax25LinkOptions options = radioLinkOptions,
    Clock? clock,
  }) async {
    validateConnectCommand(connectCommand);
    if (via.length > maxRadioDigipeaters) {
      throw ArgumentError.value('$via', 'via', 'must have at most $maxRadioDigipeaters digipeaters');
    }
    final p = prompt ?? defaultAx25BbsPrompt;
    final c = clock ?? SystemClock();
    final station = Ax25Station(modem, callsign: local, clock: c, options: options);
    Future<void> cleanup() async {
      await station.close().catchError((_) {});
      await modem.close().catchError((_) {});
    }

    Ax25Session session;
    try {
      session = await station.connect(remote, via: via);
    } on Ax25ConnectRefused catch (e) {
      await cleanup();
      throw RadioLinkException(RadioProblem.refused, e.message);
    } on Ax25ConnectTimedOut catch (e) {
      await cleanup();
      throw RadioLinkException(RadioProblem.noAnswer, e.message);
    } on Ax25ConnectClosed catch (e) {
      await cleanup();
      throw RadioLinkException(RadioProblem.linkLost, e.message);
    } catch (_) {
      await cleanup();
      rethrow;
    }
    final transport = Ax25Transport._(session, station, c);
    try {
      await transport._start(connectCommand, p, timeout);
      return transport;
    } catch (_) {
      await transport.close().catchError((_) {});
      rethrow;
    }
  }

  Future<void> _start(String? connectCommand, Pattern prompt, Duration timeout) async {
    final ready = _ready = Completer<void>();
    _subscription = _session.data.listen(
      (chunk) {
        final bytes = List<int>.of(chunk);
        if (!_incoming.isClosed) _incoming.add(bytes);
        if (ready.isCompleted) return;
        _beforePrompt.write(latin1.decode(bytes));
        if (prompt.allMatches(_beforePrompt.toString()).isNotEmpty) {
          _promptTimer?.cancel();
          ready.complete();
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!ready.isCompleted) ready.completeError(RadioLinkException(RadioProblem.linkLost, '$error'));
        _failRest(error);
      },
      onDone: () {
        final reason = _session.closeReason;
        if (!ready.isCompleted) {
          ready.completeError(
            RadioLinkException(
              RadioProblem.linkLost,
              reason == null
                  ? 'The radio link closed before the BBS answered.'
                  : 'The AX.25 link closed: ${reason.name}.',
            ),
          );
          return;
        }
        if (!_closingByUs &&
            reason != Ax25CloseReason.localDisconnect &&
            reason != Ax25CloseReason.remoteDisconnect &&
            !_incoming.isClosed) {
          _incoming.addError(
            RadioLinkException(
              RadioProblem.linkLost,
              reason == null ? 'The radio link closed.' : 'The AX.25 link closed: ${reason.name}.',
            ),
          );
        }
        _finishIncoming();
      },
    );
    if (connectCommand != null && connectCommand.isNotEmpty) {
      try {
        await _session.write(latin1.encode('$connectCommand\r'));
      } catch (e) {
        _promptTimer?.cancel();
        throw RadioLinkException(RadioProblem.linkLost, '$e');
      }
    }
    _promptTimer = _clock.schedule(timeout, () {
      if (!ready.isCompleted) {
        ready.completeError(
          RadioLinkException(
            RadioProblem.noAnswer,
            connectCommand == null || connectCommand.isEmpty
                ? 'No BBS prompt after connecting.'
                : 'No BBS prompt after sending $connectCommand.',
          ),
        );
      }
    });
    try {
      await ready.future;
    } finally {
      _promptTimer?.cancel();
      _promptTimer = null;
    }
  }

  void _failRest(Object error) {
    if (_incoming.isClosed) return;
    _incoming.addError(error);
    _finishIncoming();
  }

  void _finishIncoming() {
    if (!_incoming.isClosed) unawaited(_incoming.close());
  }

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  @override
  Future<void> write(List<int> bytes, {bool secret = false}) async {
    if (_closed || _session.isClosed) throw const RadioLinkException(RadioProblem.linkLost);
    try {
      await _session.write(bytes);
    } on StateError catch (e) {
      throw RadioLinkException(RadioProblem.linkLost, e.message);
    }
  }

  /// Disconnects the AX.25 link and closes the station and modem.
  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _closingByUs = true;
    _promptTimer?.cancel();
    _promptTimer = null;
    final ready = _ready;
    if (ready != null && !ready.isCompleted) {
      ready.future.ignore();
      ready.completeError(const RadioLinkException(RadioProblem.linkLost));
    }
    try {
      if (!_session.isClosed) {
        final done = Completer<void>();
        final timer = _clock.schedule(const Duration(seconds: 5), () {
          if (!done.isCompleted) done.complete();
        });
        unawaited(
          _session.disconnect().then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
            timer.cancel();
            if (!done.isCompleted) done.complete();
          }),
        );
        await done.future;
      }
    } finally {
      await _subscription?.cancel().catchError((_) {});
      await _station.close().catchError((_) {});
      _finishIncoming();
    }
  }
}

/// Connects a KISS-over-TCP TNC and opens an [Ax25Transport] to the BBS.
///
/// [localCallsign] is the identity callsign; [bbsCallsign] is the BBS call
/// and SSID. [digipeaters] is zero to eight callsigns in path order;
/// [connectCommand] is the optional word sent after connecting (for example
/// `BBS` for a BBS behind a node prompt).
Future<Ax25Transport> connectKissTcp({
  required String host,
  required int port,
  required String localCallsign,
  required String bbsCallsign,
  List<String> digipeaters = const [],
  String? connectCommand,
  Pattern? prompt,
  Duration connectTimeout = const Duration(seconds: 5),
  Duration timeout = const Duration(seconds: 30),
  Ax25LinkOptions options = radioLinkOptions,
  Clock? clock,
}) async {
  validateConnectCommand(connectCommand);
  final local = parseRadioCallsign(localCallsign);
  final remote = parseRadioCallsign(bbsCallsign);
  final via = [for (final d in digipeaters) parseRadioCallsign(d)];
  if (via.length > maxRadioDigipeaters) {
    throw ArgumentError.value('$digipeaters', 'digipeaters', 'must have at most $maxRadioDigipeaters digipeaters');
  }
  final c = clock ?? SystemClock();
  final link = await TcpByteLink.connect(host, port, timeout: connectTimeout, clock: c);
  final modem = KissModem(link: link, clock: c, configuration: const KissConfiguration(datagramRoom: 4096));
  try {
    return await connectAx25(
      modem: modem,
      local: local,
      remote: remote,
      via: via,
      connectCommand: connectCommand,
      prompt: prompt,
      timeout: timeout,
      options: options,
      clock: c,
    );
  } catch (_) {
    await modem.close().catchError((_) {});
    rethrow;
  }
}

/// Opens an [Ax25Transport] over an already constructed [modem]. Used for
/// KISS-over-BLE links created by the app, keeping Flutter out of mail_core.
Future<Ax25Transport> connectAx25({
  required PacketModem modem,
  required Callsign local,
  required Callsign remote,
  List<Callsign> via = const [],
  String? connectCommand,
  Pattern? prompt,
  Duration timeout = const Duration(seconds: 30),
  Ax25LinkOptions options = radioLinkOptions,
  Clock? clock,
}) => Ax25Transport.connect(
  modem: modem,
  local: local,
  remote: remote,
  via: via,
  connectCommand: connectCommand,
  prompt: prompt,
  timeout: timeout,
  options: options,
  clock: clock,
);

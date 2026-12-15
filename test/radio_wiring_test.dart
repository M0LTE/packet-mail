import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ax25/ax25.dart';
import 'package:ax25_ble/ax25_ble.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mail_core/mail_core.dart';
import 'package:modem_host/modem_host.dart';
import 'package:modem_host/tcp.dart';
import 'package:packetmail/connections.dart';
import 'package:packetmail/passwords.dart';
import 'package:packetmail/radio.dart';
import 'package:packetmail/sync.dart';
import 'package:packetmail/validation.dart';
import 'package:universal_ble/universal_ble.dart';

import 'ble_fakes.dart';

Future<void> settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<T> drive<T>(FakeClock clock, Future<T> future, {Duration max = const Duration(seconds: 40)}) async {
  var done = false;
  late T value;
  Object? error;
  StackTrace? stack;
  unawaited(
    future.then(
      (v) {
        value = v;
        done = true;
      },
      onError: (Object e, StackTrace s) {
        error = e;
        stack = s;
        done = true;
      },
    ),
  );
  var elapsed = Duration.zero;
  while (!done && elapsed < max) {
    clock.advance(const Duration(milliseconds: 20));
    elapsed += const Duration(milliseconds: 20);
    await settle();
  }
  if (!done) fail('still waiting after $max of fake time');
  if (error != null) Error.throwWithStackTrace(error!, stack!);
  return value;
}

Future<void> pumpFor(FakeClock clock, Duration duration) async {
  var elapsed = Duration.zero;
  while (elapsed < duration) {
    clock.advance(const Duration(milliseconds: 20));
    elapsed += const Duration(milliseconds: 20);
    await settle();
  }
}

class PipeByteLink implements ByteLink {
  PipeByteLink._();

  static (PipeByteLink, PipeByteLink) pair() {
    final a = PipeByteLink._();
    final b = PipeByteLink._();
    a._peer = b;
    b._peer = a;
    return (a, b);
  }

  PipeByteLink? _peer;
  final _input = StreamController<Uint8List>();
  final _closed = Completer<void>();
  final writes = <List<int>>[];
  var _isClosed = false;

  bool get isClosed => _isClosed;

  @override
  Stream<Uint8List> get input => _input.stream;

  @override
  Future<void> write(List<int> data) async {
    if (_isClosed) throw StateError('The link is closed.');
    writes.add(List.of(data));
    final other = _peer;
    if (other != null && !other._isClosed && !other._input.isClosed) {
      other._input.add(Uint8List.fromList(data));
    }
  }

  @override
  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;
    if (!_closed.isCompleted) _closed.complete();
    if (!_input.isClosed) await _input.close();
  }

  @override
  Future<void> get closed => _closed.future;
}

class EmptyTransport implements Transport {
  @override
  Stream<List<int>> get incoming => const Stream.empty();

  @override
  Future<void> write(List<int> bytes, {bool secret = false}) async {}

  @override
  Future<void> close() async {}
}

void main() {
  test('openByteLink connects each link kind through the right route', () async {
    final ble = TestBleCentral(
      devices: const [
        BleScannedDevice(deviceId: 'kiss-scan', name: 'TNC', serviceUuids: [kissBleServiceUuid]),
      ],
      peripherals: [
        TestBlePeripheral(deviceId: 'td-1'),
        TestBlePeripheral(deviceId: 'kiss-1'),
        TestBlePeripheral(deviceId: 'kiss-scan'),
      ],
    );
    await expectLater(
      openByteLink(
        const RadioLinkSpec(kind: LinkKind.tdbl1, bleDeviceId: 'td-1'),
        ble: ble,
      ),
      throwsA(isA<BleLinkException>()),
    );
    expect(ble.connectDeviceIds, ['td-1']);
    expect(ble.startScanCalls, 0);

    await expectLater(
      openByteLink(
        const RadioLinkSpec(kind: LinkKind.bleKiss, bleDeviceId: 'kiss-1'),
        ble: ble,
      ),
      throwsA(isA<BleLinkException>()),
    );
    expect(ble.connectDeviceIds, ['td-1', 'kiss-1']);
    expect(ble.startScanCalls, 0);

    await expectLater(
      openByteLink(const RadioLinkSpec(kind: LinkKind.bleKiss), ble: ble),
      throwsA(isA<BleLinkException>()),
    );
    expect(ble.scanServiceFilters, [
      [kissBleServiceUuid],
    ]);
    expect(ble.connectDeviceIds, ['td-1', 'kiss-1', 'kiss-scan']);

    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = server.first;
    final tcp = await openByteLink(
      RadioLinkSpec(kind: LinkKind.kissTcp, kissHost: '127.0.0.1', kissPort: server.port),
      ble: TestBleCentral(),
    );
    final socket = await accepted;
    expect(tcp, isA<TcpByteLink>());
    final got = <int>[];
    final sub = socket.listen(got.addAll);
    await tcp.write([1, 2, 3]);
    for (var i = 0; i < 100 && got.length < 3; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(got, [1, 2, 3]);
    await tcp.close();
    await socket.close();
    await sub.cancel();
    await server.close();
  });

  test('openRadioTransport wires a fake ByteLink through KissModem to Ax25Transport', () async {
    final clock = FakeClock();
    final (clientLink, peerLink) = PipeByteLink.pair();
    final serverModem = KissModem(
      link: peerLink,
      clock: clock,
      configuration: const KissConfiguration(datagramRoom: 4096),
    );
    final server = Ax25Station(
      serverModem,
      callsign: parseRadioCallsign('Q0TST-1'),
      clock: clock,
      options: radioLinkOptions,
    );
    addTearDown(() async {
      await server.close();
      await clientLink.close();
      await peerLink.close();
    });

    final sessions = <Ax25Session>[];
    final serverGot = <int>[];
    var promptSent = false;
    final sub = server.listen().listen((session) {
      sessions.add(session);
      session.data.listen((chunk) {
        serverGot.addAll(chunk);
        if (!promptSent && String.fromCharCodes(serverGot) == 'BBS\r') {
          promptSent = true;
          unawaited(session.write('de Q0TST>\r'.codeUnits));
        }
      });
    });

    RadioLinkSpec? seen;
    final connecting = openRadioTransport(
      spec: const RadioLinkSpec(kind: LinkKind.tdbl1, bleDeviceId: 'td-1'),
      localCallsign: 'Q0USR',
      bbsCallsign: 'Q0TST-1',
      digipeaters: 'DIGI1 DIGI2-2',
      connectCommand: 'BBS',
      ble: TestBleCentral(),
      openLink: (spec) async {
        seen = spec;
        return clientLink;
      },
      timeout: const Duration(seconds: 5),
      clock: clock,
    );
    final transport = await drive(clock, connecting);
    expect(seen?.kind, LinkKind.tdbl1);
    expect(seen?.bleDeviceId, 'td-1');
    expect(sessions, hasLength(1));
    expect(sessions.single.local, parseRadioCallsign('Q0TST-1'));
    expect(sessions.single.remote, parseRadioCallsign('Q0USR'));
    expect(String.fromCharCodes(serverGot), 'BBS\r');

    final decoded = <Ax25Frame>[];
    final decoder = KissDecoder();
    for (final chunk in clientLink.writes) {
      for (final frame in decoder.push(chunk)) {
        if (frame.command == KissCommand.data) decoded.add(decodeFrame(frame.payload));
      }
    }
    final sabm = decoded.whereType<UnnumberedFrame>().firstWhere((f) => f.type == Ax25FrameType.sabm);
    expect(sabm.digipeaters.map((d) => d.callsign).toList(), [
      parseRadioCallsign('DIGI1'),
      parseRadioCallsign('DIGI2-2'),
    ]);

    final clientGot = <int>[];
    transport.incoming.listen(clientGot.addAll);
    await settle();
    expect(String.fromCharCodes(clientGot), 'de Q0TST>\r');

    await drive(clock, transport.write('LM\r'.codeUnits));
    await pumpFor(clock, const Duration(milliseconds: 200));
    expect(String.fromCharCodes(serverGot), 'BBS\rLM\r');

    unawaited(sessions.single.write('Hello\r'.codeUnits));
    await pumpFor(clock, const Duration(milliseconds: 200));
    expect(String.fromCharCodes(clientGot), 'de Q0TST>\rHello\r');

    await drive(clock, transport.close());
    expect(clientLink.isClosed, isTrue);
    await sub.cancel();
  });

  test('connectDriver opens the radio link, logs in and records the via link', () async {
    final clock = FakeClock();
    final store = MailStore(NativeDatabase.memory());
    addTearDown(store.close);
    await store
        .into(store.identities)
        .insert(IdentitiesCompanion.insert(callsign: 'Q0USR', name: 'Tom', homeBbs: 'Q0TST.#42.GBR.EURO'));
    final id = await store
        .into(store.connections)
        .insert(
          ConnectionsCompanion.insert(
            name: 'Radio BBS',
            bbsType: 'bpq',
            portKind: 'fbb',
            loginName: 'Q0USR',
            linkKind: const Value('tdbl1'),
            bleDeviceId: const Value('td-1'),
            bbsCallsign: const Value('Q0TST-1'),
            connectCommand: const Value('BBS'),
          ),
        );
    final connection = await (store.select(store.connections)..where((c) => c.id.equals(id))).getSingle();

    final (clientLink, peerLink) = PipeByteLink.pair();
    final serverModem = KissModem(
      link: peerLink,
      clock: clock,
      configuration: const KissConfiguration(datagramRoom: 4096),
    );
    final server = Ax25Station(
      serverModem,
      callsign: parseRadioCallsign('Q0TST-1'),
      clock: clock,
      options: radioLinkOptions,
    );
    addTearDown(() async {
      await server.close();
      await clientLink.close();
      await peerLink.close();
    });
    final serverGot = <int>[];
    var signedOff = false;
    final sub = server.listen().listen((session) {
      session.data.listen((chunk) {
        serverGot.addAll(chunk);
        final text = String.fromCharCodes(serverGot);
        if (text == 'BBS\r') {
          unawaited(session.write('de Q0TST>\r'.codeUnits));
        } else if (!signedOff && text.endsWith('B\r')) {
          signedOff = true;
          unawaited(session.write('Disconnected\r'.codeUnits));
        }
      });
    });

    final driverFuture = connectDriver(
      store,
      MemoryPasswordStore(),
      connection,
      ble: TestBleCentral(),
      openRadioLink: (spec) async => clientLink,
      radioClock: clock,
    );
    final driver = await drive(clock, driverFuture);
    expect(driver, isA<BpqDriver>().having((d) => d.overRadio, 'overRadio', isTrue));
    expect(String.fromCharCodes(serverGot), 'BBS\r');
    final stored = await (store.select(store.connections)..where((c) => c.id.equals(id))).getSingle();
    expect(stored.lastVia, 'TD-BL-1');
    expect(stored.bbsCall, 'Q0TST');
    await drive(clock, driver.disconnect());
    await sub.cancel();
  });

  test('a radio login failure during sync closes the fake link', () async {
    final clock = FakeClock();
    final store = MailStore(NativeDatabase.memory());
    addTearDown(store.close);
    await store
        .into(store.identities)
        .insert(IdentitiesCompanion.insert(callsign: 'Q0USR', name: 'Tom', homeBbs: 'Q0TST.#42.GBR.EURO'));
    final id = await store
        .into(store.connections)
        .insert(
          ConnectionsCompanion.insert(
            name: 'Radio BBS',
            bbsType: 'bpq',
            portKind: 'fbb',
            loginName: 'Q0USR',
            linkKind: const Value('tdbl1'),
            bleDeviceId: const Value('td-1'),
            bbsCallsign: const Value('Q0TST-1'),
            connectCommand: const Value('BBS'),
          ),
        );
    final connection = await (store.select(store.connections)..where((c) => c.id.equals(id))).getSingle();
    final (clientLink, peerLink) = PipeByteLink.pair();
    final serverModem = KissModem(
      link: peerLink,
      clock: clock,
      configuration: const KissConfiguration(datagramRoom: 4096),
    );
    final server = Ax25Station(
      serverModem,
      callsign: parseRadioCallsign('Q0TST-1'),
      clock: clock,
      options: radioLinkOptions,
    );
    addTearDown(() async {
      await server.close();
      await clientLink.close();
      await peerLink.close();
    });
    final serverGot = <int>[];
    final sub = server.listen().listen((session) {
      session.data.listen((chunk) {
        serverGot.addAll(chunk);
        if (String.fromCharCodes(serverGot) == 'BBS\r') {
          unawaited(session.write('user:\rde Q0TST>\r'.codeUnits));
        }
      });
    });

    final future = connectDriver(
      store,
      MemoryPasswordStore(),
      connection,
      ble: TestBleCentral(),
      openRadioLink: (spec) async => clientLink,
      radioClock: clock,
    );
    await expectLater(
      drive(clock, future),
      throwsA(isA<BbsError>().having((e) => e.kind, 'kind', BbsErrorKind.loginFailed)),
    );
    expect(clientLink.isClosed, isTrue);
    await sub.cancel();
  });

  test('radioSetupProblem maps only Bluetooth and link errors to radio problems', () {
    final off = radioSetupProblem(
      UniversalBleException(code: UniversalBleErrorCode.bluetoothNotEnabled, message: 'off'),
    );
    expect(off, isA<RadioLinkException>().having((e) => e.problem, 'problem', RadioProblem.bluetoothOff));
    final denied = radioSetupProblem(
      UniversalBleException(code: UniversalBleErrorCode.bluetoothUnauthorized, message: 'denied'),
    );
    expect(denied, isA<RadioLinkException>().having((e) => e.problem, 'problem', RadioProblem.bluetoothDenied));
    final missing = radioSetupProblem(const BleLinkException('missing service'));
    expect(missing, isA<RadioLinkException>().having((e) => e.problem, 'problem', RadioProblem.noAnswer));
    expect(radioSetupProblem(const SocketException('Connection refused')), isNull);
    expect(radioSetupProblem(TimeoutException('Timed out')), isNull);
    expect(radioSetupProblem(TimeoutException('Timed out'), kind: LinkKind.tdbl1),
        isA<RadioLinkException>().having((e) => e.problem, 'problem', RadioProblem.noAnswer));
    expect(radioSetupProblem(TimeoutException('Timed out'), kind: LinkKind.bleKiss),
        isA<RadioLinkException>().having((e) => e.problem, 'problem', RadioProblem.noAnswer));
    expect(radioSetupProblem(TimeoutException('Timed out'), kind: LinkKind.kissTcp), isNull);
  });

  test('a Bluetooth link timeout gives radio advice while a KISS TCP timeout keeps host and port advice', () async {
    Future<Object> open(RadioLinkSpec spec) async => await openRadioTransport(
          spec: spec,
          localCallsign: 'Q0USR',
          bbsCallsign: 'Q0TST-1',
          ble: TestBleCentral(),
          openLink: (_) async => throw TimeoutException('setup timed out'),
        );

    Object? tdError;
    try {
      await open(const RadioLinkSpec(kind: LinkKind.tdbl1, bleDeviceId: 'td-1'));
    } on Object catch (e) {
      tdError = e;
    }
    expect(tdError, isA<RadioLinkException>().having((e) => e.problem, 'problem', RadioProblem.noAnswer));
    expect(
      describeConnectionProblem(tdError!, host: 'Radio BBS', port: 0),
      'No answer. Check the callsign, digipeater path and that the radio is on.',
    );

    Object? kissError;
    try {
      await open(const RadioLinkSpec(kind: LinkKind.kissTcp, kissHost: '192.168.1.20', kissPort: 8001));
    } on Object catch (e) {
      kissError = e;
    }
    expect(kissError, isA<TimeoutException>());
    expect(
      describeConnectionProblem(kissError!, host: '192.168.1.20', port: 8001),
      'No reply from 192.168.1.20. Check the address and network.',
    );
  });

  test('testConnection reports a refused KISS TCP port with host and port advice', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close();
    final result = await testConnection(
      ConnectionDraft(
        name: 'Radio BBS',
        addresses: const [],
        portKind: PortKind.fbb,
        loginName: 'Q0USR',
        linkKind: LinkKind.kissTcp,
        kissHost: '127.0.0.1',
        kissPort: port,
        bbsCallsign: 'Q0TST',
      ),
      password: '',
      name: 'Tom',
      ble: TestBleCentral(),
    );
    expect(result, 'Nothing answered on port $port at 127.0.0.1. Check the port and that the BBS is running.');
  });

  test('newRadioDriver builds radio drivers that ignore passwords', () async {
    final bpq = newRadioDriver('bpq', EmptyTransport(), timeout: const Duration(seconds: 5));
    expect(bpq, isA<BpqDriver>().having((d) => d.overRadio, 'overRadio', isTrue));
    final xr = newRadioDriver('xrouter', EmptyTransport(), timeout: const Duration(seconds: 5));
    expect(xr, isA<XRouterDriver>().having((d) => d.overRadio, 'overRadio', isTrue));
  });

  test('radio field checks are one plain line each', () {
    expect(checkRadioCallsign(''), 'Enter the BBS callsign.');
    expect(checkRadioCallsign('gb7rdg-1'), isNull);
    expect(checkRadioCallsign('NOT A CALL'), 'That does not look like a callsign, such as GB7RDG-1.');
    expect(checkDigipeaterPath('DIGI1 digi2-2'), isNull);
    expect(checkDigipeaterPath('D1 D2 D3 D4 D5 D6 D7 D8 D9'), 'A path can have at most 8 digipeaters.');
    expect(checkConnectCommand('BBS'), isNull);
    expect(checkConnectCommand('BBS S'), 'Use one word of up to 12 letters or digits, such as BBS.');
  });
}

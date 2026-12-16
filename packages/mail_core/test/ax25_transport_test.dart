import 'dart:async';

import 'package:ax25/ax25.dart';
import 'package:mail_core/mail_core.dart';
import 'package:modem_host/modem_host.dart';
import 'package:test/test.dart';

final local = Callsign('Q0USR');
final bbs = Callsign('Q0TST', 1);

Future<void> settle() => pumpEventQueue();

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

class _RecordingModem implements PacketModem {
  _RecordingModem(this._inner);
  final PacketModem _inner;
  final frames = <Ax25Frame>[];
  int closeCalls = 0;
  bool get isClosed => (_inner as FakeModem).isClosed;

  @override
  ModemCapabilities get capabilities => _inner.capabilities;

  @override
  Duration get now => _inner.now;

  @override
  Stream<ModemEvent> get events => _inner.events;

  @override
  IdentityResult setIdentity(String callsign) => _inner.setIdentity(callsign);

  @override
  SendAnswer send(
    List<int> datagram, {
    required LinkAddress to,
    required LinkAddress from,
    required int protocol,
    required int tag,
    bool reportWanted = false,
    SendPriority priority = SendPriority.ordinary,
  }) {
    try {
      frames.add(decodeFrame(datagram));
    } on Object {
      frames.add(decodeFrame(datagram, extended: true));
    }
    return _inner.send(
      datagram,
      to: to,
      from: from,
      protocol: protocol,
      tag: tag,
      reportWanted: reportWanted,
      priority: priority,
    );
  }

  @override
  int cancelTag(int tag) => _inner.cancelTag(tag);

  @override
  int cancelAddress(LinkAddress address) => _inner.cancelAddress(address);

  @override
  List<LinkStateEvent> snapshot() => _inner.snapshot();

  @override
  Future<void> close() {
    closeCalls++;
    return _inner.close();
  }
}

/// Wraps a fake modem and lets a test end its event stream without closing it.
class _EndingModem implements PacketModem {
  _EndingModem(this._inner) {
    _sub = _inner.events.listen(_events.add, onDone: _events.close);
  }

  final FakeModem _inner;
  final _events = StreamController<ModemEvent>.broadcast();
  late final StreamSubscription<ModemEvent> _sub;
  int closeCalls = 0;
  bool get isClosed => _inner.isClosed;

  void endEvents() {
    unawaited(_sub.cancel());
    if (!_events.isClosed) unawaited(_events.close());
  }

  @override
  ModemCapabilities get capabilities => _inner.capabilities;

  @override
  Duration get now => _inner.now;

  @override
  Stream<ModemEvent> get events => _events.stream;

  @override
  IdentityResult setIdentity(String callsign) => _inner.setIdentity(callsign);

  @override
  SendAnswer send(
    List<int> datagram, {
    required LinkAddress to,
    required LinkAddress from,
    required int protocol,
    required int tag,
    bool reportWanted = false,
    SendPriority priority = SendPriority.ordinary,
  }) => _inner.send(
    datagram,
    to: to,
    from: from,
    protocol: protocol,
    tag: tag,
    reportWanted: reportWanted,
    priority: priority,
  );

  @override
  int cancelTag(int tag) => _inner.cancelTag(tag);

  @override
  int cancelAddress(LinkAddress address) => _inner.cancelAddress(address);

  @override
  List<LinkStateEvent> snapshot() => _inner.snapshot();

  @override
  Future<void> close() {
    closeCalls++;
    return _inner.close();
  }
}

class _Rig {
  _Rig(this.clock, this.clientModem, this.serverModem, this.server, this.sessions);

  final FakeClock clock;
  final _RecordingModem clientModem;
  final FakeModem serverModem;
  final Ax25Station server;
  final List<Ax25Session> sessions;

  Future<void> dispose() async {
    await server.close();
  }
}

Future<_Rig> _rig({
  Ax25LinkOptions options = radioLinkOptions,
  Callsign? remote,
  Future<void> Function(Ax25Session session)? onSession,
}) async {
  remote ??= bbs;
  final clock = FakeClock();
  final client = FakeModem(
    clock: clock,
    airtime: const Duration(milliseconds: 20),
    capabilities: ModemCapabilities.plainModem,
  );
  final serverModem = FakeModem(
    clock: clock,
    airtime: const Duration(milliseconds: 20),
    capabilities: ModemCapabilities.plainModem,
  );
  client.pairWith(serverModem);
  final server = Ax25Station(serverModem, callsign: remote, clock: clock, options: options);
  final sessions = <Ax25Session>[];
  server.listen().listen((session) {
    sessions.add(session);
    if (onSession != null) unawaited(onSession(session));
  });
  return _Rig(clock, _RecordingModem(client), serverModem, server, sessions);
}

void main() {
  test('connects through the digipeater path, carries bytes both ways and disconnects cleanly', () async {
    final rig = await _rig(onSession: (s) => s.write('de Q0TST>\r'.codeUnits));
    addTearDown(rig.dispose);
    final via = [Callsign('DIGI1'), Callsign('DIGI2', 2)];
    final connecting = Ax25Transport.connect(
      modem: rig.clientModem,
      local: local,
      remote: bbs,
      via: via,
      timeout: const Duration(seconds: 5),
      clock: rig.clock,
    );
    final transport = await drive(rig.clock, connecting);
    expect(rig.sessions, hasLength(1));
    final serverSession = rig.sessions.single;
    final sabm = rig.clientModem.frames.whereType<UnnumberedFrame>().firstWhere((f) => f.type == Ax25FrameType.sabm);
    expect(sabm.digipeaters.map((d) => d.callsign), via);

    final clientGot = <int>[];
    final serverGot = <int>[];
    transport.incoming.listen(clientGot.addAll);
    serverSession.data.listen(serverGot.addAll);
    await settle();

    // The BBS sent its prompt before the driver was handed the stream.
    expect(String.fromCharCodes(clientGot), 'de Q0TST>\r');

    await serverSession.write('Hello\r'.codeUnits);
    await pumpFor(rig.clock, const Duration(seconds: 2));
    expect(String.fromCharCodes(clientGot), 'de Q0TST>\rHello\r');

    final writing = transport.write('LM\r'.codeUnits);
    await drive(rig.clock, writing.then<Object?>((_) => null));
    await pumpFor(rig.clock, const Duration(seconds: 2));
    expect(String.fromCharCodes(serverGot), 'LM\r');

    await drive(rig.clock, transport.close().then<Object?>((_) => null));
    expect(rig.clientModem.isClosed, isTrue);
    await pumpFor(rig.clock, const Duration(seconds: 2));
    expect(serverSession.isClosed, isTrue);
  });

  test('sends the optional command after connecting and waits for the BBS prompt before returning', () async {
    final rig = await _rig();
    addTearDown(rig.dispose);
    final connecting = Ax25Transport.connect(
      modem: rig.clientModem,
      local: local,
      remote: bbs,
      connectCommand: 'BBS',
      timeout: const Duration(seconds: 5),
      clock: rig.clock,
    );
    Object? result;
    var completed = false;
    unawaited(
      connecting.then(
        (t) {
          result = t;
          completed = true;
        },
        onError: (Object e) {
          result = e;
          completed = true;
        },
      ),
    );
    // Let the AX.25 connection finish and the command reach the server.
    for (var i = 0; i < 10 && rig.sessions.isEmpty; i++) {
      rig.clock.advance(const Duration(milliseconds: 20));
      await settle();
    }
    expect(rig.sessions, hasLength(1));
    final serverSession = rig.sessions.single;
    final serverGot = <int>[];
    serverSession.data.listen(serverGot.addAll);
    for (var i = 0; i < 10 && String.fromCharCodes(serverGot) != 'BBS\r'; i++) {
      rig.clock.advance(const Duration(milliseconds: 20));
      await settle();
    }
    expect(String.fromCharCodes(serverGot), 'BBS\r');
    // No prompt yet: the transport must still be waiting.
    rig.clock.advance(const Duration(seconds: 2));
    await settle();
    expect(completed, isFalse);

    await serverSession.write('TEST:Q0TST} Connected to BBS\r[BPQ-6.0.26.1-IH]\rde Q0TST>\r'.codeUnits);
    final transport = await drive(rig.clock, connecting);
    expect(completed, isTrue);
    expect(result, same(transport));
    final clientGot = <int>[];
    transport.incoming.listen(clientGot.addAll);
    await settle();
    expect(String.fromCharCodes(clientGot), 'TEST:Q0TST} Connected to BBS\r[BPQ-6.0.26.1-IH]\rde Q0TST>\r');
    await drive(rig.clock, transport.close().then<Object?>((_) => null));
  });

  test('no BBS prompt in time is a no-answer failure and closes the modem', () async {
    final rig = await _rig();
    addTearDown(rig.dispose);
    final future = Ax25Transport.connect(
      modem: rig.clientModem,
      local: local,
      remote: bbs,
      connectCommand: 'BBS',
      timeout: const Duration(seconds: 2),
      clock: rig.clock,
    );
    // Let AX.25 connect, then leave the server silent.
    Object? error;
    unawaited(future.then((_) {}, onError: (Object e) => error = e));
    for (var i = 0; i < 30 && error == null; i++) {
      rig.clock.advance(const Duration(milliseconds: 100));
      await settle();
    }
    expect(error, isA<RadioLinkException>().having((e) => e.problem, 'problem', RadioProblem.noAnswer));
    expect(rig.clientModem.isClosed, isTrue);
    expect(rig.clientModem.closeCalls, greaterThan(0));
  });

  test('a refused AX.25 connection is a refused failure and closes the station and modem', () async {
    final clock = FakeClock();
    final client = _RecordingModem(
      FakeModem(clock: clock, airtime: const Duration(milliseconds: 20), capabilities: ModemCapabilities.plainModem),
    );
    final serverModem = FakeModem(
      clock: clock,
      airtime: const Duration(milliseconds: 20),
      capabilities: ModemCapabilities.plainModem,
    );
    (client._inner as FakeModem).pairWith(serverModem);
    // Server station does not listen: the peer answers SABM with DM.
    final server = Ax25Station(serverModem, callsign: bbs, clock: clock, options: radioLinkOptions);
    addTearDown(server.close);
    final future = Ax25Transport.connect(
      modem: client,
      local: local,
      remote: bbs,
      timeout: const Duration(seconds: 5),
      options: const Ax25LinkOptions(t1: Duration(seconds: 1), n2: 1),
      clock: clock,
    );
    await expectLater(
      drive(clock, future),
      throwsA(isA<RadioLinkException>().having((e) => e.problem, 'problem', RadioProblem.refused)),
    );
    expect(client.isClosed, isTrue);
    expect(client.closeCalls, greaterThan(0));
  });

  test('a closed connect is link lost and closes the station and modem', () async {
    final clock = FakeClock();
    final client = _EndingModem(
      FakeModem(clock: clock, airtime: const Duration(milliseconds: 20), capabilities: ModemCapabilities.plainModem),
    );
    final serverModem = FakeModem(
      clock: clock,
      airtime: const Duration(milliseconds: 20),
      capabilities: ModemCapabilities.plainModem,
    );
    client._inner.pairWith(serverModem);
    final server = Ax25Station(serverModem, callsign: bbs, clock: clock, options: radioLinkOptions);
    addTearDown(server.close);
    final connecting = Ax25Transport.connect(
      modem: client,
      local: local,
      remote: bbs,
      timeout: const Duration(seconds: 5),
      clock: clock,
    );
    Object? error;
    unawaited(connecting.then((_) {}, onError: (Object e) => error = e));
    // The modem's event stream ends before the connection completes.
    client.endEvents();
    for (var i = 0; i < 20 && error == null; i++) {
      clock.advance(const Duration(milliseconds: 20));
      await settle();
    }
    expect(error, isA<RadioLinkException>().having((e) => e.problem, 'problem', RadioProblem.linkLost));
    expect(client.isClosed, isTrue);
    expect(client.closeCalls, greaterThan(0));
  });

  test('a modem closing under an open session surfaces as link lost', () async {
    final rig = await _rig(onSession: (s) => s.write('de Q0TST>\r'.codeUnits));
    addTearDown(rig.dispose);
    final transport = await drive(
      rig.clock,
      Ax25Transport.connect(
        modem: rig.clientModem,
        local: local,
        remote: bbs,
        timeout: const Duration(seconds: 5),
        clock: rig.clock,
      ),
    );
    final line = LineSession(transport);
    await line.readUntil('de Q0TST>\r');
    // Closing the modem closes the session with linkClosed.
    await rig.clientModem.close();
    rig.clock.advance(const Duration(milliseconds: 100));
    await settle();
    await expectLater(
      line.readUntil('never', timeout: const Duration(seconds: 1)),
      throwsA(isA<RadioLinkException>().having((e) => e.problem, 'problem', RadioProblem.linkLost)),
    );
  });

  test('the kissTcp factory refuses a bad command before opening a socket', () async {
    await expectLater(
      connectKissTcp(
        host: 'not a host',
        port: 1,
        localCallsign: 'Q0USR',
        bbsCallsign: 'Q0TST-1',
        connectCommand: 'BBS S',
      ),
      throwsArgumentError,
    );
    await expectLater(
      connectKissTcp(host: '127.0.0.1', port: 1, localCallsign: 'Q0USR', bbsCallsign: 'NOT A CALL'),
      throwsFormatException,
    );
  });

  test('a connect command that is not one short alphanumeric word is refused before connecting', () async {
    final clock = FakeClock();
    final client = FakeModem(clock: clock, capabilities: ModemCapabilities.plainModem);
    await expectLater(
      Ax25Transport.connect(modem: client, local: local, remote: bbs, connectCommand: 'BBS S', clock: clock),
      throwsArgumentError,
    );
    expect(client.isClosed, isFalse);
    await client.close();
  });
}

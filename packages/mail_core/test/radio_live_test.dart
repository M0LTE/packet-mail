// Runs the radio driver scenarios against a fresh test LinBPQ over KISS TCP
// (test-bbs/run.sh). Skipped unless PACKET_MAIL_TEST_BBS=1. With
// RECORD_FIXTURES=1 it saves each session to test/fixtures/radio/ for replay.
@Tags(['bbs'])
library;

import 'dart:io';

import 'package:mail_core/mail_core.dart';
import 'package:test/test.dart';

import 'radio_scenarios.dart';

void main() {
  radioClock = () => DateTime.now().toUtc();
  final enabled = Platform.environment.containsKey('PACKET_MAIL_TEST_BBS');
  final record = Platform.environment['RECORD_FIXTURES'] == '1';
  final recordings = <String, RecordingTransport>{};

  tearDown(() async {
    // LinBPQ's KISS TCP port needs a moment to accept a new client after one closes.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    if (!record) return;
    for (final e in recordings.entries) {
      final f = File('test/fixtures/radio/${e.key}.jsonl')..createSync(recursive: true);
      f.writeAsStringSync(
        '# Recorded by radio_live_test.dart against test-bbs over KISS TCP; do not edit.\n'
        '${e.value.recording.toJsonLines()}',
      );
    }
    recordings.clear();
  });

  group('live test BBS over KISS TCP', skip: enabled ? false : 'set PACKET_MAIL_TEST_BBS to run against test-bbs', () {
    Future<Transport> connect(String scenario, {required String callsign, bool nodeCommand = false}) async {
      final ax = await connectKissTcp(
        host: '127.0.0.1',
        port: 18100,
        localCallsign: callsign,
        bbsCallsign: nodeCommand ? 'Q0TST' : 'Q0TST-1',
        connectCommand: nodeCommand ? 'BBS' : null,
        timeout: const Duration(seconds: 15),
      );
      final rec = RecordingTransport(ax);
      recordings[scenario] = rec;
      return rec;
    }

    defineRadioScenarios(connect);
  });
}

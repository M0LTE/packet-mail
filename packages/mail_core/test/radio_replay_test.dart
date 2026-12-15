import 'dart:io';

import 'package:mail_core/mail_core.dart';

import 'radio_scenarios.dart';

void main() {
  radioClock = () => DateTime.utc(2026, 12, 15, 12);
  defineRadioScenarios(
    (scenario, {required callsign, nodeCommand = false}) async =>
        ReplayTransport(Recording.parse(File('test/fixtures/radio/$scenario.jsonl').readAsStringSync())),
  );
}

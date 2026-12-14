import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:packetmail/stream_throttle.dart';

void main() {
  // testWidgets runs on a fake clock, which pump moves on.
  testWidgets('a burst passes on its first event at once and its latest when quiet', (tester) async {
    final source = StreamController<int>();
    final seen = <int>[];
    final sub = throttleLatest(source.stream, const Duration(milliseconds: 300)).listen(seen.add);

    source.add(1);
    await tester.pump();
    expect(seen, [1]);

    source
      ..add(2)
      ..add(3);
    await tester.pump(const Duration(milliseconds: 100));
    expect(seen, [1]);
    await tester.pump(const Duration(milliseconds: 200));
    expect(seen, [1, 3]);

    // Quiet for a whole spell: the next comes at once again.
    await tester.pump(const Duration(milliseconds: 300));
    source.add(4);
    await tester.pump();
    expect(seen, [1, 3, 4]);

    // One held at the end still arrives.
    source.add(5);
    unawaited(source.close());
    await tester.pump();
    expect(seen, [1, 3, 4, 5]);
    unawaited(sub.cancel());
  });

  testWidgets('errors pass straight through, and zero changes nothing', (tester) async {
    final source = StreamController<int>();
    final errors = <Object>[];
    final seen = <int>[];
    final sub = throttleLatest(source.stream, const Duration(seconds: 1)).listen(seen.add, onError: errors.add);
    source
      ..add(1)
      ..addError('lost');
    await tester.pump();
    expect(
      [seen, errors],
      [
        [1],
        ['lost'],
      ],
    );
    unawaited(sub.cancel());
    final plain = Stream<int>.value(1);
    expect(throttleLatest(plain, Duration.zero), same(plain));
  });
}

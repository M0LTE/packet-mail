import 'dart:async';

/// [source], passing on at most one event each [quiet]: the first at once,
/// then the latest when the quiet time is up. Errors pass straight through,
/// and a held event is passed on before the end. A zero [quiet] changes nothing.
Stream<T> throttleLatest<T>(Stream<T> source, Duration quiet) {
  if (quiet == Duration.zero) return source;
  late StreamController<T> out;
  StreamSubscription<T>? sub;
  Timer? timer;
  T? held;
  var holding = false;

  void wait() {
    timer = Timer(quiet, () {
      timer = null;
      if (!holding) return;
      final event = held as T;
      holding = false;
      held = null;
      out.add(event);
      wait();
    });
  }

  out = StreamController<T>(
    onListen: () {
      sub = source.listen(
        (event) {
          if (timer == null) {
            out.add(event);
            wait();
          } else {
            held = event;
            holding = true;
          }
        },
        onError: out.addError,
        onDone: () {
          timer?.cancel();
          if (holding) out.add(held as T);
          out.close();
        },
      );
    },
    onPause: () => sub?.pause(),
    onResume: () => sub?.resume(),
    onCancel: () {
      timer?.cancel();
      return sub?.cancel();
    },
  );
  return out.stream;
}

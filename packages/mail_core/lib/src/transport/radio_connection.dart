import 'package:ax25/ax25.dart';

import '../store/mail_store.dart';

/// How a connection reaches its BBS: TCP as before, or over packet radio.
enum LinkKind {
  tcp('tcp'),
  tdbl1('tdbl1'),
  bleKiss('bleKiss'),
  kissTcp('kissTcp');

  const LinkKind(this.id);
  final String id;

  /// True for the three radio links; false for TCP.
  bool get isRadio => this != tcp;

  static LinkKind byId(String id) => values.firstWhere((k) => k.id == id, orElse: () => tcp);
}

/// A radio connection can have at most this many digipeaters in its path.
const maxRadioDigipeaters = 8;

/// The longest optional command sent after connecting over AX.25.
const maxConnectCommandLength = 12;

final _connectCommand = RegExp(r'^[A-Za-z0-9]+$');

/// Checks [command], the optional word sent after connecting to a BBS behind
/// a node prompt (for example `BBS`). Null or empty means no command.
///
/// BPQ matches commands by their first letter, so only a short alphanumeric
/// word is allowed: no spaces, punctuation or control characters.
void validateConnectCommand(String? command) {
  if (command == null || command.isEmpty) return;
  if (command.length > maxConnectCommandLength || !_connectCommand.hasMatch(command)) {
    throw ArgumentError.value(
      command,
      'connectCommand',
      'must be one word of 1 to $maxConnectCommandLength letters or digits',
    );
  }
}

/// Parses a stored digipeater path: callsigns separated by spaces, in order.
/// Empty means direct, with no digipeaters.
List<Callsign> parseDigipeaterPath(String? stored) {
  if (stored == null || stored.trim().isEmpty) return const [];
  final parts = stored.trim().split(RegExp(r'\s+'));
  if (parts.length > maxRadioDigipeaters) {
    throw FormatException('A path can have at most $maxRadioDigipeaters digipeaters.');
  }
  return [
    for (final part in parts)
      Callsign.tryParse(part.toUpperCase()) ?? (throw FormatException('Not a callsign in the digipeater path: $part')),
  ];
}

/// Formats [path] for storage, or null for an empty path.
String? formatDigipeaterPath(Iterable<Callsign> path) {
  final list = path.toList();
  if (list.length > maxRadioDigipeaters) {
    throw ArgumentError.value('$list', 'path', 'must have at most $maxRadioDigipeaters digipeaters');
  }
  return list.isEmpty ? null : list.join(' ');
}

/// Parses a BBS callsign with optional SSID as stored for a radio connection.
Callsign parseRadioCallsign(String text) {
  final parsed = Callsign.tryParse(text.trim().toUpperCase());
  if (parsed == null) throw FormatException('Not a callsign: $text');
  return parsed;
}

extension ConnectionLinkKind on Connection {
  /// This connection's link kind, with an unknown stored value treated as TCP.
  LinkKind get linkKindValue => LinkKind.byId(linkKind);

  /// Whether this connection goes over packet radio rather than TCP.
  bool get isRadio => linkKindValue.isRadio;

  /// The BBS callsign and SSID stored for a radio connection.
  Callsign? get radioBbsCallsign => bbsCallsign == null ? null : parseRadioCallsign(bbsCallsign!);

  /// The digipeater path stored for a radio connection.
  List<Callsign> get radioDigipeaters => parseDigipeaterPath(digipeaters);

  /// The optional command sent after connecting over AX.25, validated.
  String? get radioConnectCommand {
    validateConnectCommand(connectCommand);
    return connectCommand == null || connectCommand!.isEmpty ? null : connectCommand;
  }
}

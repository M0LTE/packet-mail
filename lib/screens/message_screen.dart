import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mail_core/mail_core.dart';
import 'package:url_launcher/url_launcher.dart';

import '../ansi_text.dart';
import '../blocking.dart';
import '../compose.dart';
import '../contacts.dart';
import '../mailboxes.dart';
import '../message_format.dart';
import '../providers.dart';
import '../reflow.dart';
import '../sync.dart';
import '../theme.dart';
import '../view_choice.dart';
import 'blocked_screen.dart';
import 'compose_screen.dart';
import 'contact_screen.dart';
import 'mail_tab.dart';
import 'mail_widgets.dart';
import 'outgoing_screen.dart';
import 'side_scroll.dart';
import 'layout.dart';

/// Opens a message for reading, downloading it first if the app hasn't got it.
class MessageScreen extends ConsumerStatefulWidget {
  const MessageScreen({super.key, required this.messageId, this.from = 'Inbox'});

  final int messageId;

  /// Where we came from, for the back link.
  final String from;

  @override
  ConsumerState<MessageScreen> createState() => _MessageScreenState();
}

class _MessageScreenState extends ConsumerState<MessageScreen> {
  var _opening = true;
  String? _problem;
  var _details = false;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    setState(() {
      _opening = true;
      _problem = null;
    });
    Exception? error;
    try {
      await ref.read(syncEngineProvider).openMessage(widget.messageId);
    } on Exception catch (e) {
      error = e;
    }
    // The screen may have closed while it waited; ref is gone then.
    if (!mounted) return;
    final problem = switch (error) {
      null => null,
      BbsError(kind: BbsErrorKind.notFound) => 'This message is no longer on ${_bbsName()}.',
      BbsError(:final message) => '${_bbsName()} would not send this message: $message',
      _ => "Can't reach ${_bbsName()} to download this message. Try again when you're connected.",
    };
    setState(() {
      _opening = false;
      _problem = problem;
    });
  }

  String _bbsName() {
    final m = ref.read(messageProvider(widget.messageId)).value;
    final c = ref.read(connectionsProvider).value?.where((c) => c.id == m?.connectionId).firstOrNull;
    return c?.name ?? 'the BBS';
  }

  Future<void> _delete(Message m) async {
    final messenger = ScaffoldMessenger.of(context);
    // Undo runs after this screen has gone, so it can't use ref.
    final store = ref.read(storeProvider);
    await setPendingKill(store, m.id, true);
    if (mounted) Navigator.of(context).pop();
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: const Text('Deleted. It goes from the BBS at the next sync.'),
          persist: false,
          action: SnackBarAction(label: 'Undo', onPressed: () => setPendingKill(store, m.id, false)),
        ),
      );
  }

  /// Hides everything from the sender on this phone, after asking unless
  /// [asked] (after a report, whose outbox note this replaces), and leaves
  /// the message.
  Future<void> _block(Message m, {bool asked = false}) async {
    final call = bareCall(m.fromCall);
    if (!asked && !await confirmBlock(context, call)) return;
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    // Undo runs after this screen has gone, so it can't use ref.
    final store = ref.read(storeProvider);
    await blockStation(store, call, now: ref.read(clockProvider)());
    if (mounted) Navigator.of(context).pop();
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            asked
                ? 'Report in the outbox. Blocked $call.'
                : 'Blocked $call. Their mail and bulletins are hidden.',
          ),
          persist: false,
          action: SnackBarAction(label: 'Undo', onPressed: () => unblockStation(store, call)),
        ),
      );
  }

  /// Opens a report to the sysop of the BBS that holds [m]; once it is
  /// sent, offers to block the sender too.
  Future<void> _report(Message m) async {
    final sent = await openSheet<bool>(
      context,
      (_) => ComposeScreen(draft: ComposeDraft.report(m, bbs: _bbsName())),
      rootNavigator: true,
    );
    if (sent != true || !mounted) return;
    final call = bareCall(m.fromCall);
    if (ref.read(identityProvider).value?.callsign.toUpperCase() == call) return;
    if (ref.read(blockedCallsProvider).value?.contains(call) ?? false) return;
    if (await confirmBlock(context, call, also: true) && mounted) await _block(m, asked: true);
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final message = ref.watch(messageProvider(widget.messageId));
    final m = message.value;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        centerTitle: false,
        titleSpacing: 8,
        toolbarHeight: 40,
        title: showsBackLink(context)
            ? TextButton.icon(
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.chevron_left, size: 20),
                label: Text(widget.from),
                style: TextButton.styleFrom(
                  textStyle: text.bodyMedium,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                ),
              )
            : null,
        actions: [if (m != null) _more(m)],
      ),
      body: switch (message) {
        AsyncData(value: null) => Padding(
          padding: const EdgeInsets.all(20),
          child: Text('This message has gone.', style: text.titleMedium),
        ),
        AsyncData(value: final m?) => ListView(
          padding: const EdgeInsets.only(bottom: 24),
          children: [_header(m), _Replies(m.id), const ReadableSwitch(), _body(m)],
        ),
        _ => const SizedBox.shrink(),
      },
      bottomNavigationBar: m == null ? null : _Actions(message: m, onDelete: () => _delete(m)),
    );
  }

  /// Report and Block, out of the way of everyday reading.
  Widget _more(Message m) {
    final call = bareCall(m.fromCall);
    final mine = ref.watch(identityProvider).value?.callsign.toUpperCase() == call;
    return PopupMenuButton<VoidCallback>(
      key: const ValueKey('message-more'),
      tooltip: 'More',
      icon: const Icon(Icons.more_vert, color: Logbook.stampRed),
      color: Logbook.paper,
      onSelected: (action) => action(),
      itemBuilder: (_) => [
        PopupMenuItem(
          key: const ValueKey('report'),
          value: () => _report(m),
          child: const ListTile(leading: Icon(Icons.flag_outlined), title: Text('Report to sysop')),
        ),
        if (!mine)
          PopupMenuItem(
            key: const ValueKey('block'),
            value: () => _block(m),
            child: ListTile(leading: const Icon(Icons.block), title: Text('Block $call')),
          ),
      ],
    );
  }

  Widget _header(Message m) {
    final text = Theme.of(context).textTheme;
    final call = bareCall(m.fromCall);
    final name = ref.watch(contactNamesProvider).value?[call];
    final origin = routeOrigin(m.routing);
    final hdr = text.bodySmall?.copyWith(fontSize: 12.5, height: 1.6, color: Logbook.inkSoft).calls;
    final strong = hdr?.copyWith(color: Logbook.ink, fontWeight: FontWeight.w600);
    final to = m.at == null ? m.toCall : '${m.toCall}@${m.at}';
    final body = m.body;
    final via = body != null && ref.watch(readableProvider) ? viaInternet(stripAnsi(body)) : null;
    return InkWell(
      key: const ValueKey('message-header'),
      onTap: () => setState(() => _details = !_details),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 14),
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: Logbook.rule)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(m.subject.isEmpty ? '(no subject)' : m.subject, style: text.headlineSmall),
            const SizedBox(height: 10),
            Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: name == null ? call : '$name, $call', style: strong),
                  if (origin != null) TextSpan(text: ' at ${origin.split('.').first}'),
                ],
              ),
              style: hdr,
            ),
            if (via != null)
              Text('Via internet: $via', key: const ValueKey('via-internet'), style: hdr?.copyWith(fontSize: 11.5)),
            Text(fullWhen(m.date, ref.watch(clockProvider)()), style: hdr),
            if (_details) ...[
              const SizedBox(height: 8),
              _detail('From', origin == null ? m.fromCall : '$call@$origin', hdr, strong),
              _detail('To', to, hdr, strong),
              if (m.bid != null) _detail('BID', m.bid!, hdr, strong),
              _detail('Number', '${m.bbsNumber}', hdr, strong),
              if (m.routing != null) ...[
                const SizedBox(height: 6),
                SideScroll(
                  child: Text(
                    m.routing!,
                    softWrap: false,
                    style: Logbook.asSent.copyWith(fontSize: 11, color: Logbook.inkSoft).calls,
                  ),
                ),
              ],
            ] else
              Text('Tap for the full route', style: hdr?.copyWith(fontSize: 11, color: Logbook.inkFaint)),
          ],
        ),
      ),
    );
  }

  Widget _detail(String label, String value, TextStyle? style, TextStyle? strong) => Text.rich(
    TextSpan(
      children: [
        TextSpan(text: '$label  ', style: strong),
        TextSpan(text: value),
      ],
    ),
    style: style,
  );

  Widget _body(Message m) {
    final text = Theme.of(context).textTheme;
    final body = m.body;
    if (body == null) {
      if (_opening) {
        return Padding(
          padding: const EdgeInsets.all(20),
          child: Row(
            children: [
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 1.5, color: Logbook.stampRed),
              ),
              const SizedBox(width: 10),
              Text('Downloading...', style: text.bodyMedium?.copyWith(color: Logbook.inkSoft)),
            ],
          ),
        );
      }
      return Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_problem ?? 'This message has not been downloaded yet.', style: text.bodyLarge),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: _open, child: const Text('Try again')),
          ],
        ),
      );
    }
    return Padding(padding: const EdgeInsets.fromLTRB(20, 14, 20, 0), child: MessageBody(body));
  }
}

/// What we wrote in reply to this message from the app, each with how it
/// is getting on; tapping one opens it.
class _Replies extends ConsumerWidget {
  const _Replies(this.messageId);
  final int messageId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final replies = ref.watch(repliesProvider(messageId));
    if (replies.isEmpty) return const SizedBox.shrink();
    final listings = ref.watch(sentListingsProvider).value ?? const <SentListing>[];
    final home = ref.watch(identityProvider).value?.homeBbs;
    return Container(
      key: const ValueKey('replies'),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: Logbook.rule)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 6),
            child: Text(
              replies.length == 1 ? 'Your reply' : 'Your replies',
              style: Theme.of(context).textTheme.labelMedium?.copyWith(color: Logbook.inkFaint),
            ),
          ),
          for (final item in replies)
            OutgoingRow(
              key: ValueKey('reply-${item.message.id}'),
              item: item,
              sent: item.message.sentAt != null,
              listings: (mergeSent([item], listings).first as PhoneSent).listings,
              homeBbs: home,
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => OutgoingScreen(outgoingId: item.message.id, from: 'Message'),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Readable or As sent, remembered across messages.
class ReadableSwitch extends ConsumerWidget {
  const ReadableSwitch({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => ViewSwitch(
    first: 'Readable',
    second: 'As sent',
    firstOn: ref.watch(readableProvider),
    onChanged: ref.read(readableProvider.notifier).set,
  );
}

/// The text of a message, Readable or As sent as last chosen.
class MessageBody extends ConsumerWidget {
  const MessageBody(this.body, {super.key});
  final String body;

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      ref.watch(readableProvider) ? ReadableBody(body) : AsSentBody(body);
}

/// Exactly the lines the BBS delivered, in monospace, scrolling sideways
/// rather than wrapping, with any ANSI colour the message carries. Selectable
/// for copying (as plain text); a SelectableText here would take the sideways
/// drag for itself.
class AsSentBody extends StatelessWidget {
  const AsSentBody(this.body, {super.key});
  final String body;

  @override
  Widget build(BuildContext context) => SelectionArea(
    child: SideScroll(
      key: const ValueKey('as-sent'),
      child: Text.rich(ansiSpan(body, Logbook.asSent), softWrap: false),
    ),
  );
}

/// Paragraphs, quotes and laid-out blocks, with links and callsigns picked out,
/// selectable for copying. The message's own colour is kept through the
/// reflow; copying gives plain text.
class ReadableBody extends StatelessWidget {
  const ReadableBody(this.body, {super.key});
  final String body;

  // Long press selects text for copying; links still open on a tap.
  @override
  Widget build(BuildContext context) {
    // Blocks are built in body order, so each takes its colour in turn.
    final track = ColourTrack.of(body);
    return SelectionArea(
      key: const ValueKey('readable'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: _blocks(readableBlocks(stripAnsi(body)), quoted: false, track: track),
      ),
    );
  }

  static List<Widget> _blocks(List<BodyBlock> blocks, {required bool quoted, required ColourTrack? track}) => [
    for (final b in blocks)
      Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: switch (b) {
          ParagraphBlock(:final text) => _paragraph(isShouting(text) ? sentenceCase(text) : text, quoted, track),
          QuoteBlock(:final blocks) => Container(
            padding: const EdgeInsets.only(left: 10),
            decoration: const BoxDecoration(
              border: Border(left: BorderSide(color: Logbook.stampRed, width: 2)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: _blocks(blocks, quoted: true, track: track),
            ),
          ),
          PreformattedBlock(:final lines) => SideScroll(
            child: _Paragraph(lines.join('\n'), quoted: false, laidOut: true, colours: track?.take(lines.join('\n'))),
          ),
          GatewayHeadersBlock(:final lines) => _skip(_GatewayHeaders(lines), lines, track),
          GarbledBlock(:final lines) => _skip(
            SideScroll(
              key: const ValueKey('garbled'),
              child: Text(
                lines.map(_visible).join('\n'),
                softWrap: false,
                style: Logbook.asSent.copyWith(color: Logbook.inkFaint),
              ),
            ),
            lines,
            track,
          ),
        },
      ),
  ];

  /// [child], shown without colour, after moving [track] past [lines].
  static Widget _skip(Widget child, List<String> lines, ColourTrack? track) {
    track?.take(lines.join('\n'));
    return child;
  }

  static Widget _paragraph(String text, bool quoted, ColourTrack? track) =>
      _Paragraph(text, quoted: quoted, colours: track?.take(text));

  /// Control characters as dots, so a garbled line still lines up.
  static String _visible(String line) =>
      String.fromCharCodes(line.codeUnits.map((c) => (c < 0x20 && c != 0x09) || (c >= 0x7f && c < 0xa0) ? 0x2e : c));
}

/// Mail-gateway headers, folded under a quiet toggle.
class _GatewayHeaders extends StatefulWidget {
  const _GatewayHeaders(this.lines);
  final List<String> lines;

  @override
  State<_GatewayHeaders> createState() => _GatewayHeadersState();
}

class _GatewayHeadersState extends State<_GatewayHeaders> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final label = Theme.of(context).textTheme.labelMedium?.copyWith(color: Logbook.inkFaint);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          key: const ValueKey('gateway-headers'),
          onTap: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('Gateway headers', style: label),
                Icon(_open ? Icons.expand_less : Icons.expand_more, size: 16, color: Logbook.inkFaint),
              ],
            ),
          ),
        ),
        if (_open)
          SideScroll(
            child: Text(
              widget.lines.join('\n'),
              softWrap: false,
              style: Logbook.asSent.copyWith(fontSize: 11, color: Logbook.inkSoft).calls,
            ),
          ),
      ],
    );
  }
}

class _Paragraph extends StatefulWidget {
  const _Paragraph(this.text, {required this.quoted, this.laidOut = false, this.colours});
  final String text;
  final bool quoted;

  /// Laid-out text: monospace, not wrapped, callsigns picked out by colour
  /// alone so the columns stay lined up.
  final bool laidOut;

  /// The message's colour for each character of [text], if it has any.
  final List<AnsiStyle>? colours;

  @override
  State<_Paragraph> createState() => _ParagraphState();
}

class _ParagraphState extends State<_Paragraph> {
  final _taps = <TapGestureRecognizer>[];

  @override
  void dispose() {
    for (final t in _taps) {
      t.dispose();
    }
    super.dispose();
  }

  TapGestureRecognizer _tap(VoidCallback onTap) {
    final t = TapGestureRecognizer()..onTap = onTap;
    _taps.add(t);
    return t;
  }

  Future<void> _open(LinkText link) async {
    final messenger = ScaffoldMessenger.of(context);
    var opened = false;
    try {
      opened = await launchUrl(link.uri, mode: LaunchMode.externalApplication);
    } catch (_) {}
    if (!opened) messenger.showSnackBar(const SnackBar(content: Text("Can't open that link.")));
  }

  @override
  Widget build(BuildContext context) {
    for (final t in _taps) {
      t.dispose();
    }
    _taps.clear();
    final base = widget.laidOut
        ? Logbook.asSent
        : widget.quoted
        ? Logbook.body.copyWith(fontStyle: FontStyle.italic, color: Logbook.inkSoft)
        : Logbook.body;
    final address = TextStyle(color: Logbook.stampRed, fontWeight: widget.laidOut ? null : FontWeight.w600);
    final colours = widget.colours;
    final ink = base.color ?? Logbook.ink;
    var at = 0;
    List<AnsiStyle>? next(String piece) {
      final slice = colours?.sublist(at, at + piece.length);
      at += piece.length;
      return slice;
    }

    return Text.rich(
      TextSpan(
        children: [
          for (final p in inlinePieces(widget.text))
            ...switch (p) {
              LinkText() => styledSpans(
                p.text,
                next(p.text),
                defaultText: ink,
                extra: const TextStyle(color: Logbook.stampRed, decoration: TextDecoration.underline),
                recognizer: _tap(() => _open(p)),
              ),
              CallsignText() || RouteText() => styledSpans(
                p.text,
                next(p.text),
                defaultText: ink,
                extra: address,
                recognizer: _tap(() => showAddressSheet(context, p)),
              ),
              PlainText() => styledSpans(p.text, next(p.text), defaultText: ink),
            },
        ],
      ),
      style: base,
      softWrap: widget.laidOut ? false : null,
    );
  }
}

class _Actions extends ConsumerWidget {
  const _Actions({required this.message, required this.onDelete});

  final Message message;
  final VoidCallback onDelete;

  void _compose(BuildContext context, ComposeDraft draft) =>
      openSheet<bool>(context, (_) => ComposeScreen(draft: draft), rootNavigator: true);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    Widget action(IconData icon, String label, VoidCallback? onTap) {
      final colour = onTap == null ? Logbook.stampFadedInk : Logbook.stampRed;
      return Expanded(
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 20, color: colour),
                const SizedBox(height: 2),
                Text(label, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: colour)),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      decoration: const BoxDecoration(
        color: Logbook.paperDeep,
        border: Border(top: BorderSide(color: Logbook.rule)),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            action(
              Icons.reply,
              'Reply',
              message.body == null ? null : () => _compose(context, ComposeDraft.reply(message)),
            ),
            action(
              Icons.forward,
              'Forward',
              message.body == null ? null : () => _compose(context, ComposeDraft.forward(message)),
            ),
            action(
              message.starred ? Icons.star : Icons.star_outline,
              message.starred ? 'Starred' : 'Star',
              () => setStarred(ref.read(storeProvider), message.id, !message.starred),
            ),
            action(Icons.delete_outline, 'Delete', onDelete),
          ],
        ),
      ),
    );
  }
}

/// What can be done with a callsign or address tapped in a message: write
/// to it, add it to contacts, or copy it. A route alone can only be copied.
Future<void> showAddressSheet(BuildContext context, InlinePiece address) => showModalBottomSheet<void>(
  context: context,
  useRootNavigator: true,
  backgroundColor: Logbook.paper,
  showDragHandle: true,
  builder: (_) => _AddressSheet(address),
);

class _AddressSheet extends ConsumerWidget {
  const _AddressSheet(this.address);

  /// A [CallsignText] or a [RouteText].
  final InlinePiece address;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = Theme.of(context).textTheme;
    final target = address is CallsignText ? address as CallsignText : null;
    final shown = target?.address ?? address.text;
    final call = target?.call;
    final contact = (ref.watch(contactsProvider).value ?? const []).where((c) => c.callsign == call).firstOrNull;
    // The sheet closes first, so open the next screen from below it.
    final below = Navigator.of(context, rootNavigator: true).context;
    void then<T>(WidgetBuilder builder) {
      Navigator.of(context).pop();
      openSheet<T>(below, builder, rootNavigator: true);
    }

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text(shown, style: text.titleMedium?.calls),
          ),
          if (target != null && call != null) ...[
            ListTile(
              key: const ValueKey('address-write'),
              leading: const Icon(Icons.edit_outlined, color: Logbook.stampRed),
              title: Text('Write to $call'),
              onTap: () => then<bool>((_) => ComposeScreen(draft: ComposeDraft(to: target.address))),
            ),
            ListTile(
              key: const ValueKey('address-contact'),
              leading: Icon(contact == null ? Icons.person_add_alt : Icons.person_outline, color: Logbook.stampRed),
              title: Text(contact == null ? 'Add to contacts' : 'Open contact'),
              onTap: () => then<void>(
                (_) => contact != null
                    ? ContactScreen(contact: contact)
                    : ContactScreen(callsign: call, homeBbs: target.at),
              ),
            ),
          ],
          ListTile(
            key: const ValueKey('address-copy'),
            leading: const Icon(Icons.copy, color: Logbook.stampRed),
            title: const Text('Copy'),
            onTap: () {
              final messenger = ScaffoldMessenger.maybeOf(context);
              Clipboard.setData(ClipboardData(text: shown));
              Navigator.of(context).pop();
              messenger
                ?..hideCurrentSnackBar()
                ..showSnackBar(SnackBar(content: Text('Copied $shown.')));
            },
          ),
        ],
      ),
    );
  }
}

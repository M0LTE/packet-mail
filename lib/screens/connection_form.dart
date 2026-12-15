import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mail_core/mail_core.dart';

import '../connections.dart';
import '../host_warning.dart';
import '../providers.dart';
import '../theme.dart';
import '../validation.dart';
import 'ble_device_picker.dart';

/// The fields of a connection, with Test connection and a save button.
/// Testing is never required to save.
class ConnectionForm extends ConsumerStatefulWidget {
  const ConnectionForm({
    super.key,
    this.initial,
    this.initialAddresses = const [],
    this.initialPassword,
    this.identityCallsign = '',
    required this.loginNameForTest,
    required this.saveLabel,
    required this.onSave,
  });

  final Connection? initial;

  /// [initial]'s addresses, in order.
  final List<HostPort> initialAddresses;
  final String? initialPassword;

  /// The identity's callsign, used as our station callsign on a radio link.
  final String identityCallsign;

  /// The identity's name, answering a first-time name prompt during a test.
  final String Function() loginNameForTest;
  final String saveLabel;

  /// [password] is null when the field was not changed.
  final Future<void> Function(ConnectionDraft draft, String? password) onSave;

  @override
  ConsumerState<ConnectionForm> createState() => _ConnectionFormState();
}

class _ConnectionFormState extends ConsumerState<ConnectionForm> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.initial?.name);
  late final _addresses = [
    for (final a in widget.initialAddresses) _AddressFields(a.host, '${a.port}'),
    if (widget.initialAddresses.isEmpty) _AddressFields('', '${PortKind.fbb.defaultPort}'),
  ];
  late final _login = TextEditingController(text: widget.initial?.loginName);
  late final _password = TextEditingController(text: widget.initialPassword);
  late String? _bleDeviceId = widget.initial?.bleDeviceId;
  late final _bleDevice = TextEditingController(text: _bleDeviceId ?? '');
  late final _kissHost = TextEditingController(text: widget.initial?.kissHost ?? '');
  late final _kissPort = TextEditingController(text: '${widget.initial?.kissPort ?? 8001}');
  late final _bbsCall = TextEditingController(text: widget.initial?.bbsCallsign ?? '');
  late final _digipeaters = TextEditingController(text: widget.initial?.digipeaters ?? '');
  late final _connectCommand = TextEditingController(text: widget.initial?.connectCommand ?? '');
  var _showPassword = false;
  late var _type = BbsType.byId(widget.initial?.bbsType ?? BbsType.bpq.id);
  late var _radio = widget.initial?.isRadio ?? false;
  late var _link = widget.initial?.isRadio == true ? widget.initial!.linkKindValue : LinkKind.tdbl1;

  /// XRouter connections are stored as telnet; switching one to LinBPQ offers the FBB port.
  late var _portKind = _type.hasPortKinds ? PortKind.byId(widget.initial?.portKind ?? PortKind.fbb.id) : PortKind.fbb;
  late var _download = PersonalDownload.byId(widget.initial?.personalDownload ?? PersonalDownload.onOpen.id);
  var _validateAsTyped = false;
  var _testing = false;
  var _saving = false;
  var _hasErrors = false;
  String? _testResult;

  @override
  void initState() {
    super.initState();
    _addresses.forEach(_listen);
  }

  /// The internet note follows the host as it is typed.
  void _listen(_AddressFields a) => a.host.addListener(() => setState(() {}));

  @override
  void dispose() {
    for (final c in [
      _name,
      _login,
      _password,
      _bleDevice,
      _kissHost,
      _kissPort,
      _bbsCall,
      _digipeaters,
      _connectCommand,
    ]) {
      c.dispose();
    }
    for (final a in _addresses) {
      a.dispose();
    }
    super.dispose();
  }

  void _addAddress() => setState(() {
    final a = _AddressFields('', _addresses.last.port.text.trim());
    _listen(a);
    _addresses.add(a);
  });

  void _removeAddress(int i) {
    final gone = _addresses[i];
    setState(() => _addresses.removeAt(i));
    // Its fields are still on screen until the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => gone.dispose());
  }

  void _moveAddress(int i, int to) => setState(() => _addresses.insert(to, _addresses.removeAt(i)));

  ConnectionDraft get _draft {
    final callsign = widget.identityCallsign.trim().toUpperCase();
    final radio = _radio;
    return ConnectionDraft(
      name: _name.text.trim(),
      addresses: radio
          ? const []
          : [for (final a in _addresses) HostPort(a.host.text.trim(), int.parse(a.port.text.trim()))],
      portKind: _type.hasPortKinds ? _portKind : PortKind.telnet,
      loginName: radio ? (callsign.isEmpty ? _login.text.trim().toUpperCase() : callsign) : _login.text.trim(),
      personalDownload: _download,
      bbsType: _type.id,
      linkKind: radio ? _link : LinkKind.tcp,
      bleDeviceId: radio && (_link == LinkKind.tdbl1 || _link == LinkKind.bleKiss) ? _bleDeviceId?.trim() : null,
      kissHost: radio && _link == LinkKind.kissTcp ? _kissHost.text.trim() : null,
      kissPort: radio && _link == LinkKind.kissTcp ? int.parse(_kissPort.text.trim()) : null,
      bbsCallsign: radio ? parseRadioCallsign(_bbsCall.text).toString() : null,
      digipeaters: radio && _digipeaters.text.trim().isNotEmpty
          ? formatDigipeaterPath(parseDigipeaterPath(_digipeaters.text))
          : null,
      connectCommand: radio && _connectCommand.text.trim().isNotEmpty ? _connectCommand.text.trim() : null,
    );
  }

  /// Checks the fields. The buttons sit below a long form, so on a phone
  /// a field marked in red is often off the top of the screen: scroll to the
  /// first one and say so by the buttons, or the tap seems to do nothing.
  bool _check() {
    final invalid = _form.currentState!.validateGranularly();
    setState(() {
      _validateAsTyped = true;
      _hasErrors = invalid.isNotEmpty;
    });
    if (invalid.isEmpty) return true;
    double top(FormFieldState<Object?> f) =>
        (f.context.findRenderObject() as RenderBox?)?.localToGlobal(Offset.zero).dy ?? 0;
    final first = invalid.reduce((a, b) => top(a) <= top(b) ? a : b);
    Scrollable.ensureVisible(first.context, alignment: 0.2, duration: const Duration(milliseconds: 300));
    return false;
  }

  int _defaultPort(BbsType type, PortKind kind) => type.hasPortKinds ? kind.defaultPort : xrouterDefaultPort;

  /// Follows the default port unless the user typed their own.
  void _setKind(BbsType type, PortKind kind) {
    setState(() {
      for (final a in _addresses) {
        if (a.port.text.trim() == '${_defaultPort(_type, _portKind)}') a.port.text = '${_defaultPort(type, kind)}';
      }
      _type = type;
      _portKind = kind;
    });
  }

  void _setRadio(bool radio) {
    if (radio == _radio) return;
    setState(() {
      _radio = radio;
      _testResult = null;
    });
  }

  void _setLink(LinkKind link) {
    if (link == _link) return;
    setState(() {
      _link = link;
      _bleDeviceId = null;
      _bleDevice.clear();
      _testResult = null;
    });
  }

  Future<void> _pickDevice() async {
    final device = await BleDevicePickerScreen.show(context, _link);
    if (device == null || !mounted) return;
    setState(() {
      _bleDeviceId = device.deviceId;
      _bleDevice.text = _deviceLabel(device.deviceId, device.name);
      _testResult = null;
    });
  }

  Future<void> _test() async {
    if (!_check()) return;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final result = await ref.read(connectionTesterProvider)(
      _draft,
      password: _password.text,
      name: widget.loginNameForTest(),
    );
    if (mounted) {
      setState(() {
        _testing = false;
        _testResult = result;
      });
    }
  }

  Future<void> _save() async {
    if (!_check()) return;
    setState(() => _saving = true);
    try {
      final changed = widget.initial == null || _password.text != (widget.initialPassword ?? '');
      await widget.onSave(_draft, changed ? _password.text : null);
    } on Exception {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not save. Try again.')));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Form(
      key: _form,
      // The note by the buttons goes once the user starts putting things right.
      onChanged: () => _hasErrors ? setState(() => _hasErrors = false) : null,
      autovalidateMode: _validateAsTyped ? AutovalidateMode.onUserInteraction : AutovalidateMode.disabled,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextFormField(
            controller: _name,
            decoration: const InputDecoration(labelText: 'Name', hintText: 'Home BBS'),
            textCapitalization: TextCapitalization.sentences,
            validator: (s) => checkRequired(s, 'a name for this connection'),
          ),
          const SizedBox(height: 16),
          DropdownButtonFormField<BbsType>(
            key: const ValueKey('bbs-type'),
            initialValue: _type,
            decoration: const InputDecoration(labelText: 'BBS type'),
            items: [for (final t in BbsType.values) DropdownMenuItem(value: t, child: Text(t.label))],
            onChanged: (t) => _setKind(t ?? _type, _portKind),
          ),
          const SizedBox(height: 20),
          Text('Connection', style: text.labelMedium),
          const SizedBox(height: 8),
          SegmentedButton<bool>(
            key: const ValueKey('connection-type'),
            segments: const [
              ButtonSegment(value: false, label: Text('Network')),
              ButtonSegment(value: true, label: Text('Radio')),
            ],
            selected: {_radio},
            showSelectedIcon: false,
            onSelectionChanged: (s) => _setRadio(s.single),
          ),
          if (_radio) ...[
            const SizedBox(height: 16),
            DropdownButtonFormField<LinkKind>(
              key: const ValueKey('radio-link'),
              initialValue: _link,
              decoration: const InputDecoration(labelText: 'Link'),
              items: const [
                DropdownMenuItem(value: LinkKind.tdbl1, child: Text('TD-BL-1')),
                DropdownMenuItem(value: LinkKind.bleKiss, child: Text('KISS over BLE')),
                DropdownMenuItem(value: LinkKind.kissTcp, child: Text('KISS over TCP')),
              ],
              onChanged: (l) => _setLink(l ?? _link),
            ),
            if (_link == LinkKind.tdbl1 || _link == LinkKind.bleKiss) ...[
              const SizedBox(height: 16),
              TextFormField(
                key: const ValueKey('ble-device'),
                controller: _bleDevice,
                readOnly: true,
                onTap: _pickDevice,
                decoration: const InputDecoration(
                  labelText: 'Device',
                  hintText: 'Tap to choose',
                  suffixIcon: Icon(Icons.bluetooth_searching),
                ),
                validator: (_) =>
                    (_bleDeviceId ?? '').trim().isEmpty ? 'Choose a Bluetooth device.' : null,
              ),
            ] else ...[
              const SizedBox(height: 16),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextFormField(
                      key: const ValueKey('kiss-host'),
                      controller: _kissHost,
                      decoration: const InputDecoration(labelText: 'Host', hintText: '192.168.1.20'),
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      validator: (s) => checkRequired(s, 'the KISS TCP host name or address'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 88,
                    child: TextFormField(
                      key: const ValueKey('kiss-port'),
                      controller: _kissPort,
                      decoration: const InputDecoration(labelText: 'Port'),
                      keyboardType: TextInputType.number,
                      validator: checkPort,
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 16),
            TextFormField(
              key: const ValueKey('bbs-callsign'),
              controller: _bbsCall,
              decoration: const InputDecoration(labelText: 'BBS callsign', hintText: 'GB7RDG-1'),
              textCapitalization: TextCapitalization.characters,
              autocorrect: false,
              validator: checkRadioCallsign,
            ),
            const SizedBox(height: 16),
            TextFormField(
              key: const ValueKey('digipeater-path'),
              controller: _digipeaters,
              decoration: const InputDecoration(
                labelText: 'Digipeater path',
                hintText: 'DIGI1 DIGI2-2',
                helperText: 'Optional, up to 8 callsigns separated by spaces.',
              ),
              textCapitalization: TextCapitalization.characters,
              autocorrect: false,
              validator: checkDigipeaterPath,
            ),
            const SizedBox(height: 16),
            TextFormField(
              key: const ValueKey('connect-command'),
              controller: _connectCommand,
              decoration: const InputDecoration(
                labelText: 'Command after connect',
                hintText: 'BBS',
                helperText: 'Optional. For a BBS behind a node prompt.',
              ),
              autocorrect: false,
              validator: checkConnectCommand,
            ),
            if (widget.identityCallsign.trim().isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                'Connects as ${widget.identityCallsign.trim().toUpperCase()} from your identity.',
                style: text.bodySmall,
              ),
            ],
          ],
          if (!_radio) ...[
            if (_type.hasPortKinds) ...[
              const SizedBox(height: 20),
              Text('Port kind', style: text.labelMedium),
              const SizedBox(height: 8),
              SegmentedButton<PortKind>(
                segments: [for (final k in PortKind.values) ButtonSegment(value: k, label: Text(k.label))],
                selected: {_portKind},
                showSelectedIcon: false,
                onSelectionChanged: (s) => _setKind(_type, s.single),
              ),
            ],
            const SizedBox(height: 20),
            Text(_addresses.length == 1 ? 'Address' : 'Addresses, tried in order', style: text.labelMedium),
            for (final (i, a) in _addresses.indexed) ...[
              if (_addresses.length > 1)
                Row(
                  key: ValueKey('address-$i'),
                  children: [
                    Text('${i + 1}', style: text.labelMedium),
                    const Spacer(),
                    IconButton(
                      tooltip: 'Move up',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.arrow_upward, size: 20),
                      onPressed: i == 0 ? null : () => _moveAddress(i, i - 1),
                    ),
                    IconButton(
                      tooltip: 'Move down',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.arrow_downward, size: 20),
                      onPressed: i == _addresses.length - 1 ? null : () => _moveAddress(i, i + 1),
                    ),
                    IconButton(
                      tooltip: 'Remove address',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => _removeAddress(i),
                    ),
                  ],
                ),
              Row(
                key: a.key,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextFormField(
                      controller: a.host,
                      decoration: InputDecoration(
                        labelText: 'Host',
                        hintText: '192.168.1.20',
                        helperText: hostMayBeOnInternet(a.host.text) ? internetHostWarning : null,
                        helperMaxLines: 2,
                      ),
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      validator: (s) =>
                          checkRequired(s, 'the BBS host name or address') ??
                          (_addresses
                                  .take(i)
                                  .any(
                                    (b) =>
                                        b.host.text.trim().toLowerCase() == a.host.text.trim().toLowerCase() &&
                                        b.port.text.trim() == a.port.text.trim(),
                                  )
                              ? 'This address is already in the list.'
                              : null),
                    ),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 88,
                    child: TextFormField(
                      controller: a.port,
                      decoration: const InputDecoration(labelText: 'Port'),
                      keyboardType: TextInputType.number,
                      validator: checkPort,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
                icon: const Icon(Icons.add, size: 18),
                label: const Text('Add another address'),
                onPressed: _addAddress,
              ),
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _login,
              decoration: InputDecoration(
                labelText: 'Login name',
                helperText: _type == BbsType.xrouter ? 'Your callsign.' : null,
              ),
              autocorrect: false,
              validator: (s) => checkRequired(s, 'your login name on the BBS'),
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _password,
              decoration: InputDecoration(
                labelText: 'Password',
                helperText: 'Kept in the phone\'s secure storage.',
                suffixIcon: IconButton(
                  key: const ValueKey('show-password'),
                  icon: Icon(_showPassword ? Icons.visibility_off_outlined : Icons.visibility_outlined),
                  tooltip: _showPassword ? 'Hide password' : 'Show password',
                  onPressed: () => setState(() => _showPassword = !_showPassword),
                ),
              ),
              obscureText: !_showPassword,
              autocorrect: false,
              enableSuggestions: false,
            ),
            const SizedBox(height: 24),
            Text('Personal mail', style: text.labelMedium),
            RadioGroup<PersonalDownload>(
              groupValue: _download,
              onChanged: (d) => setState(() => _download = d ?? _download),
              child: Column(
                children: [
                  for (final d in PersonalDownload.values)
                    RadioListTile<PersonalDownload>(
                      value: d,
                      contentPadding: EdgeInsets.zero,
                      title: Text(d.label, style: text.bodyMedium),
                      subtitle: Text(d.explanation, style: text.bodySmall),
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          if (_hasErrors) ...[
            Text('Check the fields marked in red above.', style: text.bodyMedium?.copyWith(color: Logbook.stampRed)),
            const SizedBox(height: 8),
          ],
          OutlinedButton(
            onPressed: _testing || _saving ? null : _test,
            child: Text(_testing ? 'Testing...' : 'Test connection'),
          ),
          if (_testResult case final result?) ...[const SizedBox(height: 8), Text(result, style: text.bodyMedium)],
          const SizedBox(height: 12),
          FilledButton(onPressed: _saving ? null : _save, child: Text(widget.saveLabel)),
        ],
      ),
    );
  }
}

/// A picked Bluetooth device as shown in the form: its name and its id, since
/// all TD-BL-1s share one name. The model stores only the id.
String _deviceLabel(String id, String? name) {
  final n = name?.trim() ?? '';
  return n.isEmpty ? id : '$n ($id)';
}

/// One address's fields. The key keeps them with their address when reordered.
class _AddressFields {
  _AddressFields(String host, String port)
    : host = TextEditingController(text: host),
      port = TextEditingController(text: port);

  final TextEditingController host;
  final TextEditingController port;
  final key = UniqueKey();

  void dispose() {
    host.dispose();
    port.dispose();
  }
}

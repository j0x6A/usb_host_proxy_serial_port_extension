import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:usb_host_proxy/usb_host_proxy.dart';
import 'package:usb_host_proxy_serial_port_extension/usb_host_proxy_serial_port_extension.dart';

part 'port_candidates.dart';

void main() => runApp(
  MaterialApp(
    theme: ThemeData(visualDensity: VisualDensity.standard),
    home: const UsbTerminal(),
  ),
);

enum _Driver {
  generic('Generic'),
  cdcAcm('CDC ACM'),
  ft230x('FT230X');

  const _Driver(this.label);
  final String label;
}

class _Session {
  _Session(this.device, this.connection, this.port, this.driver, this.acmMask);

  final UsbDevice device;
  final UsbDeviceConnection connection;
  final SerialPort port;
  final _Driver driver;
  final int acmMask;
  Future<void>? receiver;
  bool pauseInput = false;
  bool breakMayBeActive = false;

  bool get canConfigure =>
      driver == _Driver.ft230x || (acmMask & (1 << 1)) != 0;
  bool get canBreak => driver == _Driver.ft230x || (acmMask & (1 << 2)) != 0;
}

class UsbTerminal extends StatefulWidget {
  const UsbTerminal({super.key});

  @override
  State<UsbTerminal> createState() => _UsbTerminalState();
}

class _UsbTerminalState extends State<UsbTerminal> {
  static const _readTimeout = Duration(milliseconds: 100);
  static const _pollBackoff = Duration(milliseconds: 20);
  static const _writeTimeout = Duration(seconds: 1);
  static const _historyLimit = 65536;

  final _manager = UsbManager();
  final _baud = TextEditingController(text: '230400');
  final _tx = TextEditingController();
  final _scroll = ScrollController();
  StreamSubscription<UsbDevice>? _attached;
  StreamSubscription<UsbDevice>? _detached;
  AppLifecycleListener? _exitListener;

  Map<String, ({UsbDevice device, String label})> _devices = {};
  UsbDevice? _device;
  List<_Candidate> _candidates = [];
  _Candidate? _candidate;
  _Driver _driver = _Driver.generic;
  _Session? _session;
  Future<void>? _action;
  Future<void>? _closing;
  Future<void>? _shutdownTask;
  bool _draining = false;
  bool _stopping = false;
  int _scan = 0;
  bool _scanning = false;

  SerialPortDataBits _dataBits = SerialPortDataBits.eight;
  SerialPortParity _parity = SerialPortParity.none;
  SerialPortStopBits _stopBits = SerialPortStopBits.one;
  SerialPortFlowControl _ftdiFlow = SerialPortFlowControl.xonXoff;
  String _lineEnding = '';
  String _terminal = '';
  String _hexTerminal = '';
  bool _hexMode = false;
  bool _continuingRxText = false;
  bool _baudFocused = false;
  String _status = 'Select a USB interface and driver.';

  bool get _alive => mounted && !_stopping;
  bool get _idle => _action == null && _closing == null;
  bool _current(_Session session) => _alive && identical(_session, session);

  @override
  void initState() {
    super.initState();
    if (Platform.isWindows) {
      _exitListener = AppLifecycleListener(
        onExitRequested: () async {
          await _shutdown();
          return AppExitResponse.exit;
        },
      );
    }
    try {
      _attached = _manager.deviceAttached.listen(
        (_) => unawaited(_refresh()),
        onError: (Object error, StackTrace stack) =>
            _report('USB attach events', error, stack),
      );
      _detached = _manager.deviceDetached.listen(
        _onDetach,
        onError: (Object error, StackTrace stack) =>
            _report('USB detach events', error, stack),
        onDone: () {
          if (!_alive) return;
          ++_scan;
          setState(() {
            _devices = {};
            _scanning = false;
          });
          _dropSelection('USB session ended.');
        },
      );
    } catch (error, stack) {
      _report('Subscribe to USB events', error, stack);
    }
    unawaited(_refresh(selectFirst: true));
  }

  void _notice(String message) {
    if (_alive) setState(() => _status = message);
  }

  void _report(
    String operation,
    Object error,
    StackTrace stack, {
    bool visible = true,
  }) {
    final diagnostic = '$operation: $error';
    debugPrint(diagnostic);
    if (error is! UsbException && error is! SerialPortException) {
      debugPrintStack(stackTrace: stack);
    }
    if (visible) _notice(diagnostic);
  }

  void _append(String text, Uint8List bytes, {required bool received}) {
    if (!_alive || bytes.isEmpty) return;
    final prefix = received ? 'RX: ' : 'TX: ';
    final maxHexBytes = (_historyLimit - prefix.length) ~/ 3;
    final start = bytes.length > maxHexBytes ? bytes.length - maxHexBytes : 0;
    final hex = bytes.skip(start).map((byte) => _hex(byte)).join(' ').toUpperCase();
    setState(() {
      if (text.isNotEmpty) {
        if (!received || !_continuingRxText) {
          if (_terminal.isNotEmpty && !_terminal.endsWith('\n')) {
            _terminal += '\n';
          }
          _terminal += prefix;
        }
        _terminal += text.replaceAll(RegExp(r'\n(?=[\s\S])'), '\n$prefix');
        _continuingRxText = received && !text.endsWith('\n');
      }
      if (_terminal.length > _historyLimit) {
        var start = _terminal.length - _historyLimit;
        final unit = _terminal.codeUnitAt(start);
        if (unit >= 0xdc00 && unit <= 0xdfff) start++;
        _terminal = _terminal.substring(start);
      }
      _hexTerminal += '$prefix$hex\n';
      if (_hexTerminal.length > _historyLimit) {
        final start = _hexTerminal.length - _historyLimit;
        // Keep complete hex bytes when dropping old lines.
        final end = _hexTerminal.indexOf('\n', start - 1);
        _hexTerminal = _hexTerminal.substring(end + 1);
      }
    });
    _scrollToEnd();
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_alive && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  bool _isDetached(UsbDevice device) {
    try {
      device.getDeviceId();
      return false;
    } on UsbException catch (error) {
      if (error.type == UsbErrorType.state) return true;
      rethrow;
    }
  }

  void _onDetach(UsbDevice removed) {
    if (!_alive) return;
    final name = removed.getDeviceName();
    bool matches(UsbDevice device) =>
        device.getDeviceName() == name &&
        (Platform.isWindows ? device == removed : _isDetached(device));

    try {
      final listed = _devices[name]?.device;
      if (listed != null && matches(listed)) {
        setState(() => _devices.remove(name));
      }
      final device = _device;
      if (device != null && matches(device)) {
        _dropSelection('USB device detached.');
      }
    } catch (error, stack) {
      _report('USB detach', error, stack);
    }
    unawaited(_refresh());
  }

  void _dropSelection(String message) {
    setState(() {
      _device = null;
      _candidate = null;
      _candidates = [];
      _status = message;
    });
    unawaited(_closePort(detached: true, announce: false));
  }

  Future<void> _refresh({bool selectFirst = false}) async {
    if (!_alive) return;
    final scan = ++_scan;
    setState(() => _scanning = true);
    try {
      final discovered = await _manager.getDeviceList();
      if (!_alive || scan != _scan) return;
      final devices = <String, ({UsbDevice device, String label})>{};
      for (final device in discovered.values) {
        try {
          devices[device.getDeviceName()] = (
            device: device,
            label: _deviceLabel(device),
          );
        } on UsbException catch (error) {
          if (error.type != UsbErrorType.state || !_isDetached(device)) rethrow;
        }
      }
      setState(() => _devices = devices);
      final device = _device;
      if (device != null) {
        final listed = devices[device.getDeviceName()]?.device;
        if (listed == null ||
            (Platform.isWindows && device != listed) ||
            _isDetached(device)) {
          _dropSelection('Selected USB device is no longer available.');
        } else if (_idle && _session == null && _candidates.isEmpty) {
          _loadCandidates(device);
        }
      } else if (selectFirst && _idle) {
        if (devices.isEmpty) {
          _notice('No USB devices found.');
        } else {
          _selectDevice(devices.keys.first);
        }
      }
    } catch (error, stack) {
      if (_alive && scan == _scan) {
        _report('Enumerate USB devices', error, stack);
      }
    } finally {
      if (_alive && scan == _scan) setState(() => _scanning = false);
    }
  }

  void _selectDevice(String? name) {
    if (!_alive || !_idle || _session != null) return;
    final device = _devices[name]?.device;
    setState(() {
      _device = device;
      _candidate = null;
      _candidates = [];
    });
    if (device != null) _loadCandidates(device);
  }

  String _deviceLabel(UsbDevice device) {
    final manufacturer = device.getManufacturerName()?.trim() ?? '';
    final product = device.getProductName()?.trim() ?? '';
    final ids =
        '${_hex(device.getVendorId(), 4)}:${_hex(device.getProductId(), 4)}';
    return [
      if (manufacturer.isNotEmpty) manufacturer,
      if (product.isNotEmpty) product,
      if (manufacturer.isEmpty && product.isEmpty) 'USB device',
      '(${ids.toUpperCase()})',
    ].join(' ');
  }

  void _selectCandidate(_Candidate? candidate) {
    if (!_alive || !_idle || _session != null) return;
    if (candidate == null || !_candidates.contains(candidate)) return;
    setState(() => _candidate = candidate);
  }

  void _loadCandidates(UsbDevice device) {
    try {
      final candidates = _findCandidates(device);
      setState(() {
        _candidates = candidates;
        _candidate = candidates.firstOrNull;
        _status = candidates.isEmpty
            ? 'No interface with BULK IN and OUT endpoints.'
            : 'Select an interface and driver, then open the port.';
      });
    } catch (error, stack) {
      _report('Read USB interfaces', error, stack);
    }
  }

  Future<void> _run(
    String label,
    Future<void> Function() operation, {
    bool draining = false,
  }) async {
    if (!_alive || !_idle) return;
    final device = _device;
    final session = _session;
    final done = Completer<void>();
    setState(() {
      _action = done.future;
      _draining = draining;
      _status = '$label…';
    });
    try {
      await operation();
    } catch (error, stack) {
      _report(
        label,
        error,
        stack,
        visible: identical(_device, device) && identical(_session, session),
      );
    } finally {
      _action = null;
      _draining = false;
      if (_alive) setState(() {});
      done.complete();
    }
  }

  SerialPortConfig _configuration(_Driver driver) {
    final baud = int.tryParse(_baud.text.trim());
    if (baud == null) {
      throw const FormatException('Baud rate must be an integer');
    }
    return SerialPortConfig(
      baudRate: baud,
      dataBits: _dataBits,
      parity: _parity,
      stopBits: _stopBits,
      flowControl: driver == _Driver.cdcAcm
          ? SerialPortFlowControl.unchanged
          : _ftdiFlow,
    );
  }

  Future<void> _openPort() => _run('Open port', () async {
    final device = _device;
    final candidate = _candidate;
    final driver = _driver;
    if (device == null || candidate == null || _session != null) return;
    bool stillSelected() => _alive && identical(_device, device);

    if (Platform.isAndroid && !await _manager.hasPermission(device)) {
      if (!stillSelected()) return;
      _notice('Waiting for Android USB permission…');
      final granted = await _manager.requestPermission(device);
      if (!stillSelected()) return;
      if (!granted) {
        _notice('USB permission was not granted.');
        return;
      }
    }
    if (!stillSelected()) return;

    final connection = await _manager.openDevice(device);
    var adopted = false;
    try {
      if (!stillSelected()) return;
      if (Platform.isAndroid && device.getConfigurationCount() > 1) {
        await connection.setConfiguration(candidate.configuration);
        if (!stillSelected()) return;
      }

      _AcmControl? acm;
      if (driver == _Driver.cdcAcm) {
        final descriptors = await connection.getRawDescriptors();
        if (!stillSelected()) return;
        acm = _findAcmControl(descriptors, candidate);
      }

      final dataInterface = candidate.dataInterface;
      final controlInterface = acm?.interface;
      for (final interface in [
        if (controlInterface != null &&
            controlInterface.getId() != dataInterface.getId())
          controlInterface,
        dataInterface,
      ]) {
        final selectAlternate = _needsAlternateSetting(
          candidate.configuration,
          interface,
        );
        await connection.claimInterface(interface, force: Platform.isAndroid);
        if (!stillSelected()) return;
        if (selectAlternate) {
          await connection.setInterface(interface);
          if (!stillSelected()) return;
        }
      }

      if (Platform.isWindows) {
        final timeout = ByteData(4)
          ..setUint32(0, _readTimeout.inMilliseconds, Endian.little);
        await connection.setPipePolicy(
          dataInterface,
          candidate.input,
          UsbConstants.PIPE_TRANSFER_TIMEOUT,
          timeout.buffer.asUint8List(),
        );
        if (!stillSelected()) return;
        if (driver == _Driver.ft230x) {
          await connection.setPipePolicy(
            dataInterface,
            candidate.input,
            UsbConstants.IGNORE_SHORT_PACKETS,
            Uint8List(1),
          );
          if (!stillSelected()) return;
        }
      }

      final port = switch (driver) {
        _Driver.generic => GenericSerialPort(
          connection: connection,
          dataInterface: dataInterface,
          readEndpoint: candidate.input,
          writeEndpoint: candidate.output,
        ),
        _Driver.cdcAcm => CdcAcmSerialPort(
          connection: connection,
          controlInterface: acm!.interface,
          dataInterface: dataInterface,
          readEndpoint: candidate.input,
          writeEndpoint: candidate.output,
          acmCapabilities: acm.capabilities,
        ),
        _Driver.ft230x => Ft230xSerialPort(
          connection: connection,
          dataInterface: dataInterface,
          readEndpoint: candidate.input,
          writeEndpoint: candidate.output,
        ),
      };
      final session = _Session(
        device,
        connection,
        port,
        driver,
        acm?.capabilities ?? 0,
      );
      if (session.canConfigure) {
        await port.setConfiguration(_configuration(driver));
        if (!stillSelected()) return;
      }
      if (driver == _Driver.ft230x) {
        // Bytes received before the UART was configured may still be queued.
        await port.discardInput();
        if (!stillSelected()) return;
      }
      setState(() {
        _session = session;
        _continuingRxText = false;
        _status = session.canConfigure
            ? '${driver.label} open. Parameters applied.'
            : '${driver.label} open. UART configuration unavailable.';
      });
      adopted = true;
      session.receiver = _receive(session);
    } finally {
      if (!adopted) await _closeConnection(connection, 'Close after setup');
    }
  });

  Future<bool> _closeConnection(
    UsbDeviceConnection connection,
    String label,
  ) async {
    try {
      await connection.close();
      return true;
    } catch (error, stack) {
      _report(label, error, stack);
      return false;
    }
  }

  Future<void> _closePort({bool detached = false, bool announce = true}) async {
    final session = _session;
    if (session == null) {
      await _closing;
      return;
    }
    final action = _action;
    final abort = detached || _draining;
    final done = Completer<void>();
    _session = null;
    _closing = done.future;
    if (_alive) {
      setState(() {
        if (announce) _status = 'Closing port…';
      });
    }
    try {
      var breakCleared = true;
      if (!abort) {
        await session.receiver;
        await action;
        if (session.breakMayBeActive) {
          try {
            if (!_isDetached(session.device)) {
              await session.port.setBreak(false);
            }
          } catch (error, stack) {
            breakCleared = false;
            _report('Clear BREAK before closing', error, stack);
          }
        }
      }
      // A detached device or an unbounded drain must be closed before joining.
      final closed = await _closeConnection(session.connection, 'Close port');
      if (abort) {
        await session.receiver;
        await action;
      }
      if (announce &&
          closed &&
          breakCleared &&
          identical(_device, session.device)) {
        _notice('Port closed.');
      }
    } finally {
      _closing = null;
      if (_alive) setState(() {});
      done.complete();
    }
  }

  Future<void> _receive(_Session session) async {
    final decoded = StringBuffer();
    final decoder = const Utf8Decoder(allowMalformed: true)
        .startChunkedConversion(_TextSink(decoded.write));
    var reportedAmbiguousRead = false;
    try {
      while (_current(session) && !session.pauseInput) {
        Uint8List? bytes;
        try {
          bytes = await session.port.read(
            4096,
            timeout: Platform.isWindows ? null : _readTimeout,
          );
        } on UsbException catch (error, stack) {
          if (!_current(session)) break;
          final bulkTimeout =
              error.type == UsbErrorType.timeout &&
              error.source.startsWith('UsbDeviceConnection.bulkTransfer/');
          if (!bulkTimeout) {
            final ambiguousRead =
                Platform.isAndroid &&
                error.type == UsbErrorType.other &&
                error.source ==
                    'UsbDeviceConnection.bulkTransfer/Android/negative result' &&
                error.value < 0;
            if (!ambiguousRead) rethrow;
            if (!reportedAmbiguousRead && _idle && !session.pauseInput) {
              _report('RX polling (idle or transfer failure)', error, stack);
              reportedAmbiguousRead = true;
            }
          }
        }
        if (!_current(session) || session.pauseInput) break;
        if (bytes != null && bytes.isNotEmpty) {
          reportedAmbiguousRead = false;
          decoder.add(bytes);
          _append(decoded.toString(), bytes, received: true);
          decoded.clear();
        } else {
          await Future<void>.delayed(_pollBackoff);
        }
      }
    } catch (error, stack) {
      if (_current(session)) {
        _report('RX stopped', error, stack);
        // The receive task must finish before graceful close can finish.
        unawaited(_closePort(announce: false));
      }
    } finally {
      decoder.close();
    }
  }

  Future<void> _usePort(
    String label,
    Future<String?> Function(_Session) operation, {
    bool draining = false,
  }) async {
    final session = _session;
    if (session == null || (draining && session.breakMayBeActive)) return;
    await _run(label, () async {
      final message = await operation(session);
      if (message != null && _current(session)) _notice(message);
    }, draining: draining);
  }

  Uint8List _parseHex(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return Uint8List(0);
    final bytes = <int>[];
    final nonHex = RegExp(r'[^0-9a-fA-F]');
    for (final group in trimmed.split(RegExp(r'\s+'))) {
      if (group.length.isOdd || nonHex.hasMatch(group)) {
        throw const FormatException('Enter whole hexadecimal bytes, e.g. 0A FF');
      }
      for (var offset = 0; offset < group.length; offset += 2) {
        bytes.add(int.parse(group.substring(offset, offset + 2), radix: 16));
      }
    }
    return Uint8List.fromList(bytes);
  }

  Future<String?> _send(_Session session) async {
    final hexMode = _hexMode;
    final text = _tx.text + _lineEnding;
    final data = hexMode
        ? _parseHex(_tx.text)
        : Uint8List.fromList(utf8.encode(text));
    var sent = 0;
    try {
      while (sent < data.length && _current(session)) {
        final remaining = Uint8List.sublistView(data, sent);
        final count = await session.port.write(
          remaining,
          timeout: _writeTimeout,
        );
        if (count <= 0 || count > remaining.length) {
          return 'TX stopped at $sent/${data.length} bytes. Write returned $count.';
        }
        sent += count;
      }
    } catch (error, stack) {
      _report(
        'TX stopped at $sent/${data.length} confirmed bytes',
        error,
        stack,
        visible: _current(session),
      );
      return null;
    }
    if (_current(session) && data.isNotEmpty) {
      _append(
        hexMode ? utf8.decode(data, allowMalformed: true) : text,
        data,
        received: false,
      );
    }
    return 'Sent $sent byte(s).';
  }

  Future<String> _purgeInput(_Session session) async {
    session.pauseInput = true;
    try {
      await session.receiver;
      if (_current(session)) await session.port.discardInput();
    } finally {
      session.pauseInput = false;
      if (_current(session)) session.receiver = _receive(session);
    }
    return session.driver == _Driver.ft230x
        ? 'Buffered input discarded and device RX FIFO purged.'
        : 'Local input buffer discarded.';
  }

  Future<String> _setBreak(_Session session, bool enabled) async {
    final previous = session.breakMayBeActive;
    if (enabled) session.breakMayBeActive = true;
    try {
      await session.port.setBreak(enabled);
      session.breakMayBeActive = enabled;
    } on SerialPortException catch (error) {
      if (error.type == SerialPortErrorType.state ||
          error.type == SerialPortErrorType.unsupported) {
        session.breakMayBeActive = previous;
      }
      rethrow;
    }
    return 'BREAK ${enabled ? 'on' : 'off'}.';
  }

  Future<void> _cancel(StreamSubscription<UsbDevice>? subscription) async {
    try {
      await subscription?.cancel();
    } catch (error, stack) {
      _report('Cancel USB event subscription', error, stack);
    }
  }

  Future<void> _shutdown() {
    _stopping = true;
    return _shutdownTask ??= _finishShutdown();
  }

  Future<void> _finishShutdown() async {
    await Future.wait([
      _cancel(_attached),
      _cancel(_detached),
      _closePort(announce: false),
    ]);
    // A setup in progress owns its connection until it is published.
    await _action;
  }

  @override
  void dispose() {
    unawaited(_shutdown());
    _exitListener?.dispose();
    _baud.dispose();
    _tx.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _selectDriver(_Driver? driver) {
    if (!_alive || driver == null || !_idle || _session != null) return;
    setState(() {
      _driver = driver;
      if (driver == _Driver.ft230x) {
        if (_dataBits == SerialPortDataBits.five ||
            _dataBits == SerialPortDataBits.six) {
          _dataBits = SerialPortDataBits.eight;
        }
        if (_stopBits == SerialPortStopBits.onePointFive) {
          _stopBits = SerialPortStopBits.one;
        }
      }
    });
  }

  Widget _selector<T>(
    String label,
    T? value,
    List<DropdownMenuItem<T>> items,
    ValueChanged<T?>? onChanged, {
    String? hint,
  }) => InputDecorator(
    decoration: InputDecoration(labelText: label, enabled: onChanged != null),
    child: DropdownButtonHideUnderline(
      child: DropdownButton<T>(
        value: value,
        isExpanded: true,
        hint: hint == null ? null : Text(hint),
        items: items,
        onChanged: onChanged,
      ),
    ),
  );

  Widget _setting<T>(
    String label,
    T value,
    List<T> options,
    String Function(T) display,
    ValueChanged<T>? change, {
    double width = 132,
  }) => SizedBox(
    width: width,
    child: _selector<T>(
      label,
      value,
      [
        for (final option in options)
          DropdownMenuItem(value: option, child: Text(display(option))),
      ],
      change == null
          ? null
          : (item) {
              if (item != null) setState(() => change(item));
            },
    ),
  );

  PopupMenuItem<VoidCallback> _menuAction(
    String label,
    Future<String> Function(_Session) operation, {
    bool draining = false,
    bool enabled = true,
  }) => PopupMenuItem(
    enabled: enabled,
    value: () => unawaited(_usePort(label, operation, draining: draining)),
    child: Text(label),
  );

  PopupMenuItem<VoidCallback> _modemLines(bool rts, [bool? dtr]) {
    final dtrLabel = dtr == null ? '' : ', DTR ${_onOff(dtr)}';
    final label = 'RTS ${_onOff(rts)}$dtrLabel';
    return _menuAction(label, (session) async {
      await session.port.setControlLines(rts: rts, dtr: dtr);
      return 'Requested $label.';
    });
  }

  String _onOff(bool? value) => switch (value) {
    true => 'on',
    false => 'off',
    null => 'unknown',
  };

  List<PopupMenuEntry<VoidCallback>> _controlMenu(_Session session) => [
    if (session.driver == _Driver.ft230x) ...[
      _modemLines(true),
      _modemLines(false),
      _menuAction('Read CTS', (session) async {
        final cts = await session.port.getSignal(SerialPortInputSignal.cts);
        return 'CTS ${_onOff(cts)}.';
      }),
      _menuAction('Read UART status', (session) async {
        final status = await session.port.getLineStatus();
        return 'UART status · parity error ${_onOff(status.parityError)} · '
            'framing error ${_onOff(status.framingError)} · '
            'overrun ${_onOff(status.overrunError)} · '
            'received BREAK ${_onOff(status.breakDetected)}';
      }),
      _menuAction(
        'Drain TX',
        (session) async {
          await session.port.drain();
          return 'UART transmitter drained.';
        },
        draining: true,
        enabled: !session.breakMayBeActive,
      ),
    ],
    if (session.driver == _Driver.cdcAcm && session.canConfigure)
      for (final (rts, dtr) in [
        (true, true),
        (true, false),
        (false, true),
        (false, false),
      ])
        _modemLines(rts, dtr),
    if (session.canBreak) ...[
      _menuAction('BREAK on', (session) => _setBreak(session, true)),
      _menuAction('BREAK off', (session) => _setBreak(session, false)),
    ],
  ];

  Widget _parameterCard(_Session? session, bool canIo) {
    final cdc = _driver == _Driver.cdcAcm;
    final ftdi = _driver == _Driver.ft230x;
    final canControl =
        canIo &&
        session != null &&
        (ftdi || session.canConfigure || session.canBreak);
    final edit =
        _idle &&
        _alive &&
        _driver != _Driver.generic &&
        (session?.canConfigure ?? true);
    final dataBits = ftdi
        ? [SerialPortDataBits.seven, SerialPortDataBits.eight]
        : SerialPortDataBits.values;
    final stopBits = ftdi
        ? [SerialPortStopBits.one, SerialPortStopBits.two]
        : SerialPortStopBits.values;
    final flowControl = cdc
        ? [SerialPortFlowControl.unchanged]
        : [
            SerialPortFlowControl.none,
            SerialPortFlowControl.rtsCts,
            SerialPortFlowControl.xonXoff,
            SerialPortFlowControl.unchanged,
          ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Connection parameters'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                SizedBox(
                  width: 105,
                  child: Focus(
                    canRequestFocus: false,
                    onFocusChange: (focused) {
                      if (mounted) setState(() => _baudFocused = focused);
                    },
                    child: InputDecorator(
                      decoration: InputDecoration(
                        labelText: 'Baud rate',
                        enabled: edit,
                      ),
                      isFocused: _baudFocused && edit,
                      child: SizedBox(
                        height: kMinInteractiveDimension,
                        child: Center(
                          child: TextField(
                            controller: _baud,
                            enabled: edit,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration.collapsed(
                              hintText: '',
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                _setting<SerialPortDataBits>(
                  'Data bits',
                  _dataBits,
                  dataBits,
                  (bits) => switch (bits) {
                    SerialPortDataBits.five => '5',
                    SerialPortDataBits.six => '6',
                    SerialPortDataBits.seven => '7',
                    SerialPortDataBits.eight => '8',
                  },
                  edit ? (bits) => _dataBits = bits : null,
                  width: 92,
                ),
                _setting<SerialPortParity>(
                  'Parity',
                  _parity,
                  SerialPortParity.values,
                  (parity) => parity.name,
                  edit ? (parity) => _parity = parity : null,
                ),
                _setting<SerialPortStopBits>(
                  'Stop bits',
                  _stopBits,
                  stopBits,
                  (bits) => switch (bits) {
                    SerialPortStopBits.one => '1',
                    SerialPortStopBits.onePointFive => '1.5',
                    SerialPortStopBits.two => '2',
                  },
                  edit ? (bits) => _stopBits = bits : null,
                ),
                _setting<SerialPortFlowControl>(
                  'Flow control',
                  cdc ? SerialPortFlowControl.unchanged : _ftdiFlow,
                  flowControl,
                  (flow) => switch (flow) {
                    SerialPortFlowControl.rtsCts => 'RTS/CTS',
                    SerialPortFlowControl.xonXoff => 'XON/XOFF',
                    _ => flow.name,
                  },
                  ftdi && edit ? (flow) => _ftdiFlow = flow : null,
                ),
              ],
            ),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton(
                  onPressed: canIo && edit
                      ? () => _usePort('Set parameters', (session) async {
                          await session.port.setConfiguration(
                            _configuration(session.driver),
                          );
                          return 'Parameters applied.';
                        })
                      : null,
                  child: const Text('Set parameters'),
                ),
                PopupMenuButton<VoidCallback>(
                  enabled: canControl,
                  tooltip: 'Port controls',
                  itemBuilder: (_) =>
                      session == null ? [] : _controlMenu(session),
                  onSelected: (action) {
                    if (session != null && _current(session)) action();
                  },
                  child: Opacity(
                    opacity: canControl ? 1 : 0.38,
                    child: const Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('Port controls'),
                          Icon(Icons.arrow_drop_down),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    final canSelect = _alive && _idle && session == null && !_scanning;
    final canIo = _alive && _idle && session != null;
    return Scaffold(
      appBar: AppBar(title: const Text('USB serial terminal')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: _selector(
                      'USB device',
                      _device?.getDeviceName(),
                      [
                        for (final entry in _devices.entries)
                          DropdownMenuItem(
                            value: entry.key,
                            child: Text(
                              entry.value.label,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      canSelect ? _selectDevice : null,
                      hint: 'Select a device',
                    ),
                  ),
                  IconButton(
                    tooltip: 'Refresh devices',
                    onPressed: canSelect
                        ? () => _refresh(selectFirst: true)
                        : null,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              _selector<_Candidate>(
                'Interface',
                _candidate,
                [
                  for (final candidate in _candidates)
                    DropdownMenuItem(
                      value: candidate,
                      child: Text(
                        candidate.label,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                canSelect ? _selectCandidate : null,
                hint: 'Select a BULK interface',
              ),
              Row(
                children: [
                  Expanded(
                    child: _selector('Driver', _driver, [
                      for (final driver in _Driver.values)
                        DropdownMenuItem(
                          value: driver,
                          child: Text(driver.label),
                        ),
                    ], canSelect ? _selectDriver : null),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: session != null
                        ? () => _closePort()
                        : (canSelect && _candidate != null ? _openPort : null),
                    child: Text(
                      _closing != null
                          ? 'Closing…'
                          : (session == null ? 'Open' : 'Close'),
                    ),
                  ),
                ],
              ),
              _parameterCard(session, canIo),
              SelectableText(_status),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _tx,
                      enabled: _idle,
                      decoration: InputDecoration(
                        labelText: _hexMode
                            ? 'Hex TX (e.g. 0A FF)'
                            : 'Text TX (UTF-8)',
                      ),
                      onSubmitted: canIo
                          ? (_) => _usePort('Send', _send)
                          : null,
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 80,
                    child: DropdownButton<String>(
                      value: _lineEnding,
                      isExpanded: true,
                      items: const [
                        DropdownMenuItem(value: '', child: Text('None')),
                        DropdownMenuItem(value: '\n', child: Text('LF')),
                        DropdownMenuItem(value: '\r', child: Text('CR')),
                        DropdownMenuItem(value: '\r\n', child: Text('CRLF')),
                      ],
                      onChanged: _idle && !_hexMode
                          ? (value) {
                              if (value != null) {
                                setState(() => _lineEnding = value);
                              }
                            }
                          : null,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Send',
                    onPressed: canIo ? () => _usePort('Send', _send) : null,
                    icon: const Icon(Icons.send),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              const Divider(),
              Row(
                children: [
                  const Text('TX/RX format'),
                  const SizedBox(width: 8),
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: false, label: Text('TEXT')),
                      ButtonSegment(value: true, label: Text('HEX')),
                    ],
                    selected: {_hexMode},
                    onSelectionChanged: (mode) {
                      setState(() => _hexMode = mode.single);
                      _scrollToEnd();
                    },
                  ),
                ],
              ),
              Container(
                height: 240,
                padding: const EdgeInsets.all(8),
                color: Colors.black,
                child: SingleChildScrollView(
                  controller: _scroll,
                  child: SelectableText(
                    _hexMode ? _hexTerminal : _terminal,
                    style: const TextStyle(
                      color: Colors.greenAccent,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
              ),
              Wrap(
                children: [
                  TextButton(
                    onPressed: canIo
                        ? () => _usePort('Purge RX', _purgeInput)
                        : null,
                    child: const Text('Purge RX'),
                  ),
                  TextButton(
                    onPressed: canIo && session.driver == _Driver.ft230x
                        ? () => _usePort('Purge TX', (session) async {
                            await session.port.discardOutput();
                            return 'Device TX FIFO purged.';
                          })
                        : null,
                    child: const Text('Purge TX'),
                  ),
                  TextButton(
                    onPressed: () {
                      setState(() {
                        _terminal = '';
                        _hexTerminal = '';
                        _continuingRxText = false;
                      });
                      if (_scroll.hasClients) _scroll.jumpTo(0);
                    },
                    child: const Text('Clear'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TextSink extends StringConversionSinkBase {
  _TextSink(this.output);

  final void Function(String) output;

  @override
  void add(String str) => output(str);

  @override
  void addSlice(String str, int start, int end, bool isLast) {
    output(str.substring(start, end));
  }

  @override
  void close() {}
}

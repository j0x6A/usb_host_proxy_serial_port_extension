import 'dart:io';
import 'dart:typed_data';

import 'package:usb_host_proxy/usb_host_proxy.dart';

import 'serial_port.dart';
import 'serial_port_config.dart';
import 'serial_port_exception.dart';
import 'serial_port_line_status.dart';

part 'cdc_acm_serial_port.dart';
part 'ft230x_serial_port.dart';

void _checkBaudRate(int baudRate) {
  if (baudRate <= 0) {
    throw SerialPortException(
      'baudRate must be positive',
      type: SerialPortErrorType.argument,
      value: baudRate,
      source: 'SerialPort.setConfiguration/baudRate',
    );
  }
}

/// A serial adapter over a pair of USB BULK endpoints.
///
/// Await each [read] before starting another read or [discardInput]. Await
/// pending input discards before reading. These operations share the unread
/// input buffer.
///
/// Supply endpoint references from the `dataInterface` alternate setting in
/// the connection's active configuration. Use a new adapter for a different
/// connection or endpoint selection.
///
/// WinUSB applies the pipe's timeout policy.
/// The application must order its pipe policy changes with port transfers.
class GenericSerialPort implements SerialPort {
  /// Validates endpoint types, directions and the BULK IN maximum packet size.
  /// Invalid endpoint descriptors report [SerialPortErrorType.argument].
  GenericSerialPort({
    required UsbDeviceConnection connection,
    required UsbInterface dataInterface,
    required UsbEndpoint readEndpoint,
    required UsbEndpoint writeEndpoint,
  }) : _connection = connection,
       _dataInterface = dataInterface,
       _readEndpoint = readEndpoint,
       _writeEndpoint = writeEndpoint {
    _validateEndpoint(readEndpoint, UsbConstants.USB_DIR_IN, 'readEndpoint');
    _validateEndpoint(writeEndpoint, UsbConstants.USB_DIR_OUT, 'writeEndpoint');
    _inputPacketSize = readEndpoint.getMaxPacketSize();
    if (_inputPacketSize <= 0) {
      throw SerialPortException(
        'BULK IN maximum packet size must be positive',
        type: SerialPortErrorType.argument,
        value: _inputPacketSize,
        source: 'GenericSerialPort/readEndpoint/maxPacketSize',
      );
    }
  }

  static const _controlTimeoutMs = 1000;

  final UsbDeviceConnection _connection;
  final UsbInterface _dataInterface;
  final UsbEndpoint _readEndpoint;
  final UsbEndpoint _writeEndpoint;
  late final int _inputPacketSize;
  Uint8List? _unread;

  static void _validateEndpoint(UsbEndpoint endpoint, int direction, String name) {
    final type = endpoint.getType();
    if (type != UsbConstants.USB_ENDPOINT_XFER_BULK) {
      throw SerialPortException(
        'Expected a BULK endpoint',
        type: SerialPortErrorType.argument,
        value: type,
        source: 'GenericSerialPort/$name/type',
      );
    }
    final actualDirection = endpoint.getDirection();
    if (actualDirection != direction) {
      throw SerialPortException(
        'Expected a BULK endpoint with direction $direction',
        type: SerialPortErrorType.argument,
        value: actualDirection,
        source: 'GenericSerialPort/$name/direction',
      );
    }
  }

  Future<void> _controlTransfer(
    int requestType, int request, int value, int index, Uint8List? data, {
    required UsbInterface interface,
  }) async {
    final count = await _connection.controlTransfer(
      requestType,
      request,
      value,
      index,
      data,
      timeout: _controlTimeoutMs,
      winUsbInterface: Platform.isWindows ? interface : null,
    );
    final expected = data?.length ?? 0;
    if (count != expected) {
      throw SerialPortException(
        'USB control transfer returned $count bytes, expected $expected',
        type: SerialPortErrorType.protocol,
        value: count,
        source: 'controlTransfer/0x${request.toRadixString(16)}/byte count',
      );
    }
  }

  static int _bulkTimeoutMs(Duration? timeout, String operation) {
    if (timeout == null || timeout == Duration.zero) return 0;
    if (timeout.isNegative) {
      throw SerialPortException(
        'timeout must be nonnegative',
        type: SerialPortErrorType.argument,
        value: timeout.inMicroseconds,
        source: '$operation/timeout in microseconds',
      );
    }
    final milliseconds = timeout.inMilliseconds;
    return milliseconds == 0 ? 1 : milliseconds;
  }

  @override
  Future<Uint8List> read(int maxBytes, {Duration? timeout}) async {
    const operation = 'GenericSerialPort.read';
    if (maxBytes <= 0) {
      throw SerialPortException(
        'maxBytes must be positive',
        type: SerialPortErrorType.argument,
        value: maxBytes,
        source: '$operation/maxBytes',
      );
    }
    final timeoutMs = _bulkTimeoutMs(timeout, operation);
    if (_unread != null) return _takeBufferedInput(maxBytes);
    if (Platform.isWindows && _requiresShortPacketTermination) {
      await _requireShortPacketTermination();
    }
    // The device may send a whole packet even for a one-byte application read.
    final packet = Uint8List(_inputPacketSize);
    final count = await _connection.bulkTransfer(
      _readEndpoint,
      packet,
      timeout: timeoutMs,
    );
    if (count < 0 || count > packet.length) {
      throw SerialPortException(
        'USB BULK IN returned $count bytes for a ${packet.length}-byte buffer',
        type: SerialPortErrorType.protocol,
        value: count,
        source: '$operation/bulkTransfer/byte count',
      );
    }
    final offset = count == 0 ? 0 : _payloadOffset(count);
    if (offset == count) return Uint8List(0);
    _unread = Uint8List.sublistView(packet, offset, count);
    return _takeBufferedInput(maxBytes);
  }

  bool get _requiresShortPacketTermination => false;

  int _payloadOffset(int count) => 0;

  Uint8List _takeBufferedInput(int maxBytes) {
    final unread = _unread!;
    final count = maxBytes < unread.length ? maxBytes : unread.length;
    _unread = count == unread.length ? null : Uint8List.sublistView(unread, count);
    return Uint8List.fromList(Uint8List.sublistView(unread, 0, count));
  }

  void _discardBufferedInput() => _unread = null;

  @override
  Future<int> write(Uint8List data, {Duration? timeout}) async {
    final timeoutMs = _bulkTimeoutMs(timeout, 'GenericSerialPort.write');
    if (data.isEmpty) return 0;
    return _connection.bulkTransfer(_writeEndpoint, data, timeout: timeoutMs);
  }

  Future<void> _requireShortPacketTermination() async {
    const source = 'GenericSerialPort.read/WinUSB/IGNORE_SHORT_PACKETS';
    final bytes = await _connection.getPipePolicy(
      _dataInterface,
      _readEndpoint,
      UsbConstants.IGNORE_SHORT_PACKETS,
    );
    if (bytes.length != 1) {
      throw SerialPortException(
        'Expected one byte for the WinUSB IGNORE_SHORT_PACKETS policy',
        type: SerialPortErrorType.protocol,
        value: bytes.length,
        source: '$source/byte count',
      );
    }
    // Ignoring short packets can combine their bytes within a one-packet request.
    if (bytes[0] != 0) {
      throw SerialPortException(
        'BULK input requires IGNORE_SHORT_PACKETS to be disabled',
        type: SerialPortErrorType.state,
        value: bytes[0],
        source: '$source/value',
      );
    }
  }

  @override
  Future<void> setConfiguration(SerialPortConfig configuration) async {
    _checkBaudRate(configuration.baudRate);
    return _unsupported(
      'Setting UART configuration',
      'GenericSerialPort.setConfiguration',
    );
  }

  Future<T> _unsupported<T>(String feature, String source) async =>
      throw SerialPortException(
        '$feature is unavailable',
        type: SerialPortErrorType.unsupported,
        source: source,
      );

  @override
  Future<void> drain() =>
      _unsupported('UART transmitter drain', 'GenericSerialPort.drain');

  @override
  Future<void> discardInput() async {
    _discardBufferedInput();
  }

  @override
  Future<void> discardOutput() =>
      _unsupported('Output purge', 'GenericSerialPort.discardOutput');

  @override
  Future<bool> getSignal(SerialPortInputSignal signal) =>
      _unsupported(
        '${signal.name.toUpperCase()} readback',
        'GenericSerialPort.getSignal/signal',
      );

  @override
  Future<SerialPortLineStatus> getLineStatus() =>
      _unsupported('UART line status', 'GenericSerialPort.getLineStatus');

  @override
  Future<void> setControlLines({bool? rts, bool? dtr}) async {
    if (rts != null || dtr != null) {
      throw const SerialPortException(
        'Setting control lines is unavailable',
        type: SerialPortErrorType.unsupported,
        source: 'GenericSerialPort.setControlLines',
      );
    }
  }

  @override
  Future<void> setBreak(bool enabled) =>
      _unsupported('Sending BREAK', 'GenericSerialPort.setBreak');
}

part of 'generic_serial_port.dart';

/// FTDI FT230X UART using the application's USB connection.
///
/// Use [discardInput] and [discardOutput] to purge the FTDI FIFOs explicitly.
/// Apply a configuration on this adapter before using [setBreak], which shares
/// the framing command. An attempt to change BREAK while framing is unknown
/// reports [SerialPortErrorType.state]. The first framing command of a new
/// adapter requests BREAK off.
/// Await any pending [setConfiguration] or [setBreak] before starting another
/// of these calls. Both use the same framing and BREAK state.
///
/// On WinUSB, disable `IGNORE_SHORT_PACKETS` on the BULK IN pipe so the driver
/// can identify each packet's status bytes. A read that needs a USB transfer
/// while this policy is enabled reports [SerialPortErrorType.state].
class Ft230xSerialPort extends GenericSerialPort {
  Ft230xSerialPort({
    required super.connection,
    required super.dataInterface,
    required super.readEndpoint,
    required super.writeEndpoint,
  }) {
    _channel = _dataInterface.getId() + 1;
  }

  // FTDI AN_120 and Linux drivers/usb/serial/ftdi_sio.{c,h}.
  static const _vendorOut = 0x40;
  static const _vendorIn = 0xc0;
  static const _reset = 0x00;
  static const _modemControl = 0x01;
  static const _flowControl = 0x02;
  static const _baudRate = 0x03;
  static const _dataFormat = 0x04;
  static const _modemStatus = 0x05;
  static const _breakBit = 1 << 14;
  static const _transmitterEmpty = 1 << 6;
  static const _fractionCodes = [0, 3, 2, 4, 1, 5, 6, 7];

  late final int _channel;
  // BREAK and UART framing share one command. A failed transfer can leave
  // the changed part unknown while the other part remains known.
  int? _framing;
  bool? _breakEnabled = false;

  @override
  Future<void> setConfiguration(SerialPortConfig configuration) async {
    final baudRate = configuration.baudRate;
    _checkBaudRate(baudRate);
    final framing = _encodeFraming(configuration);
    final flowControl = configuration.flowControl;
    final flow = switch (flowControl) {
      SerialPortFlowControl.none => 0x0000,
      SerialPortFlowControl.rtsCts => 0x0100,
      SerialPortFlowControl.xonXoff => 0x0400,
      SerialPortFlowControl.dsrDtr =>
        throw const SerialPortException(
          'FT230X does not support DSR/DTR flow control',
          type: SerialPortErrorType.unsupported,
          source: 'Ft230xSerialPort.setConfiguration/flowControl',
        ),
      SerialPortFlowControl.unchanged => null,
    };
    final divisor = _encodeBaudRate(baudRate);
    final breakEnabled = _breakEnabled;
    if (breakEnabled == null) {
      throw const SerialPortException(
        'Set FT230X BREAK first to restore its known state',
        type: SerialPortErrorType.state,
        source: 'Ft230xSerialPort.setConfiguration/BREAK state',
      );
    }
    // FT-X uses wIndex bit 0 for the upper divisor bit, without a channel.
    await _command(_baudRate, divisor & 0xffff, index: divisor >> 16);
    if (framing != _framing) _framing = null;
    await _command(_dataFormat, framing | (breakEnabled ? _breakBit : 0));
    _framing = framing;
    if (flow != null) {
      await _command(
        _flowControl,
        flowControl == SerialPortFlowControl.xonXoff ? 0x1311 : 0,
        index: flow | _channel,
      );
    }
  }

  static int _encodeFraming(SerialPortConfig configuration) {
    final dataBits = switch (configuration.dataBits) {
      SerialPortDataBits.seven => 7,
      SerialPortDataBits.eight => 8,
      _ => throw const SerialPortException(
        'FT230X supports only 7 or 8 data bits',
        type: SerialPortErrorType.unsupported,
        source: 'Ft230xSerialPort.setConfiguration/dataBits',
      ),
    };
    final parity = switch (configuration.parity) {
      SerialPortParity.none => 0x0000,
      SerialPortParity.odd => 0x0100,
      SerialPortParity.even => 0x0200,
      SerialPortParity.mark => 0x0300,
      SerialPortParity.space => 0x0400,
    };
    final stopBits = switch (configuration.stopBits) {
      SerialPortStopBits.one => 0,
      SerialPortStopBits.two => 0x1000,
      SerialPortStopBits.onePointFive =>
        throw const SerialPortException(
          'FT230X does not support 1.5 stop bits',
          type: SerialPortErrorType.unsupported,
          source: 'Ft230xSerialPort.setConfiguration/stopBits',
        ),
    };
    return dataBits | parity | stopBits;
  }

  static int _encodeBaudRate(int baudRate) {
    const source = 'Ft230xSerialPort.setConfiguration/baudRate';
    if (baudRate < 183 || baudRate > 3000000) {
      throw SerialPortException(
        'FT230X supports baud rates from 183 to 3000000',
        type: SerialPortErrorType.unsupported,
        value: baudRate,
        source: source,
      );
    }
    // 48 MHz / 16 clock with a divisor in eighths. AN_120 allows 3% error.
    const clockTimesEight = 24000000;
    var divisor8 = (clockTimesEight + baudRate ~/ 2) ~/ baudRate;
    if (divisor8 > 0x1ffff) divisor8 = 0x1ffff;
    // At the boundary near 1.5 Mbaud, the next larger divisor can fit the
    // tolerance even when rounding the divisor selects the smaller one.
    if (divisor8 >= 16 && divisor8 < 0x1ffff &&
        !_withinBaudTolerance(baudRate, divisor8)) {
      divisor8++;
    }
    if ((divisor8 < 16 && divisor8 != 8 && divisor8 != 12) ||
        !_withinBaudTolerance(baudRate, divisor8)) {
      throw SerialPortException(
        'FT230X cannot represent $baudRate baud within 3%',
        type: SerialPortErrorType.unsupported,
        value: baudRate,
        source: source,
      );
    }
    if (divisor8 == 8) return 0;
    if (divisor8 == 12) return 1;
    return (divisor8 >> 3) | (_fractionCodes[divisor8 & 7] << 14);
  }

  static bool _withinBaudTolerance(int baudRate, int divisor8) {
    final requested = baudRate * divisor8;
    return (24000000 - requested).abs() * 100 <= requested * 3;
  }

  /// Requests a manual RTS value. The device may ignore it during RTS/CTS
  /// handshaking. Leave [dtr] null because FT230X has no DTR output.
  @override
  Future<void> setControlLines({bool? rts, bool? dtr}) async {
    if (dtr != null) {
      throw const SerialPortException(
        'FT230X has no DTR output',
        type: SerialPortErrorType.unsupported,
        source: 'Ft230xSerialPort.setControlLines/dtr',
      );
    }
    if (rts != null) await _command(_modemControl, rts ? 0x0202 : 0x0200);
  }

  @override
  Future<void> setBreak(bool enabled) async {
    final framing = _framing;
    if (framing == null) {
      throw const SerialPortException(
        'Configure FT230X framing before changing BREAK',
        type: SerialPortErrorType.state,
        source: 'Ft230xSerialPort.setBreak/framing state',
      );
    }
    // The device may apply the request even if the transfer fails.
    if (_breakEnabled != enabled) _breakEnabled = null;
    await _command(_dataFormat, framing | (enabled ? _breakBit : 0));
    _breakEnabled = enabled;
  }

  @override
  Future<bool> getSignal(SerialPortInputSignal signal) async {
    if (signal != SerialPortInputSignal.cts) {
      throw SerialPortException(
        'FT230X has no ${signal.name.toUpperCase()} pin',
        type: SerialPortErrorType.unsupported,
        source: 'Ft230xSerialPort.getSignal/signal',
      );
    }
    final status = await _readStatus();
    return (status[0] & 0x10) != 0;
  }

  @override
  Future<SerialPortLineStatus> getLineStatus() async {
    final status = (await _readStatus())[1];
    return SerialPortLineStatus(
      parityError: (status & 0x04) != 0,
      framingError: (status & 0x08) != 0,
      overrunError: (status & 0x02) != 0,
      breakDetected: (status & 0x10) != 0,
    );
  }

  @override
  Future<void> drain() async {
    while (true) {
      final status = await _readStatus();
      if ((status[1] & _transmitterEmpty) != 0) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  // libftdi SIO_TCIFLUSH / SIO_TCOFLUSH use the host's directions.
  @override
  Future<void> discardInput() async {
    _discardBufferedInput();
    await _command(_reset, 2);
  }

  @override
  Future<void> discardOutput() => _command(_reset, 1);

  @override
  bool get _requiresShortPacketTermination => true;

  @override
  int _payloadOffset(int count) {
    if (count < 2) {
      throw SerialPortException(
        'FT230X returned an incomplete status header',
        type: SerialPortErrorType.protocol,
        value: count,
        source: 'Ft230xSerialPort.read/status header byte count',
      );
    }
    return 2;
  }

  Future<void> _command(int request, int value, {int? index}) =>
      _controlTransfer(
        _vendorOut,
        request,
        value,
        index ?? _channel,
        null,
        interface: _dataInterface,
      );

  Future<Uint8List> _readStatus() async {
    final status = Uint8List(2);
    await _controlTransfer(
      _vendorIn,
      _modemStatus,
      0,
      _channel,
      status,
      interface: _dataInterface,
    );
    return status;
  }
}

part of 'generic_serial_port.dart';

/// A USB CDC Abstract Control Model port.
///
/// The application prepares both the control and data interfaces for this
/// port. Supply those descriptors and the `bmCapabilities` byte from the
/// Abstract Control Management functional descriptor.
///
/// Standard ACM has no hardware RTS/DTR readback, flow control request, or
/// transmitter drain request. UART state notifications are not exposed as
/// on-demand status readbacks.
///
/// Use [SerialPortFlowControl.unchanged] to configure line coding. Configuration
/// completes when the device acknowledges `SET_LINE_CODING`.
class CdcAcmSerialPort extends GenericSerialPort {
  /// [acmCapabilities] must fit in an unsigned byte.
  CdcAcmSerialPort({
    required super.connection,
    required UsbInterface controlInterface,
    required super.dataInterface,
    required super.readEndpoint,
    required super.writeEndpoint,
    required int acmCapabilities,
  }) : _acmControlInterface = controlInterface,
       _acmCapabilities = _validateCapabilities(acmCapabilities) {
    _controlInterfaceId = controlInterface.getId();
  }

  // USB CDC PSTN subclass 1.2, sections 5.3.2 and 6.3.10–13.
  static const _lineCodingCapability = 1 << 1;
  static const _sendBreakCapability = 1 << 2;
  static const _setLineCoding = 0x20;
  static const _setControlLineState = 0x22;
  static const _sendBreak = 0x23;
  static const _dtrBit = 1;
  static const _rtsBit = 1 << 1;

  final UsbInterface _acmControlInterface;
  final int _acmCapabilities;
  late final int _controlInterfaceId;

  static int _validateCapabilities(int acmCapabilities) {
    if (acmCapabilities < 0 || acmCapabilities > 0xff) {
      throw SerialPortException(
        'acmCapabilities must be between 0 and 255',
        type: SerialPortErrorType.argument,
        value: acmCapabilities,
        source: 'CdcAcmSerialPort/acmCapabilities',
      );
    }
    return acmCapabilities;
  }

  @override
  Future<void> setConfiguration(SerialPortConfig configuration) async {
    const operation = 'CdcAcmSerialPort.setConfiguration';
    final baudRate = configuration.baudRate;
    _checkBaudRate(baudRate);
    _requireLineCoding(operation);
    if (baudRate > 0xffffffff) {
      throw SerialPortException(
        'CDC ACM baud rate must fit in 32 bits',
        type: SerialPortErrorType.unsupported,
        value: baudRate,
        source: '$operation/baudRate',
      );
    }
    if (configuration.flowControl != SerialPortFlowControl.unchanged) {
      throw const SerialPortException(
        'CDC ACM requires SerialPortFlowControl.unchanged',
        type: SerialPortErrorType.unsupported,
        source: '$operation/flowControl',
      );
    }

    final lineCoding = ByteData(7);
    lineCoding.setUint32(0, baudRate, Endian.little);
    lineCoding.setUint8(4, switch (configuration.stopBits) {
      SerialPortStopBits.one => 0,
      SerialPortStopBits.onePointFive => 1,
      SerialPortStopBits.two => 2,
    });
    lineCoding.setUint8(5, switch (configuration.parity) {
      SerialPortParity.none => 0,
      SerialPortParity.odd => 1,
      SerialPortParity.even => 2,
      SerialPortParity.mark => 3,
      SerialPortParity.space => 4,
    });
    lineCoding.setUint8(6, switch (configuration.dataBits) {
      SerialPortDataBits.five => 5,
      SerialPortDataBits.six => 6,
      SerialPortDataBits.seven => 7,
      SerialPortDataBits.eight => 8,
    });
    await _acmRequest(_setLineCoding, 0, data: lineCoding.buffer.asUint8List());
  }

  /// Supply both values to update the shared CDC ACM control line mask.
  /// A device in full-duplex mode may ignore the RTS bit.
  @override
  Future<void> setControlLines({bool? rts, bool? dtr}) async {
    const operation = 'CdcAcmSerialPort.setControlLines';
    if (rts == null && dtr == null) return;
    if (rts == null || dtr == null) {
      throw const SerialPortException(
        'CDC ACM requires both RTS and DTR for an update',
        type: SerialPortErrorType.unsupported,
        source: '$operation/rts and dtr',
      );
    }
    _requireLineCoding(operation);
    final lines = (rts ? _rtsBit : 0) | (dtr ? _dtrBit : 0);
    await _acmRequest(_setControlLineState, lines);
  }

  @override
  Future<void> setBreak(bool enabled) async {
    if ((_acmCapabilities & _sendBreakCapability) == 0) {
      throw SerialPortException(
        'This CDC ACM interface does not support BREAK',
        type: SerialPortErrorType.unsupported,
        value: _acmCapabilities,
        source: 'CdcAcmSerialPort.setBreak/acmCapabilities',
      );
    }
    await _acmRequest(_sendBreak, enabled ? 0xffff : 0);
  }

  void _requireLineCoding(String operation) {
    if ((_acmCapabilities & _lineCodingCapability) == 0) {
      throw SerialPortException(
        'This CDC ACM interface does not support line coding or control lines',
        type: SerialPortErrorType.unsupported,
        value: _acmCapabilities,
        source: '$operation/acmCapabilities',
      );
    }
  }

  Future<void> _acmRequest(
    int request,
    int value, {
    Uint8List? data,
  }) => _controlTransfer(
    0x21,
    request,
    value,
    _controlInterfaceId,
    data,
    interface: _acmControlInterface,
  );
}

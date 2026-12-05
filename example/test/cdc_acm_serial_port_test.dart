import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:usb_host_proxy/usb_host_proxy.dart';
import 'package:usb_host_proxy_serial_port_extension/usb_host_proxy_serial_port_extension.dart';

import 'usb_fakes.dart';

void main() {
  late FakeConnection connection;

  SerialPort openPort({int capabilities = 0x06}) => CdcAcmSerialPort(
    connection: connection,
    controlInterface: controlInterface,
    dataInterface: dataInterface,
    readEndpoint: bulkIn,
    writeEndpoint: bulkOut,
    acmCapabilities: capabilities,
  );

  setUp(() => connection = FakeConnection());

  test('ACM capabilities must fit an unsigned byte', () {
    for (final capabilities in [-1, 0x100]) {
      expect(
        () => openPort(capabilities: capabilities),
        throwsSerial(
          SerialPortErrorType.argument,
          'CdcAcmSerialPort/acmCapabilities',
          value: capabilities,
        ),
      );
    }
    openPort(capabilities: 0);
    openPort(capabilities: 0xff);
    connection.expectNoCalls();
  });

  test('line coding and control lines require the line-coding bit', () async {
    const capabilities = 0x04;
    final port = openPort(capabilities: capabilities);
    await expectLater(
      port.setConfiguration(serialConfig()),
      throwsSerial(
        SerialPortErrorType.unsupported,
        'CdcAcmSerialPort.setConfiguration/acmCapabilities',
        value: capabilities,
      ),
    );
    await expectLater(
      port.setControlLines(rts: false, dtr: false),
      throwsSerial(
        SerialPortErrorType.unsupported,
        'CdcAcmSerialPort.setControlLines/acmCapabilities',
        value: capabilities,
      ),
    );
    await port.setControlLines();
    connection.expectNoCalls();
  });

  test('encodes all framing values and unsigned little-endian baud', () async {
    final port = openPort(capabilities: 0x02);
    final cases = [
      (serialConfig(baudRate: 1), [0x01, 0x00, 0x00, 0x00, 0, 0, 8]),
      (
        serialConfig(
          baudRate: 0x12345678,
          dataBits: SerialPortDataBits.five,
          parity: SerialPortParity.odd,
          stopBits: SerialPortStopBits.onePointFive,
        ),
        [0x78, 0x56, 0x34, 0x12, 1, 1, 5],
      ),
      (
        serialConfig(
          baudRate: 0xffffffff,
          dataBits: SerialPortDataBits.six,
          parity: SerialPortParity.even,
          stopBits: SerialPortStopBits.two,
        ),
        [0xff, 0xff, 0xff, 0xff, 2, 2, 6],
      ),
      (
        serialConfig(
          dataBits: SerialPortDataBits.seven,
          parity: SerialPortParity.mark,
        ),
        [0x00, 0xc2, 0x01, 0x00, 0, 3, 7],
      ),
      (
        serialConfig(parity: SerialPortParity.space),
        [0x00, 0xc2, 0x01, 0x00, 0, 4, 8],
      ),
    ];

    for (final (configuration, bytes) in cases) {
      connection.controlReplies.add((_) => 7);
      await port.setConfiguration(configuration);
      _expectAcmRequest(connection.controlCalls.last, 0x20, 0, data: bytes);
    }
    expect(connection.controlCalls, hasLength(cases.length));
  });

  test(
    'rejects overflow and all explicit flow-control modes before I/O',
    () async {
      final port = openPort();
      const overflow = 0x100000000;
      await expectLater(
        port.setConfiguration(serialConfig(baudRate: overflow)),
        throwsSerial(
          SerialPortErrorType.unsupported,
          'CdcAcmSerialPort.setConfiguration/baudRate',
          value: overflow,
        ),
      );
      for (final mode in SerialPortFlowControl.values) {
        if (mode == SerialPortFlowControl.unchanged) continue;
        await expectLater(
          port.setConfiguration(serialConfig(flowControl: mode)),
          throwsSerial(
            SerialPortErrorType.unsupported,
            'CdcAcmSerialPort.setConfiguration/flowControl',
          ),
        );
      }
      connection.expectNoCalls();
    },
  );

  test('line configuration waits for the full acknowledgement', () async {
    final port = openPort();
    final entered = Completer<void>();
    final reply = Completer<int>();
    connection.controlReplies.add((_) {
      entered.complete();
      return reply.future;
    });
    var finished = false;
    final operation = port.setConfiguration(serialConfig()).then((_) {
      finished = true;
    });
    await entered.future;
    await Future<void>.delayed(Duration.zero);
    expect(finished, isFalse);
    reply.complete(7);
    await operation;
    expect(connection.controlCalls, hasLength(1));
  });

  test(
    'rejects incorrect control counts for data and zero-length requests',
    () async {
      final port = openPort();
      for (final count in [6, 8]) {
        connection.controlReplies.add((_) => count);
        await expectLater(
          port.setConfiguration(serialConfig()),
          throwsSerial(
            SerialPortErrorType.protocol,
            'controlTransfer/0x20/byte count',
            value: count,
          ),
        );
      }
      connection.controlReplies.add((_) => 1);
      await expectLater(
        port.setControlLines(rts: true, dtr: false),
        throwsSerial(
          SerialPortErrorType.protocol,
          'controlTransfer/0x22/byte count',
          value: 1,
        ),
      );
      expect(connection.controlCalls.map((call) => call.request), [
        0x20,
        0x20,
        0x22,
      ]);
    },
  );

  test('requires both control lines and encodes all four masks', () async {
    final port = openPort(capabilities: 0x02);
    for (final (rts, dtr) in [(true, null), (null, false)]) {
      await expectLater(
        port.setControlLines(rts: rts, dtr: dtr),
        throwsSerial(
          SerialPortErrorType.unsupported,
          'CdcAcmSerialPort.setControlLines/rts and dtr',
        ),
      );
    }
    connection.expectNoCalls();

    for (final (rts, dtr, mask) in [
      (false, false, 0),
      (false, true, 1),
      (true, false, 2),
      (true, true, 3),
    ]) {
      connection.controlReplies.add((_) => 0);
      await port.setControlLines(rts: rts, dtr: dtr);
      _expectAcmRequest(connection.controlCalls.last, 0x22, mask);
    }
    expect(connection.controlCalls, hasLength(4));
  });

  test(
    'BREAK has its own capability and encodes indefinite on and off',
    () async {
      final withoutBreak = openPort(capabilities: 0x02);
      for (final enabled in [true, false]) {
        await expectLater(
          withoutBreak.setBreak(enabled),
          throwsSerial(
            SerialPortErrorType.unsupported,
            'CdcAcmSerialPort.setBreak/acmCapabilities',
            value: 0x02,
          ),
        );
      }
      connection.expectNoCalls();

      final withBreak = openPort(capabilities: 0x04);
      connection.controlReplies.addAll([(_) => 0, (_) => 0]);
      await withBreak.setBreak(true);
      await withBreak.setBreak(false);
      expect(connection.controlCalls, hasLength(2));
      _expectAcmRequest(connection.controlCalls[0], 0x23, 0xffff);
      _expectAcmRequest(connection.controlCalls[1], 0x23, 0);
    },
  );

  test('BREAK awaits a pending USB reply and propagates its failure', () async {
    final port = openPort();
    const failure = UsbException(
      'control failed',
      type: UsbErrorType.other,
      source: 'test/USB',
    );
    final reply = Completer<int>();
    connection.controlReplies.add((_) => reply.future);
    var finished = false;
    final operation = port.setBreak(true).then((_) {
      finished = true;
    });
    await Future<void>.delayed(Duration.zero);
    expect(finished, isFalse);
    _expectAcmRequest(connection.controlCalls.single, 0x23, 0xffff);

    final failed = expectLater(operation, throwsA(same(failure)));
    reply.completeError(failure);
    await failed;

    connection.controlReplies.add((_) => 0);
    await port.setBreak(false);
    expect(connection.controlCalls, hasLength(2));
    _expectAcmRequest(connection.controlCalls.last, 0x23, 0);
  });
}

void _expectAcmRequest(
  ControlCall call,
  int request,
  int value, {
  List<int>? data,
}) => expectControl(
  call,
  requestType: 0x21,
  request: request,
  value: value,
  index: 7,
  interface: controlInterface,
  data: data,
);

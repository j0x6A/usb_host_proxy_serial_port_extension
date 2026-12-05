import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:usb_host_proxy/usb_host_proxy.dart';
import 'package:usb_host_proxy_serial_port_extension/usb_host_proxy_serial_port_extension.dart';

import 'usb_fakes.dart';

const _usbFailure = UsbException(
  'control failed',
  type: UsbErrorType.other,
  source: 'test/USB',
);

void main() {
  late FakeConnection connection;
  late SerialPort port;

  void acknowledgeCommands(int count) {
    for (var i = 0; i < count; i++) {
      connection.controlReplies.add((_) => 0);
    }
  }

  Future<void> configureDefault() async {
    acknowledgeCommands(2);
    await port.setConfiguration(serialConfig());
  }

  setUp(() {
    connection = FakeConnection();
    port = Ft230xSerialPort(
      connection: connection,
      dataInterface: dataInterface,
      readEndpoint: bulkIn,
      writeEndpoint: bulkOut,
    );
  });

  group('configuration', () {
    for (final (baud, value, index) in [
      (3000000, 0x0000, 0), // Divisor 0, special encoding.
      (2000000, 0x0001, 0), // Divisor 1, special encoding.
      (115200, 0x001a, 0), // Fraction code 0.
      (38400, 0xc04e, 0), // Divisor 78.125, fraction code 3.
      (9600, 0x4138, 0), // Divisor 312.5, fraction code 1.
      (14400, 0x00d0, 1), // Divisor 208.375, fraction code 4.
      (1142857, 0x4002, 1), // Divisor 2.625, fraction code 5.
      (800000, 0x8003, 1), // Divisor 3.75, fraction code 6.
      (923077, 0x8003, 0),
      (183, 0xffff, 1),
      // The rounded divisor 16 misses tolerance, but 17 is acceptable.
      (1455000, 0xc002, 0),
    ]) {
      test('encodes the FT-X divisor for $baud baud', () async {
        acknowledgeCommands(2);
        await port.setConfiguration(serialConfig(baudRate: baud));

        expect(connection.controlCalls, hasLength(2));
        _expectCommand(connection.controlCalls[0], 0x03, value, index: index);
        _expectCommand(connection.controlCalls[1], 0x04, 0x0008);
      });
    }

    test(
      'rejects out-of-range and unrepresentable baud rates before I/O',
      () async {
        for (final baud in [182, 3000001, 2500000, 1456000]) {
          await expectLater(
            port.setConfiguration(serialConfig(baudRate: baud)),
            throwsSerial(
              SerialPortErrorType.unsupported,
              'Ft230xSerialPort.setConfiguration/baudRate',
              value: baud,
            ),
          );
        }
        connection.expectNoCalls();
      },
    );

    test('encodes framing and all supported flow-control modes', () async {
      for (final (configuration, framing, flowValue, flowIndex) in [
        (serialConfig(), 0x0008, null, null),
        (
          serialConfig(
            dataBits: SerialPortDataBits.seven,
            parity: SerialPortParity.odd,
            stopBits: SerialPortStopBits.two,
            flowControl: SerialPortFlowControl.none,
          ),
          0x1107,
          0,
          0x0004,
        ),
        (
          serialConfig(
            parity: SerialPortParity.even,
            flowControl: SerialPortFlowControl.rtsCts,
          ),
          0x0208,
          0,
          0x0104,
        ),
        (
          serialConfig(
            parity: SerialPortParity.mark,
            flowControl: SerialPortFlowControl.xonXoff,
          ),
          0x0308,
          0x1311,
          0x0404,
        ),
        (serialConfig(parity: SerialPortParity.space), 0x0408, null, null),
      ]) {
        connection.controlCalls.clear();
        acknowledgeCommands(flowValue == null ? 2 : 3);
        await port.setConfiguration(configuration);

        final calls = connection.controlCalls;
        expect(calls, hasLength(flowValue == null ? 2 : 3));
        _expectCommand(calls[0], 0x03, 0x001a, index: 0);
        _expectCommand(calls[1], 0x04, framing);
        if (flowValue != null) {
          _expectCommand(calls[2], 0x02, flowValue, index: flowIndex!);
        }
      }
    });

    test('rejects unsupported framing and DSR/DTR before I/O', () async {
      for (final (configuration, field) in [
        (serialConfig(dataBits: SerialPortDataBits.five), 'dataBits'),
        (serialConfig(dataBits: SerialPortDataBits.six), 'dataBits'),
        (serialConfig(stopBits: SerialPortStopBits.onePointFive), 'stopBits'),
        (
          serialConfig(flowControl: SerialPortFlowControl.dsrDtr),
          'flowControl',
        ),
      ]) {
        await expectLater(
          port.setConfiguration(configuration),
          throwsSerial(
            SerialPortErrorType.unsupported,
            'Ft230xSerialPort.setConfiguration/$field',
          ),
        );
      }
      connection.expectNoCalls();
    });

    test(
      'awaits each configuration acknowledgement before continuing',
      () async {
        final baud = Completer<int>();
        final framing = Completer<int>();
        final flow = Completer<int>();
        connection.controlReplies.addAll([
          (_) => baud.future,
          (_) => framing.future,
          (_) => flow.future,
        ]);
        var finished = false;
        final operation = port
            .setConfiguration(
              serialConfig(flowControl: SerialPortFlowControl.rtsCts),
            )
            .then((_) => finished = true);

        await Future<void>.delayed(Duration.zero);
        expect(connection.controlCalls.map((call) => call.request), [0x03]);
        baud.complete(0);
        await Future<void>.delayed(Duration.zero);
        expect(connection.controlCalls.map((call) => call.request), [
          0x03,
          0x04,
        ]);
        framing.complete(0);
        await Future<void>.delayed(Duration.zero);
        expect(connection.controlCalls.map((call) => call.request), [
          0x03,
          0x04,
          0x02,
        ]);
        expect(finished, isFalse);
        flow.complete(0);
        await operation;
        expect(finished, isTrue);
      },
    );
  });

  group('framing and BREAK state', () {
    final sevenBits = serialConfig(dataBits: SerialPortDataBits.seven);

    test(
      'keeps framing, BREAK and channel selection local to each port',
      () async {
        await configureDefault();
        acknowledgeCommands(5);
        await port.setBreak(true);

        const secondInterface = FakeInterface(0);
        final secondConnection = FakeConnection();
        final second = Ft230xSerialPort(
          connection: secondConnection,
          dataInterface: secondInterface,
          readEndpoint: bulkIn,
          writeEndpoint: bulkOut,
        );
        await expectLater(
          second.setBreak(true),
          throwsSerial(
            SerialPortErrorType.state,
            'Ft230xSerialPort.setBreak/framing state',
          ),
        );
        secondConnection.expectNoCalls();
        secondConnection.controlReplies.addAll([(_) => 0, (_) => 0]);
        await second.setConfiguration(sevenBits);
        expect(secondConnection.controlCalls, hasLength(2));
        expectControl(
          secondConnection.controlCalls.last,
          requestType: 0x40,
          request: 0x04,
          value: 0x0007,
          index: 1,
          interface: secondInterface,
        );

        await port.setBreak(true);
        _expectCommand(connection.controlCalls.last, 0x04, 0x4008);
        await port.setConfiguration(sevenBits);
        await port.setBreak(false);

        final calls = connection.controlCalls;
        expect(calls, hasLength(7));
        _expectCommand(calls[1], 0x04, 0x0008);
        _expectCommand(calls[2], 0x04, 0x4008);
        _expectCommand(calls[5], 0x04, 0x4007);
        _expectCommand(calls[6], 0x04, 0x0007);
      },
    );

    test('a failed baud request leaves prior framing usable', () async {
      await configureDefault();
      connection.controlCalls.clear();
      connection.controlReplies.add((_) => throw _usbFailure);

      await expectLater(
        port.setConfiguration(sevenBits),
        throwsA(same(_usbFailure)),
      );
      _expectCommand(connection.controlCalls.single, 0x03, 0x001a, index: 0);
      acknowledgeCommands(1);
      await port.setBreak(true);
      _expectCommand(connection.controlCalls.last, 0x04, 0x4008);
    });

    for (final malformedCount in [true, false]) {
      test('failed changed framing blocks BREAK until configuration succeeds '
          '(${malformedCount ? 'malformed count' : 'USB error'})', () async {
        await configureDefault();
        acknowledgeCommands(1);
        await port.setBreak(true);
        connection.controlCalls.clear();

        acknowledgeCommands(1);
        connection.controlReplies.add((_) {
          if (malformedCount) return 1;
          throw _usbFailure;
        });
        await expectLater(
          port.setConfiguration(
            serialConfig(
              dataBits: SerialPortDataBits.seven,
              flowControl: SerialPortFlowControl.rtsCts,
            ),
          ),
          malformedCount
              ? throwsSerial(
                  SerialPortErrorType.protocol,
                  'controlTransfer/0x4/byte count',
                  value: 1,
                )
              : throwsA(same(_usbFailure)),
        );
        expect(connection.controlCalls.map((call) => call.request), [
          0x03,
          0x04,
        ]);
        await expectLater(
          port.setBreak(false),
          throwsSerial(
            SerialPortErrorType.state,
            'Ft230xSerialPort.setBreak/framing state',
          ),
        );
        expect(connection.controlCalls, hasLength(2));

        acknowledgeCommands(3);
        await port.setConfiguration(sevenBits);
        _expectCommand(connection.controlCalls.last, 0x04, 0x4007);
        await port.setBreak(false);
        _expectCommand(connection.controlCalls.last, 0x04, 0x0007);
      });
    }

    test('failed unchanged framing leaves the known framing usable', () async {
      await configureDefault();
      acknowledgeCommands(1);
      connection.controlReplies.add((_) => throw _usbFailure);
      await expectLater(
        port.setConfiguration(serialConfig()),
        throwsA(same(_usbFailure)),
      );

      acknowledgeCommands(1);
      await port.setBreak(true);
      _expectCommand(connection.controlCalls.last, 0x04, 0x4008);
    });

    test(
      'failed flow control leaves the newly applied framing usable',
      () async {
        await configureDefault();
        connection.controlCalls.clear();
        acknowledgeCommands(2);
        connection.controlReplies.add((_) => throw _usbFailure);
        await expectLater(
          port.setConfiguration(
            serialConfig(
              dataBits: SerialPortDataBits.seven,
              flowControl: SerialPortFlowControl.none,
            ),
          ),
          throwsA(same(_usbFailure)),
        );
        expect(connection.controlCalls.map((call) => call.request), [
          0x03,
          0x04,
          0x02,
        ]);

        acknowledgeCommands(1);
        await port.setBreak(true);
        _expectCommand(connection.controlCalls.last, 0x04, 0x4007);
      },
    );

    test(
      'failed BREAK change blocks configuration until BREAK is restored',
      () async {
        await configureDefault();
        connection.controlCalls.clear();
        connection.controlReplies.add((_) => throw _usbFailure);
        await expectLater(port.setBreak(true), throwsA(same(_usbFailure)));
        await expectLater(
          port.setConfiguration(sevenBits),
          throwsSerial(
            SerialPortErrorType.state,
            'Ft230xSerialPort.setConfiguration/BREAK state',
          ),
        );
        _expectCommand(connection.controlCalls.single, 0x04, 0x4008);

        acknowledgeCommands(3);
        await port.setBreak(false);
        _expectCommand(connection.controlCalls.last, 0x04, 0x0008);
        await port.setConfiguration(sevenBits);
        _expectCommand(connection.controlCalls.last, 0x04, 0x0007);
      },
    );

    test('failed same-value BREAK command leaves BREAK known', () async {
      await configureDefault();
      acknowledgeCommands(1);
      await port.setBreak(true);
      connection.controlReplies.add((_) => throw _usbFailure);
      await expectLater(port.setBreak(true), throwsA(same(_usbFailure)));

      acknowledgeCommands(2);
      await port.setConfiguration(sevenBits);
      _expectCommand(connection.controlCalls.last, 0x04, 0x4007);
    });
  });

  group('packets and purges', () {
    test('strips each status header and handles payload-free packets and a fragment', () async {
      connection.queueInput([]);
      connection.queueInput([0x10]);
      connection.queueInput([0x10, 0x60]);
      connection.queueInput([0x10, 0x00, 1, 2, 3, 4, 5, 6]);
      connection.queueInput([0x00, 0x10, 7]);

      expect(await port.read(1), isEmpty);
      await expectLater(
        port.read(1),
        throwsSerial(
          SerialPortErrorType.protocol,
          'Ft230xSerialPort.read/status header byte count',
          value: 1,
        ),
      );
      expect(await port.read(1), isEmpty);
      expect(await port.read(4), [1, 2, 3, 4]);
      final request = connection.bulkCalls.last;
      expect(
        request.length ?? request.buffer!.length - request.offset,
        bulkIn.getMaxPacketSize(),
      );
      expect(await port.read(8), [5, 6]);
      expect(await port.read(8), [7]);
      expect(connection.bulkCalls, hasLength(5));
      expect(connection.controlCalls, isEmpty);
    });

    test(
      'checks the WinUSB input-pipe policy before each uncached read',
      () async {
        connection.pipePolicyReplies.add(() {
          expect(connection.bulkCalls, isEmpty);
          return Uint8List(1);
        });
        connection.pipePolicyReplies.add(() {
          expect(connection.bulkCalls, hasLength(1));
          return Uint8List.fromList([1]);
        });
        connection.queueInput([0x10, 0x60, 1, 2]);
        connection.queueInput([0x10, 0x60, 3]);

        expect(await port.read(1), [1]);
        expect(await port.read(1), [2]);
        expect(connection.pipePolicyCalls, hasLength(1));
        await expectLater(
          port.read(1),
          throwsSerial(
            SerialPortErrorType.state,
            'GenericSerialPort.read/WinUSB/IGNORE_SHORT_PACKETS/value',
            value: 1,
          ),
        );
        expect(connection.bulkCalls, hasLength(1));
        expect(await port.read(1), [3]);
        expect(connection.pipePolicyCalls, hasLength(3));
        for (final call in connection.pipePolicyCalls) {
          expect(call.interface, same(dataInterface));
          expect(call.endpoint, same(bulkIn));
          expect(call.policy, UsbConstants.IGNORE_SHORT_PACKETS);
        }
      },
      skip: !Platform.isWindows,
    );

    test(
      'rejects malformed or failed WinUSB policy responses before BULK IN',
      () async {
        for (final length in [0, 2]) {
          connection.pipePolicyReplies.add(() => Uint8List(length));
          await expectLater(
            port.read(1),
            throwsSerial(
              SerialPortErrorType.protocol,
              'GenericSerialPort.read/WinUSB/IGNORE_SHORT_PACKETS/byte count',
              value: length,
            ),
          );
        }
        connection.pipePolicyReplies.add(() => throw _usbFailure);
        await expectLater(port.read(1), throwsA(same(_usbFailure)));
        expect(connection.pipePolicyCalls, hasLength(3));
        expect(connection.bulkCalls, isEmpty);
      },
      skip: !Platform.isWindows,
    );

    test('uses distinct TX and RX purge commands and drops only RX cache on RX purge', () async {
      connection.queueInput([0x00, 0x60, 1, 2, 3]);
      connection.queueInput([0x00, 0x60, 4]);
      acknowledgeCommands(2);

      expect(await port.read(1), [1]);
      await port.discardOutput();
      expect(await port.read(1), [2]);
      await port.discardInput();
      expect(await port.read(8), [4]);

      expect(connection.controlCalls, hasLength(2));
      _expectCommand(connection.controlCalls[0], 0x00, 1);
      _expectCommand(connection.controlCalls[1], 0x00, 2);
      expect(connection.bulkCalls, hasLength(2));
    });

    test(
      'failed RX purge still leaves the local unread buffer cleared',
      () async {
        connection.queueInput([0x00, 0x60, 1, 2]);
        connection.queueInput([0x00, 0x60, 3]);
        connection.controlReplies.add((_) => throw _usbFailure);

        expect(await port.read(1), [1]);
        await expectLater(port.discardInput(), throwsA(same(_usbFailure)));
        _expectCommand(connection.controlCalls.single, 0x00, 2);
        expect(await port.read(1), [3]);
        expect(connection.bulkCalls, hasLength(2));
      },
    );
  });

  group('signals and drain', () {
    test('sets RTS and refuses DTR before sending an RTS update', () async {
      for (final dtr in [false, true]) {
        await expectLater(
          port.setControlLines(rts: true, dtr: dtr),
          throwsSerial(
            SerialPortErrorType.unsupported,
            'Ft230xSerialPort.setControlLines/dtr',
          ),
        );
      }
      connection.expectNoCalls();

      acknowledgeCommands(2);
      await port.setControlLines(rts: true);
      await port.setControlLines(rts: false);
      expect(connection.controlCalls, hasLength(2));
      _expectCommand(connection.controlCalls[0], 0x01, 0x0202);
      _expectCommand(connection.controlCalls[1], 0x01, 0x0200);
    });

    test(
      'reads CTS from the modem byte and rejects other input signals',
      () async {
        for (final signal in [
          SerialPortInputSignal.dsr,
          SerialPortInputSignal.ri,
          SerialPortInputSignal.dcd,
        ]) {
          await expectLater(
            port.getSignal(signal),
            throwsSerial(
              SerialPortErrorType.unsupported,
              'Ft230xSerialPort.getSignal/signal',
            ),
          );
        }
        connection.expectNoCalls();

        connection.queueControlInput([0x10, 0x00]);
        connection.queueControlInput([0xe0, 0x10]);
        expect(await port.getSignal(SerialPortInputSignal.cts), isTrue);
        expect(await port.getSignal(SerialPortInputSignal.cts), isFalse);
        expect(connection.controlCalls, hasLength(2));
        _expectStatusRequest(connection.controlCalls[0], [0x10, 0x00]);
        _expectStatusRequest(connection.controlCalls[1], [0xe0, 0x10]);
      },
    );

    test(
      'reads each line-status flag independently from the line byte',
      () async {
        for (final (flags, parity, framing, overrun, receivedBreak) in [
          (0x60, false, false, false, false),
          (0x04, true, false, false, false),
          (0x08, false, true, false, false),
          (0x02, false, false, true, false),
          (0x10, false, false, false, true),
        ]) {
          connection.queueControlInput([0x1e, flags]);
          final status = await port.getLineStatus();
          expect(status.parityError, parity);
          expect(status.framingError, framing);
          expect(status.overrunError, overrun);
          expect(status.breakDetected, receivedBreak);
          _expectStatusRequest(connection.controlCalls.last, [0x1e, flags]);
        }
        expect(connection.controlCalls, hasLength(5));
      },
    );

    test('rejects short and oversized modem-status results', () async {
      for (final count in [0, 1, 3]) {
        connection.controlReplies.add((call) {
          expect(call.buffer, hasLength(2));
          return count;
        });
        await expectLater(
          port.getLineStatus(),
          throwsSerial(
            SerialPortErrorType.protocol,
            'controlTransfer/0x5/byte count',
            value: count,
          ),
        );
      }
      expect(connection.controlCalls, hasLength(3));
    });

    test('drain polls until the transmitter-empty bit appears', () async {
      connection.queueControlInput([0x40, 0x20]);
      final pollStarted = Completer<void>();
      final reply = Completer<int>();
      connection.controlReplies.add((_) {
        pollStarted.complete();
        return reply.future;
      });

      var finished = false;
      final drain = port.drain().then((_) {
        finished = true;
      });
      await Future.any([pollStarted.future, drain]);
      await Future<void>.delayed(Duration.zero);
      expect(finished, isFalse);
      expect(connection.controlCalls, hasLength(2));
      final lastPoll = connection.controlCalls.last;
      lastPoll.buffer!.setRange(lastPoll.offset, lastPoll.offset + 2, [
        0x00,
        0x40,
      ]);
      reply.complete(2);
      await drain;
      expect(connection.controlCalls, hasLength(2));
      _expectStatusRequest(connection.controlCalls[0], [0x40, 0x20]);
      _expectStatusRequest(connection.controlCalls[1], [0x00, 0x40]);
    });

    test(
      'drain returns after one poll when the transmitter is already empty',
      () async {
        connection.queueControlInput([0x00, 0x40]);
        await port.drain();
        _expectStatusRequest(connection.controlCalls.single, [0x00, 0x40]);
      },
    );

    test('drain stops and propagates a failure on a later poll', () async {
      connection.queueControlInput([0, 0]);
      connection.controlReplies.add((_) => throw _usbFailure);
      await expectLater(port.drain(), throwsA(same(_usbFailure)));
      expect(connection.controlCalls.map((call) => call.request), [0x05, 0x05]);
    });
  });
}

void _expectCommand(
  ControlCall call,
  int request,
  int value, {
  int index = 4,
}) => expectControl(
  call,
  requestType: 0x40,
  request: request,
  value: value,
  index: index,
  interface: dataInterface,
);

void _expectStatusRequest(ControlCall call, List<int> data) => expectControl(
  call,
  requestType: 0xc0,
  request: 0x05,
  value: 0,
  index: 4,
  interface: dataInterface,
  data: data,
);

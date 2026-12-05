import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:usb_host_proxy/usb_host_proxy.dart';
import 'package:usb_host_proxy_serial_port_extension/usb_host_proxy_serial_port_extension.dart';

import 'usb_fakes.dart';

enum _Driver { generic, cdcAcm, ft230x }

void main() {
  for (final driver in _Driver.values) {
    group('${driver.name} SerialPort contract', () {
      late FakeConnection connection;
      late SerialPort port;

      setUp(() {
        connection = FakeConnection();
        port = _open(driver, connection);
      });

      test(
        'validates both endpoints and the IN packet size at construction',
        () {
          const interruptIn = FakeEndpoint(
            UsbConstants.USB_DIR_IN,
            type: UsbConstants.USB_ENDPOINT_XFER_INT,
          );
          const interruptOut = FakeEndpoint(
            UsbConstants.USB_DIR_OUT,
            type: UsbConstants.USB_ENDPOINT_XFER_INT,
          );
          for (final (input, output, field, value) in [
            (
              interruptIn,
              bulkOut,
              'readEndpoint/type',
              UsbConstants.USB_ENDPOINT_XFER_INT,
            ),
            (
              bulkIn,
              interruptOut,
              'writeEndpoint/type',
              UsbConstants.USB_ENDPOINT_XFER_INT,
            ),
            (
              bulkOut,
              bulkOut,
              'readEndpoint/direction',
              UsbConstants.USB_DIR_OUT,
            ),
            (
              bulkIn,
              bulkIn,
              'writeEndpoint/direction',
              UsbConstants.USB_DIR_IN,
            ),
            (
              const FakeEndpoint(UsbConstants.USB_DIR_IN, maxPacketSize: 0),
              bulkOut,
              'readEndpoint/maxPacketSize',
              0,
            ),
            (
              const FakeEndpoint(UsbConstants.USB_DIR_IN, maxPacketSize: -1),
              bulkOut,
              'readEndpoint/maxPacketSize',
              -1,
            ),
          ]) {
            expect(
              () => _open(driver, connection, input: input, output: output),
              throwsSerial(
                SerialPortErrorType.argument,
                'GenericSerialPort/$field',
                value: value,
              ),
            );
          }
          connection.expectNoCalls();
        },
      );

      test(
        'rejects invalid read sizes and baud rates before USB I/O',
        () async {
          for (final value in [0, -1]) {
            await expectLater(
              port.read(value),
              throwsSerial(
                SerialPortErrorType.argument,
                'GenericSerialPort.read/maxBytes',
                value: value,
              ),
            );
            await expectLater(
              port.setConfiguration(serialConfig(baudRate: value)),
              throwsSerial(
                SerialPortErrorType.argument,
                'SerialPort.setConfiguration/baudRate',
                value: value,
              ),
            );
          }
          connection.expectNoCalls();
        },
      );

      test('reads one packet and returns independent caller-owned slices', () async {
        _queuePayload(connection, driver, [0x11, 0x22, 0x33]);

        final first = await port.read(1);
        expect(first, [0x11]);
        final request = connection.bulkCalls.single;
        expect(request.endpoint, same(bulkIn));
        expect(
          request.length ?? request.buffer!.length - request.offset,
          bulkIn.getMaxPacketSize(),
        );

        // A caller can write through the backing buffer of its returned slice.
        first.buffer.asUint8List().fillRange(
          0,
          first.buffer.lengthInBytes,
          0xff,
        );
        expect(first, [0xff]);
        expect(await port.read(1), [0x22]);
        final tail = await port.read(64);
        expect(tail, [0x33]);
        expect(connection.bulkCalls, hasLength(1));

        final packetPayloadSize =
            bulkIn.getMaxPacketSize() - (driver == _Driver.ft230x ? 2 : 0);
        final packetPayload = List<int>.generate(
          packetPayloadSize,
          (index) => index,
        );
        _queuePayload(connection, driver, packetPayload);
        expect(await port.read(bulkIn.getMaxPacketSize() + 1), packetPayload);
        expect(connection.bulkCalls, hasLength(2));

        _queuePayload(connection, driver, [0x44, 0x55, 0x66]);
        expect(await port.read(64), [0x44, 0x55, 0x66]);
        expect(tail, [0x33]);
        expect(connection.bulkCalls, hasLength(3));
        expect(
          connection.pipePolicyCalls,
          hasLength(Platform.isWindows && driver == _Driver.ft230x ? 3 : 0),
        );
      });

      test(
        'discardInput drops the unread suffix before the next read',
        () async {
          _queuePayload(connection, driver, [1, 2, 3]);
          _queuePayload(connection, driver, [4, 5]);
          if (driver == _Driver.ft230x) connection.controlReplies.add((_) => 0);

          expect(await port.read(1), [1]);
          await port.discardInput();
          expect(connection.bulkCalls, hasLength(1));
          expect(
            connection.controlCalls,
            hasLength(driver == _Driver.ft230x ? 1 : 0),
          );
          expect(await port.read(16), [4, 5]);
          expect(connection.bulkCalls, hasLength(2));
        },
      );

      test(
        'writes once and returns each accepted count without retry',
        () async {
          final bytes = Uint8List.sublistView(
            Uint8List.fromList([
              0,
              ...List<int>.generate(
                bulkOut.getMaxPacketSize() + 1,
                (index) => index & 0xff,
              ),
              0,
            ]),
            1,
            bulkOut.getMaxPacketSize() + 2,
          );
          for (final count in [bulkOut.getMaxPacketSize() + 1, 1, 0]) {
            connection.bulkReplies.add((_) => count);
            final previousCalls = connection.bulkCalls.length;

            expect(await port.write(bytes), count);
            expect(connection.bulkCalls, hasLength(previousCalls + 1));
            final request = connection.bulkCalls.last;
            expect(request.endpoint, same(bulkOut));
            final buffer = request.buffer!;
            final length = request.length ?? buffer.length - request.offset;
            expect(
              buffer.sublist(request.offset, request.offset + length),
              bytes,
            );
          }
          expect(await port.write(Uint8List(0)), 0);
          expect(connection.bulkCalls, hasLength(3));
          expect(connection.controlCalls, isEmpty);
          expect(connection.pipePolicyCalls, isEmpty);
        },
      );

      test(
        'read and write complete when their pending transfers complete',
        () async {
          final readStarted = Completer<void>();
          final readReply = Completer<int>();
          connection.bulkReplies.add((_) {
            readStarted.complete();
            return readReply.future;
          });
          var readFinished = false;
          final read = port.read(8).then((bytes) {
            readFinished = true;
            return bytes;
          });
          await readStarted.future;
          await Future<void>.delayed(Duration.zero);
          expect(readFinished, isFalse);
          final request = connection.bulkCalls.single;
          final packet = driver == _Driver.ft230x ? [0xa1, 0x60, 0x31] : [0x31];
          request.buffer!.setRange(
            request.offset,
            request.offset + packet.length,
            packet,
          );
          readReply.complete(packet.length);
          expect(await read, [0x31]);

          final writeStarted = Completer<void>();
          final writeReply = Completer<int>();
          connection.bulkReplies.add((_) {
            writeStarted.complete();
            return writeReply.future;
          });
          var writeFinished = false;
          final write = port.write(Uint8List.fromList([0x42])).then((count) {
            writeFinished = true;
            return count;
          });
          await writeStarted.future;
          await Future<void>.delayed(Duration.zero);
          expect(writeFinished, isFalse);
          writeReply.complete(1);
          expect(await write, 1);
          expect(connection.bulkCalls.map((call) => call.endpoint), [
            bulkIn,
            bulkOut,
          ]);
        },
      );

      test('passes read and write timeouts in whole milliseconds', () async {
        const durations = <(Duration?, int)>[
          (null, 0),
          (Duration.zero, 0),
          (Duration(microseconds: 1), 1),
          (Duration(microseconds: 2999), 2),
        ];
        for (final (duration, milliseconds) in durations) {
          connection.queueInput([]);
          connection.bulkReplies.add((_) => 1);
          expect(await port.read(1, timeout: duration), isEmpty);
          expect(await port.write(Uint8List(1), timeout: duration), 1);
          final calls = connection.bulkCalls;
          expect(calls[calls.length - 2].timeout, milliseconds);
          expect(calls.last.timeout, milliseconds);
        }
      });

      test(
        'validates reads with cached input and writes with empty output',
        () async {
          _queuePayload(connection, driver, [1, 2]);
          expect(await port.read(1), [1]);
          final policyCalls = connection.pipePolicyCalls.length;
          for (final size in [0, -1]) {
            await expectLater(
              port.read(size),
              throwsSerial(
                SerialPortErrorType.argument,
                'GenericSerialPort.read/maxBytes',
                value: size,
              ),
            );
          }
          const timeout = Duration(microseconds: -1);
          await expectLater(
            port.read(1, timeout: timeout),
            throwsSerial(
              SerialPortErrorType.argument,
              'GenericSerialPort.read/timeout in microseconds',
              value: -1,
            ),
          );
          await expectLater(
            port.write(Uint8List(0), timeout: timeout),
            throwsSerial(
              SerialPortErrorType.argument,
              'GenericSerialPort.write/timeout in microseconds',
              value: -1,
            ),
          );
          expect(await port.read(1), [2]);
          expect(connection.bulkCalls, hasLength(1));
          expect(connection.pipePolicyCalls, hasLength(policyCalls));
        },
      );

      test(
        'rejects invalid BULK IN counts and can read a later packet',
        () async {
          for (final count in [-1, bulkIn.getMaxPacketSize() + 1]) {
            connection.bulkReplies.add((_) => count);
            await expectLater(
              port.read(1),
              throwsSerial(
                SerialPortErrorType.protocol,
                'GenericSerialPort.read/bulkTransfer/byte count',
                value: count,
              ),
            );
          }
          _queuePayload(connection, driver, [0x42]);
          expect(await port.read(1), [0x42]);
          expect(connection.bulkCalls, hasLength(3));
        },
      );

      test(
        'propagates USB and unexpected transfer errors by identity',
        () async {
          const usbFailure = UsbException(
            'transfer failed',
            type: UsbErrorType.other,
            source: 'test/USB',
          );
          final unexpected = StateError('unexpected transport error');
          connection.bulkReplies.add((_) => throw usbFailure);
          connection.bulkReplies.add((_) => throw usbFailure);
          connection.bulkReplies.add((_) => throw unexpected);
          await expectLater(port.read(1), throwsA(same(usbFailure)));
          await expectLater(
            port.write(Uint8List(1)),
            throwsA(same(usbFailure)),
          );
          await expectLater(port.read(1), throwsA(same(unexpected)));
          expect(connection.bulkCalls.map((call) => call.endpoint), [
            bulkIn,
            bulkOut,
            bulkIn,
          ]);
        },
      );

      test('omitting both control-line arguments is a no-op', () async {
        await port.setControlLines();
        connection.expectNoCalls();
      });

      if (driver != _Driver.ft230x) {
        test('unsupported bulk-driver operations make no USB calls', () async {
          const unsupported = SerialPortErrorType.unsupported;
          await expectLater(
            port.drain(),
            throwsSerial(unsupported, 'GenericSerialPort.drain'),
          );
          await expectLater(
            port.discardOutput(),
            throwsSerial(unsupported, 'GenericSerialPort.discardOutput'),
          );
          for (final signal in SerialPortInputSignal.values) {
            await expectLater(
              port.getSignal(signal),
              throwsSerial(unsupported, 'GenericSerialPort.getSignal/signal'),
            );
          }
          await expectLater(
            port.getLineStatus(),
            throwsSerial(unsupported, 'GenericSerialPort.getLineStatus'),
          );
          connection.expectNoCalls();
        });
      }

      if (driver == _Driver.generic) {
        test(
          'generic driver rejects UART configuration, control lines and BREAK',
          () async {
            const unsupported = SerialPortErrorType.unsupported;
            await expectLater(
              port.setConfiguration(serialConfig()),
              throwsSerial(unsupported, 'GenericSerialPort.setConfiguration'),
            );
            for (final (rts, dtr) in [
              (true, null),
              (null, false),
              (false, true),
            ]) {
              await expectLater(
                port.setControlLines(rts: rts, dtr: dtr),
                throwsSerial(unsupported, 'GenericSerialPort.setControlLines'),
              );
            }
            for (final enabled in [true, false]) {
              await expectLater(
                port.setBreak(enabled),
                throwsSerial(unsupported, 'GenericSerialPort.setBreak'),
              );
            }
            connection.expectNoCalls();
          },
        );
      }
    });
  }

  test('live ports use their own packet sizes and unread input', () async {
    final firstConnection = FakeConnection()..queueInput([1, 2]);
    final first = _open(_Driver.generic, firstConnection);
    expect(await first.read(1), [1]);

    const largerInput = FakeEndpoint(
      UsbConstants.USB_DIR_IN,
      maxPacketSize: 16,
    );
    final secondConnection = FakeConnection()..queueInput([3, 4]);
    final second = _open(_Driver.generic, secondConnection, input: largerInput);
    expect(await second.read(1), [3]);
    final call = secondConnection.bulkCalls.single;
    expect(call.endpoint, same(largerInput));
    expect(call.length ?? call.buffer!.length - call.offset, 16);

    expect(await first.read(1), [2]);
    expect(await second.read(1), [4]);
    expect(firstConnection.bulkCalls, hasLength(1));
    expect(secondConnection.bulkCalls, hasLength(1));

    firstConnection.queueInput([5]);
    expect(await first.read(1), [5]);
    final firstCall = firstConnection.bulkCalls.last;
    expect(firstCall.length ?? firstCall.buffer!.length - firstCall.offset, 8);
  });

  test(
    'public diagnostic types expose unknown fields and exception details',
    () {
      const status = SerialPortLineStatus();
      expect(status.parityError, isNull);
      expect(status.framingError, isNull);
      expect(status.overrunError, isNull);
      expect(status.breakDetected, isNull);

      const failure = SerialPortException(
        'invalid count',
        type: SerialPortErrorType.protocol,
        source: 'test/count',
        value: 3,
      );
      expect(
        failure.toString(),
        'SerialPortException(protocol, test/count, 3): invalid count',
      );
    },
  );
}

SerialPort _open(
  _Driver driver,
  FakeConnection connection, {
  UsbEndpoint input = bulkIn,
  UsbEndpoint output = bulkOut,
}) => switch (driver) {
  _Driver.generic => GenericSerialPort(
    connection: connection,
    dataInterface: dataInterface,
    readEndpoint: input,
    writeEndpoint: output,
  ),
  _Driver.cdcAcm => CdcAcmSerialPort(
    connection: connection,
    controlInterface: controlInterface,
    dataInterface: dataInterface,
    readEndpoint: input,
    writeEndpoint: output,
    acmCapabilities: 0x06,
  ),
  _Driver.ft230x => Ft230xSerialPort(
    connection: connection,
    dataInterface: dataInterface,
    readEndpoint: input,
    writeEndpoint: output,
  ),
};

void _queuePayload(FakeConnection connection, _Driver driver, List<int> bytes) {
  connection.queueInput(
    driver == _Driver.ft230x ? [0xa1, 0x60, ...bytes] : bytes,
  );
}

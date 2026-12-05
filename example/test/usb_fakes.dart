import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:usb_host_proxy/usb_host_proxy.dart';
import 'package:usb_host_proxy_serial_port_extension/usb_host_proxy_serial_port_extension.dart';

const dataInterface = FakeInterface(3);
const controlInterface = FakeInterface(7);
const bulkIn = FakeEndpoint(UsbConstants.USB_DIR_IN);
const bulkOut = FakeEndpoint(UsbConstants.USB_DIR_OUT);

class FakeInterface implements UsbInterface {
  const FakeInterface(this.id);

  final int id;

  @override
  int getId() => id;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected interface call: ${invocation.memberName}');
}

class FakeEndpoint implements UsbEndpoint {
  const FakeEndpoint(
    this.direction, {
    this.type = UsbConstants.USB_ENDPOINT_XFER_BULK,
    this.maxPacketSize = 8,
  });

  final int direction;
  final int type;
  final int maxPacketSize;

  @override
  int getDirection() => direction;

  @override
  int getType() => type;

  @override
  int getMaxPacketSize() => maxPacketSize;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected endpoint call: ${invocation.memberName}');
}

typedef BulkCall = ({
  UsbEndpoint endpoint,
  Uint8List? buffer,
  int offset,
  int? length,
  int timeout,
});

typedef ControlCall = ({
  int requestType,
  int request,
  int value,
  int index,
  Uint8List? buffer,
  int offset,
  int? length,
  int timeout,
  UsbInterface? winUsbInterface,
});

typedef PipePolicyCall = ({
  UsbInterface interface,
  UsbEndpoint? endpoint,
  int policy,
});

class FakeConnection implements UsbDeviceConnection {
  final bulkCalls = <BulkCall>[];
  final controlCalls = <ControlCall>[];
  final pipePolicyCalls = <PipePolicyCall>[];

  final bulkReplies = Queue<FutureOr<int> Function(BulkCall)>();
  final controlReplies = Queue<FutureOr<int> Function(ControlCall)>();
  final pipePolicyReplies = Queue<FutureOr<Uint8List> Function()>();

  void queueInput(List<int> bytes) {
    bulkReplies.add((call) {
      expect(
        bytes.length,
        lessThanOrEqualTo(call.length ?? call.buffer!.length - call.offset),
      );
      call.buffer!.setRange(call.offset, call.offset + bytes.length, bytes);
      return bytes.length;
    });
  }

  void queueControlInput(List<int> bytes) {
    controlReplies.add((call) {
      expect(
        bytes.length,
        lessThanOrEqualTo(call.length ?? call.buffer!.length - call.offset),
      );
      call.buffer!.setRange(call.offset, call.offset + bytes.length, bytes);
      return bytes.length;
    });
  }

  @override
  Future<int> bulkTransfer(
    UsbEndpoint endpoint,
    Uint8List? buffer, {
    int offset = 0,
    int? length,
    int timeout = 0,
  }) async {
    final call = (
      endpoint: endpoint,
      buffer: buffer,
      offset: offset,
      length: length,
      timeout: timeout,
    );
    bulkCalls.add(call);
    return bulkReplies.removeFirst()(call);
  }

  @override
  Future<int> controlTransfer(
    int requestType,
    int request,
    int value,
    int index,
    Uint8List? buffer, {
    int offset = 0,
    int? length,
    int timeout = 0,
    UsbInterface? winUsbInterface,
  }) async {
    final call = (
      requestType: requestType,
      request: request,
      value: value,
      index: index,
      buffer: buffer,
      offset: offset,
      length: length,
      timeout: timeout,
      winUsbInterface: winUsbInterface,
    );
    controlCalls.add(call);
    return controlReplies.removeFirst()(call);
  }

  @override
  Future<Uint8List> getPipePolicy(
    UsbInterface intf,
    UsbEndpoint? endpoint,
    int policyType,
  ) async {
    pipePolicyCalls.add((
      interface: intf,
      endpoint: endpoint,
      policy: policyType,
    ));
    // The usual fixture starts with WinUSB short-packet termination enabled.
    expect(Platform.isWindows, isTrue);
    expect(intf, same(dataInterface));
    expect(endpoint, same(bulkIn));
    expect(policyType, UsbConstants.IGNORE_SHORT_PACKETS);
    if (pipePolicyReplies.isEmpty) return Uint8List(1);
    return pipePolicyReplies.removeFirst()();
  }

  void expectNoCalls() {
    expect(bulkCalls, isEmpty);
    expect(controlCalls, isEmpty);
    expect(pipePolicyCalls, isEmpty);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected connection call: ${invocation.memberName}');
}

SerialPortConfig serialConfig({
  int baudRate = 115200,
  SerialPortDataBits dataBits = SerialPortDataBits.eight,
  SerialPortParity parity = SerialPortParity.none,
  SerialPortStopBits stopBits = SerialPortStopBits.one,
  SerialPortFlowControl flowControl = SerialPortFlowControl.unchanged,
}) => SerialPortConfig(
  baudRate: baudRate,
  dataBits: dataBits,
  parity: parity,
  stopBits: stopBits,
  flowControl: flowControl,
);

Matcher throwsSerial(
  SerialPortErrorType type,
  String source, {
  int value = 0,
}) => throwsA(
  isA<SerialPortException>()
      .having((error) => error.type, 'type', type)
      .having((error) => error.source, 'source', source)
      .having((error) => error.value, 'value', value),
);

void expectControl(
  ControlCall call, {
  required int requestType,
  required int request,
  required int value,
  required int index,
  required UsbInterface interface,
  List<int>? data,
}) {
  expect(call.requestType, requestType, reason: 'bmRequestType');
  expect(call.request, request, reason: 'bRequest');
  expect(call.value, value, reason: 'wValue');
  expect(call.index, index, reason: 'wIndex');
  final length = call.length ?? (call.buffer?.length ?? 0) - call.offset;
  expect(length, data?.length ?? 0);
  if (data != null) {
    expect(call.buffer!.sublist(call.offset, call.offset + length), data);
  }
  expect(call.timeout, 1000);
  expect(call.winUsbInterface, Platform.isWindows ? same(interface) : isNull);
}

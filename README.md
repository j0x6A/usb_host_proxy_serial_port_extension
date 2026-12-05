# usb_host_proxy_serial_port_extension

A Dart extension for asynchronous USB serial adapters built on
[`usb_host_proxy`](https://github.com/j0x6A/usb_host_proxy). It provides a
byte-oriented serial API with generic bulk, CDC ACM, and FT230X drivers.

This package is configured for private use (`publish_to: none`).
[BSD-3-Clause license](LICENSE).

## Drivers

| Driver | Implemented operations |
| --- | --- |
| `GenericSerialPort` | BULK reads and writes; local unread-input discard |
| `CdcAcmSerialPort` | Generic bulk I/O, CDC line coding, RTS/DTR updates, and BREAK when reported by the ACM capabilities byte |
| `Ft230xSerialPort` | Generic bulk I/O with FTDI status-byte removal, baud/framing/flow-control configuration, RTS, CTS and line-status reads, BREAK, transmitter drain, and RX/TX FIFO purge |

Unsupported operations report `SerialPortException` with
`SerialPortErrorType.unsupported`. Validation failures and invalid protocol
responses use the `argument` and `protocol` types. Exceptions from USB
operations, including `UsbException`, propagate unchanged.

## Usage

Add this package and `usb_host_proxy` to the application. This repository's
example uses the local package path:

```yaml
dependencies:
  usb_host_proxy_serial_port_extension:
    path: ../usb_host_proxy_serial_port_extension
```

The application owns device discovery, permission, the USB connection,
interface claims and alternate-setting selection. Construct a driver with
interfaces and BULK endpoints from the active configuration after preparing
those resources. The application must coordinate setting changes, interface
release and connection close with port operations. Use a new adapter for a new
connection or endpoint selection.

```dart
import 'dart:typed_data';

import 'package:usb_host_proxy/usb_host_proxy.dart';
import 'package:usb_host_proxy_serial_port_extension/usb_host_proxy_serial_port_extension.dart';

Future<void> exchange(
  UsbDeviceConnection connection,
  UsbInterface dataInterface,
  UsbEndpoint input,
  UsbEndpoint output,
) async {
  final port = GenericSerialPort(
    connection: connection,
    dataInterface: dataInterface,
    readEndpoint: input,
    writeEndpoint: output,
  );
  await port.write(Uint8List.fromList([0x01, 0x02]));
  final response = await port.read(64);
  print(response);
}
```

Await each `read` before starting another read or `discardInput`. The
operations share the driver's unread input buffer. Await operations whose
effects depend on their sequence. Read and write timeouts are passed to the
underlying USB bulk transfer; see the API documentation for platform-specific
timeout behavior.

CDC ACM requires the application to provide its control interface and the
`bmCapabilities` byte from the ACM functional descriptor. It supports line
coding with `SerialPortFlowControl.unchanged`; RTS and DTR must be supplied
together. BREAK is available only when the device advertises that capability.

FT230X configuration supports 7 or 8 data bits, one or two stop bits, and no
parity, odd, even, mark or space parity. Supported flow-control settings are
none, RTS/CTS and XON/XOFF. Configure framing before changing BREAK. On WinUSB,
disable `IGNORE_SHORT_PACKETS` on the BULK IN pipe so the driver can identify
the per-packet status bytes.

See the [example README](example/README.md) for a runnable Android and Windows
serial terminal using the drivers.

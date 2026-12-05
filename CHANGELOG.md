## 0.2.1

- Implement generic BULK, CDC ACM and FT230X serial port drivers.
- Add UART configuration, control-line and BREAK operations, FTDI status
  handling, transmitter drain and FIFO purge support.
- Document driver capabilities, USB resource ownership and platform behavior.
- Add the Android and Windows USB serial terminal example.
- Add BSD-3-Clause licensing and configure the package for private use.
- Add lint configuration and track the example dependency lockfile.

## 0.2.0

- Implement `GenericSerialPort`, `CdcAcmSerialPort` and `Ft230xSerialPort`.
- Add the USB serial terminal example.
- Integrate with `usb_host_proxy` v0.7.2.

## 0.1.0

- Add the backend-neutral `SerialPort` API and its configuration, error and
  line-status types, without driver implementations.

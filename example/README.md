# USB serial terminal

The same Flutter screen runs on Android and Windows x64. Run these commands
from this directory with Flutter 3.47.7 or later.

```sh
flutter pub get
flutter run -d windows
```

On Android, use a physical device with USB Host/OTG and Android 9 (API 28) or
later. Replace `windows` with the device ID from `flutter devices`. Pressing
**Open** checks Android USB permission and requests it if needed. The example
uses a force claim on Android. On Windows, the selected function must be bound
to WinUSB and the selected USB configuration must already be active.

## Terminal

Choose a device by its USB manufacturer, product and VID:PID, then select an
interface with BULK IN and OUT endpoints and a driver. If both names are
unavailable, the list shows `USB device` and the VID:PID.
**Open** applies the displayed parameters when the driver supports them.
**Set parameters** reapplies them during the session. The initial values are
230400 baud, 8 data bits, no parity, one stop bit, and XON/XOFF for FT230X.

| Driver | Features exposed by the example |
| --- | --- |
| Generic | BULK RX and TX, and local input discard |
| CDC ACM | BULK RX and TX, local input discard, line coding, RTS and DTR together, and BREAK. The actual ACM capability bits determine the available controls. Flow control is left as configured by the device. |
| FT230X | BULK RX and TX, UART configuration, RX and TX FIFO purge, RTS, CTS, UART line status, BREAK, and transmitter drain |

For CDC ACM, the example matches the selected data interface against CDC Union
descriptors in its configuration. A combined ACM interface can use its own BULK
endpoints. The ACM functional descriptor supplies the capability byte.
An unavailable or ambiguous association is reported during Open.

**TX/RX format** controls both sending and display. In **TEXT**, send UTF-8
with an optional LF, CR or CRLF ending. Received UTF-8 sequences may span reads.
In **HEX**, enter whole bytes as `0A FF` or `0AFF`. The app sends those bytes
without appending a line ending. The console labels sent and received data
with `TX:` and `RX:` in both views. Each view retains up to 64 Ki UTF-16 code
units. **Clear** clears both views.
**Purge RX** waits for the current read and discards buffered input. FT230X also
purges the device's RX FIFO. **Purge TX** is available for FT230X.

Use the **FT230X** driver for that adapter. It removes the two FTDI status
bytes from each USB packet. When opening, the terminal applies the UART
settings and purges the FT230X RX FIFO before its first read, discarding bytes
already queued at that point.

## USB lifetime and diagnostics

Discovery runs at startup, on refresh, and on USB attach and detach. The app
owns a single connection, claims the required interfaces, and selects alternate
settings where needed. On Android it selects the chosen configuration for a
device offering multiple configurations. On Windows it sets a native BULK IN
timeout and disables `IGNORE_SHORT_PACKETS` for FT230X. [WinUSB pipe policies](https://learn.microsoft.com/en-us/windows-hardware/drivers/usbcon/winusb-functions-for-pipe-policy-modification)

**Close** stops the read loop and further writes, attempts to clear BREAK when
needed, and closes the USB connection. Closing during a drain ends it through
USB connection teardown. Detach clears the selection and starts teardown. A
connection returned after the selection or screen is gone is closed by the open
operation.

Failed operations show the original `UsbException` or `SerialPortException`
diagnostic in the status area. An Android negative BULK IN result can indicate
either inactivity or another transfer failure. The terminal reports the first
such result while waiting for payload and keeps polling. A typed BULK timeout
also keeps polling. Other read failures end the session.

The terminal layout follows the [original Flutter terminal](https://github.com/j0x6A/usb_driver_serialport_extension/tree/main/example).
USB handling follows the public API used by the [usb_host_proxy 0.7.2 example](https://github.com/j0x6A/usb_host_proxy/tree/v0.7.2/example).

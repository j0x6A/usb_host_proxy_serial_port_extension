import 'dart:typed_data';

import 'serial_port_config.dart';
import 'serial_port_exception.dart';
import 'serial_port_line_status.dart';

enum SerialPortInputSignal {
  cts,
  dsr,
  ri,
  dcd,
}

/// Asynchronous byte-oriented serial port on an application-managed USB connection.
///
/// Before using a port, claim the interfaces it uses and select their alternate
/// settings as needed. The application coordinates USB setting changes,
/// interface release and connection close with port operations.
///
/// Drivers report failures they recognize with [SerialPortException]. Its
/// [SerialPortException.type] distinguishes invalid arguments, invalid state,
/// unsupported operations or settings, and unexpected protocol responses.
/// Exceptions from USB operations, including `UsbException`, and unexpected
/// implementation errors propagate unchanged.
///
/// The application decides how to recover from a failed operation.
/// A failed write may have accepted an unknown prefix and can be unsafe to retry.
///
/// The application orders operations whose effects depend on their sequence.
/// See the driver documentation for operations that share state.
abstract interface class SerialPort {
  /// Applies baud rate, framing and the requested flow-control change.
  ///
  /// A nonpositive baud rate reports [SerialPortErrorType.argument] before any
  /// changes.
  /// [SerialPortFlowControl.unchanged] leaves the device's flow control as is.
  /// Other supported modes replace the current mode, and
  /// [SerialPortFlowControl.none] disables flow control.
  /// Does not drain output. Call [drain] first if pending output must finish with
  /// the old settings. No byte-stream boundary or glitch-free line change is
  /// guaranteed.
  ///
  /// Settings the driver identifies as unsupported report
  /// [SerialPortErrorType.unsupported] before any device requests. If a
  /// configuration command fails, earlier changes may already be active.
  Future<void> setConfiguration(SerialPortConfig configuration);

  /// Reads up to [maxBytes] bytes. [maxBytes] must be positive.
  ///
  /// Returns buffered payload if available. Otherwise, submits one BULK
  /// transfer. A successful transfer with no payload returns an empty buffer.
  /// An invalid BULK count or an incomplete protocol header reports
  /// [SerialPortErrorType.protocol].
  ///
  /// [timeout] is passed to the BULK transfer after truncation to whole
  /// milliseconds. Positive durations use at least one millisecond. Null and
  /// zero pass zero, which permits indefinite waiting on Android. WinUSB
  /// applies its native pipe timeout policy and requests cancellation at the
  /// deadline for a positive timeout. A negative duration reports
  /// [SerialPortErrorType.argument].
  ///
  /// Once complete, the operation must not consume more input. The returned
  /// buffer belongs to the caller. A failure may consume input without returning it.
  Future<Uint8List> read(int maxBytes, {Duration? timeout});

  /// Submits [data] for transmission and returns the accepted byte count.
  ///
  /// The count identifies the accepted prefix. Acceptance does not guarantee
  /// transmission or peer receipt. A failed USB transfer throws `UsbException`.
  ///
  /// [timeout] follows the conversion and native behavior described in [read].
  /// Empty data returns zero without a transfer. Do not modify [data] until this
  /// future completes. The implementation must not access it afterward. A failed
  /// or interrupted write may have accepted an unknown prefix, so retrying can
  /// duplicate bytes.
  Future<int> write(Uint8List data, {Duration? timeout});

  /// Waits for accepted output to leave the transmitter.
  /// May wait indefinitely. A driver that cannot determine completion reports
  /// [SerialPortErrorType.unsupported].
  Future<void> drain();

  /// Discards unread input under the implementation's control.
  ///
  /// Generic and CDC ACM clear only the port's local read buffer. FT230X clears
  /// that buffer before requesting a purge of the device's input FIFO. The
  /// local buffer remains cleared if the purge fails.
  ///
  /// Native USB buffers, such as the WinUSB pipe cache, are outside this scope.
  /// This operation does not cancel pending transfers. A later [read] may
  /// return data from buffers outside the discard scope or data that arrives
  /// during or after the discard.
  Future<void> discardInput();

  /// Discards pending output under the implementation's control. Transmitted
  /// bytes cannot be retracted.
  /// An unavailable output purge reports [SerialPortErrorType.unsupported].
  Future<void> discardOutput();

  /// Reads an input signal. Unavailable readback reports
  /// [SerialPortErrorType.unsupported].
  Future<bool> getSignal(SerialPortInputSignal signal);

  /// Reads the device-reported UART line status.
  ///
  /// Unsupported diagnostics report [SerialPortErrorType.unsupported].
  /// Unknown fields are null. Flags may be latched or cleared on read, with no
  /// guaranteed atomic snapshot or mapping to affected bytes. Received BREAK
  /// is distinct from outgoing BREAK set by [setBreak].
  Future<SerialPortLineStatus> getLineStatus();

  /// Requests updates to RTS and DTR. A null value leaves that line unchanged.
  ///
  /// Passing null for both makes no device request.
  /// A combination the driver cannot apply reports
  /// [SerialPortErrorType.unsupported] before sending a device request.
  Future<void> setControlLines({bool? rts, bool? dtr});

  /// While enabled, BREAK blocks normal output.
  /// To stop an active BREAK before releasing the interface, await [setBreak]
  /// with `false`.
  Future<void> setBreak(bool enabled);
}

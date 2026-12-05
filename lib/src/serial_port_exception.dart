/// Categories of failures detected by a serial port driver.
enum SerialPortErrorType {
  /// An argument failed the driver's validation.
  argument,

  /// The operation requires a different port or pipe state.
  state,

  /// The adapter or device cannot apply the requested operation or setting.
  unsupported,

  /// A transfer result or policy response violates the driver's requirements.
  protocol,
}

/// A failure detected by the serial port driver.
class SerialPortException implements Exception {
  const SerialPortException(
    this.message, {
    required this.type,
    this.value = 0,
    required this.source,
  });

  final SerialPortErrorType type;

  /// Diagnostic text for the failure.
  final String message;

  /// The numeric diagnostic identified by [source], or zero when absent.
  final int value;

  /// The operation and diagnostic origin. Use this to interpret [value].
  final String source;

  @override
  String toString() =>
      'SerialPortException(${type.name}, $source, $value): $message';
}

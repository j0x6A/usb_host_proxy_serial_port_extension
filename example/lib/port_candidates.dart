part of 'main.dart';

typedef _Candidate = ({
  UsbConfiguration configuration,
  UsbInterface dataInterface,
  UsbEndpoint input,
  UsbEndpoint output,
  String label,
});

typedef _AcmControl = ({UsbInterface interface, int capabilities});

String _hex(int value, [int width = 2]) =>
    value.toRadixString(16).padLeft(width, '0');

Iterable<UsbInterface> _interfaces(UsbConfiguration configuration) sync* {
  for (var index = 0; index < configuration.getInterfaceCount(); index++) {
    yield configuration.getInterface(index);
  }
}

List<_Candidate> _findCandidates(UsbDevice device) {
  final candidates = <_Candidate>[];
  for (var index = 0; index < device.getConfigurationCount(); index++) {
    final configuration = device.getConfiguration(index);
    final configurationId = configuration.getId();
    for (final interface in _interfaces(configuration)) {
      UsbEndpoint? input;
      UsbEndpoint? output;
      for (
        var endpoint = 0;
        endpoint < interface.getEndpointCount();
        endpoint++
      ) {
        final descriptor = interface.getEndpoint(endpoint);
        if (descriptor.getType() != UsbConstants.USB_ENDPOINT_XFER_BULK) {
          continue;
        }
        switch (descriptor.getDirection()) {
          case UsbConstants.USB_DIR_IN:
            input ??= descriptor;
          case UsbConstants.USB_DIR_OUT:
            output ??= descriptor;
        }
        if (input != null && output != null) break;
      }
      if (input == null || output == null) continue;
      candidates.add((
        configuration: configuration,
        dataInterface: interface,
        input: input,
        output: output,
        label:
            'Config $configurationId · IF ${interface.getId()} '
            'alt ${interface.getAlternateSetting()} · '
            'IN 0x${_hex(input.getAddress())} OUT 0x${_hex(output.getAddress())}',
      ));
    }
  }
  return candidates;
}

bool _needsAlternateSetting(
  UsbConfiguration configuration,
  UsbInterface interface,
) {
  final alternate = interface.getAlternateSetting();
  if (alternate != 0) return true;
  final id = interface.getId();
  return _interfaces(configuration).any(
    (other) => other.getId() == id && other.getAlternateSetting() != alternate,
  );
}

_AcmControl _findAcmControl(Uint8List? bytes, _Candidate candidate) {
  if (bytes == null || bytes.isEmpty) {
    throw const FormatException(
      'USB configuration descriptors are unavailable',
    );
  }

  final configurationId = candidate.configuration.getId();
  final data = (
    candidate.dataInterface.getId(),
    candidate.dataInterface.getAlternateSetting(),
  );
  final linked = <(int, int)>{};
  final capabilities = <(int, int), int>{};
  var scannedConfiguration = false;
  (int, int)? owner;

  // CDC 1.2 Union and PSTN 1.2 Abstract Control Management descriptors.
  for (var offset = 0; offset < bytes.length;) {
    final length = bytes[offset];
    if (length < 2 || offset + length > bytes.length) {
      throw FormatException('Invalid USB descriptor at byte $offset');
    }
    final type = bytes[offset + 1];
    if (type == 0x02) {
      if (scannedConfiguration) break;
      if (length < 9) throw const FormatException('Short USB configuration');
      scannedConfiguration = bytes[offset + 5] == configurationId;
    } else if (scannedConfiguration) {
      if (type == 0x04) {
        if (length < 9) throw const FormatException('Short USB interface');
        final classCode = bytes[offset + 5];
        final subclass = bytes[offset + 6];
        owner = classCode == UsbConstants.USB_CLASS_COMM && subclass == 0x02
            ? (bytes[offset + 2], bytes[offset + 3])
            : null;
        if (owner == data) linked.add(data);
      } else if (type == 0x24 && owner != null) {
        if (length < 3) {
          throw const FormatException('Short CDC functional descriptor');
        }
        switch (bytes[offset + 2]) {
          case 0x02:
            if (length < 4) {
              throw const FormatException(
                'Short CDC ACM capabilities descriptor',
              );
            }
            capabilities[owner] = bytes[offset + 3];
          case 0x06:
            if (length < 5) {
              throw const FormatException('Short CDC Union descriptor');
            }
            if (bytes[offset + 3] == owner.$1) {
              for (
                var member = offset + 4;
                member < offset + length;
                member++
              ) {
                if (bytes[member] == data.$1) linked.add(owner);
              }
            }
        }
      }
    }
    offset += length;
  }

  _AcmControl? selected;
  for (final interface in _interfaces(candidate.configuration)) {
    final id = interface.getId();
    final alternate = interface.getAlternateSetting();
    if (id == data.$1 && alternate != data.$2) continue;
    final key = (id, alternate);
    final mask = capabilities[key];
    if (mask == null || !linked.contains(key)) continue;
    if (selected == null) {
      selected = (interface: interface, capabilities: mask);
    } else if (id != selected.interface.getId()) {
      throw FormatException(
        'Multiple CDC ACM control interfaces for IF ${data.$1}',
      );
    } else if (alternate < selected.interface.getAlternateSetting()) {
      selected = (interface: interface, capabilities: mask);
    }
  }
  if (selected == null) {
    throw FormatException(
      'CDC ACM control interface or capabilities unavailable for '
      'configuration $configurationId, IF ${data.$1}',
    );
  }
  return selected;
}

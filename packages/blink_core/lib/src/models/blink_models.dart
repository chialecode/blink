/// Build and vault isolation channel (`INV-06`).
enum BlinkChannel {
  blink('blink'),
  blinkDev('blink-dev');

  const BlinkChannel(this.wireValue);

  final String wireValue;

  static BlinkChannel? tryParse(String? raw) {
    if (raw == null) {
      return null;
    }
    for (final value in BlinkChannel.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Row-level privacy classification (`INV-03`).
enum PrivacyLevel {
  normal('normal'),
  private('private');

  const PrivacyLevel(this.wireValue);

  final String wireValue;

  static PrivacyLevel? tryParse(String? raw) {
    if (raw == null) {
      return null;
    }
    for (final value in PrivacyLevel.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Endogenous task status synchronized with BFM checkboxes.
enum TaskStatus {
  open('open', ' '),
  done('done', 'x'),
  deferred('deferred', '>'),
  dropped('dropped', '-');

  const TaskStatus(this.wireValue, this.bfmMarker);

  final String wireValue;
  final String bfmMarker;

  static TaskStatus? tryParse(String? raw) {
    if (raw == null) {
      return null;
    }
    for (final value in TaskStatus.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }

  static TaskStatus? fromBfmMarker(String marker) {
    switch (marker) {
      case ' ':
        return TaskStatus.open;
      case 'x':
      case 'X':
        return TaskStatus.done;
      case '>':
        return TaskStatus.deferred;
      case '-':
        return TaskStatus.dropped;
      default:
        return null;
    }
  }
}

/// Target entity kind of a BFM v1 link or embed edge.
enum BfmLinkTargetKind {
  entry('entry'),
  annotation('annotation'),
  source('source'),
  ai('ai'),
  titleQuery('title_query');

  const BfmLinkTargetKind(this.wireValue);

  final String wireValue;

  static BfmLinkTargetKind? tryParse(String? raw) {
    if (raw == null) {
      return null;
    }
    for (final value in BfmLinkTargetKind.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

import Testing

// CoreBluetoothMock keeps global radio state. Serialize every suite sharing it,
// even when a client runs Swift Testing with its default parallel execution.
@Suite(.serialized, .timeLimit(.minutes(1)))
enum BluetoothTests {}

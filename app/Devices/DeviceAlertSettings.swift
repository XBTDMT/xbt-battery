/// The device notification preferences the alert rules consume; a nil `lowThreshold` means each device's own level.
struct DeviceAlertSettings: Equatable, Sendable { var lowEnabled: Bool; var chargingEnabled: Bool; var lowThreshold: Int? }

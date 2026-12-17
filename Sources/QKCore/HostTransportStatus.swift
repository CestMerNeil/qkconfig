import Foundation

/// Observations made by macOS. A USB candidate and a Bluetooth name cannot establish a board's mode or slot.
package struct HostTransportStatus: Encodable, Equatable, Sendable {
    struct USBDevice: Encodable, Equatable, Sendable {
        let device: USBPresence.Device
        let battery: BatteryObservation?
        let batteryReadError: String?

        init(device: USBPresence.Device, reading: Result<BatteryObservation, any Error>) {
            self.device = device
            battery = try? reading.get()
            if case .failure(let error) = reading { batteryReadError = String(describing: error) }
            else { batteryReadError = nil }
        }

        static func observe(_ device: USBPresence.Device) -> Self {
            let reading = Result {
                guard let first = device.interfaces.first,
                      device.interfaces.allSatisfy({ $0.sharesUSBDevice(with: first) }) else {
                    throw QKError("同一 USB 端口的 HID 登记正在变化")
                }
                return try DeviceRegistry.battery(device.interfaces)
            }
            return Self(device: device, reading: reading)
        }
    }

    let usbDevices: [USBDevice]?
    let usbInventoryError: String?
    let bluetoothOnThisMac: HostBluetooth?
    let bluetoothInventoryError: String?
    let bluetoothServicesOnThisMac: ConnectedBluetoothServices
    let bluetoothLinkOnThisMac: HostBluetoothLink

    init(usb: Result<[USBDevice], any Error>, bluetooth: Result<HostBluetooth, any Error>,
         services: ConnectedBluetoothServices) {
        usbDevices = try? usb.get()
        if case .failure(let error) = usb { usbInventoryError = String(describing: error) }
        else { usbInventoryError = nil }
        bluetoothOnThisMac = try? bluetooth.get()
        if case .failure(let error) = bluetooth { bluetoothInventoryError = String(describing: error) }
        else { bluetoothInventoryError = nil }
        bluetoothServicesOnThisMac = services
        bluetoothLinkOnThisMac = HostBluetoothLink(paired: bluetoothOnThisMac, gatt: services)
    }

    @MainActor
    package static func observe(location: UInt32?, bluetoothTimeout: Duration) async -> Self {
        async let services = ConnectedBluetoothServices.observe(timeout: bluetoothTimeout)
        let usb = Result { try USBPresence.observe(location: location).devices.map(USBDevice.observe) }
        let bluetooth = Result { try HostBluetooth.observe() }
        return await Self(usb: usb, bluetooth: bluetooth, services: services)
    }
}

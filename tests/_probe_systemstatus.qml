import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Cocoa as Cocoa

ShellRoot {
	id: root

	readonly property bool _wifi: Cocoa.SystemStatus.wifiOn
	readonly property bool _bt: Cocoa.SystemStatus.bluetoothOn
	readonly property int _rev: Cocoa.SystemStatus.trayRevision

	IpcHandler {
		target: "sysstatus"

		function status(): string {
			return JSON.stringify({
				wifiOn: Cocoa.SystemStatus.wifiOn,
				wifiSsid: Cocoa.SystemStatus.wifiSsid,
				wifiInterface: Cocoa.SystemStatus.wifiInterface,
				ethernetConnected: Cocoa.SystemStatus.ethernetConnected,
				bluetoothAvailable: Cocoa.SystemStatus.bluetoothAvailable,
				bluetoothOn: Cocoa.SystemStatus.bluetoothOn,
				bluetoothDevice: Cocoa.SystemStatus.bluetoothDevice,
				netBytes: Cocoa.SystemStatus.readNetBytes(),
				trayCount: Cocoa.SystemStatus.listTrayApps([]).length,
				trayRevision: Cocoa.SystemStatus.trayRevision
			});
		}

		function tray(): string {
			return JSON.stringify(Cocoa.SystemStatus.listTrayApps([]));
		}
	}
}

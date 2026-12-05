#pragma once

#include <memory>

#include <qobject.h>
#include <qqmlintegration.h>
#include <qstring.h>
#include <qstringlist.h>
#include <qtmetamacros.h>
#include <qvariant.h>

namespace qs::cocoa {

/// Native event-driven macOS system status (Wi-Fi, Ethernet, Bluetooth,
/// interface byte counters, and menu-bar/accessory tray applications).
class SystemStatus: public QObject {
	Q_OBJECT;
	QML_NAMED_ELEMENT(SystemStatus);
	QML_SINGLETON;

	Q_PROPERTY(bool wifiOn READ wifiOn NOTIFY networkChanged);
	Q_PROPERTY(QString wifiSsid READ wifiSsid NOTIFY networkChanged);
	Q_PROPERTY(QString wifiInterface READ wifiInterface NOTIFY networkChanged);
	Q_PROPERTY(bool ethernetConnected READ ethernetConnected NOTIFY networkChanged);

	Q_PROPERTY(bool bluetoothAvailable READ bluetoothAvailable NOTIFY bluetoothChanged);
	Q_PROPERTY(bool bluetoothOn READ bluetoothOn NOTIFY bluetoothChanged);
	Q_PROPERTY(QString bluetoothDevice READ bluetoothDevice NOTIFY bluetoothChanged);

	Q_PROPERTY(int trayRevision READ trayRevision NOTIFY trayAppsChanged);

public:
	explicit SystemStatus(QObject* parent = nullptr);
	~SystemStatus() override;
	Q_DISABLE_COPY_MOVE(SystemStatus);

	[[nodiscard]] bool wifiOn() const;
	[[nodiscard]] QString wifiSsid() const;
	[[nodiscard]] QString wifiInterface() const;
	[[nodiscard]] bool ethernetConnected() const;

	[[nodiscard]] bool bluetoothAvailable() const;
	[[nodiscard]] bool bluetoothOn() const;
	[[nodiscard]] QString bluetoothDevice() const;

	[[nodiscard]] int trayRevision() const;

	Q_INVOKABLE void refreshNetwork();
	Q_INVOKABLE void refreshBluetooth();
	Q_INVOKABLE void refreshAll();
	Q_INVOKABLE bool setWifiPower(bool on);
	Q_INVOKABLE bool setBluetoothPower(bool on);
	Q_INVOKABLE QVariantMap readNetBytes() const;
	Q_INVOKABLE QVariantList listTrayApps(const QStringList& extraIds = {}) const;
	Q_INVOKABLE void activateApp(const QString& target, int pid = 0) const;
	Q_INVOKABLE void quitApp(const QString& target, int pid = 0) const;

signals:
	void networkChanged();
	void bluetoothChanged();
	void trayAppsChanged();

private:
	struct Impl;
	std::unique_ptr<Impl> d;
};

} // namespace qs::cocoa

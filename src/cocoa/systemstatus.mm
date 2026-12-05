#include "systemstatus.hpp"

#import <AppKit/AppKit.h>
#import <CoreWLAN/CoreWLAN.h>
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <SystemConfiguration/SystemConfiguration.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>

#include <atomic>
#include <cstring>
#include <memory>

#include <qcoreapplication.h>
#include <qmetaobject.h>
#include <qpointer.h>
#include <qprocess.h>
#include <qset.h>
#include <qtimer.h>
#include <qvariant.h>

extern "C" {
int IOBluetoothPreferenceGetControllerPowerState(void);
void IOBluetoothPreferenceSetControllerPowerState(int state);
}

@interface QsSystemStatusDelegate: NSObject <CWEventDelegate>
@property (nonatomic, assign) QPointer<qs::cocoa::SystemStatus> target;
@property (nonatomic, copy) void (^onNetwork)(bool ssidOrLinkChanged);
@property (nonatomic, copy) void (^onBluetooth)();
- (void)onBtConnect:(IOBluetoothUserNotification*)notif device:(IOBluetoothDevice*)device;
- (void)onBtDisconnect:(IOBluetoothUserNotification*)notif device:(IOBluetoothDevice*)device;
@end

@implementation QsSystemStatusDelegate
- (void)ssidDidChangeForWiFiInterfaceWithName:(NSString*)interfaceName {
	(void)interfaceName;
	if (self.onNetwork) self.onNetwork(true);
}

- (void)powerStateDidChangeForWiFiInterfaceWithName:(NSString*)interfaceName {
	(void)interfaceName;
	if (self.onNetwork) self.onNetwork(true);
}

- (void)linkDidChangeForWiFiInterfaceWithName:(NSString*)interfaceName {
	(void)interfaceName;
	if (self.onNetwork) self.onNetwork(true);
}

- (void)onBtConnect:(IOBluetoothUserNotification*)notif device:(IOBluetoothDevice*)device {
	(void)notif;
	if (device != nil) {
		[device registerForDisconnectNotification:self selector:@selector(onBtDisconnect:device:)];
	}
	if (self.onBluetooth) self.onBluetooth();
}

- (void)onBtDisconnect:(IOBluetoothUserNotification*)notif device:(IOBluetoothDevice*)device {
	(void)device;
	if (notif != nil) [notif unregister];
	if (self.onBluetooth) self.onBluetooth();
}
@end

namespace qs::cocoa {

namespace {

bool isBlacklistedName(NSString* name) {
	static NSSet<NSString*>* names = [NSSet setWithArray:@[
	    @"loginwindow",
	    @"universalAccessAuthWarn",
	    @"UserNotificationCenter",
	    @"MenuBarAgent",
	    @"WindowManager",
	    @"PowerChime",
	    @"DockHelper",
	    @"CoreServicesUIAgent",
	    @"AquaAppearanceHelper",
	    @"SoftwareUpdateNotificationManager",
	    @"BackgroundTaskManagementAgent",
	    @"IOUIAgent",
	    @"com.apple.hiservices-xpcservice",
	    @"Dock",
	    @"SystemUIServer",
	    @"TextInputSwitcher",
	    @"coreautha",
	    @"AirPlayUIAgent",
	    @"TextInputMenuAgent",
	    @"AccessibilityUIServer",
	    @"ViewBridgeAuxiliary",
	    @"CursorUIViewService",
	    @"imklaunchagent",
	    @"sharingd",
	    @"UIKitSystem",
	    @"CampoRemoteService",
	    @"AuthenticationServicesAgent"
	]];
	return name != nil && [names containsObject:name];
}

bool isBlacklistedBundle(NSString* bid) {
	static NSSet<NSString*>* bundles = [NSSet setWithArray:@[
	    @"org.quickshell.shell",
	    @"org.python.python",
	    @"com.apple.WebKit.WebContent",
	    @"com.apple.WebKit.GPU",
	    @"com.apple.WebKit.Networking",
	    @"com.apple.Safari.SandboxBroker"
	]];
	return bid != nil && [bundles containsObject:bid];
}

bool isKnownTrayBundle(NSString* bid) {
	static NSSet<NSString*>* known = [NSSet setWithArray:@[
	    @"ru.keepcoder.Telegram",
	    @"com.tinyspeck.slackmacgap",
	    @"com.hnc.Discord",
	    @"com.spotify.client",
	    @"org.keepassxc.keepassxc",
	    @"com.valvesoftware.steam",
	    @"org.videolan.vlc",
	    @"com.getdropbox.dropbox",
	    @"io.tailscale.ipn.macos",
	    @"com.docker.docker",
	    @"com.electron.dockerdesktop",
	    @"com.1password.1password",
	    @"com.raycast.macos",
	    @"com.runningwithcrayons.Alfred",
	    @"com.obdev.LittleSnitchAgent",
	    @"com.surteesstudios.Bartender",
	    @"com.jordanbaird.Ice",
	    @"com.dwarvesv.minimalbar"
	]];
	return bid != nil && [known containsObject:bid];
}

bool shouldIncludeApp(NSRunningApplication* app, const QSet<QString>& extraIds) {
	NSString* bid = app.bundleIdentifier ?: @"";
	NSString* name = app.localizedName ?: @"";
	NSString* path = app.bundleURL.path ?: app.executableURL.path ?: @"";

	if (isBlacklistedBundle(bid) || isBlacklistedName(name)) return false;
	if ([name isEqualToString:@"Quickshell"] || [bid isEqualToString:@"org.quickshell.shell"]) return false;
	if ([path containsString:@"WebKit"] || [path containsString:@"XPCServices"]
	    || [name containsString:@"Web Content"])
	{
		return false;
	}
	if ([path hasSuffix:@".exe"]) return false;

	const QString qBid = QString::fromNSString(bid);
	const QString qName = QString::fromNSString(name);
	if (extraIds.contains(qBid) || extraIds.contains(qName)) return true;

	if (app.activationPolicy == NSApplicationActivationPolicyAccessory) {
		if ([path hasPrefix:@"/System/Library"] && ![path containsString:@"ControlCenter"]) {
			return false;
		}
		return true;
	}

	if (app.activationPolicy == NSApplicationActivationPolicyRegular) {
		if (isKnownTrayBundle(bid)) return true;
	}

	return false;
}

QString readPrimaryInterface(SCDynamicStoreRef store) {
	if (store == nullptr) return {};
	for (CFStringRef key: {CFSTR("State:/Network/Global/IPv4"), CFSTR("State:/Network/Global/IPv6")}) {
		auto* dict = static_cast<CFDictionaryRef>(SCDynamicStoreCopyValue(store, key));
		if (dict == nullptr) continue;
		auto* iface = static_cast<CFStringRef>(CFDictionaryGetValue(dict, CFSTR("PrimaryInterface")));
		QString out;
		if (iface != nullptr && CFGetTypeID(iface) == CFStringGetTypeID()) {
			out = QString::fromCFString(iface);
		}
		CFRelease(dict);
		if (!out.isEmpty()) return out;
	}
	return {};
}

struct AirPortSnapshot {
	bool present = false;
	bool powerOn = false;
	int channel = 0;
	QString profileId;
	QString ssid;
};

AirPortSnapshot readAirPortSnapshot(SCDynamicStoreRef store, const QString& ifName) {
	AirPortSnapshot out;
	if (store == nullptr || ifName.isEmpty()) return out;

	NSString* key = [NSString stringWithFormat:@"State:/Network/Interface/%@/AirPort", ifName.toNSString()];
	auto* dict = static_cast<CFDictionaryRef>(SCDynamicStoreCopyValue(store, (__bridge CFStringRef)key));
	if (dict == nullptr) return out;
	out.present = true;

	if (auto* pwr = static_cast<CFBooleanRef>(CFDictionaryGetValue(dict, CFSTR("Power Status")));
	    pwr != nullptr && CFGetTypeID(pwr) == CFBooleanGetTypeID())
	{
		out.powerOn = CFBooleanGetValue(pwr);
	}
	if (auto* ch = static_cast<CFNumberRef>(CFDictionaryGetValue(dict, CFSTR("CHANNEL")));
	    ch != nullptr && CFGetTypeID(ch) == CFNumberGetTypeID())
	{
		CFNumberGetValue(ch, kCFNumberIntType, &out.channel);
	}
	if (auto* pid = static_cast<CFStringRef>(CFDictionaryGetValue(dict, CFSTR("ProfileID")));
	    pid != nullptr && CFGetTypeID(pid) == CFStringGetTypeID())
	{
		out.profileId = QString::fromCFString(pid);
	}
	if (auto* s = static_cast<CFStringRef>(CFDictionaryGetValue(dict, CFSTR("SSID_STR")));
	    s != nullptr && CFGetTypeID(s) == CFStringGetTypeID())
	{
		out.ssid = QString::fromCFString(s);
	}

	CFRelease(dict);
	return out;
}

} // namespace

struct SystemStatus::Impl {
	SystemStatus* q = nullptr;
	std::shared_ptr<std::atomic<bool>> alive = std::make_shared<std::atomic<bool>>(true);

	bool wifiOn = false;
	QString wifiSsid;
	QString wifiInterface = QStringLiteral("en0");
	bool ethernetConnected = false;

	bool bluetoothAvailable = false;
	bool bluetoothOn = false;
	QString bluetoothDevice;

	int trayRevision = 0;

	QsSystemStatusDelegate* delegate = nil;
	SCDynamicStoreRef scStore = nullptr;
	IOBluetoothUserNotification* btConnectNotif = nil;
	id btOnObs = nil;
	id btOffObs = nil;
	id btDistOnObs = nil;
	id btDistOffObs = nil;
	id wsLaunchObs = nil;
	id wsTermObs = nil;
	id wsHideObs = nil;
	id wsUnhideObs = nil;

	QProcess* ssidFallbackProc = nullptr;
	QString lastFallbackIface;
	QString lastAirPortProfileId;
	QString cachedFallbackSsid;
	bool fallbackQueriedForLink = false;
	std::atomic<bool> airPortDirty {false};

	QTimer* btSettleTimer = nullptr;
	int btSettleTicks = 0;
	bool btSettleTarget = false;

	QTimer* traySafetyTimer = nullptr;

	void querySsidFallback(const QString& ifName) {
		if (this->ssidFallbackProc != nullptr && this->ssidFallbackProc->state() != QProcess::NotRunning) {
			return;
		}
		if (this->ssidFallbackProc == nullptr) {
			this->ssidFallbackProc = new QProcess(this->q);
			QObject::connect(
			    this->ssidFallbackProc,
			    QOverload<int, QProcess::ExitStatus>::of(&QProcess::finished),
			    this->q,
			    [this](int, QProcess::ExitStatus) {
				    const auto out = QString::fromUtf8(this->ssidFallbackProc->readAllStandardOutput());
				    const auto lines = out.split('\n', Qt::SkipEmptyParts);
				    QString found;
				    if (lines.size() > 1) found = lines[1].trimmed();
				    this->cachedFallbackSsid = found;
				    this->fallbackQueriedForLink = true;
				    if (this->wifiOn && !found.isEmpty() && found != this->wifiSsid) {
					    this->wifiSsid = found;
					    emit this->q->networkChanged();
				    }
			    }
			);
		}
		this->lastFallbackIface = ifName;
		this->ssidFallbackProc->start(
		    QStringLiteral("/usr/sbin/networksetup"),
		    {QStringLiteral("-listpreferredwirelessnetworks"), ifName}
		);
	}

	void updateNetwork() {
		@autoreleasepool {
			CWWiFiClient* client = [CWWiFiClient sharedWiFiClient];
			CWInterface* iface = [client interface];
			QString newIf = QStringLiteral("en0");
			if (iface != nil && iface.interfaceName != nil) {
				newIf = QString::fromNSString(iface.interfaceName);
			}

			const AirPortSnapshot ap = readAirPortSnapshot(this->scStore, newIf);
			const bool newWifiOn = (iface != nil) ? iface.powerOn : (ap.present && ap.powerOn);
			const bool associated = newWifiOn
			                     && ((iface != nil && iface.wlanChannel != nil)
			                         || !ap.profileId.isEmpty() || ap.channel > 0);
			QString newSsid;

			if (associated) {
				if (iface != nil && [iface respondsToSelector:@selector(lastPreferredNetworkJoined)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
					id prof = [iface performSelector:@selector(lastPreferredNetworkJoined)];
#pragma clang diagnostic pop
					if (prof != nil) {
						id val = [prof valueForKey:@"ssid"];
						if ([val isKindOfClass:[NSString class]] && [val length] > 0) {
							newSsid = QString::fromNSString(static_cast<NSString*>(val));
						}
					}
				}
				if (newSsid.isEmpty() && iface != nil && iface.ssid != nil && iface.ssid.length > 0) {
					newSsid = QString::fromNSString(iface.ssid);
				}
				if (newSsid.isEmpty() && !ap.ssid.isEmpty()) {
					newSsid = ap.ssid;
				}

				if (newSsid.isEmpty()) {
					const bool ifaceChanged = (newIf != this->lastFallbackIface);
					const bool profileChanged = !ap.profileId.isEmpty() && ap.profileId != this->lastAirPortProfileId;
					const bool dirtyEvent = this->airPortDirty.exchange(false, std::memory_order_acq_rel);

					if (ifaceChanged || profileChanged) {
						this->cachedFallbackSsid.clear();
						this->fallbackQueriedForLink = false;
					}

					// Keep the cached SSID while associated on the same profile so refresh calls never blink to "Not connected".
					if (!this->cachedFallbackSsid.isEmpty()) {
						newSsid = this->cachedFallbackSsid;
					}

					if (!this->fallbackQueriedForLink || dirtyEvent) {
						this->lastAirPortProfileId = ap.profileId;
						this->querySsidFallback(newIf);
					}
				} else {
					this->airPortDirty.store(false, std::memory_order_release);
					this->lastAirPortProfileId = ap.profileId;
					this->cachedFallbackSsid = newSsid;
					this->fallbackQueriedForLink = true;
				}
			} else {
				this->airPortDirty.store(false, std::memory_order_release);
				this->lastAirPortProfileId.clear();
				this->fallbackQueriedForLink = false;
				this->cachedFallbackSsid.clear();
			}

			const QString primary = readPrimaryInterface(this->scStore);
			const bool newEth = !primary.isEmpty()
			                 && (primary.startsWith(QLatin1String("en"))
			                     || primary.startsWith(QLatin1String("bridge")))
			                 && primary != newIf;

			if (newWifiOn != this->wifiOn || newSsid != this->wifiSsid || newIf != this->wifiInterface
			    || newEth != this->ethernetConnected)
			{
				this->wifiOn = newWifiOn;
				this->wifiSsid = newSsid;
				this->wifiInterface = newIf;
				this->ethernetConnected = newEth;
				emit this->q->networkChanged();
			}
		}
	}

	void updateBluetooth() {
		@autoreleasepool {
			IOBluetoothHostController* hc = [IOBluetoothHostController defaultController];
			const bool newAvail = (hc != nil);
			const bool hwOn = newAvail && (hc.powerState == kBluetoothHCIPowerStateON);
			if (this->btSettleTicks > 0) {
				if (hwOn == this->btSettleTarget) {
					this->btSettleTicks = 0;
					if (this->btSettleTimer != nullptr) this->btSettleTimer->stop();
				} else {
					return;
				}
			}
			const bool newOn = hwOn;
			QString newDev;

			if (newOn) {
				NSArray* devs = [IOBluetoothDevice pairedDevices];
				for (IOBluetoothDevice* dev in devs) {
					if ([dev isConnected]) {
						NSString* name = dev.name ?: dev.addressString;
						if (name != nil && name.length > 0) {
							newDev = QString::fromNSString(name);
							break;
						}
					}
				}
			}

			if (newAvail != this->bluetoothAvailable || newOn != this->bluetoothOn
			    || newDev != this->bluetoothDevice)
			{
				this->bluetoothAvailable = newAvail;
				this->bluetoothOn = newOn;
				this->bluetoothDevice = newDev;
				emit this->q->bluetoothChanged();
			}
		}
	}

	void setupObservers() {
		QPointer<SystemStatus> qPtr(this->q);
		auto aliveFlag = this->alive;

		this->delegate = [QsSystemStatusDelegate new];
		this->delegate.target = qPtr;
		this->delegate.onNetwork = ^(bool ssidOrLinkChanged) {
			if (ssidOrLinkChanged) {
				this->airPortDirty.store(true, std::memory_order_release);
			}
			QMetaObject::invokeMethod(
			    QCoreApplication::instance(),
			    [this, qPtr, aliveFlag] {
				    if (!qPtr || !aliveFlag->load(std::memory_order_acquire)) return;
				    this->updateNetwork();
			    },
			    Qt::QueuedConnection
			);
		};
		this->delegate.onBluetooth = ^{
			QMetaObject::invokeMethod(
			    QCoreApplication::instance(),
			    [this, qPtr, aliveFlag] {
				    if (!qPtr || !aliveFlag->load(std::memory_order_acquire)) return;
				    this->updateBluetooth();
			    },
			    Qt::QueuedConnection
			);
		};

		// CoreWLAN event monitor
		CWWiFiClient* cw = [CWWiFiClient sharedWiFiClient];
		cw.delegate = this->delegate;
		NSError* cwErr = nil;
		[cw startMonitoringEventWithType:CWEventTypePowerDidChange error:&cwErr];
		[cw startMonitoringEventWithType:CWEventTypeSSIDDidChange error:&cwErr];
		[cw startMonitoringEventWithType:CWEventTypeLinkDidChange error:&cwErr];

		// SCDynamicStore global route + per-interface AirPort/Link changes (immediate, zero polling)
		SCDynamicStoreContext ctx {0, this, nullptr, nullptr, nullptr};
		this->scStore = SCDynamicStoreCreate(
		    kCFAllocatorDefault,
		    CFSTR("org.quickshell.SystemStatus"),
		    [](SCDynamicStoreRef, CFArrayRef changedKeys, void* info) {
			    auto* self = static_cast<Impl*>(info);
			    if (!self->alive->load(std::memory_order_acquire)) return;
			    bool airPortChanged = false;
			    if (changedKeys != nullptr) {
				    const CFIndex n = CFArrayGetCount(changedKeys);
				    for (CFIndex i = 0; i < n; i++) {
					    auto* k = static_cast<CFStringRef>(CFArrayGetValueAtIndex(changedKeys, i));
					    if (k != nullptr && CFStringFind(k, CFSTR("/AirPort"), 0).location != kCFNotFound) {
						    airPortChanged = true;
						    break;
					    }
				    }
			    }
			    if (self->delegate != nil && self->delegate.onNetwork) {
				    self->delegate.onNetwork(airPortChanged);
			    }
		    },
		    &ctx
		);
		if (this->scStore != nullptr) {
			CFArrayRef keys = (__bridge CFArrayRef) @[
				@"State:/Network/Global/IPv4",
				@"State:/Network/Global/IPv6"
			];
			CFArrayRef patterns = (__bridge CFArrayRef) @[
				@"State:/Network/Interface/.*/(AirPort|Link)"
			];
			SCDynamicStoreSetNotificationKeys(this->scStore, keys, patterns);
			SCDynamicStoreSetDispatchQueue(this->scStore, dispatch_get_main_queue());
		}

		// Touch defaultController first so IOBluetooth initializes its notification port
		(void)[IOBluetoothHostController defaultController];

		// IOBluetooth power & connect/disconnect notifications
		auto* nc = [NSNotificationCenter defaultCenter];
		auto* dnc = [NSDistributedNotificationCenter defaultCenter];
		QsSystemStatusDelegate* del = this->delegate;
		auto btBlock = ^(NSNotification*) {
			if (!aliveFlag->load(std::memory_order_acquire)) return;
			if (del != nil && del.onBluetooth) del.onBluetooth();
		};
		this->btOnObs = [nc addObserverForName:IOBluetoothHostControllerPoweredOnNotification
		                                object:nil
		                                 queue:nil
		                            usingBlock:btBlock];
		this->btOffObs = [nc addObserverForName:IOBluetoothHostControllerPoweredOffNotification
		                                 object:nil
		                                  queue:nil
		                             usingBlock:btBlock];
		this->btDistOnObs = [dnc addObserverForName:IOBluetoothHostControllerPoweredOnNotification
		                                     object:nil
		                                      queue:nil
		                                 usingBlock:btBlock];
		this->btDistOffObs = [dnc addObserverForName:IOBluetoothHostControllerPoweredOffNotification
		                                      object:nil
		                                       queue:nil
		                                  usingBlock:btBlock];
		this->btConnectNotif = [IOBluetoothDevice registerForConnectNotifications:this->delegate
		                                                                 selector:@selector(onBtConnect:device:)];
		for (IOBluetoothDevice* dev in [IOBluetoothDevice pairedDevices]) {
			if ([dev isConnected]) {
				[dev registerForDisconnectNotification:this->delegate
				                              selector:@selector(onBtDisconnect:device:)];
			}
		}

		// NSWorkspace app launch/terminate/hide/unhide notifications for tray items
		auto* wsNc = [NSWorkspace sharedWorkspace].notificationCenter;
		auto trayBlock = ^(NSNotification*) {
			QMetaObject::invokeMethod(
			    QCoreApplication::instance(),
			    [this, qPtr, aliveFlag] {
				    if (!qPtr || !aliveFlag->load(std::memory_order_acquire)) return;
				    this->trayRevision++;
				    emit this->q->trayAppsChanged();
			    },
			    Qt::QueuedConnection
			);
		};
		this->wsLaunchObs = [wsNc addObserverForName:NSWorkspaceDidLaunchApplicationNotification
		                                      object:nil
		                                       queue:nil
		                                  usingBlock:trayBlock];
		this->wsTermObs = [wsNc addObserverForName:NSWorkspaceDidTerminateApplicationNotification
		                                    object:nil
		                                     queue:nil
		                                usingBlock:trayBlock];
		this->wsHideObs = [wsNc addObserverForName:NSWorkspaceDidHideApplicationNotification
		                                    object:nil
		                                     queue:nil
		                                usingBlock:trayBlock];
		this->wsUnhideObs = [wsNc addObserverForName:NSWorkspaceDidUnhideApplicationNotification
		                                      object:nil
		                                       queue:nil
		                                  usingBlock:trayBlock];

		// Rare 30s safety refresh (0 subprocesses, ~0.05 ms) for apps that mutate activationPolicy after launch
		this->traySafetyTimer = new QTimer(this->q);
		this->traySafetyTimer->setInterval(30000);
		this->traySafetyTimer->setTimerType(Qt::VeryCoarseTimer);
		QObject::connect(this->traySafetyTimer, &QTimer::timeout, this->q, [this] {
			this->trayRevision++;
			emit this->q->trayAppsChanged();
		});
		this->traySafetyTimer->start();
	}

	void teardown() {
		this->alive->store(false, std::memory_order_release);

		if (this->btSettleTimer != nullptr) {
			this->btSettleTimer->stop();
		}
		if (this->traySafetyTimer != nullptr) {
			this->traySafetyTimer->stop();
		}
		if (this->ssidFallbackProc != nullptr && this->ssidFallbackProc->state() != QProcess::NotRunning) {
			this->ssidFallbackProc->kill();
			this->ssidFallbackProc->waitForFinished(200);
		}

		CWWiFiClient* cw = [CWWiFiClient sharedWiFiClient];
		[cw stopMonitoringAllEventsAndReturnError:nil];
		if (cw.delegate == this->delegate) cw.delegate = nil;

		if (this->scStore != nullptr) {
			SCDynamicStoreSetDispatchQueue(this->scStore, nullptr);
			CFRelease(this->scStore);
			this->scStore = nullptr;
		}

		if (this->btConnectNotif != nil) {
			[this->btConnectNotif unregister];
			this->btConnectNotif = nil;
		}

		auto* nc = [NSNotificationCenter defaultCenter];
		if (this->btOnObs != nil) {
			[nc removeObserver:this->btOnObs];
			this->btOnObs = nil;
		}
		if (this->btOffObs != nil) {
			[nc removeObserver:this->btOffObs];
			this->btOffObs = nil;
		}
		auto* dnc = [NSDistributedNotificationCenter defaultCenter];
		if (this->btDistOnObs != nil) {
			[dnc removeObserver:this->btDistOnObs];
			this->btDistOnObs = nil;
		}
		if (this->btDistOffObs != nil) {
			[dnc removeObserver:this->btDistOffObs];
			this->btDistOffObs = nil;
		}

		auto* wsNc = [NSWorkspace sharedWorkspace].notificationCenter;
		for (id obs: {this->wsLaunchObs, this->wsTermObs, this->wsHideObs, this->wsUnhideObs}) {
			if (obs != nil) [wsNc removeObserver:obs];
		}
		this->wsLaunchObs = nil;
		this->wsTermObs = nil;
		this->wsHideObs = nil;
		this->wsUnhideObs = nil;
		this->delegate = nil;
	}
};

SystemStatus::SystemStatus(QObject* parent): QObject(parent), d(std::make_unique<Impl>()) {
	this->d->q = this;
	this->d->setupObservers();
	this->d->updateNetwork();
	this->d->updateBluetooth();
}

SystemStatus::~SystemStatus() {
	this->d->teardown();
}

bool SystemStatus::wifiOn() const { return this->d->wifiOn; }
QString SystemStatus::wifiSsid() const { return this->d->wifiSsid; }
QString SystemStatus::wifiInterface() const { return this->d->wifiInterface; }
bool SystemStatus::ethernetConnected() const { return this->d->ethernetConnected; }
bool SystemStatus::bluetoothAvailable() const { return this->d->bluetoothAvailable; }
bool SystemStatus::bluetoothOn() const { return this->d->bluetoothOn; }
QString SystemStatus::bluetoothDevice() const { return this->d->bluetoothDevice; }
int SystemStatus::trayRevision() const { return this->d->trayRevision; }

void SystemStatus::refreshNetwork() {
	this->d->updateNetwork();
}

void SystemStatus::refreshBluetooth() {
	this->d->updateBluetooth();
}

void SystemStatus::refreshAll() {
	this->refreshNetwork();
	this->refreshBluetooth();
}

bool SystemStatus::setWifiPower(bool on) {
	@autoreleasepool {
		const QString ifName = this->d->wifiInterface.isEmpty() ? QStringLiteral("en0") : this->d->wifiInterface;
		CWInterface* iface = [[CWWiFiClient sharedWiFiClient] interfaceWithName:ifName.toNSString()];
		NSError* err = nil;
		if (iface != nil && [iface setPower:on error:&err]) {
			this->d->updateNetwork();
			return true;
		}
		auto* proc = new QProcess(this);
		QObject::connect(
		    proc,
		    QOverload<int, QProcess::ExitStatus>::of(&QProcess::finished),
		    this,
		    [this, proc](int, QProcess::ExitStatus) {
			    proc->deleteLater();
			    this->d->airPortDirty.store(true, std::memory_order_release);
			    this->d->updateNetwork();
		    }
		);
		proc->start(
		    QStringLiteral("/usr/sbin/networksetup"),
		    {QStringLiteral("-setairportpower"), ifName, on ? QStringLiteral("on") : QStringLiteral("off")}
		);
		return true;
	}
}

bool SystemStatus::setBluetoothPower(bool on) {
	this->d->btSettleTarget = on;
	this->d->btSettleTicks = 15;
	if (this->d->bluetoothOn != on) {
		this->d->bluetoothOn = on;
		if (!on) this->d->bluetoothDevice.clear();
		emit this->bluetoothChanged();
	}
	IOBluetoothPreferenceSetControllerPowerState(on ? 1 : 0);
	if (this->d->btSettleTimer == nullptr) {
		this->d->btSettleTimer = new QTimer(this);
		this->d->btSettleTimer->setInterval(200);
		QObject::connect(this->d->btSettleTimer, &QTimer::timeout, this, [this] {
			if (this->d->btSettleTicks > 0) --this->d->btSettleTicks;
			if (this->d->btSettleTicks <= 0) this->d->btSettleTimer->stop();
			this->d->updateBluetooth();
		});
	}
	this->d->btSettleTimer->start();
	return true;
}

QVariantMap SystemStatus::readNetBytes() const {
	quint64 rx = 0;
	quint64 tx = 0;
	QSet<QString> seen;

	struct ifaddrs* ifa = nullptr;
	if (getifaddrs(&ifa) == 0 && ifa != nullptr) {
		for (struct ifaddrs* p = ifa; p != nullptr; p = p->ifa_next) {
			if (p->ifa_name == nullptr || p->ifa_addr == nullptr || p->ifa_addr->sa_family != AF_LINK
			    || p->ifa_data == nullptr)
			{
				continue;
			}
			const auto name = QString::fromLatin1(p->ifa_name);
			if (seen.contains(name)) continue;
			seen.insert(name);
			if (!name.startsWith(QLatin1String("en"))) continue;
			bool ok = false;
			name.mid(2).toInt(&ok);
			if (!ok) continue;

			const auto* data = static_cast<const struct if_data*>(p->ifa_data);
			rx += data->ifi_ibytes;
			tx += data->ifi_obytes;
		}
		freeifaddrs(ifa);
	}

	QVariantMap res;
	res.insert(QStringLiteral("rx"), static_cast<double>(rx));
	res.insert(QStringLiteral("tx"), static_cast<double>(tx));
	return res;
}

QVariantList SystemStatus::listTrayApps(const QStringList& extraIds) const {
	QVariantList out;
	@autoreleasepool {
		QSet<QString> extraSet;
		for (const auto& id: extraIds) {
			if (!id.isEmpty()) extraSet.insert(id);
		}
		QSet<QString> seen;

		auto appendStatic = [&](const QString& id, const QString& title, const QString& icon, const QString& path) {
			QVariantMap item;
			item.insert(QStringLiteral("id"), id);
			item.insert(QStringLiteral("title"), title);
			item.insert(QStringLiteral("icon"), icon);
			item.insert(QStringLiteral("bundleId"), id);
			item.insert(QStringLiteral("path"), path);
			item.insert(QStringLiteral("pid"), 0);
			item.insert(QStringLiteral("policy"), QStringLiteral("system"));
			item.insert(QStringLiteral("status"), 1);
			out.append(item);
			seen.insert(id);
		};

		appendStatic(
		    QStringLiteral("com.apple.menubar.peek"),
		    QStringLiteral("Menu Bar"),
		    QStringLiteral("image://icon/Mission Control"),
		    QStringLiteral("/System/Applications/Mission Control.app")
		);
		appendStatic(
		    QStringLiteral("com.apple.controlcenter"),
		    QStringLiteral("Control Center"),
		    QStringLiteral("image://icon/com.apple.controlcenter"),
		    QStringLiteral("/System/Library/CoreServices/ControlCenter.app")
		);

		for (NSRunningApplication* app in [NSWorkspace sharedWorkspace].runningApplications) {
			if (!shouldIncludeApp(app, extraSet)) continue;
			NSString* bid = app.bundleIdentifier ?: @"";
			NSString* name = app.localizedName ?: @"";
			NSString* nsId = bid.length > 0 ? bid : name;
			if (nsId.length == 0) continue;

			const QString qId = QString::fromNSString(nsId);
			if (seen.contains(qId)) continue;
			seen.insert(qId);

			NSString* path = app.bundleURL.path ?: app.executableURL.path ?: @"";
			const QString policy = (app.activationPolicy == NSApplicationActivationPolicyAccessory)
			                         ? QStringLiteral("accessory")
			                         : QStringLiteral("regular");

			QVariantMap item;
			item.insert(QStringLiteral("id"), qId);
			item.insert(QStringLiteral("title"), QString::fromNSString(name));
			item.insert(QStringLiteral("icon"), QStringLiteral("image://icon/") + qId);
			item.insert(QStringLiteral("bundleId"), QString::fromNSString(bid));
			item.insert(QStringLiteral("path"), QString::fromNSString(path));
			item.insert(QStringLiteral("pid"), static_cast<int>(app.processIdentifier));
			item.insert(QStringLiteral("policy"), policy);
			item.insert(QStringLiteral("status"), 1);
			out.append(item);
		}
	}
	return out;
}

void SystemStatus::activateApp(const QString& target, int pid) const {
	@autoreleasepool {
		if (target == QLatin1String("com.apple.controlcenter")) {
			NSURL* url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.ControlCenter-Settings.extension"];
			if (url != nil) [[NSWorkspace sharedWorkspace] openURL:url];
			return;
		}

		if (pid > 0) {
			NSRunningApplication* app = [NSRunningApplication runningApplicationWithProcessIdentifier:static_cast<pid_t>(pid)];
			if (app != nil) {
				[app activateWithOptions:0];
				return;
			}
		}

		NSString* nsTarget = target.toNSString();
		for (NSRunningApplication* app in [NSWorkspace sharedWorkspace].runningApplications) {
			if ([app.bundleIdentifier isEqualToString:nsTarget] || [app.localizedName isEqualToString:nsTarget]) {
				[app activateWithOptions:0];
				return;
			}
		}

		NSURL* url = target.contains('.')
		               ? [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:nsTarget]
		               : nil;
		if (url != nil) {
			auto* cfg = [NSWorkspaceOpenConfiguration configuration];
			[[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:cfg completionHandler:nil];
		}
	}
}

void SystemStatus::quitApp(const QString& target, int pid) const {
	@autoreleasepool {
		if (pid > 0) {
			NSRunningApplication* app = [NSRunningApplication runningApplicationWithProcessIdentifier:static_cast<pid_t>(pid)];
			if (app != nil) {
				[app terminate];
				return;
			}
		}

		NSString* nsTarget = target.toNSString();
		for (NSRunningApplication* app in [NSWorkspace sharedWorkspace].runningApplications) {
			if ([app.bundleIdentifier isEqualToString:nsTarget] || [app.localizedName isEqualToString:nsTarget]) {
				[app terminate];
				return;
			}
		}
	}
}

} // namespace qs::cocoa

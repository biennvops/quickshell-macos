#include "privacymonitor.hpp"

#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreMediaIO/CoreMediaIO.h>
#import <AppKit/AppKit.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <libproc.h>

#include <Block.h>
#include <dispatch/dispatch.h>

#include <qcoreapplication.h>
#include <qdir.h>
#include <qfileinfo.h>
#include <qjsondocument.h>
#include <qjsonobject.h>
#include <qjsonarray.h>
#include <qlocalsocket.h>
#include <qmetaobject.h>
#include <qpointer.h>
#include <qprocess.h>
#include <qstandardpaths.h>
#include <qtimer.h>
#include <atomic>
#include <memory>
#include <vector>
#include <set>
#include <string>

namespace qs::cocoa {

static const char* SOCKET_PATH = "/tmp/sekaipop_privacy.socket";

static pid_t find_systemstatusd_pid() {
	pid_t pids[1024];
	int bytes = proc_listpids(PROC_ALL_PIDS, 0, pids, sizeof(pids));
	if (bytes <= 0) return 0;
	int count = bytes / static_cast<int>(sizeof(pid_t));
	for (int i = 0; i < count; i++) {
		if (pids[i] <= 0 || pids[i] == getpid()) continue;
		char path_buf[PROC_PIDPATHINFO_MAXSIZE];
		if (proc_pidpath(pids[i], path_buf, sizeof(path_buf)) > 0) {
			if (strstr(path_buf, "systemstatusd")) return pids[i];
		}
	}
	return 0;
}

static QString resolvePrivacyProbePath() {
	const QString appDir = QCoreApplication::applicationDirPath();
	if (!appDir.isEmpty()) {
		const QString bundleSibling = QDir::cleanPath(appDir + QStringLiteral("/../../../bin/qs-privacy-probe"));
		if (QFileInfo(bundleSibling).isExecutable()) {
			return bundleSibling;
		}
	}
	const QString fromPath = QStandardPaths::findExecutable(QStringLiteral("qs-privacy-probe"));
	if (!fromPath.isEmpty()) {
		return fromPath;
	}
	const QString localBin = QDir::homePath() + QStringLiteral("/.local/bin/qs-privacy-probe");
	if (QFileInfo(localBin).isExecutable()) {
		return localBin;
	}
	const QString usrLocalBin = QStringLiteral("/usr/local/bin/qs-privacy-probe");
	if (QFileInfo(usrLocalBin).isExecutable()) {
		return usrLocalBin;
	}
	return QStringLiteral("qs-privacy-probe");
}

class PrivacyPrivate {
public:
	Privacy* q;
	QLocalSocket* socket = nullptr;
	QTimer* reconnectTimer = nullptr;
	QProcess* probeProcess = nullptr;
	void* wsLaunchObserver = nullptr;
	void* wsTermObserver = nullptr;

	bool micLive = false;
	bool cameraLive = false;
	bool screenLive = false;
	bool audioLive = false;
	bool nativeSuppressed = false;

	QStringList micApps;
	QStringList cameraApps;
	QStringList screenApps;
	QStringList audioApps;

	std::vector<CMIODeviceID> monitoredCameraDevices;
	void* systemCameraDevicesListener = nullptr;
	void* cameraDeviceListener = nullptr;
	std::vector<AudioDeviceID> monitoredAudioDevices;
	void* systemDevicesListener = nullptr;
	void* audioDeviceListener = nullptr;
	std::shared_ptr<std::atomic<bool>> alive = std::make_shared<std::atomic<bool>>(true);

	void checkInitialNativeSuppressed() {
		QProcess proc;
		proc.start(resolvePrivacyProbePath(), {QStringLiteral("--status-native")});
		if (proc.waitForFinished(1500)) {
			nativeSuppressed = proc.readAllStandardOutput().contains("suppressed");
		}
	}

	void setupSocket() {
		socket = new QLocalSocket(q);
		reconnectTimer = new QTimer(q);
		reconnectTimer->setInterval(10000);

		QObject::connect(socket, &QLocalSocket::readyRead, q, [this] {
			while (socket->canReadLine()) {
				QByteArray line = socket->readLine().trimmed();
				if (!line.isEmpty()) {
					parseJson(line, false);
				}
			}
		});

		QObject::connect(socket, &QLocalSocket::connected, q, [this] {
			reconnectTimer->stop();
		});

		QObject::connect(socket, &QLocalSocket::disconnected, q, [this] {
			reconnectTimer->setInterval(QFileInfo::exists(QString::fromUtf8(SOCKET_PATH)) ? 2000 : 10000);
			if (!reconnectTimer->isActive()) {
				reconnectTimer->start();
			}
			checkCameraDevices();
			checkAudioDevices();
			checkScreenCapture();
		});

		QObject::connect(socket, &QLocalSocket::errorOccurred, q, [this](QLocalSocket::LocalSocketError) {
			reconnectTimer->setInterval(QFileInfo::exists(QString::fromUtf8(SOCKET_PATH)) ? 2000 : 10000);
			if (!reconnectTimer->isActive()) {
				reconnectTimer->start();
			}
		});

		QObject::connect(reconnectTimer, &QTimer::timeout, q, [this] {
			if (socket->state() == QLocalSocket::UnconnectedState) {
				if (QFileInfo::exists(QString::fromUtf8(SOCKET_PATH))) {
					reconnectTimer->setInterval(2000);
					socket->connectToServer(QString::fromUtf8(SOCKET_PATH));
				} else {
					reconnectTimer->setInterval(10000);
				}
			}
		});

		if (QFileInfo::exists(QString::fromUtf8(SOCKET_PATH))) {
			socket->connectToServer(QString::fromUtf8(SOCKET_PATH));
		} else {
			reconnectTimer->start();
		}
	}

	void parseJson(const QByteArray& line, bool fromProbe) {
		QJsonDocument doc = QJsonDocument::fromJson(line);
		if (!doc.isObject()) return;
		QJsonObject obj = doc.object();

		bool changed = false;

		auto parseList = [](const QJsonValue& val) -> QStringList {
			QStringList list;
			if (val.isArray()) {
				for (const auto& item : val.toArray()) {
					if (item.isString()) list.append(item.toString());
				}
			}
			return list;
		};

		if (obj.contains("mic")) {
			QStringList m = parseList(obj["mic"]);
			bool ml = !m.isEmpty();
			// When refining from an on-demand probe while hardware mic is already active,
			// only adopt non-empty attributions so we don't clobber live hardware state
			// or resurrect a sensor that stopped before the probe exited.
			if (!fromProbe) {
				if (ml != micLive || m != micApps) {
					micLive = ml;
					micApps = m;
					changed = true;
				}
			} else if (micLive && ml && m != micApps) {
				micApps = m;
				changed = true;
			}
		}

		if (obj.contains("camera")) {
			QStringList c = parseList(obj["camera"]);
			bool cl = !c.isEmpty();
			if (!fromProbe) {
				if (cl != cameraLive || c != cameraApps) {
					cameraLive = cl;
					cameraApps = c;
					changed = true;
				}
			} else if (cameraLive && cl && c != cameraApps) {
				cameraApps = c;
				changed = true;
			}
		}

		if (obj.contains("screen")) {
			QStringList s = parseList(obj["screen"]);
			bool sl = !s.isEmpty();
			if (sl != screenLive || s != screenApps) {
				screenLive = sl;
				screenApps = s;
				changed = true;
			}
		}

		if (obj.contains("audio")) {
			QStringList a = parseList(obj["audio"]);
			bool al = !a.isEmpty();
			if (al != audioLive || a != audioApps) {
				audioLive = al;
				audioApps = a;
				changed = true;
			}
		}

		if (changed) {
			emit q->privacyChanged();
		}
	}

	static bool isOwnTapDevice(AudioDeviceID dev) {
		CFStringRef uid = nullptr;
		UInt32 uidSize = sizeof(uid);
		AudioObjectPropertyAddress uidAddr = {
			.mSelector = kAudioDevicePropertyDeviceUID,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		if (AudioObjectGetPropertyData(dev, &uidAddr, 0, NULL, &uidSize, &uid) != noErr || uid == nullptr) {
			return false;
		}
		bool own = CFStringHasPrefix(uid, CFSTR("org.quickshell."));
		CFRelease(uid);
		return own;
	}

	QStringList resolveActiveMicApps() {
		std::set<pid_t> pids;
		uid_t currentUid = getuid();

		// Method 1: Scan systemstatusd's in-memory audit tokens for active recording sessions
		pid_t status_pid = find_systemstatusd_pid();
		if (status_pid > 0) {
			mach_port_t task = MACH_PORT_NULL;
			if (task_for_pid(mach_task_self(), status_pid, &task) == KERN_SUCCESS && task != MACH_PORT_NULL) {
				mach_vm_address_t scan_addr = 0;
				mach_vm_size_t scan_size = 0;
				vm_region_basic_info_data_64_t info;
				mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
				mach_port_t obj;

				while (mach_vm_region(task, &scan_addr, &scan_size, VM_REGION_BASIC_INFO_64,
				                      (vm_region_info_t)&info, &count, &obj) == KERN_SUCCESS) {
					if ((info.protection & VM_PROT_READ) && (info.protection & VM_PROT_WRITE) && scan_size < 5*1024*1024) {
						vm_offset_t data = 0;
						mach_msg_type_number_t data_cnt = 0;
						if (mach_vm_read(task, scan_addr, scan_size, &data, &data_cnt) == KERN_SUCCESS) {
							const auto* u32 = reinterpret_cast<const uint32_t*>(data);
							size_t n = data_cnt / 4;
							for (size_t i = 0; i < n - 8; i++) {
								if (u32[i] == currentUid && u32[i+1] == currentUid && u32[i+2] == 20 && u32[i+3] == currentUid && u32[i+4] == 20) {
									auto p = static_cast<pid_t>(u32[i+5]);
									if (p > 0 && p < 100000 && p != getpid() && p != status_pid) {
										pids.insert(p);
									}
								}
							}
							vm_deallocate(mach_task_self(), data, data_cnt);
						}
					}
					scan_addr += scan_size;
				}
				mach_port_deallocate(mach_task_self(), task);
			}
		}

		// Method 2: Query CoreAudio AudioProcess objects with active input IO on non-tap input devices
		if (pids.empty()) {
			AudioObjectPropertyAddress procsAddr = {
				.mSelector = kAudioHardwarePropertyProcessObjectList,
				.mScope = kAudioObjectPropertyScopeGlobal,
				.mElement = kAudioObjectPropertyElementMain
			};
			UInt32 size = 0;
			if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &procsAddr, 0, NULL, &size) == noErr && size > 0) {
				std::vector<AudioObjectID> procs(size / sizeof(AudioObjectID));
				if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &procsAddr, 0, NULL, &size, procs.data()) == noErr) {
					for (AudioObjectID procObj : procs) {
						UInt32 isRunningInput = 0;
						UInt32 runSize = sizeof(isRunningInput);
						AudioObjectPropertyAddress runAddr = {
							.mSelector = kAudioProcessPropertyIsRunningInput,
							.mScope = kAudioObjectPropertyScopeGlobal,
							.mElement = kAudioObjectPropertyElementMain
						};
						if (AudioObjectGetPropertyData(procObj, &runAddr, 0, NULL, &runSize, &isRunningInput) != noErr || isRunningInput == 0) {
							continue;
						}

						AudioObjectPropertyAddress devsAddr = {
							.mSelector = kAudioProcessPropertyDevices,
							.mScope = kAudioObjectPropertyScopeInput,
							.mElement = kAudioObjectPropertyElementMain
						};
						UInt32 devsSize = 0;
						if (AudioObjectGetPropertyDataSize(procObj, &devsAddr, 0, NULL, &devsSize) != noErr || devsSize == 0) {
							continue;
						}
						std::vector<AudioDeviceID> devs(devsSize / sizeof(AudioDeviceID));
						if (AudioObjectGetPropertyData(procObj, &devsAddr, 0, NULL, &devsSize, devs.data()) != noErr) {
							continue;
						}
						bool hasNonTapInputDevice = false;
						for (AudioDeviceID dev : devs) {
							if (!isOwnTapDevice(dev)) {
								hasNonTapInputDevice = true;
								break;
							}
						}
						if (!hasNonTapInputDevice) continue;

						pid_t p = 0;
						UInt32 pidSize = sizeof(p);
						AudioObjectPropertyAddress pidAddr = {
							.mSelector = kAudioProcessPropertyPID,
							.mScope = kAudioObjectPropertyScopeGlobal,
							.mElement = kAudioObjectPropertyElementMain
						};
						if (AudioObjectGetPropertyData(procObj, &pidAddr, 0, NULL, &pidSize, &p) == noErr && p > 0 && p != getpid()) {
							pids.insert(p);
						}
					}
				}
			}
		}

		QStringList names;
		for (pid_t p : pids) {
			char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
			char name[256] = {0};
			proc_pidpath(p, path, sizeof(path));
			proc_name(p, name, sizeof(name));

			if (strstr(path, "quickshell") || strstr(path, "Quickshell")) continue;
			if (strstr(path, "ContinuityCaptureAgent")) continue;

			if (strstr(path, "com.apple.WebKit.GPU")) {
				if (!names.contains("Safari")) names.append("Safari");
				continue;
			}

			NSRunningApplication* app = [NSRunningApplication runningApplicationWithProcessIdentifier:p];
			if (app && app.localizedName) {
				QString n = QString::fromNSString(app.localizedName);
				if (!names.contains(n)) names.append(n);
			} else if (name[0]) {
				QString n = QString::fromUtf8(name);
				if (!names.contains(n)) names.append(n);
			}
		}

		if (names.isEmpty()) names.append("Microphone");
		return names;
	}

	QStringList resolveActiveCameraApps() {
		auto isKnownCameraApp = [](NSRunningApplication* app) {
			NSString* bid = [app bundleIdentifier];
			return [bid isEqualToString:@"com.apple.FaceTime"] ||
			       [bid isEqualToString:@"com.apple.PhotoBooth"] ||
			       [bid isEqualToString:@"us.zoom.xos"] ||
			       [bid isEqualToString:@"com.microsoft.teams2"] ||
			       [bid isEqualToString:@"com.google.Chrome"] ||
			       [bid isEqualToString:@"org.mozilla.firefox"] ||
			       [bid isEqualToString:@"com.obsproject.obs-studio"];
		};

		NSArray<NSRunningApplication*>* apps = [[NSWorkspace sharedWorkspace] runningApplications];
		// Prefer the active known camera app so a background browser doesn't shadow Photo Booth / FaceTime.
		for (NSRunningApplication* app in apps) {
			if ([app isActive] && isKnownCameraApp(app)) {
				return QStringList{QString::fromNSString(app.localizedName)};
			}
		}
		for (NSRunningApplication* app in apps) {
			if (!app.isHidden && isKnownCameraApp(app)) {
				return QStringList{QString::fromNSString(app.localizedName)};
			}
		}
		NSRunningApplication* front = [[NSWorkspace sharedWorkspace] frontmostApplication];
		if (front && front.localizedName) {
			return QStringList{QString::fromNSString(front.localizedName)};
		}
		return QStringList{"Camera"};
	}

	void setupProbeProcess() {
		probeProcess = new QProcess(q);
		QObject::connect(probeProcess, &QProcess::finished, q, [this](int exitCode, QProcess::ExitStatus exitStatus) {
			if (socket && socket->state() == QLocalSocket::ConnectedState) return;
			if (exitStatus == QProcess::NormalExit && exitCode == 0) {
				QByteArray out = probeProcess->readAllStandardOutput();
				int idx = out.indexOf('{');
				if (idx >= 0) {
					parseJson(out.mid(idx), true);
					return;
				}
			}
			checkCameraDevices();
			checkAudioDevices();
			checkScreenCapture();
		});
		QObject::connect(probeProcess, &QProcess::errorOccurred, q, [this](QProcess::ProcessError) {
			if (socket && socket->state() == QLocalSocket::ConnectedState) return;
			checkCameraDevices();
			checkAudioDevices();
			checkScreenCapture();
		});
	}

	void queryPrivacyProbeAsync() {
		if (!probeProcess) setupProbeProcess();
		if (probeProcess->state() != QProcess::NotRunning) return;
		probeProcess->start(resolvePrivacyProbePath(), {QStringLiteral("--systemstatusd-only")});
	}

	static bool isCameraInputDevice(CMIODeviceID dev) {
		CMIOObjectPropertyAddress streamAddr = {
			.mSelector = kCMIODevicePropertyStreams,
			.mScope = kCMIODevicePropertyScopeInput,
			.mElement = kCMIOObjectPropertyElementMain
		};
		UInt32 streamSize = 0;
		return CMIOObjectGetPropertyDataSize(dev, &streamAddr, 0, nullptr, &streamSize) == noErr && streamSize > 0;
	}

	static std::vector<CMIODeviceID> getCameraDevices() {
		CMIOObjectPropertyAddress devsAddr = {
			.mSelector = kCMIOHardwarePropertyDevices,
			.mScope = kCMIOObjectPropertyScopeGlobal,
			.mElement = kCMIOObjectPropertyElementMain
		};
		UInt32 size = 0;
		if (CMIOObjectGetPropertyDataSize(kCMIOObjectSystemObject, &devsAddr, 0, nullptr, &size) != noErr || size == 0) {
			return {};
		}
		std::vector<CMIODeviceID> allDevs(size / sizeof(CMIODeviceID));
		UInt32 used = 0;
		if (CMIOObjectGetPropertyData(kCMIOObjectSystemObject, &devsAddr, 0, nullptr, size, &used, allDevs.data()) != noErr) {
			return {};
		}
		allDevs.resize(used / sizeof(CMIODeviceID));
		return allDevs;
	}

	void removeCameraDeviceListeners() {
		if (cameraDeviceListener == nullptr) {
			monitoredCameraDevices.clear();
			return;
		}
		auto block = (CMIOObjectPropertyListenerBlock)cameraDeviceListener;
		CMIOObjectPropertyAddress classAddr = {
			.mSelector = kCMIOObjectPropertyClass,
			.mScope = kCMIOObjectPropertyScopeGlobal,
			.mElement = kCMIOObjectPropertyElementMain
		};
		CMIOObjectPropertyAddress runAddr = {
			.mSelector = kCMIODevicePropertyDeviceIsRunningSomewhere,
			.mScope = kCMIOObjectPropertyScopeGlobal,
			.mElement = kCMIOObjectPropertyElementMain
		};
		dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
		for (CMIODeviceID dev : monitoredCameraDevices) {
			if (CMIOObjectHasProperty(dev, &classAddr)) {
				CMIOObjectRemovePropertyListenerBlock(dev, &runAddr, queue, block);
			}
		}
		monitoredCameraDevices.clear();
	}

	void syncCameraDeviceListeners() {
		removeCameraDeviceListeners();
		if (cameraDeviceListener == nullptr) return;

		CMIOObjectPropertyAddress runAddr = {
			.mSelector = kCMIODevicePropertyDeviceIsRunningSomewhere,
			.mScope = kCMIOObjectPropertyScopeGlobal,
			.mElement = kCMIOObjectPropertyElementMain
		};
		auto block = (CMIOObjectPropertyListenerBlock)cameraDeviceListener;
		dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);

		for (CMIODeviceID dev : getCameraDevices()) {
			if (!isCameraInputDevice(dev)) continue;
			if (CMIOObjectAddPropertyListenerBlock(dev, &runAddr, queue, block) == noErr) {
				monitoredCameraDevices.push_back(dev);
			}
		}
	}

	void checkCameraDevices() {
		if (socket && socket->state() == QLocalSocket::ConnectedState) return;

		bool anyInUse = false;
		CMIOObjectPropertyAddress runAddr = {
			.mSelector = kCMIODevicePropertyDeviceIsRunningSomewhere,
			.mScope = kCMIOObjectPropertyScopeGlobal,
			.mElement = kCMIOObjectPropertyElementMain
		};
		for (CMIODeviceID dev : getCameraDevices()) {
			if (!isCameraInputDevice(dev)) continue;
			UInt32 isRunning = 0;
			UInt32 used = 0;
			if (CMIOObjectGetPropertyData(dev, &runAddr, 0, nullptr, sizeof(isRunning), &used, &isRunning) == noErr && isRunning != 0) {
				anyInUse = true;
				break;
			}
		}

		if (anyInUse != cameraLive) {
			cameraLive = anyInUse;
			if (anyInUse) {
				cameraApps = resolveActiveCameraApps();
				// On-demand attribution lookup via systemstatusd when camera goes live;
				// never polled periodically so CoreAudio/CMIO aren't churned while idle.
				queryPrivacyProbeAsync();
			} else {
				cameraApps.clear();
			}
			emit q->privacyChanged();
		}
	}

	void checkAudioDevices() {
		if (socket && socket->state() == QLocalSocket::ConnectedState) return;

		AudioObjectPropertyAddress devsAddr = {
			.mSelector = kAudioHardwarePropertyDevices,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		UInt32 size = 0;
		if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devsAddr, 0, NULL, &size) != noErr || size == 0) return;

		int count = size / sizeof(AudioDeviceID);
		std::vector<AudioDeviceID> allDevs(count);
		if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devsAddr, 0, NULL, &size, allDevs.data()) != noErr) return;

		bool anyRunning = false;
		for (AudioDeviceID dev : allDevs) {
			if (isOwnTapDevice(dev)) continue;
			AudioObjectPropertyAddress streamAddr = {
				.mSelector = kAudioDevicePropertyStreams,
				.mScope = kAudioObjectPropertyScopeInput,
				.mElement = kAudioObjectPropertyElementMain
			};
			UInt32 streamSize = 0;
			AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, NULL, &streamSize);
			if (streamSize == 0) continue; // Output only device

			UInt32 isRunning = 0;
			UInt32 runSize = sizeof(isRunning);
			AudioObjectPropertyAddress runAddr = {
				.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
				.mScope = kAudioObjectPropertyScopeGlobal,
				.mElement = kAudioObjectPropertyElementMain
			};
			if (AudioObjectGetPropertyData(dev, &runAddr, 0, NULL, &runSize, &isRunning) == noErr && isRunning != 0) {
				anyRunning = true;
				break;
			}
		}

		if (anyRunning != micLive) {
			micLive = anyRunning;
			if (anyRunning) {
				micApps = resolveActiveMicApps();
				if (micApps == QStringList{"Microphone"}) {
					queryPrivacyProbeAsync();
				}
			} else {
				micApps.clear();
			}
			emit q->privacyChanged();
		} else if (anyRunning && (micApps.isEmpty() || micApps == QStringList{"Microphone"})) {
			// Refine app identity if previously generic
			QStringList resolved = resolveActiveMicApps();
			if (resolved != micApps && resolved != QStringList{"Microphone"}) {
				micApps = resolved;
				emit q->privacyChanged();
			}
		}
	}

	void checkScreenCapture() {
		if (socket && socket->state() == QLocalSocket::ConnectedState) return;

		bool screenActive = false;
		QStringList activeScreens;

		for (NSRunningApplication* app in [[NSWorkspace sharedWorkspace] runningApplications]) {
			NSString* bid = app.bundleIdentifier;
			NSString* name = app.localizedName;
			if ([bid isEqualToString:@"com.obsproject.obs-studio"] ||
			    [bid isEqualToString:@"com.apple.QuickTimePlayerX"] ||
			    [bid isEqualToString:@"com.apple.screencapture"] ||
			    [name containsString:@"Screen Recorder"]) {
				screenActive = true;
				if (name && !activeScreens.contains(QString::fromNSString(name))) {
					activeScreens.append(QString::fromNSString(name));
				}
			}
		}

		if (screenActive != screenLive || activeScreens != screenApps) {
			screenLive = screenActive;
			screenApps = activeScreens;
			emit q->privacyChanged();
		}
	}

	void removeAudioDeviceListeners() {
		if (audioDeviceListener == nullptr) {
			monitoredAudioDevices.clear();
			return;
		}
		auto block = (AudioObjectPropertyListenerBlock)audioDeviceListener;
		AudioObjectPropertyAddress classAddr = {
			.mSelector = kAudioObjectPropertyClass,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		AudioObjectPropertyAddress runAddr = {
			.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
		for (AudioDeviceID dev : monitoredAudioDevices) {
			if (AudioObjectHasProperty(dev, &classAddr)) {
				AudioObjectRemovePropertyListenerBlock(dev, &runAddr, queue, block);
			}
		}
		monitoredAudioDevices.clear();
	}

	void syncAudioDeviceListeners() {
		removeAudioDeviceListeners();
		if (audioDeviceListener == nullptr) return;

		AudioObjectPropertyAddress devsAddr = {
			.mSelector = kAudioHardwarePropertyDevices,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		UInt32 size = 0;
		if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devsAddr, 0, NULL, &size) != noErr || size == 0) return;

		int count = size / sizeof(AudioDeviceID);
		std::vector<AudioDeviceID> allDevs(count);
		if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devsAddr, 0, NULL, &size, allDevs.data()) != noErr) return;

		AudioObjectPropertyAddress runAddr = {
			.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		auto block = (AudioObjectPropertyListenerBlock)audioDeviceListener;
		dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);

		for (AudioDeviceID dev : allDevs) {
			if (isOwnTapDevice(dev)) continue;
			AudioObjectPropertyAddress streamAddr = {
				.mSelector = kAudioDevicePropertyStreams,
				.mScope = kAudioObjectPropertyScopeInput,
				.mElement = kAudioObjectPropertyElementMain
			};
			UInt32 streamSize = 0;
			AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, NULL, &streamSize);
			if (streamSize == 0) continue;

			if (AudioObjectAddPropertyListenerBlock(dev, &runAddr, queue, block) == noErr) {
				monitoredAudioDevices.push_back(dev);
			}
		}
	}

	void setupInProcessFallback() {
		QPointer<Privacy> qPtr(q);
		auto aliveFlag = alive;
		dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);

		// 1. Event-driven camera observers via CoreMediaIO (updated on device plug/unplug)
		auto camDevBlock = ^(UInt32, const CMIOObjectPropertyAddress*) {
			QMetaObject::invokeMethod(
			    QCoreApplication::instance(),
			    [this, qPtr, aliveFlag]() {
				    if (!qPtr || !aliveFlag->load(std::memory_order_acquire)) return;
				    checkCameraDevices();
			    },
			    Qt::QueuedConnection
			);
		};
		cameraDeviceListener = Block_copy(camDevBlock);

		auto camSysBlock = ^(UInt32, const CMIOObjectPropertyAddress*) {
			QMetaObject::invokeMethod(
			    QCoreApplication::instance(),
			    [this, qPtr, aliveFlag]() {
				    if (!qPtr || !aliveFlag->load(std::memory_order_acquire)) return;
				    syncCameraDeviceListeners();
				    checkCameraDevices();
			    },
			    Qt::QueuedConnection
			);
		};
		systemCameraDevicesListener = Block_copy(camSysBlock);

		CMIOObjectPropertyAddress cmioDevsAddr = {
			.mSelector = kCMIOHardwarePropertyDevices,
			.mScope = kCMIOObjectPropertyScopeGlobal,
			.mElement = kCMIOObjectPropertyElementMain
		};
		CMIOObjectAddPropertyListenerBlock(
		    kCMIOObjectSystemObject,
		    &cmioDevsAddr,
		    queue,
		    (CMIOObjectPropertyListenerBlock)systemCameraDevicesListener
		);
		syncCameraDeviceListeners();

		// 2. Event-driven microphone observers (updated on device plug/unplug)
		auto devBlock = ^(UInt32, const AudioObjectPropertyAddress*) {
			QMetaObject::invokeMethod(
			    QCoreApplication::instance(),
			    [this, qPtr, aliveFlag]() {
				    if (!qPtr || !aliveFlag->load(std::memory_order_acquire)) return;
				    checkAudioDevices();
			    },
			    Qt::QueuedConnection
			);
		};
		audioDeviceListener = Block_copy(devBlock);

		auto sysBlock = ^(UInt32, const AudioObjectPropertyAddress*) {
			QMetaObject::invokeMethod(
			    QCoreApplication::instance(),
			    [this, qPtr, aliveFlag]() {
				    if (!qPtr || !aliveFlag->load(std::memory_order_acquire)) return;
				    syncAudioDeviceListeners();
				    checkAudioDevices();
			    },
			    Qt::QueuedConnection
			);
		};
		systemDevicesListener = Block_copy(sysBlock);

		AudioObjectPropertyAddress devsAddr = {
			.mSelector = kAudioHardwarePropertyDevices,
			.mScope = kAudioObjectPropertyScopeGlobal,
			.mElement = kAudioObjectPropertyElementMain
		};
		AudioObjectAddPropertyListenerBlock(
		    kAudioObjectSystemObject,
		    &devsAddr,
		    queue,
		    (AudioObjectPropertyListenerBlock)systemDevicesListener
		);
		syncAudioDeviceListeners();

		// Immediate in-process check on startup (no periodic subprocess spawning).
		checkCameraDevices();
		checkAudioDevices();
		checkScreenCapture();

		// Event-driven screen capture app check via NSWorkspace notifications (no polling).
		auto* wsNc = [[NSWorkspace sharedWorkspace] notificationCenter];
		auto appBlock = ^(NSNotification*) {
			QMetaObject::invokeMethod(
			    QCoreApplication::instance(),
			    [this, qPtr, aliveFlag]() {
				    if (!qPtr || !aliveFlag->load(std::memory_order_acquire)) return;
				    checkScreenCapture();
			    },
			    Qt::QueuedConnection
			);
		};
		wsLaunchObserver = (void*)[[wsNc addObserverForName:NSWorkspaceDidLaunchApplicationNotification
		                                             object:nil
		                                              queue:nil
		                                         usingBlock:appBlock] retain];
		wsTermObserver = (void*)[[wsNc addObserverForName:NSWorkspaceDidTerminateApplicationNotification
		                                           object:nil
		                                            queue:nil
		                                       usingBlock:appBlock] retain];
	}

	void tearDownInProcessFallback() {
		alive->store(false, std::memory_order_release);

		auto* wsNc = [[NSWorkspace sharedWorkspace] notificationCenter];
		if (wsLaunchObserver != nullptr) {
			[wsNc removeObserver:(id)wsLaunchObserver];
			[(id)wsLaunchObserver release];
			wsLaunchObserver = nullptr;
		}
		if (wsTermObserver != nullptr) {
			[wsNc removeObserver:(id)wsTermObserver];
			[(id)wsTermObserver release];
			wsTermObserver = nullptr;
		}
		if (probeProcess) {
			if (probeProcess->state() != QProcess::NotRunning) {
				probeProcess->kill();
				probeProcess->waitForFinished(100);
			}
			probeProcess = nullptr;
		}

		dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
		if (systemCameraDevicesListener != nullptr) {
			CMIOObjectPropertyAddress cmioDevsAddr = {
				.mSelector = kCMIOHardwarePropertyDevices,
				.mScope = kCMIOObjectPropertyScopeGlobal,
				.mElement = kCMIOObjectPropertyElementMain
			};
			auto block = (CMIOObjectPropertyListenerBlock)systemCameraDevicesListener;
			CMIOObjectRemovePropertyListenerBlock(kCMIOObjectSystemObject, &cmioDevsAddr, queue, block);
			Block_release(block);
			systemCameraDevicesListener = nullptr;
		}

		removeCameraDeviceListeners();
		if (cameraDeviceListener != nullptr) {
			Block_release((CMIOObjectPropertyListenerBlock)cameraDeviceListener);
			cameraDeviceListener = nullptr;
		}

		if (systemDevicesListener != nullptr) {
			AudioObjectPropertyAddress devsAddr = {
				.mSelector = kAudioHardwarePropertyDevices,
				.mScope = kAudioObjectPropertyScopeGlobal,
				.mElement = kAudioObjectPropertyElementMain
			};
			auto block = (AudioObjectPropertyListenerBlock)systemDevicesListener;
			AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &devsAddr, queue, block);
			Block_release(block);
			systemDevicesListener = nullptr;
		}

		removeAudioDeviceListeners();
		if (audioDeviceListener != nullptr) {
			Block_release((AudioObjectPropertyListenerBlock)audioDeviceListener);
			audioDeviceListener = nullptr;
		}
	}
};

Privacy::Privacy(QObject* parent)
    : QObject(parent), d(new PrivacyPrivate) {
	d->q = this;
	d->checkInitialNativeSuppressed();
	d->setupSocket();
	d->setupInProcessFallback();
}

Privacy::~Privacy() {
	d->tearDownInProcessFallback();
	delete d;
}

bool Privacy::micLive() const { return d->micLive; }
bool Privacy::cameraLive() const { return d->cameraLive; }
bool Privacy::screenLive() const { return d->screenLive; }
bool Privacy::audioLive() const { return d->audioLive; }
bool Privacy::active() const { return d->micLive || d->cameraLive || d->screenLive || d->audioLive; }
bool Privacy::nativeSuppressed() const { return d->nativeSuppressed; }

void Privacy::setNativeSuppressed(bool suppressed) {
	if (suppressed == d->nativeSuppressed) return;
	d->nativeSuppressed = suppressed;
	QProcess::startDetached(
	    resolvePrivacyProbePath(),
	    {suppressed ? QStringLiteral("--suppress-native") : QStringLiteral("--restore-native")}
	);
	emit this->nativeSuppressedChanged();
}

QStringList Privacy::micApps() const { return d->micApps; }
QStringList Privacy::cameraApps() const { return d->cameraApps; }
QStringList Privacy::screenApps() const { return d->screenApps; }
QStringList Privacy::audioApps() const { return d->audioApps; }

QString Privacy::summary() const {
	QStringList all;
	all.append(d->cameraApps);
	all.append(d->micApps);
	all.append(d->screenApps);
	all.append(d->audioApps);
	all.removeDuplicates();

	if (all.isEmpty()) return QString();
	if (all.size() == 1) return all.first();
	return QString("%1 +%2").arg(all.first()).arg(all.size() - 1);
}

} // namespace qs::cocoa

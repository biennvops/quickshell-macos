#include "appindex.hpp"

#import <Foundation/Foundation.h>
#include <utility>

#include <qcoreapplication.h>
#include <qdir.h>
#include <qfilesystemwatcher.h>
#include <qhash.h>
#include <qmetaobject.h>
#include <qpointer.h>
#include <qregularexpression.h>
#include <qset.h>
#include <qstring.h>
#include <qstringlist.h>
#include <qtimer.h>

@interface QsLSApplicationProxy: NSObject
@property (nonatomic, readonly) NSURL* bundleURL;
@property (nonatomic, readonly) NSString* bundleIdentifier;
@property (nonatomic, readonly) NSString* localizedName;
@property (nonatomic, readonly, getter=isLaunchProhibited) BOOL launchProhibited;
@end

@interface QsLSApplicationWorkspace: NSObject
+ (instancetype)defaultWorkspace;
- (NSArray*)allInstalledApplications;
- (void)addObserver:(id)observer;
- (void)removeObserver:(id)observer;
@end

@interface QsAppWorkspaceObserver: NSObject
@property (nonatomic, assign) QPointer<QTimer> debounceTimer;
@end

@implementation QsAppWorkspaceObserver
- (void)scheduleRescan {
	auto target = self.debounceTimer;
	if (target.isNull() || QCoreApplication::closingDown()) return;
	QMetaObject::invokeMethod(
	    target.data(),
	    [target] {
		    if (!target.isNull() && !QCoreApplication::closingDown()) target->start();
	    },
	    Qt::QueuedConnection
	);
}

- (void)applicationsDidInstall:(NSArray*)apps {
	(void)apps;
	[self scheduleRescan];
}

- (void)applicationsDidUninstall:(NSArray*)apps {
	(void)apps;
	[self scheduleRescan];
}
@end

namespace qs::cocoa {

namespace {

bool isAllowedAppPath(NSString* path) {
	if (path == nil || ![path hasSuffix:@".app"]) return false;

	NSString* homeApps = [NSHomeDirectory() stringByAppendingString:@"/Applications/"];
	NSArray<NSString*>* roots = @[
		@"/Applications/",
		@"/System/Applications/",
		@"/System/Cryptexes/App/System/Applications/",
		@"/System/Volumes/Preboot/Cryptexes/App/System/Applications/",
		homeApps,
	];

	BOOL inRoot = NO;
	for (NSString* root in roots) {
		if ([path hasPrefix:root]) {
			inRoot = YES;
			break;
		}
	}
	if (!inRoot) return false;

	// Dot-prefixed bundles are hidden internal helpers (e.g. Karabiner's virtual-HID helper).
	if ([path.lastPathComponent hasPrefix:@"."]) return false;

	// Skip bundles nested inside another .app (LoginItems, Xcode developer sub-apps, etc.).
	NSArray<NSString*>* comps = path.pathComponents;
	for (NSUInteger i = 0; i + 1 < comps.count; ++i) {
		if ([comps[i] hasSuffix:@".app"]) return false;
	}

	return true;
}

QString sanitizeId(const QString& raw) {
	static const QRegularExpression re(QStringLiteral("[^A-Za-z0-9._-]"));
	auto out = raw;
	out.replace(re, QStringLiteral("-"));
	return out;
}

QString escapeExecArg(const QString& value) {
	auto out = value;
	out.replace(QLatin1Char('\\'), QStringLiteral("\\\\"));
	out.replace(QLatin1Char('"'), QStringLiteral("\\\""));
	return out;
}

QStringList watchedAppDirectories() {
	const auto homeApps = QDir::homePath() + QStringLiteral("/Applications");
	return {
	    QStringLiteral("/Applications"),
	    QStringLiteral("/Applications/Utilities"),
	    QStringLiteral("/System/Applications"),
	    QStringLiteral("/System/Applications/Utilities"),
	    homeApps,
	};
}

void addExistingWatchDirs(QFileSystemWatcher* watcher) {
	const auto current = watcher->directories();
	const QSet<QString> existing(current.begin(), current.end());
	for (const auto& dir: watchedAppDirectories()) {
		if (!existing.contains(dir) && QDir(dir).exists()) {
			watcher->addPath(dir);
		}
	}
}

} // namespace

QList<ParsedDesktopEntryData> collectLaunchServicesApps() {
	QList<ParsedDesktopEntryData> results;

	@autoreleasepool {
		Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
		if (wsClass == Nil || ![wsClass respondsToSelector:@selector(defaultWorkspace)]) return results;

		id ws = [wsClass defaultWorkspace];
		if (ws == nil || ![ws respondsToSelector:@selector(allInstalledApplications)]) return results;

		NSArray* apps = [static_cast<QsLSApplicationWorkspace*>(ws) allInstalledApplications];
		if (apps == nil) return results;

		auto* fm = NSFileManager.defaultManager;
		QSet<QString> seenIds;

		for (id rawProxy in apps) {
			auto* proxy = static_cast<QsLSApplicationProxy*>(rawProxy);
			if (![proxy respondsToSelector:@selector(bundleURL)]) continue;

			NSURL* url = proxy.bundleURL;
			NSString* path = url.path;
			if (!isAllowedAppPath(path)) continue;

			BOOL isDir = NO;
			if (![fm fileExistsAtPath:path isDirectory:&isDir] || !isDir) continue;

			if ([proxy respondsToSelector:@selector(isLaunchProhibited)] && proxy.isLaunchProhibited) {
				continue;
			}

			NSURL* plistUrl = [url URLByAppendingPathComponent:@"Contents/Info.plist"];
			NSDictionary* plist = [NSDictionary dictionaryWithContentsOfURL:plistUrl];
			if (plist != nil) {
				id bgOnly = plist[@"LSBackgroundOnly"];
				if ([bgOnly respondsToSelector:@selector(boolValue)] && [bgOnly boolValue]) continue;
			}

			NSString* displayName = nil;
			if ([proxy respondsToSelector:@selector(localizedName)]) {
				displayName = proxy.localizedName;
			}
			if ((displayName == nil || displayName.length == 0) && plist != nil) {
				id v = plist[@"CFBundleDisplayName"];
				if ([v isKindOfClass:[NSString class]] && [v length] > 0) displayName = v;
			}
			if ((displayName == nil || displayName.length == 0) && plist != nil) {
				id v = plist[@"CFBundleName"];
				if ([v isKindOfClass:[NSString class]] && [v length] > 0) displayName = v;
			}
			if (displayName == nil || displayName.length == 0) {
				displayName = url.lastPathComponent.stringByDeletingPathExtension;
			}

			NSString* bundleId = nil;
			if ([proxy respondsToSelector:@selector(bundleIdentifier)]) {
				bundleId = proxy.bundleIdentifier;
			}
			if ((bundleId == nil || bundleId.length == 0) && plist != nil) {
				id v = plist[@"CFBundleIdentifier"];
				if ([v isKindOfClass:[NSString class]] && [v length] > 0) bundleId = v;
			}

			const auto qName = QString::fromNSString(displayName);
			const auto qPath = QString::fromNSString(path);
			auto id = (bundleId != nil && bundleId.length > 0)
			            ? sanitizeId(QString::fromNSString(bundleId))
			            : QStringLiteral("app-") + sanitizeId(qName.toLower());

			if (seenIds.contains(id)) continue;
			seenIds.insert(id);

			ParsedDesktopEntryData data;
			data.id = std::move(id);
			data.name = qName;
			data.startupClass = qName;
			data.icon = qPath;
			data.command = {QStringLiteral("/usr/bin/open"), QStringLiteral("-a"), qPath};
			data.execString =
			    QStringLiteral("/usr/bin/open -a \"") + escapeExecArg(qPath) + QLatin1Char('"');
			results.append(std::move(data));
		}
	}

	return results;
}

void startAppIndexObserver() {
	static bool started = false;
	if (started) return;
	started = true;

	auto* app = QCoreApplication::instance();
	if (app == nullptr) return;

	auto* debounceTimer = new QTimer(app);
	debounceTimer->setSingleShot(true);
	debounceTimer->setInterval(200);

	auto* watcher = new QFileSystemWatcher(app);
	addExistingWatchDirs(watcher);

	QObject::connect(watcher, &QFileSystemWatcher::directoryChanged, debounceTimer, [debounceTimer] {
		debounceTimer->start();
	});

	QObject::connect(debounceTimer, &QTimer::timeout, [watcher] {
		addExistingWatchDirs(watcher);
		DesktopEntryManager::notifyNativeAppsChanged();
	});

	@autoreleasepool {
		Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
		if (wsClass != Nil && [wsClass respondsToSelector:@selector(defaultWorkspace)]) {
			id ws = [wsClass defaultWorkspace];
			if (ws != nil && [ws respondsToSelector:@selector(addObserver:)]) {
				auto* observer = [[QsAppWorkspaceObserver alloc] init];
				observer.debounceTimer = debounceTimer;
				[static_cast<QsLSApplicationWorkspace*>(ws) addObserver:observer];

				QObject::connect(app, &QCoreApplication::aboutToQuit, [observer] {
					observer.debounceTimer = nullptr;
					Class cls = NSClassFromString(@"LSApplicationWorkspace");
					if (cls != Nil && [cls respondsToSelector:@selector(defaultWorkspace)]) {
						id workspace = [cls defaultWorkspace];
						if (workspace != nil && [workspace respondsToSelector:@selector(removeObserver:)]) {
							[static_cast<QsLSApplicationWorkspace*>(workspace) removeObserver:observer];
						}
					}
					[observer release];
				});
			}
		}
	}
}

} // namespace qs::cocoa

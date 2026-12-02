#include "appicons.hpp"

#import <AppKit/AppKit.h>
#include <algorithm>
#include <dlfcn.h>
#include <mutex>

#include <qcolor.h>
#include <qmetaobject.h>
#include <qpointer.h>
#include <qsize.h>
#include <qstring.h>

@interface QsAppIconsKvoObserver: NSObject
@property (nonatomic, assign) QPointer<qs::cocoa::AppIcons> target;
@end

@implementation QsAppIconsKvoObserver
- (void)observeValueForKeyPath:(NSString*)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id>*)change
                       context:(void*)context {
	(void)keyPath;
	(void)object;
	(void)change;
	(void)context;
	auto target = self.target;
	if (!target.isNull()) {
		QMetaObject::invokeMethod(target.data(), "onSystemAppearanceChanged", Qt::QueuedConnection);
	}
}
@end

@interface QsSlsIconAppearanceConfig: NSObject
+ (instancetype)fetchCurrentIconAppearanceConfiguration;
@property (nonatomic) uint32_t iconAppearanceTheme;
@property (nonatomic) uint32_t appearanceTheme;
- (id)resolvedIconTintColor;
@end

@interface QsIsIfColorRead: NSObject
- (CGColorRef)cgColor;
@end

@interface QsIsImageDescriptorRead: NSObject
- (instancetype)initWithSize:(CGSize)size scale:(CGFloat)scale;
- (void)applyIconAppearanceConfiguration:(id)config;
@property (nonatomic) NSInteger appearance;
@property (nonatomic) NSInteger appearanceVariant;
@property (nonatomic, retain) id tintColor;
@end

namespace qs::cocoa {

namespace {

bool systemAppleDarkMode() {
	auto* style = [NSUserDefaults.standardUserDefaults stringForKey:@"AppleInterfaceStyle"];
	return style != nil && [style isEqualToString:@"Dark"];
}

QColor colorFromCGColor(CGColorRef cg) {
	if (cg == nullptr) return {};
	auto* srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	auto* conv = CGColorCreateCopyByMatchingToColorSpace(srgb, kCGRenderingIntentDefault, cg, nullptr);
	CGColorSpaceRelease(srgb);

	auto* target = conv != nullptr ? conv : cg;
	const auto n = CGColorGetNumberOfComponents(target);
	const auto* comps = CGColorGetComponents(target);

	QColor out;
	if (n >= 3 && comps != nullptr) {
		out = QColor::fromRgbF(
		    static_cast<float>(std::clamp(comps[0], 0.0, 1.0)),
		    static_cast<float>(std::clamp(comps[1], 0.0, 1.0)),
		    static_cast<float>(std::clamp(comps[2], 0.0, 1.0)),
		    static_cast<float>(n >= 4 ? std::clamp(comps[3], 0.0, 1.0) : 1.0)
		);
	}
	if (conv != nullptr) CGColorRelease(conv);
	return out;
}

QColor colorFromUnknownColorObj(id obj) {
	if (obj == nil) return {};
	if ([obj isKindOfClass:[NSColor class]]) {
		auto* srgb = [static_cast<NSColor*>(obj) colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
		if (srgb != nil) {
			return QColor::fromRgbF(
			    static_cast<float>(std::clamp(srgb.redComponent, 0.0, 1.0)),
			    static_cast<float>(std::clamp(srgb.greenComponent, 0.0, 1.0)),
			    static_cast<float>(std::clamp(srgb.blueComponent, 0.0, 1.0)),
			    static_cast<float>(std::clamp(srgb.alphaComponent, 0.0, 1.0))
			);
		}
	}
	if ([obj respondsToSelector:@selector(cgColor)]) {
		return colorFromCGColor([static_cast<QsIsIfColorRead*>(obj) cgColor]);
	}
	return {};
}

QString modeToString(AppIconMode m) {
	switch (m) {
	case AppIconMode::Default: return QStringLiteral("default");
	case AppIconMode::Dark: return QStringLiteral("dark");
	case AppIconMode::Clear: return QStringLiteral("clear");
	case AppIconMode::ClearMask: return QStringLiteral("clearmask");
	case AppIconMode::Tinted: return QStringLiteral("tinted");
	}
	return QStringLiteral("default");
}

QString normalizeMode(const QString& raw) {
	const auto m = raw.trimmed().toLower();
	if (m == QLatin1String("system") || m == QLatin1String("default") || m == QLatin1String("dark")
	    || m == QLatin1String("clear") || m == QLatin1String("tinted"))
	{
		return m;
	}
	return QStringLiteral("system");
}

QString normalizeAppearance(const QString& raw) {
	const auto a = raw.trimmed().toLower();
	if (a == QLatin1String("auto") || a == QLatin1String("light") || a == QLatin1String("dark")) {
		return a;
	}
	return QStringLiteral("auto");
}

NSString* iconAppearanceNotificationName() {
	static NSString* name = nil;
	static std::once_flag once;
	std::call_once(once, [] {
		void* sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
		if (sl != nullptr) {
			auto* sym = static_cast<CFStringRef*>(
			    dlsym(sl, "kSLSCoordinatedIconAppearanceConfigurationChangeNotificationName")
			);
			if (sym != nullptr && *sym != nullptr) {
				name = [(__bridge NSString*)*sym copy];
			}
		}
	});
	return name;
}

} // namespace

SystemAppIconConfig readSystemAppIconConfig() {
	SystemAppIconConfig out;
	@autoreleasepool {
		const bool osDark = systemAppleDarkMode();
		out.dark = osDark;

		if (!supportsCustomAppIcons()) return out;

		dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
		dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_LAZY);

		Class slsCls = NSClassFromString(@"SLSIconAppearanceConfiguration");
		id cfg = nil;
		if (slsCls != Nil
		    && [slsCls respondsToSelector:@selector(fetchCurrentIconAppearanceConfiguration)])
		{
			cfg = [slsCls fetchCurrentIconAppearanceConfiguration];
		} else if ([NSWorkspace.sharedWorkspace
		               respondsToSelector:@selector(currentIconAppearanceConfiguration)])
		{
			cfg = [NSWorkspace.sharedWorkspace
			    performSelector:@selector(currentIconAppearanceConfiguration)];
		}

		if (cfg != nil) {
			auto* c = static_cast<QsSlsIconAppearanceConfig*>(cfg);
			const auto theme = c.iconAppearanceTheme;
			const bool cfgDark = c.appearanceTheme == 1;

			switch (theme) {
			case 0: // Default (auto)
				out.mode = cfgDark ? AppIconMode::Dark : AppIconMode::Default;
				out.dark = cfgDark;
				break;
			case 1: // Default (light)
				out.mode = AppIconMode::Default;
				out.dark = false;
				break;
			case 2: // Dark
				out.mode = AppIconMode::Dark;
				out.dark = true;
				break;
			case 3: // Clear (auto)
				out.mode = AppIconMode::Clear;
				out.dark = cfgDark;
				break;
			case 4: // Clear Light
				out.mode = AppIconMode::Clear;
				out.dark = false;
				break;
			case 5: // Clear Dark
				out.mode = AppIconMode::Clear;
				out.dark = true;
				break;
			case 6: // Tinted (auto)
				out.mode = AppIconMode::Tinted;
				out.dark = cfgDark;
				break;
			case 7: // Tinted Light
				out.mode = AppIconMode::Tinted;
				out.dark = false;
				break;
			case 8: // Tinted Dark
				out.mode = AppIconMode::Tinted;
				out.dark = true;
				break;
			default:
				out.mode = AppIconMode::Default;
				out.dark = cfgDark;
				break;
			}

			Class descCls = NSClassFromString(@"ISImageDescriptor");
			if (descCls != Nil
			    && [descCls instancesRespondToSelector:@selector(applyIconAppearanceConfiguration:)])
			{
				id d = [[descCls alloc] initWithSize:CGSizeMake(64, 64) scale:2.0];
				[static_cast<QsIsImageDescriptorRead*>(d) applyIconAppearanceConfiguration:cfg];
				out.tintColor = colorFromUnknownColorObj(static_cast<QsIsImageDescriptorRead*>(d).tintColor);
				[d release];
			}

			if (!out.tintColor.isValid()
			    && [cfg respondsToSelector:@selector(resolvedIconTintColor)])
			{
				out.tintColor = colorFromUnknownColorObj([c resolvedIconTintColor]);
			}
		}

		if (!out.tintColor.isValid()) {
			out.tintColor = colorFromUnknownColorObj(NSColor.controlAccentColor);
		}
	}
	return out;
}

void syncStartupAppIconSpec() {
	const auto sys = readSystemAppIconConfig();
	setActiveAppIconSpec(AppIconSpec {
	    .mode = sys.mode,
	    .dark = sys.dark,
	    .tint = sys.tintColor,
	});
}

AppIcons::AppIcons(QObject* parent): QObject(parent) {
	@autoreleasepool {
		this->mAutoDark = systemAppleDarkMode();
		this->refreshSystemConfig(false);
		this->applyEffectiveSpec();

		if (supportsCustomAppIcons()) {
			if ([NSWorkspace.sharedWorkspace
			        respondsToSelector:@selector(currentIconAppearanceConfiguration)])
			{
				auto* kvo = [[QsAppIconsKvoObserver alloc] init];
				kvo.target = QPointer<AppIcons>(this);
				[NSWorkspace.sharedWorkspace
				    addObserver:kvo
				     forKeyPath:@"currentIconAppearanceConfiguration"
				        options:0
				        context:nullptr];
				this->mObserver = kvo;
			}

			auto* dist = NSDistributedNotificationCenter.defaultCenter;
			QPointer<AppIcons> guard(this);
			if (auto* notifName = iconAppearanceNotificationName(); notifName != nil) {
				id obs = [dist addObserverForName:notifName
				                           object:nil
				                            queue:NSOperationQueue.mainQueue
				                       usingBlock:^(NSNotification* /*note*/) {
					                       if (!guard.isNull()) {
						                       QMetaObject::invokeMethod(
						                           guard.data(),
						                           "onSystemAppearanceChanged",
						                           Qt::QueuedConnection
						                       );
					                       }
				                       }];
				this->mDistAppearanceObserver = [obs retain];
			}

			id themeObs = [dist addObserverForName:@"AppleInterfaceThemeChangedNotification"
			                                object:nil
			                                 queue:NSOperationQueue.mainQueue
			                            usingBlock:^(NSNotification* /*note*/) {
				                            if (!guard.isNull()) {
					                            QMetaObject::invokeMethod(
					                                guard.data(),
					                                "onSystemAppearanceChanged",
					                                Qt::QueuedConnection
					                            );
				                            }
			                            }];
			this->mDistThemeObserver = [themeObs retain];
		}
	}
}

AppIcons::~AppIcons() {
	@autoreleasepool {
		if (this->mObserver != nullptr) {
			auto* kvo = static_cast<QsAppIconsKvoObserver*>(this->mObserver);
			kvo.target = nullptr;
			[NSWorkspace.sharedWorkspace removeObserver:kvo
			                                 forKeyPath:@"currentIconAppearanceConfiguration"];
			[kvo release];
			this->mObserver = nullptr;
		}
		auto* dist = NSDistributedNotificationCenter.defaultCenter;
		if (this->mDistAppearanceObserver != nullptr) {
			id obs = static_cast<id>(this->mDistAppearanceObserver);
			[dist removeObserver:obs];
			[obs release];
			this->mDistAppearanceObserver = nullptr;
		}
		if (this->mDistThemeObserver != nullptr) {
			id obs = static_cast<id>(this->mDistThemeObserver);
			[dist removeObserver:obs];
			[obs release];
			this->mDistThemeObserver = nullptr;
		}
	}
}

bool AppIcons::supported() const { return supportsCustomAppIcons(); }

void AppIcons::setMode(const QString& mode) {
	const auto next = normalizeMode(mode);
	if (next == this->mMode) return;
	this->mMode = next;
	this->applyEffectiveSpec();
	++this->mRevision;
	emit this->configChanged();
}

void AppIcons::setAppearance(const QString& appearance) {
	const auto next = normalizeAppearance(appearance);
	if (next == this->mAppearance) return;
	this->mAppearance = next;
	this->applyEffectiveSpec();
	++this->mRevision;
	emit this->configChanged();
}

void AppIcons::setAutoDark(bool autoDark) {
	if (autoDark == this->mAutoDark) return;
	this->mAutoDark = autoDark;
	const auto prev = activeAppIconSpec();
	this->applyEffectiveSpec();
	if (activeAppIconSpec() != prev) {
		++this->mRevision;
		emit this->configChanged();
	}
}

void AppIcons::setTintColor(const QColor& tintColor) {
	if (tintColor == this->mTintColor) return;
	this->mTintColor = tintColor;
	const auto prev = activeAppIconSpec();
	this->applyEffectiveSpec();
	if (activeAppIconSpec() != prev) {
		++this->mRevision;
		emit this->configChanged();
	}
}

QString AppIcons::systemMode() const { return modeToString(this->mSystem.mode); }

QString AppIcons::effectiveMode() const { return modeToString(this->resolvedSpec().mode); }

bool AppIcons::effectiveDark() const { return this->resolvedSpec().dark; }

QColor AppIcons::effectiveTintColor() const { return this->resolvedSpec().tint; }

QString AppIcons::cacheKey() const {
	if (!this->supported()) return QStringLiteral("legacy");
	return this->resolvedSpec().token();
}

bool AppIcons::exists(const QString& name) const { return appExists(name); }

QString AppIcons::urlFor(
    const QString& name,
    const QString& modeOverride,
    const QString& appearanceOverride,
    const QColor& tintOverride
) const {
	if (name.isEmpty()) return {};

	AppIconSpec spec = this->resolvedSpec();
	if (!modeOverride.isEmpty()) {
		const auto m = normalizeMode(modeOverride);
		if (m == QLatin1String("system")) {
			spec.mode = this->mSystem.mode;
			spec.dark = this->mSystem.dark;
			spec.tint = this->mSystem.tintColor;
		} else if (m == QLatin1String("default")) {
			spec.mode = AppIconMode::Default;
			spec.dark = false;
		} else if (m == QLatin1String("dark")) {
			spec.mode = AppIconMode::Dark;
			spec.dark = true;
		} else if (m == QLatin1String("clear")) {
			spec.mode = AppIconMode::Clear;
		} else if (m == QLatin1String("tinted")) {
			spec.mode = AppIconMode::Tinted;
		}
	}

	if (!appearanceOverride.isEmpty()) {
		const auto a = normalizeAppearance(appearanceOverride);
		if (a == QLatin1String("light")) spec.dark = false;
		else if (a == QLatin1String("dark")) spec.dark = true;
		else if (spec.mode == AppIconMode::Clear || spec.mode == AppIconMode::Tinted) {
			spec.dark = (this->mMode == QLatin1String("system") && modeOverride.isEmpty())
			              ? this->mSystem.dark
			              : this->mAutoDark;
		}
	}

	if (tintOverride.isValid()) {
		spec.tint = tintOverride;
	}

	auto encodedName = name;
	encodedName.replace(u'%', QStringLiteral("%25"));
	encodedName.replace(u'?', QStringLiteral("%3F"));
	encodedName.replace(u'#', QStringLiteral("%23"));

	return QStringLiteral("image://appicon/%1/%2").arg(spec.token(), encodedName);
}

QString AppIcons::maskUrlFor(const QString& name, const QString& appearanceOverride) const {
	if (name.isEmpty()) return {};

	AppIconSpec spec = this->resolvedSpec();
	spec.mode = AppIconMode::ClearMask;

	if (!appearanceOverride.isEmpty()) {
		const auto a = normalizeAppearance(appearanceOverride);
		if (a == QLatin1String("light")) spec.dark = false;
		else if (a == QLatin1String("dark")) spec.dark = true;
		else {
			spec.dark = this->mMode == QLatin1String("system") ? this->mSystem.dark : this->mAutoDark;
		}
	}

	auto encodedName = name;
	encodedName.replace(u'%', QStringLiteral("%25"));
	encodedName.replace(u'?', QStringLiteral("%3F"));
	encodedName.replace(u'#', QStringLiteral("%23"));

	return QStringLiteral("image://appicon/%1/%2").arg(spec.token(), encodedName);
}

void AppIcons::onSystemAppearanceChanged() {
	this->mAutoDark = systemAppleDarkMode();
	this->refreshSystemConfig(true);
}

void AppIcons::refreshSystemConfig(bool emitSignals) {
	const auto next = readSystemAppIconConfig();
	const bool sysChanged = next.mode != this->mSystem.mode || next.dark != this->mSystem.dark
	                     || next.tintColor != this->mSystem.tintColor;
	this->mSystem = next;

	if (emitSignals && sysChanged) {
		const auto prev = activeAppIconSpec();
		this->applyEffectiveSpec();
		emit this->systemConfigChanged();
		if (activeAppIconSpec() != prev) {
			++this->mRevision;
			emit this->configChanged();
		}
	}
}

AppIconSpec AppIcons::resolvedSpec() const {
	AppIconSpec spec;
	const bool isSystem = this->mMode == QLatin1String("system");
	if (isSystem) {
		spec.mode = this->mSystem.mode;
	} else if (this->mMode == QLatin1String("dark")) {
		spec.mode = AppIconMode::Dark;
	} else if (this->mMode == QLatin1String("clear")) {
		spec.mode = AppIconMode::Clear;
	} else if (this->mMode == QLatin1String("tinted")) {
		spec.mode = AppIconMode::Tinted;
	} else {
		spec.mode = AppIconMode::Default;
	}

	if (spec.mode == AppIconMode::Default) {
		spec.dark = false;
	} else if (spec.mode == AppIconMode::Dark) {
		spec.dark = true;
	} else {
		if (this->mAppearance == QLatin1String("light")) {
			spec.dark = false;
		} else if (this->mAppearance == QLatin1String("dark")) {
			spec.dark = true;
		} else {
			spec.dark = isSystem ? this->mSystem.dark : this->mAutoDark;
		}
	}

	if (spec.mode == AppIconMode::Tinted) {
		if (isSystem) {
			spec.tint = this->mSystem.tintColor;
		} else {
			spec.tint = this->mTintColor.isValid() ? this->mTintColor : this->mSystem.tintColor;
		}
	}

	return spec;
}

void AppIcons::applyEffectiveSpec() { setActiveAppIconSpec(this->resolvedSpec()); }

QImage AppIconProvider::requestImage(
    const QString& id,
    QSize* size,
    const QSize& requestedSize
) {
	AppIconSpec spec = activeAppIconSpec();
	QString name = id;

	const auto slash = id.indexOf(u'/');
	if (slash > 0) {
		spec = AppIconSpec::fromToken(id.sliced(0, slash));
		name = id.sliced(slash + 1);
	}

	auto targetSize = requestedSize.isValid() ? requestedSize : QSize(128, 128);
	if (targetSize.width() <= 0 || targetSize.height() <= 0) targetSize = QSize(128, 128);

	auto image = renderAppIcon(name, targetSize, spec);
	if (size != nullptr) *size = image.size();
	return image;
}

} // namespace qs::cocoa

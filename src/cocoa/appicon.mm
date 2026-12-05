#include "appicon.hpp"

#import <AppKit/AppKit.h>
#include <algorithm>
#include <cmath>
#include <dlfcn.h>
#include <mutex>

#include <qcolor.h>
#include <qhash.h>
#include <qimage.h>
#include <qmutex.h>
#include <qpixmap.h>
#include <qrgb.h>
#include <qsize.h>
#include <qstring.h>
#include <qstringlist.h>

@interface QsISIFColor: NSObject
- (instancetype)initWithCGColor:(CGColorRef)cgColor;
- (CGColorRef)cgColor;
@end

@interface QsISImageDescriptor: NSObject <NSCopying>
- (instancetype)initWithSize:(CGSize)size scale:(CGFloat)scale;
- (void)applyIconAppearanceConfiguration:(id)config;
@property (nonatomic) NSInteger appearance;
@property (nonatomic) NSInteger appearanceVariant;
@property (nonatomic, retain) id tintColor;
@end

@interface QsISBundleIcon: NSObject
- (instancetype)initWithBundleURL:(NSURL*)url;
- (id)makeResourceProvider;
- (id)prepareImageForDescriptor:(id)desc;
- (CGImageRef)CGImageForDescriptor:(id)desc;
@end

@interface QsISResourceProvider: NSObject
- (id)iconResource;
@end

@interface QsISIconResource: NSObject
- (id)icrCompositor;
@end

@interface QsISCompositingDescriptor: NSObject
- (instancetype)initWithImageDescriptor:(id)desc;
@end

@interface QsISICRCompositor: NSObject
- (id)_finalizedIconForCompositingDescriptor:(id)cd producedStack:(id*)outStack;
@end

@interface QsICRFinalizedIcon: NSObject
- (CGImageRef)renderedIconWithConfiguration:(id)cfg;
- (CGImageRef)renderedSystemGlassCompatibleIconWithConfiguration:(id)cfg;
@end

namespace qs::cocoa {

namespace {

constexpr int MAX_IMAGE_CACHE_ENTRIES = 192;

QMutex& bundleCacheMutex() {
	static QMutex m;
	return m;
}

QHash<QString, QString>& bundleCache() {
	static QHash<QString, QString> cache;
	return cache;
}

QMutex& imageCacheMutex() {
	static QMutex m;
	return m;
}

QHash<QString, QImage>& imageCache() {
	static QHash<QString, QImage> cache;
	return cache;
}

QMutex& activeSpecMutex() {
	static QMutex m;
	return m;
}

AppIconSpec& activeSpecStorage() {
	static AppIconSpec spec;
	return spec;
}

struct IconServicesRuntime {
	bool available = false;
	bool systemGlassAvailable = false;
	Class bundleIconClass = Nil;
	Class descriptorClass = Nil;
	Class ifColorClass = Nil;
	Class compositingDescClass = Nil;
	Class globalConfigClass = Nil;
};

const IconServicesRuntime& iconServicesRuntime() {
	static IconServicesRuntime rt;
	static std::once_flag once;
	std::call_once(once, [] {
		const auto ver = NSProcessInfo.processInfo.operatingSystemVersion;
		if (ver.majorVersion < 26) return;

		dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_LAZY);
		dlopen("/System/Library/PrivateFrameworks/IconRendering.framework/IconRendering", RTLD_LAZY);
		rt.bundleIconClass = NSClassFromString(@"ISBundleIcon");
		rt.descriptorClass = NSClassFromString(@"ISImageDescriptor");
		rt.ifColorClass = NSClassFromString(@"IFColor");
		rt.compositingDescClass = NSClassFromString(@"ISCompositingDescriptor");
		rt.globalConfigClass = NSClassFromString(@"ICRGlobalConfiguration");

		if (rt.bundleIconClass == Nil || rt.descriptorClass == Nil || rt.ifColorClass == Nil) return;

		const bool ok = [rt.bundleIconClass instancesRespondToSelector:@selector(initWithBundleURL:)]
		             && [rt.bundleIconClass instancesRespondToSelector:@selector(prepareImageForDescriptor:)]
		             && [rt.bundleIconClass instancesRespondToSelector:@selector(CGImageForDescriptor:)]
		             && [rt.descriptorClass instancesRespondToSelector:@selector(initWithSize:scale:)]
		             && [rt.descriptorClass instancesRespondToSelector:@selector(setAppearance:)]
		             && [rt.descriptorClass instancesRespondToSelector:@selector(setAppearanceVariant:)]
		             && [rt.descriptorClass instancesRespondToSelector:@selector(setTintColor:)]
		             && [rt.ifColorClass instancesRespondToSelector:@selector(initWithCGColor:)];
		rt.available = ok;

		Class finalizedClass = NSClassFromString(@"ICRFinalizedIcon");
		Class compositorClass = NSClassFromString(@"ISICRCompositor");
		rt.systemGlassAvailable = ok && rt.compositingDescClass != Nil && rt.globalConfigClass != Nil
		                       && finalizedClass != Nil && compositorClass != Nil
		                       && [rt.bundleIconClass instancesRespondToSelector:@selector(makeResourceProvider)]
		                       && [rt.compositingDescClass instancesRespondToSelector:@selector(initWithImageDescriptor:)]
		                       && [compositorClass instancesRespondToSelector:@selector(_finalizedIconForCompositingDescriptor:producedStack:)]
		                       && [finalizedClass instancesRespondToSelector:@selector(renderedSystemGlassCompatibleIconWithConfiguration:)]
		                       && [finalizedClass instancesRespondToSelector:@selector(renderedIconWithConfiguration:)];
	});
	return rt;
}

QString resolveBundlePathUncached(const QString& name) {
	if (name.isEmpty()) return {};

	@autoreleasepool {
		auto* fm = NSFileManager.defaultManager;
		auto* workspace = NSWorkspace.sharedWorkspace;
		auto* raw = name.toNSString();

		// Direct .app bundle path (e.g. from qs-index-apps): resolve firmlinks/symlinks
		// so Safari/System apps use the real bundle without alias badges.
		if (name.startsWith('/') && name.endsWith(QStringLiteral(".app"))) {
			BOOL isDir = NO;
			if ([fm fileExistsAtPath:raw isDirectory:&isDir] && isDir) {
				auto* url = [[NSURL fileURLWithPath:raw] URLByResolvingSymlinksInPath];
				if (url != nil && url.path != nil) return QString::fromNSString(url.path);
				return name;
			}
			return {};
		}

		if (name.contains('.')) {
			auto* url = [workspace URLForApplicationWithBundleIdentifier:raw];
			if (url == nil) url = [workspace URLForApplicationWithBundleIdentifier:raw.lowercaseString];
			if (url != nil) {
				auto* resolved = [url URLByResolvingSymlinksInPath];
				if (resolved != nil && resolved.path != nil) return QString::fromNSString(resolved.path);
				if (url.path != nil) return QString::fromNSString(url.path);
			}
		}

		// Exact display name, then title-cased ("firefox" -> "Firefox").
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
		for (NSString* candidate in @[raw, raw.capitalizedString]) {
			auto* path = [workspace fullPathForApplication:candidate];
			if (path != nil) {
				auto* url = [[NSURL fileURLWithPath:path] URLByResolvingSymlinksInPath];
				if (url != nil && url.path != nil) return QString::fromNSString(url.path);
				return QString::fromNSString(path);
			}
		}
#pragma clang diagnostic pop
	}

	return {};
}

QString resolveBundlePath(const QString& name) {
	if (name.isEmpty()) return {};

	QMutexLocker lock(&bundleCacheMutex());
	auto it = bundleCache().constFind(name);
	if (it != bundleCache().constEnd()) return *it;

	auto path = resolveBundlePathUncached(name);
	if (bundleCache().size() > 1024) bundleCache().clear();
	bundleCache().insert(name, path);
	return path;
}

int canonicalPointSize2x(const QSize& requested) {
	const int px = std::clamp(std::max(requested.width(), requested.height()), 16, 512);
	if (px <= 36) return 32;   // renders 64x64
	if (px <= 96) return 48;   // renders 96x96
	if (px <= 128) return 64;  // renders 128x128
	if (px <= 192) return 96;  // renders 192x192
	if (px <= 256) return 128; // renders 256x256
	return 256;                // renders 512x512
}

QImage imageFromCGImageSRGB(CGImageRef image) {
	if (image == nullptr) return {};
	auto width = static_cast<int>(CGImageGetWidth(image));
	auto height = static_cast<int>(CGImageGetHeight(image));
	if (width <= 0 || height <= 0) return {};

	QImage out(width, height, QImage::Format_ARGB32_Premultiplied);
	out.fill(Qt::transparent);

	auto* colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	auto* context = CGBitmapContextCreate(
	    out.bits(),
	    static_cast<size_t>(width),
	    static_cast<size_t>(height),
	    8,
	    static_cast<size_t>(out.bytesPerLine()),
	    colorSpace,
	    static_cast<uint32_t>(kCGImageAlphaPremultipliedFirst)
	        | static_cast<uint32_t>(kCGBitmapByteOrder32Little)
	);

	if (context != nullptr) {
		CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
		CGContextRelease(context);
	} else {
		out = QImage();
	}

	CGColorSpaceRelease(colorSpace);
	return out;
}

// IconServices renders Clear icons with an opaque simulated grey chiclet (#7d7d7d / #2b2b2b)
// when asked for a static bitmap. ICRFinalizedIcon's system-glass output separates the squircle
// mask (A), lightening mask (R), darkening mask (G), and specular rim highlights (B), while
// renderedIcon preserves Apple's multi-layer element glass shading. Combine them so static Clear
// icons stay genuinely translucent (never invisible) and preserve clear layered element depth.
QImage compositeClearGlass(const QImage& sg, const QImage& ri, bool dark) {
	const int w = sg.width();
	const int h = sg.height();
	if (w <= 0 || h <= 0) return {};
	const bool haveRi = ri.size() == sg.size();

	// For flat legacy .icns assets converted via ISMultisizedAppAssetCatalogResource, sg.R starts
	// above 0 across the entire tile; normalize that floor so the glass base stays translucent.
	double minFg = 1.0;
	for (int y = h / 4; y < h * 3 / 4; y++) {
		const auto* row = reinterpret_cast<const QRgb*>(sg.constScanLine(y));
		for (int x = w / 4; x < w * 3 / 4; x++) {
			const auto px = row[x];
			const double mask = qAlpha(px) / 255.0;
			if (mask > 0.95) {
				minFg = std::min(minFg, (qRed(px) / 255.0) / mask);
			}
		}
	}
	const double fgFloor = minFg > 0.08 ? minFg * 0.85 : 0.0;

	const double baseA = dark ? 0.60 : 0.54;
	const double baseR = dark ? 0.08 : 0.74;
	const double baseG = dark ? 0.09 : 0.77;
	const double baseB = dark ? 0.11 : 0.82;
	const double riBase = dark ? (43.0 / 255.0) : (125.0 / 255.0);

	QImage out(w, h, QImage::Format_ARGB32_Premultiplied);
	for (int y = 0; y < h; y++) {
		const auto* sgRow = reinterpret_cast<const QRgb*>(sg.constScanLine(y));
		const auto* riRow = haveRi ? reinterpret_cast<const QRgb*>(ri.constScanLine(y)) : nullptr;
		auto* dstRow = reinterpret_cast<QRgb*>(out.scanLine(y));

		for (int x = 0; x < w; x++) {
			const auto s = sgRow[x];
			const auto r = riRow != nullptr ? riRow[x] : qRgba(0, 0, 0, 0);
			const double mask = qAlpha(s) / 255.0;

			if (mask <= 0.002) {
				dstRow[x] = r;
				continue;
			}

			const double fgRaw = std::clamp((qRed(s) / 255.0) / mask, 0.0, 1.0);
			const double fgNorm = fgFloor > 0.0
			                        ? std::clamp((fgRaw - fgFloor) / (1.0 - fgFloor), 0.0, 1.0)
			                        : fgRaw;
			const double fgPerceptual = std::pow(fgNorm, 1.0 / 2.2);
			const double fgDark = std::pow(std::clamp((qGreen(s) / 255.0) / mask, 0.0, 1.0), 1.0 / 2.2);
			const double spec = std::clamp((qBlue(s) / 255.0) / mask, 0.0, 1.0);

			// Preserve Apple's multi-layer element shading from ri rather than flattening to white.
			double elemShade = fgPerceptual;
			if (haveRi && qAlpha(r) > 0) {
				const double riA = qAlpha(r) / 255.0;
				const double riL = std::clamp(
				    ((0.299 * qRed(r) + 0.587 * qGreen(r) + 0.114 * qBlue(r)) / 255.0) / riA,
				    0.0,
				    1.0
				);
				elemShade = std::clamp((riL - riBase) / std::max(0.05, 1.0 - riBase), 0.0, 1.0);
			}

			// Frosted/smoked glass chiclet base + crisp popped translucent elements on top.
			double straightR = baseR;
			double straightG = baseG;
			double straightB = baseB;
			double outA = baseA;

			if (fgDark > 0.001) {
				const double da = std::clamp(fgDark * (dark ? 0.85 : 0.72), 0.0, 0.90);
				straightR = straightR * (1.0 - da) + (dark ? 0.01 : 0.08) * da;
				straightG = straightG * (1.0 - da) + (dark ? 0.01 : 0.10) * da;
				straightB = straightB * (1.0 - da) + (dark ? 0.02 : 0.13) * da;
				outA = std::clamp(outA + da * 0.24, 0.0, 0.90);
			}

			const double lift = std::max(fgPerceptual * 0.85, elemShade);
			if (lift > 0.001) {
				const double fa = std::clamp(lift * (dark ? 0.80 : 0.78), 0.0, 0.84);
				const double hiR = dark ? 0.90 : 0.99;
				const double hiG = dark ? 0.93 : 0.995;
				const double hiB = dark ? 0.97 : 1.00;
				straightR = straightR * (1.0 - fa) + hiR * fa;
				straightG = straightG * (1.0 - fa) + hiG * fa;
				straightB = straightB * (1.0 - fa) + hiB * fa;
				outA = std::clamp(outA + lift * 0.30, 0.0, 0.88);
			}

			if (spec > 0.001) {
				const double sa = std::clamp(spec * (dark ? 0.68 : 0.88), 0.0, 0.95);
				straightR = straightR * (1.0 - sa) + 1.0 * sa;
				straightG = straightG * (1.0 - sa) + 1.0 * sa;
				straightB = straightB * (1.0 - sa) + 1.0 * sa;
				outA = std::clamp(outA + sa * (1.0 - outA), 0.0, 0.96);
			}

			double outR = straightR * outA * mask;
			double outG = straightG * outA * mask;
			double outB = straightB * outA * mask;
			outA *= mask;

			if (mask < 0.999 && qAlpha(r) > 0) {
				const double shA = qAlpha(r) / 255.0;
				outR += (qRed(r) / 255.0) * (1.0 - outA);
				outG += (qGreen(r) / 255.0) * (1.0 - outA);
				outB += (qBlue(r) / 255.0) * (1.0 - outA);
				outA = std::clamp(outA + shA * (1.0 - outA), 0.0, 1.0);
			}

			dstRow[x] = qRgba(
			    static_cast<int>(std::clamp(outR * 255.0, 0.0, 255.0)),
			    static_cast<int>(std::clamp(outG * 255.0, 0.0, 255.0)),
			    static_cast<int>(std::clamp(outB * 255.0, 0.0, 255.0)),
			    static_cast<int>(std::clamp(outA * 255.0, 0.0, 255.0))
			);
		}
	}
	return out;
}

// Pack normalized (R=lightening, G=darkening, B=specular, A=squircleMask) for GPU backdrop shaders.
QImage buildClearMaskImage(const QImage& sg) {
	const int w = sg.width();
	const int h = sg.height();
	if (w <= 0 || h <= 0) return {};

	double minFg = 1.0;
	for (int y = h / 4; y < h * 3 / 4; y++) {
		const auto* row = reinterpret_cast<const QRgb*>(sg.constScanLine(y));
		for (int x = w / 4; x < w * 3 / 4; x++) {
			const auto px = row[x];
			const double mask = qAlpha(px) / 255.0;
			if (mask > 0.95) {
				minFg = std::min(minFg, (qRed(px) / 255.0) / mask);
			}
		}
	}
	const double floor = minFg > 0.08 ? minFg * 0.85 : 0.0;
	QImage out(w, h, QImage::Format_ARGB32_Premultiplied);
	for (int y = 0; y < h; y++) {
		const auto* srcRow = reinterpret_cast<const QRgb*>(sg.constScanLine(y));
		auto* dstRow = reinterpret_cast<QRgb*>(out.scanLine(y));
		for (int x = 0; x < w; x++) {
			const auto s = srcRow[x];
			const int a = qAlpha(s);
			if (a == 0) {
				dstRow[x] = 0;
				continue;
			}
			const double mask = a / 255.0;
			const double r = std::clamp((qRed(s) / 255.0) / mask, 0.0, 1.0);
			const double g = std::clamp((qGreen(s) / 255.0) / mask, 0.0, 1.0);
			const double normR = floor > 0.0 ? std::clamp((r - floor) / (1.0 - floor), 0.0, 1.0) : r;
			const double pR = std::pow(normR, 1.0 / 2.2);
			const double pG = std::pow(g, 1.0 / 2.2);
			dstRow[x] = qRgba(
			    static_cast<int>(std::clamp(pR * mask * 255.0, 0.0, 255.0)),
			    static_cast<int>(std::clamp(pG * mask * 255.0, 0.0, 255.0)),
			    qBlue(s),
			    a
			);
		}
	}
	return out;
}

QImage buildClearMaskFallback(const QImage& ri, bool dark) {
	const int w = ri.width();
	const int h = ri.height();
	if (w <= 0 || h <= 0) return {};

	const double baseLuma = dark ? 0.17 : 0.49;
	QImage out(w, h, QImage::Format_ARGB32_Premultiplied);
	for (int y = 0; y < h; y++) {
		const auto* srcRow = reinterpret_cast<const QRgb*>(ri.constScanLine(y));
		auto* dstRow = reinterpret_cast<QRgb*>(out.scanLine(y));
		for (int x = 0; x < w; x++) {
			const auto px = srcRow[x];
			const int a = qAlpha(px);
			if (a < 245) {
				dstRow[x] = 0;
				continue;
			}
			const double luma = (0.299 * qRed(px) + 0.587 * qGreen(px) + 0.114 * qBlue(px)) / 255.0;
			const double fg = std::clamp((luma - baseLuma) / (1.0 - baseLuma), 0.0, 1.0);
			const double darkPart = luma < baseLuma
			                          ? std::clamp((baseLuma - luma) / std::max(0.05, baseLuma), 0.0, 1.0)
			                          : 0.0;
			dstRow[x] = qRgba(
			    static_cast<int>(std::clamp(fg * 255.0, 0.0, 255.0)),
			    static_cast<int>(std::clamp(darkPart * 255.0, 0.0, 255.0)),
			    0,
			    255
			);
		}
	}
	return out;
}

// Fallback translucency for the rare bundles (e.g. ISMultisizedAssetCatalogResource) without an icrCompositor.
QImage compositeClearFallback(const QImage& ri, bool dark) {
	const int w = ri.width();
	const int h = ri.height();
	if (w <= 0 || h <= 0) return {};

	const double baseA = dark ? 0.60 : 0.54;
	const double baseLuma = dark ? 0.17 : 0.49;

	QImage out(w, h, QImage::Format_ARGB32_Premultiplied);
	for (int y = 0; y < h; y++) {
		const auto* srcRow = reinterpret_cast<const QRgb*>(ri.constScanLine(y));
		auto* dstRow = reinterpret_cast<QRgb*>(out.scanLine(y));
		for (int x = 0; x < w; x++) {
			const auto px = srcRow[x];
			const int a = qAlpha(px);
			if (a < 245) {
				dstRow[x] = px;
				continue;
			}
			const double luma = (0.299 * qRed(px) + 0.587 * qGreen(px) + 0.114 * qBlue(px)) / 255.0;
			const double fg = std::clamp((luma - baseLuma) / (1.0 - baseLuma), 0.0, 1.0);
			const double outA = std::clamp(baseA + fg * 0.24, 0.0, 0.85);
			const double baseC = dark ? 0.09 : 0.76;
			const double c = baseC * (1.0 - fg * 0.65) + 0.98 * (fg * 0.65);
			dstRow[x] = qRgba(
			    static_cast<int>(std::clamp(c * outA * 255.0, 0.0, 255.0)),
			    static_cast<int>(std::clamp(c * outA * 255.0, 0.0, 255.0)),
			    static_cast<int>(std::clamp(c * outA * 255.0, 0.0, 255.0)),
			    static_cast<int>(std::clamp(outA * 255.0, 0.0, 255.0))
			);
		}
	}
	return out;
}

QImage renderClearGlass(id icon, id desc, const IconServicesRuntime& rt, bool dark, bool maskOnly) {
	if (!rt.systemGlassAvailable) return {};

	id rp = [static_cast<QsISBundleIcon*>(icon) makeResourceProvider];
	id primary = [rp respondsToSelector:@selector(iconResource)]
	               ? [static_cast<QsISResourceProvider*>(rp) iconResource]
	               : nil;
	if (primary == nil || ![primary respondsToSelector:@selector(icrCompositor)]) return {};

	id comp = [static_cast<QsISIconResource*>(primary) icrCompositor];
	if (comp == nil) return {};

	id cd = [[rt.compositingDescClass alloc] initWithImageDescriptor:desc];
	if (cd == nil) return {};

	id stack = nil;
	id fi = [static_cast<QsISICRCompositor*>(comp) _finalizedIconForCompositingDescriptor:cd
	                                                                        producedStack:&stack];
	[cd release];
	if (fi == nil) return {};

	id gcfg = [[rt.globalConfigClass alloc] init];
	if (gcfg == nil) return {};

	auto* finalized = static_cast<QsICRFinalizedIcon*>(fi);
	auto* sg = [finalized renderedSystemGlassCompatibleIconWithConfiguration:gcfg];
	auto* ri = maskOnly ? nullptr : [finalized renderedIconWithConfiguration:gcfg];
	[gcfg release];

	if (sg == nullptr) return {};
	const auto sgImg = imageFromCGImageSRGB(sg);
	if (maskOnly) return buildClearMaskImage(sgImg);
	const auto riImg = ri != nullptr ? imageFromCGImageSRGB(ri) : QImage();
	return compositeClearGlass(sgImg, riImg, dark);
}

QImage renderWithIconServices(const QString& bundlePath, const QSize& size, const AppIconSpec& spec) {
	const auto& rt = iconServicesRuntime();
	if (!rt.available) return {};

	@autoreleasepool {
		auto* url = [NSURL fileURLWithPath:bundlePath.toNSString()];
		if (url == nil) return {};

		id icon = [[rt.bundleIconClass alloc] initWithBundleURL:url];
		if (icon == nil) return {};

		const auto pt = static_cast<CGFloat>(canonicalPointSize2x(size));
		id desc = [[rt.descriptorClass alloc] initWithSize:CGSizeMake(pt, pt) scale:2.0];
		if (desc == nil) {
			[icon release];
			return {};
		}

		auto* d = static_cast<QsISImageDescriptor*>(desc);
		switch (spec.mode) {
		case AppIconMode::Default:
			d.appearance = 0;
			d.appearanceVariant = 0;
			break;
		case AppIconMode::Dark:
			d.appearance = 1;
			d.appearanceVariant = 0;
			break;
		case AppIconMode::Clear:
		case AppIconMode::ClearMask:
			d.appearance = spec.dark ? 1 : 0;
			d.appearanceVariant = 3;
			break;
		case AppIconMode::Tinted: {
			d.appearance = spec.dark ? 1 : 0;
			d.appearanceVariant = 2;
			if (spec.tint.isValid()) {
				auto* cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
				const CGFloat comps[4] = {
				    static_cast<CGFloat>(spec.tint.redF()),
				    static_cast<CGFloat>(spec.tint.greenF()),
				    static_cast<CGFloat>(spec.tint.blueF()),
				    static_cast<CGFloat>(spec.tint.alphaF() > 0.0 ? spec.tint.alphaF() : 1.0),
				};
				auto* cgTint = CGColorCreate(cs, comps);
				if (cgTint != nullptr) {
					id ifColor = [[rt.ifColorClass alloc] initWithCGColor:cgTint];
					d.tintColor = ifColor;
					[ifColor release];
					CGColorRelease(cgTint);
				}
				CGColorSpaceRelease(cs);
			}
			break;
		}
		}

		QImage out;
		if (spec.mode == AppIconMode::Clear || spec.mode == AppIconMode::ClearMask) {
			out = renderClearGlass(icon, desc, rt, spec.dark, spec.mode == AppIconMode::ClearMask);
		}

		if (out.isNull()) {
			auto* bIcon = static_cast<QsISBundleIcon*>(icon);
			[bIcon prepareImageForDescriptor:d];
			auto* cg = [bIcon CGImageForDescriptor:d];
			out = cg != nullptr ? imageFromCGImage(cg) : QImage();
			if (!out.isNull()) {
				if (spec.mode == AppIconMode::Clear) {
					out = compositeClearFallback(out, spec.dark);
				} else if (spec.mode == AppIconMode::ClearMask) {
					out = buildClearMaskFallback(out, spec.dark);
				}
			}
		}

		[desc release];
		[icon release];
		return out;
	}
}

QImage renderWithWorkspace(const QString& bundlePath, const QSize& size) {
	@autoreleasepool {
		auto* image = [NSWorkspace.sharedWorkspace iconForFile:bundlePath.toNSString()];
		if (image == nil) return {};

		const auto w = std::max(1, size.width());
		const auto h = std::max(1, size.height());
		auto rect = NSMakeRect(0, 0, w, h);
		auto* cg = [image CGImageForProposedRect:&rect context:nil hints:nil];
		return cg != nullptr ? imageFromCGImage(cg) : QImage();
	}
}

} // namespace

QString AppIconSpec::token() const {
	switch (this->mode) {
	case AppIconMode::Default: return QStringLiteral("default");
	case AppIconMode::Dark: return QStringLiteral("dark");
	case AppIconMode::Clear:
		return QStringLiteral("clear-%1").arg(this->dark ? 1 : 0);
	case AppIconMode::ClearMask:
		return QStringLiteral("clearmask-%1").arg(this->dark ? 1 : 0);
	case AppIconMode::Tinted: {
		auto hex = this->tint.isValid()
		             ? this->tint.name(QColor::HexRgb).sliced(1)
		             : QStringLiteral("auto");
		return QStringLiteral("tinted-%1-%2").arg(this->dark ? 1 : 0).arg(hex);
	}
	}
	return QStringLiteral("default");
}

AppIconSpec AppIconSpec::fromToken(const QString& token) {
	const auto parts = token.split('-', Qt::SkipEmptyParts);
	if (parts.isEmpty()) return {};

	const auto& head = parts[0];
	if (head == QLatin1String("default")) {
		return AppIconSpec {.mode = AppIconMode::Default, .dark = false, .tint = {}};
	}
	if (head == QLatin1String("dark")) {
		return AppIconSpec {.mode = AppIconMode::Dark, .dark = true, .tint = {}};
	}
	if (head == QLatin1String("clear")) {
		const bool dark = parts.size() >= 2 && parts[1] == QLatin1String("1");
		return AppIconSpec {.mode = AppIconMode::Clear, .dark = dark, .tint = {}};
	}
	if (head == QLatin1String("clearmask")) {
		const bool dark = parts.size() >= 2 && parts[1] == QLatin1String("1");
		return AppIconSpec {.mode = AppIconMode::ClearMask, .dark = dark, .tint = {}};
	}
	if (head == QLatin1String("tinted")) {
		const bool dark = parts.size() >= 2 && parts[1] == QLatin1String("1");
		QColor tint;
		if (parts.size() >= 3 && parts[2] != QLatin1String("auto")) {
			tint = QColor(u'#' + parts[2]);
		}
		return AppIconSpec {.mode = AppIconMode::Tinted, .dark = dark, .tint = tint};
	}

	return activeAppIconSpec();
}

bool supportsCustomAppIcons() { return iconServicesRuntime().available; }

bool appExists(const QString& name) { return !resolveBundlePath(name).isEmpty(); }

void setActiveAppIconSpec(const AppIconSpec& spec) {
	QMutexLocker lock(&activeSpecMutex());
	activeSpecStorage() = spec;
}

AppIconSpec activeAppIconSpec() {
	QMutexLocker lock(&activeSpecMutex());
	return activeSpecStorage();
}

void clearAppIconCache() {
	QMutexLocker lock(&imageCacheMutex());
	imageCache().clear();
}

QImage imageFromCGImage(CGImageRef image) {
	auto width = static_cast<int>(CGImageGetWidth(image));
	auto height = static_cast<int>(CGImageGetHeight(image));
	if (width <= 0 || height <= 0) return {};

	QImage out(width, height, QImage::Format_ARGB32_Premultiplied);
	out.fill(Qt::transparent);

	auto* colorSpace = CGColorSpaceCreateDeviceRGB();
	auto* context = CGBitmapContextCreate(
	    out.bits(),
	    static_cast<size_t>(width),
	    static_cast<size_t>(height),
	    8,
	    static_cast<size_t>(out.bytesPerLine()),
	    colorSpace,
	    static_cast<uint32_t>(kCGImageAlphaPremultipliedFirst)
	        | static_cast<uint32_t>(kCGBitmapByteOrder32Little)
	);

	if (context != nullptr) {
		CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
		CGContextRelease(context);
	} else {
		out = QImage();
	}

	CGColorSpaceRelease(colorSpace);
	return out;
}

QImage renderAppIcon(const QString& name, const QSize& size, const AppIconSpec& spec) {
	const auto bundlePath = resolveBundlePath(name);
	if (bundlePath.isEmpty()) return {};

	const bool customSupported = supportsCustomAppIcons();
	const int bucket = customSupported
	                     ? canonicalPointSize2x(size) * 2
	                     : std::max(1, std::max(size.width(), size.height()));
	const auto cacheKey = QStringLiteral("%1@%2:%3").arg(
	    bundlePath,
	    QString::number(bucket),
	    customSupported ? spec.token() : QStringLiteral("legacy")
	);

	{
		QMutexLocker lock(&imageCacheMutex());
		auto it = imageCache().constFind(cacheKey);
		if (it != imageCache().constEnd()) return *it;
	}

	QImage image;
	if (customSupported) {
		image = renderWithIconServices(bundlePath, size, spec);
	}
	if (image.isNull()) {
		image = renderWithWorkspace(bundlePath, size);
	}

	if (!image.isNull()) {
		QMutexLocker lock(&imageCacheMutex());
		if (imageCache().size() >= MAX_IMAGE_CACHE_ENTRIES) {
			imageCache().clear();
		}
		imageCache().insert(cacheKey, image);
	}

	return image;
}

QPixmap appIcon(const QString& name, const QSize& size) {
	const auto image = renderAppIcon(name, size, activeAppIconSpec());
	return image.isNull() ? QPixmap() : QPixmap::fromImage(image);
}

} // namespace qs::cocoa

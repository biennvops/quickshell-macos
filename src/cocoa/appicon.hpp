#pragma once

#include <CoreGraphics/CGImage.h>

#include <qcolor.h>
#include <qimage.h>
#include <qpixmap.h>
#include <qsize.h>
#include <qstring.h>

namespace qs::cocoa {

enum class AppIconMode {
	Default,
	Dark,
	Clear,
	ClearMask,
	Tinted,
};

struct AppIconSpec {
	AppIconMode mode = AppIconMode::Default;
	bool dark = false;
	QColor tint;

	[[nodiscard]] QString token() const;
	static AppIconSpec fromToken(const QString& token);
	bool operator==(const AppIconSpec& other) const = default;
};

/// Whether macOS 26+ custom app icon appearance rendering (Default/Dark/Clear/Tinted)
/// is available at runtime.
bool supportsCustomAppIcons();

/// Fast cached check for whether `name` resolves to an installed macOS application bundle.
bool appExists(const QString& name);

/// Render an application icon with an explicit macOS 26+ appearance spec (or fallback
/// to NSWorkspace icon on older macOS). Safe to call from worker threads.
QImage renderAppIcon(const QString& name, const QSize& size, const AppIconSpec& spec);

/// Update/read the active default spec used by `appIcon()` (`image://icon/...` fallback).
void setActiveAppIconSpec(const AppIconSpec& spec);
AppIconSpec activeAppIconSpec();

/// Clear cached rendered images (for example when system appearance changes).
void clearAppIconCache();

/// Look up an application icon by name, bundle identifier, or `.app` path using the
/// active icon appearance spec. Returns a null pixmap when nothing matches.
QPixmap appIcon(const QString& name, const QSize& size);

/// Copy a CGImage into a premultiplied ARGB32 QImage through a bitmap context.
/// Shared by the icon lookup above and ScreencopyView's still captures.
QImage imageFromCGImage(CGImageRef image);

} // namespace qs::cocoa

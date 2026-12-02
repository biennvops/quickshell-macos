#pragma once

#include <qcolor.h>
#include <qobject.h>
#include <qqmlintegration.h>
#include <qquickimageprovider.h>
#include <qsize.h>
#include <qstring.h>
#include <qtmetamacros.h>

#include "appicon.hpp"

namespace qs::cocoa {

struct SystemAppIconConfig {
	AppIconMode mode = AppIconMode::Default;
	bool dark = false;
	QColor tintColor;
};

/// Read macOS's current icon appearance setting (`SLSIconAppearanceConfiguration` on macOS 26+)
/// and apply it to `setActiveAppIconSpec()` at startup before QML runs.
SystemAppIconConfig readSystemAppIconConfig();
void syncStartupAppIconSpec();

/// QML singleton controlling macOS 26+ custom app icon rendering (`Default | Dark | Clear | Tinted`
/// plus `system` sync) and live system icon-appearance observation.
class AppIcons: public QObject {
	Q_OBJECT;
	QML_NAMED_ELEMENT(AppIcons);
	QML_SINGLETON;

	Q_PROPERTY(bool supported READ supported CONSTANT);
	Q_PROPERTY(QString mode READ mode WRITE setMode NOTIFY configChanged);
	Q_PROPERTY(QString appearance READ appearance WRITE setAppearance NOTIFY configChanged);
	Q_PROPERTY(bool autoDark READ autoDark WRITE setAutoDark NOTIFY configChanged);
	Q_PROPERTY(QColor tintColor READ tintColor WRITE setTintColor NOTIFY configChanged);

	Q_PROPERTY(QString systemMode READ systemMode NOTIFY systemConfigChanged);
	Q_PROPERTY(bool systemDark READ systemDark NOTIFY systemConfigChanged);
	Q_PROPERTY(QColor systemTintColor READ systemTintColor NOTIFY systemConfigChanged);

	Q_PROPERTY(QString effectiveMode READ effectiveMode NOTIFY configChanged);
	Q_PROPERTY(bool effectiveDark READ effectiveDark NOTIFY configChanged);
	Q_PROPERTY(QColor effectiveTintColor READ effectiveTintColor NOTIFY configChanged);
	Q_PROPERTY(QString cacheKey READ cacheKey NOTIFY configChanged);
	Q_PROPERTY(int revision READ revision NOTIFY configChanged);

public:
	explicit AppIcons(QObject* parent = nullptr);
	~AppIcons() override;
	Q_DISABLE_COPY_MOVE(AppIcons);

	[[nodiscard]] bool supported() const;
	[[nodiscard]] QString mode() const { return this->mMode; }
	void setMode(const QString& mode);

	[[nodiscard]] QString appearance() const { return this->mAppearance; }
	void setAppearance(const QString& appearance);

	[[nodiscard]] bool autoDark() const { return this->mAutoDark; }
	void setAutoDark(bool autoDark);

	[[nodiscard]] QColor tintColor() const { return this->mTintColor; }
	void setTintColor(const QColor& tintColor);

	[[nodiscard]] QString systemMode() const;
	[[nodiscard]] bool systemDark() const { return this->mSystem.dark; }
	[[nodiscard]] QColor systemTintColor() const { return this->mSystem.tintColor; }

	[[nodiscard]] QString effectiveMode() const;
	[[nodiscard]] bool effectiveDark() const;
	[[nodiscard]] QColor effectiveTintColor() const;
	[[nodiscard]] QString cacheKey() const;
	[[nodiscard]] int revision() const { return this->mRevision; }

	Q_INVOKABLE [[nodiscard]] bool exists(const QString& name) const;
	Q_INVOKABLE [[nodiscard]] QString urlFor(
	    const QString& name,
	    const QString& modeOverride = QString(),
	    const QString& appearanceOverride = QString(),
	    const QColor& tintOverride = QColor()
	) const;
	Q_INVOKABLE [[nodiscard]] QString maskUrlFor(
	    const QString& name,
	    const QString& appearanceOverride = QString()
	) const;

signals:
	void configChanged();
	void systemConfigChanged();

private slots:
	void onSystemAppearanceChanged();

private:
	void refreshSystemConfig(bool emitSignals);
	void applyEffectiveSpec();
	[[nodiscard]] AppIconSpec resolvedSpec() const;

	QString mMode = QStringLiteral("system");
	QString mAppearance = QStringLiteral("auto");
	bool mAutoDark = false;
	QColor mTintColor;
	SystemAppIconConfig mSystem;
	int mRevision = 0;

	void* mObserver = nullptr;
	void* mDistAppearanceObserver = nullptr;
	void* mDistThemeObserver = nullptr;
};

/// Async-capable image provider (`image://appicon/<spec>/<name>`) for macOS app icons.
class AppIconProvider: public QQuickImageProvider {
public:
	explicit AppIconProvider(): QQuickImageProvider(QQuickImageProvider::Image) {}

	QImage requestImage(const QString& id, QSize* size, const QSize& requestedSize) override;
};

} // namespace qs::cocoa

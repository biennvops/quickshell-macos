#pragma once

#include <qobject.h>
#include <qqmlintegration.h>
#include <qtimer.h>
#include <qtmetamacros.h>

namespace qs::cocoa {

/// macOS display brightness control using DisplayServices.
class Brightness: public QObject {
	Q_OBJECT;
	QML_NAMED_ELEMENT(Brightness);
	QML_SINGLETON;

	Q_PROPERTY(float brightness READ brightness WRITE setBrightness NOTIFY brightnessChanged);
	Q_PROPERTY(bool supported READ supported CONSTANT);
	Q_PROPERTY(bool watching READ watching WRITE setWatching NOTIFY watchingChanged);

public:
	explicit Brightness(QObject* parent = nullptr);
	~Brightness() override;
	Q_DISABLE_COPY_MOVE(Brightness);

	[[nodiscard]] float brightness() const { return this->mBrightness; }
	[[nodiscard]] bool supported() const { return this->mSupported; }
	[[nodiscard]] bool watching() const { return this->mWatching; }
	void setBrightness(float val);
	void setWatching(bool watching);

	Q_INVOKABLE void refresh();
	Q_INVOKABLE void increment(float step = 0.05F);
	Q_INVOKABLE void decrement(float step = 0.05F);

signals:
	void brightnessChanged();
	void watchingChanged();

private:
	float mBrightness = 1.0F;
	bool mSupported = false;
	bool mWatching = false;
	QTimer mTimer;
	void* mDisplayServices = nullptr;
	int (*mGetBrightness)(uint32_t, float*) = nullptr;
	int (*mSetBrightness)(uint32_t, float) = nullptr;
};

} // namespace qs::cocoa

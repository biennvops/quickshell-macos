#pragma once

#include <qlist.h>

#include "../core/desktopentry.hpp"

namespace qs::cocoa {

/// Enumerate installed macOS applications from LaunchServices (`LSApplicationWorkspace`),
/// filtered to user-facing `.app` bundles under `/Applications`, `/System/Applications`,
/// Cryptexes, and `~/Applications`.
QList<ParsedDesktopEntryData> collectLaunchServicesApps();

/// Start watching LaunchServices (`LSApplicationWorkspace`) and the Applications folders
/// so `DesktopEntryManager` rescans automatically when apps are installed or removed.
void startAppIndexObserver();

} // namespace qs::cocoa

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Cocoa as Cocoa

ShellRoot {
	id: root

	readonly property string outDir: Quickshell.env("QS_APPICONS_OUT") || "/tmp/qs-appicons-test"
	property var results: ({})
	property int doneCount: 0

	readonly property var testCases: [
		{ id: "default", name: "/Applications/Safari.app", mode: "default", app: "light", tint: "" },
		{ id: "dark", name: "/Applications/Safari.app", mode: "dark", app: "dark", tint: "" },
		{ id: "clearLight", name: "/Applications/Safari.app", mode: "clear", app: "light", tint: "" },
		{ id: "clearDark", name: "/Applications/Safari.app", mode: "clear", app: "dark", tint: "" },
		{ id: "tintedCyan", name: "/Applications/Safari.app", mode: "tinted", app: "dark", tint: "#04feee" },
		{ id: "tintedPink", name: "/Applications/Safari.app", mode: "tinted", app: "light", tint: "#ff5c9a" },
		{ id: "finderClear", name: "Finder", mode: "clear", app: "dark", tint: "" },
		{ id: "legacyFallback", name: "Safari", mode: "", app: "", tint: "", iconProvider: true },
		{ id: "safariMask", name: "/Applications/Safari.app", mode: "clearmask", app: "dark", tint: "" }
	]

	FloatingWindow {
		id: win
		visible: true
		width: 256
		height: 256
		color: "transparent"

		Repeater {
			model: root.testCases

			delegate: Image {
				id: img
				required property var modelData
				width: 64
				height: 64
				asynchronous: true
				sourceSize: Qt.size(128, 128)
				source: modelData.iconProvider
					? Quickshell.iconPath(modelData.name)
					: (modelData.mode === "clearmask"
						? Cocoa.AppIcons.maskUrlFor(modelData.name, modelData.app)
						: (modelData.tint !== ""
							? Cocoa.AppIcons.urlFor(modelData.name, modelData.mode, modelData.app, modelData.tint)
							: Cocoa.AppIcons.urlFor(modelData.name, modelData.mode, modelData.app)))

				onStatusChanged: {
					if (status === Image.Ready) {
						img.grabToImage(function(res) {
							const filePath = root.outDir + "/" + img.modelData.id + ".png"
							const saved = res.saveToFile(filePath)
							const next = Object.assign({}, root.results)
							next[img.modelData.id] = {
								w: img.implicitWidth,
								h: img.implicitHeight,
								saved: saved,
								file: filePath,
								source: String(img.source)
							}
							root.results = next
							root.doneCount++
						})
					} else if (status === Image.Error) {
						const next = Object.assign({}, root.results)
						next[img.modelData.id] = { error: true, source: String(img.source) }
						root.results = next
						root.doneCount++
					}
				}
			}
		}
	}

	IpcHandler {
		target: "appicons"

		function check(): string {
			return Cocoa.AppIcons.supported ? "ok" : "unsupported"
		}

		function exists(name: string): string {
			return Cocoa.AppIcons.exists(name) ? "true" : "false"
		}

		function setMode(mode: string): string {
			const before = Cocoa.AppIcons.revision
			Cocoa.AppIcons.mode = mode
			return JSON.stringify({
				mode: Cocoa.AppIcons.mode,
				effectiveMode: Cocoa.AppIcons.effectiveMode,
				cacheKey: Cocoa.AppIcons.cacheKey,
				revision: Cocoa.AppIcons.revision,
				bumped: Cocoa.AppIcons.revision > before
			})
		}

		function setAppearance(app: string): string {
			Cocoa.AppIcons.appearance = app
			return JSON.stringify({
				appearance: Cocoa.AppIcons.appearance,
				effectiveDark: Cocoa.AppIcons.effectiveDark,
				cacheKey: Cocoa.AppIcons.cacheKey,
				revision: Cocoa.AppIcons.revision
			})
		}

		function setTint(hex: string): string {
			Cocoa.AppIcons.tintColor = hex
			return JSON.stringify({
				tintColor: String(Cocoa.AppIcons.tintColor),
				effectiveTint: String(Cocoa.AppIcons.effectiveTintColor),
				cacheKey: Cocoa.AppIcons.cacheKey,
				revision: Cocoa.AppIcons.revision
			})
		}

		function renderStatus(): string {
			return JSON.stringify({
				expected: root.testCases.length,
				doneCount: root.doneCount,
				results: root.results
			})
		}
	}
}

import QtQuick
import Quickshell
import Quickshell.Io

ShellRoot {
	id: root

	property int changes: 0

	Connections {
		target: DesktopEntries
		function onApplicationsChanged() {
			root.changes++
		}
	}

	IpcHandler {
		target: "appindex"

		function summary(): string {
			const vals = DesktopEntries.applications.values
			const byId = {}
			const nested = []
			for (let i = 0; i < vals.length; i++) {
				const e = vals[i]
				byId[e.id] = {
					name: e.name,
					icon: e.icon,
					startupClass: e.startupClass,
					cmd0: e.command.length > 0 ? e.command[0] : "",
					cmd1: e.command.length > 1 ? e.command[1] : "",
					cmd2: e.command.length > 2 ? e.command[2] : ""
				}
				const parts = (e.icon || "").split("/").filter(p => p.length > 0)
				for (let j = 0; j + 1 < parts.length; j++) {
					if (parts[j].endsWith(".app")) {
						nested.push(e.icon)
						break
					}
				}
			}
			const checkIds = [
				"com.apple.Safari",
				"com.apple.Terminal",
				"com.apple.systempreferences",
				"dev.kdrag0n.MacVirt",
				"com.vmware.fusion",
				"com.microsoft.rdc.macos",
				"dev.fasterm.app",
				"com.vphone.launchpad",
				"app.zen-browser.zen",
				"net.zenprivacy.zen",
				"com.Jackson.DynamicNotch",
				"com.utmapp.UTM",
				"md.obsidian"
			]
			const subset = {}
			for (let i = 0; i < checkIds.length; i++) {
				const k = checkIds[i]
				if (byId[k]) subset[k] = byId[k]
			}
			return JSON.stringify({
				count: vals.length,
				changes: root.changes,
				nested: nested,
				subset: subset
			})
		}

		function lookup(name: string): string {
			const exact = DesktopEntries.byId(name)
			const heur = DesktopEntries.heuristicLookup(name)
			return JSON.stringify({
				byId: exact ? { id: exact.id, name: exact.name, icon: exact.icon } : null,
				heuristic: heur ? { id: heur.id, name: heur.name, icon: heur.icon } : null
			})
		}
	}
}

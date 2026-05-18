/*
 * Atoll (DynamicIsland)
 * Copyright (C) 2024-2026 Atoll Contributors
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <https://www.gnu.org/licenses/>.
 */

import Foundation
import os

class SystemOSDManager {
    private init() {}

    // Tracks the PID we most recently suspended. macOS jetsam-exits the OSD
    // helper when idle and launchd respawns it on the next media-key press as
    // a fresh process, so we need to re-SIGSTOP every new incarnation.
    private struct SuppressionState {
        var task: Task<Void, Never>?
        var lastSuspendedPID: Int32 = -1
    }
    private static let suppressionState = OSAllocatedUnfairLock(initialState: SuppressionState())

    // MARK: - OSD helper process discovery

    // macOS Tahoe 26+ may have renamed OSDUIHelper. We discover the real name
    // once at runtime by querying launchctl, then cache it for the session.
    private static var _osdHelperNames: (process: String, service: String)?

    private static var osdHelperNames: (process: String, service: String) {
        if let cached = _osdHelperNames { return cached }
        let names = discoverOSDHelperNames()
        _osdHelperNames = names
        return names
    }

    private static var osdHelperProcessName: String { osdHelperNames.process }
    private static var osdHelperServiceName: String { osdHelperNames.service }

    /// Queries `launchctl list` to find the macOS OSD UI helper service by
    /// matching any `com.apple.*osd*` entry. Falls back to the pre-Tahoe name
    /// if nothing is found (e.g. when the process has never been launched yet).
    private static func discoverOSDHelperNames() -> (process: String, service: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = ["list"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            // Each line: "<PID-or-dash>\t<status>\t<service-name>"
            for line in output.split(separator: "\n") {
                let columns = line.split(separator: "\t", maxSplits: 2).map(String.init)
                guard columns.count == 3 else { continue }
                let serviceName = columns[2]
                guard serviceName.hasPrefix("com.apple.") &&
                      serviceName.lowercased().contains("osd") else { continue }
                // Derive the process name from the last component of the service name.
                // e.g. "com.apple.OSDUIHelper" → "OSDUIHelper"
                //      "com.apple.osduid"      → "osduid"
                let processName = String(serviceName.split(separator: ".").last ?? "OSDUIHelper")
                NSLog("Atoll OSD discovery: process=%@ service=%@", processName, serviceName)
                return (processName, serviceName)
            }
        } catch {
            NSLog("Atoll OSD discovery: launchctl query failed: %@", error.localizedDescription)
        }
        NSLog("Atoll OSD discovery: falling back to OSDUIHelper")
        return ("OSDUIHelper", "com.apple.OSDUIHelper")
    }

    // MARK: - Public interface

    /// Re-enables the system HUD by restarting the OSD helper.
    public static func enableSystemHUD() {
        stopSuppressionWatcher()
        Task.detached(priority: .background) {
            await enableSystemHUDAsync()
        }
    }

    private static func enableSystemHUDAsync() async {
        let processName = osdHelperProcessName
        let serviceName = osdHelperServiceName

        do {
            let stopTask = Process()
            stopTask.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            stopTask.arguments = ["-9", processName]
            try stopTask.run()
            stopTask.waitUntilExit()

            try await Task.sleep(nanoseconds: 200_000_000) // 200ms

            let kickstart = Process()
            kickstart.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            kickstart.arguments = ["kickstart", "gui/\(getuid())/\(serviceName)"]
            try kickstart.run()
            kickstart.waitUntilExit()

            try await Task.sleep(nanoseconds: 300_000_000) // 300ms

            await MainActor.run { print("✅ System HUD re-enabled") }
        } catch {
            await MainActor.run {
                NSLog("❌ Error while trying to re-enable OSD helper: %@", error.localizedDescription)
            }

            // Fallback: try launchctl load with the .plist path.
            do {
                let fallbackTask = Process()
                fallbackTask.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                fallbackTask.arguments = [
                    "load", "-w",
                    "/System/Library/LaunchAgents/\(osdHelperServiceName).plist"
                ]
                try fallbackTask.run()
                fallbackTask.waitUntilExit()
                await MainActor.run { print("✅ System HUD re-enabled via fallback method") }
            } catch {
                await MainActor.run {
                    NSLog("❌ Fallback method also failed: %@", error.localizedDescription)
                }
            }
        }
    }

    /// Disables the system HUD by stopping the OSD helper, then starts a
    /// background watcher that re-suspends any future incarnation launchd
    /// spawns (macOS auto-exits the helper on idle).
    public static func disableSystemHUD() {
        Task.detached(priority: .background) {
            await disableSystemHUDAsync()
        }
        startSuppressionWatcher()
    }

    private static func disableSystemHUDAsync() async {
        let serviceName = osdHelperServiceName
        do {
            let kickstart = Process()
            kickstart.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            // When macOS boots, the OSD helper doesn't start until a volume button
            // is pressed. Kickstarting it lets us acquire a PID to SIGSTOP.
            kickstart.arguments = ["kickstart", "gui/\(getuid())/\(serviceName)"]
            try kickstart.run()
            kickstart.waitUntilExit()

            // launchctl kickstart returns once the request is queued, not after
            // the helper has actually forked. Poll for the PID (up to ~5 s),
            // then suspend it, retrying if launchd respawned a fresh copy between
            // kickstart and SIGSTOP.
            var attempts = 0
            while attempts < 3 {
                let appeared = await waitForOSDHelper(timeoutMillis: 5000)
                if !appeared {
                    await MainActor.run {
                        NSLog("⚠️ OSD helper did not appear within timeout; retrying SIGSTOP anyway")
                    }
                }

                suspendOSDHelper()

                try await Task.sleep(nanoseconds: 250_000_000) // 250ms
                if let pid = osdHelperPID() {
                    suppressionState.withLock { $0.lastSuspendedPID = pid }
                    break
                }
                attempts += 1
            }

            await MainActor.run { print("✅ System HUD disabled") }
        } catch {
            await MainActor.run {
                NSLog("❌ Error while trying to hide OSD helper: %@", error.localizedDescription)
            }
        }
    }

    // MARK: - Suppression watcher

    /// Background loop that catches OSD helper respawns. macOS exits the helper
    /// after a short idle period and launchd spins up a brand-new process on
    /// the next volume/brightness keypress — that fresh PID renders the native
    /// OSD before any one-shot SIGSTOP can hit it. 150ms polling is cheap and
    /// shrinks the visible-OSD window enough to feel instant.
    private static func startSuppressionWatcher() {
        let newTask = Task.detached(priority: .background) {
            while !Task.isCancelled {
                let currentPID = osdHelperPID()
                let lastPID = suppressionState.withLock { $0.lastSuspendedPID }

                if let pid = currentPID, pid != lastPID {
                    suspendOSDHelper()
                    suppressionState.withLock { $0.lastSuspendedPID = pid }
                }
                try? await Task.sleep(nanoseconds: 150_000_000) // 150ms
            }
        }

        let previous = suppressionState.withLock { state -> Task<Void, Never>? in
            let prior = state.task
            state.task = newTask
            return prior
        }
        previous?.cancel()
    }

    private static func stopSuppressionWatcher() {
        let previous = suppressionState.withLock { state -> Task<Void, Never>? in
            let prior = state.task
            state.task = nil
            state.lastSuspendedPID = -1
            return prior
        }
        previous?.cancel()
    }

    // MARK: - Process helpers

    /// Polls for the OSD helper process, returning true as soon as one appears
    /// or false if `timeoutMillis` elapses with no match.
    private static func waitForOSDHelper(timeoutMillis: Int) async -> Bool {
        let pollIntervalNanos: UInt64 = 200_000_000 // 200ms
        let maxAttempts = max(1, timeoutMillis / 200)
        for _ in 0..<maxAttempts {
            if isOSDHelperRunning() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNanos)
        }
        return isOSDHelperRunning()
    }

    /// Returns the newest OSD helper PID, or nil if none.
    private static func osdHelperPID() -> Int32? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-n", osdHelperProcessName]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let trimmed = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Int32(trimmed)
        } catch {
            return nil
        }
    }

    /// Sends SIGSTOP to all OSD helper processes. Idempotent.
    private static func suspendOSDHelper() {
        let stop = Process()
        stop.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        stop.arguments = ["-STOP", osdHelperProcessName]
        stop.standardError = Pipe()
        do {
            try stop.run()
            stop.waitUntilExit()
        } catch {
            NSLog("Suppression watcher: failed to SIGSTOP OSD helper: %@", error.localizedDescription)
        }
    }

    /// Returns true if the OSD helper process is currently running.
    public static func isOSDHelperRunning() -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = [osdHelperProcessName]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return task.terminationStatus == 0 && !(output?.isEmpty ?? true)
        } catch {
            return false
        }
    }

    /// Async version of status checking to avoid main thread blocking.
    public static func isOSDHelperRunningAsync() async -> Bool {
        return await withCheckedContinuation { continuation in
            Task.detached(priority: .background) {
                continuation.resume(returning: isOSDHelperRunning())
            }
        }
    }

    // MARK: - Deprecated shims (kept for call-site compatibility)

    @available(*, deprecated, renamed: "isOSDHelperRunning")
    public static func isOSDUIHelperRunning() -> Bool { isOSDHelperRunning() }

    @available(*, deprecated, renamed: "isOSDHelperRunningAsync")
    public static func isOSDUIHelperRunningAsync() async -> Bool {
        await isOSDHelperRunningAsync()
    }
}

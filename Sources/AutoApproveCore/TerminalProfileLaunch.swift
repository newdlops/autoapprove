import Foundation

extension TerminalProfileLauncher {
    private struct Reply: Decodable {
        var tty: String?
        var windowID: UInt32?
        var waiting: Bool?
        var error: String?
        var commandAttempted: Bool?
    }

    package static func createWindowScript(_ entry: TerminalProfileEntry) throws -> String {
        let settings = try AutomationScript.literal(entry.terminalTab?.settingsName as Any? ?? NSNull())
        return """
        (()=>{
          const app=Application('com.apple.Terminal'),settings=\(settings);
          \(TerminalProfileScriptQueries.inventory)
          let commandAttempted=false;
          try {
            if(settings!==null&&!app.settingsSets.byName(settings).exists())throw Error('저장한 Terminal 설정 프로필이 없습니다.');
            const before=app.running()?inventory():[];
            if(before.length && app.frontmost())throw Error('Terminal에서 작업 중입니다. 다른 앱으로 이동한 뒤 새 창 복원을 다시 시도해주세요.');
            commandAttempted=true;
            const tty=app.doScript('').tty();
            const row=uniqueRow(inventory(),tty);
            if(!row||before.some(old=>old.tty===tty))throw Error('새 Terminal 창의 탭을 확인하지 못했습니다.');
            return JSON.stringify(row);
          }catch(error){return JSON.stringify({error:String(error.message||error),commandAttempted});}
        })();
        """
    }

    private static func runtime(for entry: TerminalProfileEntry) async throws -> CodexProfileLaunchRuntime {
        if let runtime = try CodexBundledRuntime.bundled() {
            return try await CodexProfileLaunchRuntime.resolve(entry: entry, runtime: runtime, server: .local(executable:runtime.executable))
        }
        guard let candidate = try CodexCLIContext.resolve(home: entry.providerHome ?? NSHomeDirectory()+"/.codex", userHome:NSHomeDirectory(), executable:nil) else {
            throw AppError.message("공식 Codex CLI를 찾지 못했습니다. Codex를 설치한 뒤 다시 복원해주세요.")
        }
        let cli = try CodexOfficialExecutable.context(candidate)
        return try await CodexProfileLaunchRuntime.resolveInstalled(entry:entry, cli:cli, server:.local(executable:cli.executable))
    }

    public static func launch(_ entry: TerminalProfileEntry, anchorTTY: String? = nil,
                              openTab: (@Sendable (String,String?) throws -> String)? = nil,
                              execute: (@Sendable (String,TerminalProfileEntry.Host) throws -> String)? = nil,
                              recoverMissing: (@Sendable (TerminalProfileEntry) throws -> TerminalProfileEntry)? = nil) async throws -> String {
        let batch = CodexProfileLaunchBatch.current
        let work = Task.detached(priority:.userInitiated) {
            try await launch(entry, anchor: anchorTTY, batch: batch, openTab: openTab, execute: execute, recoverMissing: recoverMissing)
        }
        return try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
    }

    private static func launch(_ supplied: TerminalProfileEntry, anchor: String?, batch: CodexProfileLaunchBatch?,
                               openTab: (@Sendable (String,String?) throws -> String)?,
                               execute: (@Sendable (String,TerminalProfileEntry.Host) throws -> String)?,
                               recoverMissing: (@Sendable (TerminalProfileEntry) throws -> TerminalProfileEntry)?) async throws -> String {
        let runtime: CodexProfileLaunchRuntime?, command: String
        let entry: TerminalProfileEntry
        do {
            try Task.checkCancellation()
            let original = try supplied.validated()
            if original.agent != "codex" { runtime = nil }
            else if let batch { runtime = try await batch.runtime(for: original) { try await Self.runtime(for: original) } }
            else { runtime = try await Self.runtime(for: original) }
            if original.agent == "codex", original.resumesConversation, try CodexProfileResume.preflight(original) == .missing {
                guard let recoverMissing else { throw CodexProfileResume.missing(original) }
                entry = try recoverMissing(original)
            } else { entry = original }
            let refreshed = entry.conversationID != original.conversationID ? entry : TerminalProfileExecutionSettingsReader.refreshed([entry])[0]
            command = try refreshed.resumeCommand(nativeRuntimeRoot:nil, bundledRuntime:runtime?.bundled, compatibleCLI:runtime?.installed, standalone:runtime?.standalone ?? false)
            try runtime?.verifyUnchanged()
        } catch let failure as TerminalProfileLaunchFailure { throw failure }
        catch { throw TerminalProfileLaunchFailure(.notSent, .unchanged, error.localizedDescription) }

        @Sendable func send(_ body: String, validating target: CodexProfileLaunchBatch.Location?) throws -> Reply {
            try sendScript(body, target: target, entry: entry, execute: execute)
        }

        let tty: String
        if entry.host == .iterm {
            do {
                let reply = try send(script(entry,targetTTY:nil,command:command), validating: nil)
                if let message = reply.error { throw TerminalProfileLaunchFailure(reply.commandAttempted == false ? .notSent:.uncertain,.unchanged,message) }
                guard let device = reply.tty, validTTY(device) else { throw AppError.message("iTerm2에서 연 새 세션을 확인하지 못했습니다.") }
                tty = device
            } catch let error as AutomationIPC.InputNotStarted { throw TerminalProfileLaunchFailure(.notSent,.unchanged,error.localizedDescription) }
            catch let error as TerminalAdapterError { throw TerminalProfileLaunchFailure(.notSent,.unchanged,error.localizedDescription) }
        } else {
            do { tty = try await launchTerminal(entry, command:command, anchor:anchor, batch:batch, openTab:openTab, send:send) }
            catch let known as TerminalProfileLaunchFailure { throw known }
            catch let adapter as RemoteHTTPError { throw adapter } // Injected legacy adapter
            catch { throw TerminalProfileLaunchFailure(.notSent,.unchanged,error.localizedDescription) }
        }
        do {
            try TerminalProfileLaunchObservation.confirmCLI(entry,tty:tty)
            return tty
        } catch {
            let originalError = error
            guard !Task.isCancelled, entry.agent == "codex", entry.resumesConversation, entry.host == .terminal,
                  let batch, let location = try await batch.reusableLocation(for: entry.id), location.tty == tty,
                  (try? TerminalProfileLaunchObservation.shellReady(tty, requiredDirectory: nil)) == true else {
                throw TerminalProfileLaunchFailure(.delivered,.located(tty),originalError.localizedDescription)
            }
            let frame = try? await ScreenHostAdapter.live(.terminal).readForValidation([.init(tty: tty)], host: .terminal)
            guard let screen = frame?.screens.first(where: { $0.tty == tty }),
                  CodexProfileResume.showsMissingID(screen.contents, id: entry.conversationID) else {
                throw TerminalProfileLaunchFailure(.delivered,.located(tty),originalError.localizedDescription)
            }
            do {
                let retry: TerminalProfileEntry
                if try CodexProfileResume.preflight(entry, read: { try CodexProfileResume.inspect($0, verifyResume: true) }) == .ready {
                    retry = entry
                } else if let recoverMissing {
                    retry = try recoverMissing(entry)
                } else { throw CodexProfileResume.missing(entry) }
                try Task.checkCancellation()
                try runtime?.verifyUnchanged()
                let retryCommand = try retry.resumeCommand(nativeRuntimeRoot: nil, bundledRuntime: runtime?.bundled,
                                                           compatibleCLI: runtime?.installed, standalone: false)
                // Keep the confirmed destination. A vanished window cannot be replaced by a new one on this retry.
                let confirmed = try await launchTerminal(retry, command: retryCommand, anchor: anchor, batch: batch,
                                                         openTab: openTab, send: send, requiredTTY: tty)
                try TerminalProfileLaunchObservation.confirmCLI(retry, tty: confirmed)
                return confirmed
            } catch var failure as TerminalProfileLaunchFailure {
                if failure.missingConversationID != nil {
                    let id = failure.missingConversationID
                    failure = TerminalProfileLaunchFailure(.notSent, .located(tty), failure.message)
                    failure.missingConversationID = id
                }
                throw failure
            } catch { throw TerminalProfileLaunchFailure(.delivered,.located(tty),error.localizedDescription) }
        }
    }

    private static func sendScript(_ body: String, target: CodexProfileLaunchBatch.Location?, entry: TerminalProfileEntry,
                                   execute: (@Sendable (String,TerminalProfileEntry.Host) throws -> String)? = nil) throws -> Reply {
        try Task.checkCancellation()
        let host = entry.host == .iterm ? "iTerm2" : "Terminal"
        let data = try AutomationIPC.shared.runInput(host:host, budget:8, admissionWait:5) {
            if let target {
                guard let owner = target.owner, TerminalProcessLookup.identity(pid: owner.pid) == owner else { throw TerminalProfileAccessError.terminalNotRunning }
                if target.requiredDirectory != nil,
                   try !TerminalProfileLaunchObservation.shellReady(target.tty, requiredDirectory: target.requiredDirectory) {
                    throw TerminalProfileLaunchObservation.AddressChanged.directory
                }
            }
            do {
                if let execute { return try execute(body, entry.host) }
                return try AutomationScript.run(body, app:host, denied:entry.host == .iterm ? .automationDenied("iTerm2"):.permissionDenied, timeout:8)
            } catch let error as CancellationError {
                // After admission the script may already have created a window.
                throw AppError.message(error.localizedDescription)
            }
        }
        return try JSONDecoder().decode(Reply.self, from:Data(data.utf8))
    }

    public static func prepareTerminal(_ entry: TerminalProfileEntry, anchor: String?) async throws -> String {
        guard let batch = CodexProfileLaunchBatch.current else { throw AppError.message("복원할 탭 배치를 찾지 못했습니다.") }
        let location: CodexProfileLaunchBatch.Location
        do {
            location = try await locate(entry, anchor: anchor, batch: batch, openTab: nil, send: { body, target in
                try sendScript(body, target: target, entry: entry)
            })
        } catch let known as TerminalProfileLaunchFailure { throw known }
        catch { throw TerminalProfileLaunchFailure(.notSent, .unchanged, error.localizedDescription) }
        let owner = try TerminalProcessLookup.running()
        guard location.owner == nil || location.owner == owner else { throw TerminalProfileAccessError.terminalNotRunning }
        let reserved = CodexProfileLaunchBatch.Location(tty: location.tty, windowID: location.windowID,
                                                        requiredDirectory: location.requiredDirectory, owner: owner)
        batch.reservedLocations.withLock { $0[entry.id] = reserved }
        batch.openedTabs.withLock { $0[entry.id] = reserved }
        return reserved.tty
    }

    private static func locate(_ entry: TerminalProfileEntry, anchor: String?, batch: CodexProfileLaunchBatch?,
                               openTab: (@Sendable (String,String?) throws -> String)?,
                               send: @Sendable (String, CodexProfileLaunchBatch.Location?) throws -> Reply,
                               requiredTTY: String? = nil) async throws -> CodexProfileLaunchBatch.Location {
        var location = try await batch?.reusableLocation(for: entry.id)
        if let requiredTTY, location?.tty != requiredTTY {
            throw TerminalProfileLaunchFailure(.notSent, .unchanged, "복구하던 원래 탭이 닫히거나 바뀌었습니다.")
        }
        var insertionAnchor = anchor
        var expectedWindow: UInt32?
        if location == nil, let layout = entry.terminalTab, let batch {
            let slot = try await batch.destination(layout,anchor:anchor)
            insertionAnchor = slot.anchor
            expectedWindow = slot.windowID
            if let tty = slot.tty, let id = slot.windowID { location = .init(tty: tty, windowID: id, requiredDirectory: slot.requiredDirectory) }
        }
        try Task.checkCancellation()
        try await batch?.verifyTerminalOwner()
        if location == nil {
            if let insertionAnchor {
                if let openTab {
                    let tty = try openTab(insertionAnchor, entry.terminalTab?.settingsName)
                    guard let window = try TerminalProfileSlots.read(layouts: []).windows.first(where: { $0.ttys.contains(tty) }) else {
                        throw TerminalProfileLaunchFailure(.notSent,.unknown,"새 탭 위치를 확인하지 못했습니다.")
                    }
                    location = .init(tty: tty, windowID: window.id)
                } else {
                    let tty = try TerminalProfileTabOpener.openForProfile(anchorTTY:insertionAnchor, settingsName:entry.terminalTab?.settingsName,
                        expectedWindowID:expectedWindow, pending:batch?.pendingTabs.withLock { $0[entry.id] },
                        remember: { pending in batch?.pendingTabs.withLock { $0[entry.id] = pending } }) { tty, id in
                            location = .init(tty: tty, windowID: id)
                            batch?.openedTabs.withLock { $0[entry.id] = .init(tty: tty, windowID: id) }
                            _ = batch?.pendingTabs.withLock { $0.removeValue(forKey: entry.id) }
                        }
                    guard location?.tty == tty else { throw TerminalProfileLaunchFailure(.notSent,.unknown,"새 탭 위치를 확인하지 못했습니다.") }
                }
            } else {
                try TerminalProfileNewWindow.requireTabBar(forPendingTabs: await batch?.pendingCount(for: entry) ?? 1)
                do {
                    let reply = try send(createWindowScript(entry), nil)
                    if let message = reply.error { throw TerminalProfileLaunchFailure(.notSent,reply.commandAttempted == false ? .unchanged:.unconfirmedWindow,message) }
                    guard let tty = reply.tty, validTTY(tty), let id = reply.windowID, id > 0 else { throw AppError.message("새 Terminal 창을 확인하지 못했습니다.") }
                    location = .init(tty: tty, windowID: id)
                } catch let known as TerminalProfileLaunchFailure { throw known }
                catch let error as AutomationIPC.InputNotStarted { throw TerminalProfileLaunchFailure(.notSent,.unchanged,error.localizedDescription) }
                catch let error as CancellationError { throw TerminalProfileLaunchFailure(.notSent,.unchanged,error.localizedDescription) }
                catch { throw TerminalProfileLaunchFailure(.notSent,.unconfirmedWindow,error.localizedDescription) }
            }
        }
        guard let location else { throw TerminalProfileLaunchFailure(.notSent,.unknown,"Terminal 탭 위치를 확인하지 못했습니다.") }
        batch?.openedTabs.withLock { $0[entry.id] = location }
        return location
    }

    private static func launchTerminal(_ entry: TerminalProfileEntry, command: String, anchor: String?, batch: CodexProfileLaunchBatch?,
                                       openTab: (@Sendable (String,String?) throws -> String)?,
                                       send: @Sendable (String, CodexProfileLaunchBatch.Location?) throws -> Reply,
                                       requiredTTY: String? = nil) async throws -> String {
        let location: CodexProfileLaunchBatch.Location
        if let reserved = batch?.reservedLocations.withLock({ $0[entry.id] }) {
            guard requiredTTY == nil || requiredTTY == reserved.tty else {
                throw TerminalProfileLaunchFailure(.notSent, .unchanged, "예약한 탭이 바뀌었습니다.")
            }
            location = reserved
        } else {
            location = try await locate(entry, anchor: anchor, batch: batch, openTab: openTab, send: send, requiredTTY: requiredTTY)
        }
        let tab = TerminalProfileLaunchFailure.Tab.located(location.tty)
        let file: TerminalProfileCommandFile
        do { file = try TerminalProfileCommandFile(command:command) }
        catch { throw TerminalProfileLaunchFailure(.notSent,tab,error.localizedDescription) }
        defer { file.withdraw() }
        do {
            try await withTaskCancellationHandler(operation: {
                try await batch?.verifyTerminalOwner()
                let owner = try TerminalProcessLookup.running()
                guard location.owner == nil || location.owner == owner else { throw TerminalProfileAccessError.terminalNotRunning }
                let target = CodexProfileLaunchBatch.Location(tty: location.tty, windowID: location.windowID,
                    requiredDirectory: location.requiredDirectory, owner: owner)
                batch?.openedTabs.withLock { $0[entry.id] = target }
                let script = try script(entry,targetTTY:location.tty,command:"",commandFile:file,existingWindowID:location.windowID)
                var waitingReason: String?
                try TerminalProfileLaunchObservation.sendWhenReady(waitingReason:{waitingReason},shellReady: {
                    let ready = try TerminalProfileLaunchObservation.shellReady(location.tty, requiredDirectory: location.requiredDirectory)
                    if !ready { waitingReason = nil }
                    return ready
                }) {
                    let reply = try send(script, target)
                    if reply.waiting == true { waitingReason = reply.error; return false }
                    if let message = reply.error { throw AppError.message(message) }
                    guard reply.tty == location.tty else { throw AppError.message("명령을 보낸 대상 탭을 확인하지 못했습니다.") }
                    return true
                }
                try file.waitForShell()
            }, onCancel: { file.withdraw() })
        } catch TerminalProfileLaunchObservation.AddressChanged.directory {
            _ = batch?.openedTabs.withLock { $0.removeValue(forKey: entry.id) }
            await batch?.discardInitialSlots()
            throw TerminalProfileLaunchFailure(.notSent, .unchanged, "대상 탭의 작업 폴더가 바뀌었습니다. 다시 복원하면 현재 배치를 확인합니다.")
        } catch {
            // Unlinking first makes the file's own rm fail, so its && command
            // cannot run even if the shell already opened the file.
            let delivery: TerminalProfileLaunchFailure.Command = file.withdraw() ? .notSent : .uncertain
            let state: TerminalProfileLaunchFailure.Tab
            do {
                let windows = try TerminalProfileSlots.read(layouts: []).windows
                if windows.contains(where: { $0.id == location.windowID && $0.ttys.contains(location.tty) }) {
                    state = tab
                } else {
                    state = .unchanged
                    _ = batch?.openedTabs.withLock { $0.removeValue(forKey: entry.id) }
                    await batch?.discardInitialSlots()
                }
            } catch { state = .unknown }
            throw TerminalProfileLaunchFailure(delivery, state, error.localizedDescription)
        }
        return location.tty
    }
}

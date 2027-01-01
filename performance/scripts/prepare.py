"""Instrument a disposable git archive only. Never edit the checked-out application."""
import sys
from pathlib import Path

src = Path(sys.argv[1]).resolve()
if src.parent != Path(__file__).resolve().parents[1] / '.local' or not src.name.startswith('source.'):
    raise SystemExit('Expected disposable profiling source directory')
app = src / 'boringNotch'
domain = 'theboringteam.boringnotch'


def patch(path, before, after):
    text = path.read_text()
    if before not in text:
        raise SystemExit(f'Unrecognized source layout in {path}: {before}')
    path.write_text(text.replace(before, after))


patch(src / 'boringNotch.xcodeproj/project.pbxproj', 'PRODUCT_BUNDLE_IDENTIFIER = ' + domain,
      'PRODUCT_BUNDLE_IDENTIFIER = ' + domain + '.profiling')
for path in app.rglob('*.swift'):
    if domain in path.read_text():
        patch(path, domain, domain + '.profiling')
shelf = app / 'components/Shelf/Services/ShelfPersistenceService.swift'
if shelf.exists():
    patch(shelf, 'appendingPathComponent("boringNotch",', 'appendingPathComponent("boringNotch.profiling",')
entry = app / 'boringNotchApp.swift'
patch(entry, 'startingUpdater: true', 'startingUpdater: false')
patch(entry, 'if coordinator.firstLaunch {', 'if false {')
patch(entry, 'else if MusicManager.shared.isNowPlayingDeprecated', 'else if false && MusicManager.shared.isNowPlayingDeprecated')
patch(entry, 'func applicationDidFinishLaunching(_ notification: Notification) {', '''
    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.set(false, forKey: "firstLaunch")
        print("BENCH launched")
        fflush(stdout)
''')
manager = app / 'managers/NtfyManager.swift'
if not manager.exists():
    # Upstream comparison builds only support the baseline scenario.
    sys.exit(0)
patch(manager, '        setupSettingsObserver()', '''
        let env = ProcessInfo.processInfo.environment
        guard let port = UInt16(env["BENCH_PORT"] ?? ""), let list = env["BENCH_TOPICS"] else {
            fatalError("Run via profile.sh")
        }
        let origin = "http://127.0.0.1:\\(port)"
        let topics = list.split(separator: ",").map(String.init)
        Defaults[.ntfyServerURL] = origin
        Defaults[.ntfyEnabledTopics] = [origin + "/benchmark": topics]
        Defaults[.ntfyEnableSneakPeek] = env["BENCH_PREVIEW"] == "1"
        Defaults[.ntfyPreviewSeconds] = 3
        Defaults[.ntfyTopicPreferences] = Dictionary(uniqueKeysWithValues: topics.map { topic in
            let key = NtfyTopicPreferences.key(account: origin + "/benchmark", topic: topic)
            return (key, NtfyTopicPreferences(sound: env["BENCH_SOUND"] == "1"))
        })
        Defaults[.boringNtfy] = !topics.isEmpty
        setupSettingsObserver()''')
patch(app / 'managers/NtfyNotifications.swift', '            viewModel.present(unread)', '''
            viewModel.present(unread)
            print("BENCH preview", Date().timeIntervalSince1970, settings.sound ? "sound" : "silent")
            fflush(stdout)''')
patch(manager, '        let inserted = viewModel.apply(message)', '''
        let inserted = viewModel.apply(message)
        if inserted || message.event == .message_clear {
            print("BENCH event", message.id, Date().timeIntervalSince1970, inserted ? "message" : "clear")
            fflush(stdout)
            if let count = benchmarkReadAfter, inserted {
                benchmarkCount += 1
                if benchmarkCount == count { markAllRead(in: nil) }
            }
        }''')
patch(manager, '    private func handleResponse(', '    private var benchmarkCount = 0\n    private func handleResponse(')
patch(manager, '                    viewModel.updateConnectionState(.failed(NtfyError.describe(error)), for: topic)', """
                    let failure = error as NSError
                    print("BENCH failure", topic, Date().timeIntervalSince1970, failure.domain, failure.code,
                          NtfyRetryPolicy.retryable(error) ? "retry" : "stop")
                    fflush(stdout)
                    viewModel.updateConnectionState(.failed(NtfyError.describe(error)), for: topic)""")
patch(manager, '            viewModel.setRetryCursor(since, for: topic)', """
            print("BENCH historyFailure", topic, Date().timeIntervalSince1970, (error as NSError).code)
            fflush(stdout)
            viewModel.setRetryCursor(since, for: topic)""")
patch(manager, '            connections[topic]?.caughtUp = true', '''            connections[topic]?.caughtUp = true
            print("BENCH ready", topic, Date().timeIntervalSince1970)
            fflush(stdout)''')
# Controlled A/B experiment. The default path still uses the original policy.
patch(manager, 'NtfyRetryPolicy.retryable(error) ? "retry" : "stop"',
      'benchmarkRetry(error) ? "retry" : "stop"')
patch(manager, 'guard NtfyRetryPolicy.retryable(error) else {\n                        connections.removeValue',
      'guard benchmarkRetry(error) else {\n                        connections.removeValue')
patch(manager, '    private var benchmarkCount = 0', """
    private func benchmarkRetry(_ error: Error) -> Bool {
        let cause = error as NSError
        if ProcessInfo.processInfo.environment["BENCH_RETRY"] == "1",
           cause.domain == NSPOSIXErrorDomain, cause.code == Int(ENOTCONN) {
            return true
        }
        return NtfyRetryPolicy.retryable(error)
    }

    private let benchmarkReadAfter = Int(ProcessInfo.processInfo.environment["BENCH_READ_AFTER"] ?? "")
    private var benchmarkCount = 0""")
# Only the disposable credential provider supplies the one-time token.
credentials = app / 'managers/NtfyCredentials.swift'
s = credentials.read_text()
a = s.index('    static func load(server input:')
b = s.index('    static func configuration(', a)
credentials.write_text(s[:a] + '''    static func load(server input: String) throws -> NtfyServerConfiguration {
        let origin = try canonicalServer(input)
        guard origin == "http://127.0.0.1:" + (ProcessInfo.processInfo.environment["BENCH_PORT"] ?? "") else {
            throw CredentialError.invalidServer
        }
        return try NtfyServerConfiguration(origin: origin, auth: .none)
    }

''' + s[b:])
url = app / 'managers/NtfyURLBuilder.swift'
patch(url, '        var request = URLRequest(url: url)', '''
        guard url.host == "127.0.0.1", let token = ProcessInfo.processInfo.environment["BENCH_TOKEN"],
              url.port == Int(ProcessInfo.processInfo.environment["BENCH_PORT"] ?? "") else {
            throw NtfyError.invalidURL
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")''')
history = app / 'managers/NtfyHistory.swift'
s = history.read_text()
a = s.index('            let support = try manager.url(')
b = s.index('            if createDirectory', a)
s = s[:a] + '''            let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BENCH_DIR"]!)
''' + s[b:]
a = s.index('        private func key(account:')
b = s.index('        private func write(', a)
history.write_text(s[:a] + '''        private let temporaryKey = SymmetricKey(size: .bits256)
        private func key(account: String, create: Bool) throws -> SymmetricKey { temporaryKey }

''' + s[b:])

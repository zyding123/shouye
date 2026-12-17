//  LidGuard (守夜) — Mac 合盖不休眠开关
//  只做一件事：通过 macOS 自带的 pmset 开关，让合盖不进入休眠；
//  关闭时回读确认；恢复失败保留重试，不把失败报告为成功。
//
//  三重保险：
//   1. 正常退出（Cmd+Q / 菜单退出 / 注销）→ 同步恢复默认
//   2. 独立名称的看门狗：主进程消失后尝试恢复，失败继续重试
//   3. 电量低于阈值且未接电源 → 自动恢复默认

import Cocoa
import IOKit
import Carbon

// MARK: - 常量

let kGrantPath   = "/etc/sudoers.d/lidguard-disablesleep"
let kPmset       = "/usr/bin/pmset"
let kSudo        = "/usr/bin/sudo"
let kVisudo      = "/usr/sbin/visudo"
let kWatchOwnerFile = NSHomeDirectory() + "/.lidguard/watchdog-owner"
let kPowerLockFile = NSHomeDirectory() + "/.lidguard/power.lock"
let kLoginAgent  = NSHomeDirectory() + "/Library/LaunchAgents/com.aries.lidguard.plist"

// MARK: - 进程身份校验（看门狗只监控指定路径的父进程）
// proc_pidpath 由系统 libproc 提供，可直接调用

func executablePath(of pid: Int32) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    let size = buf.count
    let n = buf.withUnsafeMutableBufferPointer { base -> Int32 in
        guard let p = base.baseAddress else { return -1 }
        return proc_pidpath(pid, p, UInt32(size))
    }
    guard n > 0 else { return nil }
    return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
}

func isAlive(_ pid: Int32) -> Bool {
    return kill(pid, 0) == 0
}

func selfExecutablePath() -> String {
    return URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().path
}

func watchdogExecutablePath() -> String {
    return (selfExecutablePath() as NSString).deletingLastPathComponent + "/LidGuardWatchdog"
}

let kPrefAutoEnable = "autoEnableOnLaunch"
let kPrefLogin      = "startAtLogin"
let kPrefFloor      = "batteryFloor"
let kPrefLockOnLid  = "lockOnLidClose"      // 合盖时自动锁屏
let kPrefOffDelay   = "displayOffDelay"     // 锁屏后多少秒息屏；-1 = 不自动息屏
let kPrefPauseOnExternal = "pauseOnExternalDisplay"  // 接外接显示器时自动暂停（默认开）

let defaults = UserDefaults.standard

// MARK: - 进程执行helper

func runTask(_ path: String, _ args: [String], timeout: TimeInterval = 5) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "无法执行 \(path)：\(error.localizedDescription)") }
    pipe.fileHandleForWriting.closeFile()
    let fd = pipe.fileHandleForReading.fileDescriptor
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    var output = Data()
    var bytes = [UInt8](repeating: 0, count: 4096)
    func drain() {
        // 每轮有上限，持续输出的子进程也不能饿死超时检查。
        for _ in 0..<64 {
            let n = read(fd, &bytes, bytes.count)
            if n <= 0 { break }
            if output.count < 1_048_576 { output.append(contentsOf: bytes.prefix(n)) }
        }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + max(timeout, 0.1)
    while p.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
        drain()
        usleep(10_000)
    }
    let timedOut = p.isRunning
    if timedOut {
        p.terminate()
        let grace = ProcessInfo.processInfo.systemUptime + 0.3
        while p.isRunning && ProcessInfo.processInfo.systemUptime < grace { usleep(10_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
    drain()
    pipe.fileHandleForReading.closeFile()
    if timedOut { return (-2, "命令超时：\(path)") }
    p.waitUntilExit()
    return (p.terminationStatus, String(data: output, encoding: .utf8) ?? "")
}

func shellLine(_ s: String) -> String {
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - 事件日志（落盘，方便事后排查；系统统一日志在本机不方便查）

let kEventLog = NSHomeDirectory() + "/.lidguard/events.log"

func tsNow() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.string(from: Date())
}

func logEvent(_ msg: String) {
    NSLog("LidGuard: %@", msg)
    let line = "\(tsNow())  \(msg)\n"
    let dir = (kEventLog as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    if let h = FileHandle(forWritingAtPath: kEventLog) {
        h.seekToEndOfFile()
        if let d = line.data(using: .utf8) { h.write(d) }
        h.closeFile()
    } else {
        try? line.write(toFile: kEventLog, atomically: true, encoding: .utf8)
    }
}

// 回读系统真实状态：pmset -g 无需管理员权限即可读取 SleepDisabled
func currentSleepDisabled() -> Bool? {
    let (code, out) = runTask(kPmset, ["-g"])
    guard code == 0 else { return nil }
    for raw in out.split(separator: "\n") {
        let line = shellLine(String(raw))
        let fields = line.split(whereSeparator: { $0.isWhitespace })
        if fields.first == "SleepDisabled", fields.count == 2 {
            if fields[1] == "1" { return true }
            if fields[1] == "0" { return false }
        }
    }
    return nil
}

// MARK: - 合盖状态、锁屏、息屏

/// 直接向 IOKit 读取「盖子是否合上」。不起子进程、不联网、只读。
func isLidClosed() -> Bool? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    guard let prop = IORegistryEntryCreateCFProperty(service,
                                                     "AppleClamshellState" as CFString,
                                                     kCFAllocatorDefault, 0) else { return nil }
    let value = prop.takeRetainedValue()
    if let n = value as? NSNumber { return n.boolValue }
    if let b = value as? Bool { return b }
    return nil
}

/// 进入真正的锁屏（弹出密码输入界面），与按电源键锁屏效果一致。
///
/// 实现说明：调用系统 login.framework 的 SACLockScreenImmediate。
/// 关键坑：这个框架的二进制**只存在于 dyld 系统缓存里，磁盘上并没有文件**
/// （`ls` 会显示断链、`nm` 也读不到符号），所以**不能用"文件是否存在"来判断接口有没有**——
/// 必须直接 dlopen 让它走缓存解析。本机已实测：dlopen 成功、符号存在。
private let kLoginFwPath = "/System/Library/PrivateFrameworks/login.framework/Versions/A/login"
private typealias SACLockScreenImmediateFn = @convention(c) () -> Int32
private var loginFrameworkHandle: UnsafeMutableRawPointer?

@discardableResult
func lockScreenNow() -> Bool {
    // 返回值只表示锁屏请求被接口接受；真正锁定由控制器随后回读确认。
    if loginFrameworkHandle == nil { loginFrameworkHandle = dlopen(kLoginFwPath, RTLD_LAZY) }
    guard let h = loginFrameworkHandle, let sym = dlsym(h, "SACLockScreenImmediate") else {
        logEvent("锁屏接口不可用；不会把息屏当作锁屏成功")
        return false
    }
    let fn = unsafeBitCast(sym, to: SACLockScreenImmediateFn.self)
    let code = fn()
    logEvent("已发送锁屏请求，返回 \(code)")
    return code == 0
}

/// 查询系统当前是否处于锁屏状态（只读）
func isScreenLocked() -> Bool? {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
    if let b = dict["CGSSessionScreenIsLocked"] as? Bool { return b }
    return nil
}

/// 是否接着外接显示器（内置屏之外的任意一块）。
/// 用「在线」而不是「活跃」：显示器息屏但线还插着，也算是在桌面场景里。
func hasExternalDisplay() -> Bool {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return false }
    for i in 0..<Int(count) where CGDisplayIsBuiltin(ids[i]) == 0 {
        return true
    }
    return false
}

let kDisplaysChanged = Notification.Name("LidGuardDisplaysChanged")

/// 注册显示器插拔回调。回调里先等 1 秒：重配置过程中屏幕列表会短暂抖动。
func registerDisplayChangeObserver() {
    CGDisplayRegisterReconfigurationCallback({ _, _, _ in
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            NotificationCenter.default.post(name: kDisplaysChanged, object: nil)
        }
    }, nil)
}

/// 关闭显示器（真·息屏）。优先免密码执行，失败再尝试走已授权的 sudo。
@discardableResult
func displayOffNow() -> (ok: Bool, msg: String) {
    let a = runTask(kPmset, ["displaysleepnow"])
    if a.code == 0 { return (true, "") }
    let b = runTask(kSudo, ["-n", kPmset, "displaysleepnow"])
    if b.code == 0 { return (true, "") }
    let msg = (shellLine(a.out) + " | " + shellLine(b.out))
        .trimmingCharacters(in: CharacterSet(charactersIn: " |"))
    return (false, msg)
}


func commonTimer(interval: TimeInterval, repeats: Bool, action: @escaping (Timer) -> Void) -> Timer {
    let timer = Timer(timeInterval: interval, repeats: repeats, block: action)
    RunLoop.main.add(timer, forMode: .common)
    return timer
}

func shellQuote(_ value: String) -> String {
    return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func appleScriptQuote(_ value: String) -> String {
    return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r") + "\""
}

func grantInstallScript(user: String) -> String? {
    guard user.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*$"#, options: .regularExpression) == user.startIndex..<user.endIndex,
          !user.isEmpty else { return nil }
    let grant = "\(user) ALL=(root) NOPASSWD: \(kPmset) -a disablesleep 0, \(kPmset) -a disablesleep 1"
    // 此脚本直接传入授权执行器，不读取任何当前用户可写的安装脚本或规则。
    // staging 目录由管理员在 root 所有的 /private/etc 下创建。
    return """
    set -eu
    /usr/bin/install -d -m 0755 -o root -g wheel /etc/sudoers.d
    work=$(/usr/bin/mktemp -d /private/etc/.lidguard.XXXXXXXX)
    trap '/bin/rm -rf "$work"' EXIT
    /usr/bin/printf '%s\\n' \(shellQuote(grant)) > "$work/rule"
    \(kVisudo) -cf "$work/rule" >/dev/null
    /usr/sbin/chown root:wheel "$work/rule"
    /bin/chmod 0440 "$work/rule"
    previous=0
    if [ -e \(shellQuote(kGrantPath)) ] || [ -L \(shellQuote(kGrantPath)) ]; then
        /bin/cp -p \(shellQuote(kGrantPath)) "$work/previous"
        previous=1
    fi
    /bin/mv -f "$work/rule" \(shellQuote(kGrantPath))
    if ! \(kVisudo) -c >/dev/null; then
        if [ "$previous" = 1 ]; then
            /bin/mv -f "$work/previous" \(shellQuote(kGrantPath))
        else
            /bin/rm -f \(shellQuote(kGrantPath))
        fi
        exit 1
    fi
    """
}

func withPowerLock(_ action: () -> Bool) -> Bool {
    do {
        try FileManager.default.createDirectory(atPath: (kPowerLockFile as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
    } catch { logEvent("无法创建电源操作锁目录"); return false }
    let fd = open(kPowerLockFile, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard fd >= 0 else { logEvent("无法打开电源操作锁"); return false }
    defer { close(fd) }
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        if ProcessInfo.processInfo.systemUptime >= deadline { logEvent("电源操作忙，将稍后重试"); return false }
        usleep(10_000)
    }
    defer { _ = flock(fd, LOCK_UN) }
    return action()
}

func restoreSleepOnce(expectedOwner: String? = nil) -> Bool {
    return withPowerLock {
        if let owner = expectedOwner,
           (try? String(contentsOfFile: kWatchOwnerFile, encoding: .utf8)) != owner { return false }
        if currentSleepDisabled() == false { return true }
        let result = runTask(kSudo, ["-n", kPmset, "-a", "disablesleep", "0"])
        if currentSleepDisabled() == false { return true }
        logEvent("恢复休眠尚未确认（退出码 \(result.code)）：\(shellLine(result.out))")
        return false
    }
}

// MARK: - 检查更新（GitHub Releases）

let kUpdateRepo = "zyding123/shouye"
let kRepoHomePage = "https://github.com/\(kUpdateRepo)"
let kUpdateAPI = "https://api.github.com/repos/\(kUpdateRepo)/releases/latest"
let kUpdateAtom = "https://github.com/\(kUpdateRepo)/releases.atom"
let kUpdatePage = "https://github.com/\(kUpdateRepo)/releases/latest"
let kPrefUpdateLastCheck = "updateLastCheck"
let kPrefUpdateSkipped = "updateSkippedVersion"

func appVersion() -> String {
    return Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
}

/// 按点分段做数值比较（1.10.0 > 1.9.9），返回 a 是否比 b 新。
func isVersion(_ a: String, newerThan b: String) -> Bool {
    let x = a.split(separator: ".").map { Int($0) ?? 0 }
    let y = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(x.count, y.count) {
        let l = i < x.count ? x[i] : 0
        let r = i < y.count ? y[i] : 0
        if l != r { return l > r }
    }
    return false
}

struct UpdateInfo {
    let version: String
    let pageURL: URL
    let zipURL: URL?
    let checksumsURL: URL?
}

func updateAssetURL(_ version: String, _ fileName: String) -> URL? {
    return URL(string: "https://github.com/\(kUpdateRepo)/releases/download/v\(version)/\(fileName)")
}

/// 解析 GitHub Releases API 的 /releases/latest 响应（只取 tag、页面地址与两个附件）。
func parseLatestRelease(_ data: Data) -> UpdateInfo? {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let tag = obj["tag_name"] as? String else { return nil }
    let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    guard !version.isEmpty else { return nil }
    guard let pageURL = (obj["html_url"] as? String).flatMap({ URL(string: $0) })
            ?? URL(string: "https://github.com/\(kUpdateRepo)/releases/tag/v\(version)") else { return nil }
    var zip: URL? = nil
    var sums: URL? = nil
    if let assets = obj["assets"] as? [[String: Any]] {
        for a in assets {
            guard let name = a["name"] as? String,
                  let url = (a["browser_download_url"] as? String).flatMap({ URL(string: $0) }) else { continue }
            if name.hasSuffix(".zip") && name.contains("macOS") { zip = url }
            if name == "SHA256SUMS.txt" { sums = url }
        }
    }
    return UpdateInfo(version: version, pageURL: pageURL, zipURL: zip, checksumsURL: sums)
}

/// 回退：解析 releases.atom，取第一条 entry 的 releases/tag/<tag>。
func parseAtomLatestVersion(_ data: Data) -> String? {
    guard let s = String(data: data, encoding: .utf8),
          let start = s.range(of: "<entry>") else { return nil }
    let rest = s[start.upperBound...]
    guard let r = rest.range(of: #"releases/tag/([^"]+)"#, options: .regularExpression) else { return nil }
    let tag = String(rest[r]).replacingOccurrences(of: "releases/tag/", with: "")
    return tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
}

/// 从 SHA256SUMS.txt 里找指定文件名的哈希（小写十六进制）。
func parseSHA256Sums(_ text: String, file: String) -> String? {
    for line in text.split(whereSeparator: \.isNewline) {
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard parts.count >= 2 else { continue }
        let name = parts.last!.trimmingCharacters(in: CharacterSet(charactersIn: "*"))
        if name == file { return parts[0].lowercased() }
    }
    return nil
}

func makeUpdateSession() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 10
    cfg.timeoutIntervalForResource = 180
    cfg.httpAdditionalHeaders = ["User-Agent": "Shouye/\(appVersion())"]
    return URLSession(configuration: cfg)
}

/// 查询最新版本：先走 GitHub API；失败或被限流时回退 Atom feed。
func fetchLatestUpdate(_ session: URLSession, completion: @escaping (UpdateInfo?) -> Void) {
    func atomFallback() {
        guard let atomURL = URL(string: kUpdateAtom) else { completion(nil); return }
        session.dataTask(with: atomURL) { d, _, _ in
            guard let d = d, let v = parseAtomLatestVersion(d) else { completion(nil); return }
            let page = URL(string: "https://github.com/\(kUpdateRepo)/releases/tag/v\(v)") ?? URL(string: kUpdatePage)!
            completion(UpdateInfo(version: v, pageURL: page,
                                  zipURL: updateAssetURL(v, "Shouye-\(v)-macOS-universal.zip"),
                                  checksumsURL: updateAssetURL(v, "SHA256SUMS.txt")))
        }.resume()
    }
    guard let api = URL(string: kUpdateAPI) else { completion(nil); return }
    var req = URLRequest(url: api)
    req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    session.dataTask(with: req) { data, _, _ in
        if let d = data, let info = parseLatestRelease(d) { completion(info) } else { atomFallback() }
    }.resume()
}

func makeUpdateApplyScript(pid: Int32, appPath: String, newAppPath: String) -> String {
    return """
i=0
while kill -0 \(pid) 2>/dev/null; do
  i=$((i+1)); [ "$i" -gt 200 ] && exit 2
  sleep 0.1
done
rm -rf \(shellQuote(appPath)).old 2>/dev/null
mv \(shellQuote(appPath)) \(shellQuote(appPath)).old || exit 3
if cp -R \(shellQuote(newAppPath)) \(shellQuote(appPath)); then
  rm -rf \(shellQuote(appPath)).old
  open \(shellQuote(appPath))
else
  rm -rf \(shellQuote(appPath))
  mv \(shellQuote(appPath)).old \(shellQuote(appPath))
  exit 4
fi
"""
}

/// 校验下载的更新包并解压：SHA256 对照 → ditto 解压 → 核对 App 版本与包标识。
/// 成功返回新 App 的 URL，失败返回错误文案。
func verifyAndExtractUpdate(_ info: UpdateInfo, zip: URL, work: URL) -> (app: URL?, error: String?) {
    // 1. 校验 SHA256（能从 release 取到 SHA256SUMS.txt 时才校验）
    if let sumsURL = info.checksumsURL {
        let session = makeUpdateSession()
        var sumsText: String?
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: sumsURL) { d, _, _ in
            if let d = d { sumsText = String(data: d, encoding: .utf8) }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 15)
        if let text = sumsText, let expected = parseSHA256Sums(text, file: zip.lastPathComponent) {
            let (code, out) = runTask("/usr/bin/shasum", ["-a", "256", zip.path], timeout: 30)
            let actual = out.split(whereSeparator: \.isWhitespace).first.map { String($0).lowercased() } ?? ""
            if code != 0 || actual != expected {
                return (nil, "下载的更新包与 SHA256SUMS.txt 不一致，已放弃安装。")
            }
            logEvent("更新包 SHA256 校验通过")
        } else {
            logEvent("未能在 SHA256SUMS.txt 中核对 \(zip.lastPathComponent)，跳过校验")
        }
    }
    // 2. 解压
    let extract = work.appendingPathComponent("extract")
    do { try FileManager.default.createDirectory(at: extract, withIntermediateDirectories: true) } catch {
        return (nil, "无法创建解压目录：\(error.localizedDescription)")
    }
    let (uCode, uOut) = runTask("/usr/bin/ditto", ["-x", "-k", zip.path, extract.path], timeout: 120)
    guard uCode == 0 else { return (nil, "解压更新包失败：\(shellLine(uOut))") }
    guard let appName = (try? FileManager.default.contentsOfDirectory(atPath: extract.path))?.first(where: { $0.hasSuffix(".app") }) else {
        return (nil, "更新包里没有找到 App。")
    }
    let newApp = extract.appendingPathComponent(appName)
    guard let plist = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist")),
          let newVersion = plist["CFBundleShortVersionString"] as? String,
          newVersion == info.version,
          (plist["CFBundleIdentifier"] as? String) == "com.aries.lidguard" else {
        return (nil, "更新包里的 App 版本或标识与预期不符，已放弃。")
    }
    return (newApp, nil)
}

// MARK: - 长按快捷键切换（⌃⇧L 按住 0.5 秒）
//  用 Carbon 的全局热键 API：不需要辅助功能 / 输入监控权限，也不会因签名变化失效。
//  键位避开 ⌘ 与 ⌥（被语音输入等占用），只用 ⌃ + ⇧。

let kHotKeySignature: OSType = 0x4C47484B   // 'LGHK'
let kHotKeyToggleID: UInt32 = 1
let kHotKeyHoldSeconds: TimeInterval = 0.5
let kHotKeyHint = "长按 ⌃⇧L 切换守夜（\(kHotKeyHoldSeconds) 秒）"

var hotKeyToggleHandler: (() -> Void)?
var hotKeyPressUptime: TimeInterval?
var hotKeyFiredThisPress = false
var hotKeyRef: EventHotKeyRef?

/// 纯函数：从按下到 now 是否已满长按阈值（便于测试）。
func hotKeyHoldReached(pressedAt: TimeInterval?, now: TimeInterval) -> Bool {
    guard let p = pressedAt else { return false }
    return now - p >= kHotKeyHoldSeconds
}

/// Carbon 热键回调：按住达到阈值触发一次；松开前不会重复触发。
func hotKeyEventHandler(_ callRef: EventHandlerCallRef?, _ event: EventRef?, _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event = event else { return noErr }
    let kind = GetEventKind(event)
    if kind == UInt32(kEventHotKeyPressed) {
        hotKeyPressUptime = ProcessInfo.processInfo.systemUptime
        hotKeyFiredThisPress = false
        DispatchQueue.main.asyncAfter(deadline: .now() + kHotKeyHoldSeconds + 0.02) {
            guard !hotKeyFiredThisPress,
                  hotKeyHoldReached(pressedAt: hotKeyPressUptime, now: ProcessInfo.processInfo.systemUptime) else { return }
            hotKeyFiredThisPress = true
            hotKeyToggleHandler?()
        }
    } else if kind == UInt32(kEventHotKeyReleased) {
        hotKeyPressUptime = nil
        hotKeyFiredThisPress = false
    }
    return noErr
}

/// 注册 ⌃⇧L 全局热键。返回是否注册成功（同键位已被其他程序占用时会失败）。
@discardableResult
func installToggleHotKey() -> Bool {
    var specs = [
        EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
        EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
    ]
    InstallEventHandler(GetEventDispatcherTarget(), hotKeyEventHandler, specs.count, &specs, nil, nil)
    let id = EventHotKeyID(signature: kHotKeySignature, id: kHotKeyToggleID)
    let modifiers = UInt32(controlKey) | UInt32(shiftKey)
    let status = RegisterEventHotKey(UInt32(kVK_ANSI_L), modifiers, id, GetEventDispatcherTarget(), 0, &hotKeyRef)
    return status == noErr
}

/// 带字节级进度的下载器（URLSessionDownloadDelegate）。
/// 仍然在 didFinishDownloadingTo 里同步搬走临时文件——回调返回后系统会删除它。
final class UpdateDownloader: NSObject, URLSessionDownloadDelegate {
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var destination: URL?
    private var savedFile: URL?
    var onProgress: ((Double, Int64, Int64) -> Void)?
    var onFinish: ((URL?, Error?) -> Void)?

    func start(from url: URL, to destination: URL) {
        self.destination = destination
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 300
        cfg.httpAdditionalHeaders = ["User-Agent": "Shouye/\(appVersion())"]
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session = s
        let t = s.downloadTask(with: url)
        task = t
        t.resume()
    }

    func cancel() { task?.cancel() }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let fraction: Double = totalBytesExpectedToWrite > 0
            ? min(1, max(0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            : 0
        let cb = onProgress
        DispatchQueue.main.async { cb?(fraction, totalBytesWritten, totalBytesExpectedToWrite) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let dest = destination else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: dest)
        if (try? fm.moveItem(at: location, to: dest)) != nil { savedFile = dest }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let file = savedFile
        let cb = onFinish
        DispatchQueue.main.async { cb?(file, error) }
        session.finishTasksAndInvalidate()
    }
}

/// 字节数格式化（进度文字用）。
func formatBytes(_ n: Int64) -> String {
    if n >= 1_048_576 { return String(format: "%.1f MB", Double(n) / 1_048_576.0) }
    if n >= 1024 { return String(format: "%.0f KB", Double(n) / 1024.0) }
    return "\(n) B"
}

// MARK: - 主控制器

final class LidGuard: NSObject, NSApplicationDelegate {

    var statusItem: NSStatusItem!
    var menu: NSMenu!

    var statusLine: NSMenuItem!
    var toggleItem: NSMenuItem!
    var autoEnableItem: NSMenuItem!
    var loginItem: NSMenuItem!
    var batteryItem: NSMenuItem!
    var lockOnLidItem: NSMenuItem!
    var offDelayItem: NSMenuItem!
    var externalDisplayItem: NSMenuItem!
    var fixAuthItem: NSMenuItem!
    var updateItem: NSMenuItem!
    var hotKeyHintItem: NSMenuItem!

    var isOn = false            // 最近一次回读确认的实际状态
    var desiredOn = false      // 用户当前意图，与实际状态分开
    var pausedByExternal = false   // 是否因外接显示器自动暂停（区别于用户手动暂停）
    var recoveryPending = false
    var statusError: String?
    var launchRetry: DispatchWorkItem?
    var retryGeneration = 0
    var watchdogOwner: String?
    var lockVerification: Timer?
    var lidClosedAt: Date?
    var authorized = false      // 是否已安装权限授权
    var watchdog: Process?
    var batteryTimer: Timer?
    var lidTimer: Timer?
    var lastLidClosed: Bool?
    var pendingDisplayOff: Timer?
    var healthTimer: Timer?

    // 检查更新
    var checkingUpdate = false
    var pendingUpdate: UpdateInfo?
    var updateSession: URLSession?
    var updateDownloader: UpdateDownloader?

    // 下载进度面板
    var progressPanel: NSPanel?
    var progressBar: NSProgressIndicator?
    var progressLabel: NSTextField?
    var progressTitleLabel: NSTextField?

    // 快捷键切换时的角落提示
    var toastPanel: NSPanel?
    var toastGeneration = 0

    // ---------- 生命周期 ----------

    func applicationDidFinishLaunching(_ note: Notification) {
        buildStatusItem()
        buildMenu()
        refreshAuthorized()
        syncStateFromSystem()
        logEvent("—— 启动 v\(appVersion())，授权=\(authorized)，SleepDisabled=\(currentSleepDisabled().map(String.init) ?? "?")")
        startBatteryTimer()
        startLidTimer()
        startHealthTimer()

        // 显示器插拔监听：外接屏接入/断开时，按设置决定是否自动暂停/恢复
        registerDisplayChangeObserver()
        NotificationCenter.default.addObserver(forName: kDisplaysChanged, object: nil, queue: .main) { [weak self] _ in
            self?.handleDisplaysChanged()
        }

        if defaults.bool(forKey: kPrefAutoEnable, defaultValue: true) {
            // 设置了「接外接显示器时暂停」，且启动时已接外接屏 → 保持暂停，不接管
            if defaults.bool(forKey: kPrefPauseOnExternal, defaultValue: true), hasExternalDisplay() {
                pausedByExternal = true
                desiredOn = false
                logEvent("启动时检测到外接显示器 → 按设置保持暂停")
            } else {
                desiredOn = true
                if authorized { enableAtLaunch(attemptsLeft: 5) }
                else if askToInstallGrant() { _ = enableMode() }
                else { desiredOn = false }
            }
        } else if isOn {
            // 接管已开启的系统状态，也必须先具备有效的恢复保护。
            desiredOn = true
            if !startWatchdog() { _ = disableMode(reason: "看门狗启动失败") }
        }
        if isOn && !desiredOn { _ = disableMode(reason: "未建立恢复保护") }
        checkBattery()
        refreshUI()

        // 全局快捷键：长按 ⌃⇧L 切换守夜（与菜单里的「暂停 / 开启」等价），并在右上角提示结果
        hotKeyToggleHandler = { [weak self] in
            guard let self = self else { return }
            logEvent("快捷键：长按 ⌃⇧L → 切换守夜")
            self.onToggle()
            if self.isOn {
                self.showHotKeyToast("守夜已开启 — 合盖不会休眠")
            } else if self.statusError != nil {
                self.showHotKeyToast("切换失败 — 请查看菜单")
            } else {
                self.showHotKeyToast("守夜已关闭 — 合盖会休眠")
            }
        }
        if installToggleHotKey() {
            logEvent("全局快捷键已注册：\(kHotKeyHint)")
        } else {
            logEvent("全局快捷键 ⌃⇧L 注册失败（可能已被其他程序占用）")
        }

        // 启动 10 秒后检查一次更新（每天最多一次；菜单里的「检查更新…」可随时手动查）
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.autoCheckForUpdate()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        return prepareForTermination() ? .terminateNow : .terminateCancel
    }

    func prepareForTermination() -> Bool {
        if restoreToDefault(reason: "退出") { return true }
        alert("暂时无法安全退出", "尚未确认合盖休眠已恢复，程序会继续重试。\n\n请用「安装或修复权限授权…」修复权限后再退出。")
        return false
    }

    func applicationWillTerminate(_ note: Notification) {
        // 系统强制结束或注销时可能无法取消退出；恢复责任交给仍存活的看门狗。
        if recoveryPending { logEvent("终止时恢复尚未完成，保留看门狗继续重试") }
    }

    // ---------- 菜单栏 ----------

    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
    }

    func makeStatusImage(on: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18))
        img.lockFocus()
        NSColor.black.set()

        // 合上的笔记本：机身
        let body = NSBezierPath(roundedRect: NSRect(x: 2.5, y: 6.0, width: 11.0, height: 7.5),
                                xRadius: 1.6, yRadius: 1.6)
        body.lineWidth = 1.4
        body.stroke()

        // 底座边
        let lip = NSBezierPath()
        lip.move(to: NSPoint(x: 1.0, y: 4.2))
        lip.line(to: NSPoint(x: 15.0, y: 4.2))
        lip.lineWidth = 1.4
        lip.lineCapStyle = .round
        lip.stroke()

        // 状态徽标：实心 = 守夜中，空心 = 会休眠
        let badgeRect = NSRect(x: 13.4, y: 9.6, width: 4.6, height: 4.6)
        let badge = NSBezierPath(ovalIn: badgeRect)
        if on {
            badge.fill()
        } else {
            badge.lineWidth = 1.3
            badge.stroke()
        }

        img.unlockFocus()
        img.isTemplate = true
        return img
    }

    func buildMenu() {
        menu = NSMenu()

        statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(NSMenuItem.separator())

        toggleItem = NSMenuItem(title: "", action: #selector(onToggle), keyEquivalent: "t")
        toggleItem.target = self
        menu.addItem(toggleItem)

        hotKeyHintItem = NSMenuItem(title: kHotKeyHint, action: nil, keyEquivalent: "")
        hotKeyHintItem.isEnabled = false
        menu.addItem(hotKeyHintItem)

        menu.addItem(NSMenuItem.separator())

        autoEnableItem = NSMenuItem(title: "打开本工具时自动开启", action: #selector(onToggleAutoEnable), keyEquivalent: "")
        autoEnableItem.target = self
        menu.addItem(autoEnableItem)

        loginItem = NSMenuItem(title: "登录时自动启动", action: #selector(onToggleLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)

        batteryItem = NSMenuItem(title: "电量低时自动恢复", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for v in [0, 10, 20, 30] {
            let t = v == 0 ? "关闭（不自动恢复）" : "低于 \(v)% 时自动恢复"
            let it = NSMenuItem(title: t, action: #selector(onSetFloor(_:)), keyEquivalent: "")
            it.target = self
            it.tag = v
            sub.addItem(it)
        }
        batteryItem.submenu = sub
        menu.addItem(batteryItem)

        menu.addItem(NSMenuItem.separator())

        lockOnLidItem = NSMenuItem(title: "合盖时自动锁屏", action: #selector(onToggleLockOnLid), keyEquivalent: "")
        lockOnLidItem.target = self
        menu.addItem(lockOnLidItem)

        offDelayItem = NSMenuItem(title: "锁屏后息屏", action: nil, keyEquivalent: "")
        let offSub = NSMenu()
        for (title, secs) in [("立即息屏", 0), ("15 秒后", 15), ("30 秒后", 30),
                              ("1 分钟后", 60), ("3 分钟后", 180), ("不自动息屏", -1)] {
            let it = NSMenuItem(title: title, action: #selector(onSetOffDelay(_:)), keyEquivalent: "")
            it.target = self
            it.tag = secs
            offSub.addItem(it)
        }
        offDelayItem.submenu = offSub
        menu.addItem(offDelayItem)

        externalDisplayItem = NSMenuItem(title: "接外接显示器时暂停",
                                         action: #selector(onTogglePauseOnExternal), keyEquivalent: "")
        externalDisplayItem.target = self
        menu.addItem(externalDisplayItem)

        let testItem = NSMenuItem(title: "立即测试：锁屏 + 息屏", action: #selector(onTestLockNow), keyEquivalent: "")
        testItem.target = self
        menu.addItem(testItem)

        menu.addItem(NSMenuItem.separator())

        let about = NSMenuItem(title: "它是怎么做到安全的…", action: #selector(onAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        fixAuthItem = NSMenuItem(title: "重新安装权限授权…", action: #selector(onFixAuth), keyEquivalent: "")
        fixAuthItem.target = self
        menu.addItem(fixAuthItem)

        let logItem = NSMenuItem(title: "查看运行记录…", action: #selector(onShowLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        updateItem = NSMenuItem(title: "检查更新…", action: #selector(onCheckUpdate), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        let homeItem = NSMenuItem(title: "GitHub 项目主页…", action: #selector(onOpenHomePage), keyEquivalent: "")
        homeItem.target = self
        menu.addItem(homeItem)

        menu.addItem(NSMenuItem.separator())

        let quit = NSMenuItem(title: "退出（并恢复合盖休眠）", action: #selector(onQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    // ---------- 状态 ----------

    func syncStateFromSystem() {
        if let actual = currentSleepDisabled() {
            isOn = actual
            if !desiredOn && !recoveryPending { statusError = nil }
        }
        else { statusError = "无法读取系统休眠状态" }
    }

    func refreshAuthorized() {
        authorized = ["0", "1"].allSatisfy {
            runTask(kSudo, ["-n", "-l", kPmset, "-a", "disablesleep", $0]).code == 0
        }
    }

    func refreshUI() {
        if let b = statusItem.button {
            b.image = makeStatusImage(on: isOn)
            b.title = isOn ? " 守夜" : " 休眠"
            // 不设置 b.toolTip：macOS 27.2 起存在系统 bug —— 菜单栏 tooltip 窗口会卡在屏幕上，
            // 且每次重新设置 toolTip 会把这个卡住的窗口拖到鼠标当前位置（Apple 开发者论坛 856187）。
            // 状态已由标题文字「守夜 / 休眠」和菜单里的状态行表达，不依赖 tooltip。
        }

        if isOn {
            statusLine.title = "状态：守夜中 — 合盖不会休眠"
            toggleItem.title = "暂停（恢复合盖休眠）"
        } else if pausedByExternal {
            statusLine.title = "状态：已暂停 — 检测到外接显示器"
            toggleItem.title = "开启合盖不休眠"
        } else {
            statusLine.title = "状态：系统默认 — 合盖会休眠"
            toggleItem.title = "开启合盖不休眠"
        }

        externalDisplayItem.state = defaults.bool(forKey: kPrefPauseOnExternal, defaultValue: true) ? .on : .off

        autoEnableItem.state = defaults.bool(forKey: kPrefAutoEnable, defaultValue: true) ? .on : .off
        loginItem.state = defaults.bool(forKey: kPrefLogin, defaultValue: false) ? .on : .off

        let floor = defaults.integer(forKey: kPrefFloor)
        let shown = (floor == 0 && !defaults.bool(forKey: "floorSet")) ? 20 : floor
        batteryItem.title = shown == 0 ? "电量低时自动恢复：关闭" : "电量低时自动恢复：低于 \(shown)%"
        if let sub = batteryItem.submenu {
            for it in sub.items { it.state = (it.tag == shown) ? .on : .off }
        }

        lockOnLidItem.state = defaults.bool(forKey: kPrefLockOnLid, defaultValue: true) ? .on : .off
        let offDelay = effectiveOffDelay()
        let offTitle: String
        switch offDelay {
        case -1:  offTitle = "不自动息屏"
        case 0:   offTitle = "立即息屏"
        case 60:  offTitle = "1 分钟后"
        case 180: offTitle = "3 分钟后"
        default:  offTitle = "\(offDelay) 秒后"
        }
        offDelayItem.title = "合盖后息屏：\(offTitle)"
        if let sub = offDelayItem.submenu {
            for it in sub.items { it.state = (it.tag == offDelay) ? .on : .off }
        }

        fixAuthItem.isHidden = false
        fixAuthItem.title = authorized ? "重新安装权限授权…" : "安装或修复权限授权…"
        if let error = statusError {
            statusLine.title = "状态：\(error)"
            statusItem.button?.title = " 待处理"
        }
        if recoveryPending || desiredOn { toggleItem.title = "暂停 / 重试恢复合盖休眠" }
    }

    // MARK: - 开启 / 恢复

    func applySleepDisabled(_ on: Bool) -> Bool {
        if !on { return restoreSleepOnce() }
        return withPowerLock {
            let result = runTask(kSudo, ["-n", kPmset, "-a", "disablesleep", "1"])
            if result.code == 0 && currentSleepDisabled() == true { return true }
            logEvent("未确认合盖不休眠已开启（退出码 \(result.code)）：\(shellLine(result.out))")
            return false
        }
    }

    @discardableResult
    func enableMode(silent: Bool = false) -> Bool {
        desiredOn = true
        if recoveryPending {
            if !silent { alert("请先完成恢复", "上一次恢复休眠尚未成功，请先修复权限并重试恢复。") }
            return false
        }
        refreshAuthorized()
        if !authorized && (silent || !askToInstallGrant()) {
            statusError = "权限不可用，请安装或修复授权"
            if !silent { desiredOn = false }
            refreshUI()
            return false
        }
        if batteryIsLow() {
            _ = disableMode(reason: "电量")
            return false
        }
        guard startWatchdog() else {
            desiredOn = false
            statusError = "看门狗未就绪，未开启守夜"
            // 原系统状态可能已经开启；必要时仍要尝试恢复。
            if currentSleepDisabled() != false { _ = disableMode(reason: "看门狗启动失败") }
            if !silent { alert("开启失败", statusError ?? "无法建立恢复保护") }
            refreshUI()
            return false
        }
        guard applySleepDisabled(true) else {
            // 命令失败也可能已部分生效：先明确恢复，不能假定它没有修改系统。
            recoveryPending = true
            if restoreSleepOnce() { recoveryPending = false; isOn = false }
            else { syncStateFromSystem() }
            statusError = recoveryPending ? "开启失败，恢复休眠仍待重试" : "开启未成功，等待重试或修复权限"
            refreshUI()
            if !silent { alert("开启未成功", statusError!) }
            return false
        }
        isOn = true
        statusError = nil
        logEvent("已回读确认合盖不休眠开启")
        if isLidClosed() == true {
            lastLidClosed = true
            handleLidClosed()
        }
        refreshUI()
        return isOn && desiredOn
    }

    /// 启动时的开启流程：失败会自己重试，不会像以前那样失败一次就永远不管
    func enableAtLaunch(attemptsLeft: Int) {
        guard desiredOn, defaults.bool(forKey: kPrefAutoEnable, defaultValue: true) else { return }
        let generation = retryGeneration
        logEvent("尝试开启（剩余重试 \(attemptsLeft) 次）")
        if enableMode(silent: true) || !desiredOn { return }
        if attemptsLeft > 0 {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.retryGeneration == generation, self.desiredOn else { return }
                self.enableAtLaunch(attemptsLeft: attemptsLeft - 1)
            }
            launchRetry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        } else { logEvent("启动重试耗尽，后续由巡检按用户意图继续重试") }
    }

    func cancelLaunchRetry() {
        retryGeneration += 1
        launchRetry?.cancel()
        launchRetry = nil
    }

    /// 健康巡检：发现系统状态和预期不一致就自动修回来
    func healthCheck() {
        if recoveryPending {
            if restoreSleepOnce() {
                recoveryPending = false
                isOn = false
                statusError = nil
                if !desiredOn { stopWatchdog() }
                logEvent("重试已确认合盖休眠恢复")
            }
            refreshUI()
            return
        }
        guard desiredOn else {
            syncStateFromSystem()
            refreshUI()
            return
        }
        if batteryIsLow() { _ = disableMode(reason: "电量"); return }
        guard let actual = currentSleepDisabled() else {
            statusError = "系统休眠状态未知，等待重新确认"
            refreshUI()
            return
        }
        isOn = actual
        if !actual || watchdog == nil || !(watchdog?.isRunning ?? false) {
            _ = enableMode(silent: true)
        } else { statusError = nil; refreshUI() }
    }

    func startHealthTimer() {
        healthTimer?.invalidate()
        healthTimer = commonTimer(interval: 15, repeats: true) { [weak self] _ in self?.healthCheck() }
    }

    @discardableResult
    func disableMode(reason: String) -> Bool {
        desiredOn = false
        cancelLaunchRetry()
        cancelPendingDisplayOff()
        lockVerification?.invalidate()
        lockVerification = nil
        let restored = restoreSleepOnce()
        recoveryPending = !restored
        if restored {
            isOn = false
            statusError = nil
            stopWatchdog()
            logEvent("已确认恢复合盖休眠（原因：\(reason)）")
        } else {
            syncStateFromSystem()
            statusError = "恢复休眠失败，将继续重试；请检查权限"
            logEvent(statusError! + "（原因：\(reason)）")
            // 只有仍在保护的看门狗才有资格保留；不基于残留 PID 文件结束任何进程。
            if watchdog == nil || !(watchdog?.isRunning ?? false) { _ = startWatchdog() }
        }
        refreshUI()
        if reason == "电量" {
            alert(restored ? "已自动恢复合盖休眠" : "低电量，恢复休眠尚未成功",
                  restored ? "电量已达到保护阈值且未接电源，已确认关闭守夜。" : "请接上电源，并用菜单修复权限；程序会继续重试恢复休眠。")
        }
        return restored
    }

    @discardableResult
    func restoreToDefault(reason: String) -> Bool {
        return disableMode(reason: reason)
    }

    // MARK: - 看门狗（强杀兜底）

    @discardableResult
    func startWatchdog() -> Bool {
        if watchdog?.isRunning == true { return true }
        watchdog = nil
        let owner = UUID().uuidString
        let p = Process()
        let ready = Pipe()
        p.executableURL = URL(fileURLWithPath: watchdogExecutablePath())
        p.arguments = ["--watchdog", "\(getpid())", selfExecutablePath(), owner]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = ready
        p.standardError = FileHandle.nullDevice
        do { try p.run() }
        catch { logEvent("看门狗启动失败：\(error.localizedDescription)"); return false }
        ready.fileHandleForWriting.closeFile()
        var poller = pollfd(fd: ready.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let signaled = poll(&poller, 1, 2000) > 0
        var bytes = [UInt8](repeating: 0, count: 16)
        let count = signaled ? read(poller.fd, &bytes, bytes.count) : 0
        ready.fileHandleForReading.closeFile()
        guard count > 0, String(bytes: bytes.prefix(count), encoding: .utf8) == "ready\n", p.isRunning else {
            if p.isRunning { p.terminate() }
            logEvent("看门狗未通过就绪确认")
            return false
        }
        let recorded = withPowerLock {
            do {
                try owner.write(toFile: kWatchOwnerFile, atomically: true, encoding: .utf8)
                return true
            } catch { logEvent("看门狗恢复责任记录失败：\(error.localizedDescription)"); return false }
        }
        if !recorded {
            p.terminate()
            return false
        }
        watchdogOwner = owner
        watchdog = p
        return true
    }

    // 按进程号精确清除，并校验确实是我们自己的进程，不做任何模糊匹配
    func stopWatchdog() {
        // 调用方只能在已经回读确认恢复之后调用。只终止自己持有的子进程。
        if let w = watchdog, w.isRunning { w.terminate() }
        watchdog = nil
        if let owner = watchdogOwner,
           (try? String(contentsOfFile: kWatchOwnerFile, encoding: .utf8)) == owner {
            try? FileManager.default.removeItem(atPath: kWatchOwnerFile)
        }
        watchdogOwner = nil
    }

    // MARK: - 电量监控

    func startBatteryTimer() {
        batteryTimer?.invalidate()
        batteryTimer = commonTimer(interval: 30, repeats: true) { [weak self] _ in self?.checkBattery() }
    }

    func checkBattery() {
        if (isOn || desiredOn) && batteryIsLow() { _ = disableMode(reason: "电量") }
    }

    func batteryIsLow() -> Bool {
        let floor = effectiveFloor()
        guard floor > 0 else { return false }
        let result = runTask(kPmset, ["-g", "batt"])
        guard result.code == 0, result.out.contains("Battery Power"),
              let r = result.out.range(of: #"([0-9]{1,3})%"#, options: .regularExpression),
              let percent = Int(result.out[r].dropLast()) else { return false }
        return percent <= floor
    }

    func effectiveFloor() -> Int {
        if defaults.bool(forKey: "floorSet") { return defaults.integer(forKey: kPrefFloor) }
        return 20
    }

    // MARK: - 合盖检测 → 锁屏 → 延迟息屏

    func startLidTimer() {
        lidTimer?.invalidate()
        lidTimer = commonTimer(interval: 2, repeats: true) { [weak self] _ in self?.checkLid() }
    }

    func checkLid() {
        guard let closed = isLidClosed() else { return }
        let prev = lastLidClosed
        lastLidClosed = closed
        if prev == closed { return }
        if closed {
            // 首次读到时盖子就是合着的（例如工具是在合盖状态下被重启的）→ 也照常处理
            handleLidClosed()
        } else if prev != nil {
            handleLidOpened()
        }
    }

    // MARK: - 外接显示器策略

    /// 显示器插拔后的处理：只在用户开启「接外接显示器时暂停」时生效。
    func handleDisplaysChanged() {
        guard defaults.bool(forKey: kPrefPauseOnExternal, defaultValue: true) else { return }
        if hasExternalDisplay() {
            guard !pausedByExternal else { return }
            pausedByExternal = true
            logEvent("检测到外接显示器 → 按设置暂停守夜")
            if desiredOn || isOn { _ = disableMode(reason: "外接显示器") }
            refreshUI()
        } else {
            guard pausedByExternal else { return }
            pausedByExternal = false
            logEvent("外接显示器已断开 → 按设置恢复守夜")
            if defaults.bool(forKey: kPrefAutoEnable, defaultValue: true) {
                desiredOn = true
                enableAtLaunch(attemptsLeft: 3)
            }
            refreshUI()
        }
    }

    func handleLidClosed() {
        guard isOn, desiredOn, !recoveryPending else { return }
        // 合盖 + 外接显示器 = 正常的桌面使用形态（clamshell）。
        // 这时候锁屏/息屏都会打断正在用电脑的人，一律跳过。
        if hasExternalDisplay() {
            logEvent("合盖，但检测到外接显示器 → 跳过锁屏与息屏")
            return
        }
        lidClosedAt = Date()
        lockVerification?.invalidate()
        lockVerification = nil
        cancelPendingDisplayOff()
        if defaults.bool(forKey: kPrefLockOnLid, defaultValue: true) {
            if isScreenLocked() == true { scheduleDisplayOff(); return }
            guard lockScreenNow() else { handleLockFailure(); return }
            logEvent("合盖 → 已请求锁屏，等待会话状态确认")
            var remaining = 40   // 0.25s × 40 = 10 秒；外接屏/慢机型上锁屏会明显更慢
            lockVerification = commonTimer(interval: 0.25, repeats: true) { [weak self] timer in
                guard let self = self else { timer.invalidate(); return }
                guard self.isOn, self.desiredOn, isLidClosed() == true else {
                    timer.invalidate(); self.lockVerification = nil; return
                }
                if isScreenLocked() == true {
                    timer.invalidate(); self.lockVerification = nil
                    logEvent("合盖 → 已确认会话锁定")
                    self.scheduleDisplayOff()
                } else {
                    remaining -= 1
                    if remaining == 0 {
                        timer.invalidate(); self.lockVerification = nil
                        self.handleLockFailure()
                    }
                }
            }
        } else { scheduleDisplayOff() }
    }

    func handleLockFailure() {
        // 不再关闭守夜。
        // 原因：「锁屏未确认」最常见的两种解释是①用户自己解锁了 ②系统锁屏较慢，
        // 这两种情况下把正在使用的机器推入休眠，代价远大于收益（曾经把用户坑过）。
        // 现在只记录状态、跳过息屏，守夜保持开启。
        logEvent("锁屏未确认（可能已手动解锁或系统响应慢）→ 保持守夜，跳过息屏")
        statusError = "锁屏未确认（可能已手动解锁）"
        cancelPendingDisplayOff()
        refreshUI()
    }

    func scheduleDisplayOff() {
        cancelPendingDisplayOff()
        let delay = effectiveOffDelay()
        guard delay >= 0, isOn, desiredOn, isLidClosed() == true else { return }
        let elapsed = lidClosedAt.map { Date().timeIntervalSince($0) } ?? 0
        let remaining = max(0, Double(delay) - elapsed)
        if remaining == 0 { fireDisplayOff(trigger: "合盖"); return }
        pendingDisplayOff = commonTimer(interval: remaining, repeats: false) { [weak self] _ in
            self?.fireDisplayOff(trigger: "合盖后 \(delay) 秒")
        }
        logEvent("合盖 → 安排延迟息屏，剩余 \(Int(remaining.rounded(.up))) 秒")
    }

    func handleLidOpened() {
        cancelPendingDisplayOff()
        lockVerification?.invalidate()
        lockVerification = nil
        lidClosedAt = nil
    }

    func fireDisplayOff(trigger: String) {
        cancelPendingDisplayOff()
        guard isOn, desiredOn, !recoveryPending, isLidClosed() == true else { return }
        if defaults.bool(forKey: kPrefLockOnLid, defaultValue: true) && isScreenLocked() != true {
            handleLockFailure()
            return
        }
        let result = displayOffNow()
        logEvent("\(trigger) → 息屏\(result.ok ? "成功" : "失败 " + result.msg)")
    }

    func effectiveOffDelay() -> Int {
        if defaults.bool(forKey: "offDelaySet") { return defaults.integer(forKey: kPrefOffDelay) }
        return 30
    }

    func cancelPendingDisplayOff() {
        pendingDisplayOff?.invalidate()
        pendingDisplayOff = nil
    }

    // MARK: - 权限授权

    func askToInstallGrant() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "需要一次性授权（只做这一件事）"
        a.informativeText = """
        macOS 只提供了一个受系统保护的开关来实现「合盖不休眠」，这个小工具需要你授权一次，之后就能随时开关、不再反复打扰你。

        授权内容只有两条命令，别的什么都执行不了：
          sudo pmset -a disablesleep 1   ← 开启
          sudo pmset -a disablesleep 0   ← 恢复

        规则写入 /etc/sudoers.d/lidguard-disablesleep，只对当前这一个用户生效。
        想撤销随时说一声，或者删掉该文件即可。

        点「继续」后会弹出系统密码 / Touch ID 窗口。
        """
        a.addButton(withTitle: "继续")
        a.addButton(withTitle: "取消")
        a.alertStyle = .informational
        guard a.runModal() == .alertFirstButtonReturn else { return false }
        let result = installGrant()
        if !result.ok { alert("授权未完成", result.msg) }
        return result.ok
    }

    func installGrant() -> (ok: Bool, msg: String) {
        guard let script = grantInstallScript(user: NSUserName()) else {
            return (false, "当前账户短名称不受支持，无法安全生成授权规则")
        }
        let source = "do shell script \(appleScriptQuote(script)) with administrator privileges"
        let result = runTask("/usr/bin/osascript", ["-e", source], timeout: 120)
        guard result.code == 0 else {
            return (false, shellLine(result.out).isEmpty ? "授权未完成" : shellLine(result.out))
        }
        refreshAuthorized()
        return (authorized, authorized ? "" : "授权规则尚未生效，请检查 sudo 配置")
    }

    // MARK: - 菜单动作

    @objc func onToggle() {
        cancelLaunchRetry()
        // 手动操作优先：用户自己点了开关，就不再算「因外接显示器暂停」
        pausedByExternal = false
        if isOn || desiredOn || recoveryPending { _ = disableMode(reason: "手动") }
        else { _ = enableMode() }
    }

    @objc func onTogglePauseOnExternal(_ sender: NSMenuItem) {
        let v = !defaults.bool(forKey: kPrefPauseOnExternal, defaultValue: true)
        defaults.set(v, forKey: kPrefPauseOnExternal)
        logEvent("「接外接显示器时暂停」→ \(v ? "开启" : "关闭")")
        if v {
            handleDisplaysChanged()          // 立刻按当前显示器状态生效
        } else if pausedByExternal {
            // 关掉这个设置时，把之前被它暂停的状态恢复回来
            pausedByExternal = false
            if defaults.bool(forKey: kPrefAutoEnable, defaultValue: true) {
                desiredOn = true
                enableAtLaunch(attemptsLeft: 3)
            }
        }
        refreshUI()
    }

    @objc func onToggleAutoEnable(_ sender: NSMenuItem) {
        let v = !defaults.bool(forKey: kPrefAutoEnable, defaultValue: true)
        defaults.set(v, forKey: kPrefAutoEnable)
        if !v {
            cancelLaunchRetry()
            if !isOn {
                desiredOn = false
                if !recoveryPending && currentSleepDisabled() == false {
                    stopWatchdog()
                    statusError = nil
                }
            }
        }
        refreshUI()
    }

    @objc func onToggleLogin(_ sender: NSMenuItem) {
        let v = !defaults.bool(forKey: kPrefLogin, defaultValue: false)
        if setLoginItem(v) {
            defaults.set(v, forKey: kPrefLogin)
        } else {
            alert("设置失败", "没能写入登录启动项，可以稍后再试。")
        }
        refreshUI()
    }

    @objc func onSetFloor(_ sender: NSMenuItem) {
        defaults.set(true, forKey: "floorSet")
        defaults.set(sender.tag, forKey: kPrefFloor)
        checkBattery()
        refreshUI()
    }

    @objc func onToggleLockOnLid(_ sender: NSMenuItem) {
        let v = !defaults.bool(forKey: kPrefLockOnLid, defaultValue: true)
        defaults.set(v, forKey: kPrefLockOnLid)
        lockVerification?.invalidate()
        lockVerification = nil
        if isOn && isLidClosed() == true { handleLidClosed() }
        refreshUI()
    }

    @objc func onSetOffDelay(_ sender: NSMenuItem) {
        defaults.set(true, forKey: "offDelaySet")
        defaults.set(sender.tag, forKey: kPrefOffDelay)
        cancelPendingDisplayOff()
        if lockVerification == nil { scheduleDisplayOff() }
        refreshUI()
    }

    /// 手动测试：立刻锁屏 + 立刻息屏。
    /// 成功时故意不弹任何提示 —— 弹窗会把屏幕重新点亮，反而干扰观察。
    @objc func onTestLockNow() {
        cancelPendingDisplayOff()
        guard lockScreenNow() else {
            alert("锁屏请求失败", "未调用息屏，也未把息屏当作锁屏成功。请手动锁屏。")
            return
        }
        var remaining = 8
        lockVerification?.invalidate()
        lockVerification = commonTimer(interval: 0.25, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            if isScreenLocked() == true {
                timer.invalidate(); self.lockVerification = nil
                let result = displayOffNow()
                logEvent("手动测试：已确认锁屏，息屏\(result.ok ? "成功" : "失败 " + result.msg)")
                if !result.ok { self.alert("息屏失败", result.msg) }
            } else {
                remaining -= 1
                if remaining == 0 {
                    timer.invalidate(); self.lockVerification = nil
                    if self.isOn && isLidClosed() == true { self.handleLockFailure() }
                    else { self.alert("未能确认锁屏", "未执行息屏。请手动锁屏并检查运行记录。") }
                }
            }
        }
    }

    @objc func onFixAuth() {
        if askToInstallGrant() {
            if recoveryPending { _ = disableMode(reason: "权限修复") }
            alert("授权完成", "权限已验证。可以从菜单开启守夜，或重试退出。")
        }
        refreshUI()
    }

    @objc func onAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "它是怎么做到安全的"
        a.informativeText = """
        ① 没有第三方代码
        用的就是 macOS 自带的电源管理开关，没有内核扩展、没有常驻后台服务、不联网、不收集任何数据。

        ② 权限被卡死在一个动作上
        授权文件里只有「开启」和「关闭」这两条完整命令，没有通配符。就算被别的程序读到，也只能帮你切换这个睡眠开关，不能做任何别的事。

        ③ 退出先确认恢复
        正常退出会回读系统状态；失败时保留程序与恢复重试。主进程消失后，独立名称的看门狗会尝试恢复，失败则继续重试。恢复仍依赖系统命令可执行及看门狗存活。

        ④ 电量兜底
        没接电源且电量低于阈值时自动恢复，避免把电池跑干。

        ⑤ 合盖后的行为（只在「守夜」开启时生效）
        检测到合盖 → 请求并确认会话锁定 → 到设定时间后关掉屏幕；无法确认锁屏时尝试恢复合盖休眠。
        系统全程保持不休眠；打开盖子会取消还没来得及执行的关屏。

        ⚠️ 唯一要你自己注意的：合盖时键盘面散热是被挡住的，别把机器塞在包里跑重活。
        """
        a.addButton(withTitle: "知道了")
        a.runModal()
    }

    @objc func onOpenHomePage() {
        if let url = URL(string: kRepoHomePage) { NSWorkspace.shared.open(url) }
    }

    @objc func onShowLog() {
        guard FileManager.default.fileExists(atPath: kEventLog) else {
            alert("还没有运行记录", "程序还没有写下任何事件。")
            return
        }
        _ = runTask("/usr/bin/open", ["-t", kEventLog])
    }

    // MARK: - 检查更新与自动安装

    @objc func onCheckUpdate() {
        guard !checkingUpdate else { return }
        logEvent("手动检查更新")
        checkForUpdate(manual: true)
    }

    /// 启动 10 秒后调用；一天最多自动查一次。
    func autoCheckForUpdate() {
        let last = defaults.double(forKey: kPrefUpdateLastCheck)
        let now = Date().timeIntervalSince1970
        if last > 0, now - last < 24 * 3600 { return }
        checkForUpdate(manual: false)
    }

    func checkForUpdate(manual: Bool) {
        guard !checkingUpdate else { return }
        checkingUpdate = true
        defaults.set(Date().timeIntervalSince1970, forKey: kPrefUpdateLastCheck)
        updateItem.title = "正在检查更新…"
        updateSession?.invalidateAndCancel()
        let session = makeUpdateSession()
        updateSession = session
        fetchLatestUpdate(session) { [weak self] info in
            DispatchQueue.main.async { self?.didCheckUpdate(info, manual: manual) }
        }
    }

    func didCheckUpdate(_ info: UpdateInfo?, manual: Bool) {
        checkingUpdate = false
        guard let info = info else {
            if pendingUpdate == nil { updateItem.title = "检查更新…" }
            if manual { alert("检查更新失败", "无法从 GitHub 获取版本信息，请检查网络后重试。") }
            return
        }
        if isVersion(info.version, newerThan: appVersion()) {
            pendingUpdate = info
            updateItem.title = "有新版本 \(info.version) 可下载…"
            logEvent("发现新版本 \(info.version)（当前 \(appVersion())）")
            let skipped = defaults.string(forKey: kPrefUpdateSkipped)
            if manual || skipped != info.version { promptUpdate(info) }
        } else {
            pendingUpdate = nil
            updateItem.title = "检查更新…"
            if manual { alert("已是最新版本", "当前版本 \(appVersion()) 已是最新。") }
        }
    }

    func promptUpdate(_ info: UpdateInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "发现新版本 \(info.version)"
        a.informativeText = "当前版本 \(appVersion())。\n下载与安装都在应用内完成，装好后会自动重启守夜。"
        a.addButton(withTitle: "下载并安装")
        a.addButton(withTitle: "稍后")
        a.addButton(withTitle: "跳过此版本")
        a.addButton(withTitle: "查看发布说明")
        let response = a.runModal()
        if response == .alertFirstButtonReturn {
            startUpdateDownload(info)
        } else if response == .alertThirdButtonReturn {
            defaults.set(info.version, forKey: kPrefUpdateSkipped)
            logEvent("已跳过版本 \(info.version)")
        } else if response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3 {
            NSWorkspace.shared.open(info.pageURL)
        }
    }

    func startUpdateDownload(_ info: UpdateInfo) {
        guard let zipURL = info.zipURL else {
            logEvent("该版本没有 zip 附件，改为打开 Release 页面")
            NSWorkspace.shared.open(info.pageURL)
            return
        }
        guard updateDownloader == nil else { return }
        updateItem.isEnabled = false
        updateItem.title = "正在下载更新 \(info.version)… 0%"
        logEvent("开始下载更新 \(info.version)")

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("shouye-update-\(info.version)")
        try? fm.removeItem(at: work)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let dest = work.appendingPathComponent(zipURL.lastPathComponent)

        let downloader = UpdateDownloader()
        updateDownloader = downloader
        downloader.onProgress = { [weak self] fraction, received, expected in
            self?.showDownloadProgress(fraction: fraction, received: received, expected: expected, version: info.version)
        }
        downloader.onFinish = { [weak self] file, error in
            self?.didDownloadUpdate(info, zipURL: zipURL, temp: file, error: error)
        }
        showDownloadPanel(version: info.version)
        downloader.start(from: zipURL, to: dest)
    }

    /// 下载进度面板：浮在屏幕中央的小窗口，显示进度条 + 百分比 / 已下载大小 + 取消按钮。
    func showDownloadPanel(version: String) {
        if progressPanel == nil {
            let w: CGFloat = 380, h: CGFloat = 132
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.title = "正在更新守夜"
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.isMovableByWindowBackground = true
            let content = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
            panel.contentView = content

            let title = NSTextField(labelWithString: "正在下载更新 \(version)…")
            title.frame = NSRect(x: 20, y: h - 40, width: w - 40, height: 22)
            title.font = .systemFont(ofSize: 14, weight: .semibold)
            content.addSubview(title)

            let bar = NSProgressIndicator()
            bar.style = .bar
            bar.isIndeterminate = false
            bar.minValue = 0
            bar.maxValue = 1
            bar.doubleValue = 0
            bar.frame = NSRect(x: 20, y: h - 72, width: w - 40, height: 18)
            content.addSubview(bar)

            let label = NSTextField(labelWithString: "0%")
            label.frame = NSRect(x: 20, y: 18, width: w - 40 - 96, height: 18)
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            label.textColor = .secondaryLabelColor
            content.addSubview(label)

            let cancel = NSButton(title: "取消", target: self, action: #selector(onCancelUpdateDownload))
            cancel.bezelStyle = .rounded
            cancel.frame = NSRect(x: w - 20 - 76, y: 12, width: 76, height: 28)
            content.addSubview(cancel)

            progressPanel = panel
            progressBar = bar
            progressLabel = label
            progressTitleLabel = title
            NotificationCenter.default.addObserver(self, selector: #selector(updatePanelClosed(_:)),
                                                   name: NSWindow.willCloseNotification, object: panel)
        }
        progressTitleLabel?.stringValue = "正在下载更新 \(version)…"
        progressBar?.doubleValue = 0
        progressLabel?.stringValue = "0%"
        progressPanel?.center()
        NSApp.activate(ignoringOtherApps: true)
        progressPanel?.makeKeyAndOrderFront(nil)
    }

    func hideDownloadPanel() {
        progressPanel?.orderOut(nil)
    }

    func showDownloadProgress(fraction: Double, received: Int64, expected: Int64, version: String) {
        progressBar?.doubleValue = fraction
        let pct = Int((fraction * 100).rounded(.down))
        var text = "\(pct)%"
        if expected > 0 { text += "  ·  \(formatBytes(received)) / \(formatBytes(expected))" }
        progressLabel?.stringValue = text
        updateItem.title = "正在下载更新 \(version)… \(pct)%"
    }

    /// 快捷键切换后的角落小提示（右上角，约 2 秒自动消失，不拦截鼠标）。
    func showHotKeyToast(_ text: String) {
        toastGeneration += 1
        let gen = toastGeneration
        toastPanel?.orderOut(nil)

        let font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        let textWidth = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        let w = max(220, textWidth + 48), h: CGFloat = 48

        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        panel.contentView = effect

        let label = NSTextField(labelWithString: text)
        label.font = font
        label.alignment = .center
        label.textColor = NSColor.white.withAlphaComponent(0.95)
        label.frame = NSRect(x: 12, y: (h - 20) / 2, width: w - 24, height: 20)
        effect.addSubview(label)

        if let vf = NSScreen.main?.visibleFrame {
            // 右上角，避开菜单栏（visibleFrame 已扣掉菜单栏）
            panel.setFrameOrigin(NSPoint(x: vf.maxX - w - 24, y: vf.maxY - h - 24))
        }
        toastPanel = panel
        panel.orderFrontRegardless()

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self, self.toastGeneration == gen else { return }
            self.toastPanel?.orderOut(nil)
        }
    }

    @objc func onCancelUpdateDownload() {
        logEvent("取消下载更新（用户）")
        updateDownloader?.cancel()
    }

    @objc func updatePanelClosed(_ note: Notification) {
        // 点窗口的关闭按钮 = 取消下载
        if updateDownloader != nil { updateDownloader?.cancel() }
    }

    func didDownloadUpdate(_ info: UpdateInfo, zipURL: URL, temp: URL?, error: Error?) {
        updateDownloader = nil
        hideDownloadPanel()
        updateItem.isEnabled = true
        if let e = error as? URLError, e.code == .cancelled {
            logEvent("已取消下载更新 \(info.version)")
            updateItem.title = pendingUpdate != nil ? "有新版本 \(info.version) 可下载…" : "检查更新…"
            return
        }
        guard let temp = temp else {
            logEvent("更新下载失败：\(error?.localizedDescription ?? "未知错误")")
            updateItem.title = "检查更新…"
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "更新下载失败"
            a.informativeText = error?.localizedDescription ?? "请检查网络后重试。"
            a.addButton(withTitle: "好")
            a.addButton(withTitle: "打开下载页面")
            if a.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(info.pageURL) }
            return
        }
        updateItem.title = "正在安装更新 \(info.version)…"
        let work = temp.deletingLastPathComponent()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.verifyAndInstall(info, zip: temp, work: work)
        }
    }

    func updateFailed(_ title: String, _ detail: String) {
        logEvent("更新失败：\(title) — \(detail)")
        DispatchQueue.main.async { [weak self] in
            self?.updateItem.isEnabled = true
            self?.updateItem.title = "检查更新…"
            self?.alert(title, detail)
        }
    }

    /// 后台线程：校验 → 解压 → 校对版本 → 用独立脚本在退出后替换 App 并重启。
    func verifyAndInstall(_ info: UpdateInfo, zip: URL, work: URL) {
        let staged = verifyAndExtractUpdate(info, zip: zip, work: work)
        if let error = staged.error { updateFailed("更新失败", error); return }
        guard let newApp = staged.app else { updateFailed("更新失败", "未能解压更新包"); return }
        // 3. 独立脚本：等本进程退出 → 备份旧 App → 替换 → 重新打开；失败则回滚
        var appPath = Bundle.main.bundleURL.path
        while appPath.count > 1, appPath.hasSuffix("/") { appPath.removeLast() }   // 去掉可能的尾斜杠
        let script = makeUpdateApplyScript(pid: getpid(), appPath: appPath, newAppPath: newApp.path)
        let scriptURL = work.appendingPathComponent("apply-update.sh")
        do { try script.write(to: scriptURL, atomically: true, encoding: .utf8) } catch {
            updateFailed("更新失败", "无法写入安装脚本：\(error.localizedDescription)"); return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptURL.path]
        do { try p.run() } catch {
            updateFailed("更新失败", "无法启动安装脚本：\(error.localizedDescription)"); return
        }
        logEvent("更新 \(info.version) 已下载并校验，即将重启安装")
        DispatchQueue.main.async { [weak self] in
            self?.updateItem.title = "正在重启以完成更新…"
            NSApp.terminate(nil)
            // 走到这里说明退出被取消（恢复休眠未确认）
            self?.updateItem.title = "检查更新…"
            self?.updateItem.isEnabled = true
            logEvent("更新取消：退出前未能确认恢复休眠")
        }
    }

    @objc func onQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - 登录启动项

    func setLoginItem(_ on: Bool) -> Bool {
        let domain = "gui/\(getuid())"
        let service = domain + "/com.aries.lidguard"
        let loaded = runTask("/bin/launchctl", ["print", service]).code == 0
        if !on {
            if loaded && runTask("/bin/launchctl", ["bootout", service]).code != 0 { return false }
            do {
                if FileManager.default.fileExists(atPath: kLoginAgent) { try FileManager.default.removeItem(atPath: kLoginAgent) }
                return runTask("/bin/launchctl", ["print", service]).code != 0
            } catch {
                if loaded { _ = runTask("/bin/launchctl", ["bootstrap", domain, kLoginAgent]) }
                return false
            }
        }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return false }
        let plist: [String: Any] = [
            "Label": "com.aries.lidguard",
            "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundleURL.path, "--args", "--login"],
            "RunAtLoad": true, "ProcessType": "Interactive"
        ]
        let previous = try? Data(contentsOf: URL(fileURLWithPath: kLoginAgent))
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try FileManager.default.createDirectory(atPath: (kLoginAgent as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: kLoginAgent), options: .atomic)
        } catch { return false }
        if loaded && runTask("/bin/launchctl", ["bootout", service]).code != 0 {
            if let previous = previous { try? previous.write(to: URL(fileURLWithPath: kLoginAgent), options: .atomic) }
            else { try? FileManager.default.removeItem(atPath: kLoginAgent) }
            return false
        }
        let code = runTask("/bin/launchctl", ["bootstrap", domain, kLoginAgent]).code
        if code == 0 && runTask("/bin/launchctl", ["print", service]).code == 0 { return true }
        // 注册失败还原之前的文件/服务，不能只因为文件存在就打勾。
        if let previous = previous {
            try? previous.write(to: URL(fileURLWithPath: kLoginAgent), options: .atomic)
            if loaded { _ = runTask("/bin/launchctl", ["bootstrap", domain, kLoginAgent]) }
        } else { try? FileManager.default.removeItem(atPath: kLoginAgent) }
        return false
    }

    func alert(_ title: String, _ body: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = body
        a.addButton(withTitle: "知道了")
        a.runModal()
    }
}

// MARK: - UserDefaults 默认值

extension UserDefaults {
    func bool(forKey key: String, defaultValue: Bool) -> Bool {
        if object(forKey: key) == nil { return defaultValue }
        return bool(forKey: key)
    }
}

// MARK: - 启动

// 诊断开关：直接读一次合盖状态就退出（用于排查，不影响正常运行）
if CommandLine.arguments.contains("--lid") {
    if let c = isLidClosed() {
        print(c ? "closed" : "open")
    } else {
        print("unknown")
    }
    exit(0)
}

// 诊断开关：把系统开关强制改回 0（用来验证自愈能力，不影响正在运行的实例）
if CommandLine.arguments.contains("--force-off") {
    let (code, out) = runTask(kSudo, ["-n", kPmset, "-a", "disablesleep", "0"])
    print("code=\(code) \(shellLine(out))")
    exit(0)
}

// 诊断开关：打印事件日志（排查用）
if CommandLine.arguments.contains("--events") {
    if let txt = try? String(contentsOfFile: kEventLog, encoding: .utf8) {
        print(txt)
    } else {
        print("（还没有事件日志）")
    }
    exit(0)
}

// 诊断开关：打印显示器状态
if CommandLine.arguments.contains("--displays") {
    print(hasExternalDisplay() ? "external" : "builtin-only")
    exit(0)
}

// 诊断开关：查询 GitHub 上的最新版本（只查询，不下载、不弹窗）
if CommandLine.arguments.contains("--check-update") {
    let session = makeUpdateSession()
    var result: UpdateInfo?
    let sem = DispatchSemaphore(value: 0)
    fetchLatestUpdate(session) { info in result = info; sem.signal() }
    _ = sem.wait(timeout: .now() + 25)
    if let info = result {
        print("latest=\(info.version) current=\(appVersion()) newer=\(isVersion(info.version, newerThan: appVersion()) ? "yes" : "no")")
        print("zip=\(info.zipURL?.absoluteString ?? "-")")
        print("sums=\(info.checksumsURL?.absoluteString ?? "-")")
    } else {
        print("check failed")
    }
    exit(0)
}

// 诊断开关：完整走一遍「下载 → SHA256 校验 → 解压 → 版本核对」（不替换 App、不重启）
if CommandLine.arguments.contains("--update-selftest") {
    let session = makeUpdateSession()
    var latest: UpdateInfo?
    let sem = DispatchSemaphore(value: 0)
    fetchLatestUpdate(session) { info in latest = info; sem.signal() }
    _ = sem.wait(timeout: .now() + 25)
    guard let info = latest, let zipURL = info.zipURL else { print("selftest FAILED: fetch"); exit(1) }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shouye-selftest-\(info.version)")
    try? FileManager.default.removeItem(at: dir)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var saved: URL?
    let sem2 = DispatchSemaphore(value: 0)
    session.downloadTask(with: zipURL) { tmp, _, _ in
        if let tmp = tmp {
            let dest = dir.appendingPathComponent(zipURL.lastPathComponent)
            if (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil { saved = dest }
        }
        sem2.signal()
    }.resume()
    _ = sem2.wait(timeout: .now() + 90)
    guard let zip = saved else { print("selftest FAILED: download"); exit(1) }
    let r = verifyAndExtractUpdate(info, zip: zip, work: dir)
    if let err = r.error { print("selftest FAILED: \(err)"); exit(1) }
    print("selftest OK: version=\(info.version) app=\(r.app?.lastPathComponent ?? "-")")
    exit(0)
}

// 诊断开关：预览更新进度面板（不联网；弹 1.5 秒后退出）
if CommandLine.arguments.contains("--progress-demo") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let d = LidGuard()
    d.updateItem = NSMenuItem(title: "检查更新…", action: nil, keyEquivalent: "")
    d.showDownloadPanel(version: "9.9.9")
    d.showDownloadProgress(fraction: 0.42, received: 210_000, expected: 500_000, version: "9.9.9")
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    let p = d.progressPanel
    print("visible=\(p?.isVisible ?? false) frame=\(p?.frame ?? .zero) bar=\(d.progressBar?.doubleValue ?? -1) label=\(d.progressLabel?.stringValue ?? "-") title=\(d.progressTitleLabel?.stringValue ?? "-")")
    exit(0)
}

// 诊断开关：预览快捷键切换提示（不联网；显示 2 秒后自动消失）
if CommandLine.arguments.contains("--toast-demo") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let d = LidGuard()
    d.showHotKeyToast("守夜已开启 — 合盖不会休眠")
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    let during = d.toastPanel?.isVisible ?? false
    let frame = d.toastPanel?.frame ?? .zero
    RunLoop.main.run(until: Date().addingTimeInterval(1.8))
    print("toast during=\(during) after=\(d.toastPanel?.isVisible ?? false) frame=\(frame)")
    exit(0)
}

// 诊断开关：查询当前是否已锁屏
if CommandLine.arguments.contains("--lockstate") {
    if let l = isScreenLocked() {
        print(l ? "locked" : "unlocked")
    } else {
        print("unknown")
    }
    exit(0)
}

// 诊断开关：只锁屏、不息屏（用来单独验证锁屏接口）
if CommandLine.arguments.contains("--lock-only") {
    print("lock-request=\(lockScreenNow() ? "accepted" : "failed")")
    exit(0)
}

// 诊断开关：立刻锁屏 + 息屏（与菜单里那个测试项等价）
if CommandLine.arguments.contains("--test-lock") {
    guard lockScreenNow() else { print("lock-request=failed"); exit(1) }
    var confirmed = false
    for _ in 0..<8 {
        if isScreenLocked() == true { confirmed = true; break }
        usleep(250_000)
    }
    guard confirmed else { print("lock=unconfirmed; displayoff=skipped"); exit(1) }
    let (ok, msg) = displayOffNow()
    print("lock=confirmed displayoff=\(ok ? "ok" : "failed") \(msg)")
    exit(ok ? 0 : 1)
}

// 看门狗模式：独立可执行文件名；只有当前恢复责任的持有者可以恢复系统状态。
if let i = CommandLine.arguments.firstIndex(of: "--watchdog") {
    // 主程序忽略这些信号后交给 DispatchSource；exec 会继承 SIG_IGN。
    // 看门狗必须恢复默认处理，正常关闭后父进程才能终止自己的子进程。
    for sig in [SIGTERM, SIGINT, SIGHUP] { signal(sig, SIG_DFL) }
    guard i + 3 < CommandLine.arguments.count, let parent = Int32(CommandLine.arguments[i + 1]), parent > 1 else { exit(2) }
    let expectedParent = CommandLine.arguments[i + 2]
    let owner = CommandLine.arguments[i + 3]
    guard isAlive(parent), executablePath(of: parent) == expectedParent else { exit(2) }
    FileHandle.standardOutput.write(Data("ready\n".utf8))
    // 父进程收到 ready 后才提交恢复责任记录，随后才允许开启电源开关。
    let leaseDeadline = ProcessInfo.processInfo.systemUptime + 3
    while (try? String(contentsOfFile: kWatchOwnerFile, encoding: .utf8)) != owner {
        if ProcessInfo.processInfo.systemUptime >= leaseDeadline { exit(2) }
        usleep(50_000)
    }
    while true {
        if (try? String(contentsOfFile: kWatchOwnerFile, encoding: .utf8)) != owner { exit(0) }
        let parentOK = isAlive(parent) && executablePath(of: parent) == expectedParent
        if !parentOK {
            var failures = 0
            while (try? String(contentsOfFile: kWatchOwnerFile, encoding: .utf8)) == owner {
                if restoreSleepOnce(expectedOwner: owner) { logEvent("看门狗已确认恢复合盖休眠"); exit(0) }
                if (try? String(contentsOfFile: kWatchOwnerFile, encoding: .utf8)) != owner { exit(0) }
                failures += 1
                logEvent("看门狗恢复未成功，将继续重试（第 \(failures) 次）")
                usleep(failures < 5 ? 500_000 : 15_000_000)
            }
            exit(0)
        }
        usleep(500_000)
    }
}

let app = NSApplication.shared

// 单实例：已经有本 App 在跑就直接退出（看门狗不是 App，不会被算进来）
let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.aries.lidguard")
    .filter { $0.processIdentifier != getpid() }
if !others.isEmpty { exit(0) }

let delegate = LidGuard()
app.delegate = delegate

// 只驻留菜单栏，不在 Dock 出现（与"不占 Dock"的要求一致）
app.setActivationPolicy(.accessory)

// 被 kill / killall 时也要恢复
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { NSApp.terminate(nil) }
    s.resume()
    signalSources.append(s)
}

app.run()

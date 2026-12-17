// 인터벌 타이머 — 아이패드 Swift Playgrounds용 (인터넷 없이 동작)
// 사용법: Swift Playgrounds에서 새 "앱"을 만든 뒤, ContentView.swift 내용을 전부 지우고 이 코드를 붙여 넣으세요.
// (MyApp.swift는 건드리지 않아도 됩니다.)

import SwiftUI
import UIKit
import Combine
import AVFoundation

// MARK: - 공통

func fmt(_ s: Int) -> String {
    let s = max(0, s)
    return "\(s / 60):" + String(format: "%02d", s % 60)
}

let workColor = Color(red: 1.00, green: 0.31, blue: 0.18)   // 운동: 주황
let restColor = Color(red: 0.12, green: 0.50, blue: 0.91)   // 휴식: 파랑
let prepColor = Color(red: 0.23, green: 0.25, blue: 0.29)   // 준비: 회색
let endColor  = Color(red: 0.08, green: 0.09, blue: 0.10)   // 완료: 검정
let navy      = Color(red: 0.07, green: 0.13, blue: 0.23)

enum Kind {
    case prep, work, rest

    var title: String {
        switch self {
        case .prep: return "준비"
        case .work: return "운동"
        case .rest: return "휴식"
        }
    }

    var color: Color {
        switch self {
        case .prep: return prepColor
        case .work: return workColor
        case .rest: return restColor
        }
    }
}

struct Phase: Identifiable {
    let id: Int
    let kind: Kind
    let duration: Int
    let set: Int
}

struct Preset: Codable, Hashable {
    var prep: Int
    var work: Int
    var rest: Int
    var sets: Int
    var label: String { "\(work)/\(rest) × \(sets)" }
}

func makePlan(prep: Int, work: Int, rest: Int, sets: Int, skipLast: Bool) -> [Phase] {
    var p: [Phase] = []
    if prep > 0 { p.append(Phase(id: p.count, kind: .prep, duration: prep, set: 1)) }
    let n = max(1, sets)
    for i in 1...n {
        p.append(Phase(id: p.count, kind: .work, duration: max(1, work), set: i))
        if rest > 0 && !(skipLast && i == n) {
            p.append(Phase(id: p.count, kind: .rest, duration: rest, set: i))
        }
    }
    return p
}

// MARK: - 소리 (비프음 + 한국어 음성)

@MainActor
final class Sound {
    static let shared = Sound()

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let synth = AVSpeechSynthesizer()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    private var attached = false

    func prepare() {
        let session = AVAudioSession.sharedInstance()
        // 음악을 틀어 놓아도 함께 들리도록 mixWithOthers
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        if !attached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            attached = true
        }
        if !engine.isRunning { try? engine.start() }
    }

    /// freq가 0이면 그 길이만큼 쉼
    func beep(_ freq: Double, _ dur: Double) {
        prepare()
        let rate = 44100.0
        let n = AVAudioFrameCount(rate * dur)
        guard n > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n),
              let ch = buf.floatChannelData?[0] else { return }
        buf.frameLength = n
        for i in 0..<Int(n) {
            let t = Double(i) / rate
            let env = max(0, min(1.0, t / 0.01, (dur - t) / 0.04))
            let wave = sin(2 * Double.pi * freq * t) + 0.3 * sin(6 * Double.pi * freq * t)
            ch[i] = Float(wave * 0.5 * env)
        }
        player.scheduleBuffer(buf, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    func say(_ text: String) {
        prepare()
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "ko-KR")
        u.rate = 0.55
        synth.speak(u)
    }

    func hush() {
        synth.stopSpeaking(at: .immediate)
    }
}

// MARK: - 타이머 동작

@MainActor
final class Runner: ObservableObject {
    @Published var phases: [Phase] = []
    @Published var index = 0
    @Published var remaining: Double = 0
    @Published var paused = false
    @Published var active = false
    @Published var finished = false

    var beepOn = true
    var voiceOn = true
    var totalSets = 1

    private var end = Date()
    private var pausedLeft: Double = 0
    private var lastSec = Int.max

    var current: Phase? { phases.indices.contains(index) ? phases[index] : nil }
    var next: Phase? { phases.indices.contains(index + 1) ? phases[index + 1] : nil }
    var totalSeconds: Int { phases.reduce(0) { $0 + $1.duration } }
    var displaySec: Int { max(0, Int(ceil(remaining - 0.000001))) }

    var totalLeft: Int {
        guard current != nil else { return 0 }
        let after = phases.dropFirst(index + 1).reduce(0) { $0 + $1.duration }
        return displaySec + after
    }

    var progress: Double {
        guard let c = current, c.duration > 0 else { return 1 }
        if finished { return 1 }
        return min(1, max(0, 1 - remaining / Double(c.duration)))
    }

    func start(_ p: [Phase], sets: Int, beep: Bool, voice: Bool) {
        guard !p.isEmpty else { return }
        phases = p
        totalSets = sets
        beepOn = beep
        voiceOn = voice
        paused = false
        finished = false
        active = true
        Sound.shared.prepare()
        UIApplication.shared.isIdleTimerDisabled = true   // 운동 중 화면 꺼짐 방지
        begin(0, at: Date())
        cue()
    }

    private func begin(_ i: Int, at start: Date) {
        index = i
        end = start.addingTimeInterval(Double(phases[i].duration))
        remaining = Double(phases[i].duration)
        lastSec = Int.max
    }

    /// 0.05초마다 호출됨
    func tick() {
        guard active, !finished, !paused, !phases.isEmpty else { return }
        let now = Date()
        var moved = false
        while now >= end {
            if index + 1 >= phases.count { finish(); return }
            begin(index + 1, at: end)
            moved = true
        }
        if moved { cue() }
        remaining = end.timeIntervalSince(now)
        let sec = displaySec
        if sec != lastSec {
            if !moved && (1...3).contains(sec) && sec < lastSec { warn(sec) }
            lastSec = sec
        }
    }

    private func say(_ t: String) { if voiceOn { Sound.shared.say(t) } }
    private func beep(_ f: Double, _ d: Double) { if beepOn { Sound.shared.beep(f, d) } }

    /// 구간이 바뀌는 순간
    private func cue() {
        guard let c = current else { return }
        switch c.kind {
        case .work:
            beep(1320, 0.55)
            say(c.set == totalSets && totalSets > 1 ? "마지막 세트, 시작" : "시작")
        case .rest:
            beep(660, 0.55)
            say("휴식")
        case .prep:
            say("준비")
        }
    }

    /// 끝나기 3·2·1초 전
    private func warn(_ sec: Int) {
        if sec == 3 && voiceOn {
            let msg: String
            if let n = next {
                msg = n.kind == .rest ? "3초 후 휴식" : "3초 후 운동 시작"
            } else {
                msg = "3초 후 종료"
            }
            say(msg)
        } else {
            beep(880, 0.15)
        }
    }

    private func finish() {
        finished = true
        paused = false
        remaining = 0
        index = phases.count - 1
        beep(1320, 0.18); beep(0, 0.08)
        beep(1320, 0.18); beep(0, 0.08)
        beep(1760, 0.7)
        say("운동 끝. 수고하셨습니다")
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func togglePause() {
        if finished { restart(); return }
        if paused {
            end = Date().addingTimeInterval(pausedLeft)
            paused = false
            Sound.shared.prepare()
        } else {
            pausedLeft = max(0, end.timeIntervalSinceNow)
            remaining = pausedLeft
            paused = true
            Sound.shared.hush()
        }
    }

    func skip() {
        guard active, !finished else { return }
        if index + 1 >= phases.count { finish(); return }
        paused = false
        begin(index + 1, at: Date())
        cue()
    }

    func restart() {
        start(phases, sets: totalSets, beep: beepOn, voice: voiceOn)
    }

    func close() {
        active = false
        finished = false
        paused = false
        Sound.shared.hush()
        UIApplication.shared.isIdleTimerDisabled = false
    }
}

// MARK: - 설정 화면

@MainActor
struct ContentView: View {
    @AppStorage("prep") private var prep = 10
    @AppStorage("work") private var work = 30
    @AppStorage("rest") private var rest = 15
    @AppStorage("sets") private var sets = 8
    @AppStorage("beep") private var beepOn = true
    @AppStorage("voice") private var voiceOn = true
    @AppStorage("skipLast") private var skipLast = true
    @AppStorage("presets") private var presetsJSON = "[]"

    @StateObject private var runner = Runner()
    @State private var savedFlash = false

    private let builtIn: [(String, Preset)] = [
        ("타바타 20/10 × 8", Preset(prep: 10, work: 20, rest: 10, sets: 8)),
        ("30/30 × 10", Preset(prep: 10, work: 30, rest: 30, sets: 10)),
        ("40/20 × 10", Preset(prep: 10, work: 40, rest: 20, sets: 10)),
        ("1분/30초 × 6", Preset(prep: 10, work: 60, rest: 30, sets: 6))
    ]

    private var plan: [Phase] {
        makePlan(prep: prep, work: work, rest: rest, sets: sets, skipLast: skipLast)
    }

    private var mine: [Preset] {
        (try? JSONDecoder().decode([Preset].self, from: Data(presetsJSON.utf8))) ?? []
    }

    private func setMine(_ list: [Preset]) {
        if let d = try? JSONEncoder().encode(list), let s = String(data: d, encoding: .utf8) {
            presetsJSON = s
        }
    }

    private func apply(_ p: Preset) {
        prep = p.prep; work = p.work; rest = p.rest; sets = p.sets
    }

    private var alertText: String {
        let a = [beepOn ? "비프음" : nil, voiceOn ? "음성" : nil].compactMap { $0 }
        return a.isEmpty ? "꺼짐" : a.joined(separator: " + ")
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground).ignoresSafeArea()
            workColor.frame(height: 0).ignoresSafeArea(edges: .top)
            ScrollView {
                VStack(spacing: 0) {
                    header
                    settings
                        .padding(20)
                        .frame(maxWidth: 760)
                }
            }
        }
        .fullScreenCover(isPresented: $runner.active) {
            RunView(runner: runner)
        }
    }

    // 위쪽 주황 영역
    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("인터벌 타이머").font(.headline.weight(.heavy))
            HStack(alignment: .firstTextBaseline, spacing: 22) {
                bigValue(fmt(work), "운동", .white)
                bigValue(fmt(rest), "휴식", navy)
                bigValue("× \(sets)", "세트", .white)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            Text("준비 \(fmt(prep))   ·   3초 전 알림: \(alertText)")
                .font(.subheadline)
                .opacity(0.92)
            TimelineBar(phases: plan, current: nil)
                .padding(.vertical, 6)
            HStack(spacing: 20) {
                Button {
                    runner.start(plan, sets: sets, beep: beepOn, voice: voiceOn)
                } label: {
                    Text("시작")
                        .font(.title2.weight(.heavy))
                        .foregroundColor(workColor)
                        .padding(.horizontal, 48)
                        .padding(.vertical, 14)
                        .background(Capsule().fill(Color.white))
                }
                .buttonStyle(.plain)
                Text("총 " + fmt(plan.reduce(0) { $0 + $1.duration }))
                    .font(.headline)
            }
        }
        .foregroundColor(.white)
        .padding(24)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(workColor)
    }

    private func bigValue(_ v: String, _ label: String, _ c: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(v).font(.system(size: 80, weight: .bold, design: .rounded)).monospacedDigit()
            Text(label).font(.title3.weight(.semibold)).opacity(0.85)
        }
        .foregroundColor(c)
    }

    private var settings: some View {
        VStack(spacing: 18) {
            card("시간과 세트") {
                ValueRow(title: "준비", sub: "시작 전 카운트다운", color: prepColor,
                         value: $prep, range: 0...600, step: 5, isTime: true)
                Divider()
                ValueRow(title: "운동", sub: "한 세트 운동 시간", color: workColor,
                         value: $work, range: 5...3600, step: 5, isTime: true)
                Divider()
                ValueRow(title: "휴식", sub: "세트 사이 쉬는 시간", color: restColor,
                         value: $rest, range: 0...3600, step: 5, isTime: true)
                Divider()
                ValueRow(title: "세트", sub: "반복 횟수", color: .primary,
                         value: $sets, range: 1...99, step: 1, isTime: false)
                Text("− / + 버튼을 길게 누르면 빠르게 바뀌어요.")
                    .font(.footnote).foregroundColor(.secondary)
            }

            card("알림") {
                Toggle(isOn: $beepOn) { label("비프음", "끝나기 3·2·1초 전, 전환할 때 삐 소리") }
                    .tint(workColor)
                Divider()
                Toggle(isOn: $voiceOn) { label("음성 안내", "“3초 후 휴식”, “3초 후 운동 시작”처럼 말해 줘요") }
                    .tint(workColor)
                Divider()
                Toggle(isOn: $skipLast) { label("마지막 세트 뒤 휴식 생략", "마지막 운동이 끝나면 바로 종료") }
                    .tint(workColor)
                Button("소리 테스트") {
                    Sound.shared.beep(880, 0.14); Sound.shared.beep(0, 0.25)
                    Sound.shared.beep(880, 0.14); Sound.shared.beep(0, 0.25)
                    Sound.shared.beep(1320, 0.5)
                    Sound.shared.say("3초 후 휴식")
                }
                .buttonStyle(.bordered)
                .padding(.top, 4)
            }

            card("프리셋") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(builtIn.indices, id: \.self) { i in
                            Button(builtIn[i].0) { apply(builtIn[i].1) }
                                .buttonStyle(.bordered)
                        }
                        ForEach(mine, id: \.self) { p in
                            HStack(spacing: 2) {
                                Button(p.label + (p.prep == 0 ? " · 준비 없음" : "")) { apply(p) }
                                Button {
                                    setMine(mine.filter { $0 != p })
                                } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                Button(savedFlash ? "저장했어요" : "현재 설정 저장") {
                    let p = Preset(prep: prep, work: work, rest: rest, sets: sets)
                    if !mine.contains(p) { setMine(mine + [p]) }
                    savedFlash = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        savedFlash = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(workColor)
                .padding(.top, 4)
            }

            Text("소리가 안 나면 제어 센터의 음소거와 볼륨을 확인하세요. 운동 중에는 화면이 꺼지지 않습니다.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func label(_ t: String, _ s: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(t).font(.headline)
            Text(s).font(.caption).foregroundColor(.secondary)
        }
    }

    private func card<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.weight(.bold))
            content()
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18).fill(Color(.secondarySystemGroupedBackground)))
    }
}

@MainActor
struct ValueRow: View {
    let title: String
    let sub: String
    let color: Color
    @Binding var value: Int
    let range: ClosedRange<Int>
    let step: Int
    let isTime: Bool

    var body: some View {
        Stepper(value: $value, in: range, step: step) {
            HStack(spacing: 10) {
                Circle().fill(color).frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(sub).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Text(isTime ? fmt(value) : "\(value)")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
        }
    }
}

// 구간 막대 (운동=흰색, 휴식=남색, 준비=반투명)
@MainActor
struct TimelineBar: View {
    let phases: [Phase]
    var current: Int?

    var body: some View {
        GeometryReader { g in
            let gap: CGFloat = phases.count > 40 ? 1 : 3
            let total = CGFloat(max(1, phases.reduce(0) { $0 + $1.duration }))
            let avail = max(0, g.size.width - gap * CGFloat(max(0, phases.count - 1)))
            HStack(spacing: gap) {
                ForEach(phases) { p in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(fill(p))
                        .frame(width: max(1, avail * CGFloat(p.duration) / total))
                        .opacity(isPast(p) ? 0.3 : 1)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(Color.white, lineWidth: p.id == current ? 2 : 0)
                        )
                }
            }
        }
        .frame(height: 18)
    }

    private func isPast(_ p: Phase) -> Bool {
        guard let c = current else { return false }
        return p.id < c
    }

    private func fill(_ p: Phase) -> Color {
        switch p.kind {
        case .work: return .white
        case .rest: return navy
        case .prep: return Color.white.opacity(0.4)
        }
    }
}

// MARK: - 운동 화면

@MainActor
struct RunView: View {
    @ObservedObject var runner: Runner
    @Environment(\.scenePhase) private var scenePhase
    @State private var armed = false
    private let ticker = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    private var bg: Color {
        runner.finished ? endColor : (runner.current?.kind.color ?? prepColor)
    }

    private var titleText: String {
        if runner.finished { return "완료" }
        let t = runner.current?.kind.title ?? ""
        return runner.paused ? t + " · 일시정지" : t
    }

    private var bigText: String {
        if runner.finished { return fmt(runner.totalSeconds) }
        let s = runner.displaySec
        return s < 60 ? "\(s)" : fmt(s)
    }

    private var nextText: String {
        if runner.finished { return "수고하셨어요! 총 운동 시간" }
        guard let n = runner.next else { return "마지막 구간" }
        return "다음 · \(n.kind.title) \(fmt(n.duration))" + (n.kind == .work ? " (\(n.set)세트)" : "")
    }

    private var showSet: Bool {
        runner.finished || (runner.current.map { $0.kind != .prep } ?? false)
    }

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
                .animation(.easeInOut(duration: 0.25), value: runner.index)

            VStack(spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text(titleText).font(.system(size: 44, weight: .heavy))
                    Spacer()
                    if showSet {
                        Text("\(runner.finished ? runner.totalSets : (runner.current?.set ?? 1))")
                            .font(.system(size: 44, weight: .bold, design: .rounded))
                        + Text(" / \(runner.totalSets) 세트")
                            .font(.title3.weight(.semibold))
                    }
                }

                Text(bigText)
                    .font(.system(size: 700, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.05)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { if !runner.finished { runner.togglePause() } }

                Text(nextText).font(.title2.weight(.semibold)).opacity(0.9)

                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.black.opacity(0.22))
                        Capsule().fill(Color.white).frame(width: g.size.width * runner.progress)
                    }
                }
                .frame(height: 10)

                TimelineBar(phases: runner.phases,
                            current: runner.finished ? runner.phases.count : runner.index)
                    .frame(height: 14)

                HStack(spacing: 10) {
                    controlButton(runner.finished ? "닫기" : (armed ? "한 번 더" : "종료"),
                                  filled: armed) {
                        if runner.finished || armed {
                            armed = false
                            runner.close()
                        } else {
                            armed = true
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 2_500_000_000)
                                armed = false
                            }
                        }
                    }
                    controlButton(runner.finished ? "다시 하기" : (runner.paused ? "계속" : "일시정지"),
                                  filled: true, wide: true) {
                        runner.togglePause()
                    }
                    if !runner.finished {
                        controlButton("건너뛰기", filled: false) { runner.skip() }
                    }
                }

                Text(runner.finished ? " " : "남은 시간 " + fmt(runner.totalLeft))
                    .font(.subheadline)
                    .opacity(0.85)
            }
            .foregroundColor(.white)
            .padding(20)
        }
        .statusBarHidden(true)
        .onReceive(ticker) { _ in runner.tick() }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                Sound.shared.prepare()
                runner.tick()
            }
        }
    }

    private func controlButton(_ title: String, filled: Bool, wide: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(wide ? .title2.weight(.heavy) : .title3.weight(.bold))
                .foregroundColor(filled ? (armed && !wide ? Color(red: 0.75, green: 0.16, blue: 0.1) : bg) : .white)
                .frame(maxWidth: .infinity, minHeight: 64)
                .background(
                    RoundedRectangle(cornerRadius: 18)
                        .fill(filled ? Color.white : Color.black.opacity(0.2))
                )
        }
        .buttonStyle(.plain)
        .layoutPriority(wide ? 1 : 0)
    }
}

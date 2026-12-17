// 직접 만든 인터벌 타이머 코드의 수정본 (Swift Playgrounds "앱" 프로젝트용)
// 바뀐 곳은 "수정" 주석으로 표시했어요.
//  1) Beeper, IntervalTimer 앞에 @MainActor 추가 (Swift 6 동시성 오류 해결)
//  2) Timer 안에서 tick()을 메인 액터로 넘겨서 호출
//  3) WAV 만드는 부분을 경고 없는 방식으로 변경

import SwiftUI
import UIKit
import AVFoundation

// MARK: - 소리 (무음 모드에서도 울리도록 .playback 사용)
@MainActor  // 수정
final class Beeper {
    static let shared = Beeper()
    private var shortBeep: AVAudioPlayer?
    private var workBeep: AVAudioPlayer?
    private var restBeep: AVAudioPlayer?

    private init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        shortBeep = Beeper.make(freq: 880, dur: 0.12)
        workBeep = Beeper.make(freq: 1320, dur: 0.6)
        restBeep = Beeper.make(freq: 660, dur: 0.6)
    }

    // 사인파로 WAV 데이터를 직접 만들어서 재생 (파일 필요 없음)
    static func make(freq: Double, dur: Double) -> AVAudioPlayer? {
        let rate = 44100.0
        let n = Int(rate * dur)
        var samples = [Int16](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / rate
            let env = max(0, min(1.0, min(t / 0.01, (dur - t) / 0.05)))
            samples[i] = Int16(sin(2 * Double.pi * freq * t) * env * 0.6 * 32767)
        }
        var data = Data()
        // 수정: 포인터 경고 없이 바이트 추가
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(n * 2)
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(44100); u32(88200); u16(2); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(bytes)
        samples.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        let p = try? AVAudioPlayer(data: data)
        p?.prepareToPlay()
        return p
    }

    func tick() { play(shortBeep) }
    func toWork() { play(workBeep) }
    func toRest() { play(restBeep) }
    func done() { play(workBeep) }

    private func play(_ p: AVAudioPlayer?) {
        p?.currentTime = 0
        p?.play()
    }
}

// MARK: - 타이머 로직
enum Phase { case idle, prep, work, rest, done }

struct Segment {
    let phase: Phase
    let dur: Int
    let set: Int
}

@MainActor  // 수정
final class IntervalTimer: ObservableObject {
    @Published var phase: Phase = .idle
    @Published var secondsLeft = 0
    @Published var currentSet = 0
    @Published var running = false
    @Published var paused = false
    @Published var progress = 0.0
    @Published var nextText = ""
    var totalSets = 8

    private var plan: [Segment] = []
    private var idx = 0
    private var end = Date()
    private var remaining: TimeInterval = 0
    private var lastSec = -1
    private var timer: Timer?

    func start(work: Int, rest: Int, sets: Int) {
        totalSets = sets
        plan = [Segment(phase: .prep, dur: 3, set: 1)] // 시작 3초 전 카운트다운
        for i in 1...sets {
            plan.append(Segment(phase: .work, dur: work, set: i))
            if i < sets && rest > 0 {
                plan.append(Segment(phase: .rest, dur: rest, set: i))
            }
        }
        running = true
        paused = false
        enter(0)
        UIApplication.shared.isIdleTimerDisabled = true // 화면 꺼짐 방지
        timer?.invalidate()
        // 수정: 타이머 콜백에서 메인 액터로 넘겨서 tick() 호출
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func enter(_ i: Int) {
        idx = i
        let s = plan[i]
        phase = s.phase
        currentSet = s.set
        remaining = Double(s.dur)
        end = Date().addingTimeInterval(remaining)
        lastSec = s.dur
        secondsLeft = s.dur
        if i + 1 < plan.count {
            let n = plan[i + 1]
            nextText = "다음: \(n.phase == .work ? "운동" : "휴식") \(n.dur)초"
        } else {
            nextText = "마지막 구간"
        }
    }

    private func tick() {
        guard running, !paused, idx < plan.count else { return }
        remaining = end.timeIntervalSinceNow
        let sec = max(0, Int(ceil(remaining)))
        if sec != lastSec {
            lastSec = sec
            secondsLeft = sec
            if (1...3).contains(sec) { Beeper.shared.tick() } // 끝나기 3, 2, 1초 전
        }
        let total = plan.reduce(0) { $0 + $1.dur }
        let before = plan[..<idx].reduce(0) { $0 + $1.dur }
        let inSeg = Double(plan[idx].dur) - max(0, remaining)
        progress = min(1, (Double(before) + inSeg) / Double(max(total, 1)))
        if remaining <= 0 { advance() }
    }

    private func advance() {
        if idx + 1 < plan.count {
            enter(idx + 1)
            if phase == .work { Beeper.shared.toWork() } else { Beeper.shared.toRest() }
        } else {
            finish()
        }
    }

    func togglePause() {
        guard running else { return }
        if paused {
            end = Date().addingTimeInterval(remaining)
            paused = false
        } else {
            paused = true
        }
    }

    func skip() {
        guard running else { return }
        advance()
    }

    private func finish() {
        timer?.invalidate()
        running = false
        paused = false
        phase = .done
        progress = 1
        nextText = "\(totalSets)세트 모두 마쳤어요"
        Beeper.shared.done()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func reset() {
        timer?.invalidate()
        running = false
        paused = false
        phase = .idle
        progress = 0
        currentSet = 0
        UIApplication.shared.isIdleTimerDisabled = false
    }
}

// MARK: - 화면
struct ContentView: View {
    @StateObject private var t = IntervalTimer()
    @AppStorage("work") private var work = 40
    @AppStorage("rest") private var rest = 20
    @AppStorage("sets") private var sets = 8

    private let orange = Color(red: 1.0, green: 0.29, blue: 0.11)
    private let amber = Color(red: 1.0, green: 0.69, blue: 0.13)

    private var bg: Color {
        switch t.phase {
        case .work, .done: return orange
        case .rest: return .black
        case .prep: return amber
        case .idle: return Color(.systemGray5)
        }
    }

    private var fg: Color {
        switch t.phase {
        case .idle: return .primary
        case .prep: return .black
        default: return .white
        }
    }

    private var label: String {
        switch t.phase {
        case .idle: return "준비 완료"
        case .prep: return "준비"
        case .work: return "운동"
        case .rest: return "휴식"
        case .done: return "완료!"
        }
    }

    private var timeText: String {
        switch t.phase {
        case .idle: return fmt(work)
        case .done: return "끝"
        default: return fmt(t.secondsLeft)
        }
    }

    private var mainTitle: String {
        if !t.running { return t.phase == .done ? "다시 시작" : "시작" }
        return t.paused ? "계속" : "일시정지"
    }

    private func fmt(_ s: Int) -> String {
        s >= 60 ? String(format: "%d:%02d", s / 60, s % 60) : "\(s)"
    }

    private var totalText: String {
        let tot = 3 + sets * work + (sets - 1) * rest
        return "총 \(tot / 60)분 \(tot % 60)초 (준비 3초 포함)"
    }

    var body: some View {
        VStack(spacing: 0) {
            // 타이머 영역
            VStack(spacing: 12) {
                HStack {
                    Text("인터벌 타이머").font(.title2.bold())
                    Spacer()
                    Text("\(t.currentSet) / \(t.running || t.phase == .done ? t.totalSets : sets) 세트")
                        .font(.headline)
                }
                Spacer(minLength: 0)
                Text(label).font(.system(size: 44, weight: .heavy))
                Text(timeText)
                    .font(.system(size: 240, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.3)
                    .lineLimit(1)
                Text(t.phase == .idle ? "운동 \(work)초 · 휴식 \(rest)초 · \(sets)세트" : t.nextText)
                    .font(.title3)
                    .opacity(0.85)
                Spacer(minLength: 0)
                ProgressView(value: t.progress).tint(fg)
                HStack(spacing: 12) {
                    Button("처음으로") { t.reset() }
                        .buttonStyle(.bordered)
                    Button {
                        if t.running { t.togglePause() } else { t.start(work: work, rest: rest, sets: sets) }
                    } label: {
                        Text(mainTitle)
                            .font(.title3.bold())
                            .foregroundColor(t.phase == .idle ? Color(.systemBackground) : bg)
                            .frame(maxWidth: 260, minHeight: 50)
                            .background(Capsule().fill(fg))
                    }
                    Button("건너뛰기") { t.skip() }
                        .buttonStyle(.bordered)
                        .disabled(!t.running)
                }
                .tint(fg)
                .controlSize(.large)
            }
            .padding(24)
            .foregroundColor(fg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(bg.ignoresSafeArea())
            .animation(.easeInOut(duration: 0.3), value: t.phase)

            // 설정 영역
            Form {
                Section("설정") {
                    Stepper(value: $work, in: 5...600, step: 5) {
                        HStack { Text("운동 시간"); Spacer(); Text("\(work)초").bold() }
                    }
                    Stepper(value: $rest, in: 0...600, step: 5) {
                        HStack { Text("휴식 시간"); Spacer(); Text("\(rest)초").bold() }
                    }
                    Stepper(value: $sets, in: 1...50) {
                        HStack { Text("세트 수"); Spacer(); Text("\(sets)회").bold() }
                    }
                    Text(totalText).foregroundColor(.secondary)
                }
                Section("프리셋") {
                    HStack {
                        preset("기본", 40, 20, 8)
                        preset("타바타", 20, 10, 8)
                        preset("HIIT", 30, 30, 10)
                        preset("근력", 60, 90, 5)
                    }
                }
            }
            .frame(maxHeight: 380)
            .disabled(t.running)
        }
    }

    private func preset(_ name: String, _ w: Int, _ r: Int, _ s: Int) -> some View {
        Button(name) { work = w; rest = r; sets = s }
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity)
    }
}

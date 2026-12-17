#!/usr/bin/env swift
import Foundation

enum Metric: String, Decodable {
    case feedback, content

    var budget: Double { self == .feedback ? 50 : 100 }
}

struct Sample: Decodable {
    enum Status: String, Decodable { case ok, wrong, missing, timeout }
    let scenario: String
    let metric: Metric
    let round: Int
    let eventMs: Double?
    let phase: String?
    let lowerMs: Double
    let upperMs: Double
    let status: Status
}

struct Series: Hashable {
    let scenario: String
    let metric: Metric

    var label: String { "\(scenario) \(metric.rawValue)" }
}

typealias Run = [Series: [Int: [Sample]]]
typealias Bounds = ClosedRange<Double>

enum BudgetResult: String {
    case over = "OVER", uncertain = "UNCERTAIN", within = "WITHIN"
}

func invalid(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("INCONCLUSIVE \(reason)\n".utf8))
    exit(2)
}

func read(_ path: String, navigation: Bool, candidate: Bool) -> Run {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { invalid("cannot read \(path)") }
    var run: Run = [:]
    var events: [Series: [Double: Int]] = [:]
    let decoder = JSONDecoder()
    for (offset, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
        if line.isEmpty { continue }
        guard let item = try? decoder.decode(Sample.self, from: Data(line.utf8)),
              !item.scenario.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              item.round > 0, item.lowerMs >= 0, item.upperMs >= item.lowerMs, item.upperMs.isFinite
        else { invalid("\(path) line \(offset + 1)") }
        let series = Series(scenario: item.scenario, metric: item.metric)
        if navigation {
            if candidate && (item.status == .wrong || item.status == .timeout) {
                print("FAIL \(series.label) \(item.status.rawValue) round=\(item.round) line=\(offset + 1)")
                exit(1)
            }
            guard item.phase == "hot" else { invalid("\(path) line \(offset + 1) expected hot phase") }
            guard let time = item.eventMs, time.isFinite, time > 0 else {
                invalid("\(path) line \(offset + 1) invalid eventMs")
            }
            if events[series, default: [:]].updateValue(item.round, forKey: time) != nil {
                invalid("\(path) line \(offset + 1) duplicate eventMs for \(series.label)")
            }
        }
        run[series, default: [:]][item.round, default: []].append(item)
    }
    guard !run.isEmpty else { invalid("empty \(path)") }
    if navigation {
        let pages = ["screen", "keys", "test", "macros", "lighting", "settings"]
        for name in pages + ["Fn 1", "Fn 2", "Fn 3", "主层"] {
            guard let feedback = events[Series(scenario: name, metric: .feedback)] else {
                invalid("\(path) missing \(name) feedback")
            }
            if pages.contains(name) {
                guard let content = events[Series(scenario: name, metric: .content)] else {
                    invalid("\(path) missing \(name) content")
                }
                guard feedback == content else { invalid("\(path) unpaired \(name) events") }
            }
        }
    }
    return run
}

func describe(_ values: Bounds) -> String {
    "\(values.lowerBound)...\(values.upperBound)"
}

struct Stats {
    let p50: Bounds
    let p95: Bounds
    let maximum: Bounds

    init(_ samples: [Sample]) {
        let low = samples.map(\.lowerMs).sorted()
        let high = samples.map(\.upperMs).sorted()
        func percentile(_ percent: Int) -> Bounds {
            let index = (samples.count * percent - 1) / 100
            return low[index]...high[index]
        }
        p50 = percentile(50)
        p95 = percentile(95)
        maximum = percentile(100)
    }

    func budgetResult(_ limit: Double) -> BudgetResult {
        if p95.lowerBound > limit || maximum.lowerBound > limit * 2 { return .over }
        if p95.upperBound > limit || maximum.upperBound > limit * 2 { return .uncertain }
        return .within
    }
}

func report(_ label: String, _ samples: [Sample], _ limit: Double) -> Stats? {
    let wrong = samples.filter { $0.status == .wrong }.count
    let missing = samples.filter { $0.status == .missing }.count
    let timeout = samples.filter { $0.status == .timeout }.count
    let ok = samples.filter { $0.status == .ok }
    let stats = ok.isEmpty ? nil : Stats(ok)
    print("\(label) n=\(samples.count) ok=\(ok.count) wrong=\(wrong) missing=\(missing) timeout=\(timeout)", terminator: "")
    if let stats {
        print(" ok_ms p50=\(describe(stats.p50)) p95=\(describe(stats.p95)) max=\(describe(stats.maximum))", terminator: "")
    }
    guard ok.count == samples.count, let stats else {
        print(wrong + timeout > 0 ? " ERROR" : " UNCERTAIN")
        return nil
    }
    print(" \(stats.budgetResult(limit).rawValue)")
    return stats
}

let args = CommandLine.arguments
let navigation = args.count == 4 && args[1] == "--navigation"
let strict = navigation || (args.count == 4 && args[1] == "--compare")
guard strict || (args.count == 3 && args[1] == "--summary") else {
    invalid("usage: compare-interaction.swift --summary RUN.jsonl | --compare|--navigation BASE.jsonl CANDIDATE.jsonl")
}
let candidate = read(args.last!, navigation: navigation, candidate: true)
let baseline = strict ? read(args[2], navigation: navigation, candidate: false) : [:]
if strict && Set(baseline.keys) != Set(candidate.keys) { invalid("scenario or metric mismatch") }

var failed = false
var uncertain = false
for series in candidate.keys.sorted(by: { $0.label < $1.label }) {
    let rounds = candidate[series]!
    let original = baseline[series] ?? [:]
    let limit = series.metric.budget
    if strict && (Set(rounds.keys) != [1, 2, 3] || Set(original.keys) != [1, 2, 3]) {
        invalid("\(series.label) requires rounds 1, 2, 3")
    }
    var regressions = 0
    var possible = 0
    for round in rounds.keys.sorted() {
        let label = "\(series.label) round=\(round)"
        let items = rounds[round]!
        if strict && (items.count != 100 || original[round]?.count != 100) {
            invalid("\(label) expected 100 samples per side")
        }
        let before = original[round].flatMap { report("base \(label)", $0, limit) }
        let after = report("run \(label)", items, limit)
        guard strict else { continue }
        if items.contains(where: { $0.status == .wrong || $0.status == .timeout }) { failed = true }
        guard let after else { uncertain = true; continue }
        switch after.budgetResult(limit) {
        case .over: failed = true
        case .uncertain: uncertain = true
        case .within: break
        }
        guard let before else { uncertain = true; continue }
        func regressed(_ old: Double, _ new: Double) -> Bool {
            new > old * 1.2 && new > old + 10
        }
        if regressed(before.p95.upperBound, after.p95.lowerBound) { regressions += 1 }
        if regressed(before.p95.lowerBound, after.p95.upperBound) { possible += 1 }
        let delta = (after.p95.lowerBound - before.p95.upperBound)...(after.p95.upperBound - before.p95.lowerBound)
        print("\(label) delta_p95_ms=\(describe(delta))")
    }
    if regressions >= 2 {
        print("REGRESSION \(series.label) rounds=\(regressions)")
        failed = true
    } else if possible >= 2 {
        print("UNCERTAIN \(series.label) possible regression rounds=\(possible)")
        uncertain = true
    }
}

if !strict { print("EXPLORATORY ONLY"); exit(0) }
if failed { print("FAIL"); exit(1) }
if uncertain { invalid("insufficient timing or status evidence") }
print("PASS matched hot scenarios only")

import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let started = Date()
switch CommandLine.arguments.dropFirst().first {
case "parser": await parserChecks()
case "store": await storeChecks()
case "network": await networkChecks()
case "bench": await benchmark(Date().timestamp)
default: print("usage: checks parser|store|network|bench"); exit(2)
}
print("\(Checks.shared.passed) passed, \(Checks.shared.failed) failed, \(String(format: "%.1f", -started.timeIntervalSinceNow))s")
try? FileManager.default.removeItem(at: workspace)
exit(Checks.shared.failed == 0 ? 0 : 1)

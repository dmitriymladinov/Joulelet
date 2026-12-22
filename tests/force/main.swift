import AppKit
final class Sample: NSEvent {
    var pressureStage = 1
    override var stage: Int { pressureStage }
}
let event = Sample()
let target = DayPress.Target()
var requests = [Bool]()
target.action = { requests.append($0) }
target.mouseDown(with: event)
target.pressureChange(with: event)
precondition(requests.isEmpty)
event.pressureStage = 2
target.pressureChange(with: event)
target.pressureChange(with: event)
target.mouseUp(with: event)
precondition(requests == [true])
print("Pressure stage 1 -> 2 -> 2 -> release: one drill-down")

import XCTest

@testable import AfterglowKit

/// v0.6 气泡队列状态机：纯函数 reducer 的边界与补齐规则（清水方案第 5 节）。
final class BubbleQueueTests: XCTestCase {
    private func item(
        task: String = "task",
        duration: TimeInterval = 5,
        startedAt: TimeInterval = 100,
        id: UUID = UUID()
    ) -> BubbleItem {
        BubbleItem(
            id: id, taskID: task, title: task, symbol: "bell.fill",
            duration: duration, startedAt: startedAt
        )
    }

    func testEnqueueUpToCapacityInOrder() {
        var state = BubbleQueueState()
        for i in 0..<5 {
            state = reduce(state, .enqueue(item(task: "t\(i)")))
        }
        XCTAssertEqual(state.items.count, 5)
        XCTAssertEqual(state.items.map(\.taskID), ["t0", "t1", "t2", "t3", "t4"])
    }

    func testFullQueueDropsNewest() {
        var state = BubbleQueueState()
        for i in 0..<5 { state = reduce(state, .enqueue(item(task: "t\(i)"))) }
        let before = state
        state = reduce(state, .enqueue(item(task: "new")))
        XCTAssertEqual(state, before)
        XCTAssertFalse(state.items.contains { $0.taskID == "new" })
    }

    func testSameTaskIsDeduplicated() {
        var state = BubbleQueueState()
        state = reduce(state, .enqueue(item(task: "same")))
        state = reduce(state, .enqueue(item(task: "same", id: UUID())))
        XCTAssertEqual(state.items.count, 1)
    }

    func testExpireHeadCompactsRemaining() {
        var state = BubbleQueueState()
        for i in 0..<3 { state = reduce(state, .enqueue(item(task: "t\(i)"))) }
        let headID = state.items[0].id
        state = reduce(state, .expire(id: headID))
        XCTAssertEqual(state.items.map(\.taskID), ["t1", "t2"])
        XCTAssertEqual(state.items.count, 2)
    }

    func testExpireMiddleKeepsOrder() {
        var state = BubbleQueueState()
        for i in 0..<3 { state = reduce(state, .enqueue(item(task: "t\(i)"))) }
        state = reduce(state, .expire(id: state.items[1].id))
        XCTAssertEqual(state.items.map(\.taskID), ["t0", "t2"])
    }

    func testEffectiveDurationClampsBothBounds() {
        XCTAssertEqual(effectiveDuration(global: 1), 2)
        XCTAssertEqual(effectiveDuration(global: 10), 6)
        XCTAssertEqual(effectiveDuration(global: 3.5), 3.5)
    }

    func testTickMarksExpiredButKeepsItem() {
        var state = BubbleQueueState()
        state = reduce(state, .enqueue(item(duration: 5, startedAt: 100)))
        state = reduce(state, .tick(now: 107))
        XCTAssertEqual(state.items.first?.state, .expiring)
        XCTAssertEqual(state.items.count, 1)
    }

    func testTickKeepsVisibleBeforeDuration() {
        var state = BubbleQueueState()
        state = reduce(state, .enqueue(item(duration: 5, startedAt: 100)))
        state = reduce(state, .tick(now: 103))
        XCTAssertEqual(state.items.first?.state, .visible)
    }

    func testExpireRemovesByIDAndShiftsTail() {
        var state = BubbleQueueState()
        for i in 0..<3 { state = reduce(state, .enqueue(item(task: "t\(i)"))) }
        let id = state.items[0].id
        state = reduce(state, .expire(id: id))
        XCTAssertFalse(state.items.contains { $0.id == id })
        XCTAssertEqual(state.items.first?.taskID, "t1")
    }

    func testClearEmptiesQueue() {
        var state = BubbleQueueState()
        for i in 0..<3 { state = reduce(state, .enqueue(item(task: "t\(i)"))) }
        state = reduce(state, .clear)
        XCTAssertTrue(state.items.isEmpty)
    }

    func testReducerIsPure() {
        let initial = BubbleQueueState()
        let event = BubbleQueueEvent.enqueue(item(task: "pure"))
        let a = reduce(initial, event)
        let b = reduce(initial, event)
        XCTAssertEqual(a, b)
        XCTAssertTrue(initial.items.isEmpty)
    }
}

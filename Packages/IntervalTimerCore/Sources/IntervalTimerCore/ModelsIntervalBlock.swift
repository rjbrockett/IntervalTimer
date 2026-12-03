import Foundation
import SwiftData

/// Represents either an interval or a child block, for unified sorting within a parent block
public enum BlockChild: Identifiable {
    case interval(IntervalItem)
    case childBlock(IntervalBlock)
    
    public var id: UUID {
        switch self {
        case .interval(let item): return item.id
        case .childBlock(let block): return block.id
        }
    }
    
    public var sortOrder: Int {
        switch self {
        case .interval(let item): return item.sortOrder
        case .childBlock(let block): return block.sortOrder
        }
    }
}

@Model
public final class IntervalBlock {
    // CloudKit requires every attribute to be optional or have a default value,
    // and every relationship to be optional with an inverse.
    public var id: UUID = UUID()
    public var name: String?
    public var repeatCount: Int = 1
    public var sortOrder: Int = 0
    
    @Relationship(deleteRule: .cascade, inverse: \IntervalItem.block)
    public var intervals: [IntervalItem]? = []
    
    @Relationship(deleteRule: .cascade, inverse: \IntervalBlock.parentBlock)
    public var childBlocks: [IntervalBlock]? = []
    
    public var parentBlock: IntervalBlock?
    
    /// Inverse of WorkoutTemplate.blocks (nil for nested child blocks)
    public var template: WorkoutTemplate?
    
    /// True if this block contains sub-blocks rather than intervals
    public var isGroup: Bool {
        !(childBlocks ?? []).isEmpty
    }
    
    /// Sorted child blocks by sortOrder
    public var sortedChildBlocks: [IntervalBlock] {
        (childBlocks ?? []).sorted { $0.sortOrder < $1.sortOrder }
    }
    
    /// Sorted intervals by sortOrder
    public var sortedIntervals: [IntervalItem] {
        (intervals ?? []).sorted { $0.sortOrder < $1.sortOrder }
    }
    
    /// All children (intervals + child blocks) sorted together by sortOrder
    public var sortedChildren: [BlockChild] {
        let intervalItems: [BlockChild] = (intervals ?? []).map { .interval($0) }
        let blockItems: [BlockChild] = (childBlocks ?? []).map { .childBlock($0) }
        return (intervalItems + blockItems).sorted { $0.sortOrder < $1.sortOrder }
    }
    
    /// Next available sortOrder across both intervals and child blocks
    public var nextChildSortOrder: Int {
        let maxInterval = (intervals ?? []).map(\.sortOrder).max() ?? -1
        let maxBlock = (childBlocks ?? []).map(\.sortOrder).max() ?? -1
        return max(maxInterval, maxBlock) + 1
    }
    
    public init(id: UUID = UUID(), 
         name: String? = nil, 
         repeatCount: Int = 1, 
         sortOrder: Int,
         intervals: [IntervalItem] = [],
         childBlocks: [IntervalBlock] = [],
         parentBlock: IntervalBlock? = nil) {
        self.id = id
        self.name = name
        self.repeatCount = repeatCount
        self.sortOrder = sortOrder
        self.intervals = intervals
        self.childBlocks = childBlocks
        self.parentBlock = parentBlock
    }
    
    /// Create a deep copy with new UUIDs for the block and all children
    public func duplicate() -> IntervalBlock {
        let newIntervals = (intervals ?? []).map { $0.duplicate() }
        let newChildBlocks = (childBlocks ?? []).map { $0.duplicate() }
        return IntervalBlock(
            id: UUID(),
            name: name,
            repeatCount: repeatCount,
            sortOrder: sortOrder,
            intervals: newIntervals,
            childBlocks: newChildBlocks
        )
    }
}

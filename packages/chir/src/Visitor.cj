package cjcj::chir

import std.collection.ArrayList

public enum VisitResult {
    | CONTINUE
    | SKIP
    | STOP
}

public type VisitExprActionFunc = (Expression) -> VisitResult

public interface Iterator {
    static func Iterate(expr: Expression): ArrayList<BlockGroup>
    static func Iterate(blockGroup: BlockGroup): ArrayList<Block>
    static func Iterate(block: Block): ArrayList<Expression>
}

private let SIMPLE_ITERATOR: SimpleIterator = SimpleIterator()
private let NOOP_EXPR_POST: VisitExprActionFunc = { _: Expression => VisitResult.CONTINUE }

public class SimpleIterator <: Iterator {
    public static func Iterate(expr: Expression): ArrayList<BlockGroup> {
        return expr.GetBlockGroups()
    }

    public static func Iterate(blockGroup: BlockGroup): ArrayList<Block> {
        return blockGroup.GetBlocks()
    }

    public static func Iterate(block: Block): ArrayList<Expression> {
        return block.GetExpressions()
    }
}

// Borrowed lists are valid only while the caller has exclusive traversal
// access: neither callbacks nor another worker may change their membership.
internal class ReadOnlyIterator <: Iterator {
    private static func BorrowNonEmpty<T>(children: ArrayList<T>): ArrayList<T> {
        return if (children.isEmpty()) { ArrayList<T>(0) } else { children }
    }

    public static func Iterate(expr: Expression): ArrayList<BlockGroup> {
        if (let Some(groups) <- expr.GetBlockGroupsRef()) { return BorrowNonEmpty(groups) }
        return ArrayList<BlockGroup>(0)
    }

    public static func Iterate(blockGroup: BlockGroup): ArrayList<Block> {
        return BorrowNonEmpty(blockGroup.GetBlocksRef())
    }

    public static func Iterate(block: Block): ArrayList<Expression> {
        return BorrowNonEmpty(block.GetExpressionsRef())
    }
}

// The built-in policies never need a child list for a leaf. Other policies
// may supply synthetic children, even for an expression without groups.
private func IsTraversalLeaf<I>(iterator: I, expr: Expression): Bool where I <: Iterator {
    return (iterator is SimpleIterator || iterator is ReadOnlyIterator) && expr.GetNumOfBlockGroups() == 0
}

private func CheckBorrowedSize<I>(iterator: I, before: Int64, after: Int64): Unit where I <: Iterator {
    if (iterator is ReadOnlyIterator && before != after) {
        throw IllegalStateException("ReadOnlyVisit callback changed list membership")
    }
}

public func Walk<I>(iterator: I, expr: Expression, pre: VisitExprActionFunc,
    post: VisitExprActionFunc): VisitResult where I <: Iterator {
    match (pre(expr)) {
        case VisitResult.SKIP => return VisitResult.SKIP
        case VisitResult.STOP => return VisitResult.STOP
        case VisitResult.CONTINUE => ()
    }
    if (IsTraversalLeaf(iterator, expr)) { return post(expr) }
    let blockGroupList = I.Iterate(expr)
    let groupCount = blockGroupList.size
    for (blockGroupIdx in 0..groupCount) {
        let blockGroup = blockGroupList[blockGroupIdx]
        let blockList = I.Iterate(blockGroup)
        let blockCount = blockList.size
        for (blockIdx in 0..blockCount) {
            let block = blockList[blockIdx]
            let innerExprList = I.Iterate(block)
            let exprCount = innerExprList.size
            for (innerExprIdx in 0..exprCount) {
                let innerExpr = innerExprList[innerExprIdx]
                let result = Walk(iterator, innerExpr, pre, post)
                CheckBorrowedSize(iterator, exprCount, innerExprList.size)
                CheckBorrowedSize(iterator, blockCount, blockList.size)
                CheckBorrowedSize(iterator, groupCount, blockGroupList.size)
                if (let VisitResult.STOP <- result) {
                    return VisitResult.STOP
                }
            }
        }
    }
    return post(expr)
}

public class Visitor {
    private static let readOnlyIterator = ReadOnlyIterator()

    internal static func ReadOnlyVisit(root: Function, pre: VisitExprActionFunc): Unit {
        Visit(readOnlyIterator, root, pre)
    }

    public static func Visit<I>(iterator: I, root: Expression, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit where I <: Iterator {
        let _ = Walk(iterator, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: Expression,
        pre: VisitExprActionFunc): Unit where I <: Iterator {
        let _ = Walk(iterator, root, pre, NOOP_EXPR_POST)
    }

    public static func Visit<I>(iterator: I, root: Block,
        pre: VisitExprActionFunc): Unit where I <: Iterator {
        let childList = I.Iterate(root)
        let count = childList.size
        for (childIdx in 0..count) {
            let child = childList[childIdx]
            Visit(iterator, child, pre)
            CheckBorrowedSize(iterator, count, childList.size)
        }
    }

    public static func Visit<I>(iterator: I, root: Block, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit where I <: Iterator {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre, post)
        }
    }

    public static func Visit<I>(iterator: I, root: BlockGroup,
        pre: VisitExprActionFunc): Unit where I <: Iterator {
        let childList = I.Iterate(root)
        let count = childList.size
        for (childIdx in 0..count) {
            let child = childList[childIdx]
            Visit(iterator, child, pre)
            CheckBorrowedSize(iterator, count, childList.size)
        }
    }

    public static func Visit<I>(iterator: I, root: BlockGroup, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit where I <: Iterator {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre, post)
        }
    }

    public static func Visit(root: Function, pre: VisitExprActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I>(iterator: I, root: Function,
        pre: VisitExprActionFunc): Unit where I <: Iterator {
        if (let Some(body) <- root.GetBody()) {
            Visit(iterator, body, pre)
        }
    }

    public static func Visit(root: Function, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: Function, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit where I <: Iterator {
        if (let Some(body) <- root.GetBody()) {
            Visit(iterator, body, pre, post)
        }
    }

}

package cjcj::chir

import std.collection.ArrayList
import cjcj::utils.DynamicCast

public enum VisitResult {
    | CONTINUE
    | SKIP
    | STOP
}

public type VisitExprActionFunc = (Expression) -> VisitResult
public type VisitBlockActionFunc = (Block) -> VisitResult
public type VisitBlockGroupActionFunc = (BlockGroup) -> VisitResult

public interface Iterator {
    static func Iterate(expr: Expression): ArrayList<BlockGroup>
    static func Iterate(blockGroup: BlockGroup): ArrayList<Block>
    static func Iterate(block: Block): ArrayList<Expression>
}

private let SIMPLE_ITERATOR: SimpleIterator = SimpleIterator()
private let NOOP_EXPR_POST: VisitExprActionFunc = { _: Expression => VisitResult.CONTINUE }
private let NOOP_BLOCK_POST: VisitBlockActionFunc = { _: Block => VisitResult.CONTINUE }
private let NOOP_BLOCKGROUP_POST: VisitBlockGroupActionFunc = { _: BlockGroup => VisitResult.CONTINUE }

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

public func Walk(expr: Expression, pre: VisitBlockGroupActionFunc,
    post: VisitBlockGroupActionFunc): VisitResult {
    return Walk(SIMPLE_ITERATOR, expr, pre, post)
}

public func Walk<I>(iterator: I, expr: Expression, pre: VisitBlockGroupActionFunc,
    post: VisitBlockGroupActionFunc): VisitResult where I <: Iterator {
    if (IsTraversalLeaf(iterator, expr)) { return VisitResult.CONTINUE }
    let blockGroupList = I.Iterate(expr)
    for (blockGroupIdx in 0..blockGroupList.size) {
        let blockGroup = blockGroupList[blockGroupIdx]
        match (pre(blockGroup)) {
            case VisitResult.SKIP => continue
            case VisitResult.STOP => return VisitResult.STOP
            case VisitResult.CONTINUE => ()
        }
        let blockList = I.Iterate(blockGroup)
        for (blockIdx in 0..blockList.size) {
            let block = blockList[blockIdx]
            let innerExprList = I.Iterate(block)
            for (innerExprIdx in 0..innerExprList.size) {
                let innerExpr = innerExprList[innerExprIdx]
                if (let VisitResult.STOP <- Walk(iterator, innerExpr, pre, post)) {
                    return VisitResult.STOP
                }
            }
        }
        if (let VisitResult.STOP <- post(blockGroup)) {
            return VisitResult.STOP
        }
    }
    return VisitResult.CONTINUE
}

public func Walk(expr: Expression, pre: VisitBlockActionFunc,
    post: VisitBlockActionFunc): VisitResult {
    return Walk(SIMPLE_ITERATOR, expr, pre, post)
}

public func Walk<I>(iterator: I, expr: Expression, pre: VisitBlockActionFunc,
    post: VisitBlockActionFunc): VisitResult where I <: Iterator {
    if (IsTraversalLeaf(iterator, expr)) { return VisitResult.CONTINUE }
    let blockGroupList = I.Iterate(expr)
    for (blockGroupIdx in 0..blockGroupList.size) {
        let blockGroup = blockGroupList[blockGroupIdx]
        let blockList = I.Iterate(blockGroup)
        for (blockIdx in 0..blockList.size) {
            let block = blockList[blockIdx]
            match (pre(block)) {
                case VisitResult.SKIP => continue
                case VisitResult.STOP => return VisitResult.STOP
                case VisitResult.CONTINUE => ()
            }
            let innerExprList = I.Iterate(block)
            for (innerExprIdx in 0..innerExprList.size) {
                let innerExpr = innerExprList[innerExprIdx]
                if (let VisitResult.STOP <- Walk(iterator, innerExpr, pre, post)) {
                    return VisitResult.STOP
                }
            }
            if (let VisitResult.STOP <- post(block)) {
                return VisitResult.STOP
            }
        }
    }
    return VisitResult.CONTINUE
}

public func Walk(expr: Expression, pre: VisitExprActionFunc,
    post: VisitExprActionFunc): VisitResult {
    return Walk(SIMPLE_ITERATOR, expr, pre, post)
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

    public static func Visit(root: Expression, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: Expression, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit where I <: Iterator {
        let _ = Walk(iterator, root, pre, post)
    }

    public static func Visit(root: Expression, pre: VisitBlockActionFunc,
        post: VisitBlockActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: Expression, pre: VisitBlockActionFunc,
        post: VisitBlockActionFunc): Unit where I <: Iterator {
        let _ = Walk(iterator, root, pre, post)
    }

    public static func Visit(root: Expression, pre: VisitBlockGroupActionFunc,
        post: VisitBlockGroupActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: Expression, pre: VisitBlockGroupActionFunc,
        post: VisitBlockGroupActionFunc): Unit where I <: Iterator {
        let _ = Walk(iterator, root, pre, post)
    }

    public static func Visit(root: Expression, pre: VisitExprActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I>(iterator: I, root: Expression,
        pre: VisitExprActionFunc): Unit where I <: Iterator {
        let _ = Walk(iterator, root, pre, NOOP_EXPR_POST)
    }

    public static func Visit(root: Expression, pre: VisitBlockActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I>(iterator: I, root: Expression,
        pre: VisitBlockActionFunc): Unit where I <: Iterator {
        let _ = Walk(iterator, root, pre, NOOP_BLOCK_POST)
    }

    public static func Visit(root: Expression, pre: VisitBlockGroupActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I>(iterator: I, root: Expression,
        pre: VisitBlockGroupActionFunc): Unit where I <: Iterator {
        let _ = Walk(iterator, root, pre, NOOP_BLOCKGROUP_POST)
    }

    public static func Visit<T>(root: Expression, pre: (T) -> VisitResult): Unit where T <: Expression {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I, T>(iterator: I, root: Expression,
        pre: (T) -> VisitResult): Unit where I <: Iterator, T <: Expression {
        let wrapperPre = { child: Expression =>
            if (let Some(argTy) <- DynamicCast<T>(child)) {
                return pre(argTy)
            }
            return VisitResult.CONTINUE
        }
        let _ = Walk(iterator, root, wrapperPre, NOOP_EXPR_POST)
    }

    public static func Visit<T>(root: Expression, pre: (T) -> VisitResult,
        post: (T) -> VisitResult): Unit where T <: Expression {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I, T>(iterator: I, root: Expression, pre: (T) -> VisitResult,
        post: (T) -> VisitResult): Unit where I <: Iterator, T <: Expression {
        let wrapperPre = { child: Expression =>
            if (let Some(argTy) <- DynamicCast<T>(child)) {
                return pre(argTy)
            }
            return VisitResult.CONTINUE
        }
        let wrapperPost = { child: Expression =>
            if (let Some(argTy) <- DynamicCast<T>(child)) {
                return post(argTy)
            }
            return VisitResult.CONTINUE
        }
        let _ = Walk(iterator, root, wrapperPre, wrapperPost)
    }

    public static func Visit(root: Block, pre: VisitExprActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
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

    public static func Visit(root: Block, pre: VisitBlockActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I>(iterator: I, root: Block,
        pre: VisitBlockActionFunc): Unit where I <: Iterator {
        match (pre(root)) {
            case VisitResult.SKIP => return
            case VisitResult.STOP => return
            case VisitResult.CONTINUE => ()
        }
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre)
        }
    }

    public static func Visit(root: Block, pre: VisitBlockGroupActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I>(iterator: I, root: Block,
        pre: VisitBlockGroupActionFunc): Unit where I <: Iterator {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre)
        }
    }

    public static func Visit<T>(root: Block, pre: (T) -> VisitResult): Unit where T <: Expression {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I, T>(iterator: I, root: Block,
        pre: (T) -> VisitResult): Unit where I <: Iterator, T <: Expression {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre)
        }
    }

    public static func Visit(root: Block, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: Block, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit where I <: Iterator {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre, post)
        }
    }

    public static func Visit(root: Block, pre: VisitBlockActionFunc,
        post: VisitBlockActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: Block, pre: VisitBlockActionFunc,
        post: VisitBlockActionFunc): Unit where I <: Iterator {
        match (pre(root)) {
            case VisitResult.SKIP => return
            case VisitResult.STOP => return
            case VisitResult.CONTINUE => ()
        }
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre, post)
        }
        let _ = post(root)
    }

    public static func Visit(root: Block, pre: VisitBlockGroupActionFunc,
        post: VisitBlockGroupActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: Block, pre: VisitBlockGroupActionFunc,
        post: VisitBlockGroupActionFunc): Unit where I <: Iterator {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre, post)
        }
    }

    public static func Visit<T>(root: Block, pre: (T) -> VisitResult,
        post: (T) -> VisitResult): Unit where T <: Expression {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I, T>(iterator: I, root: Block, pre: (T) -> VisitResult,
        post: (T) -> VisitResult): Unit where I <: Iterator, T <: Expression {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre, post)
        }
    }

    public static func Visit(root: BlockGroup, pre: VisitExprActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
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

    public static func Visit(root: BlockGroup, pre: VisitBlockActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I>(iterator: I, root: BlockGroup,
        pre: VisitBlockActionFunc): Unit where I <: Iterator {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre)
        }
    }

    public static func Visit(root: BlockGroup, pre: VisitBlockGroupActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I>(iterator: I, root: BlockGroup,
        pre: VisitBlockGroupActionFunc): Unit where I <: Iterator {
        match (pre(root)) {
            case VisitResult.SKIP => return
            case VisitResult.STOP => return
            case VisitResult.CONTINUE => ()
        }
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre)
        }
    }

    public static func Visit<T>(root: BlockGroup, pre: (T) -> VisitResult): Unit where T <: Expression {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I, T>(iterator: I, root: BlockGroup,
        pre: (T) -> VisitResult): Unit where I <: Iterator, T <: Expression {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre)
        }
    }

    public static func Visit(root: BlockGroup, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: BlockGroup, pre: VisitExprActionFunc,
        post: VisitExprActionFunc): Unit where I <: Iterator {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre, post)
        }
    }

    public static func Visit(root: BlockGroup, pre: VisitBlockActionFunc,
        post: VisitBlockActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: BlockGroup, pre: VisitBlockActionFunc,
        post: VisitBlockActionFunc): Unit where I <: Iterator {
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre, post)
        }
    }

    public static func Visit(root: BlockGroup, pre: VisitBlockGroupActionFunc,
        post: VisitBlockGroupActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: BlockGroup, pre: VisitBlockGroupActionFunc,
        post: VisitBlockGroupActionFunc): Unit where I <: Iterator {
        match (pre(root)) {
            case VisitResult.SKIP => return
            case VisitResult.STOP => return
            case VisitResult.CONTINUE => ()
        }
        let childList = I.Iterate(root)
        for (childIdx in 0..childList.size) {
            let child = childList[childIdx]
            Visit(iterator, child, pre, post)
        }
        let _ = post(root)
    }

    public static func Visit<T>(root: BlockGroup, pre: (T) -> VisitResult,
        post: (T) -> VisitResult): Unit where T <: Expression {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I, T>(iterator: I, root: BlockGroup, pre: (T) -> VisitResult,
        post: (T) -> VisitResult): Unit where I <: Iterator, T <: Expression {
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

    public static func Visit(root: Function, pre: VisitBlockActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I>(iterator: I, root: Function,
        pre: VisitBlockActionFunc): Unit where I <: Iterator {
        if (let Some(body) <- root.GetBody()) {
            Visit(iterator, body, pre)
        }
    }

    public static func Visit(root: Function, pre: VisitBlockGroupActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I>(iterator: I, root: Function,
        pre: VisitBlockGroupActionFunc): Unit where I <: Iterator {
        if (let Some(body) <- root.GetBody()) {
            Visit(iterator, body, pre)
        }
    }

    public static func Visit<T>(root: Function, pre: (T) -> VisitResult): Unit where T <: Expression {
        Visit(SIMPLE_ITERATOR, root, pre)
    }

    public static func Visit<I, T>(iterator: I, root: Function,
        pre: (T) -> VisitResult): Unit where I <: Iterator, T <: Expression {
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

    public static func Visit(root: Function, pre: VisitBlockActionFunc,
        post: VisitBlockActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: Function, pre: VisitBlockActionFunc,
        post: VisitBlockActionFunc): Unit where I <: Iterator {
        if (let Some(body) <- root.GetBody()) {
            Visit(iterator, body, pre, post)
        }
    }

    public static func Visit(root: Function, pre: VisitBlockGroupActionFunc,
        post: VisitBlockGroupActionFunc): Unit {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I>(iterator: I, root: Function, pre: VisitBlockGroupActionFunc,
        post: VisitBlockGroupActionFunc): Unit where I <: Iterator {
        if (let Some(body) <- root.GetBody()) {
            Visit(iterator, body, pre, post)
        }
    }

    public static func Visit<T>(root: Function, pre: (T) -> VisitResult,
        post: (T) -> VisitResult): Unit where T <: Expression {
        Visit(SIMPLE_ITERATOR, root, pre, post)
    }

    public static func Visit<I, T>(iterator: I, root: Function, pre: (T) -> VisitResult,
        post: (T) -> VisitResult): Unit where I <: Iterator, T <: Expression {
        if (let Some(body) <- root.GetBody()) {
            Visit(iterator, body, pre, post)
        }
    }
}

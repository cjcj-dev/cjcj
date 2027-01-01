package cjcj::sema.NativeFFI.ObjC

import std.collection.ArrayList

public interface Handler<ContextT> {
    func Handle(ctx: ContextT): Unit {
        HandleImpl(ctx)
    }

    func HandleImpl(ctx: ContextT): Unit
}

public class ChainedHandlers<ContextT> {
    private let handlers: ArrayList<(ContextT) -> Unit>

    // Mirrors the first one-element tuple constructed by HandlerFactory::Start.
    public init(handler: Handler<ContextT>) {
        handlers = ArrayList<(ContextT) -> Unit>()
        handlers.add({ctx: ContextT => handler.Handle(ctx)})
    }

    private init(handlers: ArrayList<(ContextT) -> Unit>) {
        this.handlers = handlers
    }

    // Preserve handler order without mutating the source chain.
    public func Use(nextHandler: Handler<ContextT>): ChainedHandlers<ContextT> {
        let nextHandlers = ArrayList<(ContextT) -> Unit>()
        for (handler in handlers) {
            nextHandlers.add(handler)
        }
        nextHandlers.add({ctx: ContextT => nextHandler.Handle(ctx)})
        return ChainedHandlers<ContextT>(nextHandlers)
    }

    // Registration callers must append handlers in the exact order anchored at
    public func Handle(ctx: ContextT): Unit {
        for (handler in handlers) {
            handler(ctx)
        }
    }
}

// ContextT is a method parameter because Cangjie forbids a static member from depending on its
// enclosing class's type parameter; the resulting Start call still infers the same context type.
public class HandlerFactory {
    public static func Start<ContextT>(firstHandler: Handler<ContextT>): ChainedHandlers<ContextT> {
        return ChainedHandlers<ContextT>(firstHandler)
    }
}

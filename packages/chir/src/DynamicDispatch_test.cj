package cjcj::chir

import std.collection.*
import std.core.Box as CoreBox
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::utils.OverflowStrategy

@Test
public class DynamicDispatchTest {
    private func MakePackage(kind: ExprKind): (CHIRBuilder, Package, Expression, Function) {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("dispatch")
        let method = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([context.GetInt64Ty()]),
            context.GetInt64Ty()), "method", srcCodeIdentifier: "method", packageName: "dispatch")
        let host = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy()),
            "host", srcCodeIdentifier: "host", packageName: "dispatch")
        let body = builder.CreateBlockGroup(host)
        host.InitBody(body)
        pkg.SetPackageLiteralInitFunc(host)
        let block = builder.CreateBlock(body)
        body.SetEntryBlock(block)
        let normal = builder.CreateBlock(body)
        let error = builder.CreateBlock(body)
        body.AddBlock(normal)
        body.AddBlock(error)
        normal.AppendExpression(builder.CreateExit(None, normal))
        error.AppendExpression(builder.CreateExit(None, error))
        let object = builder.CreateConstant(context.GetInt64Ty(), IntLiteral(17), block)
        block.AppendExpression(object)
        let isStatic = kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
        var caller = object.GetResult().getOrThrow()
        if (isStatic) {
            let rtti = builder.CreateGetRTTIStatic(context.GetUnitTy(), context.GetInt64Ty(), block)
            block.AppendExpression(rtti)
            caller = rtti.GetResult().getOrThrow()
        }
        let call = InvokeCallContext(method, caller,
            FuncCallContext(thisType: Some(context.GetInt64Ty())), overflowStrategy: OverflowStrategy.WRAPPING)
        let invoke: Expression = match (kind) {
            case ExprKind.INVOKE => builder.CreateInvoke(context.GetInt64Ty(), call, block)
            case ExprKind.INVOKESTATIC => builder.CreateInvokeStatic(context.GetInt64Ty(), call, block)
            case ExprKind.TRY_INVOKE =>
                builder.CreateTryInvoke(context.GetInt64Ty(), call, normal, error, block)
            case _ => builder.CreateTryInvokeStatic(context.GetInt64Ty(), call, normal, error, block)
        }
        block.AppendExpression(invoke)
        if (kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC) {
            block.AppendExpression(builder.CreateExit(None, block))
        }
        return (builder, pkg, invoke, method)
    }

    private func CheckSignature(expr: Expression, expected: Function): Unit {
        // Nonfatal assertions expose the actual product result even if an earlier check fails.
        if (let Some(dispatch) <- (expr as DynamicDispatch)) {
            @Expect(dispatch.GetCallee() == expected, true)
            @Expect(dispatch.GetMethodType() == expected.GetFuncType().getOrThrow(), true)
            @Expect(dispatch.GetMethodName(), "&" + expected.GetSrcCodeIdentifier())
            @Expect(dispatch.GetGenericTypeParams().size, expected.GetGenericTypeParams().size)
            println("DISPATCH_RESULT kind=${expr.GetExprKindName()} type=${dispatch.GetMethodType().ToString()} name=${dispatch.GetMethodName()}")
        } else {
            let dispatch = (expr as DynamicDispatchWithException).getOrThrow()
            @Expect(dispatch.GetCallee() == expected, true)
            @Expect(dispatch.GetMethodType() == expected.GetFuncType().getOrThrow(), true)
            @Expect(dispatch.GetMethodName(), "&" + expected.GetSrcCodeIdentifier())
            @Expect(dispatch.GetGenericTypeParams().size, expected.GetGenericTypeParams().size)
            println("DISPATCH_RESULT kind=${expr.GetExprKindName()} type=${dispatch.GetMethodType().ToString()} name=${dispatch.GetMethodName()}")
        }
    }

    private func CalleeReplacement(kind: ExprKind): Unit {
        let (builder, _, invoke, _) = MakePackage(kind)
        let context = builder.context
        let replacement = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([context.GetBoolTy()]),
            context.GetBoolTy()), "replacement", srcCodeIdentifier: "replacement",
            genericTypeParams: ArrayList<GenericType>([context.GetGenericTy("T")]))
        invoke.ReplaceOperand(0, replacement)
        CheckSignature(invoke, replacement)
        let clone = invoke.Clone(builder, invoke.GetParentBlock().getOrThrow())
        CheckSignature(clone, replacement)
    }

    // Wire text captured from the legacy writer at 37db7339a7.
    private func LegacyText(kind: ExprKind): String {
        return match (kind) {
            case ExprKind.INVOKE => #"CHIR-TEXT	4-CR01
package|dispatch|0||75187
function|75186|@method|method||dispatch|0|func\p0\p0\pbuiltin\\p4\pbuiltin\\\\p4||||||||\p0\p0\p0\p0\p0\p|none\p|\p0\p0\p0\p0\p0\p|||||linkType: external|0
function|75187|@host|host||dispatch|0|func\p0\p0\pbuiltin\\p16\p||75188||||||\p0\p0\p0\p0\p0\p|none\p|\p0\p0\p0\p0\p0\p|||||linkType: external|0
blockGroup|75188|0|75187||75189|75189\c75190\c75191|\p0\p0\p0\p0\p0\p||
block|75189|75188|#0||\p0\p0\p0\p0\p0\p|||
expression|75195|75189|0|56|75196|%0|builtin\p4|75194||2\p17|\p0\p0\p0\p0\p0\p|||||0|\p0\p0\p0\p0\p0\p||||
expression|75197|75189|1|62|75198|%1|builtin\p4|75186\c75196|||\p0\p0\p0\p0\p0\p|||||0|\p0\p0\p0\p0\p0\p||||invoke\p\pbuiltin\\p4\p1\p
expression|75199|75189|2|4|||||||\p0\p0\p0\p0\p0\p||||||||||
block|75190|75188|#1||\p0\p0\p0\p0\p0\p|||
expression|75192|75190|0|4|||||||\p0\p0\p0\p0\p0\p||||||||||
block|75191|75188|#2||\p0\p0\p0\p0\p0\p|||
expression|75193|75191|0|4|||||||\p0\p0\p0\p0\p0\p||||||||||"#
            case ExprKind.INVOKESTATIC => #"CHIR-TEXT	4-CR01
package|dispatch|0||75215
function|75214|@method|method||dispatch|0|func\p0\p0\pbuiltin\\p4\pbuiltin\\\\p4||||||||\p0\p0\p0\p0\p0\p|none\p|\p0\p0\p0\p0\p0\p|||||linkType: external|0
function|75215|@host|host||dispatch|0|func\p0\p0\pbuiltin\\p16\p||75216||||||\p0\p0\p0\p0\p0\p|none\p|\p0\p0\p0\p0\p0\p|||||linkType: external|0
blockGroup|75216|0|75215||75217|75217\c75218\c75219|\p0\p0\p0\p0\p0\p||
block|75217|75216|#0||\p0\p0\p0\p0\p0\p|||
expression|75223|75217|0|56|75224|%0|builtin\p4|75222||2\p17|\p0\p0\p0\p0\p0\p|||||0|\p0\p0\p0\p0\p0\p||||
expression|75225|75217|1|82|75226|%1|builtin\p16||||\p0\p0\p0\p0\p0\p|||||0|\p0\p0\p0\p0\p0\p||||rttiStatic\pbuiltin\\p4
expression|75227|75217|2|63|75228|%2|builtin\p4|75214\c75226|||\p0\p0\p0\p0\p0\p|||||0|\p0\p0\p0\p0\p0\p||||invoke\p\pbuiltin\\p4\p1\p
expression|75229|75217|3|4|||||||\p0\p0\p0\p0\p0\p||||||||||
block|75218|75216|#1||\p0\p0\p0\p0\p0\p|||
expression|75220|75218|0|4|||||||\p0\p0\p0\p0\p0\p||||||||||
block|75219|75216|#2||\p0\p0\p0\p0\p0\p|||
expression|75221|75219|0|4|||||||\p0\p0\p0\p0\p0\p||||||||||"#
            case ExprKind.TRY_INVOKE => #"CHIR-TEXT	4-CR01
package|dispatch|0||75247
function|75246|@method|method||dispatch|0|func\p0\p0\pbuiltin\\p4\pbuiltin\\\\p4||||||||\p0\p0\p0\p0\p0\p|none\p|\p0\p0\p0\p0\p0\p|||||linkType: external|0
function|75247|@host|host||dispatch|0|func\p0\p0\pbuiltin\\p16\p||75248||||||\p0\p0\p0\p0\p0\p|none\p|\p0\p0\p0\p0\p0\p|||||linkType: external|0
blockGroup|75248|0|75247||75249|75249\c75250\c75251|\p0\p0\p0\p0\p0\p||
block|75249|75248|#0||\p0\p0\p0\p0\p0\p|||
expression|75255|75249|0|56|75256|%0|builtin\p4|75254||2\p17|\p0\p0\p0\p0\p0\p|||||0|\p0\p0\p0\p0\p0\p||||
expression|75257|75249|1|6|75258|%1|builtin\p4|75246\c75256|75250\c75251||\p0\p0\p0\p0\p0\p|||||0|\p0\p0\p0\p0\p0\p||||invoke\p\pbuiltin\\p4\p1\p
block|75250|75248|#1||\p0\p0\p0\p0\p0\p||75249|
expression|75252|75250|0|4|||||||\p0\p0\p0\p0\p0\p||||||||||
block|75251|75248|#2||\p0\p0\p0\p0\p0\p||75249|
expression|75253|75251|0|4|||||||\p0\p0\p0\p0\p0\p||||||||||"#
            case ExprKind.TRY_INVOKESTATIC => #"CHIR-TEXT	4-CR01
package|dispatch|0||75273
function|75272|@method|method||dispatch|0|func\p0\p0\pbuiltin\\p4\pbuiltin\\\\p4||||||||\p0\p0\p0\p0\p0\p|none\p|\p0\p0\p0\p0\p0\p|||||linkType: external|0
function|75273|@host|host||dispatch|0|func\p0\p0\pbuiltin\\p16\p||75274||||||\p0\p0\p0\p0\p0\p|none\p|\p0\p0\p0\p0\p0\p|||||linkType: external|0
blockGroup|75274|0|75273||75275|75275\c75276\c75277|\p0\p0\p0\p0\p0\p||
block|75275|75274|#0||\p0\p0\p0\p0\p0\p|||
expression|75281|75275|0|56|75282|%0|builtin\p4|75280||2\p17|\p0\p0\p0\p0\p0\p|||||0|\p0\p0\p0\p0\p0\p||||
expression|75283|75275|1|82|75284|%1|builtin\p16||||\p0\p0\p0\p0\p0\p|||||0|\p0\p0\p0\p0\p0\p||||rttiStatic\pbuiltin\\p4
expression|75285|75275|2|7|75286|%2|builtin\p4|75272\c75284|75276\c75277||\p0\p0\p0\p0\p0\p|||||0|\p0\p0\p0\p0\p0\p||||invoke\p\pbuiltin\\p4\p1\p
block|75276|75274|#1||\p0\p0\p0\p0\p0\p||75275|
expression|75278|75276|0|4|||||||\p0\p0\p0\p0\p0\p||||||||||
block|75277|75274|#2||\p0\p0\p0\p0\p0\p||75275|
expression|75279|75277|0|4|||||||\p0\p0\p0\p0\p0\p||||||||||"#
            case _ => throw IllegalArgumentException("expected a dynamic dispatch kind")
        }
    }

    private func RoundTrip(kind: ExprKind, binary: Bool): Unit {
        let (_, pkg, invoke, method) = MakePackage(kind)
        CheckSignature(invoke, method)
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        if (binary) {
            let filename = "dispatch-${ExprKindName(kind)}.chir"
            let wire = ArenaPhase5BWirePackage(BuildArenaPhase5BPackage(pkg))
            ChirArenaSerializer.Serialize(wire, filename)
            let phase = CoreBox<ToCHIRPhase>(ToCHIRPhase.RAW)
            @Expect(CHIRDeserializer.Deserialize(filename, builder, phase), true)
        } else {
            CHIRDeserializerImpl(builder).DeserializePackage(LegacyText(kind))
        }
        let restored = context.GetCurPackage().getOrThrow()
        let host = restored.TryGetGlobalFunc(GLOBAL_VALUE_PREFIX + "host").getOrThrow()
        let restoredMethod = restored.TryGetGlobalFunc(GLOBAL_VALUE_PREFIX + "method").getOrThrow()
        var observed: Int64 = 0
        let entry = host.GetEntryBlock()
        @Expect(host.GetBody().isSome(), true)
        @Expect(entry.isSome(), true)
        println("DISPATCH_ENTRY kind=${ExprKindName(kind)} body=${host.GetBody().isSome()} entry=${entry.isSome()}")
        if (let Some(block) <- entry) {
            for (expr in block.GetExpressions()) {
                if (expr.GetExprKind() == kind) {
                    observed++
                    CheckSignature(expr, restoredMethod)
                }
            }
        }
        @Expect(observed, 1)
        println("DISPATCH_ROUNDTRIP kind=${ExprKindName(kind)} binary=${binary} observed=${observed}")
    }


    @TestCase public func InvokeCallee(): Unit { CalleeReplacement(ExprKind.INVOKE) }
    @TestCase public func InvokeStaticCallee(): Unit { CalleeReplacement(ExprKind.INVOKESTATIC) }
    @TestCase public func InvokeExceptionCallee(): Unit { CalleeReplacement(ExprKind.TRY_INVOKE) }
    @TestCase public func InvokeStaticExceptionCallee(): Unit { CalleeReplacement(ExprKind.TRY_INVOKESTATIC) }
    @TestCase public func InvokeBinary(): Unit { RoundTrip(ExprKind.INVOKE, true) }
    @TestCase public func InvokeStaticBinary(): Unit { RoundTrip(ExprKind.INVOKESTATIC, true) }
    @TestCase public func InvokeExceptionBinary(): Unit { RoundTrip(ExprKind.TRY_INVOKE, true) }
    @TestCase public func InvokeStaticExceptionBinary(): Unit { RoundTrip(ExprKind.TRY_INVOKESTATIC, true) }
    @TestCase public func InvokeText(): Unit { RoundTrip(ExprKind.INVOKE, false) }
    @TestCase public func InvokeStaticText(): Unit { RoundTrip(ExprKind.INVOKESTATIC, false) }
    @TestCase public func InvokeExceptionText(): Unit { RoundTrip(ExprKind.TRY_INVOKE, false) }
    @TestCase public func InvokeStaticExceptionText(): Unit { RoundTrip(ExprKind.TRY_INVOKESTATIC, false) }
}

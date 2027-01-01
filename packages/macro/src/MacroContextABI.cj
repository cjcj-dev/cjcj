package cjcj::macro_pkg

import std.collection.*
import std.sync.Mutex
import cjcj::basic.{DiagCategory, DiagEngineErrorCode}
import cjcj::lex.{Len, Lexer as RealLexer}
import cjcj::parse.ScopeKind as ParsedScopeKind
import cjcj::utils.{CJC_ASSERT, TriggerPointSetter}

private enum ParseKind {
    | EXPR
    | DECL
    | PROGRAM
    | PATTERN
}

private let INVALID_POSITION_MSG = "There is a token with invalid position in the input.\n"

@C
public struct ParseRes {
    let node: CPointer<UInt8>
    let eMsg: CString

    public init(node: CPointer<UInt8>, eMsg: CString) {
        this.node = node
        this.eMsg = eMsg
    }
}

private func GetMacroOptions(fptr: CPointer<Unit>): CompilerGlobalOptions {
    if (!fptr.isNull()) {
        let call = lookupMacroCtx(fptr)
        call.usedContext = true
        return call.ci.getOrThrow().GetGlobalOptions()
    }
    // Like ParserImpl::IsLocalModeEnabled, allow local syntax in context-free std.ast parsing.
    let opts = CompilerGlobalOptions()
    opts.enableLocalMode = true
    return opts
}

@When[os == "Windows"]
private let crtMallocLock = Mutex()
@When[os == "Windows"]
private var cachedCrtMalloc = CPointer<Unit>()
@When[os == "Windows"]
private var cachedCrtFree = CPointer<Unit>()

// Buffers returned across the Windows host-dispatch ABI to libcangjie-std-ast.dll
// are freed by std.ast via unwrapped msvcrt.dll!free(). Allocate them directly
// from msvcrt.dll!malloc so they match even when cjcj-stage1.exe wraps malloc
// with libmimalloc.dll (cjc_mimalloc_win_shim.c).
@When[os == "Windows"]
private func GetWindowsCrtSymbol(symbol: String): CPointer<Unit> {
    var fnPtr = CPointer<Unit>()
    try (dllName = unsafe { LibC.mallocCString("msvcrt.dll") }.asResource(),
        symName = unsafe { LibC.mallocCString(symbol) }.asResource()) {
        var modHandle = unsafe { GetModuleHandleA(dllName.value) }
        if (modHandle.isNull()) {
            modHandle = unsafe { LoadLibraryA(dllName.value) }
        }
        if (!modHandle.isNull()) {
            fnPtr = unsafe { GetProcAddress(modHandle, symName.value) }
        }
    } catch (_: Exception) {
        fnPtr = CPointer<Unit>()
    }
    return fnPtr
}

@When[os == "Windows"]
private func GetWindowsCrtMalloc(): CPointer<Unit> {
    synchronized(crtMallocLock) {
        if (!cachedCrtMalloc.isNull()) {
            return cachedCrtMalloc
        }
        let fnPtr = GetWindowsCrtSymbol("malloc")
        if (!fnPtr.isNull()) {
            cachedCrtMalloc = fnPtr
        }
        return fnPtr
    }
}

@When[os == "Windows"]
private func GetWindowsCrtFree(): CPointer<Unit> {
    synchronized(crtMallocLock) {
        if (!cachedCrtFree.isNull()) {
            return cachedCrtFree
        }
        let fnPtr = GetWindowsCrtSymbol("free")
        if (!fnPtr.isNull()) {
            cachedCrtFree = fnPtr
        }
        return fnPtr
    }
}

@When[os == "Windows"]
public func FreeCrtBytes(ptr: CPointer<Unit>): Unit {
    if (ptr.isNull()) {
        return
    }
    let freePtr = GetWindowsCrtFree()
    if (!freePtr.isNull()) {
        unsafe { CFunc<(CPointer<Unit>) -> Unit>(freePtr)(ptr) }
        return
    }
    unsafe { LibC.free(ptr) }
}

@When[os != "Windows"]
public func FreeCrtBytes(ptr: CPointer<Unit>): Unit {
    if (ptr.isNull()) {
        return
    }
    unsafe { LibC.free(ptr) }
}

@When[os == "Windows"]
internal func AllocCrtBytes(size: Int64): CPointer<UInt8> {
    if (size <= 0) {
        return CPointer<UInt8>()
    }
    let mallocPtr = GetWindowsCrtMalloc()
    if (!mallocPtr.isNull()) {
        let raw = unsafe { CFunc<(UIntNative) -> CPointer<Unit>>(mallocPtr)(UIntNative(size)) }
        return CPointer<UInt8>(raw)
    }
    return unsafe { LibC.malloc<UInt8>(count: size) }
}

@When[os != "Windows"]
internal func AllocCrtBytes(size: Int64): CPointer<UInt8> {
    if (size <= 0) {
        return CPointer<UInt8>()
    }
    return unsafe { LibC.malloc<UInt8>(count: size) }
}

@When[os == "Windows"]
internal func AllocCrtParseRes(): CPointer<ParseRes> {
    let mallocPtr = GetWindowsCrtMalloc()
    if (!mallocPtr.isNull()) {
        let raw = unsafe { CFunc<(UIntNative) -> CPointer<Unit>>(mallocPtr)(UIntNative(sizeOf<ParseRes>())) }
        return CPointer<ParseRes>(raw)
    }
    return unsafe { LibC.malloc<ParseRes>() }
}

@When[os != "Windows"]
internal func AllocCrtParseRes(): CPointer<ParseRes> {
    return unsafe { LibC.malloc<ParseRes>() }
}

private func CloneString(value: String, size: Int64): CString {
    let ret = AllocCrtBytes(size)
    if (ret.isNull()) {
        return CString(ret)
    }
    let bytes = value.toArray()
    var idx: Int64 = 0
    unsafe {
        while (idx < size - 1) {
            ret.write(idx, bytes[idx])
            idx++
        }
        ret.write(size - 1, 0u8)
    }
    return CString(ret)
}

private func ParseWithError(fptr: CPointer<Unit>, oldTokens: ArrayList<Token>, kind: ParseKind,
    scopeKind!: ParsedScopeKind = ParsedScopeKind.UNKNOWN_SCOPE): String {
    let escapePosVec = ArrayList<Position>()
    let formatter = MacroFormatter(oldTokens, escapePosVec, 1)
    let tokenStr = formatter.Produce(hasComment: false)
    let diag = DiagnosticEngine()
    diag.EnableCheckRangeErrorCodeRatherICE()
    let sm = SourceManager()
    let fileID = sm.AddSource("generate by tokens", tokenStr)
    diag.SetSourceManager(sm)
    diag.SetDiagnoseStatus(true)
    if (scopeKind == ParsedScopeKind.UNKNOWN_SCOPE) {
        diag.DisableScopeCheck()
    }
    diag.SetDisableWarning(true)
    let parser = CreateMacroParser(fileID, tokenStr, diag, sm, GetMacroOptions(fptr))
    match (kind) {
        case ParseKind.PROGRAM => let _ = parser.ParseTopLevel()
        case ParseKind.EXPR => let _ = parser.ParseExprLibast()
        case ParseKind.PATTERN => let _ = parser.ParsePattern()
        case ParseKind.DECL => let _ = parser.ParseDecl(scopeKind)
    }
    let (ret, outStr) = diag.GetCategoryDiagnosticsString(DiagCategory.PARSE)
    if (ret != DiagEngineErrorCode.NO_ERRORS) {
        diag.DisableCheckRangeErrorCodeRatherICE()
        return "DiagnEngineError occurs"
    }
    return outStr
}

private func LexWithError(fptr: CPointer<Unit>, code: String): String {
    let diag = DiagnosticEngine()
    diag.EnableCheckRangeErrorCodeRatherICE()
    let sm = SourceManager()
    let fileID = sm.AddSource("generate by tokens", code)
    diag.SetSourceManager(sm)
    diag.SetDiagnoseStatus(true)
    diag.SetDisableWarning(true)
    let lexer = RealLexer(fileID, code, diag, sm)
    lexer.SetEHEnabled(GetMacroOptions(fptr).enableEH)
    let _ = lexer.GetTokens()
    let (ret, outStr) = diag.GetCategoryDiagnosticsString(DiagCategory.LEX)
    if (ret != DiagEngineErrorCode.NO_ERRORS) {
        diag.DisableCheckRangeErrorCodeRatherICE()
        return "DiagnEngineError occurs"
    }
    return outStr
}

private func TryCombineDoubleArrow(macCall: Option<MacroCall>, inputTokens: Array<Token>,
    outputTokens: ArrayList<Token>): Unit {
    var token0 = inputTokens[0]
    var token1 = inputTokens[1]
    if (token0.End().column == token1.Begin().column) {
        if (token0.kind == TokenKind.GE) {
            token0 = Token(TokenKind.GT, ">", token0.Begin(), token0.Begin() + Len(TokenKind.GT))
            token1 = Token(TokenKind.DOUBLE_ARROW, "=>", token0.Begin() + Len(TokenKind.GT), token1.End())
        } else {
            token0 = Token(TokenKind.RSHIFT, ">>", token0.Begin(), token0.Begin() + Len(TokenKind.RSHIFT))
            token1 = Token(TokenKind.DOUBLE_ARROW, "=>", token0.Begin() + Len(TokenKind.RSHIFT), token1.End())
        }
    }
    if (let Some(value) <- macCall) {
        token0 = Token(token0.kind, token0.Value(), value.GetBeginPos(), value.GetEndPos())
        token1 = Token(token1.kind, token1.Value(), value.GetBeginPos(), value.GetEndPos())
    }
    outputTokens.add(token0)
    outputTokens.add(token1)
}

// C++ passes the live MacroCall* through one wrapper invocation
// (MacroEvaluationCJNative.cpp:56-70). The selfhost ABI keeps that lifetime
// while using a native Int64 cell as the stable, non-GC handle carrier.
private let macroCtxLock = Mutex()
private var macroCtxNextId: Int64 = 1
private let macroCtxTable = HashMap<Int64, MacroCall>()

func registerMacroCtx(macCall: MacroCall): (Int64, CPointer<Int64>) {
    let id = synchronized(macroCtxLock) {
        let currentId = macroCtxNextId
        macroCtxNextId++
        macroCtxTable[currentId] = macCall
        currentId
    }
    let handle = unsafe { LibC.malloc<Int64>() }
    if (handle.isNull()) {
        synchronized(macroCtxLock) {
            macroCtxTable.remove(id)
        }
        throw IllegalMemoryException("MacroCall handle allocation failed.")
    }
    unsafe { handle.write(id) }
    return (id, handle)
}

func unregisterMacroCtx(id: Int64, handle: CPointer<Int64>): Unit {
    let macCall = synchronized(macroCtxLock) {
        macroCtxTable.remove(id) ?? throw IllegalStateException("macro context is not registered")
    }
    for (ptr in macCall.recordMacroInfo) {
        if (!ptr.isNull()) {
            unsafe { LibC.free(ptr) }
        }
    }
    macCall.recordMacroInfo.clear()
    unsafe { LibC.free(handle) }
}

func lookupMacroCtx(fptr: CPointer<Unit>): MacroCall {
    let id = unsafe { CPointer<Int64>(fptr).read() }
    return synchronized(macroCtxLock) {
        macroCtxTable.get(id) ?? throw IllegalStateException("macro context is not registered")
    }
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_AST_Lex.
@C
public func CJ_AST_Lex(fptr: CPointer<Unit>, code: CString, codeLen: Int64): CPointer<ParseRes> {
    var result = CPointer<ParseRes>()
    try (iceSetter = TriggerPointSetter(1)) {
        let codeBytes = Array<UInt8>(codeLen, {idx: Int64 => unsafe { code.getChars().read(idx) }})
        let cangjieCode = String.fromUtf8(codeBytes)
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        diag.SetDiagnoseStatus(true)
        diag.SetDisableWarning(true)
        let lexer = RealLexer(cangjieCode, diag, sm, splitAmbi: false)
        let tokens = ArrayList<Token>()
        let macCall: Option<MacroCall> = if (fptr.isNull()) { None } else { Some(lookupMacroCtx(fptr)) }
        if (let Some(call) <- macCall) {
            call.usedContext = true
            lexer.SetEHEnabled(call.ci.getOrThrow().GetGlobalOptions().enableEH)
        }
        while (true) {
            if (lexer.Seeing([TokenKind.GE, TokenKind.GT], skipNewline: false, skipComments: false) ||
                lexer.Seeing([TokenKind.RSHIFT_ASSIGN, TokenKind.GT], skipNewline: false, skipComments: false)) {
                let geToken = lexer.Next()
                let gtToken = lexer.Next()
                TryCombineDoubleArrow(macCall, [geToken, gtToken], tokens)
                continue
            }
            let token = lexer.Next()
            if (let Some(value) <- macCall) {
                var rewritten = Token(token.kind, token.Value(), value.GetBeginPos(), value.GetEndPos())
                rewritten.isSingleQuote = token.isSingleQuote
                if (token.kind == TokenKind.MULTILINE_RAW_STRING) {
                    rewritten.delimiterNum = token.delimiterNum
                }
                tokens.add(rewritten)
            } else {
                tokens.add(token)
            }
            if (token.kind == TokenKind.END) {
                break
            }
        }
        result = AllocCrtParseRes()
        if (!result.isNull()) {
            if (diag.GetErrorCount() != 0) {
                let errMsg = LexWithError(fptr, cangjieCode)
                unsafe {
                    result.write(ParseRes(CPointer<UInt8>(), CloneString(errMsg, errMsg.size + 1)))
                }
            } else {
                unsafe {
                    result.write(ParseRes(TokenSerialization.GetTokensBytesWithHead(tokens),
                        CString(CPointer<UInt8>())))
                }
            }
        }
    } catch (e: Exception) {
        throw e
    }
    return result
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_AST_ParseExpr.
@C
public func CJ_AST_ParseExpr(fptr: CPointer<Unit>, tokensBytes: CPointer<UInt8>,
    tokenCounter: CPointer<Int64>): CPointer<ParseRes> {
    var result = CPointer<ParseRes>()
    try (iceSetter = TriggerPointSetter(1)) {
        let tokens = TokenSerialization.GetTokensFromNativeBuffer(tokensBytes)
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        diag.SetDiagnoseStatus(true)
        diag.DisableScopeCheck()
        diag.SetDisableWarning(true)
        diag.EnableCheckRangeErrorCodeRatherICE()
        let parser = CreateMacroParser(tokens.toArray(), diag, sm, GetMacroOptions(fptr))
        let expr = parser.ParseExprLibast()
        while (parser.Skip(TokenKind.NL) || parser.Skip(TokenKind.SEMI)) {
            ()
        }
        result = AllocCrtParseRes()
        if (!result.isNull()) {
            if (diag.GetErrorCount() != 0) {
                let (ret, _) = diag.GetCategoryDiagnosticsString(DiagCategory.PARSE)
                if (ret != DiagEngineErrorCode.NO_ERRORS) {
                    diag.DisableCheckRangeErrorCodeRatherICE()
                    unsafe {
                        result.write(ParseRes(CPointer<UInt8>(),
                            CloneString(INVALID_POSITION_MSG, INVALID_POSITION_MSG.size + 1)))
                    }
                } else {
                    let errMsg = ParseWithError(fptr, tokens, ParseKind.EXPR)
                    unsafe {
                        result.write(ParseRes(CPointer<UInt8>(), CloneString(errMsg, errMsg.size + 1)))
                    }
                }
            } else {
                if (!tokenCounter.isNull()) {
                    unsafe { tokenCounter.write(parser.GetProcessedTokens()) }
                }
                unsafe { result.write(ParseRes(NodeWriter(expr).ExportNode(), CString(CPointer<UInt8>()))) }
            }
        }
    } catch (e: Exception) {
        throw e
    }
    return result
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_AST_ParsePattern.
@C
public func CJ_AST_ParsePattern(fptr: CPointer<Unit>, tokensBytes: CPointer<UInt8>,
    tokenCounter: CPointer<Int64>): CPointer<ParseRes> {
    var result = CPointer<ParseRes>()
    try (iceSetter = TriggerPointSetter(1)) {
        let tokens = TokenSerialization.GetTokensFromNativeBuffer(tokensBytes)
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        diag.SetDiagnoseStatus(true)
        diag.DisableScopeCheck()
        diag.SetDisableWarning(true)
        diag.EnableCheckRangeErrorCodeRatherICE()
        let parser = CreateMacroParser(tokens.toArray(), diag, sm, GetMacroOptions(fptr))
        let node = parser.ParsePattern()
        result = AllocCrtParseRes()
        if (!result.isNull()) {
            if (diag.GetErrorCount() != 0) {
                let (ret, _) = diag.GetCategoryDiagnosticsString(DiagCategory.PARSE)
                if (ret != DiagEngineErrorCode.NO_ERRORS) {
                    diag.DisableCheckRangeErrorCodeRatherICE()
                    unsafe {
                        result.write(ParseRes(CPointer<UInt8>(),
                            CloneString(INVALID_POSITION_MSG, INVALID_POSITION_MSG.size + 1)))
                    }
                } else {
                    let errMsg = ParseWithError(fptr, tokens, ParseKind.PATTERN)
                    unsafe {
                        result.write(ParseRes(CPointer<UInt8>(), CloneString(errMsg, errMsg.size + 1)))
                    }
                }
            } else {
                if (!tokenCounter.isNull()) {
                    unsafe { tokenCounter.write(parser.GetProcessedTokens()) }
                }
                unsafe { result.write(ParseRes(NodeWriter(node).ExportNode(), CString(CPointer<UInt8>()))) }
            }
        }
    } catch (e: Exception) {
        throw e
    }
    return result
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_AST_ParseType.
@C
public func CJ_AST_ParseType(fptr: CPointer<Unit>, tokensBytes: CPointer<UInt8>,
    tokenCounter: CPointer<Int64>): CPointer<ParseRes> {
    var result = CPointer<ParseRes>()
    try (iceSetter = TriggerPointSetter(1)) {
        let tokens = TokenSerialization.GetTokensFromNativeBuffer(tokensBytes)
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        diag.SetDiagnoseStatus(true)
        diag.DisableScopeCheck()
        diag.SetDisableWarning(true)
        diag.EnableCheckRangeErrorCodeRatherICE()
        let parser = CreateMacroParser(tokens.toArray(), diag, sm, GetMacroOptions(fptr))
        diag.EmitCategoryDiagnostics(DiagCategory.PARSE)
        let node = parser.ParseType()
        result = AllocCrtParseRes()
        if (!result.isNull()) {
            if (diag.GetErrorCount() != 0) {
                unsafe { result.write(ParseRes(CPointer<UInt8>(), CString(CPointer<UInt8>()))) }
                let (ret, _) = diag.GetCategoryDiagnosticsString(DiagCategory.PARSE)
                if (ret != DiagEngineErrorCode.NO_ERRORS) {
                    diag.DisableCheckRangeErrorCodeRatherICE()
                    unsafe {
                        result.write(ParseRes(CPointer<UInt8>(),
                            CloneString(INVALID_POSITION_MSG, INVALID_POSITION_MSG.size + 1)))
                    }
                }
            } else {
                if (!tokenCounter.isNull()) {
                    unsafe { tokenCounter.write(parser.GetProcessedTokens()) }
                }
                unsafe { result.write(ParseRes(NodeWriter(node).ExportNode(), CString(CPointer<UInt8>()))) }
            }
        }
    } catch (e: Exception) {
        throw e
    }
    return result
}

private func CJ_ParseDeclCommon(fptr: CPointer<Unit>, tokensBytes: CPointer<UInt8>, scopeKind: ParsedScopeKind,
    tokenCounter: CPointer<Int64>): CPointer<ParseRes> {
    var result = CPointer<ParseRes>()
    try (iceSetter = TriggerPointSetter(1)) {
        let tokens = TokenSerialization.GetTokensFromNativeBuffer(tokensBytes)
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        diag.SetDiagnoseStatus(true)
        if (scopeKind == ParsedScopeKind.UNKNOWN_SCOPE) {
            diag.DisableScopeCheck()
        }
        diag.SetDisableWarning(true)
        diag.EnableCheckRangeErrorCodeRatherICE()
        let parser = CreateMacroParser(tokens.toArray(), diag, sm, GetMacroOptions(fptr))
        let decl = parser.ParseDecl(scopeKind)
        result = AllocCrtParseRes()
        if (!result.isNull()) {
            if (diag.GetErrorCount() != 0) {
                let (ret, _) = diag.GetCategoryDiagnosticsString(DiagCategory.PARSE)
                if (ret != DiagEngineErrorCode.NO_ERRORS) {
                    diag.DisableCheckRangeErrorCodeRatherICE()
                    unsafe {
                        result.write(ParseRes(CPointer<UInt8>(),
                            CloneString(INVALID_POSITION_MSG, INVALID_POSITION_MSG.size + 1)))
                    }
                } else {
                    let errMsg = ParseWithError(fptr, tokens, ParseKind.DECL, scopeKind: scopeKind)
                    unsafe {
                        result.write(ParseRes(CPointer<UInt8>(), CloneString(errMsg, errMsg.size + 1)))
                    }
                }
            } else {
                if (!tokenCounter.isNull()) {
                    unsafe { tokenCounter.write(parser.GetProcessedTokens()) }
                }
                unsafe { result.write(ParseRes(NodeWriter(decl).ExportNode(), CString(CPointer<UInt8>()))) }
            }
        }
    } catch (e: Exception) {
        throw e
    }
    return result
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_AST_ParseDecl.
@C
public func CJ_AST_ParseDecl(fptr: CPointer<Unit>, tokensBytes: CPointer<UInt8>,
    tokenCounter: CPointer<Int64>): CPointer<ParseRes> {
    return CJ_ParseDeclCommon(fptr, tokensBytes, ParsedScopeKind.UNKNOWN_SCOPE, tokenCounter)
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_AST_ParsePropMemberDecl.
@C
public func CJ_AST_ParsePropMemberDecl(fptr: CPointer<Unit>, tokensBytes: CPointer<UInt8>): CPointer<ParseRes> {
    return CJ_ParseDeclCommon(fptr, tokensBytes, ParsedScopeKind.PROP_MEMBER_GETTER_BODY, CPointer<Int64>())
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_AST_ParsePrimaryConstructor.
@C
public func CJ_AST_ParsePrimaryConstructor(fptr: CPointer<Unit>, tokensBytes: CPointer<UInt8>): CPointer<ParseRes> {
    return CJ_ParseDeclCommon(fptr, tokensBytes, ParsedScopeKind.CLASS_BODY, CPointer<Int64>())
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_AST_ParseTopLevel.
@C
public func CJ_AST_ParseTopLevel(fptr: CPointer<Unit>, tokensBytes: CPointer<UInt8>): CPointer<ParseRes> {
    var result = CPointer<ParseRes>()
    try (iceSetter = TriggerPointSetter(1)) {
        let tokens = TokenSerialization.GetTokensFromNativeBuffer(tokensBytes)
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        diag.SetDiagnoseStatus(true)
        diag.DisableScopeCheck()
        diag.SetDisableWarning(true)
        diag.EnableCheckRangeErrorCodeRatherICE()
        let parser = CreateMacroParser(tokens.toArray(), diag, sm, GetMacroOptions(fptr))
        let file = parser.ParseTopLevel()
        result = AllocCrtParseRes()
        if (!result.isNull()) {
            if (diag.GetErrorCount() != 0) {
                let (ret, _) = diag.GetCategoryDiagnosticsString(DiagCategory.PARSE)
                if (ret != DiagEngineErrorCode.NO_ERRORS) {
                    diag.DisableCheckRangeErrorCodeRatherICE()
                    unsafe {
                        result.write(ParseRes(CPointer<UInt8>(),
                            CloneString(INVALID_POSITION_MSG, INVALID_POSITION_MSG.size + 1)))
                    }
                } else {
                    let errMsg = ParseWithError(fptr, tokens, ParseKind.PROGRAM)
                    unsafe {
                        result.write(ParseRes(CPointer<UInt8>(), CloneString(errMsg, errMsg.size + 1)))
                    }
                }
            } else {
                unsafe { result.write(ParseRes(NodeWriter(file).ExportNode(), CString(CPointer<UInt8>()))) }
            }
        }
    } catch (e: Exception) {
        throw e
    }
    return result
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_AST_ParseAnnotationArguments.
@C
public func CJ_AST_ParseAnnotationArguments(tokensBytes: CPointer<UInt8>): CPointer<ParseRes> {
    var result = CPointer<ParseRes>()
    try (iceSetter = TriggerPointSetter(1)) {
        let tokens = TokenSerialization.GetTokensFromNativeBuffer(tokensBytes)
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        diag.SetDiagnoseStatus(true)
        diag.DisableScopeCheck()
        diag.SetDisableWarning(true)
        diag.EnableCheckRangeErrorCodeRatherICE()
        let parser = CreateMacroParser(tokens.toArray(), diag, sm, GetMacroOptions(CPointer<Unit>()))
        let annotation = parser.ParseCustomAnnotation()
        result = AllocCrtParseRes()
        if (!result.isNull()) {
            unsafe {
                result.write(ParseRes(NodeWriter(annotation).ExportNode(), CString(CPointer<UInt8>())))
            }
        }
    } catch (e: Exception) {
        throw e
    }
    return result
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_CheckAddSpace.
@C
public func CJ_CheckAddSpace(tokensBytes: CPointer<UInt8>, spaceFlag: CPointer<Bool>): Unit {
    let tokens = TokenSerialization.GetTokensFromNativeBuffer(tokensBytes)
    CJC_ASSERT(!tokens.isEmpty())
    var idx: Int64 = 0
    unsafe {
        while (idx < tokens.size - 1) {
            spaceFlag.write(idx, CheckAddSpace(tokens[idx], tokens[idx + 1]))
            idx++
        }
        spaceFlag.write(tokens.size - 1, false)
    }
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_GetMacroPosition.
@C
public func CJ_GetMacroPosition(fptr: CPointer<Unit>, fileID: CPointer<UInt32>, line: CPointer<Int32>,
    column: CPointer<Int32>): Unit {
    let pos = lookupMacroCtx(fptr).GetBeginPos()
    unsafe {
        fileID.write(UInt32(pos.fileID))
        line.write(Int32(pos.line))
        column.write(Int32(pos.column))
    }
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_CheckParentContext.
@C
public func CJ_CheckParentContext(fptr: CPointer<Unit>, parent: CString, report: Bool): Bool {
    return lookupMacroCtx(fptr).CheckParentContext(parent.toString(), report)
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_SetItemInfo.
@C
public func CJ_SetItemInfo(fptr: CPointer<Unit>, key: CString, value: CPointer<Unit>, valueType: UInt8): Unit {
    let macCall = lookupMacroCtx(fptr)
    try {
        macCall.SetItemMacroContext(key.toString(), value, valueType)
    } finally {
        FreeCrtBytes(CPointer<Unit>(key.getChars()))
    }
}

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_GetChildMessages.
@C
public func CJ_GetChildMessages(fptr: CPointer<Unit>, children: CString): CPointer<CPointer<CPointer<Unit>>> {
    return lookupMacroCtx(fptr).GetChildMessagesFromMacroContext(children.toString())
}

private let DIAG_REPORT_RANGE_ERROR: UInt8 = 1u8
private let DIAG_REPORT_FILEID_ERROR: UInt8 = 2u8

// Mirrors libcangjie-std-ast ast_api.cpp:CJ_AST_DiagReport.
@C
public func CJ_AST_DiagReport(fptr: CPointer<Unit>, level: CPointer<Int32>, tokensBytes: CPointer<UInt8>,
    message: CString, hint: CString): UInt8 {
    if (fptr.isNull()) {
        return 0u8
    }
    let tokens = TokenSerialization.GetTokensFromNativeBuffer(tokensBytes)
    let macCall = lookupMacroCtx(fptr)
    macCall.usedContext = true
    let invocation = macCall.RequireInvocation()
    let begin = invocation.atPos
    let end = invocation.macroCallDiagInfo.identifierPos + invocation.macroCallDiagInfo.fullName.size
    var tokensEndPos = if (tokens.isEmpty()) { end } else { tokens[tokens.size - 1].End() }
    if (!tokens.isEmpty() && tokens[tokens.size - 1].kind == TokenKind.NL) {
        tokensEndPos = tokens[tokens.size - 1].Begin()
    }
    let range = if (tokens.isEmpty()) {
        MakeRange(begin, end)
    } else {
        MakeRange(tokens[0].Begin(), tokensEndPos)
    }
    if (range.begin.fileID != macCall.GetBeginPos().fileID) {
        return DIAG_REPORT_FILEID_ERROR
    }
    if (!tokens.isEmpty() && (range.begin <= macCall.GetBeginPos() || range.end > macCall.GetEndPos())) {
        return DIAG_REPORT_RANGE_ERROR
    }
    macCall.DiagReport(Int64(unsafe { level.read() }), range, message.toString(), hint.toString())
    return 0u8
}

// ===== Windows host-dispatch registration =====
// On ELF hosts the CJ_* adapters above override the C++ implementations inside
// libcangjie-std-ast through global symbol interposition, so std.ast code
// running in a macro library reaches the registry-handle adapters
// automatically. PE binds those calls inside libcangjie-std-ast.dll at static
// link time, so the library instead exports CJ_MacroCall_RegisterHostCallbacks
// and consults the registered table before touching the context handle; the
// host must register the same adapters before evaluating any macro.
// Field order and layout mirror CJMacroHostCallbacks in
// stdlib/libs/std/ast/native/ast_api.cpp; structSize rejects layout skew.
@When[os == "Linux" || os == "Windows" || os == "macOS" || os == "iOS"]
@C
struct CJMacroHostCallbacks {
    let structSize: UInt64
    let astLex: CFunc<(CPointer<Unit>, CString, Int64) -> CPointer<ParseRes>>
    let astParseExpr: CFunc<(CPointer<Unit>, CPointer<UInt8>, CPointer<Int64>) -> CPointer<ParseRes>>
    let astParsePattern: CFunc<(CPointer<Unit>, CPointer<UInt8>, CPointer<Int64>) -> CPointer<ParseRes>>
    let astParseType: CFunc<(CPointer<Unit>, CPointer<UInt8>, CPointer<Int64>) -> CPointer<ParseRes>>
    let astParseDecl: CFunc<(CPointer<Unit>, CPointer<UInt8>, CPointer<Int64>) -> CPointer<ParseRes>>
    let astParsePropMemberDecl: CFunc<(CPointer<Unit>, CPointer<UInt8>) -> CPointer<ParseRes>>
    let astParsePrimaryConstructor: CFunc<(CPointer<Unit>, CPointer<UInt8>) -> CPointer<ParseRes>>
    let astParseTopLevel: CFunc<(CPointer<Unit>, CPointer<UInt8>) -> CPointer<ParseRes>>
    let checkParentContext: CFunc<(CPointer<Unit>, CString, Bool) -> Bool>
    let setItemInfo: CFunc<(CPointer<Unit>, CString, CPointer<Unit>, UInt8) -> Unit>
    let getChildMessages: CFunc<(CPointer<Unit>, CString) -> CPointer<CPointer<CPointer<Unit>>>>
    let getMacroPosition: CFunc<(CPointer<Unit>, CPointer<UInt32>, CPointer<Int32>, CPointer<Int32>) -> Unit>
    let astDiagReport: CFunc<(CPointer<Unit>, CPointer<Int32>, CPointer<UInt8>, CString, CString) -> UInt8>

    init() {
        structSize = UInt64(sizeOf<CJMacroHostCallbacks>())
        astLex = CJ_AST_Lex
        astParseExpr = CJ_AST_ParseExpr
        astParsePattern = CJ_AST_ParsePattern
        astParseType = CJ_AST_ParseType
        astParseDecl = CJ_AST_ParseDecl
        astParsePropMemberDecl = CJ_AST_ParsePropMemberDecl
        astParsePrimaryConstructor = CJ_AST_ParsePrimaryConstructor
        astParseTopLevel = CJ_AST_ParseTopLevel
        checkParentContext = CJ_CheckParentContext
        setItemInfo = CJ_SetItemInfo
        getChildMessages = CJ_GetChildMessages
        getMacroPosition = CJ_GetMacroPosition
        astDiagReport = CJ_AST_DiagReport
    }
}

@When[os == "Windows"]
private let STD_AST_LIBRARY_NAME = "libcangjie-std-ast.dll"

@When[os == "macOS" || os == "iOS"]
private let STD_AST_LIBRARY_NAME = "libcangjie-std-ast.dylib"

@When[os == "macOS" || os == "iOS"]
private let DARWIN_RTLD_LAZY_GLOBAL: Int32 = 0x9

@When[os == "Linux" || os == "Windows" || os == "macOS" || os == "iOS"]
private let macroHostDispatchLock = Mutex()
@When[os == "Linux" || os == "Windows" || os == "macOS" || os == "iOS"]
private var macroHostDispatchDone = false
@When[os == "Linux" || os == "Windows" || os == "macOS" || os == "iOS"]
private var macroHostDispatchError: Option<String> = None

@When[os == "Linux" || os == "Windows" || os == "macOS" || os == "iOS"]
private func RegisterMacroHostDispatchSymbol(symbol: CPointer<Unit>): Option<String> {
    if (symbol.isNull()) {
        return Some("the loaded std.ast link map does not export CJ_MacroCall_RegisterHostCallbacks; " +
            "macro evaluation requires the host-dispatch enabled std.ast library shipped with this compiler")
    }
    let register = CFunc<(CPointer<CJMacroHostCallbacks>) -> Bool>(symbol)
    let table = unsafe { LibC.malloc<CJMacroHostCallbacks>() }
    if (table.isNull()) {
        return Some("macro host dispatch table allocation failed")
    }
    unsafe { table.write(CJMacroHostCallbacks()) }
    // The table stays registered inside libcangjie-std-ast for the process
    // lifetime, so it is never freed on success.
    let accepted = unsafe { register(table) }
    if (!accepted) {
        unsafe { LibC.free(table) }
        return Some("CJ_MacroCall_RegisterHostCallbacks rejected the host table " +
            "(layout mismatch between the compiler and the loaded std.ast library)")
    }
    return None
}

@When[os == "Linux" || os == "Windows" || os == "macOS" || os == "iOS"]
private func RegisterMacroHostDispatch(handle: RuntimeHandle): Option<String> {
    if (!handle.opened) {
        return Some("cannot register macro host dispatch on a closed std.ast handle")
    }
    let symbol = GetMethodPointer(handle, "CJ_MacroCall_RegisterHostCallbacks")
    return RegisterMacroHostDispatchSymbol(symbol)
}

@When[os == "Windows"]
private func TryRegisterMacroHostDispatch(): Option<String> {
    let handle = OpenSymbolTable(STD_AST_LIBRARY_NAME)
    return RegisterMacroHostDispatch(handle)
}

@When[os == "macOS" || os == "iOS"]
private func TryRegisterMacroHostDispatch(): Option<String> {
    // Darwin uses Mach-O two-level namespace, so libcangjie-std-ast.dylib binds
    // CJ_AST_* to itself rather than interposing the compiler's adapters.
    // Register the host callback table in the loaded std.ast image before
    // invoking any macro entry.
    var symbol = CPointer<Unit>()
    for (opened in GetOpenedLibHandles()) {
        symbol = GetMethodPointer(opened, "CJ_MacroCall_RegisterHostCallbacks")
        if (!symbol.isNull()) {
            break
        }
    }
    if (symbol.isNull()) {
        try (symName = unsafe { LibC.mallocCString("CJ_MacroCall_RegisterHostCallbacks") }.asResource()) {
            let globalHandle = unsafe { dlopen(CString(CPointer<UInt8>()), DARWIN_RTLD_LAZY_GLOBAL) }
            if (!globalHandle.isNull()) {
                symbol = unsafe { dlsym(globalHandle, symName.value) }
            }
            if (symbol.isNull()) {
                try (libName = unsafe { LibC.mallocCString(STD_AST_LIBRARY_NAME) }.asResource()) {
                    let astHandle = unsafe { dlopen(libName.value, DARWIN_RTLD_LAZY_GLOBAL) }
                    if (!astHandle.isNull()) {
                        symbol = unsafe { dlsym(astHandle, symName.value) }
                    }
                }
            }
        }
    }
    return RegisterMacroHostDispatchSymbol(symbol)
}

// Linux macros are loaded with dlmopen into the admission runtime's link map.
// Register against that exact handle so the callback table is consumed by the
// libcangjie-std-ast instance in the same namespace, rather than the base map.
@When[os == "Linux"]
func RegisterMacroHostDispatchInNamespace(handle: RuntimeHandle): Option<String> {
    return synchronized(macroHostDispatchLock) {
        if (macroHostDispatchDone) {
            return macroHostDispatchError
        }
        macroHostDispatchError = RegisterNamespaceCleanerBridge(handle)
        if (macroHostDispatchError.isNone()) {
            macroHostDispatchError = RegisterMacroHostDispatch(handle)
        }
        macroHostDispatchDone = true
        macroHostDispatchError
    }
}

// Returns None once the host table is registered; otherwise the diagnostic
// text. Failing closed here keeps the C++ implementations inside
// libcangjie-std-ast from ever reinterpreting the selfhost registry handle as
// a MacroCall pointer.
@When[os == "Windows" || os == "macOS" || os == "iOS"]
func EnsureMacroHostDispatchRegistered(): Option<String> {
    return synchronized(macroHostDispatchLock) {
        if (macroHostDispatchDone) {
            return None
        }
        let err = TryRegisterMacroHostDispatch()
        if (err.isNone()) {
            macroHostDispatchDone = true
        }
        err
    }
}

@When[os != "Windows" && os != "macOS" && os != "iOS"]
func EnsureMacroHostDispatchRegistered(): Option<String> {
    return None
}

// These entries are native code in the macro's own link map. A Cangjie @C
// trampoline would enter the host N2C stub before it could set the TLS owner.
@When[os == "Linux"]
private var namespaceHostTaskBridge = CPointer<Unit>()
@When[os == "Linux"]
private var namespaceResetNotifyBridge = CPointer<Unit>()

@When[os == "Linux"]
private func RegisterNamespaceCleanerBridge(handle: RuntimeHandle): Option<String> {
    let registration = GetMethodPointer(handle, "CJ_MacroCall_RegisterCleanerOwnerV1")
    let task = GetMethodPointer(handle, "CJ_MacroCall_RunHostTaskV1")
    let reset = GetMethodPointer(handle, "CJ_MacroCall_ResetNotifyV1")
    let setter = RuntimeInit.GetInstance().HostCleanerSetter()
    if (registration.isNull() || task.isNull() || reset.isNull() || setter.isNull()) {
        return Some("isolated macro requires the paired cleaner-owner runtime and std.ast ABI v1")
    }
    let accepted = unsafe { CFunc<(CPointer<Unit>) -> Bool>(registration)(setter) }
    if (!accepted) {
        return Some("isolated std.ast rejected the host cleaner-owner interface")
    }
    namespaceHostTaskBridge = task
    namespaceResetNotifyBridge = reset
    return None
}

@When[os == "Linux"]
func SubmitNamespaceHostTask(run: CPointer<Unit>, callback: CPointer<Unit>, argument: CPointer<Unit>): CPointer<Unit> {
    if (namespaceHostTaskBridge.isNull()) {
        throw IllegalStateException("isolated macro host task bridge was not registered")
    }
    return unsafe { CFunc<(CPointer<Unit>, CPointer<Unit>, CPointer<Unit>) -> CPointer<Unit>>(
        namespaceHostTaskBridge)(run, callback, argument) }
}

@When[os == "Linux"]
func NamespaceResetNotifyBridge(): CPointer<Unit> {
    if (namespaceResetNotifyBridge.isNull()) {
        throw IllegalStateException("isolated macro reset bridge was not registered")
    }
    return namespaceResetNotifyBridge
}
@When[os != "Linux"]
func NamespaceResetNotifyBridge(): CPointer<Unit> { return CPointer<Unit>() }

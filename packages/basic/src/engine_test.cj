package cjcj::basic

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class LSPDiagnosticHandlerTest <: DiagnosticHandler {
    public var lastMessage: String = ""

    public init(diag: DiagnosticEngine) {
        super(diag, DiagHandlerKind.LSP_HANDLER)
    }

    public override func HandleDiagnose(myDiag: Diagnostic): Unit {
        lastMessage = myDiag.errorMessage
        if (myDiag.diagSeverity == DiagSeverity.DS_ERROR) {
            diag.IncreaseErrorCount(myDiag.diagCategory)
        } else if (myDiag.diagSeverity == DiagSeverity.DS_WARNING) {
            diag.IncreaseWarningCount(myDiag.diagCategory)
        }
    }
}

@Test
class EngineTest {
    @TestCase
    func jsonEscapesSourcePathOnce(): Unit {
        let engine = DiagnosticEngine()
        let sm = SourceManager()
        let fileID = sm.AddSource("a\u{1b}b.cj", "x")
        engine.SetSourceManager(sm)
        let builder = engine.DiagnoseRefactor(DiagKindRefactor.chir_used_before_initialization,
            Position(fileID, 1, 1), arguments: ["x"])
        let json = DiagnosticJsonFormatter(engine).FormatDiagnosticToJson(builder.diagnostic)
        @Expect(json.contains(#""File": "a\u001Bb.cj""#))
        @Expect(!json.contains("\u{1b}"))
    }

    @TestCase
    func diagnosticArgumentFormatting(): Unit {
        let engine = DiagnosticEngine()
        let sm = SourceManager()
        let fileID = sm.AddSource("capture.cj", "")
        engine.SetSourceManager(sm)
        let first = Position(fileID, 2, 3)
        let second = Position(fileID, 4, 5)
        let path = sm.GetSource(fileID).path
        let builder = engine.DiagnoseRefactor(
            DiagKindRefactor.sema_capture_has_shadow_variable,
            first,
            second,
            arguments: ["x", "${path}:${first.line}:${first.column}", "${path}:${second.line}:${second.column}"]
        )
        @Expect(builder.diagnostic.errorMessage,
            "the variable 'x' actually captures this decl ${path}:2:3, can not captures the decl ${path}:4:5")
        @Expect(builder.diagnostic.diagCategory, DiagCategory.SEMA)

        let noPos = engine.DiagnoseRefactor(DiagKindRefactor.chir_used_before_initialization, arguments: ["v"])
        @Expect(noPos.diagnostic.errorMessage, "variable 'v' is used before initialization")
        @Expect(noPos.diagnostic.mainHint.range.IsDefault(), true)
    }

    private func warning(group: WarnGroup): Diagnostic {
        let diagnostic = Diagnostic()
        diagnostic.diagSeverity = DiagSeverity.DS_WARNING
        diagnostic.warnGroup = group
        diagnostic.errorMessage = "test warning"
        return diagnostic
    }

    @TestCase
    func warningWithoutGroup(): Unit {
        let diag = DiagnosticEngine()
        let handler = LSPDiagnosticHandlerTest(diag)
        diag.RegisterHandler(handler)
        let diagnostic = warning(WarnGroup.NONE)
        diag.HandleDiagnostic(diagnostic)
        @Expect(handler.lastMessage, "test warning")
        @Expect(diag.GetWarningCount(), 1u64)
        @Expect(diagnostic.subDiags.isEmpty())
    }

    @TestCase
    func warningGroupOptions(): Unit {
        let diag = DiagnosticEngine()
        diag.RegisterHandler(LSPDiagnosticHandlerTest(diag))
        // -Woff unused changes just this slot. Restore it for other tests.
        let index = UInt64(WarnGroupIndex(WarnGroup.UNUSED))
        let saved = WarningOptionMgr.GetInstance().IsSuppressed(index)
        try {
            WarningOptionMgr.UpdateFlag(index, true)
            diag.HandleDiagnostic(warning(WarnGroup.UNUSED))
            @Expect(diag.GetWarningCount(), 0u64)
            let ungrouped = warning(WarnGroup.UNGROUPED)
            diag.HandleDiagnostic(ungrouped)
            @Expect(diag.GetWarningCount(), 1u64)
            @Expect(ungrouped.subDiags.isEmpty())
            let deprecated = warning(WarnGroup.DEPRECATED)
            diag.HandleDiagnostic(deprecated)
            @Expect(diag.GetWarningCount(), 2u64)
            @Assert(deprecated.subDiags.size, 1)
            @Expect(deprecated.subDiags[0].subDiagMessage.contains("-Woff deprecated"))
            WarningOptionMgr.UpdateFlag(index, false)
            diag.HandleDiagnostic(warning(WarnGroup.UNUSED))
            @Expect(diag.GetWarningCount(), 3u64)
        } finally {
            WarningOptionMgr.UpdateFlag(index, saved)
        }
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/EngineTest.cpp:72 TEST(EngineTest, Register1)
    @TestCase
    func register1(): Unit {
        let diag = DiagnosticEngine()
        let handler = LSPDiagnosticHandlerTest(diag)
        diag.RegisterHandler(handler)
        @Expect(diag.GetErrorCount(), 0u64)
    }

    @TestCase
    func errorCountFollowsFirstCategoryAcrossClearAndReset(): Unit {
        let diag = DiagnosticEngine()
        diag.IncreaseErrorCount()
        @Expect(diag.GetErrorCount(), 0u64)
        diag.IncreaseErrorCount(DiagCategory.SEMA)
        diag.IncreaseErrorCount(DiagCategory.SEMA)
        @Expect(diag.GetErrorCount(), 2u64)
        diag.IncreaseErrorCount(DiagCategory.PARSE)
        diag.IncreaseErrorCount(DiagCategory.SEMA)
        @Expect(diag.GetErrorCount(), 1u64)
        diag.ClearError()
        @Expect(diag.GetErrorCount(), 1u64)
        diag.Reset()
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(diag.FirstErrorCategory().isNone())
        diag.IncreaseErrorCount(DiagCategory.SEMA)
        @Expect(diag.GetErrorCount(), 1u64)
    }

    @TestCase
    func concurrentErrorWritersPublishExactCounts(): Unit {
        let diag = DiagnosticEngine()
        let writers = ArrayList<Future<Bool>>()
        for (_ in 0..4) {
            writers.add(spawn { =>
                var previous = 0u64
                for (_ in 0..64) {
                    diag.IncreaseErrorCount(DiagCategory.SEMA)
                    let current = diag.GetErrorCount()
                    if (current <= previous) { return false }
                    previous = current
                }
                true
            })
        }
        for (writer in writers) { @Expect(writer.get()) }
        @Expect(diag.GetErrorCount(), 256u64)
        diag.Reset()
        @Expect(diag.GetErrorCount(), 0u64)
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/EngineTest.cpp:99 TEST(EngineTest, HandlerFilter)
    @TestCase
    func handlerFilter(): Unit {
        let diag = DiagnosticEngine()
        let handler = LSPDiagnosticHandlerTest(diag)
        diag.RegisterHandler(handler)
        diag.DiagnoseRefactor(
            DiagKindRefactor.parse_expected_name,
            Position(0u64, 1, 1),
            arguments: ["test name", "test02", "test03"]
        ).Emit()
        diag.DiagnoseRefactor(
            DiagKindRefactor.parse_expected_name,
            Position(0u64, 1, 1),
            arguments: ["test name", "test02", "test03"]
        ).Emit()
        @Expect(diag.GetErrorCount(), 2u64)
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/EngineTest.cpp:112 TEST(EngineTest, apiTest)
    @TestCase
    func apiTest(): Unit {
        let diag = DiagnosticEngine()
        let code = #"
    main(argc:int, argv!:string="123") {
        var a = 1
        var b = """
        cangjie
"""
        var c = a + b
        return 0
    }
"#
        let expectedOut = #"error: expected test name test1, found test2
 ==> test.cj:7:13:
  |<s>
2 |       main(argc:int, argv!:string="123") {
  |  _____________~
3 | |         var a = 1
  | |        ~    ~~~~~ test
  | |________|
  |<10s>
4 |           var b = """
  |   ...
7 |           var c = a + b
  |               ^ expected test3 name here
  |<s>
note: this is a note test
 ==> test.cj:3:9:
  |<s>
3 |           var a = 1
  |  _________^
4 | |         var b = """
  | |________^
  |<s>
  # help: this is a note help test
note: this is a note test
 ==> test.cj:4:17:
  |<s>
4 |           var b = """
  |  _________________^
5 | |         cangjie
6 | | """
  | |___^
  |<s>
  # help: this is a note help test number 2

"#.replace("<10s>", "          ").replace("<s>", " ")
        let sm = SourceManager()
        let fileID = sm.AddSource("test.cj", code)
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.parse_expected_name,
            Position(fileID, 7, 13),
            arguments: ["test name", "test1", "test2"]
        )
        builder.AddMainHintArguments("test3 name")
        builder.AddHint(MakeRange(Position(fileID, 3, 13), Position(fileID, 3, 18)), arguments: ["test"])
        builder.AddHint(MakeRange(Position(fileID, 2, 13), Position(fileID, 3, 9)), arguments: ["this is other hint"])

        let sub1 = SubDiagnostic(MakeRange(Position(fileID, 3, 9), Position(fileID, 4, 9)), "this is a note test")
        let noteHelp1 = DiagHelp("this is a note help test")
        sub1.AddHelp(noteHelp1)
        builder.AddNote(sub1)

        let sub2 = SubDiagnostic(MakeRange(Position(fileID, 4, 17), Position(fileID, 6, 4)), "this is a note test")
        let noteHelp2 = DiagHelp("this is a note help test number 2")
        sub2.AddHelp(noteHelp2)
        builder.AddNote(sub2)

        @Expect(DiagnosticEmitter(builder.diagnostic, true, true, sm).Render(), expectedOut)
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/EngineTest.cpp:189 TEST(EngineTest, apiTest2)
    @TestCase
    func apiTest2(): Unit {
        let diag = DiagnosticEngine()
        let code = #"
    main(argc:int,argv!:string="123") { var a = 1 + 2 * 3 }
"#
        let expectedOut = #"error: expected test name test1, found test2
 ==> test.cj:2:10:
  |<s>
2 |     main(argc:int,argv!:string="123") { var a = 1 + 2 * 3 }
  |          ^   ~    ~     ~ this is other hint
  |          |        |
  |          |        test
  |          |
  |          expected test3 name here
  |<s>
note: this is a note test
 ==> test.cj:2:9:
  |<s>
2 |     main(argc:int,argv!:string="123") { var a = 1 + 2 * 3 }
  |         ^<s>
  |<s>

"#.replace("<s>", " ")
        let sm = SourceManager()
        let fileID = sm.AddSource("test.cj", code)
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.parse_expected_name,
            Position(fileID, 2, 10),
            arguments: ["test name", "test1", "test2"]
        )
        builder.AddMainHintArguments("test3 name")
        builder.AddHint(MakeRange(Position(fileID, 2, 19), Position(fileID, 2, 20)), arguments: ["test"])
        builder.AddHint(MakeRange(Position(fileID, 2, 25), Position(fileID, 2, 26)),
            arguments: ["this is other hint"])
        builder.AddHint(MakeRange(Position(fileID, 2, 14), Position(fileID, 2, 15)))

        let sub1 = SubDiagnostic(MakeRange(Position(fileID, 2, 9), Position(fileID, 2, 9)), "this is a note test")
        builder.AddNote(sub1)

        @Expect(DiagnosticEmitter(builder.diagnostic, true, true, sm).Render(), expectedOut)
    }

    @TestCase
    func diagKindRefactorTablesAndCategories(): Unit {
        @Expect(rDiagSeveritys.size, RE_DIAG_KIND_STR_SIZE)
        @Expect(rWarnGroups.size, RE_DIAG_KIND_STR_SIZE)
        @Expect(RE_DIAG_KIND_STR[DiagKindRefactorIndex(DiagKindRefactor.macro_undeclared_identifier)],
            "macro_undeclared_identifier")
        @Expect(errorData[DiagKindRefactorIndex(DiagKindRefactor.sema_array_size_type_error)].message,
            "array size must be of type Int64")
        @Expect(GetDiagnoseCategory(DiagKindRefactor.macro_undeclared_identifier), DiagCategory.MACRO_EXPAND)
        @Expect(GetDiagnoseCategory(DiagKindRefactor.sema_array_size_type_error), DiagCategory.SEMA)
        @Expect(GetDiagnoseCategory(DiagKindRefactor.chir_file_might_circular_dependency), DiagCategory.OTHER)
    }

    // See compiler_unittest/src/PortDeferred.cj for apiTest, apiTest2, apiTest4, and the Windows ShowColorTest branch.
}

@When[os != "Windows"]
@Test
class ShowColorTest {
    // C++ anchor: cangjie_compiler/unittests/Basic/EngineTest.cpp:270 #ifdef __unix__ TEST(EngineTest, ShowColorTest)
    @TestCase
    func showColorTest(): Unit {
        let sm = SourceManager()
        let fileID = sm.AddSource("test.cj", "")
        let diag = DiagnosticEngine()
        diag.SetSourceManager(sm)
        let builder = diag.DiagnoseRefactor(
            DiagKindRefactor.parse_unmatched_right_delimiter,
            Position(fileID, 1, 1),
            arguments: [""]
        )
        let enableColorOut = DiagnosticEmitter(builder.diagnostic, false, true, sm).Render()
        @Expect(enableColorOut.startsWith("\u{1b}[31m"), true)
        let disableColorOut = DiagnosticEmitter(builder.diagnostic, true, true, sm).Render()
        @Expect(disableColorOut.contains("\u{1b}[31m"), false)
        builder.Emit()
    }
}

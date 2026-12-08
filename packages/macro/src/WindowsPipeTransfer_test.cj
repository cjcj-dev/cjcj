package cjcj::macro_pkg

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@When[env != "ohos"]
@Test
class WindowsPipeTransferTest {
    @TestCase
    func zeroSizeSucceedsWithoutInvokingTransfer(): Unit {
        let calls = [0]
        let ok = MacroProcMsger.TransferAllWindowsPipe(CPointer<UInt8>(), 0, { _, _, _ =>
            calls[0] += 1
            return 1i32
        })
        @Expect(ok, true)
        @Expect(calls[0], 0)
    }

    @TestCase
    func partialTransfersAdvanceBufferUntilComplete(): Unit {
        let collected = ArrayList<UInt8>()
        let stepLimits: Array<UInt32> = [3u32, 2u32, 5u32]
        let callIndex = [0]
        try (buf = LibC.malloc<UInt8>(count: 10).asResource()) {
            @Expect(buf.value.isNull(), false)
            for (i in 0..10) {
                unsafe { (buf.value + i).write(UInt8(65 + i)) }
            }
            let ok = MacroProcMsger.TransferAllWindowsPipe(buf.value, 10, { curBuf, chunk, outCount =>
                let limit = stepLimits[callIndex[0]]
                callIndex[0] += 1
                let take = if (chunk < limit) { chunk } else { limit }
                for (i in 0..Int64(take)) {
                    collected.add(unsafe { (curBuf + i).read() })
                }
                unsafe { outCount.write(take) }
                return 1i32
            })
            @Expect(ok, true)
            @Expect(callIndex[0], 3)
            @Expect(collected.size, 10)
            for (i in 0..10) {
                @Expect(collected[i], UInt8(65 + i))
            }
        }
    }

    @TestCase
    func errorZeroCountAndOverrunFailClosed(): Unit {
        try (buf = LibC.malloc<UInt8>(count: 4).asResource()) {
            @Expect(buf.value.isNull(), false)

            let apiFail = MacroProcMsger.TransferAllWindowsPipe(buf.value, 4, { _, _, outCount =>
                unsafe { outCount.write(2u32) }
                return 0i32
            })
            @Expect(apiFail, false)

            let zeroProgress = MacroProcMsger.TransferAllWindowsPipe(buf.value, 4, { _, _, outCount =>
                unsafe { outCount.write(0u32) }
                return 1i32
            })
            @Expect(zeroProgress, false)

            let overrun = MacroProcMsger.TransferAllWindowsPipe(buf.value, 4, { _, chunk, outCount =>
                unsafe { outCount.write(chunk + 1u32) }
                return 1i32
            })
            @Expect(overrun, false)
        }
    }

    @TestCase
    func windowsPipeErrorFormattingDistinguishesApiFailureFromShortTransfer(): Unit {
        @Expect(MacroProcMsger.FormatWindowsPipeIOError("WriteToSrvPipe", true, 109u32),
            "WriteToSrvPipe failed with error 109")
        @Expect(MacroProcMsger.FormatWindowsPipeIOError("ReadFromSrvPipe", false, 0u32),
            "ReadFromSrvPipe failed: short or invalid pipe transfer")
    }

    @TestCase
    func posixPipeTransferHandlesPartialZeroWriteEofAndErrno(): Unit {
        let collected = ArrayList<UInt8>()
        let stepLimits: Array<UIntNative> = [2, 3, 5]
        let callIndex = [0]
        try (buf = LibC.malloc<UInt8>(count: 10).asResource()) {
            @Expect(buf.value.isNull(), false)
            for (i in 0..10) {
                unsafe { (buf.value + i).write(UInt8(97 + i)) }
            }
            let (ok, err, isEof) = MacroProcMsger.TransferAllPosixPipe(buf.value, 10, false, { curBuf, rem =>
                let limit = stepLimits[callIndex[0]]
                callIndex[0] += 1
                let take = if (rem < limit) { rem } else { limit }
                for (i in 0..Int64(take)) {
                    collected.add(unsafe { (curBuf + i).read() })
                }
                return IntNative(take)
            }, { => 99i32 })
            @Expect(ok, true)
            @Expect(err, 0i32)
            @Expect(isEof, false)
            @Expect(callIndex[0], 3)
            @Expect(collected.size, 10)
            for (i in 0..10) {
                @Expect(collected[i], UInt8(97 + i))
            }

            let zeroWriteCalls = [0]
            let (wOk, wErr, wEof) = MacroProcMsger.TransferAllPosixPipe(buf.value, 4, false, { _, _ =>
                zeroWriteCalls[0] += 1
                return 0
            }, { => 32i32 })
            @Expect(wOk, false)
            @Expect(wErr, 0i32)
            @Expect(wEof, false)
            @Expect(zeroWriteCalls[0], 1)

            let (rOk, rErr, rEof) = MacroProcMsger.TransferAllPosixPipe(buf.value, 4, true, { _, _ =>
                return 0
            }, { => 32i32 })
            @Expect(rOk, false)
            @Expect(rErr, 0i32)
            @Expect(rEof, true)

            let (eOk, eErr, eEof) = MacroProcMsger.TransferAllPosixPipe(buf.value, 4, false, { _, _ =>
                return -1
            }, { => 32i32 })
            @Expect(eOk, false)
            @Expect(eErr, 32i32)
            @Expect(eEof, false)

            @Expect(MacroProcMsger.FormatPosixPipeIOError("ReadFromSrvPipe", rErr, rEof),
                "ReadFromSrvPipe: unexpected EOF")
            @Expect(MacroProcMsger.FormatPosixPipeIOError("WriteToSrvPipe", eErr, eEof),
                "WriteToSrvPipe failed with errno 32")
            @Expect(MacroProcMsger.FormatPosixPipeIOError("WriteToSrvPipe", wErr, wEof),
                "WriteToSrvPipe failed: short or invalid pipe transfer")
        }
    }
}

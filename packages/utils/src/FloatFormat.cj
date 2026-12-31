package cjcj::utils

import std.math.*

public class FloatFormat {
    public static func Float32ToFloat16(value: Float32): UInt16 {
        return Float16(value).toBits()
    }

    public static func IsUnderFlowFloat(literal: String): Bool {
        var parsed = 0.0
        try (cInput = unsafe { LibC.mallocCString(literal) }.asResource()) {
            if (!cInput.value.isNull()) {
                parsed = unsafe { strtod(cInput.value, CPointer<CString>()) }
            }
        } catch (e: Exception) {
            parsed = 0.0
        }
        return abs(parsed) < 1.0
    }
}

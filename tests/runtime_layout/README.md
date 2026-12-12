# Runtime layout fixtures

Use the candidate's `cjc-frontend` with the paired host SDK, LLVM library
and runtime sources from the pinned revisions. Inspect the emitted bitcode
with that LLVM build.

The object fixture compiles with debug information to reach boxed parameter stores.
The array fixture compiles together with the pinned std.core sources, because RawArray
is registered only for that package (TypeChecker.cj:1427). No compiler implementation
is rebuilt into the verifier. Use LLVM's C API on the resulting bitcode.
Presence and value assertions are independent. Missing witnesses are failures.

This checks frontend IR and numeric layout, not target execution or runtime build
qualification. Keep compilation errors separate from invariant failures. For controlled
faults use the real `GetSizeFromTypeInfo` index and `GetPayloadFromObject` slot step;
changing the verifier or rejecting bitcode during parsing is not a valid red arm.

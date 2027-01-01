# Constructor receiver consumer

Status: NOT_RUN. Requires the reviewed receiver-returning compiler, CJO major 1 target std, and the fixed qualified N/R pair. The 8ba3/old-N install is not a valid producer for this case.

Run through the installed `bin/cjc`, at both `-O0` and `-O2`, then run the emitted native executable. `consumer.cj` covers explicit Object(), a super chain, delegated this(), post-construction field/method access, ordinary and finalizable receivers, struct ABI control, and an escaping constructor exception. Preserve argv/environment, compiler/runtime identities, compiler and child rc/signal separately.

Passing this program alone does not prove that registration returned a moved reference.
For the negative control, disconnect the registration result store in
`Translator.EmitObjectInitReturn`. The frontend and IR checks must detect the
missing store while ordinary and struct controls continue to pass. The CHIR
serialization and inlining tests cover the reference data path; they do not
replace native execution and runtime relocation checks.

Cross-module production must rebuild the target std and every CJO consumer with the same CJO major 1 / CHIR CR01 compiler ABI; no old-CJO fallback is permitted. Do not relabel old host executables or archives.

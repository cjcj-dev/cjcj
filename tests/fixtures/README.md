# Unit test fixtures

CheckCjd, ConditionalCompilation and Driver use files copied unchanged from
the matching paths in the upstream Cangjie compiler.
Utils uses its directory as the IsDirTest positive input.
ObjC provides declarations for the compiler's preamble test on Linux.

Run tests from the checkout root, or set `PROJECT_SOURCE_DIR` to the absolute
checkout root when invoking a test executable elsewhere. This is the cjpm
adaptation of the upstream CMake `PROJECT_SOURCE_DIR` definition, also used by
`packages/option/src/Option_test.cj`. No external reference checkout is required.

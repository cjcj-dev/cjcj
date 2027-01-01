// Type declarations for cjc-browser-sdk.mjs (Cangjie browser compiler SDK, wasm32-js)

export const SDK_VERSION: string;
export const ABI_VERSION: 1;

export type FlagKey = 'jspi' | 'stackSwitching' | 'wideArithmetic' | 'fp16' | 'tailCall' | 'relaxedSimd' | 'threads';
export type FlagSet = Record<FlagKey, boolean>;
/** `'all'` enables every wasm32-js flag (threads only when cross-origin isolated and the compiler supports it). */
export type FlagSpec = 'all' | 'none' | FlagKey[] | Partial<FlagSet>;
export type OptLevel = 'O0' | 'O1' | 'O2' | 'O3' | 'Os' | 'Oz';
export type OutputType = 'exe' | 'dylib' | 'staticlib';

export interface FlagDefinition {
  readonly key: FlagKey;
  readonly cli: string;
  readonly feature: string;
  readonly note: string;
  readonly requiresExperimental?: boolean;
  readonly implies?: readonly FlagKey[];
}
export const FLAG_TABLE: readonly FlagDefinition[];
export const ALL_FLAG_KEYS: readonly FlagKey[];

export class CjcSdkError extends Error {
  readonly code: string;
  readonly detail?: unknown;
  constructor(code: string, message: string, detail?: unknown);
}
export class CjcFeatureError extends CjcSdkError {
  readonly missing: Array<{ flag?: string; key?: FlagKey; feature: string; help?: string }>;
}

export interface EngineFeatures {
  webAssembly: boolean;
  bulkMemory?: boolean; simd?: boolean; exceptions?: boolean; exceptionsExnref?: boolean;
  tailCall?: boolean; relaxedSimd?: boolean; threads?: boolean; multiMemory?: boolean;
  wideArithmetic?: boolean; fp16?: boolean; stackSwitchingProposal?: boolean;
  jspi?: boolean; compileStreaming?: boolean; sharedArrayBuffer?: boolean; crossOriginIsolated?: boolean;
  worker?: boolean; cryptoSubtle?: boolean;
  host?: 'browser-main' | 'browser-worker' | 'node' | 'unknown';
}
export function detectFeatures(g?: typeof globalThis): EngineFeatures;
export function checkFlagSupport(flags: Partial<FlagSet>, features?: EngineFeatures): Array<{ flag: string; key: FlagKey; feature: string; help: string }>;
export function resolveFlags(spec?: FlagSpec, features?: EngineFeatures): FlagSet;
export function buildCjcArgs(o?: { flags?: Partial<FlagSet>; optLevel?: OptLevel; outputType?: OutputType | null; jsAssets?: string[]; extraArgs?: string[] }): string[];
export function flagsToLlvmFeatures(flags?: Partial<FlagSet>): string;

export function toBytes(v: string | ArrayBuffer | ArrayBufferView): Uint8Array;
export function sha256Hex(bytes: string | ArrayBuffer | ArrayBufferView, g?: typeof globalThis): Promise<string | null>;
export function normalizePath(p: string): string;

export class VirtualFileSystem {
  writeFile(path: string, data: string | ArrayBuffer | ArrayBufferView): string;
  writeFiles(files: Record<string, string | Uint8Array> | Array<{ path: string; content: string | Uint8Array }>): void;
  readFile(path: string): Uint8Array;
  readText(path: string): string;
  exists(path: string): boolean;
  remove(path: string): boolean;
  list(prefix?: string): string[];
  readonly size: number;
  readonly totalBytes: number;
  takeChanges(): { write: string[]; remove: string[] };
}

export interface AssetManifest {
  abi?: number; sdkVersion?: string; target?: string;
  files: Array<{ path: string; url?: string; size?: number; sha256?: string }>;
}
export function loadAssetManifest(vfs: VirtualFileSystem, manifestUrl: string, o?: {
  mount?: string; verify?: boolean; concurrency?: number; baseUrl?: string;
  fetch?: typeof fetch; onProgress?: (p: { loaded: number; total: number; bytes: number; path: string }) => void;
}): Promise<{ manifest: AssetManifest; files: number; bytes: number }>;

export type SourceInput = string | Record<string, string> | Array<{ path: string; content: string }>;
export function normalizeSources(src: SourceInput): Array<{ path: string; content: string }>;
export function inferOutputType(module: WebAssembly.Module): 'exe' | 'dylib';

export interface Diagnostic {
  severity: 'error' | 'warning' | 'note';
  file: string | null; line: number | null; column: number | null; code: string | null; message: string;
}
export function normalizeDiagnostic(d: Partial<Diagnostic>): Diagnostic;
export function formatDiagnostic(d: Diagnostic): string;

export type BackendMode = 'auto' | 'fast' | 'llvm';

export interface LlvmWasmBackend {
  compileAndLink(req: {
    irFiles: Array<{ name: string; content: string }>;
    optLevel: OptLevel;
    wasmFeatures: string;
    ldArgs: string[];
    archiveFiles: Array<{ path: string; bytes: Uint8Array }>;
  }): Promise<{ ok: boolean; wasmBytes?: Uint8Array; stderr?: string; stats?: Record<string, unknown> }>;
  dispose?(): void;
}

export interface CompileOptions {
  flags?: FlagSpec;
  optLevel?: OptLevel;
  outputType?: OutputType;
  backendMode?: BackendMode;
  entry?: string;
  packageName?: string;
  jsAssets?: string[];
  jsAssetFiles?: Array<{ path: string; content: string }>;
  extraArgs?: string[];
  /** What to do with flags the engine cannot run. compile(): 'warn' (default), compileAndRun(): 'drop' (default). */
  onUnsupportedFlag?: 'warn' | 'drop' | 'error';
}
export interface CompileStats {
  wasmSize?: number; glueSize?: number; sha256?: string | null;
  compileMs: number; frontendMs?: number; llvmMs?: number;
  pipeline?: 'single-wasm' | 'cjc-frontend+llvm-wasm' | string;
  backendMode?: BackendMode;
  llvmStats?: Record<string, unknown>;
  args: string[]; flags: FlagSet; optLevel: OptLevel; outputType: OutputType | null; backend: string;
  [k: string]: unknown;
}
export interface CompileResult {
  ok: boolean;
  wasmBytes: Uint8Array | null;
  jsGlue: string | null;
  diagnostics: Diagnostic[];
  stats: Partial<CompileStats> & { compileMs: number };
  outputType: OutputType | null;
  flags?: FlagSet;
}

export type CallSpec =
  | { fn: string; args?: unknown[] }
  | { ctor: string; args?: unknown[]; then?: Array<{ method: string; args?: unknown[] }> };

export interface RunOptions {
  args?: string[]; env?: Record<string, string>; stdin?: string | Uint8Array;
  imports?: WebAssembly.Imports; loadOptions?: Record<string, unknown>;
  calls?: CallSpec[]; keepAlive?: boolean;
  onStdout?: (text: string) => void; onStderr?: (text: string) => void;
}
export interface RunResult {
  ok: boolean; stdout: string; stderr: string; exitCode: number | null;
  results: unknown[]; exports?: Record<string, any>;
  error?: { name: string; message: string; stack?: string; kind: 'trap' | 'error' };
  runMs: number;
}
export function runWasmProgram(o: RunOptions & {
  wasmBytes?: Uint8Array | ArrayBuffer; wasmModule?: WebAssembly.Module;
  jsGlue?: string; jsGlueModule?: any; mode?: 'exe' | 'dylib';
}): Promise<RunResult>;
export function runWasmProgramInWorker(o: Parameters<typeof runWasmProgram>[0] & {
  timeoutMs?: number; sdkUrl?: string;
  workerFactory?: (source: string) => any;
}): Promise<RunResult>;

export interface CompileAndRunOptions extends CompileOptions, RunOptions {
  worker?: boolean; timeoutMs?: number; workerFactory?: (source: string) => any; sdkUrl?: string;
}
export interface CompileAndRunResult extends CompileResult {
  run: RunResult | null;
  stdout: string; stderr: string; exitCode: number | null; results: unknown[];
  exports?: Record<string, any>;
}

/** The ABI v1 contract of cjc-compiler.mjs (all @JSExport). */
export interface CjcCompilerAbiV1 {
  /** JSON: { abi: 1, name, cjc, target, flags: {...} } */
  version(): string;
  vfsWrite(path: string, bytes: Uint8Array): void;
  vfsRemove?(path: string): boolean;
  vfsList?(prefix: string): string;
  /** request JSON -> result JSON { ok, diagnostics, stats, jsGlue } */
  compile(requestJson: string): string | Promise<string>;
  /** name: 'wasm' | 'mjs' (last compile) */
  takeArtifact(name: 'wasm' | 'mjs'): Uint8Array | Promise<Uint8Array>;
  dispose?(): void;
}

export interface CjcBrowserCompilerOptions {
  wasmUrl?: string;
  wasmBytes?: Uint8Array | ArrayBuffer;
  wasmModule?: WebAssembly.Module;
  glueUrl?: string;
  glueSource?: string;
  glueModule?: any;
  stdlibManifestUrl?: string;
  stdlibArchivesManifestUrl?: string;
  llvmBackendUrl?: string;
  llvmWasmUrl?: string;
  llvmBackend?: LlvmWasmBackend;
  llvmBackendOptions?: Record<string, unknown>;
  backendMode?: BackendMode;
  flags?: FlagSpec;
  requireFlags?: FlagSpec;
  backend?: CjcCompilerAbiV1;
  vfs?: VirtualFileSystem;
  fetch?: typeof fetch;
  loadOptions?: Record<string, unknown>;
  verifyAssets?: boolean;
  onAssetProgress?: (p: { loaded: number; total: number; bytes: number; path: string }) => void;
}

export interface CjcBrowserCompiler {
  readonly abi: 1;
  readonly info: { abi: number; name?: string; cjc?: string; target?: string; flags?: Record<string, boolean> };
  readonly features: EngineFeatures;
  readonly vfs: VirtualFileSystem;
  readonly assets: { manifest: AssetManifest; files: number; bytes: number } | null;
  readonly loadMs: number;
  readonly defaultFlags: FlagSpec;
  syncVfs(): Promise<{ written: number; removed: number }>;
  describe(): {
    sdk: string; abi: 1; compiler: object; engine: EngineFeatures;
    defaultFlags: FlagSet; unsupportedByEngine: ReturnType<typeof checkFlagSupport>; stdlibFiles: number;
    hasLlvmBackend: boolean; backendMode: BackendMode;
  };
  buildArgs(opts?: CompileOptions): string[];
  compile(src: SourceInput, opts?: CompileOptions): Promise<CompileResult>;
  compileAndRun(src: SourceInput, opts?: CompileAndRunOptions): Promise<CompileAndRunResult>;
  dispose(): void;
}

export function adaptAbiV1(api: any): CjcCompilerAbiV1;
export function createCjcBrowserCompiler(options?: CjcBrowserCompilerOptions): Promise<CjcBrowserCompiler>;
export default createCjcBrowserCompiler;

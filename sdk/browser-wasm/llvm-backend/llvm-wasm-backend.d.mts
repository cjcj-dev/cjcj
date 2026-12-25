export interface IrInputFile {
  name: string;
  content: string | Uint8Array | ArrayBuffer;
}

export interface BinaryInputFile {
  path: string;
  bytes: Uint8Array | ArrayBuffer;
}

export interface ObjectInputFile {
  name: string;
  bytes: Uint8Array | ArrayBuffer;
}

export interface CompileAndLinkRequest {
  irFiles?: IrInputFile[];
  objectFiles?: ObjectInputFile[];
  optLevel?: 'O0' | 'O1' | 'O2' | 'O3' | 'Os' | 'Oz';
  pipeline?: string;
  freestanding?: boolean;
  outputType?: 'exe' | 'dylib';
  triple?: string;
  cpu?: string;
  wasmFeatures?: string | string[];
  useLegacyEh?: boolean;
  verifyIr?: boolean;
  ldArgs?: string[];
  outputPath?: string;
  archiveFiles?: BinaryInputFile[];
  returnObjects?: boolean;
}

export interface CompileAndLinkStats {
  irCount: number;
  archiveCount: number;
  optLevel: string;
  pipeline: string;
  wasmFeatures: string;
  optMs: number;
  codegenMs: number;
  linkMs: number;
  totalMs: number;
  objBytes: number;
  wasmBytes: number;
}

export interface CompileAndLinkResult {
  ok: boolean;
  wasmBytes: Uint8Array | null;
  stderr: string;
  stdout: string;
  objects?: Array<{ name: string; bytes: Uint8Array }>;
  stats: CompileAndLinkStats;
}

export interface LlvmWasmBackend {
  version(): string;
  mountFiles(files: BinaryInputFile[]): string[];
  compileIrToObject(req: {
    name?: string;
    content: string | Uint8Array | ArrayBuffer;
    optLevel?: 'O0' | 'O1' | 'O2' | 'O3' | 'Os' | 'Oz';
    pipeline?: string;
    freestanding?: boolean;
    triple?: string;
    cpu?: string;
    wasmFeatures?: string | string[];
    useLegacyEh?: boolean;
    verifyIr?: boolean;
  }): {
    ok: boolean;
    objBytes: Uint8Array | null;
    stderr: string;
    stats: {
      optLevel: string;
      pipeline: string;
      wasmFeatures: string;
      optMs: number;
      codegenMs: number;
      totalMs: number;
      objBytes: number;
    };
  };
  linkObjects(ldArgs: string[], outputPath?: string): {
    ok: boolean;
    wasmBytes: Uint8Array | null;
    stderr: string;
    stdout: string;
    linkMs: number;
  };
  compileAndLink(req: CompileAndLinkRequest): CompileAndLinkResult;
}

export interface CreateBackendOptions {
  wasmUrl?: string | URL;
  wasmBinary?: Uint8Array | ArrayBuffer;
  locateFile?: (path: string, prefix: string) => string;
  [key: string]: unknown;
}

export declare const DEFAULT_WASM_FEATURES: string;
export declare const ALL_WASM_FEATURES: string;
export declare const DEFAULT_WASM_JS_LD_ARGS: readonly string[];

export declare function createLlvmWasmBackend(options?: CreateBackendOptions): Promise<LlvmWasmBackend>;
export declare function compileAndLink(req: CompileAndLinkRequest): Promise<CompileAndLinkResult>;
export default function createLlvmWasmModule(options?: CreateBackendOptions): Promise<LlvmWasmBackend>;

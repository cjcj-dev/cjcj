// wasi-sdk 25 has no P3 libc or adapters. A P3 guest links the P2 sysroot, and the driver adds the 0.3 layer.
import { wasip2Directories, wasip2Files, wasip2LinkInputs } from '../wasip2/layout.mjs';

export const wasip3Directories = wasip2Directories;
export const wasip3LinkInputs = wasip2LinkInputs;
export const wasip3Files = wasip2Files;

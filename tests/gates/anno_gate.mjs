#!/usr/bin/env zx
// Annotation compile/run golden gate for self-host annotation-factory wiring.

import path from 'node:path';
import {runSingleFileGoldenGate} from './zx_gate_lib.mjs';

const fixtureDir = path.join(import.meta.dirname, 'anno_fixtures');
const home = process.env.CANGJIE_HOME;
await runSingleFileGoldenGate({
  name: 'anno_gate', fixtureDir, goldenDir: path.join(fixtureDir, 'golden'),
  home, reference: process.env.REF_CJC || `${home}/bin/cjc`, includeHome: true, copyAsProg: true,
  fixtures: ['class_declonly', 'struct_declonly', 'globalvar_declonly', 'enum_declonly', 'class_used', 'globalvar_used', 'func_declonly', 'enum_ctor'],
});

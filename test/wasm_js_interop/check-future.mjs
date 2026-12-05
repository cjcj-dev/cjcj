import assert from 'node:assert/strict';
import {load} from './future.mjs';
const api = await load({initial:128});
assert.deepEqual(await Promise.all([api.later(2),api.later(41)]),[3,42]);
assert.deepEqual(await Promise.all([
  api.laterText("字🚀"), api.laterBytes(Uint8Array.of(1,2)), api.laterOption(0), api.laterOption(null)
]), ["字🚀",Uint8Array.of(1,2),0,null]);
api.dispose();

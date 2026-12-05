import assert from 'node:assert/strict';
import {load} from './future.mjs';
const api = await load({initial:128});
assert.deepEqual(await Promise.all([api.later(2),api.later(41)]),[3,42]);
api.dispose();

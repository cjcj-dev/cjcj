// Attached inside the Emscripten modularized factory (via --post-js) so that
// every instantiated module exposes the high-level compileAndLink() API directly.
(function attachCangjieLlvmBackendApi() {
  var DEFAULT_WASM_FEATURES =
    '+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128,' +
    '-multivalue,+reference-types,+extended-const,+exception-handling';

  var textEncoder = new TextEncoder();

  function nowMs() {
    return (typeof performance !== 'undefined' && performance.now)
      ? performance.now()
      : Date.now();
  }

  function mkdirp(FS, path) {
    var parts = String(path).split('/').filter(Boolean);
    var cur = '';
    for (var i = 0; i < parts.length; i++) {
      cur += '/' + parts[i];
      try {
        FS.mkdir(cur);
      } catch (e) {
        // Ignore EEXIST
      }
    }
  }

  function dirname(p) {
    var idx = p.lastIndexOf('/');
    return idx > 0 ? p.slice(0, idx) : '/';
  }

  function toUint8Array(data) {
    if (data instanceof Uint8Array) return data;
    if (data instanceof ArrayBuffer) return new Uint8Array(data);
    if (ArrayBuffer.isView(data)) {
      return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
    }
    if (typeof data === 'string') return textEncoder.encode(data);
    throw new TypeError('Expected Uint8Array, ArrayBuffer, or string');
  }

  function normalizePath(p, defaultDir) {
    var s = String(p || '').replace(/\\/g, '/');
    if (!s) throw new Error('Empty virtual file path');
    if (s[0] !== '/') s = defaultDir.replace(/\/$/, '') + '/' + s;
    return s.replace(/\/+/g, '/');
  }

  function optLevelToCgLevel(optLevel) {
    switch (String(optLevel || 'O2')) {
      case 'O0': return 0;
      case 'O1': return 1;
      case 'O3': return 3;
      case 'O2':
      case 'Os':
      case 'Oz':
      default: return 2;
    }
  }

  function resolvePipeline(optLevel, pipeline, freestanding) {
    if (pipeline && typeof pipeline === 'string') return pipeline;
    var lvl = String(optLevel || 'O2');
    if (freestanding) {
      return 'cj-wasm-lower-addrspace,module(default<' + lvl + '>)';
    }
    switch (lvl) {
      case 'O0': return 'cangjie-o0';
      case 'O1': return 'cangjie-o1';
      case 'O2': return 'cangjie-o2';
      case 'O3': return 'cangjie-o3';
      case 'Os': return 'cangjie-os';
      case 'Oz': return 'cangjie-oz';
      default: return 'cangjie-o2';
    }
  }

  function sortArchivesForLink(paths) {
    var runtime = [];
    var libc = [];
    var others = [];
    for (var i = 0; i < paths.length; i++) {
      var p = paths[i];
      var base = p.slice(p.lastIndexOf('/') + 1);
      if (base === 'libc.a') libc.push(p);
      else if (base === 'libcangjie-runtime.a') runtime.push(p);
      else others.push(p);
    }
    others.sort();
    runtime.sort();
    libc.sort();
    return others.concat(runtime, libc);
  }

  function allocCString(str) {
    var bytes = textEncoder.encode(String(str));
    var ptr = _malloc(bytes.length + 1);
    HEAPU8.set(bytes, ptr);
    HEAPU8[ptr + bytes.length] = 0;
    return ptr;
  }

  function buildLinkArgs(userLdArgs, objPaths, archivePaths, opts) {
    var outputPath = normalizePath(opts.outputPath || '/work/out.wasm', '/work');
    var args = [];
    var hasUserArgs = Array.isArray(userLdArgs) && userLdArgs.length > 0;
    var hasOutputFlag = false;
    var hasAnyObj = false;
    var hasAnyArchiveOrLib = false;

    if (hasUserArgs) {
      for (var i = 0; i < userLdArgs.length; i++) {
        var a = String(userLdArgs[i]);
        if (i === 0 && (a === 'wasm-ld' || a.endsWith('/wasm-ld'))) {
          args.push('wasm-ld');
          continue;
        }
        if (i === 0) args.push('wasm-ld');
        if (a === '-o' && i + 1 < userLdArgs.length) {
          hasOutputFlag = true;
          outputPath = normalizePath(userLdArgs[i + 1], '/work');
          args.push('-o', outputPath);
          i++;
          continue;
        }
        if (a.indexOf('-o=') === 0) {
          hasOutputFlag = true;
          outputPath = normalizePath(a.slice(3), '/work');
          args.push('-o', outputPath);
          continue;
        }
        if (a.indexOf('--output=') === 0) {
          hasOutputFlag = true;
          outputPath = normalizePath(a.slice(9), '/work');
          args.push('-o', outputPath);
          continue;
        }
        if (a.endsWith('.o')) hasAnyObj = true;
        if (a.endsWith('.a') || a.indexOf('-l') === 0) hasAnyArchiveOrLib = true;
        args.push(a);
      }
      if (!hasOutputFlag) {
        args.splice(1, 0, '-o', outputPath);
      }
      if (!hasAnyObj) {
        for (var j = 0; j < objPaths.length; j++) args.push(objPaths[j]);
      }
      if (!hasAnyArchiveOrLib && archivePaths.length > 0) {
        var dirs = Object.create(null);
        for (var k = 0; k < archivePaths.length; k++) {
          var d = dirname(archivePaths[k]);
          if (!dirs[d]) {
            dirs[d] = true;
            args.push('-L' + d);
          }
        }
        var sorted = sortArchivesForLink(archivePaths);
        for (var m = 0; m < sorted.length; m++) args.push(sorted[m]);
      }
      return { args: args, outputPath: outputPath };
    }

    // Default canonical wasm32-js link arguments matching Wasm_CJNATIVE.cj
    args.push(
      'wasm-ld',
      '-o', outputPath,
      '--fatal-warnings',
      '--strip-all',
      '--compress-relocations',
      '--no-entry',
      '--export=__wasm_call_ctors'
    );
    if (!opts.freestanding) {
      args.push(
        '--export=CJ_MRT_CjRuntimeInit',
        '--export=CJ_MRT_PreInitializePackage',
        '--export=malloc',
        '--export=free'
      );
    }
    if (opts.outputType !== 'dylib') {
      args.push('--export=_start');
    }
    args.push('-z', 'stack-size=1048576', '--stack-first');

    var seenDirs = Object.create(null);
    for (var n = 0; n < archivePaths.length; n++) {
      var dir = dirname(archivePaths[n]);
      if (!seenDirs[dir]) {
        seenDirs[dir] = true;
        args.push('-L' + dir);
      }
    }
    for (var p = 0; p < objPaths.length; p++) args.push(objPaths[p]);
    var orderedArchives = sortArchivesForLink(archivePaths);
    for (var q = 0; q < orderedArchives.length; q++) args.push(orderedArchives[q]);

    return { args: args, outputPath: outputPath };
  }

  var mountedArchiveCache = Object.create(null);
  var callSeq = 0;

  Module.version = function () {
    return UTF8ToString(_cj_llvm_wasm_version());
  };

  Module.mountFiles = function (files) {
    var mounted = [];
    if (!Array.isArray(files)) return mounted;
    for (var i = 0; i < files.length; i++) {
      var f = files[i];
      if (!f || !f.path) continue;
      var full = normalizePath(f.path, '/sdk');
      var bytes = toUint8Array(f.bytes !== undefined ? f.bytes : f.content);
      var cached = mountedArchiveCache[full];
      if (!cached || cached.len !== bytes.byteLength ||
          (bytes.byteLength > 0 &&
            (cached.first !== bytes[0] || cached.last !== bytes[bytes.byteLength - 1]))) {
        mkdirp(FS, dirname(full));
        FS.writeFile(full, bytes);
        mountedArchiveCache[full] = {
          len: bytes.byteLength,
          first: bytes.byteLength ? bytes[0] : 0,
          last: bytes.byteLength ? bytes[bytes.byteLength - 1] : 0,
        };
      }
      mounted.push(full);
    }
    return mounted;
  };

  Module.compileIrToObject = function (req) {
    var t0 = nowMs();
    _cj_llvm_wasm_init();
    var workDir = '/work/run_' + (++callSeq);
    mkdirp(FS, workDir);

    var irName = (req && req.name) ? String(req.name) : 'module.ll';
    var irPath = normalizePath(irName, workDir);
    var objPath = workDir + '/out.o';
    mkdirp(FS, dirname(irPath));
    FS.writeFile(irPath, toUint8Array(req.content));

    var triple = String((req && req.triple) || 'wasm32-unknown-unknown');
    var cpu = String((req && req.cpu) || 'generic');
    var features = Array.isArray(req && req.wasmFeatures)
      ? req.wasmFeatures.join(',')
      : String((req && req.wasmFeatures != null) ? req.wasmFeatures : DEFAULT_WASM_FEATURES);
    var optLevel = String((req && req.optLevel) || 'O2');
    var pipeline = resolvePipeline(optLevel, req && req.pipeline, !!(req && req.freestanding));
    var cgLevel = optLevelToCgLevel(optLevel);
    var verifyIr = (req && req.verifyIr === false) ? 0 : 1;
    var useLegacyEh = (req && req.useLegacyEh === false) ? 0 : 1;

    var ptrs = [];
    var rc = 1;
    var stderr = '';
    var optMs = 0;
    var codegenMs = 0;
    try {
      var pIr = allocCString(irPath); ptrs.push(pIr);
      var pObj = allocCString(objPath); ptrs.push(pObj);
      var pTriple = allocCString(triple); ptrs.push(pTriple);
      var pCpu = allocCString(cpu); ptrs.push(pCpu);
      var pFeat = allocCString(features); ptrs.push(pFeat);
      var pPipe = allocCString(pipeline); ptrs.push(pPipe);
      rc = _cj_llvm_wasm_compile_ir(
        pIr, pObj, pTriple, pCpu, pFeat, pPipe, cgLevel, verifyIr, useLegacyEh
      );
      stderr = UTF8ToString(_cj_llvm_wasm_last_stderr());
      optMs = _cj_llvm_wasm_last_opt_ms();
      codegenMs = _cj_llvm_wasm_last_codegen_ms();
    } finally {
      for (var i = 0; i < ptrs.length; i++) _free(ptrs[i]);
    }

    var objBytes = null;
    if (rc === 0) {
      objBytes = FS.readFile(objPath, { encoding: 'binary' }).slice();
    }
    try { FS.unlink(irPath); } catch (_) {}
    try { FS.unlink(objPath); } catch (_) {}
    try { FS.rmdir(workDir); } catch (_) {}

    return {
      ok: rc === 0,
      objBytes: objBytes,
      stderr: stderr,
      stats: {
        optLevel: optLevel,
        pipeline: pipeline,
        wasmFeatures: features,
        optMs: optMs,
        codegenMs: codegenMs,
        totalMs: nowMs() - t0,
        objBytes: objBytes ? objBytes.byteLength : 0,
      },
    };
  };

  Module.linkObjects = function (ldArgs, outputPath) {
    var t0 = nowMs();
    _cj_llvm_wasm_init();
    var outPath = normalizePath(outputPath || '/work/out.wasm', '/work');
    mkdirp(FS, dirname(outPath));
    try { FS.unlink(outPath); } catch (_) {}

    var argPtrs = [];
    var argvPtr = 0;
    var rc = 1;
    var stderr = '';
    var stdout = '';
    try {
      argvPtr = _malloc(ldArgs.length * 4);
      for (var i = 0; i < ldArgs.length; i++) {
        var p = allocCString(ldArgs[i]);
        argPtrs.push(p);
        HEAP32[(argvPtr >> 2) + i] = p;
      }
      rc = _cj_llvm_wasm_link(ldArgs.length, argvPtr);
      stderr = UTF8ToString(_cj_llvm_wasm_last_stderr());
      stdout = UTF8ToString(_cj_llvm_wasm_last_stdout());
    } catch (e) {
      stderr = UTF8ToString(_cj_llvm_wasm_last_stderr()) || String(e && e.message ? e.message : e);
      rc = 1;
    } finally {
      _cj_llvm_wasm_cleanup_lld();
      for (var j = 0; j < argPtrs.length; j++) _free(argPtrs[j]);
      if (argvPtr) _free(argvPtr);
    }

    var wasmBytes = null;
    if (rc === 0) {
      try {
        wasmBytes = FS.readFile(outPath, { encoding: 'binary' }).slice();
      } catch (e) {
        rc = 1;
        stderr += (stderr ? '\n' : '') + 'error: wasm-ld succeeded but output file not found: ' + outPath;
      }
    }
    try { FS.unlink(outPath); } catch (_) {}

    return {
      ok: rc === 0,
      wasmBytes: wasmBytes,
      stderr: stderr,
      stdout: stdout,
      linkMs: nowMs() - t0,
    };
  };

  Module.compileAndLink = function (req) {
    var tTotal = nowMs();
    _cj_llvm_wasm_init();
    req = req || {};

    var irFiles = Array.isArray(req.irFiles) ? req.irFiles : [];
    var objectFiles = Array.isArray(req.objectFiles) ? req.objectFiles : [];
    if (irFiles.length === 0 && objectFiles.length === 0) {
      return {
        ok: false,
        wasmBytes: null,
        stderr: 'error: compileAndLink requires at least one irFiles or objectFiles entry',
        stdout: '',
        stats: { totalMs: nowMs() - tTotal },
      };
    }

    var runId = ++callSeq;
    var workDir = '/work/job_' + runId;
    mkdirp(FS, workDir);
    var cleanupPaths = [];

    var optLevel = String(req.optLevel || 'O2');
    var pipeline = resolvePipeline(optLevel, req.pipeline, !!req.freestanding);
    var triple = String(req.triple || 'wasm32-unknown-unknown');
    var cpu = String(req.cpu || 'generic');
    var features = Array.isArray(req.wasmFeatures)
      ? req.wasmFeatures.join(',')
      : String(req.wasmFeatures != null ? req.wasmFeatures : DEFAULT_WASM_FEATURES);
    var cgLevel = optLevelToCgLevel(optLevel);
    var verifyIr = req.verifyIr === false ? 0 : 1;
    var useLegacyEh = req.useLegacyEh === false ? 0 : 1;

    var stderrParts = [];
    var objPaths = [];
    var returnedObjects = [];
    var totalOptMs = 0;
    var totalCodegenMs = 0;
    var totalObjBytes = 0;

    try {
      // 1. Mount any archive files (.a / .o libraries) in MEMFS (cached across calls)
      var archivePaths = Module.mountFiles(req.archiveFiles || []);

      // 2. Write any prebuilt object files
      for (var oi = 0; oi < objectFiles.length; oi++) {
        var of = objectFiles[oi];
        var oPath = normalizePath(of.name || ('extra_' + oi + '.o'), workDir);
        mkdirp(FS, dirname(oPath));
        var oBytes = toUint8Array(of.bytes !== undefined ? of.bytes : of.content);
        FS.writeFile(oPath, oBytes);
        cleanupPaths.push(oPath);
        objPaths.push(oPath);
        totalObjBytes += oBytes.byteLength;
      }

      // 3. Compile each IR file (.ll or .bc) -> .o via Cangjie passes + LLVM WebAssembly backend
      for (var i = 0; i < irFiles.length; i++) {
        var ir = irFiles[i];
        var irName = (ir && ir.name) ? String(ir.name) : ('unit_' + i + '.ll');
        var irPath = normalizePath(irName, workDir);
        var baseName = irPath.slice(irPath.lastIndexOf('/') + 1).replace(/\.(ll|bc)$/i, '');
        var objPath = workDir + '/' + baseName + '_' + i + '.o';
        mkdirp(FS, dirname(irPath));
        FS.writeFile(irPath, toUint8Array(ir.content));
        cleanupPaths.push(irPath, objPath);

        var ptrs = [];
        var rc = 1;
        try {
          var pIr = allocCString(irPath); ptrs.push(pIr);
          var pObj = allocCString(objPath); ptrs.push(pObj);
          var pTriple = allocCString(triple); ptrs.push(pTriple);
          var pCpu = allocCString(cpu); ptrs.push(pCpu);
          var pFeat = allocCString(features); ptrs.push(pFeat);
          var pPipe = allocCString(pipeline); ptrs.push(pPipe);
          rc = _cj_llvm_wasm_compile_ir(
            pIr, pObj, pTriple, pCpu, pFeat, pPipe, cgLevel, verifyIr, useLegacyEh
          );
          var diag = UTF8ToString(_cj_llvm_wasm_last_stderr());
          if (diag) stderrParts.push(diag);
          totalOptMs += _cj_llvm_wasm_last_opt_ms();
          totalCodegenMs += _cj_llvm_wasm_last_codegen_ms();
        } finally {
          for (var p = 0; p < ptrs.length; p++) _free(ptrs[p]);
        }

        if (rc !== 0) {
          return {
            ok: false,
            wasmBytes: null,
            stderr: stderrParts.join('\n').trim(),
            stdout: '',
            stats: {
              irCount: irFiles.length,
              archiveCount: archivePaths.length,
              optLevel: optLevel,
              pipeline: pipeline,
              wasmFeatures: features,
              optMs: totalOptMs,
              codegenMs: totalCodegenMs,
              linkMs: 0,
              totalMs: nowMs() - tTotal,
              objBytes: totalObjBytes,
              wasmBytes: 0,
            },
          };
        }

        var st = FS.stat(objPath);
        totalObjBytes += st.size;
        objPaths.push(objPath);
        if (req.returnObjects) {
          returnedObjects.push({
            name: baseName + '.o',
            bytes: FS.readFile(objPath, { encoding: 'binary' }).slice(),
          });
        }
      }

      // 4. Link .o + .a archives via real lld::wasm::link (wasm-ld)
      var built = buildLinkArgs(req.ldArgs, objPaths, archivePaths, {
        outputPath: req.outputPath || (workDir + '/out.wasm'),
        freestanding: !!req.freestanding,
        outputType: req.outputType || 'exe',
      });
      var linkRes = Module.linkObjects(built.args, built.outputPath);
      if (linkRes.stderr) stderrParts.push(linkRes.stderr);

      var out = {
        ok: linkRes.ok,
        wasmBytes: linkRes.wasmBytes,
        stderr: stderrParts.join('\n').trim(),
        stdout: linkRes.stdout || '',
        stats: {
          irCount: irFiles.length,
          archiveCount: archivePaths.length,
          optLevel: optLevel,
          pipeline: pipeline,
          wasmFeatures: features,
          optMs: totalOptMs,
          codegenMs: totalCodegenMs,
          linkMs: linkRes.linkMs,
          totalMs: nowMs() - tTotal,
          objBytes: totalObjBytes,
          wasmBytes: linkRes.wasmBytes ? linkRes.wasmBytes.byteLength : 0,
        },
      };
      if (req.returnObjects) out.objects = returnedObjects;
      return out;
    } finally {
      for (var c = 0; c < cleanupPaths.length; c++) {
        try { FS.unlink(cleanupPaths[c]); } catch (_) {}
      }
      try { FS.rmdir(workDir); } catch (_) {}
    }
  };
})();

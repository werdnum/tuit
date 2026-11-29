/**
 * Audits compiled iOS/watchOS object files to catch Swift 6 `MainActor` runtime-isolation traps
 * on Objective-C callback blocks.
 *
 * Why this exists:
 * `ios/Project.swift` enables `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`. When `@MainActor`
 * code passes a closure (or method reference) to an Objective-C API whose block parameter is not
 * annotated `NS_SWIFT_SENDABLE` (such as `BGTaskScheduler.register`, `BGTask.expirationHandler`,
 * `WCSession.sendMessage`, `WKApplication.scheduleBackgroundRefresh`, or
 * `ASWebAuthenticationSession.init`), Swift 6 silently accepts the call under SE-0423 without a
 * compiler warning and emits a dynamic `swift_task_isCurrentExecutor` check on closure entry. If
 * the framework invokes that block off the main queue, the app crashes with `EXC_BREAKPOINT` /
 * `_dispatch_assert_queue_fail`.
 *
 * Marking the callback `@Sendable` or registering it from a `nonisolated` function prevents Swift
 * from emitting the dynamic `MainActor` check. This audit inspects the compiled `.o` files for
 * all app and widget targets so a future callback cannot silently reintroduce this crash.
 */

import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

export interface CallbackIsolationViolation {
  target: string;
  objectFile: string;
  caller: string;
  callback: string;
  demangledCaller?: string;
  demangledCallback?: string;
}

const FUNCTION_HEADER_RE = /^([A-Za-z0-9_.$]+):$/;
const SWIFT_SYMBOL_RE = /(_\$s[A-Za-z0-9_]+)/g;
const SWIFT_TO_OBJC_BLOCK_THUNK_RE =
  /_\$s[A-Za-z0-9_]*Ieg[A-Za-z0-9]*_[A-Za-z0-9_]*IeyB[A-Za-z0-9]*_TR\b/;
const EXECUTOR_CHECK_RE =
  /\b_?(?:swift_task_isCurrentExecutor|swift_task_reportUnexpectedExecutor|swift_task_checkIsolated)\w*\b/;
const ADDRESS_TAKEN_RE = /^\s*[0-9a-f]+:\s+.*\b(?:adrp|add|lea[ql]?)\b.*(_\$s[A-Za-z0-9_]+)/;
const CALL_INSTRUCTION_RE = /^\s*[0-9a-f]+:\s+.*\b(?:bl|callq?|b|jmp)\b.*(_\$s[A-Za-z0-9_]+)/;

/**
 * Swift mangled suffixes that cannot be a synchronous escaping Objective-C callback:
 * - `XEfU\d*_`: non-escaping closure (e.g. `Array.map`, `SwiftUI.VStack` builders)
 * - `YacfU\d*_`: `async` closure (e.g. `Task { ... }` body)
 * - `TY\d+_` / `TQ\d+_` / `Tu`: async split/resume functions and async function pointers
 * - `W[A-Za-z]{1,2}`: value witness / protocol witness helpers
 *
 * Note: `@Sendable` closures (`YbcfU\d*_`) are intentionally NOT ignored here—an explicitly
 * `@MainActor @Sendable` closure still carries a dynamic executor check and must be flagged,
 * while nonisolated `@Sendable` closures pass naturally because they are not in `executorChecked`.
 */
function isIgnoredTargetSymbol(sym: string): boolean {
  return (
    /(?:XEfU|YacfU)\d*_?$/.test(sym) ||
    /(?:TY\d+_|TQ\d+_|Tu|W[A-Za-z]{1,2}|fD|fd|fZ|N|Mn|Ma)$/.test(sym)
  );
}

/**
 * Parses `xcrun objdump --macho -d` output for a single object file and returns any Swift
 * callbacks bridged into an Objective-C block that contain a dynamic actor-isolation check.
 */
export function findBridgedMainActorCallbacks(
  disassembly: string,
): Array<{ caller: string; callback: string }> {
  const functions = new Map<string, string[]>();
  let currentFn: string | null = null;

  for (const line of disassembly.split("\n")) {
    const header = FUNCTION_HEADER_RE.exec(line);
    if (header?.[1]) {
      currentFn = header[1];
      functions.set(currentFn, []);
    } else if (currentFn) {
      functions.get(currentFn)?.push(line);
    }
  }

  // 1. Functions containing a dynamic Swift concurrency executor check.
  const executorChecked = new Set<string>();
  for (const [fn, lines] of functions) {
    if (lines.some((line) => EXECUTOR_CHECK_RE.test(line))) {
      executorChecked.add(fn);
    }
  }

  // 2. Functions that directly construct an Objective-C block from a Swift closure.
  const directBlockBridges = new Set<string>();
  for (const [fn, lines] of functions) {
    if (SWIFT_TO_OBJC_BLOCK_THUNK_RE.test(fn)) continue;
    if (
      lines.some(
        (line) => line.includes("_NSConcreteStackBlock") || SWIFT_TO_OBJC_BLOCK_THUNK_RE.test(line),
      )
    ) {
      directBlockBridges.add(fn);
    }
  }

  // 3. Imported Objective-C wrappers (`_$sSo...`, e.g. `ASWebAuthenticationSession.init...cfC`
  //    calling `...cfcTO`) that allocate the Objective-C block on behalf of their Swift caller.
  const objcBlockWrappers = new Set<string>(
    [...directBlockBridges].filter((fn) => fn.startsWith("_$sSo")),
  );
  let changed = true;
  while (changed) {
    changed = false;
    for (const [fn, lines] of functions) {
      if (!fn.startsWith("_$sSo") || objcBlockWrappers.has(fn)) continue;
      for (const line of lines) {
        const call = CALL_INSTRUCTION_RE.exec(line);
        if (call?.[1] && objcBlockWrappers.has(call[1])) {
          objcBlockWrappers.add(fn);
          changed = true;
          break;
        }
      }
    }
  }

  // 4. Swift functions that bridge a callback to Objective-C (either directly or via an ObjC
  //    wrapper like `ASWebAuthenticationSession.init`).
  const callers = new Set<string>();
  for (const [fn, lines] of functions) {
    if (fn.startsWith("_$sSo") || SWIFT_TO_OBJC_BLOCK_THUNK_RE.test(fn)) continue;
    if (directBlockBridges.has(fn)) {
      callers.add(fn);
      continue;
    }
    for (const line of lines) {
      const call = CALL_INSTRUCTION_RE.exec(line);
      if (call?.[1] && objcBlockWrappers.has(call[1])) {
        callers.add(fn);
        break;
      }
    }
  }

  // 5. Inspect every function/closure whose address is taken in each block-bridging caller,
  //    following partial-apply forwarders (`...TA`) to the underlying callback body.
  const violations: Array<{ caller: string; callback: string }> = [];
  const seen = new Set<string>();

  for (const caller of callers) {
    const lines = functions.get(caller) ?? [];
    const seeds = new Set<string>();
    for (const line of lines) {
      const addr = ADDRESS_TAKEN_RE.exec(line);
      if (addr?.[1] && addr[1] !== caller) {
        seeds.add(addr[1]);
      }
    }

    for (const seed of seeds) {
      const stack: Array<{ sym: string; depth: number }> = [{ sym: seed, depth: 0 }];
      const visited = new Set<string>();
      while (stack.length > 0) {
        const next = stack.pop();
        if (!next || visited.has(next.sym) || next.depth > 3) continue;
        visited.add(next.sym);

        if (isIgnoredTargetSymbol(next.sym)) continue;

        if (executorChecked.has(next.sym)) {
          const key = `${caller}::${next.sym}`;
          if (!seen.has(key)) {
            seen.add(key);
            violations.push({ caller, callback: next.sym });
          }
          continue;
        }

        if (next.sym.endsWith("TA")) {
          const forwarderLines = functions.get(next.sym) ?? [];
          for (const line of forwarderLines) {
            for (const match of line.matchAll(SWIFT_SYMBOL_RE)) {
              const ref = match[1];
              if (ref && ref !== next.sym) {
                stack.push({ sym: ref, depth: next.depth + 1 });
              }
            }
          }
        }
      }
    }
  }

  return violations;
}

function demangleSymbols(symbols: string[]): Map<string, string> {
  if (symbols.length === 0) return new Map();
  const stripped = symbols.map((s) => s.replace(/^_/, ""));
  const out = execFileSync("xcrun", ["swift-demangle", "-compact"], {
    input: `${stripped.join("\n")}\n`,
    encoding: "utf8",
  });
  const lines = out.trimEnd().split("\n");
  const result = new Map<string, string>();
  for (let i = 0; i < symbols.length; i += 1) {
    const sym = symbols[i];
    if (sym) result.set(sym, lines[i] ?? sym);
  }
  return result;
}

function collectObjectFiles(
  derivedDataPath: string,
): Array<{ target: string; objectFile: string }> {
  const intermediates = path.join(derivedDataPath, "Build/Intermediates.noindex/Tuit.build");
  if (!fs.existsSync(intermediates)) {
    throw new Error(`No Tuit build intermediates found at ${intermediates}`);
  }

  const results: Array<{ target: string; objectFile: string }> = [];
  for (const configDir of fs.readdirSync(intermediates).sort()) {
    const configPath = path.join(intermediates, configDir);
    if (!fs.statSync(configPath).isDirectory()) continue;

    for (const targetDir of fs.readdirSync(configPath).sort()) {
      if (!targetDir.endsWith(".build")) continue;
      const target = targetDir.replace(/\.build$/, "");
      if (target.endsWith("Tests")) continue;

      const objectsNormal = path.join(configPath, targetDir, "Objects-normal");
      if (!fs.existsSync(objectsNormal)) continue;

      const archs = fs
        .readdirSync(objectsNormal)
        .filter((d) => fs.statSync(path.join(objectsNormal, d)).isDirectory());
      const arch = archs.includes("arm64") ? "arm64" : archs[0];
      if (!arch) continue;

      const archDir = path.join(objectsNormal, arch);
      for (const file of fs.readdirSync(archDir).sort()) {
        if (!file.endsWith(".o")) continue;
        results.push({ target, objectFile: path.join(archDir, file) });
      }
    }
  }
  return results;
}

export function auditObjCCallbacks(derivedDataPath: string): {
  checkedFiles: number;
  targets: string[];
  violations: CallbackIsolationViolation[];
} {
  const objects = collectObjectFiles(derivedDataPath);
  if (objects.length === 0) {
    throw new Error(`Found 0 compiled object files under ${derivedDataPath}`);
  }

  const violations: CallbackIsolationViolation[] = [];
  const targets = new Set<string>();

  for (const { target, objectFile } of objects) {
    targets.add(target);
    // Fast path: skip object files whose symbol table has neither an ObjC stack block nor a
    // Swift-to-ObjC block thunk. Swift emits imported ObjC thunks into the caller's object file,
    // so any bridged callback in this TU leaves at least one of those symbols in the string table.
    const raw = fs.readFileSync(objectFile);
    if (!raw.includes("_NSConcreteStackBlock") && !raw.includes("IeyB")) continue;
    const disassembly = execFileSync("xcrun", ["objdump", "--macho", "-d", objectFile], {
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
    });
    for (const hit of findBridgedMainActorCallbacks(disassembly)) {
      violations.push({
        target,
        objectFile: path.basename(objectFile),
        caller: hit.caller,
        callback: hit.callback,
      });
    }
  }

  if (violations.length > 0) {
    const unique = [...new Set(violations.flatMap((v) => [v.caller, v.callback]))];
    const demangled = demangleSymbols(unique);
    for (const v of violations) {
      v.demangledCaller = demangled.get(v.caller) ?? v.caller;
      v.demangledCallback = demangled.get(v.callback) ?? v.callback;
    }
  }

  return {
    checkedFiles: objects.length,
    targets: [...targets].sort(),
    violations,
  };
}

const EXPECTED_TARGETS = ["Tuit", "TuitWatch", "TuitWatchWidgets", "TuitWidgets"];

export function assertNoObjCCallbackIsolationTraps(derivedDataPath: string): void {
  const { checkedFiles, targets, violations } = auditObjCCallbacks(derivedDataPath);
  const missing = EXPECTED_TARGETS.filter((t) => !targets.includes(t));
  if (missing.length > 0) {
    throw new Error(
      `ObjC callback actor-isolation audit missing compiled targets: ${missing.join(", ")} (found: ${targets.join(", ")})`,
    );
  }
  if (violations.length === 0) {
    console.log(
      `ObjC callback actor-isolation audit passed (${checkedFiles} object files across ${targets.join(", ")}).`,
    );
    return;
  }

  const lines = [
    `Found ${violations.length} Objective-C callback(s) with dynamic MainActor isolation checks:`,
  ];
  for (const v of violations) {
    lines.push(
      `  - [${v.target}] ${v.objectFile}: ${v.demangledCaller ?? v.caller}\n      -> ${v.demangledCallback ?? v.callback}`,
    );
  }
  lines.push(
    "Fix: mark the callback closure `@Sendable` or register it from a `nonisolated` function so",
    "Swift 6 default MainActor isolation does not insert a runtime main-queue assertion that",
    "crashes when the OS invokes the block on a background queue.",
  );
  throw new Error(lines.join("\n"));
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  const derivedData =
    process.argv[2] ?? process.env.TUIT_IOS_DERIVED_DATA ?? "/tmp/tuit-offline-derived";
  assertNoObjCCallbackIsolationTraps(derivedData);
}

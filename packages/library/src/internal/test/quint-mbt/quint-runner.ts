import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { type ModelState, parseItfTrace } from "./itf-parser";

export type QuintTraceSpec = Readonly<{
  specPath: string;
  mainModule: string;
  maxSeq: number;
  nTraces: number;
  maxSteps: number;
  seed: number;
}>;

export type QuintTrace = Readonly<{
  name: string;
  states: readonly ModelState[];
}>;

export function resolveQuintCommand(rawEnv?: string): Readonly<{
  executable: string;
  prefixArgs: readonly string[];
}> {
  const raw = (rawEnv ?? process.env.QUINT_CMD ?? "quint").trim();
  if (raw.length === 0) {
    throw new Error("QUINT_CMD must not be empty");
  }
  const parts = raw.split(/\s+/);
  return Object.freeze({
    executable: parts[0],
    prefixArgs: Object.freeze(parts.slice(1)),
  });
}

export function generateQuintTraces(
  spec: QuintTraceSpec,
): readonly QuintTrace[] {
  const { executable, prefixArgs } = resolveQuintCommand();
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "quint-mbt-"));
  const outPattern = path.join(tmpDir, "trace_{seq}.itf.json");
  const args = [
    ...prefixArgs,
    "run",
    spec.specPath,
    `--main=${spec.mainModule}`,
    "--init=init",
    "--step=stepMbt",
    "--invariant=safety",
    "--mbt",
    `--max-samples=${spec.nTraces}`,
    `--n-traces=${spec.nTraces}`,
    `--max-steps=${spec.maxSteps}`,
    `--seed=${spec.seed}`,
    "--verbosity=1",
    `--out-itf=${outPattern}`,
  ];

  try {
    try {
      execFileSync(executable, args, {
        cwd: path.dirname(spec.specPath),
        env: {
          ...process.env,
          FORCE_COLOR: "0",
          NO_COLOR: "1",
        },
        encoding: "utf8",
        stdio: ["ignore", "pipe", "pipe"],
        shell: false,
      });
    } catch (cause) {
      const err = cause as {
        status?: number | null;
        stdout?: string;
        stderr?: string;
        message?: string;
      };
      throw new Error(
        `quint command failed (cmd=${executable} ${args.join(" ")}, status=${String(err.status ?? "unknown")}): ${err.message ?? String(cause)}\nstdout:\n${err.stdout ?? ""}\nstderr:\n${err.stderr ?? ""}`,
      );
    }

    const traces: QuintTrace[] = [];
    for (let i = 0; i < spec.nTraces; i++) {
      const fileName = `trace_${i}.itf.json`;
      const filePath = path.join(tmpDir, fileName);
      if (!fs.existsSync(filePath)) {
        throw new Error(
          `expected Quint ITF trace file not found: ${fileName} (main=${spec.mainModule})`,
        );
      }
      const jsonText = fs.readFileSync(filePath, "utf8");
      traces.push(
        Object.freeze({
          name: fileName,
          states: parseItfTrace(jsonText, spec.mainModule, spec.maxSeq),
        }),
      );
    }
    return Object.freeze(traces);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

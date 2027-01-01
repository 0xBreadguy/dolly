// `strobe bench perf/dolly.bench.ts --head . --check` runs each Dolly benchmark once.
// `--base <ref> --head . --noworse 2%` compares two builds (e.g. before/after DoF shader changes).
import { mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { bench, cli } from "@hona/strobe"
import config from "../strobe.json"

let scratchDir = ""
let stageScored = ""
let stageVideo = ""

function q(p: string): string {
  return `'${p.replaceAll("'", "'\\''")}'`
}

export default bench({
  // strobe runs a `cli()` target's own `build`, not the one in strobe.json, so pass it through.
  targets: { dolly: cli(undefined, { build: config.build.command }) },
  async setup(ctx) {
    scratchDir = mkdtempSync(join(tmpdir(), "dolly-strobe-"))
    stageScored = join(scratchDir, "stage-scored")
    stageVideo = join(scratchDir, "stage-video")
    await ctx.exec(
      `./zig-out/bin/dolly init ${q(stageScored)} --preset macro_reveal --scored --duration 4 --fps 60`,
    )
    await ctx.exec(
      `./zig-out/bin/dolly init ${q(stageVideo)} --preset macro_reveal --duration 2 --fps 24`,
    )
  },
  teardown() {
    if (scratchDir) {
      rmSync(scratchDir, { recursive: true, force: true })
      scratchDir = ""
      stageScored = ""
      stageVideo = ""
    }
  },
  cases: {
    render_4k_still: {
      primary: "run.duration",
      metrics: ["cpu.work", "memory.peak"],
      run: (ctx) =>
        ctx.exec(
          `./zig-out/bin/dolly render ${q(stageScored)} --4k --still 0.5 --taps 256 --out ${q(join(scratchDir, "still-4k.png"))}`,
        ),
    },
    render_4k_transparent_still: {
      primary: "run.duration",
      metrics: ["cpu.work", "memory.peak"],
      run: (ctx) =>
        ctx.exec(
          `./zig-out/bin/dolly render ${q(stageScored)} --4k --still 3.6 --taps 256 --transparent --out ${q(join(scratchDir, "still-4k-alpha.png"))}`,
        ),
    },
    render_4k_clip: {
      primary: "run.duration",
      metrics: ["cpu.work", "memory.peak"],
      run: (ctx) =>
        ctx.exec(
          `./zig-out/bin/dolly render ${q(stageVideo)} --4k --codec h264 --taps 64 --no-verify-cues --out ${q(join(scratchDir, "clip-4k.mp4"))}`,
        ),
    },
    bounce_scored: {
      primary: "cpu.work",
      metrics: ["run.duration", "memory.peak"],
      run: (ctx) =>
        ctx.exec(
          `./zig-out/bin/dolly bounce ${q(stageScored)} --sound-sheet ${q(join(scratchDir, "sound-sheet.png"))}`,
        ),
    },
  },
})

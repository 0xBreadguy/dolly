// From the checkout root: zig build tear-host && tear test test/tear/dolly_mcp.tear.ts --runs 200
import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import { decodeSystemReply, encodeSystemRequest, TEAR_EPOCH_NS, type SystemRequest } from "@anomaly/tear/host/system";

type Target = "live" | "headless";
type JsonObj = Record<string, unknown>;

type Command =
  | { op: "mcp"; target: Target; tool: string; args: JsonObj; tag?: string }
  | { op: "live_socket"; payload: JsonObj; tag: string }
  | { op: "human_toggle_policy" }
  | { op: "human_set_dragging"; dragging: boolean; kind?: "picture" | "scrub" }
  | { op: "human_user_edit"; delta: number }
  | { op: "human_undo" }
  | { op: "human_redo" }
  | { op: "live_flush_disk" }
  | { op: "set_headless_save_fail"; enabled: boolean };

type LiveObs = {
  policy: "co_direct" | "inspect";
  user_dragging: boolean;
  focal_length_mm: number;
  aperture_fstop: number;
  bloom_intensity: number;
  playhead_sec: number;
  frame: number;
  stage_hash: string;
  undo_len: number;
  redo_len: number;
  undo_hash: string;
  redo_hash: string;
  last_undo_source: string | null;
  batch_depth: number;
  scroll_y: number;
  dirty: boolean;
  has_bloom_node: boolean;
  disk_has_solo: boolean;
  disk_schema_version: string;
};

type HeadlessObs = {
  save_fail: boolean;
  focal_length_mm: number;
  app_focal_length_mm: number;
  duration_sec: number;
  stage_hash: string;
  app_stage_hash: string;
  dirty: boolean;
  app_dirty: boolean;
  app_undo_len: number;
  app_redo_len: number;
  app_batch_depth: number;
  schema_version: string;
  disk_schema_version: string;
  disk_has_solo: boolean;
  disk_focal_length_mm: number;
};

type Observation = {
  live: LiveObs;
  headless: HeadlessObs;
};

type McpPayload = {
  ok?: boolean;
  error?: string;
  reason?: string;
  failed_step?: number;
  steps_executed?: number;
  nodes?: { id: string; value?: string }[];
  stage?: { schema_version?: string };
};

type Reply = {
  ok?: boolean;
  is_error?: boolean;
  payload?: McpPayload;
  policy?: string;
  user_dragging?: boolean;
  applied?: boolean;
  headless_save_fail?: boolean;
};

function start() {
  const path = fileURLToPath(new URL("../../zig-out/bin/dolly-tear-host", import.meta.url));
  const child = spawn(path, [], { stdio: ["pipe", "pipe", "inherit"] });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const exited = new Promise<number | null>((resolve, reject) => {
    child.once("error", reject);
    child.once("close", resolve);
  });
  let id = 0;
  async function call<T>(request: SystemRequest): Promise<T> {
    child.stdin.write(encodeSystemRequest(++id, request));
    const line = await lines.next();
    if (line.done) throw new Error("dolly-tear-host stopped during " + request.op);
    const frame = decodeSystemReply(line.value);
    if (frame.id !== id) throw new Error("Out-of-order host reply");
    if (!frame.ok) throw new Error(frame.error.message);
    return ("result" in frame ? frame.result : undefined) as T;
  }
  async function stop() {
    child.stdin.end();
    if ((await exited) !== 0) throw new Error("dolly-tear-host exited unsuccessfully");
  }
  return { call, stop };
}

const node = "dolly";
const nowNs = TEAR_EPOCH_NS;
const dolly = host<ReturnType<typeof start>, Command, Reply, Observation>({
  async open(ctx) {
    const app = start();
    try {
      await app.call({
        op: "open",
        nodes: [node],
        seed: ctx.seed,
        dataDir: ctx.dataDir,
        nowNs,
        urls: {},
        bug: ctx.bug ?? null,
        restart: false,
      });
      return app;
    } catch (error) {
      await app.stop();
      throw error;
    }
  },
  act: (app, action) => app.call<Reply>({ op: "act", node, nowNs, schedules: {}, action }),
  observe: (app) => app.call<Observation>({ op: "settle", node, nowNs }),
  async close(app) {
    try {
      await app.call({ op: "close" });
    } finally {
      await app.stop();
    }
  },
});

const batch17Steps = Array.from({ length: 17 }, () => ({
  action: "adjust",
  target: "lens.focal_length",
  delta: 1,
}));

function liveMcp(tool: string, args: JsonObj, tag: string, weight = 1): Choice<Command> {
  return choice<Command>({ op: "mcp", target: "live", tool, args, tag }, weight);
}

function liveSocket(payload: JsonObj, tag: string, weight = 1): Choice<Command> {
  return choice<Command>({ op: "live_socket", payload, tag }, weight);
}

function headlessMcp(tool: string, args: JsonObj, tag: string, weight = 1): Choice<Command> {
  return choice<Command>({ op: "mcp", target: "headless", tool, args, tag }, weight);
}

function assertLiveUnchanged(before: LiveObs, after: LiveObs, name: string) {
  expect(
    {
      stage_hash: after.stage_hash,
      undo_len: after.undo_len,
      redo_len: after.redo_len,
      undo_hash: after.undo_hash,
      redo_hash: after.redo_hash,
      playhead_sec: after.playhead_sec,
      policy: after.policy,
    },
    name,
  ).toEqual({
    stage_hash: before.stage_hash,
    undo_len: before.undo_len,
    redo_len: before.redo_len,
    undo_hash: before.undo_hash,
    redo_hash: before.redo_hash,
    playhead_sec: before.playhead_sec,
    policy: before.policy,
  });
}

type State = {
  before: Observation | null;
  hitInspectRefusal: boolean;
  hitDragRefusal: boolean;
  hitBudgetRefusal: boolean;
  hitAtomicRollbackWithRedo: boolean;
  hitSoloRejected: boolean;
  hitV1EditPreserved: boolean;
  hitSaveFailRollback: boolean;
};

export default test<Command, State, { dolly: typeof dolly }>({
  id: "dolly-mcp-codirector",
  maxSteps: 28,
  hosts: { dolly },
  state: () => ({
    before: null,
    hitInspectRefusal: false,
    hitDragRefusal: false,
    hitBudgetRefusal: false,
    hitAtomicRollbackWithRedo: false,
    hitSoloRejected: false,
    hitV1EditPreserved: false,
    hitSaveFailRollback: false,
  }),
  cover: {
    "inspect-refused": 20,
    "drag-refused": 20,
    "budget-refused": 20,
    "atomic-rollback-with-redo": 15,
    "solo-rejected": 20,
    "v1-preserved-after-edit": 20,
    "save-fail-rollback": 20,
  },
  choices({ snapshots }): Choice<Command>[] {
    const { live, headless } = snapshots.dolly;
    const isBlocked = live.policy === "inspect" || live.user_dragging;
    const list: Choice<Command>[] = [
      // Human controls (Policy Pill, dragging, undo/redo history, headless save-failure toggle)
      choice({ op: "human_toggle_policy" }, 2),
      choice(
        { op: "human_set_dragging", dragging: !live.user_dragging, kind: live.undo_len % 2 === 0 ? "picture" : "scrub" },
        2,
      ),
      choice({ op: "human_user_edit", delta: 3 }, live.undo_len === 0 && live.redo_len === 0 ? 5 : 1),
      choice({ op: "set_headless_save_fail", enabled: !headless.save_fail }, 3),

      // Read-only live tools (must succeed in Inspect, dragging, and Co-Direct)
      liveMcp("get_stage", {}, "live-get-stage", isBlocked ? 2 : 1),
      liveMcp("kiln_snapshot", {}, "live-kiln-snapshot", isBlocked ? 2 : 1),

      // Mutating live tools (refused in Inspect or while dragging; succeed otherwise)
      liveMcp(
        "act",
        { action: "set_param", param: "lens.focal_length_mm", value: live.focal_length_mm > 90 ? 60 : 95 },
        "live-act-param",
        isBlocked ? 2 : 1,
      ),
      liveMcp("seek", { t_sec: live.playhead_sec > 1.0 ? 0.5 : 1.5 }, "live-seek", isBlocked ? 2 : 1),
      liveMcp("kiln_act", { action: "adjust", target: "lens.focal_length", delta: 2 }, "live-kiln-act-adjust", isBlocked ? 2 : 1),
      liveMcp("kiln_act", { action: "click", target: "agent.policy" }, "live-policy-click", live.policy === "inspect" ? 3 : 1),
      liveMcp("kiln_seek", { frames: 2 }, "live-kiln-seek-ok", isBlocked ? 2 : 1),
      liveMcp("kiln_seek", { settle: true, max_frames: 8 }, "live-kiln-seek-settle-ok", 1),

      // Live step budgets (>16): MCP integer + omitted max_frames AND raw socket float/negative limits
      liveMcp("kiln_act", { steps: batch17Steps }, "budget-batch-17", !isBlocked ? 2 : 1),
      liveMcp("kiln_act", { action: "drag", target: "lens.focal_length", dx: 10, steps: 17 }, "budget-drag-int", !isBlocked ? 2 : 1),
      liveSocket(
        { op: "act", action: "drag", target: "lens.focal_length", dx: 10, steps: 16.5 },
        "budget-drag-float",
        !isBlocked ? 2 : 1,
      ),
      liveMcp(
        "kiln_act",
        {
          steps: [
            { action: "adjust", target: "lens.focal_length", delta: 2 },
            { action: "drag", target: "lens.focal_length", dx: 10, steps: 17 },
          ],
        },
        "budget-nested-drag",
        !isBlocked ? 2 : 1,
      ),
      liveMcp("kiln_seek", { frames: 17 }, "budget-seek-frames-int", !isBlocked ? 2 : 1),
      liveSocket({ op: "seek", frames: 17.5 }, "budget-seek-frames-float", !isBlocked ? 2 : 1),
      liveMcp("kiln_seek", { settle: true }, "budget-seek-settle-omitted", !isBlocked ? 2 : 1),
      liveSocket({ op: "seek", settle: true, max_frames: 16.5 }, "budget-seek-settle-float", 1),
      liveSocket({ op: "seek", settle: true, max_frames: -1 }, "budget-seek-settle-neg", 1),

      // Atomic kiln_act batch rollback (step 0 mutates stage, step 1 fails) + valid 2-step batch
      liveMcp(
        "kiln_act",
        {
          steps: [
            { action: "adjust", target: "lens.focal_length", delta: 4 },
            { action: "adjust", target: "does.not.exist", delta: 1 },
          ],
        },
        "batch-rollback-focal",
        live.redo_len > 0 && !isBlocked ? 8 : 2,
      ),
      ...(live.has_bloom_node
        ? [
            liveMcp(
              "kiln_act",
              {
                steps: [
                  { action: "adjust", target: "film.bloom_intensity", delta: 0.2 },
                  { action: "click", target: "does.not.exist" },
                ],
              },
              "batch-rollback-scroll",
              live.redo_len > 0 && !isBlocked ? 5 : 1,
            ),
          ]
        : []),
      liveMcp(
        "kiln_act",
        {
          steps: [
            { action: "adjust", target: "lens.focal_length", delta: 1 },
            { action: "adjust", target: "lens.aperture", delta: 0.5 },
          ],
        },
        "batch-commit",
        1,
      ),

      // Solo non-persistence (rejected via set_stem_param; session-only solo_stem never written to stage.json)
      liveMcp(
        "act",
        { action: "set_stem_param", stem_id: "pull", param: "solo", value: true },
        "live-solo-reject",
        !isBlocked ? 3 : 1,
      ),
      liveMcp("act", { action: "set_stem_param", stem_id: "pull", param: "gain_db", value: -5.0 }, "live-stem-gain", 1),
      liveMcp("kiln_act", { action: "solo_stem", value: "0" }, "live-solo-session", 1),
      choice({ op: "live_flush_disk" }, 1),

      // Headless v0.1 preservation + save-failure rollback
      headlessMcp("get_stage", {}, "hl-get-stage", headless.save_fail ? 2 : 1),
      headlessMcp("kiln_snapshot", {}, "hl-kiln-snapshot", headless.save_fail ? 3 : 1),
      headlessMcp("kiln_act", { action: "adjust", target: "lens.focal_length", delta: 5 }, "hl-kiln-act", headless.save_fail ? 4 : 2),
      headlessMcp(
        "act",
        { action: "set_param", param: "lens.focal_length_mm", value: headless.focal_length_mm > 90 ? 55 : 92 },
        "hl-act-param",
        headless.save_fail ? 3 : 2,
      ),
      headlessMcp(
        "act",
        { action: "set_meta", duration_sec: headless.duration_sec > 4.5 ? 4.0 : 5.0 },
        "hl-act-meta",
        headless.save_fail ? 2 : 1,
      ),
    ];

    if (live.undo_len > 0) list.push(choice({ op: "human_undo" }, live.redo_len === 0 ? 6 : 1));
    if (live.redo_len > 0) list.push(choice({ op: "human_redo" }, 1));
    return list;
  },
  act(w, command) {
    w.state.before = w.snapshots.dolly;
    w.hosts.dolly.send(command);
  },
  reply(w, { action: cmd }, raw) {
    const before = w.state.before!;
    const after = w.snapshots.dolly;
    const reply = raw as Reply;

    if (cmd.op === "human_toggle_policy") {
      expect(after.live.policy, "policy-toggled").toEqual(before.live.policy === "co_direct" ? "inspect" : "co_direct");
      return;
    }
    if (cmd.op === "human_set_dragging") {
      expect(after.live.user_dragging, "dragging-toggled").toEqual(cmd.dragging);
      return;
    }
    if (cmd.op === "set_headless_save_fail") {
      expect(after.headless.save_fail, "save-fail-toggled").toEqual(cmd.enabled);
      return;
    }
    if (cmd.op === "human_user_edit" || cmd.op === "human_undo" || cmd.op === "human_redo" || cmd.op === "live_flush_disk") {
      expect(reply.ok, "human-action-ok").toEqual(true);
      return;
    }

    const p = reply.payload ?? {};
    const tag = cmd.op === "live_socket" ? cmd.tag : (cmd.tag ?? cmd.tool);

    if (cmd.op === "live_socket" || cmd.target === "live") {
      // 1. Read-only live tools ALWAYS succeed (even in Inspect or while dragging).
      if (tag === "live-get-stage") {
        expect([reply.is_error, p.ok], "live-read-succeeds").toEqual([false, true]);
        expect(p.stage?.schema_version, "v2-schema-read").toEqual("0.2");
        assertLiveUnchanged(before.live, after.live, "read-no-mutation");
        return;
      }
      if (tag === "live-kiln-snapshot") {
        expect(reply.is_error, "live-read-succeeds").toEqual(false);
        const pill = p.nodes?.find((n) => n.id === "agent.policy");
        expect(pill?.value, "policy-pill-visible").toEqual(before.live.policy);
        assertLiveUnchanged(before.live, after.live, "read-no-mutation");
        return;
      }

      // 2. Drag protection takes precedence over everything on mutating live calls.
      if (before.live.user_dragging) {
        expect([reply.is_error, p.ok, p.error, p.reason], "drag-protection-refuses").toEqual([
          true,
          false,
          "action_refused",
          "user_dragging",
        ]);
        assertLiveUnchanged(before.live, after.live, "drag-refusal-no-mutation");
        expect(after.live.frame, "drag-refusal-no-frame-step").toEqual(before.live.frame);
        w.state.hitDragRefusal = true;
        return;
      }

      // 3. Policy Pill Inspect mode refuses every mutating call (and self-escalating agent.policy click).
      if (before.live.policy === "inspect") {
        expect([reply.is_error, p.ok, p.error, p.reason], "inspect-mode-refuses").toEqual([
          true,
          false,
          "action_refused",
          "inspect_mode",
        ]);
        assertLiveUnchanged(before.live, after.live, "inspect-refusal-no-mutation");
        expect(after.live.frame, "inspect-refusal-no-frame-step").toEqual(before.live.frame);
        assert(Math.abs(after.live.scroll_y - before.live.scroll_y) < 1e-3, "inspect-refusal-no-scroll");
        w.state.hitInspectRefusal = true;
        return;
      }

      // 4. Co-Direct + not dragging: check live step budgets (>16).
      if (tag === "budget-batch-17") {
        expect([reply.is_error, p.ok, p.error, p.reason], "batch-budget-refused").toEqual([
          true,
          false,
          "batch_budget_exceeded",
          "live_max_16_steps",
        ]);
        assertLiveUnchanged(before.live, after.live, "budget-refusal-no-mutation");
        expect(after.live.frame, "budget-refusal-no-frame-step").toEqual(before.live.frame);
        w.state.hitBudgetRefusal = true;
        return;
      }
      if (tag === "budget-drag-int" || tag === "budget-drag-float" || tag === "budget-nested-drag") {
        expect([reply.is_error, p.ok, p.error, p.reason], "drag-budget-refused").toEqual([
          true,
          false,
          "drag_budget_exceeded",
          "live_max_16_drag_steps",
        ]);
        assertLiveUnchanged(before.live, after.live, "budget-refusal-no-mutation");
        expect(after.live.frame, "budget-refusal-no-frame-step").toEqual(before.live.frame);
        w.state.hitBudgetRefusal = true;
        return;
      }
      if (
        tag === "budget-seek-frames-int" ||
        tag === "budget-seek-frames-float" ||
        tag === "budget-seek-settle-omitted" ||
        tag === "budget-seek-settle-float" ||
        tag === "budget-seek-settle-neg"
      ) {
        expect([reply.is_error, p.ok, p.error, p.reason], "seek-budget-refused").toEqual([
          true,
          false,
          "seek_budget_exceeded",
          "live_max_16_frames",
        ]);
        assertLiveUnchanged(before.live, after.live, "budget-refusal-no-mutation");
        expect(after.live.frame, "budget-refusal-no-frame-step").toEqual(before.live.frame);
        w.state.hitBudgetRefusal = true;
        return;
      }

      // 5. Atomic kiln_act batch rollback & redo preservation.
      if (tag === "batch-rollback-focal" || tag === "batch-rollback-scroll") {
        expect([reply.is_error, p.ok, p.error, p.failed_step, p.steps_executed], "atomic-batch-failure-shape").toEqual([
          true,
          false,
          "target_not_found",
          1,
          1,
        ]);
        assertLiveUnchanged(before.live, after.live, "atomic-batch-rollback-preserves-stage-and-redo");
        assert(Math.abs(after.live.scroll_y - before.live.scroll_y) < 1e-3, "atomic-batch-rollback-restores-scroll");
        if (before.live.redo_len > 0) w.state.hitAtomicRollbackWithRedo = true;
        return;
      }

      // 6. Solo rejection in set_stem_param.
      if (tag === "live-solo-reject") {
        expect([reply.is_error, p.ok, p.error], "solo-rejected").toEqual([true, false, "SoloCannotBePersisted"]);
        assertLiveUnchanged(before.live, after.live, "solo-reject-no-mutation");
        w.state.hitSoloRejected = true;
        return;
      }

      // 7. Clicking agent.policy in Co-Direct safely de-escalates to Inspect (never vice-versa).
      if (tag === "live-policy-click") {
        expect([reply.is_error, p.ok], "policy-deescalate-ok").toEqual([false, true]);
        expect(after.live.policy, "policy-deescalated-to-inspect").toEqual("inspect");
        return;
      }

      // 8. Valid Co-Direct mutations & seeks succeed.
      expect([reply.is_error, p.ok], "codirect-action-succeeded").toEqual([false, true]);
      if (tag === "batch-commit") {
        expect(p.steps_executed, "batch-commit-steps").toEqual(2);
        expect(after.live.last_undo_source, "batch-commit-agent-source").toEqual("agent");
        expect(after.live.redo_len, "batch-commit-clears-redo").toEqual(0);
      }
      if (tag === "live-kiln-seek-ok") {
        expect(after.live.frame, "kiln-seek-advances-frames").toEqual(before.live.frame + 2);
      }
      return;
    }

    // Headless v0.1 + save-failure rollback checks
    if (tag === "hl-get-stage" || tag === "hl-kiln-snapshot") {
      expect(reply.is_error, "headless-read-succeeds-under-save-fail").toEqual(false);
      if (tag === "hl-get-stage") {
        expect(p.stage?.schema_version, "v1-schema-read").toEqual("0.1");
      }
      return;
    }

    if (before.headless.save_fail) {
      expect([reply.is_error, p.ok, p.error], "save-fail-surfaces-error").toEqual([true, false, "SymlinkNotAllowed"]);
      // `kiln_act` reloads any prior `act` disk edit via `pollExternalReload` before running, so its
      // rolled-back `app_stage_hash` / `app_focal` matches the authoritative pre-call stage (`stage_hash`).
      const expectedAppHash = tag === "hl-kiln-act" ? before.headless.stage_hash : before.headless.app_stage_hash;
      const expectedAppFocal = tag === "hl-kiln-act" ? before.headless.focal_length_mm : before.headless.app_focal_length_mm;
      expect(
        {
          stage_hash: after.headless.stage_hash,
          app_stage_hash: after.headless.app_stage_hash,
          focal: after.headless.focal_length_mm,
          app_focal: after.headless.app_focal_length_mm,
          duration: after.headless.duration_sec,
          disk_focal: after.headless.disk_focal_length_mm,
          dirty: after.headless.dirty,
          app_dirty: after.headless.app_dirty,
          app_undo_len: after.headless.app_undo_len,
          app_redo_len: after.headless.app_redo_len,
        },
        "save-fail-rolls-back-cleanly",
      ).toEqual({
        stage_hash: before.headless.stage_hash,
        app_stage_hash: expectedAppHash,
        focal: before.headless.focal_length_mm,
        app_focal: expectedAppFocal,
        duration: before.headless.duration_sec,
        disk_focal: before.headless.disk_focal_length_mm,
        dirty: false,
        app_dirty: false,
        app_undo_len: before.headless.app_undo_len,
        app_redo_len: before.headless.app_redo_len,
      });
      w.state.hitSaveFailRollback = true;
      return;
    }

    // Valid headless v0.1 non-audio edit succeeds and preserves schema v0.1.
    expect([reply.is_error, p.ok], "headless-edit-succeeded").toEqual([false, true]);
    expect([after.headless.schema_version, after.headless.disk_schema_version], "v1-preserved-after-edit").toEqual([
      "0.1",
      "0.1",
    ]);
    w.state.hitV1EditPreserved = true;
  },
  check(w) {
    const { live, headless } = w.snapshots.dolly;
    expect(live.disk_has_solo, "solo-never-persisted").toEqual(false);
    expect(headless.disk_has_solo, "solo-never-persisted").toEqual(false);
    expect(live.disk_schema_version, "v2-schema-preserved").toEqual("0.2");
    expect([headless.schema_version, headless.disk_schema_version], "v1-schema-preserved").toEqual(["0.1", "0.1"]);
    expect(live.batch_depth, "live-batch-depth-balanced").toEqual(0);
    expect(headless.app_batch_depth, "headless-batch-depth-balanced").toEqual(0);
    expect([headless.dirty, headless.app_dirty], "headless-no-stale-dirty").toEqual([false, false]);

    if (w.state.hitInspectRefusal) w.collect("inspect-refused");
    if (w.state.hitDragRefusal) w.collect("drag-refused");
    if (w.state.hitBudgetRefusal) w.collect("budget-refused");
    if (w.state.hitAtomicRollbackWithRedo) w.collect("atomic-rollback-with-redo");
    if (w.state.hitSoloRejected) w.collect("solo-rejected");
    if (w.state.hitV1EditPreserved) w.collect("v1-preserved-after-edit");
    if (w.state.hitSaveFailRollback) w.collect("save-fail-rollback");
  },
});

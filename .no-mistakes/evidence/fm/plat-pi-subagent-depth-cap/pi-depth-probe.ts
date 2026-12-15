import { appendFileSync } from "node:fs";
export default function (pi: any) {
  pi.on("session_start", async () => {
    const all = pi.getAllTools().map((t: any) => t.name);
    const active = pi.getActiveTools();
    appendFileSync(process.env.PROBE_OUT as string, JSON.stringify({
      PI_SUBAGENT_DEPTH: process.env.PI_SUBAGENT_DEPTH ?? null,
      PI_SUBAGENT_MAX_DEPTH: process.env.PI_SUBAGENT_MAX_DEPTH ?? null,
      subagent_registered: all.includes("subagent"),
      subagent_active: active.includes("subagent"),
    }) + "\n");
  });
}

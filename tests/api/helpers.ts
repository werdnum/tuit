import type { Api, TestServer } from "../harness/server.ts";

/** Sets the server's clock to Monday afternoon, Sydney, and returns Alex and Sam as themselves. */
export async function mondayAfternoon(server: TestServer): Promise<{ alex: Api; sam: Api }> {
  await server.setClock("2026-10-05T14:00:00+11:00");
  return { alex: await server.human("alex"), sam: await server.human("sam") };
}

/** Captures a task and returns its id. */
export async function add(
  api: Api,
  title: string,
  extra: Record<string, unknown> = {},
): Promise<string> {
  return (await api.post("/api/tasks", { title, ...extra })).task.id;
}

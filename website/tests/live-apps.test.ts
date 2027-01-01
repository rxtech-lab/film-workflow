import { runInNewContext } from "node:vm";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { frameDocument } from "@/lib/live/frame";
import { liveDraftSchema, MAX_PAGE_BYTES, readAnswers, readCells, summarize, type LiveCells, type LiveField } from "@/lib/live/schema";

vi.mock("server-only", () => ({}));

type App = Record<string, unknown> & { id: string; code: string; userId: string; status: "open" | "closed"; expiresAt: Date; fields: LiveField[] };
const store = vi.hoisted(() => ({
  user: { id: "user-1", name: "", email: "", roles: [] as string[] } as { id: string } | null,
  apps: new Map<string, Record<string, unknown>>(),
  voter: "",
  rows: new Map<string, { app: string; voter: string; cells: LiveCells; score: number }>(),
  answers: new Map<string, { app: string; voter: string; fieldId: string; value: string }>(),
}));

vi.mock("@/lib/auth", () => ({ getCurrentUser: async () => store.user, isAdmin: () => false }));
vi.mock("next/headers", () => ({
  cookies: async () => ({
    get: () => store.voter ? { value: store.voter } : undefined,
    set: (_key: string, value: string) => { store.voter = value; },
  }),
  headers: async () => new Headers(),
}));
vi.mock("@/lib/live/repository", () => {
  const apps = () => [...store.apps.values()] as App[];
  const owned = (user: string, id: string) => apps().find(app => app.id === id && app.userId === user) ?? null;
  const rows = (id: string) => [...store.rows.values()].filter(row => row.app === id);
  return {
    insertApp: async (row: App) => { store.apps.set(row.id, row); return row; },
    deleteExpiredApps: async (user: string, now: Date) => { for (const app of apps()) if (app.userId === user && app.expiresAt < now) store.apps.delete(app.id); },
    countApps: async (user: string) => apps().filter(app => app.userId === user).length,
    ownedApp: async (user: string, id: string) => owned(user, id),
    publicApp: async (code: string, now: Date) => apps().find(app => app.code === code && app.expiresAt > now) ?? null,
    updateStatus: async (user: string, id: string, status: "open" | "closed") => { const app = owned(user, id); if (app) app.status = status; return app; },
    removeApp: async (user: string, id: string) => owned(user, id) !== null && store.apps.delete(id),
    clearAnswers: async (id: string) => {
      for (const [key, answer] of store.answers) if (answer.app === id) store.answers.delete(key);
      for (const [key, row] of store.rows) if (row.app === id) store.rows.delete(key);
    },
    countRows: async (id: string) => rows(id).length,
    tableRows: async (id: string, offset = 0) => rows(id).sort((a, b) => b.score - a.score)
      .slice(offset, offset + 50).map(row => row.cells),
    writeRow: async (app: string, voter: string, cells: LiveCells | null, score: number) => {
      if (cells) store.rows.set(app + "/" + voter, { app, voter, cells, score });
      else store.rows.delete(app + "/" + voter);
      return true;
    },
    ownCells: async (app: string, voter: string) => store.rows.get(app + "/" + voter)?.cells ?? null,
    participants: async (id: string) => new Set([...rows(id), ...store.answers.values()].filter(r => r.app === id).map(r => r.voter)).size,
    countAnswers: async () => store.answers.size,
    saveAnswers: async (app: string, voter: string, answers: Map<string, string>) => {
      for (const [fieldId, value] of answers) store.answers.set(`${app}/${voter}/${fieldId}`, { app, voter, fieldId, value });
      return true;
    },
    recentMessages: async () => [{ fieldId: "note", text: "Hi", at: new Date(0) }],
    tally: async (id: string) => {
      const own = [...store.answers.values()].filter(answer => answer.app === id);
      const counts = new Map<string, { fieldId: string; value: string; count: number }>();
      for (const { fieldId, value } of own) {
        const entry = counts.get(`${fieldId}/${value}`) ?? { fieldId, value, count: 0 };
        entry.count += 1;
        counts.set(`${fieldId}/${value}`, entry);
      }
      return { tallies: [...counts.values()], voters: new Set(own.map(answer => answer.voter)).size };
    },
  };
});

const { POST } = await import("@/app/api/v1/live/apps/route");
const { GET, PATCH, DELETE } = await import("@/app/api/v1/live/apps/[id]/route");
const { GET: results } = await import("@/app/api/v1/live/results/[code]/route");
const { GET: entries } = await import("@/app/api/v1/live/apps/[id]/table/[offset]/route");
const { answerApp, changeRow } = await import("@/lib/live/apps");
const { myRow, submitRow } = await import("@/app/live/[code]/actions");

const vote = {
  title: "Next map",
  fields: [{ id: "vote", kind: "choice", label: "Which map next?", options: [{ id: "option1", label: "Harbor" }, { id: "option2", label: "Canyon" }] }],
};
const request = (method: string, body?: unknown) => new Request("https://film.test/api", { method, body: body === undefined ? undefined : JSON.stringify(body) });
const at = (id: string) => ({ params: Promise.resolve({ id }) });
const code = (value: string) => ({ params: Promise.resolve({ code: value }) });
async function create(body: unknown = vote) {
  const response = await POST(request("POST", body));
  return { response, app: (await response.json()).app as { id: string; code: string; url: string; status: string } };
}

beforeEach(() => { store.user = { id: "user-1" }; store.voter = ""; store.apps.clear(); store.answers.clear(); store.rows.clear(); });

describe("agent-designed data tables", () => {
  const table = {
    name: "Scores", rankBy: "points",
    columns: [
      { id: "team", label: "Team", kind: "choice", options: ["Red", "Blue"] },
      { id: "points", label: "Points", kind: "number" },
      { id: "finished", label: "Finished", kind: "boolean" },
      { id: "note", label: "Host note", kind: "text" },
    ],
  };
  const draft = { title: "Finals", page: "<p>Game</p>", table };
  const cells = { team: "Blue", points: 10, finished: false, note: "secret" };
  const read = (id: string, offset = "0") => entries(request("GET"), { params: Promise.resolve({ id, offset }) });

  it("binds server actions to the cookie and never echoes private cells to the frame", async () => {
    const { app } = await create(draft);
    expect(await myRow(app.code)).toEqual({ row: null });
    const visible = { row: { team: "Blue", points: 10, finished: false } };
    expect(await submitRow(app.code, cells)).toEqual(visible);
    const first = store.voter;
    expect(first).toHaveLength(36);
    expect(await myRow(app.code)).toEqual(visible);
    store.voter = "";
    expect(await myRow(app.code)).toEqual({ row: null });
    expect((await submitRow(app.code, { ...cells, voter: first })).error).toBeTruthy();
    await submitRow(app.code, null);
    store.voter = first;
    expect(await myRow(app.code)).toEqual(visible);
    expect(await submitRow(app.code, null)).toEqual({ row: null });
    expect(await myRow(app.code)).toEqual({ row: null });
  });

  it("runs the table bridge, queues early saves and only accepts responses from its parent", async () => {
    const definition = liveDraftSchema.parse(draft).table!;
    const html = frameDocument("<p>Game</p>", [], { ...definition, name: "</script><script>blocked" });
    expect(html.match(/<script>/g)).toHaveLength(1);
    const parent = { postMessage: vi.fn() };
    const window = {} as { live: {
      table: { save: (cells: LiveCells) => Promise<LiveCells>; mine: () => Promise<LiveCells>; remove: () => Promise<null> };
      onResults: (listener: (results: unknown) => void) => void;
    } };
    const addEventListener = vi.fn();
    runInNewContext(html.split("<script>")[1].split("</script>")[0], { window, parent, addEventListener });
    const receive = addEventListener.mock.calls[0][1];
    const saved = window.live.table.save(cells);
    expect(parent.postMessage).toHaveBeenCalledTimes(1);
    receive({ source: {}, data: { type: "live:saved", id: 1 } });
    expect(parent.postMessage).toHaveBeenCalledTimes(1);
    const results = { table: { total: 1, rows: [{ points: 10 }] } };
    receive({ source: parent, data: { type: "live:results", results } });
    const onResults = vi.fn();
    window.live.onResults(onResults);
    expect(onResults).toHaveBeenCalledWith(results);
    expect(parent.postMessage).toHaveBeenLastCalledWith({ type: "live:row", id: 1, answers: cells }, "*");
    receive({ source: parent, data: { type: "live:saved", id: 1, row: { points: 10 } } });
    expect(await saved).toEqual({ points: 10 });
    const mine = window.live.table.mine();
    expect(parent.postMessage).toHaveBeenLastCalledWith(expect.objectContaining({ type: "live:mine", id: 2 }), "*");
    receive({ source: parent, data: { type: "live:saved", id: 2, row: { points: 10 } } });
    expect(await mine).toEqual({ points: 10 });
    const remove = window.live.table.remove();
    expect(parent.postMessage).toHaveBeenLastCalledWith({ type: "live:row", id: 3, answers: null }, "*");
    receive({ source: parent, data: { type: "live:saved", id: 3, error: "Closed" } });
    await expect(remove).rejects.toThrow("Closed");
  });

  it("rejects malformed definitions, undeclared cells and invalid types", () => {
    const columns = table.columns;
    for (const invalid of [{ ...table, rankBy: "note" }, { ...table, columns: [] }, { ...table, columns: [...columns, ...columns] },
      { ...table, columns: [{ ...columns[0], options: ["Red", "Red"] }] }, { ...table, columns: [{ ...columns[1], id: "constructor" }] }]) {
      expect(liveDraftSchema.safeParse({ ...draft, table: invalid }).success).toBe(false);
    }
    expect(liveDraftSchema.safeParse({ ...vote, table }).success).toBe(false);
    const definition = liveDraftSchema.parse(draft).table!;
    for (const invalid of [{}, undefined, { ...cells, points: Infinity }, { ...cells, points: "5" }, { ...cells, points: 1e10 },
      { ...cells, voter: "other" }, { ...cells, note: "x".repeat(281) }, { ...cells, team: "Green" }, { ...cells, finished: 0 }]) {
      expect(readCells(definition, invalid)).toBeNull();
    }
  });

  it("ranks updates, isolates apps and browsers and restricts free text to the owner", async () => {
    const { app } = await create(draft);
    const { app: other } = await create(draft);
    expect(app).toMatchObject({ table: { name: "Scores", rankBy: "points" }, fields: [] });
    expect(await changeRow(app.code, "browser1", cells)).toEqual({ team: "Blue", points: 10, finished: false });
    await changeRow(app.code, "browser2", { ...cells, points: 15 });
    await changeRow(app.code, "browser1", { ...cells, points: 19.5 });
    await changeRow(other.code, "browser1", { ...cells, points: 25 });
    const data = await (await results(request("GET"), code(app.code))).json();
    expect(data.total).toBe(2);
    expect(data.table).toEqual({ total: 2, rows: [
      { team: "Blue", points: 19.5, finished: false }, { team: "Blue", points: 15, finished: false },
    ] });
    expect(JSON.stringify(data)).not.toMatch(/secret|browser1|note/);
    const owner = await read(app.id, "1");
    expect(owner.headers.get("cache-control")).toContain("no-store");
    expect(await owner.json()).toEqual({ total: 2, rows: [{ ...cells, points: 15 }] });
    expect((await read(app.id, "-1")).status).toBe(400);
    store.user = { id: "another-user" };
    expect((await read(app.id)).status).toBe(404);
    store.user = null;
    expect((await read(app.id)).status).toBe(401);
    await changeRow(app.code, "browser1", null);
    expect((await (await results(request("GET"), code(app.code))).json()).table.rows).toEqual([{ team: "Blue", points: 15, finished: false }]);
  });

  it("counts each participant once and respects close, reset, expiry and plain votes", async () => {
    const { app } = await create({ ...draft, fields: vote.fields });
    await answerApp(app.code, "a", { vote: "option1" });
    await changeRow(app.code, "a", cells);
    await changeRow(app.code, "b", cells);
    expect((await (await results(request("GET"), code(app.code))).json()).total).toBe(2);
    await PATCH(request("PATCH", { status: "closed" }), at(app.id));
    await expect(changeRow(app.code, "a", null)).rejects.toThrow("LIVE_CLOSED");
    await expect(changeRow(app.code, "a", cells)).rejects.toThrow("LIVE_CLOSED");
    await PATCH(request("PATCH", { reset: true, status: "open" }), at(app.id));
    expect(await (await read(app.id)).json()).toEqual({ total: 0, rows: [] });
    (store.apps.get(app.id) as App).expiresAt = new Date(0);
    expect((await read(app.id)).status).toBe(404);
    await expect(changeRow(app.code, "a", cells)).rejects.toThrow("LIVE_NOT_FOUND");
    await expect(changeRow((await create()).app.code, "a", cells)).rejects.toThrow("LIVE_INVALID");
  });
});

describe("audience apps", () => {
  it("creates a public page for a signed-in streamer only", async () => {
    const { response, app } = await create();
    expect(response.status).toBe(201);
    expect(app.code).toMatch(/^[a-z0-9]{8}$/);
    expect(app.url.endsWith(`/live/${app.code}`)).toBe(true);
    store.user = null;
    expect((await create()).response.status).toBe(401);
  });

  it("refuses drafts the page could not show", async () => {
    const field = vote.fields[0];
    for (const body of [null, {}, { ...vote, fields: [] }, { ...vote, title: " " }, { ...vote, fields: [field, field] },
      { ...vote, fields: [{ ...field, options: field.options.slice(0, 1) }] }, { ...vote, fields: [{ ...field, id: "__proto__" }] },
      { ...vote, fields: [{ ...field, kind: "rating" }] }, { ...vote, page: "x".repeat(MAX_PAGE_BYTES + 1) }]) {
      expect((await create(body)).response.status, JSON.stringify(body)?.slice(0, 80)).toBe(400);
    }
    expect(store.apps.size).toBe(0);
  });

  it("counts one answer per browser and lets it change", async () => {
    const { app } = await create();
    await answerApp(app.code, "a", { vote: "option1" });
    await answerApp(app.code, "b", { vote: "option2" });
    await answerApp(app.code, "a", { vote: "option2" });
    const response = await results(request("GET"), code(app.code));
    expect(response.headers.get("cache-control")).toContain("s-maxage=1");
    const data = await response.json();
    expect(data).toMatchObject({ total: 2, open: true });
    expect(data.fields[0].options.map((option: { count: number; share: number }) => [option.count, option.share])).toEqual([[0, 0], [2, 1]]);
  });

  it("closes, reopens and resets for its owner only", async () => {
    const { app } = await create();
    await answerApp(app.code, "a", { vote: "option1" });
    store.user = { id: "user-2" };
    for (const response of [await PATCH(request("PATCH", { status: "closed" }), at(app.id)), await DELETE(request("DELETE"), at(app.id)), await GET(request("GET"), at(app.id))]) {
      expect(response.status).toBe(404);
    }
    store.user = { id: "user-1" };
    expect((await (await PATCH(request("PATCH", { status: "closed" }), at(app.id))).json()).app.status).toBe("closed");
    await expect(answerApp(app.code, "b", { vote: "option1" })).rejects.toThrow("LIVE_CLOSED");
    await PATCH(request("PATCH", { reset: true, status: "open" }), at(app.id));
    expect((await (await results(request("GET"), code(app.code))).json())).toMatchObject({ total: 0, open: true });
    expect((await PATCH(request("PATCH", {}), at(app.id))).status).toBe(400);
    expect((await DELETE(request("DELETE"), at(app.id))).status).toBe(200);
    expect((await results(request("GET"), code(app.code))).status).toBe(404);
  });

  it("ends with its lifetime and limits how many one account keeps", async () => {
    const { app } = await create();
    (store.apps.get(app.id) as App).expiresAt = new Date(0);
    expect((await results(request("GET"), code(app.code))).status).toBe(404);
    for (let index = 0; index < 50; index++) expect((await create()).response.status).toBe(201);
    expect((await create()).response.status).toBe(409);
  });
});

describe("answers and results", () => {
  const fields: LiveField[] = [
    ...vote.fields as LiveField[], { id: "stars", kind: "rating", label: "Rate it", options: [] }, { id: "note", kind: "text", label: "Say hi", options: [] },
  ];

  it("keeps known fields with possible values and nothing else", () => {
    expect(readAnswers(fields, { vote: "option2", stars: 4, note: " hi " })).toEqual(new Map([["vote", "option2"], ["stars", "4"], ["note", "hi"]]));
    for (const input of [null, [], {}, { vote: "option9" }, { stars: 6 }, { stars: 2.5 }, { note: "" }, { note: "x".repeat(281) }, { other: "x" }, { vote: { $ne: 1 } }]) {
      expect(readAnswers(fields, input), JSON.stringify(input)).toBeNull();
    }
  });

  it("averages ratings and never publishes messages", () => {
    const summary = summarize({ title: "T", url: "u", open: true, fields }, [
      { fieldId: "stars", value: "5", count: 3 }, { fieldId: "stars", value: "1", count: 1 }, { fieldId: "note", value: "secret", count: 2 },
    ], 4);
    expect(summary.fields[1]).toMatchObject({ total: 4, average: 4 });
    expect(summary.fields[2]).toMatchObject({ total: 2, options: [] });
    expect(JSON.stringify(summary)).not.toContain("secret");
  });

  it("puts the policy before the page and keeps labels out of the script", () => {
    const label = "</script><script>alert(1)</script>";
    const html = frameDocument("<!DOCTYPE html><p>Hi</p>", [{ ...fields[1], label }]);
    expect(html.indexOf("Content-Security-Policy")).toBeLessThan(html.indexOf("<script>"));
    expect(html.match(/<script>/g)).toHaveLength(1);
    expect(html.endsWith("<p>Hi</p>")).toBe(true);
    expect(liveDraftSchema.safeParse(vote).success).toBe(true);
  });
});

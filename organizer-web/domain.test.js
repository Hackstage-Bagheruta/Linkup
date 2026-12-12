import test from "node:test";
import assert from "node:assert/strict";
import { visibleReports, setReportStatus, prepareAnnouncement, createMockGateway } from "./domain.js";
import { sampleReports, createLocalReportService } from "./mock-service.js";

test("review filters combine search, category, and status", () => {
  const found = visibleReports(sampleReports, { query: "water", status: "open", category: "Water unavailable" });
  assert.deepEqual(found.map((r) => r.id), ["R-103"]);
  assert.equal(visibleReports(sampleReports, { status: "resolved" }).length, 2);
});

test("organizer can resolve and reopen a report without mutating the source", () => {
  const updated = setReportStatus(sampleReports, "R-104", "resolved");
  assert.equal(updated.find((r) => r.id === "R-104").status, "resolved");
  assert.equal(sampleReports.find((r) => r.id === "R-104").status, "open");
  assert.equal(setReportStatus(updated, "R-104", "open").find((r) => r.id === "R-104").status, "open");
  assert.throws(() => setReportStatus(sampleReports, "missing", "resolved"), /not found/);
});

test("alert composer validates content and the protocol byte limit", () => {
  assert.equal(prepareAnnouncement({ kind: "alert", text: "  " }).ok, false);
  assert.equal(prepareAnnouncement({ kind: "alert", text: "A".repeat(201) }).ok, false);
  assert.deepEqual(prepareAnnouncement({ kind: "alert", text: "  Gate open  " }).payload, { kind: "alert", text: "Gate open" });
});

test("stage composer emits the existing stage update field shape", () => {
  const result = prepareAnnouncement({ kind: "stage", stage: "Main Stage", act: "Signal Coast", crowd: "3" });
  assert.equal(result.ok, true);
  assert.deepEqual(result.payload, { stage: "Main Stage", act: "Signal Coast", crowd: 3 });
  assert.equal(prepareAnnouncement({ kind: "stage", stage: "", act: "", crowd: 8 }).ok, false);
});

test("mock gateway prepares a preview and never reports delivery", async () => {
  const receipt = await createMockGateway().preview({ text: "fixture" });
  assert.equal(receipt.mode, "mock");
  assert.equal(receipt.delivered, false);
  assert.deepEqual(receipt.message, { text: "fixture" });
});

test("local report adapter persists state when storage is available and resets to fixtures", async () => {
  const values = new Map();
  const storage = { getItem: (key) => values.get(key) ?? null, setItem: (key, value) => values.set(key, value), removeItem: (key) => values.delete(key) };
  const service = createLocalReportService(storage);
  const first = await service.list();
  first[0].status = "resolved";
  await service.save(first);
  assert.equal((await service.list())[0].status, "resolved");
  assert.equal((await service.reset())[0].status, "open");
});

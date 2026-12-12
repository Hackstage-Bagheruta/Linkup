export const MAX_ALERT_CHARS = 200;
export const CATEGORIES = [
  "Crowd concern", "Medical help", "Aggressive behavior", "Lost person",
  "Fire or smoke", "Blocked exit or path", "Toilets unavailable",
  "Water unavailable", "Spill or slippery area", "Lighting issue", "Lost & found", "Long queue",
];

export function visibleReports(reports, { query = "", status = "all", category = "all" } = {}) {
  const q = query.trim().toLocaleLowerCase();
  return reports.filter((report) => {
    const matchesText = !q || `${report.category} ${report.area} ${report.summary}`.toLocaleLowerCase().includes(q);
    return matchesText && (status === "all" || report.status === status) && (category === "all" || report.category === category);
  });
}

export function setReportStatus(reports, reportId, status) {
  if (!new Set(["open", "resolved"]).has(status)) throw new Error("Unsupported report status");
  let found = false;
  const updated = reports.map((report) => {
    if (report.id !== reportId) return report;
    found = true;
    return { ...report, status, updatedAt: new Date().toISOString() };
  });
  if (!found) throw new Error("Report not found");
  return updated;
}

export function prepareAnnouncement(input) {
  if (input.kind === "alert") {
    const text = String(input.text ?? "").trim();
    if (!text) return { ok: false, error: "Add a message before previewing." };
    if (new TextEncoder().encode(text).length > MAX_ALERT_CHARS) return { ok: false, error: `Alert must be ${MAX_ALERT_CHARS} UTF-8 bytes or fewer.` };
    return { ok: true, kind: "alert", preview: text, payload: { kind: "alert", text } };
  }
  if (input.kind === "stage") {
    const stage = String(input.stage ?? "").trim();
    const act = String(input.act ?? "").trim();
    const crowd = Number(input.crowd);
    if (!stage || !act) return { ok: false, error: "Choose a stage and enter the current act." };
    if (!Number.isInteger(crowd) || crowd < 0 || crowd > 4) return { ok: false, error: "Crowd level must be from 0 to 4." };
    // Payload shape follows docs/SPEC.md §5.4. This prototype does not sign or send it.
    const payload = { stage, act, crowd };
    const json = JSON.stringify(payload);
    if (new TextEncoder().encode(json).length > 392) return { ok: false, error: "Stage update is too large." };
    return { ok: true, kind: "stage", preview: `${stage} · ${act} · ${["Quiet", "Easy", "Busy", "Crowded", "Packed"][crowd]}`, payload };
  }
  return { ok: false, error: "Choose a supported message type." };
}

export function createMockGateway() {
  return { async preview(message) { return { delivered: false, mode: "mock", createdAt: new Date().toISOString(), message }; } };
}

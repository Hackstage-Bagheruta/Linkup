// Replace this local adapter with an authorized organizer-report/gateway service when one exists.
// Current fixture data is fictional, aggregate-only, and intentionally has no reporter identity.
export const sampleReports = [
  { id: "R-104", category: "Crowd concern", area: "Main Stage · west side", summary: "Crowd feels tightly packed near the west approach.", count: 6, status: "open", minutesAgo: 3, coordinates: [28.64225, 43.96586], radiusM: 90 },
  { id: "R-103", category: "Water unavailable", area: "Free Water North", summary: "Water point may be temporarily unavailable.", count: 3, status: "open", minutesAgo: 8, coordinates: [28.64215, 43.9655], radiusM: 120 },
  { id: "R-102", category: "Medical help", area: "Garden Stage · north approach", summary: "A first-aid check has been requested nearby.", count: 1, status: "open", minutesAgo: 12, coordinates: [28.6452, 43.96336], radiusM: 100 },
  { id: "R-101", category: "Blocked exit or path", area: "Chill Tent path", summary: "A path is reported partially blocked.", count: 2, status: "open", minutesAgo: 17, coordinates: [28.64135, 43.96438], radiusM: 140 },
  { id: "R-100", category: "Long queue", area: "Food Court", summary: "Queue is moving slowly at the food court.", count: 4, status: "resolved", minutesAgo: 24, coordinates: [28.64415, 43.96482], radiusM: 160 },
  { id: "R-099", category: "Spill or slippery area", area: "WC South", summary: "Slippery ground reported near the south facilities.", count: 2, status: "open", minutesAgo: 31, coordinates: [28.6442, 43.96245], radiusM: 100 },
  { id: "R-098", category: "Lighting issue", area: "South path", summary: "A section of the path appears poorly lit.", count: 1, status: "resolved", minutesAgo: 39, coordinates: [28.6478, 43.9624], radiusM: 180 },
  { id: "R-097", category: "Lost person", area: "Main Stage · east side", summary: "A person is reported separated from their group. Use staffed help point.", count: 1, status: "open", minutesAgo: 47, coordinates: [28.64385, 43.9658], radiusM: 110 },
];

export function createLocalReportService(storage = globalThis.localStorage) {
  const key = "linkup-organizer-reports-v1";
  return {
    async list() {
      try { const saved = storage?.getItem(key); if (saved) return JSON.parse(saved); } catch { /* use sample */ }
      return structuredClone(sampleReports);
    },
    async save(reports) { try { storage?.setItem(key, JSON.stringify(reports)); } catch { /* session remains usable */ } },
    async reset() { try { storage?.removeItem(key); } catch { /* noop */ } return structuredClone(sampleReports); },
  };
}

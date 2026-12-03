import { labelIDs, matchesLabels } from "./sheepLabels.js";

export function indexAssignments(assignments) {
  const result = new Map();
  // Retain the previous find() semantics if an input contains duplicates.
  for (const row of assignments) if (!result.has(row.sheepID)) result.set(row.sheepID, row);
  return result;
}
export function filterSheep(sheep, assignments, { presence = "active", sex = "", penFilter = "", selectedLabels = [], labelMode = "any", query = "" } = {}) {
  const needle = query.trim().toLowerCase();
  return sheep.filter(row => {
    if (presence !== "all" && (presence === "active" ? row.status !== "active" : row.status === "active")) return false;
    if (sex && row.sex !== sex || penFilter && row.pen !== penFilter) return false;
    if ((selectedLabels.length || labelMode === "none") && !matchesLabels(labelIDs(assignments.get(row.id)), selectedLabels, labelMode)) return false;
    return !needle || [row.earTag, row.breed, row.pen, row.stage].some(value => String(value ?? "").toLowerCase().includes(needle));
  });
}

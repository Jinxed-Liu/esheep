"use strict";
const flock = [
  ["D-001","示例一舍","公",38.4],["D-002","示例一舍","母",36.8],
  ["D-003","示例二舍","公",42.1],["D-004","示例二舍","母",37.6],
  ["D-005","示例三舍","公",43.3],["D-006","示例三舍","母",37.6]
];
const byId = (id) => document.getElementById(id);
byId("total").textContent = String(flock.length);
byId("pens").textContent = String(new Set(flock.map(row => row[1])).size);
byId("avg").textContent = (flock.reduce((sum, row) => sum + row[3], 0) / flock.length).toFixed(1);
function render(query = "") {
  const key = query.trim().toLowerCase();
  const result = flock.filter(([tag, pen]) => tag.toLowerCase().includes(key) || pen.includes(key));
  const rows = document.createDocumentFragment();
  for (const [tag, pen, sex, kg] of result) {
    const tr = document.createElement("tr");
    for (const value of [tag, pen, sex, kg.toFixed(1) + " 公斤"]) {
      const td = document.createElement("td");
      td.textContent = value;
      tr.append(td);
    }
    rows.append(tr);
  }
  byId("rows").replaceChildren(rows);
  byId("result").textContent = result.length ? result.length + " 条记录" : "没有匹配的羊只";
}
byId("search").addEventListener("input", event => render(event.target.value));
render();

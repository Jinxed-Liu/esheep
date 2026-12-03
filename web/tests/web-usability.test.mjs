import test from "node:test";
import assert from "node:assert/strict";
import { readRoute, routeURL } from "../src/lib/routeState.js";
import { recordFieldSpec, dateControlValue, parseDetailRows, serializeDetailRows } from "../src/lib/recordFields.js";
import { filterSheep, indexAssignments } from "../src/lib/flockFilter.js";
import { buildBusinessCommands, parseBusinessDate } from "../src/lib/businessCommands.js";
import { workflowFixture } from "./helpers/workflowFixture.mjs";

test("shared URLs restore farm, leading-zero identities, Chinese filters, labels and pagination", () => {
  const route = { page: "flock", farmID: "farm-a", context: { selectedID: "0001", query: "一舍 母羊", presence: "all", sex: "母", selectedLabels: ["label-a", "label-b"], listPage: 2 } };
  const href = routeURL("https://example.test/app?phase=noon#access_token=callback", route);
  assert.deepEqual(readRoute(href), route);
  assert(href.includes("phase=noon"));
  assert(href.endsWith("#access_token=callback"));
  const home = routeURL(`https://example.test${href}`, { page: "home", context: {} });
  assert.equal(home, "/app?phase=noon#access_token=callback");
});

test("URLs accept only navigation fields and reject invalid pagination", () => {
  assert.deepEqual(readRoute("https://example.test/?view=constructor&listPage=-1&password=hidden"), { page: "home", context: {}, farmID: undefined });
  assert.equal(routeURL("https://example.test/", { page: "events", context: { query: "称重", password: "hidden", draft: "private", listPage: 0 } }), "/?view=events&query=%E7%A7%B0%E9%87%8D");
  assert.equal(readRoute("https://example.test/?view=events&listPage=Infinity").context.listPage, undefined);
  assert.equal(readRoute("https://example.test/?query=" + "x".repeat(600)).context.query.length, 500);
});

test("native field types keep ear tags textual and negative stock adjustments valid", () => {
  assert.equal(recordFieldSpec("新建羊只", "耳号").type, "text");
  assert.equal(recordFieldSpec("称重", "体重kg").inputMode, "decimal");
  assert.equal(recordFieldSpec("库存调整", "调整数量").min, undefined);
  assert.equal(recordFieldSpec("冻精调整", "调整数量").min, undefined);
  assert.equal(recordFieldSpec("新建羊只", "当前胎次").step, 1);
});

test("date controls preserve farm wall-clock time and keep non-native legacy values editable", () => {
  const value = "2026-09-08 00:15:00";
  const native = dateControlValue(value, "datetime-local");
  assert.equal(native, "2026-09-08T00:15:00");
  assert.equal(parseBusinessDate(native.replace("T", " "), "Asia/Shanghai"), Date.UTC(2026, 8, 7, 16, 15));
  assert.equal(dateControlValue("2026/09/08", "date"), null);
  assert.equal(dateControlValue("2026-09-08T00:15:00Z", "datetime-local"), null);
  assert.equal(dateControlValue("2026-09-08", "date"), "2026-09-08");
});

test("structured detail editors preserve all fields and keep malformed legacy drafts", () => {
  for (const [column, value] of [
    ["投喂明细", "豆粕|12.50;玉米|30"],
    ["产羔明细", "00012|母羊|||是|否;00013|公羊|3.50|2026-09-08|是|否"],
    ["用料明细", "豆粕|批次0001|100|98"],
    ["投喂分配明细", "一舍|20|50.25"],
  ]) assert.equal(serializeDetailRows(parseDetailRows(value, column)), value);
  assert.deepEqual(parseDetailRows("豆粕|2；玉米|3", "投喂明细"), [["豆粕", "2"], ["玉米", "3"]]);
  assert.equal(parseDetailRows("豆粕|2|未识别旧字段", "投喂明细"), null);
  assert.deepEqual(parseDetailRows("", "投喂明细"), []);
});

test("structured feed input produces exactly the canonical audited business command", async () => {
  const workspace = workflowFixture().workspace();
  const values = { 圈舍: "育肥二圈", 方式: "限量投喂", 发生日期: "2026-09-08 08:30:00", 投喂明细: "豆粕|12.50", 备注: "现场记录" };
  const original = await buildBusinessCommands({ sheet: "投喂", values }, workspace, { identity: "form-compatibility" });
  const edited = await buildBusinessCommands({ sheet: "投喂", values: { ...values, 投喂明细: serializeDetailRows(parseDetailRows(values.投喂明细, "投喂明细")) } }, workspace, { identity: "form-compatibility" });
  assert.deepEqual(edited, original);
});

const sheep = [
  { id: "a", earTag: "0001", status: "active", sex: "母", pen: "一舍", breed: "湖羊" },
  { id: "b", earTag: "0002", status: "active", sex: "公", pen: "二舍", breed: "湖羊" },
  { id: "c", earTag: "0003", status: "removed", sex: "母", pen: "一舍", breed: "湖羊" },
];
const assignments = indexAssignments([
  { sheepID: "a", labelIDsJSON: '["red","blue"]' },
  { sheepID: "a", labelIDsJSON: '["green"]' },
  { sheepID: "c", labelIDsJSON: '["red"]' },
]);
const ids = filters => filterSheep(sheep, assignments, filters).map(row => row.id);

test("indexed list filtering preserves active/history, query and pen semantics", () => {
  assert.deepEqual(ids({}), ["a", "b"]);
  assert.deepEqual(ids({ presence: "removed" }), ["c"]);
  assert.deepEqual(ids({ presence: "all", penFilter: "一舍", query: " 000 " }), ["a", "c"]);
  assert.deepEqual(ids({ sex: "母", query: "湖羊" }), ["a"]);
});

test("label filtering preserves any/all/none and first-assignment semantics", () => {
  assert.deepEqual(ids({ presence: "all", selectedLabels: ["red"] }), ["a", "c"]);
  assert.deepEqual(ids({ presence: "all", selectedLabels: ["red", "blue"], labelMode: "all" }), ["a"]);
  assert.deepEqual(ids({ labelMode: "none" }), ["b"]);
  assert.deepEqual(ids({ selectedLabels: ["green"] }), []);
});

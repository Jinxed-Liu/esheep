// UI metadata only. The canonical import schema and command validation remain authoritative.
const choices = {
  性别: ["母羊", "公羊", "未知"], 方式: ["限量投喂", "自由采食"],
  顿次: ["早", "中", "晚", "全天汇总"], 启用: ["是", "否"],
  配种轮次: ["新一轮配种", "本轮补配"], 父本来源: ["未知", "种公羊", "冻精供体"],
};
const typeChoices = { 离场: ["出售", "淘汰", "死亡", "转出"], 健康目录: ["疫苗", "治疗"], 库存入库: ["疫苗", "治疗"], 健康记录: ["疫苗", "治疗"], 繁殖记录: ["配种", "孕检", "流产"] };
const integers = new Set(["当前胎次", "复免间隔天", "孕检间隔天", "妊娠周期天", "断奶日龄", "提前预警天数", "实际羊数"]);
export function recordFieldSpec(sheet, column) {
  const options = column === "类型" ? typeChoices[sheet] : choices[column];
  if (options) return { type: "select", options };
  if (column === "每日汇总时间") return { type: "time", step: 60 };
  if (column.includes("日期") || column === "有效期") return { type: column === "发生日期" ? "datetime-local" : "date", step: 1 };
  if (integers.has(column)) return { type: "number", inputMode: "numeric", min: 0, step: 1 };
  if (/kg|数量|剂量|金额|干物质|公斤/.test(column)) return { type: "number", inputMode: "decimal", step: "any", ...(column === "调整数量" ? {} : { min: 0 }) };
  if (/明细|列表/.test(column) || ["备注", "内容", "步骤"].includes(column)) return { type: "textarea" };
  return { type: "text" };
}

// No Date/UTC conversion: these are wall-clock values in the farm's timezone.
export function dateControlValue(value, type) {
  const text = String(value ?? "");
  if (!text) return "";
  if (type === "date") return /^\d{4}-\d{2}-\d{2}$/.test(text) ? text : null;
  if (type !== "datetime-local") return text;
  if (!/^\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2})?)?$/.test(text)) return null;
  return text.includes("T") || text.includes(" ") ? text.replace(" ", "T") : `${text}T00:00`;
}

export const detailColumns = {
  投喂明细: ["原料名称", "用量kg"],
  产羔明细: ["耳号", "性别", "体重kg", "称重日期", "是否建档", "是否死胎"],
  用料明细: ["原料名称", "库存批次名称", "计划公斤", "实际公斤"],
  投喂分配明细: ["圈舍", "实际羊数", "实际公斤"],
};
export function parseDetailRows(value, column) {
  const width = detailColumns[column].length;
  const rows = String(value ?? "").split(/[;；,，、\n]/).map(v => v.trim()).filter(Boolean).map(v => v.split("|"));
  // Keep malformed legacy drafts editable as text rather than silently dropping columns.
  return rows.every(row => row.length === width) ? rows : null;
}
export function serializeDetailRows(rows) { return rows.map(row => row.join("|")).join(";"); }

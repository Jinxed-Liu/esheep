export const pageTitles = {
  home: "首页", insights: "洞察", entry: "录入", feeding: "投喂", search: "搜索", flock: "羊只", pens: "羊舍",
  events: "事件历史", alerts: "待办与异常", care: "健康与繁殖", batches: "生产批次", settings: "账户与牧场设置",
  assistant: "牧场助手", "feed-history": "投喂历史", ingredients: "原料库", tmr: "TMR",
  "tmr-feed": "TMR投喂", "tmr-produce": "TMR制作", "tmr-batches": "TMR批次", "tmr-monitor": "TMR监控", "tmr-plans": "TMR计划", "tmr-formulas": "TMR配方",
};
const fields = ["selectedID", "query", "presence", "sex", "penFilter", "labelMode", "type", "start", "end", "kind", "penScope"];
export function readRoute(href) {
  const url = new URL(href, "https://esheep.invalid");
  const page = Object.hasOwn(pageTitles, url.searchParams.get("view")) ? url.searchParams.get("view") : "home";
  const context = {};
  for (const field of fields) if (url.searchParams.has(field)) context[field] = url.searchParams.get(field).slice(0, 500);
  if (url.searchParams.has("labels")) context.selectedLabels = url.searchParams.getAll("labels").slice(0, 100);
  const pageNumber = Number(url.searchParams.get("listPage"));
  if (Number.isSafeInteger(pageNumber) && pageNumber > 0) context.listPage = pageNumber;
  return { page, context, farmID: url.searchParams.get("farm") || undefined };
}
export function routeURL(href, route) {
  const url = new URL(href, "https://esheep.invalid");
  for (const key of ["view", "farm", ...fields, "labels", "listPage"]) url.searchParams.delete(key);
  if (route.page !== "home") url.searchParams.set("view", route.page);
  if (route.farmID) url.searchParams.set("farm", route.farmID);
  for (const field of fields) {
    const value = route.context?.[field];
    if (typeof value === "string" && value) url.searchParams.set(field, value);
  }
  for (const id of route.context?.selectedLabels ?? []) url.searchParams.append("labels", id);
  if (route.context?.listPage > 0) url.searchParams.set("listPage", String(route.context.listPage));
  // Preserve OAuth callback fragments and unrelated query parameters.
  return `${url.pathname}${url.search}${url.hash}`;
}

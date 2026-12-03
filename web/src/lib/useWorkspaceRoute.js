import { createContext, useCallback, useContext, useEffect, useRef, useState } from "react";
import { readRoute, routeURL } from "./routeState.js";

export const RouteContext = createContext(null);
export function useRouteField(key, fallback, routeFallback) {
  const route = useContext(RouteContext);
  const [local, setLocal] = useState(fallback);
  const missing = routeFallback === undefined ? local : routeFallback;
  return route ? [Object.hasOwn(route.context, key) ? route.context[key] : missing,
    value => route.update(key, old => typeof value === "function" ? value(old ?? missing) : value)] : [local, setLocal];
}

export function useWorkspaceRoute() {
  const [request, setRequest] = useState(() => ({ ...readRoute(window.location.href), preserveScroll: true }));
  const current = useRef(request);
  const remembered = useRef(new Map());
  const publish = useCallback((next, replace = false) => {
    const href = routeURL(window.location.href, next);
    const previous = current.current;
    if (href === `${window.location.pathname}${window.location.search}${window.location.hash}` && next.page === previous.page && next.farmID === previous.farmID && JSON.stringify(next.context) === JSON.stringify(previous.context)) return;
    remembered.current.set(`${previous.farmID ?? ""}:${previous.page}`, previous.context);
    window.history[replace ? "replaceState" : "pushState"]({ ...window.history.state, esheep: true }, "", href);
    current.current = next;
    setRequest(next);
  }, []);
  useEffect(() => {
    const onPop = () => {
      const next = { ...readRoute(window.location.href), preserveScroll: true };
      remembered.current.set(`${current.current.farmID ?? ""}:${current.current.page}`, current.current.context);
      current.current = next;
      setRequest(next);
    };
    window.addEventListener("popstate", onPop);
    return () => window.removeEventListener("popstate", onPop);
  }, []);
  const navigate = useCallback((page, context) => {
    const farmID = current.current.farmID;
    publish({ page, farmID, context: context ?? remembered.current.get(`${farmID ?? ""}:${page}`) ?? {}, preserveScroll: false });
  }, [publish]);
  const update = useCallback((key, value, page) => {
    const route = current.current;
    // A previous page can remain visible while the destination loads.
    if (page && page !== route.page) return;
    const resolved = typeof value === "function" ? value(route.context[key]) : value;
    const context = { ...route.context, [key]: resolved };
    if (!["listPage", "selectedID"].includes(key)) context.listPage = 0;
    publish({ ...route, context, preserveScroll: true }, key !== "selectedID");
  }, [publish]);
  const bindFarm = useCallback((farmID, reset = false) => {
    const route = current.current;
    if (farmID === route.farmID && !reset) return;
    const changedFarm = route.farmID && route.farmID !== farmID;
    publish({ ...route, farmID, context: changedFarm || reset ? {} : route.context, preserveScroll: true }, true);
  }, [publish]);
  const reset = useCallback(() => {
    remembered.current.clear();
    publish({ page: "home", context: {}, preserveScroll: false }, true);
    remembered.current.clear();
  }, [publish]);
  return { request, navigate, update, bindFarm, reset };
}

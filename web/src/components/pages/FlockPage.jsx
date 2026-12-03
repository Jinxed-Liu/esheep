import SheepProductionDetail from "./SheepProductionDetail.jsx";
import SheepLabelPanel, {LabelChips, LabelFilter, SheepIdentityImage} from "./SheepLabels.jsx";
import { indexAssignments, filterSheep } from "../../lib/flockFilter.js";
import { useRouteField } from "../../lib/useWorkspaceRoute.js";
import "./FlockPage.css";
import { exportEventsCSV,eventExportFileName,downloadFile } from "../../lib/eventExport.js";
import { useDeferredValue, useEffect, useId, useMemo, useRef, useState } from "react";
import { Barn } from "@phosphor-icons/react/Barn";
import { MagnifyingGlass } from "@phosphor-icons/react/MagnifyingGlass";
import { Scales } from "@phosphor-icons/react/Scales";
import { Tag } from "@phosphor-icons/react/Tag";
import { X } from "@phosphor-icons/react/X";
import { formatDateTime, PageTop, ProjectionNotice, Segmented } from "./FeaturePageShared.jsx";
import PenManagementPage from "./PenManagementPage.jsx";

export default function FlockPage({ workspace, initialView = "sheep", selectedID, initialPenScope, resumePenDraft, onCreateRecord, onLabelSubmit, onPenSubmit, onNavigate, onReproductionSubmit }) {
  const timeZone = workspace.farm?.timeZoneIdentifier || "Asia/Shanghai";
  const baseline = workspace.projectionCoverage?.baseline;
  const [view, setView] = useState(initialView);
  const [filter, setFilter] = useRouteField("query", "");
  const [filtersOpen, setFiltersOpen] = useState(false);
  const [fullTable, setFullTable] = useState(false);
  const tableID = useId();
  const [labelPanel,setLabelPanel]=useState(null);
  const [selectedLabels,setSelectedLabels]=useRouteField("selectedLabels", []);
  const [labelMode,setLabelMode]=useRouteField("labelMode", "any");
  const catalog=workspace.models?.SheepLabelRecord??[];
  const assignments=workspace.models?.SheepLabelAssignmentRecord??[];
  const assignmentIndex = useMemo(() => indexAssignments(assignments), [assignments]);
  const labelAssignment = id => assignmentIndex.get(id);

  const [requestedPage,setPage]=useRouteField("listPage", 0);
  const [presence,setPresence]=useRouteField("presence", "active");
  const [sex,setSex]=useRouteField("sex", "");
  const [penFilter,setPenFilter]=useRouteField("penFilter", "");
  const [checked,setChecked]=useState([]);
  const [selection, setSelection] = useRouteField("selectedID", selectedID ?? null, null);
  const detail = useRef(null);
  const checkedSet = useMemo(() => new Set(checked), [checked]);

  useEffect(() => {
    if (!selection || !detail.current) return;
    detail.current.querySelector("h2")?.focus({ preventScroll: true });
    if (window.matchMedia("(max-width: 600px)").matches) detail.current.scrollIntoView({ block: "start" });
  }, [selection]);

  useEffect(()=>{setChecked([]);},[selectedLabels,labelMode,filter,presence,sex,penFilter]);
  useEffect(() => setView(initialView), [initialView]);
  const deferredFilter = useDeferredValue(filter);
  const lowerFilter = deferredFilter.trim().toLowerCase();
  const sheepRows = useMemo(() => filterSheep(workspace.allSheep ?? workspace.sheep, assignmentIndex,
    { presence, sex, penFilter, selectedLabels, labelMode, query: deferredFilter }),
    [workspace.allSheep, workspace.sheep, assignmentIndex, presence, sex, penFilter, selectedLabels, labelMode, deferredFilter]);
  const page = Math.min(requestedPage, Math.max(0, Math.ceil(sheepRows.length / 100) - 1));
  const penRows = useMemo(
    () => workspace.pens.filter((pen) => [pen.name, pen.purpose, pen.status].some((value) => String(value ?? "").toLowerCase().includes(lowerFilter))),
    [lowerFilter, workspace.pens],
  );
  const selectedEntity = view === "sheep"
    ? (workspace.allSheep??workspace.sheep).find((sheep) => sheep.id === selection)
    : workspace.pens.find((pen) => pen.id === selection);

  function changeView(nextView) {
    if (onNavigate) { onNavigate(nextView === "pens" ? "pens" : "flock"); return; }
    setView(nextView);
    setSelection(null);
    setFilter("");
  }

  if (view === "pens") return <PenManagementPage workspace={workspace} selectedID={selectedID} initialScope={initialPenScope} resumeDraft={resumePenDraft} onSubmit={onPenSubmit} onShowSheep={() => changeView("sheep")} onNavigate={onNavigate} onCreateRecord={onCreateRecord} />;

  return (
    <main className="page feature-page flock-page">
      <PageTop
        title={view === "sheep" ? "羊只" : "圈舍"}
        description={view === "sheep" ? "查看当前在场羊只、生产阶段、圈舍与最近体重。" : "查看有羊圈舍、用途、当前存栏和状态。"}
        actionLabel={view === "sheep" ? "新建羊只" : undefined}
        onAction={() => onCreateRecord("addSheep")}
        icon={Tag}
      />
      <section className="workspace-panel entity-workspace">
        <div className="workspace-toolbar">
          <Segmented items={[{ id: "sheep", label: "羊只" }, { id: "pens", label: "圈舍" }]} value={view} onChange={changeView} />
          <label className="inline-search"><MagnifyingGlass size={18} /><input aria-label="筛选羊只" type="search" value={filter} onChange={(event) => setFilter(event.target.value)} placeholder={view === "sheep" ? "筛选耳号、品种或圈舍" : "筛选圈舍、用途或状态"} /></label>
          <button className="secondary-button flock-filter-toggle" aria-expanded={filtersOpen} aria-controls={`${tableID}-filters`} onClick={() => setFiltersOpen(v => !v)}>筛选{sex || penFilter || selectedLabels.length || labelMode === "none" || presence !== "active" ? " · 已设置" : ""}</button>
        </div>
        {workspace.mode === "cloud" && workspace.projectionCoverage?.incompleteSheep ? (
          <ProjectionNotice>当前在场数量保留云端有效状态（{workspace.metrics.activeSheep.toLocaleString("zh-CN")} 只）；{baseline?.status === "loaded" ? `紧凑基线已展开，仍有 ${workspace.projectionCoverage.incompleteSheep.toLocaleString("zh-CN")} 只资料不完整。` : `紧凑基线未能读取（${baseline?.reason || "未知原因"}），不猜填旧值。`}</ProjectionNotice>
        ) : null}
        <div id={`${tableID}-filters`} className={`flock-filters ${filtersOpen ? "is-open" : ""}`}>
          <div className="workspace-toolbar">
            <label>状态<select value={presence} onChange={e=>setPresence(e.target.value)}><option value="active">在场</option><option value="removed">离场 / 历史</option><option value="all">全部档案</option></select></label>
            <label>性别<select value={sex} onChange={e=>setSex(e.target.value)}><option value="">全部</option><option>母</option><option>公</option></select></label>
            <label>圈舍<select value={penFilter} onChange={e=>setPenFilter(e.target.value)}><option value="">全部</option>{workspace.pens.map(p=><option key={p.id}>{p.name}</option>)}</select></label>
            <LabelFilter catalog={catalog} selected={selectedLabels} onChange={setSelectedLabels} mode={labelMode} onMode={setLabelMode}/>
            <button className="text-button" onClick={()=>{setPresence("active");setSex("");setPenFilter("");setSelectedLabels([]);setLabelMode("any");}}>重置筛选</button>
            <button className="secondary-button" onClick={()=>setLabelPanel({targets:null})}>标签管理</button>
          </div>
        </div>
        {checked.length ? <div className="workspace-toolbar flock-batch-actions" aria-label="已选羊只操作">
          <span>已选 {checked.length} 只</span>
          <button className="secondary-button" onClick={()=>onCreateRecord("健康记录",{values:{"羊只耳号列表":checked.join(";"),"类型":"治疗"}})}>批量健康记录</button>
          <button className="secondary-button" onClick={()=>onCreateRecord("离场",{values:{"羊只耳号列表":checked.join(";"),"类型":"出售"}})}>批量离场</button>
          <button className="secondary-button" onClick={()=>onCreateRecord("生产批次",{values:{"羊只耳号列表":checked.join(";")}})}>建立生产批次</button>
          <button className="secondary-button" onClick={()=>setLabelPanel({targets:(workspace.allSheep??workspace.sheep).filter(s=>checkedSet.has(s.earTag)).map(s=>s.id)})}>批量标签</button>
          <button className="text-button" onClick={()=>setChecked([])}>取消选择</button>
        </div> : null}
        <div className="workspace-toolbar flock-pagination">
          <span>{sheepRows.length} 只 · 第 {page+1} / {Math.max(1,Math.ceil(sheepRows.length/100))} 页</span>
          <button className="text-button" disabled={!page} onClick={()=>setPage(page-1)}>上一页</button>
          <button className="text-button" disabled={(page+1)*100>=sheepRows.length} onClick={()=>setPage(page+1)}>下一页</button>
          <button className="text-button flock-table-toggle" aria-pressed={fullTable} onClick={()=>setFullTable(v=>!v)}>{fullTable?"简洁列表":"完整表格"}</button>
        </div>
        <p className="flock-scroll-hint">完整表格可横向滚动查看，耳号列保持可见。</p>
        <div className={`entity-content ${selectedEntity ? "with-detail" : ""}`}>
          <div className={`table-scroll flock-table-region ${fullTable ? "full-table" : "compact-list"}`} tabIndex={0} role="region" aria-label="羊只记录">
            {view === "sheep" ? (
              <table className="data-table selectable-table flock-table"><caption className="visually-hidden">羊只记录</caption>
                <thead><tr><th scope="col"><input aria-label="选择当前筛选全部羊只" type="checkbox" checked={Boolean(sheepRows.length)&&sheepRows.every(s=>checkedSet.has(s.earTag))} onChange={e=>setChecked(e.target.checked?sheepRows.map(s=>s.earTag):[])}/></th><th scope="col">耳号</th><th scope="col">标签</th><th scope="col">品种</th><th scope="col">性别</th><th scope="col">生产阶段</th><th scope="col">当前圈舍</th><th scope="col">最近体重</th><th scope="col">本轮繁殖状态</th><th scope="col">更新时间</th></tr></thead>
                <tbody>{sheepRows.length ? sheepRows.slice(page*100,(page+1)*100).map((sheep) => (
                  <tr className={selection === sheep.id ? "selected" : ""} key={sheep.id} onClick={() => setSelection(sheep.id)}>
                    <td onClick={e=>e.stopPropagation()}><input aria-label={`选择 ${sheep.earTag}`} type="checkbox" checked={checkedSet.has(sheep.earTag)} onChange={e=>setChecked(ids=>e.target.checked?[...ids,sheep.earTag]:ids.filter(id=>id!==sheep.earTag))}/></td><th scope="row"><button className="flock-identity" onClick={event=>{event.stopPropagation();setSelection(sheep.id);}} aria-label={`查看羊只 ${sheep.earTag}`}><SheepIdentityImage sheep={sheep}/><strong>{sheep.earTag}</strong></button></th><td><LabelChips catalog={catalog} assignment={labelAssignment(sheep.id)}/></td><td>{sheep.breed}</td><td>{sheep.sex}</td><td><span className="status-text">{sheep.stage}</span></td><td data-label="圈舍">{sheep.pen}</td><td data-label="体重">{sheep.weight == null ? "—" : `${sheep.weight} kg`}</td><td data-label="繁殖">{workspace.reproductionPreBreedingLambIDs?.includes(sheep.id)?"羔羊未进入繁殖管理":workspace.reproductionStates?.[sheep.id]?.displayState??"—"}</td><td>{formatDateTime(sheep.updatedAt, timeZone)}</td>
                  </tr>
                )) : <tr><td colSpan="10"><div className="empty-state">没有匹配的羊只。</div></td></tr>}</tbody>
              </table>
            ) : (
              <table className="data-table selectable-table">
                <thead><tr><th scope="col">圈舍</th><th scope="col">用途</th><th scope="col">在场羊只</th><th scope="col">状态</th><th scope="col">最近更新</th></tr></thead>
                <tbody>{penRows.length ? penRows.map((pen) => (
                  <tr className={selection === pen.id ? "selected" : ""} key={pen.id} tabIndex="0" onClick={() => setSelection(pen.id)} onKeyDown={(event) => { if (event.key === "Enter") setSelection(pen.id); }}>
                    <td><strong>{pen.name}</strong></td><td>{pen.purpose}</td><td>{pen.headCount ?? "—"}</td><td><span className={`state-label ${pen.status === "正常" ? "success" : "warning"}`}>{pen.status}</span></td><td>{formatDateTime(pen.updatedAt, timeZone)}</td>
                  </tr>
                )) : <tr><td colSpan="5"><div className="empty-state">没有匹配的有羊圈舍。</div></td></tr>}</tbody>
              </table>
            )}
          </div>
          {selectedEntity ? (
            <aside ref={detail} className="entity-detail-pane" aria-label="羊只详情">
              <button className="icon-button detail-close" type="button" onClick={() => setSelection(null)} aria-label="关闭详情"><X size={19} /></button>
              <span className="detail-hero-icon">{view === "sheep" ? <SheepIdentityImage sheep={selectedEntity}/> : <Barn size={27} />}</span>
              <p className="eyebrow">{view === "sheep" ? "SHEEP PROFILE" : "PEN PROFILE"}</p>
              <h2 tabIndex={-1}>{view === "sheep" ? selectedEntity.earTag : selectedEntity.name}</h2>
              {view === "sheep" ? (
                <>
                  <SheepProductionDetail key={selectedEntity.id} workspace={workspace} sheep={selectedEntity} onCreateRecord={onCreateRecord} onReproductionSubmit={onReproductionSubmit}/>
                  <dl><div><dt>品种 / 性别</dt><dd>{selectedEntity.breed} · {selectedEntity.sex}</dd></div><div><dt>当前圈舍</dt><dd>{selectedEntity.pen}</dd></div><div><dt>生产阶段</dt><dd>{selectedEntity.stage}</dd></div><div><dt>最近体重</dt><dd>{selectedEntity.weight == null ? "—" : `${selectedEntity.weight} kg`}</dd></div><div><dt>更新时间</dt><dd>{formatDateTime(selectedEntity.updatedAt, timeZone)}</dd></div></dl>
                  <dl>{[["出生日期",selectedEntity.birthAt],["入场日期",selectedEntity.enteredAt],["离场日期",selectedEntity.removedAt]].map(([label,date])=><div key={label}><dt>{label}</dt><dd>{date?formatDateTime(date,timeZone):"未填写"}</dd></div>)}{["damID","sireID"].map(key=><div key={key}><dt>{key==="damID"?"母本":"父本"}</dt><dd>{workspace.allSheep?.find(s=>s.id===workspace.models?.SheepRecord?.find(s=>s.id===selectedEntity.id)?.[key])?.earTag??"未关联"}</dd></div>)}</dl>
                  <dl>{(()=>{const raw=workspace.models?.SheepRecord?.find(s=>s.id===selectedEntity.id);if(!raw)return null;return [["在场状态",raw.isHistoricalArchive?"历史档案":({active:"在场",removed:"离场",deceased:"死亡"})[raw.statusRawValue]||raw.statusRawValue],["种公羊",raw.isBreedingRam?"是":"否"],["冻精供体",raw.semenDonorNameSnapshot||"未关联"],["已完成产羔胎次",workspace.reproductionStates?.[raw.id]?.completedParity??"未确认"],["备注",raw.note||"未填写"],["档案编号",raw.id]].map(([label,value])=><div key={label}><dt>{label}</dt><dd>{value}</dd></div>);})()}</dl>
                  <h3>标签</h3><LabelChips catalog={catalog} assignment={labelAssignment(selectedEntity.id)} limit={100}/><p>主标签：{catalog.find(l=>l.id===labelAssignment(selectedEntity.id)?.primaryLabelID)?.name??"无"}</p><button className="secondary-button" onClick={()=>setLabelPanel({targets:[selectedEntity.id]})}>编辑标签与档案</button>
                  <details><summary>标签变更记录</summary>{(workspace.models?.SheepLabelChangeRecord??[]).filter(c=>c.sheepID===selectedEntity.id).sort((a,b)=>b.occurredAt-a.occurredAt).map(c=><p key={c.id}>{formatDateTime(c.occurredAt,timeZone)} · {c.detail} · 操作账号：{c.accountID}</p>)}</details>
                  <h3>完整业务历史</h3><button className="secondary-button" onClick={()=>downloadFile(exportEventsCSV(workspace.events.filter(e=>e.relatedSheepIDs?.includes(selectedEntity.id)),{timeZone}),eventExportFileName(`${workspace.farm.name}_${selectedEntity.earTag}`,{timeZone}))}>导出此羊全部事件</button><div className="sheep-event-history">{workspace.events.filter(e=>e.relatedSheepIDs?.includes(selectedEntity.id)).map(e=><details key={e.id}><summary>{formatDateTime(e.at,timeZone)} · {e.label}</summary><p>{e.detail}</p><p>{e.note}</p><dl>{e.fields?.map(f=><div key={f.label}><dt>{f.label}</dt><dd>{f.value}</dd></div>)}</dl></details>)}</div>
                  <div className="detail-actions"><button className="primary-button" type="button" onClick={() => onCreateRecord("weight",{values:{"耳号":selectedEntity.earTag}})}><Scales size={18} />记录称重</button><button className="secondary-button" type="button" onClick={() => onCreateRecord("transfer",{values:{"耳号":selectedEntity.earTag}})}>转群</button></div>
                </>
              ) : (
                <>
                  <dl><div><dt>用途</dt><dd>{selectedEntity.purpose}</dd></div><div><dt>当前羊只</dt><dd>{selectedEntity.headCount ?? "—"} 只</dd></div><div><dt>状态</dt><dd>{selectedEntity.status}</dd></div><div><dt>更新时间</dt><dd>{formatDateTime(selectedEntity.updatedAt, timeZone)}</dd></div></dl>
                  <div className="detail-actions"><button className="primary-button" type="button" onClick={() => onCreateRecord("feed")}><Barn size={18} />记录投喂</button></div>
                </>
              )}
            </aside>
          ) : null}
        </div>
        <footer className="panel-footer">{view === "sheep" ? `当前显示 ${sheepRows.length} 条记录` : `当前显示 ${penRows.length} 个有羊圈舍`}</footer>
      </section>
    {labelPanel?<SheepLabelPanel workspace={workspace} targets={labelPanel.targets} onClose={()=>setLabelPanel(null)} onSubmit={onLabelSubmit} onViewLabel={id=>{setSelectedLabels([id]);setLabelMode("any");setPresence("active");}}/>:null}
    </main>
  );
}

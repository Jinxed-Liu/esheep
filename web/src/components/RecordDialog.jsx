import { useId, useMemo, useRef, useState } from "react";
import { X } from "@phosphor-icons/react/X";
import ReproductionEntryContext from "./ReproductionEntryContext.jsx";
import ModalDialog from "./ModalDialog.jsx";
import { additionalRecordSchemas } from "../lib/additionalRecordSchemas.js";
import contract from "../../public/downloads/eSheepPlus_全功能录入模板_v7.json";
import { farmDateText } from "../lib/eventExport.js";
import { dateControlValue, detailColumns, parseDetailRows, recordFieldSpec, serializeDetailRows } from "../lib/recordFields.js";

const aliases = { addSheep: "新建羊只", weight: "称重", transfer: "转群", removal: "离场", feed: "投喂", health: "健康记录", note: "备注", reproduction: "繁殖记录", lambing: "产羔", weaning: "断奶" };
export const recordSchemas = [...contract.schemas, ...additionalRecordSchemas];

function Field({ sheet, column, value, onChange, required, suggestions = [], example = "", autoFocus, inDetail = false }) {
  const id = useId();
  const spec = recordFieldSpec(sheet, column);
  if (["是否建档", "是否死胎"].includes(column)) Object.assign(spec, { type: "select", options: ["是", "否"] });
  let displayValue = value ?? "";
  if (["date", "datetime-local"].includes(spec.type)) {
    const converted = dateControlValue(displayValue, spec.type);
    // Preserve imported dates that cannot be represented by a native date input.
    if (converted === null) spec.type = "text";
    else displayValue = converted;
  }
  const { options, ...inputProps } = spec;
  const props = { id, name: column, value: displayValue, required, autoFocus, "data-initial-focus": autoFocus || undefined,
    onChange: event => onChange(spec.type === "datetime-local" ? event.target.value.replace("T", " ") : event.target.value) };
  return <div className="record-field"><label htmlFor={id}>{column}{required ? " *" : ""}</label>
    {spec.type === "select" ? <select {...props}><option value="">请选择</option>
      {value && !options.includes(value) ? <option value={value}>{value}</option> : null}
      {options.map(option => <option key={option}>{option}</option>)}
    </select> : spec.type === "textarea" ? <textarea {...props} rows={3} /> : <>
      <input {...props} {...inputProps} placeholder={example} list={suggestions.length ? `${id}-suggestions` : undefined}
        {...(spec.type === "text" ? { autoCorrect: "off", autoCapitalize: "none", spellCheck: false, ...(inDetail ? { pattern: "[^\\|;；,，、\\n]*", title: "请勿输入分隔符，每项内容分别填写。" } : {}) } : {})} />
      {suggestions.length ? <datalist id={`${id}-suggestions`}>{suggestions.map(item => <option key={item} value={item} />)}</datalist> : null}
    </>}
  </div>;
}

function DetailLines({ column, value, onChange, suggestions, required }) {
  const columns = detailColumns[column];
  const [rows, setRows] = useState(() => parseDetailRows(value, column));
  const [keys, setKeys] = useState(() => (parseDetailRows(value, column) ?? []).map(() => crypto.randomUUID()));
  if (rows === null) return <Field column={column} value={value} onChange={onChange} required={required} />;
  function update(next, nextKeys = keys) { setRows(next); setKeys(nextKeys); onChange(serializeDetailRows(next)); }
  return <fieldset className="record-detail-lines"><legend>{column}{required ? " *" : ""}</legend>
    {rows.map((row, index) => <div className="record-detail-row" key={keys[index]}>
      <strong>第 {index + 1} 项</strong><div className="form-grid two-columns">
        {columns.map((name, cell) => <Field key={name} column={name} value={row[cell]} inDetail
          required={column === "产羔明细" ? !["体重kg", "称重日期"].includes(name) : true}
          suggestions={suggestions(name)} onChange={next => update(rows.map((r, i) => i === index ? r.map((v, j) => j === cell ? next : v) : r))} />)}
      </div><button type="button" className="text-button" onClick={() => update(rows.filter((_, i) => i !== index), keys.filter((_, i) => i !== index))}>移除第 {index + 1} 项</button>
    </div>)}
    <button type="button" className="secondary-button" onClick={() => update([...rows, columns.map(() => "")], [...keys, crypto.randomUUID()])}>添加一项</button>
    {!rows.length ? <p className="record-field-hint">点击“添加一项”，分别填写各项内容。</p> : null}
  </fieldset>;
}

export function RecordDialog({ requestedType, workspace, initialDraft, initialValues, onClose, onSave }) {
  const initialSheet = initialDraft?.record.sheet ?? aliases[requestedType] ?? (recordSchemas.some(s => s.name === requestedType) ? requestedType : "");
  const timeZone = workspace.farm.timeZoneIdentifier || "Asia/Shanghai";
  function defaults(name) {
    const schema = recordSchemas.find(s => s.name === name);
    return Object.fromEntries((schema?.required ?? []).filter(c => c.includes("日期")).map(c => [c, farmDateText(Date.now(), timeZone, c === "发生日期")]));
  }
  const [sheet, setSheet] = useState(initialSheet);
  const [values, setValues] = useState(() => initialDraft?.record.values ?? { ...defaults(initialSheet), ...initialValues });
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const errorRef = useRef(null);
  const titleID = useId();
  const schema = recordSchemas.find(s => s.name === sheet);
  const choices = useMemo(() => ({
    ears: [...new Set((workspace.allSheep ?? workspace.sheep).map(s => s.earTag))], pens: workspace.pens.map(p => p.name),
    ingredients: workspace.ingredients?.map(i => i.name) ?? [],
    breeding: (workspace.models?.ReproductionRecord ?? []).filter(r => r.kindRawValue === "breeding" && r.deletedAt == null).map(r => r.id),
  }), [workspace]);
  const suggestions = column => column === "关联配种记录" ? choices.breeding : column.includes("耳号") ? choices.ears : column.includes("圈舍") ? choices.pens : column === "原料名称" ? choices.ingredients : [];
  async function save(submit) {
    if (busy) return;
    setBusy(true); setError("");
    try {
      if (submit) for (const column of schema.required) {
        if (column !== "导入键" && !String(values[column] ?? "").trim()) throw new Error(`请填写${column}。`);
      }
      await onSave({ sheet, values }, initialDraft?.id, submit); onClose();
    } catch (cause) { setError(cause.message); requestAnimationFrame(() => errorRef.current?.focus()); }
    finally { setBusy(false); }
  }
  return <ModalDialog className="record-dialog" aria-labelledby={titleID} onClose={onClose} busy={busy}>
    <header><span><h2 id={titleID}>{sheet || "新建记录"}</h2><p>可保存草稿或核对后正式提交。日期和时间按牧场时区 {timeZone} 记录。</p></span><button type="button" className="icon-button" disabled={busy} onClick={onClose} aria-label="关闭"><X size={23} /></button></header>
    {!schema ? <div className="record-type-grid">{recordSchemas.map((s, i) => <button key={s.name} autoFocus={i === 0} data-initial-focus={i === 0 || undefined} onClick={() => { setSheet(s.name); setValues(defaults(s.name)); setError(""); }}>{s.name}</button>)}</div> :
      <form key={sheet} onSubmit={event => { event.preventDefault(); void save(true); }}>
        {["繁殖记录", "产羔"].includes(sheet) ? <ReproductionEntryContext workspace={workspace} values={values} sheet={sheet} /> : null}
        <div className="form-grid two-columns">{schema.columns.filter(c => c !== "导入键").map((column, index) => detailColumns[column]
          ? <DetailLines key={column} column={column} value={values[column]} required={schema.required.includes(column)} suggestions={suggestions} onChange={value => setValues(v => ({ ...v, [column]: value }))} />
          : <Field key={column} sheet={sheet} column={column} value={values[column]} autoFocus={index === 0}
            required={schema.required.includes(column)} suggestions={suggestions(column)} example={schema.example[schema.columns.indexOf(column)] || ""}
            onChange={value => setValues(v => ({ ...v, [column]: value }))} />)}</div>
        {schema.hint ? <p>{schema.hint.split("。").filter(sentence => !sentence.includes("|" ) && !sentence.includes("分号分隔")).filter(Boolean).join("。") + "。"}</p> : null}
        {error ? <p className="form-error" role="alert" tabIndex={-1} ref={errorRef}>{error}</p> : null}
        <footer><button type="button" className="text-button" disabled={busy || Boolean(initialDraft)} onClick={() => setSheet("")}>选择其他类型</button><div>
          <button type="button" className="secondary-button" disabled={busy} onClick={() => save(false)}>保存草稿</button>
          <button type="submit" className="primary-button" disabled={busy}>{busy ? "正在保存…" : "正式提交云端"}</button>
        </div></footer>
      </form>}
  </ModalDialog>;
}

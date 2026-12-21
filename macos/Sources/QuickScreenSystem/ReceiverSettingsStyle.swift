extension MacReceiver {
    // TV controls and spacing follow android-tv/web-admin/styles.css. The desktop
    // preview uses the remaining width on large screens and folds on phones.
    static let receiverStyle = #"""
    :root { --bg: #0b101b; --surface: #141c2f; --surface-2: #1c2640; --border: rgba(255, 255, 255, 0.12); --text: #eef3ff; --muted: #9aa9c9; --primary: #3b82f6; --primary-hover: #2563eb; --danger: #ef4444; --ok: #10b981; --warn: #f59e0b; --radius: 14px; }
    * { box-sizing: border-box; }
    html,
    body { margin: 0; max-width: 100%; overflow-x: clip; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Noto Sans CJK SC", sans-serif; background: radial-gradient(circle at top right, var(--sky), var(--bg) 55%); color: var(--text); min-height: 100vh; }
    .hidden { display: none !important; }
    .topbar { position: sticky; top: 0; z-index: 20; background: var(--header); backdrop-filter: blur(14px); border-bottom: 1px solid var(--border); padding: 12px 12px 0; }
    .topbar-main { max-width: 760px; margin: 0 auto 8px; display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap; }
    .topbar-identity { min-width: 0; flex: 1 1 180px; }
    .room-heading { font-size: 18px; font-weight: 700; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .meta-line { display: flex; align-items: center; flex-wrap: wrap; gap: 8px; margin-top: 4px; }
    .status-strip { max-width: 760px; margin: 0 auto 6px; display: flex; align-items: center; justify-content: space-between; gap: 8px; min-height: 24px; }
    .save-status { font-size: 12px; }
    .save-status.is-error { color: #fca5a5; }
    .save-status.is-ok { color: #6ee7b7; }
    .info-banner { background: rgba(59, 130, 246, 0.14); border: 1px solid rgba(59, 130, 246, 0.35); color: #bfdbfe; margin: 0; }
    .pill { font-size: 12px; padding: 2px 8px; border-radius: 999px; font-weight: 600; }
    .pill-ok { background: rgba(16, 185, 129, 0.2); color: #6ee7b7; }
    .pill-warn { background: rgba(245, 158, 11, 0.2); color: #fcd34d; }
    .code-badge { font-size: 12px; color: var(--muted); font-variant-numeric: tabular-nums; }
    .tabs { max-width: 760px; margin: 0 auto; display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 4px; }
    .tab { appearance: none; background: transparent; border: none; border-bottom: 2px solid transparent; color: var(--muted); font-size: 13px; font-weight: 600; min-height: 44px; min-width: 44px; padding: 10px 4px; display: inline-flex; align-items: center; justify-content: center; cursor: pointer; }
    .tab.active,
    .tab[aria-selected="true"] { color: var(--text); border-bottom-color: var(--primary); }
    .tab:focus-visible,
    .btn:focus-visible,
    .seg-btn:focus-visible,
    .layout-card:focus-visible,
    input:focus-visible,
    select:focus-visible,
    textarea:focus-visible,
    summary:focus-visible { outline: 2px solid #93c5fd; outline-offset: 2px; }
    .content { max-width: 760px; margin: 0 auto; padding: 16px 12px 64px; }
    .tab-panel { display: none; flex-direction: column; gap: 14px; }
    .tab-panel.active { display: flex; }
    .card { background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); padding: 16px; display: flex; flex-direction: column; gap: 14px; }
    .card h3 { margin: 0; font-size: 15px; font-weight: 700; }
    .muted { color: var(--muted); font-size: 13px; margin: 0; }
    .mono { font-variant-numeric: tabular-nums; font-size: 13px; color: #93c5fd; }
    .field { display: flex; flex-direction: column; gap: 6px; font-size: 13px; }
    input[type="text"],
    input[type="password"],
    input[type="number"],
    select,
    textarea { width: 100%; min-height: 44px; background: var(--surface-2); border: 1px solid var(--border); border-radius: 10px; color: var(--text); padding: 10px 12px; font-size: 14px; }
    input[type="range"] { width: 100%; min-height: 44px; accent-color: var(--primary); cursor: pointer; }
    input[type="checkbox"] { width: 22px; height: 22px; min-width: 22px; accent-color: var(--primary); cursor: pointer; }
    details.advanced > summary { min-height: 44px; display: flex; align-items: center; cursor: pointer; font-size: 14px; font-weight: 600; color: #bfdbfe; }
    .slider-group { display: flex; flex-direction: column; gap: 4px; }
    .slider-head,
    .row-between,
    .switch-row { display: flex; align-items: center; justify-content: space-between; gap: 10px; font-size: 14px; }
    .slider-head .mono { white-space: nowrap; flex-shrink: 0; }
    .switch-row { min-height: 44px; cursor: pointer; }
    .wrap-row { flex-wrap: wrap; }
    .two-col { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 10px; }
    .segmented { display: grid; grid-auto-flow: column; grid-auto-columns: minmax(0, 1fr); background: var(--surface-2); border-radius: 10px; padding: 3px; border: 1px solid var(--border); gap: 3px; }
    .seg-btn { appearance: none; border: none; background: transparent; color: var(--muted); min-height: 44px; min-width: 44px; padding: 10px 6px; border-radius: 8px; font-size: 13px; font-weight: 600; cursor: pointer; display: inline-flex; align-items: center; justify-content: center; text-align: center; }
    .seg-btn.active,
    .seg-btn[aria-checked="true"] { background: var(--primary); color: #fff; }
    .btn { display: inline-flex; align-items: center; justify-content: center; gap: 6px; min-height: 44px; min-width: 44px; border: 1px solid var(--border); border-radius: 10px; padding: 10px 14px; font-size: 14px; font-weight: 600; cursor: pointer; color: var(--text); background: var(--surface-2); text-align: center; }
    .btn:disabled,
    .btn[aria-disabled="true"] { opacity: 0.45; cursor: not-allowed; }
    .btn-primary { background: var(--primary); border-color: var(--primary); color: #fff; }
    .btn-primary:hover:not(:disabled) { background: var(--primary-hover); }
    .btn-danger { background: var(--danger); border-color: var(--danger); color: #fff; }
    .btn-ghost { background: transparent; }
    .btn-sm { min-height: 44px; min-width: 44px; padding: 10px 14px; font-size: 13px; }
    .btn-xs { min-height: 44px; min-width: 44px; padding: 8px 12px; font-size: 12px; border-radius: 10px; }
    .full { width: 100%; }
    .btn-row { display: flex; gap: 8px; flex-wrap: wrap; }
    .logo-row { display: flex; align-items: center; gap: 12px; flex-wrap: wrap; }
    .logo-preview-box { width: 96px; height: 64px; border-radius: 10px; background: repeating-conic-gradient(#1f2937 0% 25%, #111827 0% 50%) 50% / 12px 12px; border: 1px solid var(--border); display: flex; align-items: center; justify-content: center; padding: 6px; overflow: hidden; flex-shrink: 0; }
    .logo-preview-box img { max-width: 100%; max-height: 100%; object-fit: contain; }
    .logo-actions { display: flex; gap: 8px; flex-wrap: wrap; }
    .layout-grid { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 10px; }
    @media (max-width: 560px) { .layout-grid,
      .two-col { grid-template-columns: 1fr;
      } }
    .layout-card { text-align: left; background: var(--surface-2); border: 2px solid transparent; border-radius: 12px; padding: 10px; min-height: 44px; color: var(--text); cursor: pointer; display: flex; flex-direction: column; gap: 6px; }
    .layout-card.active,
    .layout-card[aria-checked="true"] { border-color: var(--primary); background: rgba(59, 130, 246, 0.14); }
    .layout-card small { color: var(--muted); font-size: 12px; }
    .thumb { height: 48px; border-radius: 8px; background: #0f172a; display: flex; gap: 4px; padding: 5px; }
    .thumb span { border-radius: 4px; background: rgba(148, 163, 184, 0.35); }
    .thumb-split span:first-child { flex: 3; background: rgba(59, 130, 246, 0.5); }
    .thumb-split span:last-child { flex: 2; }
    .thumb-immersive { justify-content: flex-end; background: linear-gradient(120deg, #1d4ed8, #0f172a); }
    .thumb-immersive span { width: 42%; background: rgba(15, 23, 42, 0.72); }
    .thumb-guide span:first-child { flex: 3; background: rgba(16, 185, 129, 0.4); }
    .thumb-guide span:last-child { flex: 2; }
    .wallpaper-list { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; gap: 8px; }
    .wallpaper-item { display: flex; align-items: center; justify-content: space-between; flex-wrap: wrap; gap: 8px; background: var(--surface-2); border-radius: 10px; padding: 8px 10px; }
    .wallpaper-info { display: flex; align-items: center; gap: 10px; min-width: 0; flex: 1 1 150px; }
    .wallpaper-label { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-size: 13px; }
    .wallpaper-thumb { width: 56px; height: 34px; border-radius: 6px; object-fit: cover; background: #0f172a; flex-shrink: 0; }

    [hidden]{display:none!important}
    html{scroll-padding-top:190px}
    body{overflow-wrap:anywhere;-webkit-font-smoothing:antialiased}
    fieldset{margin:0;padding:0;min-inline-size:0;border:none}
    button,input,select,textarea{font-family:inherit;max-width:100%;min-width:0}
    :root{color-scheme:dark;--sky:#162447;--header:rgba(11,16,27,.94)}
    :root[data-theme=light]{
      color-scheme:light;--bg:#f2f5fa;--surface:#fff;--surface-2:#f3f6fc;--sky:#e4eeff;
      --text:#0e1b32;--muted:#50627e;--primary:#1760c4;--border:#d4deeb;--header:rgba(250,252,255,.96)
    }
    [data-theme=light] :is(.mono,details.advanced>summary,.info-banner){color:#1755ad}
    [data-theme=light] .pill-ok,[data-theme=light] .save-status.is-ok{color:#00634c}
    [data-theme=light] .pill-warn,[data-theme=light] .warn{color:#943e03}
    [data-theme=light] .logo-preview-box .muted{color:#dce7ff}
    .topbar-identity{overflow:hidden}
    .room-heading>span:last-child::before{content:" · "}
    .tools{display:flex;gap:6px;flex-wrap:wrap;align-items:center}
    .tools select,.tools button,.status-strip .btn{width:auto;min-height:34px;font-size:13px;padding:6px 10px}
    .tools select{appearance:none;text-align:center;cursor:pointer}
    .status-strip{min-height:36px;gap:6px}
    #result{min-width:0;flex:1}
    #save{min-width:76px}
    .warn{color:#ffb590}
    .card,.tab-panel,.content,.preview-area{min-width:0}
    .tab-panel:not([hidden]){display:flex}
    select{appearance:none;cursor:pointer}
    .field:has(select){position:relative}
    .field:has(select)::after{content:'⌄';font-size:18px;position:absolute;bottom:12px;right:16px;color:var(--muted);pointer-events:none}
    .field select{padding-right:32px}
    textarea{resize:vertical}
    input[type=range]{margin:0}
    .btn[aria-pressed=true]{background:var(--surface-2);border-color:var(--primary)}
    input[type=checkbox]{flex-shrink:0}
    .preview-area{display:grid;gap:10px;margin:0 0 14px}
    .preview-area>p{margin:0}
    #preview{
      position:relative;overflow:hidden;container-type:inline-size;aspect-ratio:16/9;
      border-radius:12px;color:#fff;background:linear-gradient(135deg,#090e1a,#121c33,#0b1324);border:1px solid var(--border);
    }
    #preview>*{position:absolute}
    #preview img{object-fit:contain;max-width:100%}
    #previewBackdrop{width:100%;height:100%;object-fit:cover}
    #panel{
      display:flex;flex-direction:column;justify-content:flex-start;gap:1cqw;align-items:flex-start;
      background:rgb(10 20 38/.78);border-radius:1.8cqw;padding:2.2cqw;
      width:38%;inset:3.33% 3.33% 3.33% auto;overflow:hidden;
    }
    #panel>*{max-width:100%;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;line-height:1.15}
    #previewTime{font-size:5.625cqw;font-weight:500;font-variant-numeric:tabular-nums}
    #previewDate,#previewWifi,#previewNotice{font-size:1.68cqw}
    #previewName{font-size:2.3cqw;font-weight:600}
    #previewCompany{font-size:3.33cqw}
    #previewCode{font-size:1.55cqw;color:#93c5fd;font-variant-numeric:tabular-nums}
    #panel.light #previewCode{color:#1d4ed8}
    #previewName::before{content:"TV";display:inline-block;font-size:.58em;color:#86b8ff;border-radius:.5cqw;padding:.3em;margin-right:1cqw;background:#3b82f633}
    #previewName{margin-top:.6cqw}
    #previewCompany{margin-bottom:.6cqw}
    #previewNetwork{font-size:1.3cqw;opacity:.7;margin-top:auto}
    #previewWifi,#panel #previewNotice{font-size:1.35cqw;opacity:.85}
    #panel #previewNotice{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;white-space:normal}
    #instructions{
      left:3.75cqw;top:3.75cqw;bottom:3.75cqw;padding:2.9cqw;overflow:hidden;
      display:flex;flex-direction:column;gap:1.35cqw;
      font-size:1.55cqw;border-radius:2.5cqw;background:linear-gradient(135deg,#132247,#0f172a,#1e1b4b);
    }
    #instructions>strong{color:#93c5fd}
    #instructions h3{font-size:3cqw;margin:0 0 1.2cqw;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    #instructions .step{display:grid;gap:.5cqw;background:#ffffff26;font-size:1.9cqw;padding:1.45cqw 1.65cqw;border-radius:1.65cqw}
    #instructions .step b{font-size:1.25cqw;color:#86efac}
    #instructions .step:nth-of-type(2) b{color:#c4b5fd}
    #instructions .step small{color:#cbd5e1;font-size:1.35cqw}
    #shortcut{color:#94a3b8;margin-top:auto}
    #preview[data-template=meeting] #instructions{background:#111a2e}
    #preview[data-template=meeting] :is(#instructions>strong,#shortcut){display:none}
    #previewQR{left:3.75cqw;bottom:3.75cqw;display:flex;align-items:center;gap:1.2cqw;font-size:1.5cqw;border-radius:1cqw;background:white;color:#0f172a;padding:.6cqw}
    #previewQR img{border-radius:.6cqw;background:white}
    #previewBackdrop{background:#06112550}
    #previewLogo{max-width:100%;object-position:left center}
    #preview[data-template=meeting] #previewBackdrop{display:none}
    #logoStatus:empty,#wallpaperStatus:empty{display:none}
    .layout-card{font-size:14px}
    #wallpaperList .btn{font-size:13px;padding:8px}
    #wallpaperList .btn-row{gap:4px}
    @media(min-width:1150px){
      .workspace{max-width:1280px;margin:auto;display:grid;grid-template-columns:minmax(0,760px) minmax(0,1fr);gap:16px}
      .topbar-main,.status-strip{max-width:1256px}
      .tabs{max-width:1256px;padding-right:calc(min(100vw,1280px) - 760px)}
      .content{width:100%;margin:0}
      .preview-area{position:sticky;top:176px;align-self:start;margin:16px 16px 0 0;grid-row:1;grid-column:2}
    }
    @media(max-width:1149px){
      .preview-area{max-width:760px;padding:14px 12px 0;margin:auto}
    }
    @media(max-width:580px){
      .room-heading>span:last-child{display:none}
      .topbar{padding:9px 10px 0}
      .topbar-main{margin-bottom:4px;gap:7px}
      .topbar-identity{flex:1 1 110px}
      .tools select{font-size:12px;padding:5px}
      .tabs{gap:0}
      .tab{font-size:13px;min-height:41px}
      .status-strip{margin-bottom:0}
      .status-strip .btn{font-size:12px;padding:6px}
      #save{min-width:56px}
      .content{padding:12px 10px 42px}
      #activity{flex-basis:100%}
      .topbar-main .tools{max-width:48%;justify-content:flex-end}
      .tools button{min-height:30px;font-size:12px}
    }
    """#
}

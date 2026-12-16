# eSheep+ Web guidance

For the community edition, use the original neutral assets in public/assets and the isolated synthetic demo. Official hosted product art and publishing configuration are not part of this branch. Build UI in src/.

- Public branding is eSheep+ / eSheepPlus / esheepplus; `eSheepNext` is the development repository name. The five top-level destinations match the App: 首页 / 洞察 / 录入 / 投喂 / 搜索. Desktop has no sidebar; narrow screens use bottom navigation. Keep sheep and pens under Home, TMR under Feeding, health/reproduction, production batches, and event history in Records, and farm settings behind the account menu. Preserve the Codex assistant access.
- Authenticated views use real `workspace` metrics and events. Keep preview fixtures and invented comparisons out of production. Show cloud projection and write status truthfully; a local draft is not a synced submission.
- Excel batch entry follows the App's canonical template generated from `FarmExcelImportService`. Event history leads with an ear tag and decoded business event; raw IDs are fallback diagnostics. Registration creates a free account; an account without a farm sees invitation redemption. Farm creation remains entitlement-gated, while free accounts can redeem invitations.
- For local Web verification, use `./tools/verify_local.sh web` from the repository root. It builds the Sites output and runs the full Web test suite, including `sites-worker.test.mjs`. Before an actual Sites handoff, confirm `dist/client/index.html`, `dist/server/index.js`, and `dist/.openai/hosting.json` exist.

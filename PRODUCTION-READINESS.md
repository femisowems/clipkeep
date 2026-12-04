# ClipKeep — production readiness plan

Opened Fri Nov 27, 2026 at Femi's word: get ClipKeep production ready,
with a separate development branch, ahead of online/social marketing.
Ordered as approved — accounts/sync go-live first, then app hardening,
then the marketing push. Source record: `~/workspace/clipkeep-backend/AWS-SETUP-NOTE.md` §6
plus the ROADMAP.

## Branch workflow (from Nov 27, 2026)

- `main` is release-only: it always matches the latest published
  release, so anything marketing points at is the stable build.
- `develop` is the integration branch. All new work lands through
  short-lived feature branches + PRs into `develop` (the Nov 25, 2026
  GitHub Flow adoption, retargeted at `develop`).
- Releases are cut `develop` → `main` through the existing pipeline:
  CI checks green, inner-zip verified, gist feed bumped.

## The list, in order

### Accounts & sync go-live
1. [x] **Mac sync engine** — DONE Nov 27, 2026: built per
   SYNC-ENGINE-DESIGN.md (outbox + pull watermark, push ≤100,
   LWW with device-id tiebreak, tombstones, lazy image download),
   PR #1 merged into `develop` (merge 01804b8, CI "ALL 163 CHECKS
   PASSED"). Account deletion wired to DELETE /account the same
   day — PR #3 merged into `develop` (merge 6ff46c8, "ALL 167
   CHECKS PASSED"). Both land for users at the next release cut
   (develop → main). Backend read leg added Nov 27 first: presign
   gained `action: "download"` (the API previously had no
   image-download path); retest 17/17 (retest-2026-11-27.py in the
   backend directory).
2. [x] **Privacy policy** — written and hosted at a public URL;
   covers accounts and server-side clip storage. Unblocks #3 and
   the marketing landing page. DONE Dec 3, 2026: the draft's four
   audit discrepancies (P1–P4) corrected, hosted on GitHub Pages
   at https://femisowems.github.io/clipkeep/privacy.html (source:
   docs/privacy.html on main; Pages serves /docs). Femi plans an
   independent app website later — the consent-screen URL gets
   swapped when it exists.
3. [x] **Publish the Google consent screen** — DONE Dec 3, 2026:
   Femi enabled 2-Step Verification on femi.starterdev@gmail.com
   (authenticator app added) to clear Google Cloud's 2SV gate;
   Branding saved with homepage https://starterdev.com and the
   privacy-policy URL from #2 (femisowems.github.io was added to
   Authorized domains because Google requires the policy domain
   there); Publish app confirmed — status "In production",
   user type External.
4. [ ] **SES production access** — Cognito's default sender caps at
   50 emails/day; email-code sign-in needs the production limit.
   IN PROGRESS Dec 3, 2026: production request SUBMITTED via the
   SES API (transactional, sign-in codes, <1,000/day). Two
   findings reframed the item: the pool still sends via
   COGNITO_DEFAULT (SES was never wired), and SES had no verified
   identity — so a starterdev.com domain identity was created
   with DKIM CNAMEs added to Cloudflare (verification pending).
   The pool's EmailConfiguration gets switched to SES only AFTER
   the grant lands: in the sandbox, SES delivers only to verified
   addresses, so switching early would break sign-in for new
   users.
5. [x] **AWS Budget + cost-anomaly alerts** — DONE Nov 27, 2026:
   budget "ClipKeep monthly cost guardrail" ($20/mo, email alerts
   to femi.sowems@gmail.com at 50/80/100% actual + 100% forecast)
   replaces the spend limit deleted by the Nov 25 activation;
   Cost Anomaly Detection SERVICE monitor + daily email alerts
   for anomalies ≥ $5 impact.
6. [x] **CDK RemovalPolicy DESTROY → RETAIN** + redeploy the backend
   stack, so an accidental teardown can't take user data with it.
   DONE Nov 27, 2026 — table + bucket both Retain in the deployed
   template; shipped in the same deploy as the presign download leg.
   COMPLETED Dec 3, 2026: the Cognito pool — the one resource
   still on DESTROY — flipped to RETAIN (change set
   pool-retain-1203, pool Modify / Replacement=False, stack
   UPDATE_COMPLETE; pool, table and bucket now all Retain in the
   deployed template; 2 accounts and ALLOW_USER_AUTH verified
   unchanged after).
7. [x] **clipkeep-backend into a private GitHub repo** — DONE
   Nov 27, 2026: github.com/femisowems/clipkeep-backend (private),
   22 source files pushed (commit 520e9d9). `.env` stays local
   only — verified no secret values in anything pushed.
8. [ ] **Management-account root password + MFA** — Femi's hands
   only (AWS console recommendation from activation day).

### App hardening for strangers
9. [x] **v2.20.0 — secret detection & auto-expire** (ROADMAP item 5,
   the reserved headline): spot likely API keys/passwords/codes,
   optionally hide from the panel, auto-delete after first paste
   or 24h. Builds on v2.19.0's retention machinery.
   IN PROGRESS Nov 28, 2026 (begun at Femi's word; auto-expire
   default ON, per the recommendation he was given): round 1 —
   the engine (detector, isSecret flag, sync exclusion incl.
   scrubbed remote deletion, auto-expire plumbing) — MERGED into
   develop Nov 28, 2026 (PR #12, merge 7bbf045, suite 332; the
   first CI run caught a legacy-decode break — non-optional Bool
   defaults are not honoured by synthesized Codable — fixed with
   a hand-written decoder). Round 2 (panel masking + reveal,
   Settings bindings) MERGED Nov 28, 2026 (PR #13, merge
   19dd319, suite 349). SHIPPED Nov 28, 2026 at Femi's word —
   release PR #14 (merge 5878b76), GitHub release marked
   Latest, asset sha256 24f4db62…, feed revision 49. Remaining:
   his Mac confirmation, checklist step 34 (copy a fake key →
   flagged, masked, never synced, expires).
10. [x] **Performance pass** — DONE Nov 28, 2026. Full audit
    (~/workspace/clipkeep-mac/PERFORMANCE-AUDIT-2026-11-27.md, 10
    findings) found the Nov 25 plan had never been implemented;
    the fix series then landed it all plus the sync-era findings,
    each as branch → PR → develop on green CI (suite 167 → 262):
    F1 visibility gate (PR #4), F6 sync bookkeeping (PR #5), F2
    image pipeline off the main thread (PR #6), F4 label-only
    timestamps + F8 256 KB link cap + timer tolerance (PR #7),
    F3 search haystack / one-pass counts / popups on change
    (PR #8), F5 byte-budgeted thumbnail cache + background decode
    (PR #9), F9 pull-merge index / one-pass outbox drain / one
    rebuild per sync cycle (PR #10). F7's verified half landed
    Nov 30, 2026 as round 1 (PR #16, shipped in v2.20.1):
    incremental refresh — a render-key diff keeps unchanged cards
    instead of rebuilding the whole feed. Femi declined the
    Instruments before/after; the scroll-cost question stays open
    only if the panel still feels heavy on v2.20.1, in which case
    the remaining suspect is rendering/compositing. The same day,
    the full audit's uncapped-detector finding was closed (PR #15,
    also v2.20.1): the scan is bounded to a 32,768-char prefix.
    Two minor same-pattern leftovers noted in PR #10 (batch-prep
    per-id drain, conflict-adoption linear lookup).
11. [ ] **Signing & notarization** — DECISION OWED (Femi): the app is
    ad-hoc signed, so new users hit Gatekeeper's "Open Anyway".
    The fix is the paid Apple Developer enrolment + Developer ID +
    notarization. Everything else on this list can proceed without
    it; the marketing push lands better with it.
12. [ ] **Mac confirmation backlog** — steps 26–27, 31, 32 still
    open in the ROADMAP (largely folded into the sessions below);
    the live items are the GVR captures: session 2 (step 33,
    v2.19.5 sync), session 3 (step 34, v2.20.0 secrets), session
    6 part 2 (step 35, v2.20.1 feel check) and step 38 (v2.20.5
    colours + secret rescan). Step 37 closed Dec 3, 2026
    (v2.20.4 confirmed on Femi's Mac). Close the rest in one
    pass, ideally alongside a fresh-user check.

### Marketing (after the above, per Femi's sequencing)
13. [ ] Landing page (features, download → GitHub release, privacy
    policy link — shares #2's hosting).
14. [ ] Launch content: demo clips, screenshots, Product Hunt,
    r/macapps, LinkedIn. Hold the public push until sync (#1) and
    v2.20.0 (#9) have landed, so the first wave gets the real
    product.
